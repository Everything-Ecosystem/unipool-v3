// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket, FillTickParams } from "../../src/UniPoolTypes.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairLentFillExitsLikeHandCancelFixture } from "./UniPoolPairLentFillExitsLikeHandCancel.t.sol";
import { LentFillPartialResidueFixture } from "./UniPoolPairLentFillPartialResidue.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillWholeConsumeEdgeTest is UniPoolPairLentFillExitsLikeHandCancelFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant DEFAULT_CURVE = 4;
    uint256 internal constant SEARCH_WINDOW = 1 << 16;
    uint256 internal constant BPS = 10_000;

    struct Wall {
        uint256 value;
        uint256 principal;
        uint256 custody;
    }

    function _debt0() internal view returns (uint256 debt_) {
        Ledger memory l = pair.ledger0();
        debt_ = uint256(l.totalBorrowed) + l.frontedYield;
    }

    function _withinCap0() internal view returns (bool within_) {
        within_ = _debt0() <= _views().getSideCap(true);
    }

    function _headroom0() internal view returns (uint256 headroom_) {
        headroom_ = _views().getSideCap(true).zeroFloorSub(_debt0());
    }

    function _wall() internal view returns (Wall memory w_) {
        ExecBucket memory b = _views().getExecBucket(lentTicks[0], true);
        w_.value = SupplyIndex._toUnderlying(
            ExecMath._bucketResting(b.orderNormShares, b.remainingFactor), pair.ledger0().supplyIndex
        );
        w_.principal = ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor);
        w_.custody = b.filledYieldValue;
    }

    function _unownedWei() internal view returns (uint256 unowned_) {
        Wall memory w = _wall();
        uint256 owned;
        for (uint256 k; k < lentIds.length; ++k) {
            owned += _value(lentIds[k]);
        }
        unowned_ = w.value - owned + w.custody.zeroFloorSub(w.principal);
    }

    function _borrowHeadroomTo(uint256 target) internal returns (bool ok_) {
        for (uint256 j; j < 60; ++j) {
            uint256 h = _headroom0();
            if (h == target) return true;
            if (h < target) return false;
            uint256 gap = h - target;
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick0(margin), true);
            uint256 room = FixedPointMathLib.min(onTick, inRange);
            uint256 amount = gap <= room ? gap : (gap > 1e18 ? FixedPointMathLib.min(room, gap - 1e18) : 0);
            if (amount == 0) continue;
            _tryBorrowToken0(uint128(amount), margin);
        }
        ok_ = _headroom0() == target;
    }

    function _fillTickIn(int24 tick, uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _edgeBase(uint16 lendBorrowBps) internal {
        _openOnCurve(DEFAULT_CURVE);
        factory.setBorrowLimitBps(8500, _pairs());
        factory.setLendBorrowBps(lendBorrowBps, _pairs());
        _openTicks();
        _raiseLendFactor(20_000);
        _lendAs(theLender, 500e18);
        _burnLp(5000);
        _ladder0(_views().getSideCap(true) * 6 / 10);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.stabilize();
    }

    function _freshOrder(uint16 lendBorrowBps) internal {
        _edgeBase(lendBorrowBps);
        int24 tick = _spotTick() - 2;
        (uint256 room, uint256 roomInRange) = _views().getAvailableLentOrder(tick, true);
        assertGe(FixedPointMathLib.min(room, roomInRange), 100e18 + 7, "regime: the tick takes the fresh lent order");
        lentIds.push(_place(bob, true, 100e18 + 7, tick, true));
        lentOwners.push(bob);
        lentTicks.push(tick);
        Wall memory w = _wall();
        assertEq(w.value, w.principal, "regime: the fresh order is growth-free");
        assertEq(w.custody, w.value, "regime: the fresh order carries no custody residue");
    }

    function _residueBucket(uint16 lendBorrowBps) internal {
        _edgeBase(lendBorrowBps);
        int24 tick = _spotTick() - 2;
        uint256[3] memory sizes = [uint256(33e18 + 1), 33e18 + 2, 34e18 + 5];
        for (uint256 i; i < 3; ++i) {
            assertEq(
                _placeLent(address(uint160(0x7000 + i)), sizes[i], tick),
                sizes[i],
                "regime: the tick takes every member whole"
            );
        }
        _fillTickIn(tick, 3e18 + 1);
        _fillTickIn(tick, 1e18 + 3);
        _check("after the residue fills");
        Wall memory w = _wall();
        assertGt(w.custody, w.principal, "regime: the residue bucket carries a custody residue past its principal");
    }

    function _grownResidueBucket(uint16 lendBorrowBps) internal {
        _residueBucket(lendBorrowBps);
        vm.warp(vm.getBlockTimestamp() + 60 days);
        pair.stabilize();
        _check("after the residue bucket grew");
        Wall memory w = _wall();
        assertGt(w.value, w.principal + 1e15, "regime: the residue bucket grew past its principal");
        assertGt(w.custody, w.principal, "regime: the grown bucket carries a custody residue past its principal");
    }

    function _fillAt(uint256 headroom) internal returns (bool set_, bool whole_, uint256 filled_) {
        uint256 snap = vm.snapshotState();
        set_ = _borrowHeadroomTo(headroom) && _withinCap0();
        if (set_) {
            Fills memory f = _newFills();
            vm.recordLogs();
            _fillTickTry(lentTicks[0]);
            _readFills(f);
            _check("after a fill around the whole-consume edge");
            assertTrue(_withinCap0(), "a lent fill around the whole-consume edge left the side past its cap");
            (whole_, filled_) = (f.whole[0], f.lent[0]);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _handWholeAt(uint256 headroom) internal returns (bool whole_) {
        uint256 snap = vm.snapshotState();
        assertTrue(_borrowHeadroomTo(headroom) && _withinCap0(), "could not set the hand cancels' headroom");
        whole_ = true;
        for (uint256 k; k < lentIds.length && whole_; ++k) {
            whole_ = _cancel(lentIds[k], lentOwners[k], 0);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _wholeEdge(uint16 lendBorrowBps) internal returns (uint256 edge_) {
        uint256 top = _headroom0();
        (bool set, bool whole,) = _fillAt(top);
        assertTrue(set && whole, "regime: the side's whole headroom consumes the wall whole");
        Wall memory w = _wall();
        uint256 estimate = w.principal * lendBorrowBps / BPS + w.value.zeroFloorSub(w.principal);
        uint256 lo = estimate.zeroFloorSub(SEARCH_WINDOW);
        uint256 hi = FixedPointMathLib.min(estimate + SEARCH_WINDOW, top);
        (set, whole,) = _fillAt(lo);
        if (!set || whole) lo = 0;
        (set, whole,) = _fillAt(hi);
        if (!set || !whole) hi = top;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (set, whole,) = _fillAt(mid);
            assertTrue(set, "could not set a searched headroom");
            if (whole) hi = mid;
            else lo = mid;
        }
        edge_ = hi;
    }

    function _assertTheEdge(uint16 lendBorrowBps) internal {
        uint256 edge = _wholeEdge(lendBorrowBps);
        uint256 unowned = lentIds.length == 1 ? 0 : _unownedWei();
        emit log_named_uint("whole-consume edge headroom", edge);
        emit log_named_uint("wei no member owns", unowned);
        assertLt(edge, _headroom0(), "regime: the side has headroom past the whole-consume edge");
        (bool set, bool whole, uint256 filled) = _fillAt(edge);
        assertTrue(set && whole, "the edge headroom did not consume the wall whole");
        (set, whole, filled) = _fillAt(edge - 1);
        assertTrue(set, "could not set one wei under the edge headroom");
        assertFalse(whole, "one wei under the edge headroom consumed the wall whole");
        assertGt(filled, 0, "one wei under the edge headroom filled nothing");
        (set, whole,) = _fillAt(edge + 1);
        assertTrue(set && whole, "one wei over the edge headroom did not consume the wall whole");
        assertTrue(_handWholeAt(edge), "the hand cancels cannot exit the wall whole from the fill's edge headroom");
        assertFalse(
            _handWholeAt(edge - 1 - unowned),
            "the hand cancels exit the wall whole under the fill's edge past the wei no member owns"
        );
    }

    function test_fillTick_freshOrderAtTheWholeConsumeEdge_lendBorrowAt9000_staysWithinTheCapAtTheHandCancelEdge()
        public
    {
        _freshOrder(9000);
        _assertTheEdge(9000);
    }

    function test_fillTick_freshOrderAtTheWholeConsumeEdge_lendBorrowAt100_staysWithinTheCapAtTheHandCancelEdge()
        public
    {
        _freshOrder(100);
        _assertTheEdge(100);
    }

    function test_fillTick_residueBucketAtTheWholeConsumeEdge_lendBorrowAt9000_staysWithinTheCapAtTheHandCancelEdge()
        public
    {
        _residueBucket(9000);
        _assertTheEdge(9000);
    }

    function test_fillTick_residueBucketAtTheWholeConsumeEdge_lendBorrowAt100_staysWithinTheCapAtTheHandCancelEdge()
        public
    {
        _residueBucket(100);
        _assertTheEdge(100);
    }

    function test_fillTick_grownResidueBucketAtTheWholeConsumeEdge_lendBorrowAt9000_staysWithinTheCapAtTheHandEdge()
        public
    {
        _grownResidueBucket(9000);
        _assertTheEdge(9000);
    }

    function test_fillTick_grownResidueBucketAtTheWholeConsumeEdge_lendBorrowAt100_staysWithinTheCapAtTheHandEdge()
        public
    {
        _grownResidueBucket(100);
        _assertTheEdge(100);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillPastBudgetWholeConsumeEdgeTest is LentFillPartialResidueFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant DEFAULT_CURVE = 4;
    uint256 internal constant SEARCH_WINDOW = 1 << 16;

    function _underPrincipalPastBudgetWall(uint16 lendBorrowBps) internal {
        _deeplyGrownBase(DEFAULT_CURVE, lendBorrowBps, true);
        uint256 size = _scale(30e18) + 7;
        assertTrue(_findWallTick(size), "regime: a tick takes the wall");
        _placeLent(address(0x7001), size);
        assertTrue(_cutToAResidue(true), "regime: a partial fill leaves the wall under its principal with a residue");
        Ledger memory l = _ledger();
        uint256 lent = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
        _setLendFactor((lent - _wall().value / 2) * BPS / l.pricingReserve);
        _check("built");
        assertTrue(_withinCap(), "regime: the wall is built within the cap");
    }

    function _handWholeAt(uint256 headroom) internal returns (bool whole_) {
        uint256 snap = vm.snapshotState();
        assertTrue(_borrowHeadroomTo(headroom) && _withinCap(), "could not set the hand cancel's headroom");
        (whole_,) = _cancelPasses(0, 0);
        vm.revertToStateAndDelete(snap);
    }

    function _edgeNear(uint16 lendBorrowBps) internal returns (uint256 edge_) {
        uint256 top = _headroom();
        (bool set,, bool whole) = _outAt(top);
        assertTrue(set && whole, "regime: the side's whole headroom consumes the wall whole");
        uint256 estimate = _wall().custody.zeroFloorSub(_uncounted()) * lendBorrowBps / BPS;
        uint256 lo = estimate.zeroFloorSub(SEARCH_WINDOW);
        uint256 hi = FixedPointMathLib.min(estimate + SEARCH_WINDOW, top);
        (set,, whole) = _outAt(lo);
        if (!set || whole) lo = 0;
        (set,, whole) = _outAt(hi);
        if (!set || !whole) hi = top;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (set,, whole) = _outAt(mid);
            assertTrue(set, "could not set a searched headroom");
            if (whole) hi = mid;
            else lo = mid;
        }
        edge_ = hi;
    }

    function _assertThePastBudgetEdge(uint16 lendBorrowBps) internal returns (Tally memory t_) {
        uint256 edge = _edgeNear(lendBorrowBps);
        emit log_named_uint("whole-consume edge headroom", edge);
        assertLt(edge, _headroom(), "regime: the side has headroom past the whole-consume edge");
        _noteRegime(edge, lendBorrowBps, PAST_BUDGET, t_);
        _probe(edge, true, t_);
        _probe(edge - 1, false, t_);
        _probe(edge + 1, true, t_);
        _logTally("lent past the budget, default curve", t_);
        assertEq(t_.wholeAtEdge, 2, "the edge and one wei over it did not both consume the wall whole");
        assertEq(t_.partials, 1, "one wei under the edge was not probed in part");
        assertEq(t_.compared, 1, "regime: the partial fill was not compared with its hand slice");
        assertEq(t_.pastBudget, 1, "regime: the lent total does not run past the lend budget at the edge");
        assertTrue(_handWholeAt(edge), "the hand cancel cannot exit the wall whole from the fill's edge headroom");
        assertFalse(_handWholeAt(edge - 1), "the hand cancel exits the wall whole one wei under the fill's edge");
    }

    function test_fillTick_lentPastTheBudgetWallAtTheWholeConsumeEdge_lendBorrowAt9000_staysWithinTheCap() public {
        assertTrue(_build(DEFAULT_CURVE, 9000, true, PAST_BUDGET), "regime: the wall is built within the cap");
        _assertThePastBudgetEdge(9000);
    }

    function test_fillTick_lentPastTheBudgetWallAtTheWholeConsumeEdge_lendBorrowAt100_staysWithinTheCap() public {
        assertTrue(_build(DEFAULT_CURVE, 100, true, PAST_BUDGET), "regime: the wall is built within the cap");
        _assertThePastBudgetEdge(100);
    }

    function test_fillTick_lentPastTheBudgetWallUnderItsPrincipalAtTheWholeConsumeEdge_lendBorrowAt9000_withinTheCap()
        public
    {
        _underPrincipalPastBudgetWall(9000);
        Tally memory t = _assertThePastBudgetEdge(9000);
        assertEq(t.underPrincipal, 1, "regime: the wall reads under its principal at the edge");
    }
}
