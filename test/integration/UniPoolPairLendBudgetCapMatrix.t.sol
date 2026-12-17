// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, InterestParams, LoanId, LoanInfo, MoveLoanTickParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { CapacityContextSpy } from "../utils/CapacityContextSpy.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairLendBudgetFixture } from "./UniPoolPairLendBudgetFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLendBudgetCapMatrixTest is UniPoolPairLendBudgetFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant PAST_BUDGET = 1;
    uint256 internal constant WITH_DEBT = 2;
    uint256 internal constant OVER_CAP = 4;
    uint256 internal constant FULL_CAP = 8;
    uint256 internal constant MEASURED = 16;
    uint256 internal constant PROVED = 32;
    uint256 internal constant LADDER_STEPS = 30;
    uint256 internal constant LENT = 1500e18;

    struct Tally {
        uint256 combos;
        uint256 pastBudget;
        uint256 withDebt;
        uint256 overCap;
        uint256 fullCap;
        uint256 measured;
        uint256 proved;
    }

    function _sweep(function(Combo memory) internal returns (uint256) prop) internal returns (Tally memory t_) {
        for (uint256 curve; curve < CURVES; ++curve) {
            _open(curve);
            for (uint256 k; k < FACTORS * LEND_BORROWS; ++k) {
                Combo memory c = Combo({ curve: curve, factor: _factorAt(k), lendBorrow: _lendBorrowAt(k / FACTORS) });
                uint256 snap = vm.snapshotState();
                _configure(c);
                uint256 flags = prop(c);
                vm.revertToStateAndDelete(snap);
                ++t_.combos;
                if (flags & PAST_BUDGET != 0) ++t_.pastBudget;
                if (flags & WITH_DEBT != 0) ++t_.withDebt;
                if (flags & OVER_CAP != 0) ++t_.overCap;
                if (flags & FULL_CAP != 0) ++t_.fullCap;
                if (flags & MEASURED != 0) ++t_.measured;
                if (flags & PROVED != 0) ++t_.proved;
            }
        }
    }

    function _log(Tally memory t) internal {
        emit log_named_uint("combos", t.combos);
        emit log_named_uint("lent past the budget", t.pastBudget);
        emit log_named_uint("with debt", t.withDebt);
        emit log_named_uint("debt over the counted cap", t.overCap);
        emit log_named_uint("debt at the full counted cap", t.fullCap);
        emit log_named_uint("measured", t.measured);
        emit log_named_uint("proved against the whole lent total", t.proved);
    }

    function _flags(bool isToken0) internal view returns (uint256 flags_) {
        Ledger memory l = _ledger(isToken0);
        uint256 gross = _gross(isToken0);
        uint256 cap = pair.committedSideCap(isToken0);
        if (_lentTotal(l) > _budget(isToken0, l)) flags_ |= PAST_BUDGET;
        if (gross != 0) flags_ |= WITH_DEBT;
        if (gross > cap) flags_ |= OVER_CAP;
        if (gross != 0 && gross == cap) flags_ |= FULL_CAP;
    }

    function _seedDebt(Combo memory c, uint256 lent, uint256 debtBps) internal {
        _lendPast(supplier, true, lent, MAX_FACTOR);
        uint256 target = _p().getSideCap(true).fullMulDiv(debtBps, BPS);
        if (target != 0) _ladder(true, target, LADDER_STEPS);
        _setFactor(true, c.factor);
    }

    function _assertCountedCap(Combo memory c, string memory name) internal view {
        Ledger memory l = pair.ledger0();
        uint256 cap = _p().getSideCap(true);
        assertEq(cap, pair.committedSideCap(true), string.concat(name, ": the view is the committed cap"));
        assertEq(cap, _capOf(l, c.factor), string.concat(name, ": the cap counts the lent up to the budget"));
        assertLe(cap, _capOf(l, MAX_FACTOR), string.concat(name, ": never above the whole lent total's cap"));
        if (_lentTotal(l) <= _budget(true, l)) {
            assertEq(cap, _capOf(l, MAX_FACTOR), string.concat(name, ": within the budget the whole lent counts"));
        }
    }

    function _assertBorrowDoorReadsTheCap(string memory name) internal {
        uint256 cap = _p().getSideCap(true);
        uint256 headroom = cap.zeroFloorSub(_gross(true));
        int24 tick = _liqTick(true, 60);
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _tryBorrow(true, headroom + 1, tick);
        vm.revertToState(snap);
        assertFalse(ok, string.concat(name, ": a borrow one past the headroom is refused"));
        assertEq(
            err, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector, string.concat(name, ": by the side gate")
        );
        if (headroom != 0) {
            (ok, err) = _tryBorrow(true, headroom, tick);
            vm.revertToState(snap);
            assertTrue(
                ok || err != IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector,
                string.concat(name, ": the side gate admits the headroom itself")
            );
        }
        vm.deleteStateSnapshot(snap);
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick, true);
        assertLe(onTick, headroom, string.concat(name, ": the tick preview is clamped by the cap"));
        assertLe(inRange, headroom, string.concat(name, ": the range preview is clamped by the cap"));
        assertEq(_spyCtx(true, tick).sideCap, cap, string.concat(name, ": the capacity model reads the cap"));
    }

    function _assertDoorSpyReadsTheCap(string memory name) internal {
        uint256 cap = _p().getSideCap(true);
        uint256 headroom = cap.zeroFloorSub(_gross(true));
        int24 tick = _liqTick(true, 60);
        uint256 snap = vm.snapshotState();
        factory.setCapacityModel(address(new CapacityContextSpy(tick)), _pairs());
        bool reached;
        BorrowParams memory bp = _borrowParams(true, FixedPointMathLib.max(headroom, 1), tick);
        vm.prank(borrower);
        try pair.borrow(bp) { }
        catch (bytes memory ret) {
            if (bytes4(ret) == CapacityContextSpy.CapturedBorrow.selector) {
                assertEq(_decodeCtx(ret).sideCap, cap, string.concat(name, ": the door hands the model the cap"));
                reached = true;
            }
        }
        vm.revertToStateAndDelete(snap);
        assertTrue(reached || headroom < 1e15, string.concat(name, ": the door reached the model"));
    }

    function _assertLowerMoveReadsTheCap(string memory name) internal {
        if (loans.length == 0) return;
        LoanId id = loans[loans.length - 1];
        LoanInfo memory loan = _p().getLoan(id);
        if (loan.owner == address(0)) return;
        MoveLoanTickParams memory move = MoveLoanTickParams({
            loanId: id, tick: loan.tick - 1, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
        bool over = _gross(true) > _p().getSideCap(true);
        uint256 snap = vm.snapshotState();
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.prank(borrower);
        try pair.moveLoanTick(move, batch) {
            assertFalse(over, string.concat(name, ": a lower move over the cap is refused"));
        } catch (bytes memory e) {
            if (bytes4(e) == IUniPoolPairCore.UniPoolPairInvalidTick.selector) {
                vm.revertToStateAndDelete(snap);
                return;
            }
            if (over) {
                assertEq(
                    bytes4(e),
                    IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector,
                    string.concat(name, ": a lower move over the cap is refused by the side gate")
                );
            } else {
                assertTrue(
                    bytes4(e) != IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector,
                    string.concat(name, ": a lower move within the cap passes the side gate")
                );
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertLentExitReadsTheCap(string memory name) internal {
        (uint128 raw, uint128 held,) = _p().getSupplyPosition(supplier, true);
        uint256 gross = _gross(true);
        uint256 cap = _p().getSideCap(true);
        uint256 snap = vm.snapshotState();
        if (gross > cap) {
            vm.prank(supplier);
            try pair.unlendShares(true, held / 3 + 1, address(0)) {
                assertTrue(false, string.concat(name, ": no lent exit passes over the cap"));
            } catch (bytes memory e) {
                assertTrue(
                    bytes4(e) == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                        || bytes4(e) == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                    string.concat(name, ": the lent exit is refused over the cap, by its liquidity or capacity gate")
                );
            }
            assertEq(_p().getLentExitCapacity(true), 0, string.concat(name, ": the exit sizer reads no room"));
            vm.revertToStateAndDelete(snap);
            return;
        }
        Ledger memory l = pair.ledger0();
        uint256 excess = _lentTotal(l) - _counted(true, l);
        uint256 maxAssets = _p().getMaxUnlendAssets(supplier, true);
        assertGe(maxAssets, FixedPointMathLib.min(excess, raw), string.concat(name, ": the lent past the budget exits"));
        if (excess != 0) {
            vm.prank(supplier);
            pair.unlendAssets(true, uint128(FixedPointMathLib.min(excess, raw)), address(0));
            assertEq(_p().getSideCap(true), cap, string.concat(name, ": its exit leaves the cap where it was"));
            vm.revertToState(snap);
        }
        if (maxAssets != 0) {
            vm.prank(supplier);
            pair.unlendAssets(true, uint128(maxAssets), address(0));
            assertLe(_gross(true), pair.committedSideCap(true), string.concat(name, ": the sized exit keeps the cap"));
            _check(name);
            vm.revertToState(snap);
        }
        (,, uint256 value) = _p().getSupplyPosition(supplier, true);
        if (maxAssets < value) {
            vm.prank(supplier);
            try pair.unlendAssets(true, uint128(maxAssets + 1), address(0)) {
                assertTrue(false, string.concat(name, ": one past the sized exit is refused"));
            } catch { }
        }
        uint256 exitCap = _p().getLentExitCapacity(true);
        if (exitCap != 0 && exitCap != type(uint256).max) {
            vm.revertToState(snap);
            vm.prank(supplier);
            try pair.unlendAssets(true, uint128(FixedPointMathLib.min(exitCap, raw)), address(0)) { }
            catch (bytes memory e) {
                assertTrue(
                    bytes4(e) != IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                    string.concat(name, ": the exit sizer never over-quotes the capacity gate")
                );
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertBurnReadsTheCap(string memory name) internal {
        if (_gross(true) <= _p().getSideCap(true)) return;
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _burnLp(100);
        assertFalse(ok, string.concat(name, ": a burn over the cap is refused"));
        assertEq(err, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, string.concat(name, ": by the cap"));
        vm.revertToStateAndDelete(snap);
    }

    function _assertFrontAndRateReadTheCap(string memory name) internal view {
        uint256 cap = pair.committedSideCap(true);
        uint256 gross = _gross(true);
        assertLe(pair.frontableCeilingOf(true), cap.zeroFloorSub(gross), string.concat(name, ": the front envelope"));
        assertEq(
            _rate(true), State._calcInterestRate(gross, cap, _params(true)), string.concat(name, ": the rate's cap")
        );
    }

    function _propOneCap(Combo memory c) internal returns (uint256 flags_) {
        string memory name = _name(c);
        _seedDebt(c, LENT, 7000);
        flags_ = _flags(true);
        _assertCountedCap(c, name);
        _assertFrontAndRateReadTheCap(name);
        _assertBorrowDoorReadsTheCap(name);
        _assertDoorSpyReadsTheCap(name);
        _assertLowerMoveReadsTheCap(name);
        _assertBurnReadsTheCap(name);
        _assertLentExitReadsTheCap(name);
        _check(name);
    }

    function test_matrix_everyGateReadsTheCountedCap() public {
        Tally memory t = _sweep(_propOneCap);
        _log(t);
        assertEq(t.combos, CURVES * FACTORS * LEND_BORROWS);
        assertGe(t.pastBudget, 10 * 3 * LEND_BORROWS, "the lent sits past the budget at every factor under it");
        assertGe(t.withDebt, 9 * FACTORS * LEND_BORROWS, "every curve but the ceiling carries debt");
        assertGe(t.overCap, 50, "the factor cut leaves the debt over the cap");
    }

    function _propCountedLentAddsNothingPastTheBudget(Combo memory c) internal returns (uint256 flags_) {
        string memory name = _name(c);
        _lendPast(supplier, true, LENT, c.factor);
        flags_ = _flags(true);
        Ledger memory l = pair.ledger0();
        uint256 cap = _p().getSideCap(true);
        uint256 counted = _counted(true, l);
        uint256 excess = _lentTotal(l) - counted;
        if (excess != 0) {
            vm.prank(supplier);
            pair.unlendAssets(true, uint128(excess), address(0));
            assertEq(_p().getSideCap(true), cap, string.concat(name, ": the lent past the budget adds no capacity"));
            assertEq(_lentTotal(pair.ledger0()), counted, string.concat(name, ": the lent total is the budget"));
        }
        if (counted >= 1e18 && c.lendBorrow != 0) {
            vm.prank(supplier);
            pair.unlendAssets(true, 1e18, address(0));
            assertLt(_p().getSideCap(true), cap, string.concat(name, ": the lent within the budget adds capacity"));
        }
        _check(name);
    }

    function test_matrix_lentPastTheBudgetAddsNoCapacity() public {
        Tally memory t = _sweep(_propCountedLentAddsNothingPastTheBudget);
        _log(t);
        assertEq(t.pastBudget, CURVES * 3 * LEND_BORROWS, "past the budget at factors 0, 0.5 and 1");
    }

    function _propDebtFreeBurn(Combo memory c) internal returns (uint256 flags_) {
        string memory name = _name(c);
        _lendPast(supplier, true, LENT, c.factor);
        uint256 lentBefore = _lentTotal(pair.ledger0());
        uint16[3] memory sizes = [uint16(5000), 9000, 9900];
        for (uint256 i; i < sizes.length; ++i) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes4 err) = _burnLp(sizes[i]);
            assertTrue(ok, string.concat(name, ": a debt-free burn passes ", vm.toString(uint32(err))));
            flags_ |= _flags(true);
            assertEq(_lentTotal(pair.ledger0()), lentBefore, string.concat(name, ": and leaves the lent principal"));
            _assertCountedCap(c, name);
            _check(name);
            vm.revertToStateAndDelete(snap);
        }
    }

    function test_matrix_debtFreeBurnAlwaysPasses() public {
        Tally memory t = _sweep(_propDebtFreeBurn);
        _log(t);
        assertGe(t.pastBudget, CURVES * 4 * LEND_BORROWS, "the burn leaves the lent past the shrunk budget");
    }

    function _burnPasses(uint256 lpAmount) internal returns (bool ok_, bytes4 err_) {
        uint256 snap = vm.snapshotState();
        vm.prank(lp);
        try pair.burn(lpAmount, lp) {
            ok_ = true;
        } catch (bytes memory e) {
            err_ = bytes4(e);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _capped(bytes4 err) internal pure returns (bool capped_) {
        capped_ = err == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector;
    }

    function _frontier() internal returns (uint256 lo_, uint256 hi_, bool found_) {
        hi_ = lpOf(address(pair)).balanceOf(lp);
        (, bytes4 err) = _burnPasses(hi_);
        if (!_capped(err)) return (hi_, hi_, false);
        while (hi_ - lo_ > 1) {
            uint256 mid = lo_ + (hi_ - lo_) / 2;
            (, err) = _burnPasses(mid);
            if (_capped(err)) hi_ = mid;
            else lo_ = mid;
        }
        found_ = true;
    }

    function _assertBurnFrontier(Combo memory c, string memory name) internal returns (bool found_, bool proved_) {
        uint256 gross = _gross(true);
        uint256 lo;
        uint256 hi;
        (lo, hi, found_) = _frontier();
        if (!found_) return (false, false);
        uint256 snap = vm.snapshotState();
        if (lo != 0) {
            vm.prank(lp);
            try pair.burn(lo, lp) {
                assertLe(
                    gross, pair.committedSideCap(true), string.concat(name, ": the last passing burn keeps the cap")
                );
            } catch { }
            vm.revertToState(snap);
        }
        _setFactor(true, MAX_FACTOR);
        vm.prank(lp);
        try pair.burn(hi, lp) {
            Ledger memory l = pair.ledger0();
            assertLt(_capOf(l, c.factor), gross, string.concat(name, ": the first refused burn drops the counted cap"));
            proved_ = true;
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _propBurnFrontier(Combo memory c) internal returns (uint256 flags_) {
        string memory name = _name(c);
        _seedDebt(c, LENT, 4000);
        flags_ = _flags(true);
        if (_gross(true) == 0 || flags_ & OVER_CAP != 0) {
            _assertBurnReadsTheCap(name);
            return flags_;
        }
        (bool found, bool proved) = _assertBurnFrontier(c, name);
        if (found) flags_ |= MEASURED;
        if (proved) flags_ |= PROVED;
    }

    function test_matrix_burnWithDebtRevertsExactlyAtTheCountedFrontier() public {
        Tally memory t = _sweep(_propBurnFrontier);
        _log(t);
        assertGe(t.measured, 150, "the frontier was bisected on most combos");
        assertGe(t.proved, 75, "the counted frontier sits under the whole lent total's on many combos");
    }

    function _assertLift(ICapacityModel model, ICapacityModel.BorrowCapacityContext memory ctx, uint256 bound_)
        internal
        view
        returns (bool measured_)
    {
        uint256 lifted = ctx.sideCap;
        uint256 reserveCap = uint256(ctx.curve.reserve0).mulDiv(ctx.borrowLimitBps, BPS);
        ctx.sideCap = reserveCap;
        try model.grossBorrowCapacity(ctx) returns (uint256 tickU, uint256 rangeU) {
            ctx.sideCap = lifted;
            (uint256 tickL, uint256 rangeL) = model.grossBorrowCapacity(ctx);
            assertLe(tickL * reserveCap, tickU * lifted, "the tick lift is the cap's");
            assertLe(rangeL * reserveCap, rangeU * lifted, "the range lift is the cap's");
            assertLe(tickL * ctx.borrowLimitBps * BPS, tickU * bound_ + tickU * bound_ / reserveCap + 1, "tick lift");
            assertLe(rangeL * ctx.borrowLimitBps * BPS, rangeU * bound_ + rangeU * bound_ / reserveCap + 1, "range");
            measured_ = tickU != 0;
        } catch {
            ctx.sideCap = lifted;
        }
    }

    function _propLift(Combo memory c) internal returns (uint256 flags_) {
        string memory name = _name(c);
        uint256[3] memory lents = [uint256(400e18), LENT, 50_000e18];
        for (uint256 i; i < lents.length; ++i) {
            uint256 snap = vm.snapshotState();
            _lendPast(supplier, true, lents[i], c.factor);
            flags_ |= _flags(true);
            ICapacityModel.BorrowCapacityContext memory ctx = _spyCtx(true, _liqTick(true, 12));
            assertEq(ctx.sideCap, _p().getSideCap(true), string.concat(name, ": the context carries the cap"));
            uint256 bl = ctx.borrowLimitBps;
            uint256 bound_ = bl * BPS + uint256(c.lendBorrow) * c.factor;
            uint256 reserveCap = uint256(ctx.curve.reserve0).mulDiv(bl, BPS);
            assertLe(ctx.sideCap * bl * BPS, (reserveCap + 1) * bound_, string.concat(name, ": the cap's own lift"));
            if (_assertLift(ICapacityModel(address(curveModel)), ctx, bound_)) flags_ |= MEASURED;
            vm.revertToStateAndDelete(snap);
        }
    }

    function test_matrix_capacityModelLiftStaysUnderTheBudgetedBound() public {
        Tally memory t = _sweep(_propLift);
        _log(t);
        assertGe(t.measured, 170, "the model answered a nonzero cap on most combos");
    }

    function _propFullCap(Combo memory c) internal returns (uint256 flags_) {
        string memory name = _name(c);
        _lendPast(supplier, true, LENT, c.factor);
        uint256 cap = _p().getSideCap(true);
        _ladder(true, cap, LADDER_STEPS);
        flags_ = _flags(true);
        if (flags_ & FULL_CAP == 0) return flags_;
        InterestParams memory params = _params(true);
        assertEq(_rate(true), State._calcInterestRate(1, 1, params), string.concat(name, ": the full-usage rate"));
        int24 tick = _liqTick(true, 60);
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick, true);
        assertEq(onTick + inRange, 0, string.concat(name, ": no borrow headroom at a full cap"));
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _tryBorrow(true, 1e15, tick);
        assertFalse(ok, string.concat(name, ": a borrow at a full cap is refused"));
        assertEq(err, IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector, string.concat(name, ": side gate"));
        vm.revertToState(snap);
        Ledger memory l = pair.ledger0();
        uint256 excess = _lentTotal(l) - _counted(true, l);
        if (excess != 0) {
            vm.prank(supplier);
            pair.unlendAssets(true, uint128(excess), address(0));
            assertEq(_p().getSideCap(true), cap, string.concat(name, ": the excess exits at a full cap"));
            _check(name);
            if (c.lendBorrow != 0 && _counted(true, pair.ledger0()) >= 1e15) {
                vm.prank(supplier);
                vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
                pair.unlendAssets(true, 1e15, address(0));
            }
            vm.revertToState(snap);
        }
        uint256 m = _p().getInterestMultiplier0();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 expected = State._calcInterestMultiplier(7 days, uint128(l.totalBorrowed), cap, cap, params, m);
        assertEq(_p().previewInterestMultiplier0(vm.getBlockTimestamp()), expected, string.concat(name, ": accrues"));
        pair.updateState();
        assertEq(_p().getInterestMultiplier0(), expected, string.concat(name, ": the committed accrual"));
        _check(name);
        vm.revertToStateAndDelete(snap);
    }

    function test_matrix_fullCountedCapPricesFullUsageAndLetsOnlyTheExcessOut() public {
        Tally memory t = _sweep(_propFullCap);
        _log(t);
        assertGe(t.fullCap, 160, "the ladder reached the full cap wherever the curve lends that deep");
        assertGe(t.pastBudget, 8 * 3 * LEND_BORROWS, "with the lent past the budget");
    }

    function _propFactorCut(Combo memory c) internal returns (uint256 flags_) {
        string memory name = _name(c);
        _lendPast(supplier, true, LENT, MAX_FACTOR);
        _ladder(true, _p().getSideCap(true).fullMulDiv(6000, BPS), LADDER_STEPS);
        if (_gross(true) == 0) return 0;
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 settled = _p().previewInterestMultiplier0(vm.getBlockTimestamp());
        _setFactor(true, c.factor);
        flags_ = _flags(true);
        assertEq(_p().getInterestMultiplier0(), settled, string.concat(name, ": the window settles at the old factor"));
        uint256 cap = pair.committedSideCap(true);
        uint256 gross = _gross(true);
        InterestParams memory params = _params(true);
        assertEq(_rate(true), State._calcInterestRate(gross, cap, params), string.concat(name, ": priced on the cut"));
        uint256 debt = pair.ledger0().totalBorrowed;
        vm.warp(vm.getBlockTimestamp() + 3 days);
        uint256 expected = State._calcInterestMultiplier(3 days, uint128(debt), gross, cap, params, settled);
        assertEq(
            _p().previewInterestMultiplier0(vm.getBlockTimestamp()), expected, string.concat(name, ": next window")
        );
        pair.updateState();
        assertEq(_p().getInterestMultiplier0(), expected, string.concat(name, ": committed at the new factor"));
        _check(name);
    }

    function test_matrix_factorCutSettlesTheWindowThenPricesTheNewCap() public {
        Tally memory t = _sweep(_propFactorCut);
        _log(t);
        assertGe(t.withDebt, 9 * FACTORS * LEND_BORROWS, "every curve but the ceiling carries debt");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_matrix_everyGateReadsTheCountedCap(uint256 seed, uint256 lent, uint256 debtBps, uint256 burnBps)
        public
    {
        Combo memory c = _seededCombo(seed);
        _configure(c);
        string memory name = _name(c);
        lent = bound(lent, 1e15, 20_000e18);
        _lendPast(supplier, true, lent, MAX_FACTOR);
        burnBps = bound(burnBps, 0, 9500);
        if (burnBps != 0) {
            (bool ok,) = _burnLp(burnBps);
            assertTrue(ok, string.concat(name, ": a debt-free burn passes"));
        }
        debtBps = bound(debtBps, 0, BPS);
        if (debtBps != 0) _ladder(true, _p().getSideCap(true).fullMulDiv(debtBps, BPS), LADDER_STEPS);
        _setFactor(true, c.factor);
        _assertCountedCap(c, name);
        _assertFrontAndRateReadTheCap(name);
        _assertBorrowDoorReadsTheCap(name);
        _assertLowerMoveReadsTheCap(name);
        _assertBurnReadsTheCap(name);
        _assertLentExitReadsTheCap(name);
        _check(name);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_matrix_burnWithDebtRevertsExactlyAtTheCountedFrontier(uint256 seed, uint256 lent, uint256 debtBps)
        public
    {
        Combo memory c = _seededCombo(seed);
        _configure(c);
        string memory name = _name(c);
        _seedDebt(c, bound(lent, 1e18, 20_000e18), bound(debtBps, 100, BPS));
        if (_gross(true) == 0 || _gross(true) > _p().getSideCap(true)) {
            _assertBurnReadsTheCap(name);
            return;
        }
        _assertBurnFrontier(c, name);
        _check(name);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_matrix_theCountedBudgetIsTheAdmissionBudget(
        uint256 seed,
        uint256 lent,
        uint256 burnBps,
        uint256 swapIn
    ) public {
        Combo memory c = _seededCombo(seed);
        c.factor = uint32(bound(seed >> 40, 1, MAX_FACTOR));
        _configure(c);
        _setFactor(true, c.factor);
        burnBps = bound(burnBps, 0, 9000);
        if (burnBps != 0) _burnLp(burnBps);
        if (swapIn % 3 != 0) _trySwap(bound(swapIn, 1e15, 300e18), swapIn % 3 == 1);
        Ledger memory l = pair.ledger0();
        uint256 budget = _budget(true, l);
        uint256 headroom = _p().getMaxLendAssets(true);
        assertEq(headroom, budget, string.concat(_name(c), ": an empty side admits the counted budget"));
        lent = bound(lent, 0, headroom);
        if (lent >= 1e9) assertTrue(_lendAs(supplier, true, lent), "the lend lands");
        l = pair.ledger0();
        headroom = _p().getMaxLendAssets(true);
        if (headroom != 0) {
            assertEq(_lentTotal(l) + headroom, budget, string.concat(_name(c), ": the admission budget is counted"));
            assertTrue(_lendAs(supplier2, true, headroom), "the whole admission headroom lands");
            l = pair.ledger0();
        }
        assertEq(_counted(true, l), _lentTotal(l), string.concat(_name(c), ": every admitted unit counts"));
        assertEq(_p().getSideCap(true), _capOf(l, MAX_FACTOR), "the cap counts the whole admitted total");
        _check(_name(c));
    }

    struct CapInputs {
        uint256 reserve;
        uint256 borrowLimitBps;
        uint256 lendBorrowBps;
        uint256 factorBps;
        uint256 lentTotal;
    }

    function _cap(CapInputs memory x, uint256 a, uint256 b, uint256 c) internal pure returns (uint256 cap_) {
        cap_ = Availability._calcSideCap(x.reserve, x.borrowLimitBps, x.lendBorrowBps, x.factorBps, a, b, c, false);
    }

    /// forge-config: default.fuzz.runs = 1024
    /// forge-config: ci.fuzz.runs = 1024
    function testFuzz_calcSideCap_liftNeverPassesTheBudgetedBound(
        uint128 reserve,
        uint256 borrowLimitBps,
        uint256 lendBorrowBps,
        uint256 factorBps,
        uint128 lentTotal
    ) public pure {
        CapInputs memory x = CapInputs({
            reserve: bound(reserve, 1e6, type(uint96).max),
            borrowLimitBps: bound(borrowLimitBps, 1, BPS),
            lendBorrowBps: bound(lendBorrowBps, 0, BPS),
            factorBps: bound(factorBps, 0, MAX_FACTOR),
            lentTotal: lentTotal
        });
        uint256 reserveCap = Availability._calcMaxBorrowable(x.reserve, x.borrowLimitBps, false);
        uint256 cap = _cap(x, x.lentTotal, 0, 0);
        assertLe(
            cap * x.borrowLimitBps * BPS,
            (reserveCap + 1) * (x.borrowLimitBps * BPS + x.lendBorrowBps * x.factorBps),
            "the lift never passes 1 + lendBorrow x factor / borrowLimit"
        );
        uint256 counted = Availability._calcCountedLent(x.reserve, x.factorBps, x.lentTotal);
        assertEq(cap, _cap(x, 0, 0, counted), "the cap of the lent total is the cap of its counted part");
        assertEq(
            _cap(x, x.lentTotal / 3, x.lentTotal / 3, x.lentTotal - 2 * (x.lentTotal / 3)),
            cap,
            "the three lent classes count as one total"
        );
        uint256 budget = Availability._calcCountedLent(x.reserve, x.factorBps, type(uint256).max);
        assertLe(counted, budget, "never above the budget");
        assertLe(counted, x.lentTotal, "never above the lent");
        assertTrue(counted == budget || counted == x.lentTotal, "the lent or the budget, whichever is smaller");
    }
}
