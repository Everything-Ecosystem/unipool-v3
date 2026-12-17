// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LiquidationResult } from "../../src/UniPoolTypes.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { ExitSizerProjectionBase } from "./UniPoolPairExitSizerProjection.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairLentCollateralSeizureSizersTest is ExitSizerProjectionBase {
    using FixedPointMathLib for uint256;

    uint128 internal constant SUPPLIED1 = 300_000e18;
    uint256 internal constant T0_TARGET_BPS = 6000;
    uint256 internal constant T1_TARGET_BPS = 9000;
    int16 internal constant T1_MARGIN = 40;
    uint32 internal constant HOT_T0_RATE_BPS = 20_000;
    uint256 internal constant DUE_WARP = 60 days;

    address internal shortSeller = address(0x5E11);

    function _lend1(address who, uint128 amount) internal {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.lendAssets(false, amount, address(0));
        vm.stopPrank();
    }

    function _lendEveryLadderCollateral() internal {
        vm.startPrank(borrower);
        for (uint256 i; i < t0Loans.length; ++i) {
            pair.lendCollateral(t0Loans[i]);
        }
        vm.stopPrank();
    }

    function _ladderBorrowT1(address who, uint256 targetBps) internal returns (uint256 reached_) {
        token0.mint(who, 1_000_000_000e18);
        vm.prank(who);
        token0.approve(address(pair), type(uint256).max);
        for (uint256 j; j < 48; ++j) {
            BorrowParams memory bp = _token1BorrowParams(who, 0, T1_MARGIN + int16(int256(3 * j)));
            Ledger memory l = pair.ledger1();
            uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
            uint256 target = _v().getSideCap(false).fullMulDiv(targetBps, 10_000);
            if (gross >= target) break;
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(bp.loanParams.liquidationTick, false);
            uint256 room = FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), target - gross);
            if (room < 1e18) continue;
            bp.loanParams.amountOut = uint128(room);
            vm.prank(who);
            pair.borrowTracked(bp);
            reached_ += room;
        }
    }

    function _seedPendingLentCollateralSeizure() internal {
        _lend1(lender, SUPPLIED1);
        assertGt(_ladderBorrowT0(borrower, T0_TARGET_BPS), 0, "setup: the ladder placed no token0 borrow");
        _lendEveryLadderCollateral();
        assertGt(pair.ledger1().lentCollatTotal, 0, "setup: no token1 collateral is lent");
        assertGt(_ladderBorrowT1(shortSeller, T1_TARGET_BPS), 0, "setup: the ladder placed no token1 borrow");
        _setToken0BaseRate(HOT_T0_RATE_BPS);
        vm.warp(vm.getBlockTimestamp() + DUE_WARP);
        pair.updateState();
        _assertCascadeIsPending("lent-collateral seizure");
        uint256 snap = vm.snapshotState();
        LiquidationResult memory res = pair.liquidate();
        vm.revertToState(snap);
        assertGt(res.totalLentCollateral1, 0, "setup: the pending walk seizes no lent token1 collateral");
    }

    function _settledByOneLiquidate() internal returns (LiquidationResult memory res_) {
        res_ = pair.liquidate();
        (uint256 previewed0, uint256 previewed1) = _v().previewReserves();
        assertEq(previewed0, pair.ledger0().pricingReserve, "one liquidate left token0 work behind");
        assertEq(previewed1, pair.ledger1().pricingReserve, "one liquidate left token1 work behind");
    }

    function _doorTakesShares1(uint128 shares) internal returns (bool ok_) {
        if (shares == 0) return false;
        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        try pair.unlendShares(false, shares, address(0)) returns (uint256, uint128) {
            ok_ = true;
        } catch { }
        vm.revertToState(snap);
    }

    function _doorTakesAssets1(uint128 assets) internal returns (bool ok_) {
        if (assets == 0) return false;
        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        try pair.unlendAssets(false, assets, address(0)) returns (uint128, uint128) {
            ok_ = true;
        } catch { }
        vm.revertToState(snap);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_token1MatchesTheDoorWhileALentCollateralSeizureIsPending() public {
        _seedPendingLentCollateralSeizure();
        (, uint128 held,) = _v().getSupplyPosition(lender, false);
        uint128 quoted = _v().getMaxUnlendShares(lender, false);
        assertGt(quoted, 0, "the sizer quotes no token1 exit");
        assertLt(quoted, held, "the exit gates never bound: the boundary probe is vacuous");
        assertTrue(_doorTakesShares1(quoted), "the door refused the share quote");
        assertFalse(_doorTakesShares1(quoted + 1), "the door accepted one share past the quote");

        _settledByOneLiquidate();
        assertEq(_v().getMaxUnlendShares(lender, false), quoted, "the share quote moved across the seizure it models");
        _assertSolvent("shares");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_token1MatchesTheDoorWhileALentCollateralSeizureIsPending() public {
        _seedPendingLentCollateralSeizure();
        (, uint128 held, uint256 value) = _v().getSupplyPosition(lender, false);
        assertGt(held, 0, "setup: the lender holds no token1 shares");
        uint128 quoted = _v().getMaxUnlendAssets(lender, false);
        assertGt(quoted, 0, "the sizer quotes no token1 withdrawal");
        assertLt(quoted, value, "the exit gates never bound: the boundary probe is vacuous");
        assertTrue(_doorTakesAssets1(quoted), "the door refused the asset quote");
        assertFalse(_doorTakesAssets1(quoted + 1), "the door accepted one wei past the asset quote");

        _settledByOneLiquidate();
        assertEq(_v().getMaxUnlendAssets(lender, false), quoted, "the asset quote moved across the seizure it models");
        _assertSolvent("assets");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getLentExitCapacity_token1MatchesItsValueOnceTheSeizureSettles() public {
        _seedPendingLentCollateralSeizure();
        uint256 quoted = _v().getLentExitCapacity(false);

        _settledByOneLiquidate();
        assertEq(_v().getLentExitCapacity(false), quoted, "getLentExitCapacity moved across the seizure it models");
        _assertSolvent("capacity");
    }
}
