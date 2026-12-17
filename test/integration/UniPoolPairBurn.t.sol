// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanId, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

/// @title Dedicated unit/functional coverage for {UniPoolPairBurn}, exercised through a deployed `UniPoolPair`.
/// @notice Complements {UniPoolPairSmokeTest} (one happy-path proportional mint + burn smoke test) with the burn
/// library's OWN surface: the rounding-to-zero revert, the fee-charged vs. fee-free ("last LP") branch split, the
/// borrow-utilization gate (both the ratio-based check and the `borrowLimitBps == 0` short-circuit), and events.
contract UniPoolPairBurnTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;
    uint256 internal lpMinted;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        genesis0 = 2_000_000e18;
        genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p, uint256 lpAmount) =
            createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPair(address(p));
        lpMinted = lpAmount;
    }

    function _burnAs(address from, uint256 lpAmount, address to) internal returns (uint128 amount0_, uint128 amount1_) {
        vm.prank(from);
        (amount0_, amount1_) = pair.burn(lpAmount, to);
    }

    /* ───────────────────────────── rounding-to-zero
    ───────────────────────────── */

    /// @custom:scenario A dust LP amount (relative to the pool's `totalSupply`) floors a side's payout to zero and
    /// reverts with `InsufficientBurnedLiquidity`, rather than burning real LP for nothing in return. On this 2:1
    /// pool 1 wei of LP pays `amount0_ == 1` and floors `amount1_` to 0, so this ALSO pins the discriminating half of
    /// {UniPoolPairBurn}'s terminal relaxation: a zero on a side that still has backing stays refused (a bare
    /// `amount0_ > 0 || amount1_ > 0` would admit this burn and forfeit the rounded-away token1 claim).
    function test_burn_revertsWhenPayoutRoundsToZero() public {
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector);
        pair.burn(1, lp);
    }

    function test_burn_revertsWhenLpAmountExceedsTheLpSupply() public {
        uint256 totalSupply = lpOf(address(pair)).totalSupply();
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.burn(totalSupply + 1, lp);
    }

    /* ───────────────────────────── fee-charged vs. fee-free
    (last LP) ───────────────────────────── */

    /// @custom:scenario A PARTIAL burn (other LPs remain outstanding, i.e. below `totalSupply - lockedLiquidity`)
    /// retains the burn fee: the payout is `reserve * lpAmount * (PIPS - burnFeePips) / (totalSupply * PIPS)`, strictly
    /// less than the fee-free proportional share (no interest has accrued yet at genesis, so principal is exact).
    function test_burn_partialBurnRetainsBurnFee() public {
        uint256 totalSupplyBefore = lpOf(address(pair)).totalSupply();
        (uint256 r0Before, uint256 r1Before) = IUniPoolPair(address(pair)).getReserves();
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();

        uint256 burnAmount = lpMinted / 2; // well below totalSupply - lockedLiquidity: other LPs remain (dead + rest)
        (uint128 out0, uint128 out1) = _burnAs(lp, burnAmount, lp);

        uint256 numerator = burnAmount * (PIPS - burnFeePips);
        uint256 denominator = totalSupplyBefore * PIPS;
        uint256 expected0 = FixedPointMathLib.fullMulDiv(r0Before, numerator, denominator);
        uint256 expected1 = FixedPointMathLib.fullMulDiv(r1Before, numerator, denominator);
        assertEq(out0, expected0, "token0 payout matches the fee-charged formula exactly");
        assertEq(out1, expected1, "token1 payout matches the fee-charged formula exactly");

        // strictly less than the fee-FREE proportional share (the fee is genuinely retained, not a no-op).
        uint256 feeFree0 = FixedPointMathLib.fullMulDiv(r0Before, burnAmount, totalSupplyBefore);
        assertLt(out0, feeFree0, "burn fee actually reduced the token0 payout");
    }

    /// @custom:scenario The LAST LP (burning its entire remaining balance, `== totalSupply - lockedLiquidity`)
    /// pays NO burn fee: the payout is the exact fee-free proportional share `reserve * lpAmount / totalSupply`.
    function test_burn_lastLpBurnsWithoutFee() public {
        uint256 totalSupplyBefore = lpOf(address(pair)).totalSupply();
        (uint256 r0Before, uint256 r1Before) = IUniPoolPair(address(pair)).getReserves();
        uint256 lock = IUniPoolPair(address(pair)).getLockedLiquidity();
        assertEq(lpMinted, totalSupplyBefore - lock, "genesis lp holds the entire non-dead supply (sanity)");

        (uint128 out0, uint128 out1) = _burnAs(lp, lpMinted, lp);

        uint256 expected0 = FixedPointMathLib.fullMulDiv(r0Before, lpMinted, totalSupplyBefore);
        uint256 expected1 = FixedPointMathLib.fullMulDiv(r1Before, lpMinted, totalSupplyBefore);
        assertEq(out0, expected0, "last-LP token0 payout is the exact fee-free proportional share");
        assertEq(out1, expected1, "last-LP token1 payout is the exact fee-free proportional share");

        assertEq(lpOf(address(pair)).totalSupply(), lock, "only the genesis lock remains outstanding");
    }

    /* ───────────────────────────── borrow-utilization gate
    ───────────────────────────── */

    /// @dev Opens a token0 loan collateralised by token1 (mirrors the same helper in the dedicated Swap test).
    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * 1e18) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;

        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });

        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @custom:scenario With `borrowLimitBps == 0` (lending disabled) and an active loan outstanding, ANY burn —
    /// even a tiny one — reverts with `StateBorrowedExceedsMax`: with no borrow headroom at all, withdrawing even a
    /// sliver of the curve reserve would already leave the existing loan over the (zero) limit.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_revertsWhenBorrowLimitZeroAndLoanOutstanding() public {
        _openToken0Loan(15e21, 4);
        factory.setBorrowLimitBps(0, _pairsOf(pair));

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(lpMinted / 100, lp);
    }

    /// @custom:scenario With a normal (nonzero) `borrowLimitBps`, a burn LARGE enough that the post-burn reserve
    /// could no longer back the outstanding loan within the limit reverts with `StateBorrowedExceedsMax` — even
    /// though the SAME LP amount would burn fine with no loans outstanding.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_revertsWhenBurnWouldPushUtilizationAboveLimit() public {
        _openToken0Loan(15e21, 4);

        // burning nearly the entire non-dead supply withdraws ~all of the curve reserve, which cannot coexist with
        // ANY outstanding token0 borrow under the (default, nonzero) borrowLimitBps.
        uint256 nearlyAll = lpMinted - 1;
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(nearlyAll, lp);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_paysAnInterestOnlyPayoutFromASideWithinItsCap() public {
        IUniPoolPair mixed = _mixedPairWithRealizedToken0Interest();
        uint256 lpAmount = _interestOnlyToken0LpAmount(mixed);

        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = mixed.burn(lpAmount, lp);
        assertGt(amount0, 0, "token0 pays its interest leg");
        assertGt(amount1, 0, "token1 pays its principal leg");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_revertsWhenAnInterestOnlyPayoutDrawsFromASideOverItsCap() public {
        IUniPoolPair mixed = _mixedPairWithRealizedToken0Interest();
        factory.setBorrowLimitBps(0, _pairsOf(UniPoolPair(address(mixed))));
        assertGt(mixed.getTotalBorrowed0(), mixed.getSideCap(true), "token0 sits over its cap");
        uint256 lpAmount = _interestOnlyToken0LpAmount(mixed);

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        mixed.burn(lpAmount, lp);
    }

    function _mixedPairWithRealizedToken0Interest() internal returns (IUniPoolPair mixed_) {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (DecimalMockERC20 mixed0, DecimalMockERC20 mixed1) = address(a) < address(b) ? (a, b) : (b, a);
        mixed0.setDecimals(6);
        mixed1.setDecimals(18);
        mixed0.mint(owner, 2_000_000e6);
        mixed1.mint(owner, 1000e18);
        mixed0.approve(address(factory), type(uint256).max);
        mixed1.approve(address(factory), type(uint256).max);
        (mixed_,) = createOpenPair(factory, address(mixed0), address(mixed1), 10_000, 2_000_000e6, 1000e18, lp);

        mixed0.mint(borrower, 1e36);
        mixed1.mint(borrower, 1e36);
        vm.startPrank(borrower);
        mixed0.approve(address(mixed_), type(uint256).max);
        mixed1.approve(address(mixed_), type(uint256).max);
        vm.stopPrank();

        _borrowToken0On(mixed_);
        LoanId repaid = _borrowToken0On(mixed_);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint128 principal = mixed_.getLoan(repaid).amount;
        vm.prank(borrower);
        mixed_.repay(
            RepayParams({
                loanId: repaid,
                amount: principal,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function _borrowToken0On(IUniPoolPair mixed) internal returns (LoanId loanId_) {
        (, uint256 priceSell) = mixed.getPriceBand();
        int24 tick = mixed.calcTickAtPrice(WAD * WAD / priceSell, mixed.getInterestMultiplier0(), RAY, true);
        int24 liquidationTick = tick + mixed.getTickBuffer() + 100;
        vm.prank(borrower);
        (loanId_,) = mixed.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 2000e6, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }

    function _interestOnlyToken0LpAmount(IUniPoolPair mixed) internal returns (uint256 lpAmount_) {
        mixed.updateState();
        (uint256 reserve0,) = mixed.getReserves();
        (,, uint24 burnFeePips) = mixed.getFeesPips();
        uint256 denominator = lpOf(address(mixed)).totalSupply() * PIPS;
        lpAmount_ = (denominator - 1) / (reserve0 * (PIPS - burnFeePips));
        assertEq(
            FixedPointMathLib.fullMulDiv(reserve0, lpAmount_ * (PIPS - burnFeePips), denominator),
            0,
            "the token0 principal leg floors to zero"
        );
    }

    /* ───────────────────────────── events
    ───────────────────────────── */

    /// @custom:scenario A successful burn emits `Burn` and the trailing group syncs.
    function test_burn_emitsBurnAndTrailingSyncs() public {
        uint256 totalSupplyBefore = lpOf(address(pair)).totalSupply();
        (uint256 r0Before, uint256 r1Before) = IUniPoolPair(address(pair)).getReserves();
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 burnAmount = lpMinted / 4;

        uint256 numerator = burnAmount * (PIPS - burnFeePips);
        uint256 denominator = totalSupplyBefore * PIPS;
        uint128 expected0 = uint128(FixedPointMathLib.fullMulDiv(r0Before, numerator, denominator));
        uint128 expected1 = uint128(FixedPointMathLib.fullMulDiv(r1Before, numerator, denominator));

        vm.prank(lp);
        vm.expectEmit(true, true, false, true, address(pair));
        emit IUniPoolPairCore.Burn(lp, lp, burnAmount, expected0, expected1, 0, 0, false);
        pair.burn(burnAmount, lp);
    }

    function _pairsOf(UniPoolPair p) internal pure returns (IUniPoolPair[] memory pairs) {
        pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(p));
    }
}
