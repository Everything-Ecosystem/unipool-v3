// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LiquidationResult, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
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

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

/// @notice The burn's post-shrink fence: a voluntary burn never commits an unpriceable curve that harms whoever
/// stays. A proportional shrink preserves the curve's classification only in real arithmetic, so the fence must
/// test the committed integer state for BOTH terminals.
contract UniPoolPairBurnPostStateFenceTest is Test {
    enum Status {
        Priced,
        OutOfRatio,
        OutOfBounds
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0110);

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    uint8 internal dec0;
    uint8 internal dec1;

    function setUp() public {
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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
    }

    function _deployPair(uint8 decimals0, uint8 decimals1, uint256 whole0, uint256 whole1) internal {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        (dec0, dec1) = (decimals0, decimals1);
        token0.setDecimals(decimals0);
        token1.setDecimals(decimals1);
        uint128 genesis0 = uint128(whole0 * 10 ** decimals0);
        uint128 genesis1 = uint128(whole1 * 10 ** decimals1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);

        token0.mint(trader, 1e36);
        token1.mint(trader, 1e36);
        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _status() internal view returns (Status status_) {
        status_ = Status(pair.getCurveStatus());
    }

    function _trySwapToken1In(uint128 amountIn) internal returns (bool ok_) {
        vm.prank(trader);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
    }

    function _tryBurn(uint256 lpAmount) internal returns (bool ok_, bytes4 selector_) {
        vm.prank(lp);
        try pair.burn(lpAmount, lp) returns (uint128, uint128) {
            ok_ = true;
        } catch (bytes memory reason) {
            selector_ = bytes4(reason);
        }
    }

    /// @dev Opens a HEALTHY loan (100 ticks of headroom past the buffer) whose debt the lent escrow alone covers on
    /// the full reserve: the budgeted cap counts that escrow only up to the lend budget the burn leaves.
    function _openEscrowCoveredLoan(bool isToken0) internal returns (LoanId loanId_) {
        DecimalMockERC20 lent = isToken0 ? token0 : token1;
        uint8 lentDecimals = isToken0 ? dec0 : dec1;
        uint128 lendAmount = uint128((isToken0 ? 10_000 : 5) * 10 ** lentDecimals);
        lent.mint(owner, lendAmount);
        lent.approve(address(pair), type(uint256).max);
        pair.lendAssets(isToken0, lendAmount, address(0));

        int24 tick;
        if (isToken0) {
            (, uint256 priceSell) = pair.getPriceBand();
            tick = pair.calcTickAtPrice(WAD * WAD / priceSell, pair.getInterestMultiplier0(), RAY, true);
        } else {
            (uint256 priceBuy,) = pair.getPriceBand();
            tick = pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
        }
        // resolved BEFORE the prank: a view call inside the borrow arguments would consume it
        int24 liquidationTick = tick + pair.getTickBuffer() + 100;
        vm.prank(trader);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: uint128((isToken0 ? 2000 : 1) * 10 ** lentDecimals),
                    liquidationTick: liquidationTick,
                    maxCollateralIn: type(uint128).max
                }),
                owner: trader,
                to: trader,
                callbackData: ""
            })
        );
    }

    function _assertFullExitRefusedUnderAnEscrowCoveredLoan(bool isToken0Loan) internal {
        LoanId loanId = _openEscrowCoveredLoan(isToken0Loan);
        uint256 balance = lpOf(address(pair)).balanceOf(lp);

        uint256 snapshot = vm.snapshotState();
        (bool ok, bytes4 selector) = _tryBurn(balance);
        assertFalse(ok, "the lock slice's lend budget no longer carries the debt");
        assertEq(selector, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, "refused by the budgeted cap");
        vm.revertToStateAndDelete(snapshot);

        (ok,) = _tryBurn(balance / 2);
        assertTrue(ok, "an ordinary partial burn stays allowed");
        assertEq(uint256(_status()), uint256(Status.Priced), "and leaves the curve priced");

        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertEq(res.liquidatedTicks0 + res.liquidatedTicks1, 0, "nothing is due");
        assertTrue(pair.getIsLoanActive(loanId), "the healthy loan survives");
    }

    function test_burn_atTheRatioEdgeNeverCommitsOutOfRatio() public {
        _deployPair(18, 18, 2700, 2700);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);

        // drive the curve onto the x/D-band edge: the largest token1-in swap the pair still accepts
        uint128 accepted = 1e15;
        uint128 refused = 1e30;
        while (refused - accepted > 1) {
            uint128 mid = accepted + (refused - accepted) / 2;
            uint256 probe = vm.snapshotState();
            bool ok = _trySwapToken1In(mid);
            vm.revertToStateAndDelete(probe);
            if (ok) accepted = mid;
            else refused = mid;
        }
        assertTrue(_trySwapToken1In(accepted), "the edge swap lands");
        assertEq(uint256(_status()), uint256(Status.Priced), "the edge state is still priced");

        // near-total burns from the edge, one LP wei apart: the integer solve is homogeneous only to a few wei, so
        // some of these shrinks classify OutOfRatio — the fence refuses exactly those and admits their neighbours
        uint256 balance = lpOf(address(pair)).balanceOf(lp);
        uint256 base = balance - balance / 1000;
        uint256 admitted;
        uint256 fenced;
        for (uint256 i; i < 400; ++i) {
            uint256 snapshot = vm.snapshotState();
            (bool ok, bytes4 selector) = _tryBurn(base + i);
            if (ok) {
                assertTrue(_status() != Status.OutOfRatio, "a burn that succeeds never commits OutOfRatio");
                ++admitted;
            } else {
                assertEq(selector, IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector, "only the fence refuses");
                ++fenced;
            }
            vm.revertToStateAndDelete(snapshot);
        }
        assertGt(fenced, 0, "non-vacuity: the window must hold a shrink that classifies OutOfRatio (re-tune it)");
        assertGt(admitted, fenced, "the exit stays open: a neighbouring amount always burns");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_fullExitUnderAnEscrowCoveredToken1LoanRevertsOnTheBudgetedCap() public {
        _deployPair(6, 18, 2_000_000, 1000);
        _assertFullExitRefusedUnderAnEscrowCoveredLoan(false);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_fullExitUnderAnEscrowCoveredToken0LoanRevertsOnTheBudgetedCap() public {
        _deployPair(18, 6, 2_000_000, 1000);
        _assertFullExitRefusedUnderAnEscrowCoveredLoan(true);
    }

    function test_burn_loanFreeLastLpExitLeavesAMixedDecimalsPairThatReEnters() public {
        _deployPair(6, 18, 2_000_000, 1000);
        (bool ok,) = _tryBurn(lpOf(address(pair)).balanceOf(lp));
        assertTrue(ok, "the last LP of a loan-free pair always exits: nobody stays behind to be fenced in");
        assertEq(uint256(_status()), uint256(Status.OutOfBounds), "the lock slice is in ratio, below the scale floor");

        (uint256 basis0, uint256 basis1) = pair.previewMintBasis();
        assertGe(
            FixedPointMathLib.min(basis0, basis1), PairConstants.LOCK_RAW_UNITS, "both sides keep the lock's raw units"
        );
        uint256 scale = 1e8;
        token0.mint(trader, basis0 * scale);
        token1.mint(trader, basis1 * scale);
        vm.prank(trader);
        pair.mint(uint128(basis0 * scale), uint128(basis1 * scale), trader, "");
        assertEq(uint256(_status()), uint256(Status.Priced), "a proportional re-entry prices the pair again");
    }
}
