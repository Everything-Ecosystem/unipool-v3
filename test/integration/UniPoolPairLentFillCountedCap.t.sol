// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { FillTickParams, OrderFilledData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairLentFillEquivalenceFixture } from "./UniPoolPairLentFillEquivalence.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillCountedCapTest is UniPoolPairLentFillEquivalenceFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant CURVES = 10;
    uint256 internal constant PAST_BUDGET_DUST = 1e9;
    uint256 internal constant SMALL_FILLS = 6;
    uint256 internal constant ROUNDS = 8;
    uint256 internal constant CASH_GIFT = 1e24;
    uint256 internal constant PROBE_DEBT = 800e18;
    uint256 internal constant PROBE_ORDER = 500e18;
    uint256 internal constant PROBE_PAST_BUDGET = 499.5e18;
    uint256 internal constant CENSUS_STATES = 288;
    uint8 internal constant MORE_CAPACITY = 0;
    uint8 internal constant MORE_CASH = 1;

    struct Point {
        bool probe;
        bool onCurve;
        uint256 curve;
        uint32 factor;
        uint16 rate;
        uint256 lentBps;
        uint256 supplyBps;
        uint256 orders;
        int24 step;
        uint256 burnBps;
        uint256 debtBps;
        uint256 debt;
        bool overCap;
        uint256 collat;
        uint256 warp;
    }

    struct Lane {
        uint256 resting;
        uint256 uncounted;
        bool grown;
        bool within;
        uint256 fill;
        bool whole;
        uint256 used;
        uint256 moreCapacity;
        uint256 moreCash;
    }

    struct After {
        SideView side;
        uint256 cap;
        uint256 gross;
    }

    struct Book {
        uint256[] placed;
        int24[] ticks;
        TwinView twin;
        uint256 uncounted;
        bool within;
        uint256 headroom;
        bool lendBorrow;
        uint256 floor;
    }

    struct Run {
        Lane[] lanes;
        After afterFill;
        uint256[] hands;
    }

    struct Totals {
        uint256 uncounted;
        uint256 exitCapacity;
        uint256 fill;
        uint256 hand;
        uint256 small;
        uint256 swap;
        uint256 unlend;
    }

    struct Regimes {
        uint256 states;
        uint256 noBook;
        uint256 orders;
        uint256 pastBudget;
        uint256 fullCap;
        uint256 fullCapPastBudget;
        uint256 overCap;
        uint256 wholeFills;
        uint256 capacityBoundUncounted;
        uint256 cashBoundUncounted;
        uint256 bothBound;
        uint256 unbound;
        uint256 growthUncounted;
        uint256 swapWalls;
        uint256 twins;
        uint256 twinsApart;
    }

    function _factors() internal pure returns (uint32[4] memory factors_) {
        factors_ = [uint32(0), 5000, 10_000, 20_000];
    }

    function _setFactor(uint32 bps) internal {
        _raiseLendFactor(bps);
        assertEq(_views().getLendFactor(true), bps, "the factory did not set the lend factor");
    }

    function _gross() internal view returns (uint256 gross_) {
        Ledger memory l = pair.ledger0();
        gross_ = uint256(l.totalBorrowed) + l.frontedYield;
    }

    function _within() internal view returns (bool within_) {
        within_ = _gross() <= _views().getSideCap(true);
    }

    function _uncounted() internal returns (uint256 uncounted_) {
        uint256 snap = vm.snapshotState();
        factory.setLendBorrowBps(uint16(BPS), _pairs());
        uint256 counted = _views().getSideCap(true);
        _raiseLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        uncounted_ = _views().getSideCap(true).zeroFloorSub(counted);
        vm.revertToStateAndDelete(snap);
    }

    function _burnShare(uint256 bps) internal {
        if (bps == 0) return;
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        uint256 reserve = pair.ledger0().pricingReserve;
        uint256 amount = held * bps / BPS;
        vm.prank(lp);
        pair.burn(amount, lp);
        assertEq(lpOf(address(pair)).balanceOf(lp), held - amount, "the LP burn did not happen");
        assertLt(pair.ledger0().pricingReserve, reserve, "the LP burn left the reserve whole");
    }

    function _borrowFloor() internal view returns (uint256 floor_) {
        (floor_,) = _views().getMinTokenAmounts();
    }

    function _borrowTo(uint256 target) internal {
        uint256 floor = _borrowFloor();
        for (uint256 j; j < 400; ++j) {
            uint256 reached = pair.ledger0().totalBorrowed;
            if (reached + floor > target) break;
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick0(margin), true);
            uint256 amount = FixedPointMathLib.min(target - reached, FixedPointMathLib.min(onTick, inRange));
            if (amount >= floor) _tryBorrowToken0(uint128(amount), margin);
        }
    }

    function _cancelOk(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        ok_ = _cancel(id, who, ask);
        vm.revertToStateAndDelete(snap);
    }

    function _quoteAt(int24 tick, uint128 amountIn) internal returns (bool ok_, uint128 out_, uint128 used_) {
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        (ok_, out_, used_) = _quoteFill(tick, amountIn);
        vm.revertToStateAndDelete(snap);
    }

    function _fillAt(int24 tick, uint128 amountIn) internal returns (uint256 out_, uint256 used_) {
        (bool quoted, uint128 quotedOut, uint128 quotedUsed) = _quoteAt(tick, amountIn);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            (out_, used_) = (out, used);
        } catch { }
        vm.stopPrank();
        assertEq(out_ != 0, quoted, "quoteFillTick and fillTick disagree on whether the wall fills");
        if (quoted) {
            assertEq(out_, quotedOut, "fillTick delivered other than quoteFillTick");
            assertEq(used_, quotedUsed, "fillTick charged other than quoteFillTick");
        }
    }

    function _largestLanding() internal returns (uint128 amountIn_) {
        uint256 hi = SWAP_CEILING;
        uint256 lo;
        for (uint256 i; i < 48 && hi - lo > 1e12; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _swapTry(uint128(mid), true);
            vm.revertToStateAndDelete(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        amountIn_ = uint128(lo);
    }

    function _unlendMost(address supplier) internal returns (uint256 most_) {
        uint128 shares = _views().getMaxUnlendShares(supplier, true);
        if (shares == 0) return 0;
        uint256 snap = vm.snapshotState();
        vm.prank(supplier);
        (most_,) = pair.unlendShares(true, shares, supplier);
        vm.revertToStateAndDelete(snap);
    }

    function _buildProbe(Point memory pt) internal {
        if (pt.onCurve) _openOnCurve(pt.curve);
        _openTicks();
        _supplyTwin(theLender, PROBE_ORDER);
        uint256 left = PROBE_ORDER;
        for (int24 k = 2; k <= 40 && left > 0; k++) {
            left -= _placeLent(bob, left, _spotTick() - k);
        }
        _burnShare(5000);
        _borrowTo(pt.debt == 0 ? _views().getSideCap(true) : pt.debt);
        _check("probe state");
    }

    function _buildPoint(Point memory pt) internal {
        _openOnCurve(pt.curve);
        _openTicks();
        _setLendBorrow(pt.rate);
        _setFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        uint256 lent = uint256(pair.ledger0().pricingReserve) * (BPS - pt.burnBps) / BPS * pt.lentBps / BPS;
        uint256 supply = lent * pt.supplyBps / BPS;
        if (supply >= 1e18) _supplyTwin(theLender, supply);
        int24 tick = _spotTick() - 2;
        for (uint256 i; i < pt.orders; ++i) {
            _placeLent(address(uint160(0x5000 + i)), (lent - supply) / pt.orders, tick);
            tick -= pt.step;
        }
        _burnShare(pt.burnBps);
        if (pt.collat != 0) _lentCollateral0(uint128(pt.collat));
        _setFactor(pt.factor);
        if (pt.debtBps != 0) _borrowTo(_views().getSideCap(true) * pt.debtBps / BPS);
        if (pt.overCap) {
            _lowerBorrowLimit(4000);
            if (_within()) _lowerBorrowLimit(0);
        }
        _warp(pt.warp);
        _check("counted-cap state");
    }

    function _runPlan(Point memory pt) internal {
        if (pt.probe) _buildProbe(pt);
        else _buildPoint(pt);
    }

    function _book() internal returns (Book memory bk_) {
        bk_.placed = lentPlaced;
        bk_.ticks = lentTicks;
        bk_.twin = _twinView();
        bk_.uncounted = _uncounted();
        bk_.within = _within();
        bk_.headroom = _views().getSideCap(true).zeroFloorSub(_gross());
        bk_.lendBorrow = _views().getLendBorrowBps() != 0;
        bk_.floor = _borrowFloor();
    }

    function _after() internal view returns (After memory a_) {
        a_.side = _sideView();
        a_.cap = _views().getSideCap(true);
        a_.gross = _gross();
    }

    function _assertSameEscrows(SideView memory a, SideView memory b, string memory where) internal pure {
        assertApproxEqAbs(a.orderEscrow, b.orderEscrow, PARITY_DUST, string.concat(where, ": the order escrow"));
        assertApproxEqAbs(
            a.collateralEscrow, b.collateralEscrow, PARITY_DUST, string.concat(where, ": the collateral escrow")
        );
        assertApproxEqAbs(a.supplyEscrow, b.supplyEscrow, PARITY_DUST, string.concat(where, ": the supply escrow"));
        assertApproxEqAbs(a.orderBase, b.orderBase, PARITY_DUST, string.concat(where, ": the order payout base"));
    }

    function _assertSameAfter(After memory a, After memory b, string memory where, bool twin) internal {
        _logIfApart(a.side, b.side, PARITY_DUST, where);
        _assertSameCash(a.side, b.side, PARITY_DUST, where);
        assertApproxEqAbs(
            a.side.maxUnlend,
            b.side.maxUnlend,
            PARITY_TOLERANCE,
            string.concat(where, ": the other lender's max unlend")
        );
        if (!twin) _assertSameEscrows(a.side, b.side, where);
        assertApproxEqAbs(a.cap, b.cap, PARITY_DUST, string.concat(where, ": the side cap"));
        assertApproxEqAbs(a.gross, b.gross, PARITY_DUST, string.concat(where, ": the debt"));
    }

    function _fillLane(uint256 k, uint128 amountIn) internal returns (uint256 filled_, bool whole_, uint256 used_) {
        Fills memory f = _newFills();
        vm.recordLogs();
        (, used_) = _fillAt(lentTicks[k], amountIn);
        _readFills(f);
        (filled_, whole_) = (f.lent[k], f.whole[k]);
        _check("after a lent fillTick");
    }

    function _leverQuote(uint256 k, uint8 lever) internal returns (uint256 out_) {
        uint256 snap = vm.snapshotState();
        if (lever == MORE_CAPACITY) factory.setBorrowLimitBps(uint16(BPS - 1), _pairs());
        else token0.mint(address(pair), CASH_GIFT);
        (, uint128 out,) = _quoteAt(lentTicks[k], FILL_ALL);
        out_ = out;
        vm.revertToStateAndDelete(snap);
    }

    function _lane(uint256 k) internal returns (Lane memory ln_) {
        ln_.resting = _value(lentIds[k]);
        ln_.grown = _isGrown(lentIds[k]);
        ln_.within = _within();
        ln_.uncounted = _uncounted();
        (bool quoted, uint128 out,) = _quoteAt(lentTicks[k], FILL_ALL);
        if (quoted && out + SLICE_RESOLUTION < ln_.resting) {
            ln_.moreCapacity = _leverQuote(k, MORE_CAPACITY);
            ln_.moreCash = _leverQuote(k, MORE_CASH);
        }
        (ln_.fill, ln_.whole, ln_.used) = _fillLane(k, FILL_ALL);
        if (ln_.within) assertTrue(_within(), "a lent fill pushed the side past its cap");
    }

    function _lanes() internal returns (Lane[] memory lanes_, After memory after_) {
        lanes_ = new Lane[](lentIds.length);
        for (uint256 k; k < lanes_.length; ++k) {
            lanes_[k] = _lane(k);
        }
        after_ = _after();
    }

    function _smallFills(uint256 k, uint256 used) internal returns (uint256 total_) {
        if (used < 4) return 0;
        uint128 chunk = uint128(used / 4 + 1);
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < SMALL_FILLS; ++i) {
            bool within = _within();
            (uint256 filled,,) = _fillLane(k, chunk);
            if (within) assertTrue(_within(), "a small lent fill pushed the side past its cap");
            if (filled == 0) break;
            total_ += filled;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _handMaxNear(uint256 k, uint256 near) internal returns (uint256 max_) {
        uint256 id = lentIds[k];
        address who = lentOwners[k];
        uint256 resting = _value(id);
        if (resting == 0) return 0;
        if (_cancelOk(id, who, 0)) return resting;
        uint256 hi = resting;
        if (near != 0 && near < resting && _cancelOk(id, who, near)) {
            max_ = near;
            if (near + PARITY_TOLERANCE < resting && !_cancelOk(id, who, near + PARITY_TOLERANCE)) {
                hi = near + PARITY_TOLERANCE;
            }
        }
        while (hi - max_ > SLICE_RESOLUTION) {
            uint256 mid = max_ + (hi - max_) / 2;
            if (_cancelOk(id, who, mid)) max_ = mid;
            else hi = mid;
        }
    }

    function _handLane(uint256 k, Lane memory ln, Totals memory t) internal returns (uint256 hand_) {
        uint256 small = _smallFills(k, ln.used);
        hand_ = _handMaxNear(k, ln.fill);
        assertLe(ln.fill, hand_ + SLICE_RESOLUTION, "a lent fill paid more than its hand cancel");
        assertLe(small, hand_ + SLICE_RESOLUTION, "repeated small fills paid more than the hand cancel");
        if (!ln.grown) {
            assertApproxEqAbs(
                ln.fill, hand_, PARITY_TOLERANCE, "a growth-free lent fill paid other than its hand cancel"
            );
            assertApproxEqAbs(small, ln.fill, PARITY_TOLERANCE, "repeated small fills paid other than one fill");
        }
        t.hand += hand_;
        t.small += small;
        _cancelExactly(k, ln.fill, ln.whole);
        _check("after a lent hand cancel");
    }

    function _handLanes(Lane[] memory lanes, Totals memory t) internal returns (uint256[] memory hands_) {
        hands_ = new uint256[](lanes.length);
        for (uint256 k; k < lanes.length; ++k) {
            hands_[k] = _handLane(k, lanes[k], t);
        }
    }

    function _readWalls(Fills memory f) internal returns (uint256 walls_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0) continue;
            walls_ += d.filledInput;
            if (!d.isLent) continue;
            int24 tick = int24(int256(uint256(logs[i].topics[1])) >> 232);
            for (uint256 k; k < lentTicks.length; ++k) {
                if (lentTicks[k] != tick) continue;
                f.lent[k] += d.filledInput;
                f.whole[k] = f.whole[k] || d.remainingFactorAfter == 0;
            }
        }
    }

    function _stabilizedQuoteSwap(uint128 amountIn) internal returns (bool quoted_, uint128 out_, uint256 walls_) {
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        try _views().quoteAmountOut(true, amountIn) returns (uint128 out, uint256 walls, uint256, uint256) {
            (quoted_, out_, walls_) = (true, out, walls);
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _swapLegs(uint128 amountIn) internal returns (Fills memory f_) {
        (bool quoted, uint128 quotedOut, uint256 quotedWalls) = _stabilizedQuoteSwap(amountIn);
        uint256 before = token0.balanceOf(taker);
        f_ = _newFills();
        vm.recordLogs();
        assertTrue(_swapTry(amountIn, true), "the largest landing swap reverted");
        uint256 walls = _readWalls(f_);
        _check("after the largest swap");
        assertTrue(quoted, "quoteAmountOut refused the swap that lands");
        assertEq(token0.balanceOf(taker) - before, quotedOut, "the swap delivered other than quoteAmountOut");
        assertEq(walls, quotedWalls, "the swap's walls delivered other than the quoted wall leg");
    }

    function _swapWall(Fills memory f, uint256 k, bool exact, Regimes memory c) internal returns (uint256 filled_) {
        filled_ = f.lent[k];
        uint256 hand = _handMaxNear(k, filled_);
        assertLe(filled_, hand + SLICE_RESOLUTION, "a lent swap wall paid more than its hand cancel");
        if (exact) {
            assertApproxEqAbs(
                filled_, hand, PARITY_TOLERANCE, "a growth-free lent swap wall paid other than its hand cancel"
            );
            ++c.swapWalls;
        }
        _cancelExactly(k, filled_, f.whole[k]);
        _check("after the hand cancel of a swap wall");
    }

    function _swapLanes(Lane[] memory lanes, uint256 state, Regimes memory c) internal returns (uint256 total_) {
        uint128 amountIn = _largestLanding();
        if (amountIn == 0) return 0;
        Fills memory f = _swapLegs(amountIn);
        vm.revertToState(state);
        uint256 last = _lastReached(f);
        if (f.lent[last] == 0) return 0;
        for (uint256 k; k <= last; ++k) {
            total_ += _swapWall(f, k, k < last && !lanes[k].grown, c);
        }
    }

    function _sameTwin(TwinView memory a, TwinView memory b) internal pure returns (bool same_) {
        same_ = a.cap == b.cap && a.exitCapacity == b.exitCapacity && a.free == b.free && a.exitBase == b.exitBase
            && a.maxUnlend == b.maxUnlend && a.balance == b.balance && a.debt == b.debt && a.reserve == b.reserve
            && a.lent == b.lent && a.index == b.index;
    }

    function _logTwinApart(TwinView memory a, TwinView memory b) internal {
        emit log("supply twin apart: lent orders vs supply");
        emit log_named_uint("  side cap", a.cap);
        emit log_named_uint("  side cap (twin)", b.cap);
        emit log_named_uint("  debt", a.debt);
        emit log_named_uint("  debt (twin)", b.debt);
        emit log_named_uint("  lent", a.lent);
        emit log_named_uint("  lent (twin)", b.lent);
        emit log_named_uint("  free reserve", a.free);
        emit log_named_uint("  free reserve (twin)", b.free);
    }

    function _unlendLane(uint256 k, Lane memory ln, uint256 hand) internal returns (uint256 most_) {
        most_ = _unlendMost(_twinSupplier(k));
        assertLe(ln.fill, most_ + PARITY_DUST, "a lent fill paid more than the unlend of its principal");
        assertApproxEqAbs(
            hand, most_, PARITY_TOLERANCE, "the hand cancel and the unlend of one principal pay differently"
        );
        if (!ln.grown) {
            assertApproxEqAbs(
                ln.fill, most_, PARITY_DUST, "a growth-free lent fill paid other than the unlend of its principal"
            );
        }
        _unlendExactly(_twinSupplier(k), ln.fill, ln.whole);
        _check("after a twin unlend");
    }

    function _twinLanes(Point memory pt, Book memory bk, Run memory r, Regimes memory c)
        internal
        returns (uint256 total_)
    {
        twinPlaced = bk.placed;
        twinTicks = bk.ticks;
        asSupply = true;
        _runPlan(pt);
        asSupply = false;
        TwinView memory twin = _twinView();
        if (lentPlaced.length != bk.placed.length || !_sameTwin(bk.twin, twin)) {
            _logTwinApart(bk.twin, twin);
            ++c.twinsApart;
            return 0;
        }
        ++c.twins;
        for (uint256 k; k < r.lanes.length; ++k) {
            total_ += _unlendLane(k, r.lanes[k], r.hands[k]);
        }
        _assertSameAfter(r.afterFill, _after(), "fillTick vs unlend", true);
    }

    function _censusRoot(Book memory bk, Regimes memory c) internal pure {
        ++c.states;
        bool past = bk.lendBorrow && bk.uncounted > PAST_BUDGET_DUST;
        if (past) ++c.pastBudget;
        if (!bk.within) ++c.overCap;
        if (bk.within && bk.headroom < bk.floor) {
            ++c.fullCap;
            if (past) ++c.fullCapPastBudget;
        }
    }

    function _censusLane(Lane memory ln, bool lendBorrow, Regimes memory c) internal pure {
        ++c.orders;
        if (ln.whole) ++c.wholeFills;
        bool uncounted = lendBorrow && ln.within && ln.uncounted > PAST_BUDGET_DUST;
        if (uncounted && ln.grown && ln.fill != 0) ++c.growthUncounted;
        if (!uncounted || ln.whole || ln.fill == 0) return;
        bool capacityMore = ln.moreCapacity > ln.fill + SLICE_RESOLUTION;
        bool cashMore = ln.moreCash > ln.fill + SLICE_RESOLUTION;
        if (capacityMore && cashMore) ++c.bothBound;
        else if (capacityMore) ++c.capacityBoundUncounted;
        else if (cashMore) ++c.cashBoundUncounted;
        else ++c.unbound;
    }

    function _differential(Point memory pt, Regimes memory c) internal returns (Totals memory t_) {
        uint256 root = vm.snapshotState();
        _runPlan(pt);
        Book memory bk = _book();
        t_.uncounted = bk.uncounted;
        t_.exitCapacity = _views().getLentExitCapacity(true);
        if (bk.ticks.length == 0) {
            ++c.noBook;
            emit log_named_uint("no lent order rests near the spot on curve", pt.curve);
            vm.revertToStateAndDelete(root);
            return t_;
        }
        _censusRoot(bk, c);
        Run memory r = _orderRuns(bk.lendBorrow, c, t_);
        vm.revertToState(root);
        t_.unlend = _twinLanes(pt, bk, r, c);
        vm.revertToStateAndDelete(root);
        vm.deleteStateSnapshots();
    }

    function _orderRuns(bool lendBorrow, Regimes memory c, Totals memory t) internal returns (Run memory r_) {
        uint256 state = vm.snapshotState();
        (r_.lanes, r_.afterFill) = _lanes();
        for (uint256 k; k < r_.lanes.length; ++k) {
            _censusLane(r_.lanes[k], lendBorrow, c);
            t.fill += r_.lanes[k].fill;
        }
        vm.revertToState(state);
        r_.hands = _handLanes(r_.lanes, t);
        _assertSameAfter(r_.afterFill, _after(), "fillTick vs hand cancel", false);
        vm.revertToState(state);
        t.swap = _swapLanes(r_.lanes, state, c);
        vm.deleteStateSnapshot(state);
    }

    function _probePoint(bool onCurve, uint256 curve, uint256 debt) internal pure returns (Point memory pt_) {
        pt_.probe = true;
        pt_.onCurve = onCurve;
        pt_.curve = curve;
        pt_.debt = debt;
    }

    function _word(uint256 seed, uint256 i) internal pure returns (uint256 word_) {
        word_ = uint256(keccak256(abi.encode(seed, i)));
    }

    function _lentLevel(uint32 factor, uint256 level, uint256 word) internal pure returns (uint256 lentBps_) {
        uint256 base = factor == 0 ? BPS : uint256(factor);
        if (level == 0) lentBps_ = base * _bound(word, 3000, 9000) / BPS;
        else if (level == 1) lentBps_ = base * _bound(word, 10_500, 20_000) / BPS;
        else lentBps_ = base * _bound(word, 25_000, 50_000) / BPS;
        lentBps_ = FixedPointMathLib.min(lentBps_, 60_000);
    }

    function _debtLevel(uint256 level, uint256 word) internal pure returns (uint256 debtBps_, bool overCap_) {
        if (level == 1) debtBps_ = _bound(word, 1000, 6000);
        else if (level == 2) debtBps_ = _bound(word, 8000, 9900);
        else if (level == 3) debtBps_ = BPS;
        else if (level == 4) (debtBps_, overCap_) = (BPS, true);
        else if (level == 5) debtBps_ = _bound(word, 9900, BPS);
    }

    function _matrixPoint(uint256 f, uint256 r, uint256 l, uint256 d, uint256 seed)
        internal
        pure
        returns (Point memory pt_)
    {
        pt_.factor = _factors()[f];
        pt_.rate = _rates()[r];
        pt_.lentBps = _lentLevel(pt_.factor, l, _word(seed, 3));
        pt_.supplyBps = _bound(_word(seed, 4), 0, 6000);
        pt_.orders = 1 + _word(seed, 5) % 4;
        pt_.step = int24(int256(1 + _word(seed, 6) % 4));
        pt_.burnBps = _word(seed, 7) % 3 == 0 ? 0 : _bound(_word(seed, 7), 1000, 6000);
        (pt_.debtBps, pt_.overCap) = _debtLevel(d, _word(seed, 8));
        pt_.collat = _word(seed, 9) % 3 == 0 ? _bound(_word(seed, 9), 10e18, 60e18) : 0;
        pt_.warp = _word(seed, 10) % 3 == 0 ? _bound(_word(seed, 10), 1 days, 60 days) : 0;
    }

    function _censusPoint(uint256 i) internal pure returns (Point memory pt_) {
        pt_ = _matrixPoint(i % 4, (i / 4) % 4, (i / 16) % 3, (i / 48) % 6, i);
        pt_.curve = _word(i, 1) % CURVES;
        pt_.warp = _word(i, 10) % 2 == 0 ? _bound(_word(i, 10), 1 days, 60 days) : 0;
    }

    function _fuzzPoint(uint256 seed) internal pure returns (Point memory pt_) {
        uint256 w = _word(seed, 1);
        pt_ = _matrixPoint(w % 4, (w / 4) % 4, (w / 16) % 3, (w / 48) % 6, seed);
        pt_.curve = (w / 288) % CURVES;
    }

    function _rounds() internal returns (uint256 first_, uint256 total_) {
        for (uint256 r; r < ROUNDS; ++r) {
            uint256 round;
            for (uint256 k; k < lentIds.length; ++k) {
                bool within = _within();
                (uint256 filled,,) = _fillLane(k, FILL_ALL);
                if (within) assertTrue(_within(), "a repeated lent fill pushed the side past its cap");
                round += filled;
            }
            if (r == 0) first_ = round;
            total_ += round;
        }
    }

    function _handTotal() internal returns (uint256 total_) {
        for (uint256 k; k < lentIds.length; ++k) {
            uint256 hand = _handMaxNear(k, 0);
            bool whole = hand == _value(lentIds[k]);
            total_ += hand;
            _cancelExactly(k, hand, whole);
            _check("after a hand cancel");
        }
    }

    function _repeatedVsHand(uint256 debt) internal returns (uint256 total_) {
        uint256 root = vm.snapshotState();
        _runPlan(_probePoint(false, 0, debt));
        uint256 state = vm.snapshotState();
        uint256 first;
        (first, total_) = _rounds();
        vm.revertToStateAndDelete(state);
        uint256 hand = _handTotal();
        emit log_named_decimal_uint("repeated fillTicks, first round", first, 18);
        emit log_named_decimal_uint("repeated fillTicks, all rounds", total_, 18);
        emit log_named_decimal_uint("hand cancels", hand, 18);
        assertEq(total_, first, "a repeated fillTick took more after the first round");
        assertApproxEqAbs(total_, hand, PARITY_TOLERANCE, "repeated fillTicks paid other than one hand exit");
        vm.revertToStateAndDelete(root);
        vm.deleteStateSnapshots();
    }

    function _logTotals(string memory tag, Totals memory t) internal {
        emit log(tag);
        emit log_named_decimal_uint("  lent past the budget", t.uncounted, 18);
        emit log_named_decimal_uint("  lent exit capacity", t.exitCapacity, 18);
        emit log_named_decimal_uint("  fillTick", t.fill, 18);
        emit log_named_decimal_uint("  hand cancel", t.hand, 18);
        emit log_named_decimal_uint("  repeated small fills", t.small, 18);
        emit log_named_decimal_uint("  largest swap's lent walls", t.swap, 18);
        emit log_named_decimal_uint("  unlend of the same principal", t.unlend, 18);
    }

    function _logRegimes(string memory tag, Regimes memory c) internal {
        emit log(tag);
        emit log_named_uint("  states", c.states);
        emit log_named_uint("  states with no lent order resting", c.noBook);
        emit log_named_uint("  lent orders", c.orders);
        emit log_named_uint("  states with the lent past the budget", c.pastBudget);
        emit log_named_uint("  states at the full cap", c.fullCap);
        emit log_named_uint("  states at the full cap with the lent past the budget", c.fullCapPastBudget);
        emit log_named_uint("  states past the cap", c.overCap);
        emit log_named_uint("  lent orders filled whole", c.wholeFills);
        emit log_named_uint("  capacity-bound partial fills with uncounted principal", c.capacityBoundUncounted);
        emit log_named_uint("  cash-bound partial fills with uncounted principal", c.cashBoundUncounted);
        emit log_named_uint("  partial fills with uncounted principal bound by both", c.bothBound);
        emit log_named_uint("  partial fills with uncounted principal bound by neither", c.unbound);
        emit log_named_uint("  grown fills with uncounted principal", c.growthUncounted);
        emit log_named_uint("  growth-free swap walls compared", c.swapWalls);
        emit log_named_uint("  supply twins compared", c.twins);
        emit log_named_uint("  supply twins apart", c.twinsApart);
    }

    function test_fillTick_probeAtDebt800_paysBobsWhole500LikeTheHandCancelAndTheUnlend() public {
        Regimes memory c;
        Totals memory t = _differential(_probePoint(false, 0, PROBE_DEBT), c);
        _logTotals("probe at debt 800", t);
        assertEq(c.pastBudget, 1, "the probe's lent total is not past its lend budget");
        assertEq(c.twins, 1, "the probe's supply twin could not be built");
        assertEq(t.fill, PROBE_ORDER, "the fills did not pay Bob's whole 500");
        assertApproxEqAbs(t.hand, PROBE_ORDER, PARITY_DUST, "the hand cancels did not pay Bob's whole 500");
        assertApproxEqAbs(t.unlend, PROBE_ORDER, PARITY_DUST, "the unlends did not pay the whole 500");
    }

    function test_fillTick_probeAtTheFullCap_paysTheLentPastTheBudgetLikeTheHandCancelAndTheUnlend() public {
        Regimes memory c;
        Totals memory t = _differential(_probePoint(false, 0, 0), c);
        _logTotals("probe at the full cap", t);
        assertEq(c.fullCapPastBudget, 1, "the probe did not reach the full cap with its lent past the budget");
        assertEq(c.twins, 1, "the probe's supply twin could not be built");
        assertApproxEqAbs(
            t.fill, PROBE_PAST_BUDGET, PARITY_TOLERANCE, "the fills did not pay the 499.5 past the budget"
        );
        assertGe(t.fill + PARITY_TOLERANCE, t.uncounted, "the fills paid less than the lent past the budget");
        assertLe(
            t.fill,
            t.uncounted + t.exitCapacity + PARITY_TOLERANCE,
            "the fills paid more than the lent past the budget and the capacity left"
        );
        assertApproxEqAbs(t.hand, t.fill, PARITY_TOLERANCE, "the hand cancels paid other than the fills");
        assertApproxEqAbs(t.unlend, t.fill, PARITY_TOLERANCE, "the unlends paid other than the fills");
    }

    function test_fillTick_probeRepeated_addsUpToOneHandExitAtDebt800AndAtTheFullCap() public {
        assertEq(_repeatedVsHand(PROBE_DEBT), PROBE_ORDER, "repeated fillTicks at debt 800 did not pay Bob's 500");
        assertApproxEqAbs(
            _repeatedVsHand(0),
            PROBE_PAST_BUDGET,
            PARITY_TOLERANCE,
            "repeated fillTicks at the full cap paid other than the 499.5 past the budget"
        );
    }

    function test_fillTick_probeAtDebt800OnEveryCurve_paysLikeTheHandCancelAndTheUnlend() public {
        Regimes memory c;
        for (uint256 cv; cv < CURVES; ++cv) {
            _differential(_probePoint(true, cv, PROBE_DEBT), c);
        }
        _logRegimes("probe at debt 800 on every curve", c);
        assertGe(c.states, CURVES - 1, "a lent order rests on fewer than nine curves");
        assertEq(c.pastBudget, c.states, "a curve's probe was not past its lend budget");
        assertEq(c.wholeFills, c.orders, "a curve's probe did not fill Bob's whole order");
    }

    function test_fillTick_probeAtTheFullCapOnEveryCurve_paysLikeTheHandCancelAndTheUnlend() public {
        Regimes memory c;
        for (uint256 cv; cv < CURVES; ++cv) {
            _differential(_probePoint(true, cv, 0), c);
        }
        _logRegimes("probe at the full cap on every curve", c);
        assertGe(c.states, CURVES - 1, "a lent order rests on fewer than nine curves");
        assertGt(c.fullCapPastBudget, 0, "no curve's probe reached the full cap past its lend budget");
        assertEq(
            c.capacityBoundUncounted,
            c.fullCapPastBudget,
            "a probe at the full cap did not stop at the lent past the budget while more capacity fills further"
        );
    }

    function test_lentFill_countedCapCensus_reachesEveryRegimeOverTheMatrix() public {
        Regimes memory c;
        for (uint256 i; i < CENSUS_STATES; ++i) {
            uint256 freePointer = FrameMemory.mark();
            _differential(_censusPoint(i), c);
            FrameMemory.release(freePointer);
        }
        _logRegimes("counted-cap matrix census", c);
        assertGt(c.pastBudget, 0, "the census reached no lent total past its lend budget");
        assertGt(c.fullCapPastBudget, 0, "the census reached no full cap with the lent past the budget");
        assertGt(c.overCap, 0, "the census reached no side past its cap");
        assertGt(c.capacityBoundUncounted, 0, "the census reached no capacity-bound fill with uncounted principal");
        assertGt(c.growthUncounted, 0, "the census reached no grown fill with uncounted principal");
        assertGt(c.swapWalls, 0, "the census compared no growth-free swap wall");
        assertGt(c.twins, 0, "the census built no supply twin");
    }

    function test_fillTick_fillThatExhaustsTheFrontEnvelope_leavesTheOtherLenderWhatTheHandCancelLeaves() public {
        Regimes memory c;
        Totals memory t = _differential(
            _fuzzPoint(
                42_620_302_244_893_599_719_925_841_657_177_060_121_603_309_024_082_328_962_871_641_736_362_975_521_491
            ),
            c
        );
        _logTotals("a grown fill that exhausts the front envelope at lendBorrowBps 0", t);
        assertEq(c.states, 1, "the pinned state held no lent order");
        assertEq(c.twins, 1, "the pinned state's supply twin could not be built");
        assertGt(t.fill, 0, "the pinned state filled nothing");
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_lentFill_countedCapMatrix_paysTheHandCancelAndTheUnlend(uint256 seed) public {
        Regimes memory c;
        _differential(_fuzzPoint(seed), c);
    }
}
