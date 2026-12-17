// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import {
    SideView,
    UniPoolPairInternalsHarness,
    deployUniPoolPairInternalsHarness
} from "../harness/UniPoolPairInternalsHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairInternalsHarness;

/// @title Regression coverage for the two reserve-floor leaks the retired `skim` exposed: a swap input that floors to
/// zero reserve shares left as surplus, and collateral supply-index yield diluted into the collateral side. With `skim`
/// removed the surplus can no longer be extracted at all; these lock the underlying accounting — the input stays
/// banked
/// as reserve backing and realized interest stays owned by the real suppliers.
contract UniPoolPairReserveBackingTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;
    uint256 constant BPS = 1e4;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal attacker = address(0xA77ACC);
    address internal victim = address(0x171C7);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairInternalsHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairInternalsHarness impl = deployUniPoolPairInternalsHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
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
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);

        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairInternalsHarness(address(p));

        // disable the swap spread guard — these tests drive states directly, not through market-realistic paths.
        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    /* ─────────────────────────── reserve-floor dust: swap-input
    dust is not skimmable ─────────────────────────── */

    /// @notice A swap input that floors to ZERO reserve shares (a high supply index, a sub-share input) must be banked
    /// as `reserveDust` and stay part of the reserve backing — never surplus. The flooring remainder is banked in
    /// `reserveDust`, so the just-paid input is retained as physical backing rather than left skimmable.
    function test_swapInputDustBankedAsReserveBackingAtHighIndex() public {
        // zero swap fees so the mirrored reserve inflow is EXACTLY the swap input (clean dust arithmetic).
        _zeroSwapFees();

        // seed the token0 side into the reachable REALIZED-interest state: a high supply index whose reserve CLAIM is
        // fully physically backed (physical balance == reserveShares·L/RAY). This is what a mature lending pool looks
        // like after borrowers repaid accrued interest — the state where the leak bites.
        uint256 highIndex = 1e9 * RAY; // one reserve share is worth 1e9 underlying ⇒ any sub-1e9-wei input floors out
        pair.forceSupplyIndex(true, highIndex);
        SideView memory pre = pair.sideView(true);
        uint256 claim0 = (uint256(pre.reserveShares) * highIndex) / RAY;
        uint256 backingToAdd = claim0 - token0.balanceOf(address(pair));
        token0.mint(address(pair), backingToAdd); // bring physical balance up to the reserve claim (realized interest)

        // pre-swap: the side is exactly backed by its reserve claim, no surplus.
        assertEq(token0.balanceOf(address(pair)), claim0, "side exactly backed by the reserve claim before the swap");

        // the attacker swaps a sub-share amount of token0 in for token1 out.
        uint128 attackIn = 1e8; // < highIndex/RAY == 1e9 ⇒ toShares floors to zero
        token0.mint(attacker, attackIn);
        uint256 attackerToken1Before = token1.balanceOf(attacker);
        vm.startPrank(attacker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: attackIn, amountOut: 0, isToken0Out: false, to: attacker, callBackData: "" }));
        vm.stopPrank();
        uint256 output = token1.balanceOf(attacker) - attackerToken1Before;
        assertGt(output, 0, "the attacker received real swap output");

        // the input floored to zero reserve shares (the leak's precondition) and is banked as dust instead.
        SideView memory post = pair.sideView(true);
        assertEq(post.reserveShares, pre.reserveShares, "input minted zero reserve shares (toShares floored)");
        assertEq(post.reserveDust, attackIn, "the sub-share input is banked as reserveDust, not left as surplus");

        // the just-paid input is retained as physical backing (reserve claim + banked dust), not surplus.
        assertEq(
            token0.balanceOf(address(pair)),
            claim0 + attackIn,
            "swap input is retained as reserve backing after output was paid"
        );
    }

    /* ──────────────────── non-lent/lent custody: collateral yield is reserved,
    not skimmable ──────────────────── */

    /// @notice Posting NON-LENT collateral must NOT mint supply shares on the collateral side: it is pure raw
    /// custody, so it neither dilutes suppliers nor captures borrower interest. Direct lock of the root cause
    /// (after the collateral lend-factor split, only an admitted-LENT loan books shares — and those are OWNED, paid
    /// to
    /// the loan at exit).
    function test_collateralBooksNoSupplyShares() public {
        SideView memory before = pair.sideView(false); // token1 is the collateral side for a token0 loan
        (, uint128 collateral) = _openLoan(true, 5000e18, 40);
        SideView memory afterL = pair.sideView(false);

        assertGt(collateral, 0, "the loan posted collateral");
        assertEq(afterL.totalSupplyShares, before.totalSupplyShares, "collateral booked ZERO supply shares");
        assertEq(
            afterL.collateralBalance - before.collateralBalance, collateral, "collateral tracked only as raw custody"
        );
    }

    /// @notice The end-to-end collateral-yield leak: an attacker posts a large token1 collateral (via a token0 loan)
    /// while a token1 loan accrues interest, then would try to capture the collateral's share of that interest after it
    /// is realized. With collateral booking no shares, the whole realized interest raises the reserve suppliers' claim
    /// and stays owned by them — the physical token1 balance still fully covers the side's owed aggregate, and the
    /// attacker recovers only its raw collateral via repay (nothing extra).
    function test_collateralYieldOwnedBySuppliersAfterRealizedInterest() public {
        // victim borrows token1 (posts token0 collateral): this is the interest SOURCE — token1 borrower interest
        // will accrue into token1's supply index over the warp.
        _fund(victim, false, 5_000_000e18);
        (LoanId victimLoan,) = _openLoanAs(victim, false, 5000e18, 40);

        // attacker borrows a small token0 amount, posting a large token1 collateral onto the token1 side (a high
        // liquidation tick inflates the requirement) — an escrow that, booked as supply shares, would dilute
        // token1.totalSupplyShares and capture a slice of the victim's interest.
        _fund(attacker, true, 5_000_000e18);
        (LoanId attackerLoan, uint128 attackerCollateral) = _openLoanAs(attacker, true, 1000e18, 160);
        assertGt(attackerCollateral, 3000e18, "attacker posted a large token1 collateral");
        // this collateral books no supply shares, so it cannot dilute the collateral side.
        assertEq(pair.sideView(false).totalSupplyShares, 1_000_000e18, "collateral did not dilute supply shares");

        // a year passes; interest accrues on the token1 loan.
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        // the victim repays in full — realizing the accrued token1 interest into the pair's physical balance.
        _repay(victim, victimLoan, false);

        // with collateral booking no shares, the realized interest is fully owned by the real suppliers; the
        // attacker's collateral captured none of it. The physical token1 balance still covers the side's whole owed
        // aggregate (reserve claim − debt + dust + fees + collateral), so no realized interest is loose surplus.
        // Booked as shares, the collateral's slice of the ~year of interest (many token1) would leak out of the floor.
        SideView memory t1 = pair.sideView(false);
        uint256 reserveClaim1 = (uint256(t1.reserveShares) * t1.supplyIndex) / RAY;
        uint256 owed1 = reserveClaim1 - t1.totalBorrowed + t1.reserveDust + t1.protocolFeesAccumulated
            + t1.collateralBalance + t1.orderBalance;
        assertGe(
            token1.balanceOf(address(pair)),
            owed1,
            "realized token1 interest stays owned by suppliers (side fully backs its owed aggregate)"
        );

        // the attacker can still recover its raw collateral by repaying the small loan (nothing extra was extracted).
        _repay(attacker, attackerLoan, true);
    }

    /* ─────────────────────────── helpers
    ─────────────────────────── */

    function _zeroSwapFees() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        _zeroFees(pairs);
    }

    /// @dev Fund + approve `who` for the collateral token of an `isToken0` loan (token1 collateral for a token0 loan).
    function _fund(address who, bool isToken0, uint256 amount) internal {
        MockERC20 collat = isToken0 ? token1 : token0;
        collat.mint(who, amount);
        vm.prank(who);
        collat.approve(address(pair), type(uint256).max);
    }

    function _openLoan(bool isToken0, uint128 amount, int16 extraTicks)
        internal
        returns (LoanId loanId, uint128 collateral)
    {
        address who = isToken0 ? attacker : victim;
        _fund(who, isToken0, 5_000_000e18);
        return _openLoanAs(who, isToken0, amount, extraTicks);
    }

    /// @dev Open a loan of `amount` on the `isToken0` side for `who`, picking a liquidation tick above the current
    /// tick (mirrors the contract's price→tick conversion so the borrow validates).
    function _openLoanAs(address who, bool isToken0, uint128 amount, int16 extraTicks)
        internal
        returns (LoanId loanId, uint128 collateral)
    {
        pair.updateState();
        int24 liqTick = _liqTick(isToken0, extraTicks);
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: who,
            to: who,
            callbackData: ""
        });
        vm.prank(who);
        (loanId, collateral) = pair.borrowTracked(bp);
    }

    /// @dev A liquidation tick above the current tick for an `isToken0` loan (mirrors the contract's price→tick).
    function _liqTick(bool isToken0, int16 extraTicks) internal view returns (int24) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 mult = isToken0
            ? IUniPoolPair(address(pair)).getInterestMultiplier0()
            : IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(isToken0);
        // borrowed-token price in collateral units (token1/token0 for a token0 loan, and vice versa).
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, mult, yieldAcc, true);
        return currentTick + IUniPoolPair(address(pair)).getTickBuffer() + extraTicks;
    }

    function _repay(address who, LoanId loanId, bool isToken0) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 mult = isToken0
            ? IUniPoolPair(address(pair)).getInterestMultiplier0()
            : IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, mult);
        MockERC20 borrowed = isToken0 ? token0 : token1;
        borrowed.mint(who, amountToRepay + 1e18);
        vm.startPrank(who);
        borrowed.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(address(factory));
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}
