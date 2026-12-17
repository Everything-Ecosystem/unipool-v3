// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairBackingSurplusFixture } from "./UniPoolPairBackingSurplusInvariant.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

/// @title The liquidation clamp must not park `frontedYield` above the basis every ADMISSION is sized against: one wei
/// over, and the repay CAP leg would cash that wei out with no matching `pricingReserve` impairment.
/// @dev Meters are the backing-surplus rig's own (`_X`, `_S`, `_check`); nothing is re-derived here.
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairUnwindFrontImpairmentTest is UniPoolPairBackingSurplusFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant REPAY_SIZE = 1_000_000_010_713_339;

    function _suDown(bool isT0) internal view returns (uint256) {
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        return l.scaledBorrow.fullMulDiv(l.interestMultiplier, RAY).zeroFloorSub(l.totalBorrowed)
            .zeroFloorSub(l.unrealizedInterestCut);
    }

    function _suUp(bool isT0) internal view returns (uint256) {
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        if (l.totalBorrowed == 0) return 0;
        return l.scaledBorrow.fullMulDivUp(l.interestMultiplier, RAY).zeroFloorSub(l.totalBorrowed)
            .zeroFloorSub(l.unrealizedInterestCut);
    }

    function _front(bool isT0) internal view returns (uint256) {
        return uint256(isT0 ? pair.ledger0().frontedYield : pair.ledger1().frontedYield);
    }

    /// @dev INV-FRONT-CAP: no writer may leave the front above the DOWN basis every admission is sized against
    /// ({UniPoolPairClaim.frontableCeiling}'s `receivable`). This is exactly the quantity
    /// {UniPoolPairRepay._unwindFront}'s CAP leg re-clamps to, so `F <= SU_down` is what makes its `tb != 0` arm
    /// write off nothing.
    function _checkFrontCap(bool isT0, string memory where) internal view {
        assertLe(_front(isT0), _suDown(isT0), string.concat("INV-FRONT-CAP ", isT0 ? "token0 @" : "token1 @", where));
    }

    /// @dev The ladder: ALL public calls, REAL accrual only — `setInterestRates` is never touched and
    /// `forceSupplyIndex` is never called, so the index moves because real borrows accrue across real warps.
    function _ladder() internal {
        _openRegime();
        _fund();
        vm.prank(supplier);
        pair.lendAssets(true, 200e18, address(0));
        for (uint256 i; i < 4; i++) {
            _tryBorrowToken0(20e18, 5, false);
        }
        _tryBorrowToken0(3e18, 400, false);
        _tryBorrowToken0(3e18, 420, false);
        for (uint256 i; i < 83; i++) {
            vm.warp(vm.getBlockTimestamp() + 30 days);
            pair.updateState();
        }
        for (uint256 i; i < 40; i++) {
            (uint128 raw,,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
            if (raw == 0) break;
            vm.prank(supplier);
            try pair.unlendAssets(true, raw, address(0)) { } catch { }
            (uint128 rawAfter,,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
            if (rawAfter == raw) {
                vm.prank(supplier);
                try pair.unlendAssets(true, raw / 2 + 1, address(0)) { }
                catch {
                    break;
                }
                (uint128 r2,,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
                if (r2 == raw) break;
            }
        }
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
    }

    function _repay0(uint256 idx, uint128 amount) internal returns (bool ok_, Unwound[] memory unwound_) {
        LoanInfo memory ln = IUniPoolPair(address(pair)).getLoan(loans[idx]);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        token0.mint(ln.owner, Repay._calcAmountToRepay(ln.scaledDebt, m0) + 100e18);
        vm.prank(ln.owner);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        vm.prank(ln.owner);
        RepayParams memory lbRepay1 = RepayParams({
            loanId: loans[idx],
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay1, LoanBook.batchOf(address(pair), lbRepay1.loanId)) returns (
            bool, uint256, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            ok_ = true;
            unwound_ = _decodeUnwound(vm.getRecordedLogs());
        } catch {
            unwound_ = new Unwound[](0);
        }
    }

    function test_liquidationWriteDown_clampsFrontToTheAdmissionBasis() public {
        _ladder();
        _check("pre-liquidation");
        pair.liquidate();
        assertEq(_suUp(true) - _suDown(true), 1, "the two bases genuinely disagree here (sb*M/RAY is fractional)");
        assertEq(_front(true), _suDown(true), "the retained front sits ON the admission basis, not one wei above");
        _checkFrontCap(true, "post-liquidation");
        _checkFrontCap(false, "post-liquidation");
        _check("post-liquidation");
    }

    function test_repayAfterLiquidation_capLegNeverWritesOffUnimpaired() public {
        _ladder();
        pair.liquidate();
        int256 xPre = _X(true);
        (bool ok, Unwound[] memory u) = _repay0(4, REPAY_SIZE);
        assertTrue(ok, "the sized repay executed");
        for (uint256 i; i < u.length; i++) {
            assertFalse(u[i].isLoss, "the repay CAP leg wrote off nothing");
        }
        assertGe(_X(true), int256(0), "X0 never goes negative");
        assertEq(_X(true), xPre, "X0 is conserved across the repay");
        _checkFrontCap(true, "post-repay");
        _check("post-wedge");
    }

    /// @dev The scan the issue's repay size came out of: roughly half the sizes land `D - A == 0` and, before the
    /// fix, wrote off the parked wei. After it, no size anywhere in the band reaches a CAP-leg write-off.
    function test_repaySizeScan_noSizeReachesTheCapLeg() public {
        _ladder();
        pair.liquidate();
        uint256 losses;
        uint256 executed;
        for (uint256 k; k < 60; k++) {
            uint256 snap = vm.snapshotState();
            (bool ok, Unwound[] memory u) = _repay0(4, uint128(REPAY_SIZE - 30 + k));
            if (ok) {
                executed++;
                for (uint256 i; i < u.length; i++) {
                    if (u[i].isLoss) losses++;
                }
                assertGe(_X(true), int256(0), "X0 never goes negative for any repay size in the band");
            }
            vm.revertToState(snap);
        }
        console2.log("repay sizes executed", executed, "CAP-leg write-offs", losses);
        assertGt(executed, 50, "the scan actually executed repays");
        assertEq(losses, 0, "no repay size in the band reaches a CAP-leg write-off");
    }

    /// @dev INV-FRONT-CAP under the full randomized driver: after EVERY public action on both sides.
    /// forge-config: default.fuzz.runs = 300
    function testFuzz_frontNeverExceedsTheAdmissionBasis(uint256 seed) public {
        rnd = seed;
        _openRegime();
        _fund();
        if (seed % 2 == 0) {
            _setBorrowLimit(9999);
            _setLendBorrow(10_000);
        }
        _checkFrontCap(true, "genesis");
        _checkFrontCap(false, "genesis");
        for (uint256 step; step < 22; step++) {
            _act(_next(24));
            _checkFrontCap(true, "step");
            _checkFrontCap(false, "step");
            _check("step");
        }
    }

    /// @dev A meter, asserted only on what must NOT move.
    function test_measure_liquidationSideEffects() public {
        _ladder();
        Ledger memory pre = pair.ledger0();
        uint256 capPre = IUniPoolPair(address(pair)).getSideCap(true);
        vm.recordLogs();
        pair.liquidate();
        Unwound[] memory u = _decodeUnwound(vm.getRecordedLogs());
        uint256 liqLoss;
        for (uint256 i; i < u.length; i++) {
            if (u[i].isLoss && u[i].isToken0) liqLoss += u[i].unwound;
        }
        Ledger memory post = pair.ledger0();
        console2.log("MEASURE frontLoss(token0)", liqLoss);
        console2.log("MEASURE fronted  pre/post", pre.frontedYield, post.frontedYield);
        console2.log("MEASURE pricingReserve pre/post", pre.pricingReserve, post.pricingReserve);
        console2.log("MEASURE reserveShares  pre/post", pre.reserveShares, post.reserveShares);
        console2.log("MEASURE totalSupplyShares pre/post", pre.totalSupplyShares, post.totalSupplyShares);
        console2.log("MEASURE reserveDust pre/post", pre.reserveDust, post.reserveDust);
        console2.log("MEASURE supplyIndex pre/post", pre.supplyIndex, post.supplyIndex);
        console2.log("MEASURE sideCap0 pre/post", capPre, IUniPoolPair(address(pair)).getSideCap(true));
        console2.log("MEASURE spotWad", pair.spotWad());
        console2.log("MEASURE lpTotalSupply", lpOf(address(pair)).totalSupply());
        console2.log("MEASURE X0/X1:");
        console2.logInt(_X(true));
        console2.logInt(_X(false));
        console2.log("MEASURE bal0", _bal(true), "reserved0", _reserved(true));
        uint256 b = lpOf(address(pair)).balanceOf(lp);
        uint256 t0Before = token0.balanceOf(lp);
        uint256 t1Before = token1.balanceOf(lp);
        vm.prank(lp);
        pair.burn(b / 4, lp);
        console2.log("MEASURE burn quarter -> token0", token0.balanceOf(lp) - t0Before);
        console2.log("MEASURE burn quarter -> token1", token1.balanceOf(lp) - t1Before);
        _check("post-burn");
    }

    /// @dev The CAP leg's OTHER arm: `totalBorrowed == 0` forces `capped = 0` regardless of the basis, so the
    /// clamp fix cannot reach it. Drives the side terminal by repaying every survivor and reports what the arm
    /// actually does to `X`.
    function test_terminalArm_lastRepayDrivesTotalBorrowedToZero() public {
        _ladder();
        pair.liquidate();
        uint256 losses;
        for (uint256 i = loans.length; i > 0; i--) {
            LoanInfo memory ln = IUniPoolPair(address(pair)).getLoan(loans[i - 1]);
            if (ln.owner == address(0) || ln.amount == 0) continue;
            (bool ok, Unwound[] memory u) = _repay0(i - 1, ln.amount);
            if (!ok) continue;
            for (uint256 j; j < u.length; j++) {
                if (u[j].isLoss && u[j].isToken0) losses += u[j].unwound;
            }
            console2.log("after repay of loan", i - 1);
            console2.log("  tb0", pair.ledger0().totalBorrowed, "fronted0", _front(true));
            console2.log("  X0:");
            console2.logInt(_X(true));
            _check("terminal-step");
        }
        console2.log("TERMINAL tb0", pair.ledger0().totalBorrowed, "fronted0", _front(true));
        console2.log("TERMINAL CAP-leg losses", losses);
        console2.log("TERMINAL X0:");
        console2.logInt(_X(true));
        assertEq(pair.ledger0().totalBorrowed, 0, "the side really went terminal");
        assertGe(_X(true), int256(0), "X0 never goes negative through the terminal arm");
    }
}
