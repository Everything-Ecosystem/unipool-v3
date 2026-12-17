// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LoanId, Order, OrderValue } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairWallSwapNoLossFixture } from "./UniPoolPairWallSwapNoLossFixture.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;

/// @title Lent walls whose exit capacity is borrowed out: a swap past them fills its last wall only as far as the
/// side's delivery budgets reach, and loses nobody money on any tick tier, curve preset or capacity model.
contract UniPoolPairCappedLentWallsTest is UniPoolPairWallSwapNoLossFixture {
    uint256 internal constant WALLS = 5;
    uint256 internal constant BORROW_STEPS = 32;
    uint256 internal constant LOANS_PER_STEP = 48;
    uint256 internal constant MAX_BORROW_LIMIT_BPS = 9999;
    uint8 internal constant REFUSED = 0;
    uint8 internal constant DRY = 1;
    uint8 internal constant FLOW_SHORT = 2;
    uint8 internal constant CAPPED = 3;
    uint8 internal constant WHOLE = 4;

    struct Capped {
        uint256 books;
        uint256 outOfReach;
        uint256 swaps;
        uint256 lastPartial;
    }

    struct Verdicts {
        uint256 refused;
        uint256 cashShort;
        uint256 landed;
    }

    struct Legs {
        uint256 filled;
        uint256 ticks;
        bool lastFilled;
        bool lastRests;
        uint256 lastIn;
    }

    int24 internal lastWall;
    uint256 internal walls;
    bool internal outOfReach;
    bool internal noCappedWindow;
    bytes4 internal lastRefusal;

    function _cappedShape(uint256 tierIndex, uint256 curve) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256 pick = (curve + 2 * tierIndex + 1) % 5;
        s_ = Shape({
            tier: _matrixTier(tierIndex),
            curve: curve,
            fee: uint8((curve + tierIndex + 1) % 4),
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1]
        });
    }

    function _reserveOut(bool isToken0Out) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        reserve_ = isToken0Out ? r0 : r1;
    }

    function _lentRoom(int24 tick, bool inputIsToken0, uint256 want) internal view returns (uint256 room_) {
        try _p().getAvailableLentOrder(tick, inputIsToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(want, FixedPointMathLib.min(onTick, inRange));
        } catch { }
    }

    function _placeLent(uint256 i, bool isToken0Out, uint256 amount, int24 tick) internal returns (bool lent_) {
        if (amount == 0) return false;
        uint256 id = _place(i % 2 == 0 ? maker : maker2, isToken0Out, uint128(amount), tick, true);
        (wallTicks[i], orderIds[i]) = (tick, id);
        lent_ = _p().getOrder(id).isLent;
    }

    /// @dev `n` lent walls on the ticks next to the spot in the swap's path, sized by the lent room the pair admits on
    /// each. The last one is placed first and six times the others, so its own fill spans more capacity than the
    /// ones before it.
    function _lentWalls(bool isToken0Out, uint256 n) internal returns (bool allLent_) {
        int24 st = _spotTick();
        delete orderIds;
        delete wallTicks;
        int24[] memory ticks = new int24[](n);
        for (uint256 i; i < n; ++i) {
            ticks[i] = isToken0Out ? st - 1 - int24(int256(i)) : st + 1 + int24(int256(i));
            wallTicks.push(ticks[i]);
            orderIds.push(0);
        }
        uint256 last = _lentRoom(ticks[n - 1], isToken0Out, 6 * (_reserveOut(isToken0Out) / 200));
        allLent_ = _placeLent(n - 1, isToken0Out, last, ticks[n - 1]);
        for (uint256 i; i < n - 1 && allLent_; ++i) {
            allLent_ = _placeLent(i, isToken0Out, _lentRoom(ticks[i], isToken0Out, last / 6), ticks[i]);
        }
        (lastWall, walls) = (ticks[n - 1], n);
    }

    /// @dev The smallest input whose plan counts `k` in-path walls, searched up from a small input (the whole
    /// reserve is past the curve's reach on the most concentrated presets, so it cannot seed the search).
    function _reach(bool isToken0Out, uint256 k) internal view returns (bool found_, uint256 input_) {
        uint256 reserveIn = _reserveIn(isToken0Out);
        uint256 hi = reserveIn / 4096 + 1;
        while (!_plans(isToken0Out, hi, k)) {
            if (hi >= reserveIn) return (false, 0);
            hi = FixedPointMathLib.min(2 * hi, reserveIn);
        }
        uint256 lo = hi / 2;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_plans(isToken0Out, mid, k)) hi = mid;
            else lo = mid;
        }
        (found_, input_) = (true, hi);
    }

    function _plans(bool isToken0Out, uint256 amountIn, uint256 k) internal view returns (bool reaches_) {
        (bool ok, uint16 plan) = _quotedPlan(isToken0Out, uint128(amountIn));
        reaches_ = ok && plan >= k;
    }

    function _headroom(bool isToken0) internal view returns (uint256 headroom_) {
        uint256 borrowed = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
        headroom_ = FixedPointMathLib.zeroFloorSub(_p().getSideCap(isToken0), borrowed);
    }

    function _borrowable(int24 tick, bool isToken0, uint256 want) internal view returns (uint256 amount_) {
        try _p().getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
            amount_ = FixedPointMathLib.min(want, FixedPointMathLib.min(onTick, inRange));
        } catch { }
    }

    function _borrowOnce(BorrowParams memory bp) internal returns (bool ok_) {
        MockERC20Flex collateral = bp.isToken0 ? token1 : token0;
        (uint256 r0, uint256 r1) = _p().getReserves();
        collateral.mint(borrower, bp.isToken0 ? r1 : r0);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    /// @dev Borrows up to `want` of one side, one loan per tick range so no per-tick or per-range cap stops it.
    function _borrowSide(bool isToken0, uint256 want) internal returns (uint256 borrowed_) {
        (,,, uint16 rangeSize) = _p().getTickGrid();
        for (uint256 k; k < LOANS_PER_STEP && borrowed_ < want; ++k) {
            BorrowParams memory bp = _borrowParams(isToken0, 0, int24(int256(2 + k * uint256(rangeSize))));
            uint256 amount = _borrowable(bp.loanParams.liquidationTick, isToken0, want - borrowed_);
            if (amount == 0) continue;
            bp.loanParams.amountOut = uint128(amount);
            if (_borrowOnce(bp)) borrowed_ += amount;
        }
    }

    function _legs(Filled[] memory fills) internal view returns (Legs memory l_) {
        for (uint256 i; i < fills.length; ++i) {
            l_.filled += fills[i].data.filledInput;
            bool seen;
            for (uint256 j; j < i && !seen; ++j) {
                seen = fills[j].tick == fills[i].tick;
            }
            if (!seen) ++l_.ticks;
            if (fills[i].tick == lastWall && fills[i].data.isLent && fills[i].data.filledInput != 0) {
                (l_.lastFilled, l_.lastRests) = (true, fills[i].data.remainingFactorAfter != 0);
                l_.lastIn = fills[i].data.filledInput;
            }
        }
    }

    function _lastWallFill(bool isToken0Out, uint128 amountIn) internal returns (bool ok_, Legs memory l_) {
        uint256 snap = vm.snapshotState();
        (Run memory r, Filled[] memory fills) = this.recordSwapFills(isToken0Out, amountIn, false, 0);
        ok_ = r.ok;
        if (ok_) l_ = _legs(fills);
        vm.revertToStateAndDelete(snap);
        if (!ok_) lastRefusal = bytes4(r.ret);
    }

    /// @dev What a swap of `amountIn` does to the last wall: refused, left dry, filled short by the taker's flow,
    /// CAPPED (filled short, and a quarter more input fills it no further: the side's delivery budgets stopped
    /// the fill, not the flow), or WHOLE.
    function _lastWallUnder(bool isToken0Out, uint128 amountIn) internal returns (uint8 class_) {
        (bool ok, Legs memory l) = _lastWallFill(isToken0Out, amountIn);
        if (!ok) return REFUSED;
        if (!l.lastFilled) return DRY;
        if (!l.lastRests) return WHOLE;
        (bool more, Legs memory m) = _lastWallFill(isToken0Out, amountIn + amountIn / 64);
        if (!more) (more, m) = _lastWallFill(isToken0Out, amountIn + amountIn / 1024 + 1);
        class_ = more && m.lastRests && m.lastIn == l.lastIn ? CAPPED : FLOW_SHORT;
    }

    /// @dev The first of 2, 3, 4, 6, 8, 3/2, 5/4 and 9/8 times `reach` whose last-wall fill no flow limits (whole, or
    /// capped): flat curves need a multiple that pays the last wall, concentrated ones a residual the pair can pay.
    function _pastTheLastWallInput(bool isToken0Out, uint256 reach) internal returns (uint128 input_) {
        uint256[8] memory eighths = [uint256(16), 24, 32, 48, 64, 12, 10, 9];
        for (uint256 i; i < eighths.length; ++i) {
            uint256 amountIn = FixedPointMathLib.min(reach * eighths[i] / 8, _reserveIn(isToken0Out));
            if (_lastWallUnder(isToken0Out, uint128(amountIn)) >= CAPPED) return uint128(amountIn);
        }
    }

    function _borrowHeavily(bool isToken0Out, uint128 amountIn, uint256 keep) internal returns (uint8 verdict_) {
        verdict_ = _lastWallUnder(isToken0Out, amountIn);
        uint256 cut = 3;
        for (uint256 step; step < BORROW_STEPS; ++step) {
            uint256 headroom = _headroom(isToken0Out);
            if (headroom < keep) return verdict_;
            uint256 snap = vm.snapshotState();
            if (_borrowSide(isToken0Out, headroom / cut) == 0) {
                vm.revertToStateAndDelete(snap);
                return verdict_;
            }
            uint8 next = _lastWallUnder(isToken0Out, amountIn);
            if (next < CAPPED) {
                vm.revertToStateAndDelete(snap);
                if (cut == 300 || (isToken0Out ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1()) != 0) {
                    return verdict_;
                }
                cut *= 10;
                continue;
            }
            vm.deleteStateSnapshot(snap);
            verdict_ = next;
            if (cut != 3) return verdict_;
        }
    }

    function _setBorrowLimit(uint256 bps) internal {
        factory.setBorrowLimitBps(uint16(bps), _pairList());
    }

    /// @dev Lowers the side's borrow limit to the last basis point at which the last wall still fills whole: one
    /// basis point under it the exit capacity left is inside the last wall's own fill, and the fill is capped.
    function _tightenToTheLastWall(bool isToken0Out, uint128 amountIn) internal returns (bool capped_) {
        uint256 hi = _p().getBorrowLimitBps();
        if (_lastWallUnder(isToken0Out, amountIn) != WHOLE) {
            hi = MAX_BORROW_LIMIT_BPS;
            _setBorrowLimit(hi);
            if (_lastWallUnder(isToken0Out, amountIn) != WHOLE) return false;
        }
        uint256 lo;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            _setBorrowLimit(mid);
            if (_lastWallUnder(isToken0Out, amountIn) == WHOLE) hi = mid;
            else lo = mid;
        }
        _setBorrowLimit(lo);
        capped_ = _lastWallUnder(isToken0Out, amountIn) == CAPPED;
    }

    /// @dev Places `n` lent walls; returns the input whose swap fills the last one past the taker's flow (0: none).
    function _bookWalls(bool isToken0Out, uint256 n) internal returns (uint128 past_) {
        if (!_lentWalls(isToken0Out, n)) return 0;
        (bool found, uint256 reach) = _reach(isToken0Out, n);
        if (found) past_ = _pastTheLastWallInput(isToken0Out, reach);
    }

    /// @dev Places the lent walls (five, or three or two where five are past the curve's reach) and borrows the side
    /// heavily while the last wall's fill stays past the flow; then, when the loans alone have not capped the last
    /// wall, tightens the borrow limit until they do. Returns the input that swaps past the capped last wall.
    function _openCappedBook(Shape memory s, bool isToken0Out) internal returns (bool capped_, uint128 past_) {
        _openShape(s);
        (outOfReach, noCappedWindow) = (false, false);
        uint256 opened = vm.snapshotState();
        uint256[4] memory counts = [WALLS, 3, 2, 1];
        for (uint256 i; i < counts.length && past_ == 0; ++i) {
            if (i != 0) vm.revertToState(opened);
            past_ = _bookWalls(isToken0Out, counts[i]);
        }
        vm.deleteStateSnapshot(opened);
        if (past_ == 0) {
            outOfReach = true;
            return _notCapped(s, "no lent book of 5, 3, 2 or 1 walls fills past its flow", 0);
        }
        uint8 verdict = _borrowHeavily(isToken0Out, past_, 4 * uint256(_p().getOrder(orderIds[walls - 1]).inputAmount));
        if (verdict == CAPPED || _tightenToTheLastWall(isToken0Out, past_)) {
            uint256 borrowed = isToken0Out ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
            console2.log(
                string.concat(
                    "CAPPED|",
                    _shapeName(s),
                    verdict == CAPPED ? "|by loans alone" : "|by loans, then the borrow limit at bps ",
                    verdict == CAPPED ? "" : vm.toString(uint256(_p().getBorrowLimitBps())),
                    ", walls ",
                    vm.toString(walls),
                    ", borrowed bps of the reserve ",
                    vm.toString(borrowed * 10_000 / _reserveOut(isToken0Out))
                )
            );
            return (true, past_);
        }
        noCappedWindow = true;
        return _notCapped(s, "the borrow limit found no capped window, class ", _lastWallUnder(isToken0Out, past_));
    }

    /// @dev A book that never capped is on the most concentrated wide-gamma preset, on the coarse tiers: there no
    /// input the pair accepts fills even a single lent wall one tick away past the taker's flow, or no borrow limit
    /// caps the last wall of the book that does.
    function _assertOutOfTheCurvesReach(Shape memory s, string memory name) internal view {
        assertTrue(
            outOfReach || noCappedWindow, string.concat(name, ": a book that exists never reached a capped last wall")
        );
        assertEq(s.curve, CURVES - 1, string.concat(name, ": only the most concentrated wide-gamma preset is past it"));
        assertGe(uint256(s.tier), 3000, string.concat(name, ": and only on the coarse tiers"));
    }

    function _notCapped(Shape memory s, string memory why, uint256 step) internal view returns (bool, uint128) {
        string memory headrooms = string.concat(
            ", headroom0 ",
            vm.toString(_headroom(true)),
            ", headroom1 ",
            vm.toString(_headroom(false)),
            ", last refusal ",
            vm.toString(abi.encodePacked(lastRefusal))
        );
        console2.log(string.concat("CAPPED|", _shapeName(s), "|not capped: ", why, vm.toString(step), headrooms));
        return (false, 0);
    }

    function _quotedLegs(bool isToken0Out, uint128 amountIn)
        internal
        view
        returns (bool ok_, uint256 out_, uint256 wallOut_, uint256 residualOut_)
    {
        try _p().quoteAmountOut(isToken0Out, amountIn) returns (uint128 a, uint256 w, uint256, uint256 r) {
            (ok_, out_, wallOut_, residualOut_) = (true, a, w, r);
        } catch { }
    }

    /// @dev The quote's plan and legs are the swap's own: the same wall leg, curve leg and wall count, and the same
    /// verdict on the capped last wall.
    function _assertPlanIsTheFill(bool isToken0Out, uint128 amountIn, string memory what, Capped memory cap) internal {
        (bool quoted, uint256 out, uint256 wallOut, uint256 residualOut) = _quotedLegs(isToken0Out, amountIn);
        (bool planned, uint16 plan) = _quotedPlan(isToken0Out, amountIn);
        uint256 snap = vm.snapshotState();
        (Run memory r, Filled[] memory fills) = this.recordSwapFills(isToken0Out, amountIn, false, 0);
        vm.revertToStateAndDelete(snap);
        assertEq(r.ok, quoted, string.concat(what, ": the swap lands exactly when its quote does"));
        if (!r.ok) return;
        assertTrue(planned, string.concat(what, ": a swap that lands has a plan"));
        ++cap.swaps;
        Legs memory l = _legs(fills);
        console2.log(
            string.concat(
                "CAPSWAP|",
                what,
                "|out ",
                vm.toString(r.out),
                " walls ",
                vm.toString(l.filled),
                " plan ",
                vm.toString(uint256(plan)),
                " pair ",
                vm.toString(r.pairState)
            )
        );
        assertEq(r.out, out, string.concat(what, ": the swap pays its quote"));
        assertEq(l.filled, wallOut, string.concat(what, ": the quote's wall leg is what the walls filled"));
        assertEq(r.out - l.filled, residualOut, string.concat(what, ": the quote's curve leg is the rest"));
        assertLe(l.ticks, uint256(plan), string.concat(what, ": the swap fills no wall its plan does not count"));
        assertLe(
            uint256(plan),
            l.ticks + 1,
            string.concat(what, ": the plan counts at most one wall beyond the fills, the boundary reached dry")
        );
        if (l.lastFilled) {
            assertEq(uint256(plan), l.ticks, string.concat(what, ": a swap that fills the last wall plans every wall"));
        }
        if (l.lastFilled && l.lastRests) ++cap.lastPartial;
    }

    function cashCancelPaysTheView(uint256 orderId) external {
        _assertCashCancelPaysTheView(orderId);
    }

    /// @dev A lent cancel the side cannot pay in cash re-homes: no cash, the view's output, its shares and principal.
    function _assertRehomePaysTheView(uint256 orderId, bytes memory refusal, string memory what) internal {
        string memory label = string.concat(what, ", order ", vm.toString(orderId));
        bytes4 code = bytes4(refusal);
        assertTrue(
            code == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                || code == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
            string.concat(label, ": a cash cancel is refused only for the side's capacity or cash")
        );
        Order memory o = _p().getOrder(orderId);
        assertTrue(o.isLent, string.concat(label, ": only a lent order is refused cash"));
        (OrderValue memory v, Exit memory x) = _cancelAgainstTheView(orderId, false);
        if (x.paidIn != 0) {
            assertEq(x.paidIn, v.value, string.concat(label, ": a cash exit pays the view's resting value"));
            assertEq(x.rehomedShares + x.rehomedRaw, 0, string.concat(label, ": and re-homes nothing"));
            return;
        }
        assertEq(x.rehomedShares, v.shares, string.concat(label, ": the re-home credits the view's shares"));
        assertEq(x.rehomedRaw, v.principal, string.concat(label, ": the re-home credits the view's principal"));
    }

    function _assertExitsPayTheViews(MakerBook memory b, string memory what, Coverage memory cov) internal override {
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < b.ids.length; ++i) {
            try this.cashCancelPaysTheView(b.ids[i]) { }
            catch (bytes memory refusal) {
                _assertRehomePaysTheView(b.ids[i], refusal, what);
                ++cov.rehomed;
            }
            _check(string.concat(what, ", after a cancel"));
            vm.revertToState(snap);
            _assertCollectPaysTheView(b.ids[i]);
            _check(string.concat(what, ", after a collect"));
            vm.revertToState(snap);
            ++cov.exits;
        }
        vm.deleteStateSnapshot(snap);
    }

    function _assertCappedSwap(
        bool isToken0Out,
        uint128 amountIn,
        uint16 wrongHint,
        string memory what,
        Coverage memory cov,
        Capped memory cap
    ) internal {
        _check(string.concat(what, ", before the swap"));
        _assertPlanIsTheFill(isToken0Out, amountIn, what, cap);
        _assertNoLoss(isToken0Out, amountIn, wrongHint, what, cov);
    }

    function _oneCappedCurve(uint256 tierIndex, uint256 c, Coverage memory cov, Capped memory cap) internal {
        Shape memory s = _cappedShape(tierIndex, c);
        bool isToken0Out = (c + tierIndex) % 2 == 0;
        string memory name = _shapeName(s);
        (bool capped, uint128 past) = _openCappedBook(s, isToken0Out);
        if (!capped) {
            _assertOutOfTheCurvesReach(s, name);
            ++cap.outOfReach;
            return;
        }
        ++cap.books;
        _assertCappedSwap(isToken0Out, past, 1, string.concat(name, ", past the capped last wall"), cov, cap);
        (bool found, uint256 reach) = _reach(isToken0Out, walls);
        if (found) {
            _assertCappedSwap(isToken0Out, uint128(reach), 0, string.concat(name, ", onto the last wall"), cov, cap);
        }
        (found, reach) = _reach(isToken0Out, 2);
        if (found) {
            _assertCappedSwap(isToken0Out, uint128(reach), 65_535, string.concat(name, ", mid-book"), cov, cap);
        }
    }

    function _everyCappedCurve(uint256 tierIndex) internal {
        Coverage memory cov;
        Capped memory cap;
        for (uint256 c; c < CURVES; ++c) {
            uint256 root = vm.snapshotState();
            _oneCappedCurve(tierIndex, c, cov, cap);
            vm.revertToStateAndDelete(root);
        }
        string memory where = string.concat("capped lent walls, tier ", vm.toString(uint256(_matrixTier(tierIndex))));
        _logCoverage(where, cov);
        console2.log(
            string.concat(
                "CAPPED|",
                where,
                "|",
                string.concat(
                    _tally(" books ", cap.books), _tally(" outOfReach ", cap.outOfReach), _tally(" swaps ", cap.swaps)
                ),
                string.concat(_tally(" lastPartial ", cap.lastPartial), _tally(" rehomed ", cov.rehomed))
            )
        );
        assertEq(cap.books + cap.outOfReach, CURVES, "every curve preset reached a capped last wall or none exists");
        assertLe(cap.outOfReach, 1, "only the most concentrated wide-gamma preset is past a lent wall's reach");
        assertGe(cap.lastPartial, cap.books, "every capped book swapped past its capped last wall");
        assertGt(cov.swaps, 0, "swaps landed");
        assertGt(cov.fills, 0, "walls were filled");
        assertGt(cov.exits, 0, "makers exited against the views");
        assertGt(cov.hints, 0, "hinted swaps were compared");
        assertGt(cov.exactOuts, 0, "exact-outs through the Router were compared");
        assertGt(cov.stale, 0, "stale hints were tried");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cappedLentWalls_finestGridCurveModel_everyCurve() public {
        _everyCappedCurve(0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cappedLentWalls_basisPointGridCurveModel_everyCurve() public {
        _everyCappedCurve(1);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cappedLentWalls_fiveBasisPointGridCurveModel_everyCurve() public {
        _everyCappedCurve(2);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cappedLentWalls_tenBasisPointGridCurveModel_everyCurve() public {
        _everyCappedCurve(3);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cappedLentWalls_thirtyBasisPointGridCurveModel_everyCurve() public {
        _everyCappedCurve(4);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cappedLentWalls_onePercentGridCurveModel_everyCurve() public {
        _everyCappedCurve(5);
    }

    /// @dev Plan, quote and swap on one state: they refuse together, the plan with the swap's own error, or they land
    /// together, the quote with the swap's output and the plan as its hint booking exactly the unhinted swap.
    function _assertPlanQuoteAndSwapAgree(bool isToken0Out, uint128 amountIn, string memory what, Verdicts memory v)
        internal
    {
        (bool planned, bytes memory planRefusal) = _planVerdict(isToken0Out, amountIn);
        (bool quoted, uint256 out,,) = _quotedLegs(isToken0Out, amountIn);
        uint256 snap = vm.snapshotState();
        Run memory u = this.recordSwap(isToken0Out, amountIn, 0, false, 0);
        vm.revertToState(snap);
        assertEq(quoted, u.ok, string.concat(what, ": the quote lands exactly when the swap does"));
        assertEq(planned, u.ok, string.concat(what, ": the swap plan lands exactly when the swap does"));
        if (!u.ok) {
            assertEq(planRefusal, u.ret, string.concat(what, ": the swap plan refuses with the swap's own error"));
            if (bytes4(u.ret) == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector) ++v.cashShort;
            ++v.refused;
        } else {
            assertEq(out, u.out, string.concat(what, ": the quote pays the swap's output"));
            (, uint16 plan) = _quotedPlan(isToken0Out, amountIn);
            Run memory h = this.recordSwap(isToken0Out, amountIn, 0, true, plan);
            _assertSameRun(u, h, string.concat(what, ", hinted with its plan"));
            ++v.landed;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _firstRefused(bool isToken0Out, uint256 accepted) internal view returns (bool found_, uint256 refused_) {
        uint256 hi = type(uint128).max;
        (bool ok,) = _quotedOut(isToken0Out, uint128(accepted));
        if (!ok) return (false, 0);
        (ok,) = _quotedOut(isToken0Out, uint128(hi));
        if (ok) return (false, 0);
        while (hi - accepted > 1) {
            uint256 mid = accepted + (hi - accepted) / 2;
            (ok,) = _quotedOut(isToken0Out, uint128(mid));
            if (ok) accepted = mid;
            else hi = mid;
        }
        (found_, refused_) = (true, hi);
    }

    function _assertAroundTheRefusal(bool isToken0Out, uint128 past, string memory name, Verdicts memory v) internal {
        _assertPlanQuoteAndSwapAgree(isToken0Out, past, string.concat(name, ", past the capped last wall"), v);
        (bool found, uint256 refused) = _firstRefused(isToken0Out, past);
        if (!found) return;
        _assertPlanQuoteAndSwapAgree(
            isToken0Out, uint128(refused - 1), string.concat(name, ", the largest input the side lands"), v
        );
        _assertPlanQuoteAndSwapAgree(
            isToken0Out, uint128(refused), string.concat(name, ", the first input the side refuses"), v
        );
        _assertPlanQuoteAndSwapAgree(
            isToken0Out, uint128(refused + refused / 2), string.concat(name, ", past the side's refusal"), v
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cappedLentWalls_borrowedOutSide_planQuoteAndSwapRefuseTogether() public {
        Verdicts memory v;
        for (uint256 c; c < CURVES; ++c) {
            uint256 root = vm.snapshotState();
            Shape memory s = _cappedShape(1, c);
            bool isToken0Out = (c + 1) % 2 == 0;
            (bool capped, uint128 past) = _openCappedBook(s, isToken0Out);
            if (capped) _assertAroundTheRefusal(isToken0Out, past, _shapeName(s), v);
            vm.revertToStateAndDelete(root);
        }
        assertGt(v.landed, 0, "swaps the borrowed-out side lands were compared");
        assertGt(v.refused, 0, "swaps it refuses were compared");
        assertGt(v.cashShort, 0, "the side refused a swap for its cash");
    }

    /// forge-config: default.fuzz.runs = 32
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_cappedLentWalls_anyShapeAndInput(uint256 shapeSeed, uint256 amountSeed, uint16 wrongHint) public {
        Shape memory s = _seededShape(shapeSeed);
        bool isToken0Out = (shapeSeed >> 40) % 2 == 0;
        (bool capped, uint128 past) = _openCappedBook(s, isToken0Out);
        if (!capped) {
            _assertOutOfTheCurvesReach(s, _shapeName(s));
            return;
        }
        Coverage memory cov;
        Capped memory cap;
        uint128 amountIn = uint128(bound(amountSeed, past / 8 + 1, 2 * uint256(past)));
        _assertCappedSwap(isToken0Out, amountIn, wrongHint, _shapeName(s), cov, cap);
        _assertCappedSwap(
            isToken0Out, past, wrongHint, string.concat(_shapeName(s), ", past the capped last wall"), cov, cap
        );
        assertGt(cap.lastPartial, 0, "the swap past the walls left the last wall capped");
    }
}
