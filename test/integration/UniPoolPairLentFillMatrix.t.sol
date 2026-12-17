// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { FillTickParams, OrderFilledData, OrderValue, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLentWallMatrixFixture } from "./UniPoolPairLentWallMatrixFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillMatrixTest is UniPoolPairLentWallMatrixFixture {
    struct Outcome {
        uint256 hand;
        uint256 fillTick;
        uint256 swap;
        bool swapped;
        bool grown;
        uint256 orders;
    }

    uint8 internal feeMode;

    uint256 internal curve;

    struct Exec {
        bool ok;
        bytes err;
        uint256 out;
        uint256 used;
        uint256 wallOut;
        uint256 lentOut;
        uint256 lentFills;
        uint256 lentWholes;
        uint256 lentPartials;
        uint256 lentEndCount;
        uint256[] lentEnds;
    }

    struct Census {
        uint256 states;
        uint256 comparisons;
        uint256 revertsCompared;
        uint256 cashBound;
        uint256 frontEnvelopeBound;
        uint256 capacityBound;
        uint256 growthCapacityBound;
        uint256 lifted;
        uint256 overCapBlocked;
        uint256 multiLent;
        uint256 multiLentBound;
        uint256 parked;
        uint256 curvesSeen;
        uint256[4] lentByBps;
    }

    function _tryCancelCash(address holder, uint256 id, uint256 amountOut) internal returns (bool ok_, uint256 paid_) {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(holder);
        try pair.cancelOrder(id, amountOut, true, holder, batch) returns (uint256 c, bytes memory b) {
            OrderBook.keep(OrderBook.BOOK, address(pair), b);
            (ok_, paid_) = (true, c);
        } catch { }
    }

    function _cancelCashPasses(address holder, uint256 id, uint256 amountOut) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        (ok_,) = _tryCancelCash(holder, id, amountOut);
        vm.revertToStateAndDelete(snap);
    }

    function _cancelMaxCash(address holder, uint256 id) internal returns (uint256 paid_) {
        uint256 value = _p().getOrderValue(OrderBook.batchOf(address(pair), id), id).value;
        if (value == 0) return 0;
        bool ok;
        (ok, paid_) = _tryCancelCash(holder, id, 0);
        if (ok) return paid_;
        (uint128 minAmount,) = _p().getMinTokenAmounts();
        if (value <= minAmount || !_cancelCashPasses(holder, id, 1)) return 0;
        uint256 lo = 1;
        uint256 hi = value - minAmount;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo + 1) / 2;
            if (_cancelCashPasses(holder, id, mid)) lo = mid;
            else hi = mid - 1;
        }
        (ok, paid_) = _tryCancelCash(holder, id, lo);
        assertTrue(ok, "the largest admitted slice is paid");
    }

    function _build(uint256 seed, bool grow) internal {
        _arrangeBook(seed, true);
        _debt(seed >> 128);
        _settle(seed, grow);
    }

    function _handTotal() internal returns (uint256 paid_) {
        for (uint256 i; i < lentIds.length; ++i) {
            paid_ += _cancelMaxCash(bob, lentIds[i]);
            _check("after a hand cancel");
        }
    }

    function _fillTickTotal() internal returns (uint256 filled_) {
        MockERC20Flex tin = _tokenIn(true);
        uint128 amountIn = uint128(_reserveIn(true) * 4);
        tin.mint(arb, uint256(amountIn) * lentTicks.length);
        vm.prank(arb);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        for (uint256 i; i < lentTicks.length; ++i) {
            vm.prank(arb);
            try pair.fillTick(
                FillTickParams({ isToken0Out: true, tick: lentTicks[i], amountIn: amountIn, amountOut: 0, to: arb })
            ) { }
                catch { }
            _check("after a fillTick");
        }
        filled_ = _lentFilledToken0(vm.getRecordedLogs());
    }

    function _swapTotal() internal returns (bool ok_, uint256 filled_) {
        uint128 amountIn = _largestSwap();
        if (amountIn == 0) return (false, 0);
        _tokenIn(true).mint(taker, amountIn);
        vm.startPrank(taker);
        _tokenIn(true).approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok_) return (false, 0);
        filled_ = _lentFilledToken0(logs);
        _check("after the swap");
    }

    function _differential(uint256 seed, bool grow) internal returns (Outcome memory o_) {
        _build(seed, grow);
        o_ = _exits(grow);
    }

    function _exits(bool grow) internal returns (Outcome memory o_) {
        bool stale = _wallsStale();
        o_.orders = lentIds.length;
        o_.grown = grow;
        uint256 snap = vm.snapshotState();
        o_.hand = _handTotal();
        vm.revertToState(snap);
        o_.fillTick = _fillTickTotal();
        vm.revertToState(snap);
        if (stale) (o_.swapped, o_.swap) = _swapTotal();
        vm.revertToStateAndDelete(snap);
    }

    function _assertExitsLikeHand(Outcome memory o, string memory what) internal pure {
        assertLe(o.fillTick, o.hand + o.orders, string.concat(what, ": a fillTick pass never exits more than by hand"));
        if (o.swapped) {
            assertLe(o.swap, o.hand + o.orders, string.concat(what, ": a swap never exits more than by hand"));
        }
        if (o.grown) return;
        assertApproxEqAbs(o.fillTick, o.hand, 2 * o.orders, string.concat(what, ": a fillTick pass exits as by hand"));
        if (o.swapped) {
            assertApproxEqAbs(o.swap, o.hand, 2 * o.orders, string.concat(what, ": a swap exits as by hand"));
        }
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_lentFill_anyMatrixPairAndBook_exitsWhatHandCancelsPay(uint256 shapeSeed, uint256 bookSeed)
        public
    {
        Shape memory s = _seededShape(shapeSeed);
        _openLentShape(s, bookSeed);
        Outcome memory o = _differential(bookSeed, false);
        _assertExitsLikeHand(o, _shapeName(s));
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_lentFill_grownBook_neverExitsMoreThanHandCancelsPay(uint256 shapeSeed, uint256 bookSeed) public {
        Shape memory s = _seededShape(shapeSeed);
        _openLentShape(s, bookSeed);
        Outcome memory o = _differential(bookSeed, true);
        _assertExitsLikeHand(o, _shapeName(s));
    }

    function _lentValue() internal view returns (uint256 value_) {
        for (uint256 i; i < lentIds.length; ++i) {
            value_ += _p().getOrderValue(OrderBook.batchOf(address(pair), lentIds[i]), lentIds[i]).value;
        }
    }

    function test_lentFill_seededBooks_exitWhatHandCancelsPayWhereTheBudgetBinds() public {
        uint256 cut;
        uint256 cutSwapped;
        uint256 whole;
        for (uint256 i; i < 48; ++i) {
            uint256 root = vm.snapshotState();
            Shape memory s = _seededShape(uint256(keccak256(abi.encode("seeded shape", i))));
            uint256 bookSeed = uint256(keccak256(abi.encode("seeded book", i)));
            _openLentShape(s, bookSeed);
            Outcome memory o = _differential(bookSeed, false);
            _assertExitsLikeHand(o, _shapeName(s));
            if (o.hand + o.orders < _lentValue()) {
                ++cut;
                if (o.swapped) ++cutSwapped;
            } else if (o.hand != 0) {
                ++whole;
            }
            vm.revertToStateAndDelete(root);
        }
        emit log_named_uint("books whose hand cancels pay less than their lent value", cut);
        emit log_named_uint("  of which the swap leg ran", cutSwapped);
        emit log_named_uint("books whose hand cancels pay their whole lent value", whole);
        assertGt(cut, 0, "the exit budget cuts the hand cancels in some book");
        assertGt(cutSwapped, 0, "the exit budget cuts a book the swap leg fills");
        assertGt(whole, 0, "the hand cancels pay whole in some book");
    }

    function test_lentFill_everyCurve_exitsWhatHandCancelsPay() public {
        uint256 swapped;
        uint256 lent;
        for (uint256 c; c < CURVES; ++c) {
            uint256 root = vm.snapshotState();
            Shape memory s =
                Shape({ tier: _matrixTier(c % TIERS), curve: c, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
            uint256 bookSeed = uint256(keccak256(abi.encode("every curve", c)));
            _openLentShape(s, bookSeed);
            Outcome memory o = _differential(bookSeed, false);
            _assertExitsLikeHand(o, _shapeName(s));
            if (o.swapped) ++swapped;
            if (o.hand > 0) ++lent;
            vm.revertToStateAndDelete(root);
        }
        assertGt(swapped, CURVES / 2, "the swap leg runs across the curves");
        assertGt(lent, CURVES / 2, "the hand cancels pay across the curves");
    }

    function _open(uint256 shapeSeed, uint256 bookSeed) internal returns (string memory name_) {
        Shape memory s = _seededShape(shapeSeed);
        _openLentShape(s, bookSeed);
        feeMode = s.fee;
        curve = s.curve;
        name_ = _shapeName(s);
    }

    function _setLendBorrowBps(uint16 bps) internal {
        factory.setLendBorrowBps(bps, _pairList());
        _check("after the lend-borrow fraction");
    }

    function _buildBudgetState(uint256 seed, uint256 knobs) internal returns (bool grown_) {
        uint16[4] memory choices = [uint16(0), 5000, 9000, 10_000];
        uint16 bps = choices[knobs % 4];
        _setLendBorrowBps(bps);
        _arrangeBook(seed, (knobs >> 8) % 2 == 0);
        uint256 debtMode = (knobs >> 32) % 3;
        if (debtMode == 0) _debt(seed >> 128);
        if (debtMode == 1) _debtTo(bound(seed >> 128, 9700, 10_000));
        if (debtMode == 2) _debtTo(bound(seed >> 128, 7000, 9700));
        uint256 lower = (knobs >> 16) % 8;
        if (lower == 0) _setLendBorrowBps(0);
        if (lower == 1) _setLendBorrowBps(bps / 2);
        grown_ = (knobs >> 24) % 2 == 1;
        _settle(seed, grown_);
    }

    function _readFills(Exec memory e, Vm.Log[] memory logs) internal view {
        e.lentEnds = new uint256[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0) continue;
            e.wallOut += d.filledInput;
            if (!d.isLent) continue;
            e.lentOut += d.filledInput;
            ++e.lentFills;
            if (d.remainingFactorAfter == 0) ++e.lentWholes;
            else ++e.lentPartials;
            e.lentEnds[e.lentEndCount++] = e.wallOut;
        }
    }

    function _execFillTick(int24 tick, uint128 amountIn) internal returns (Exec memory e_) {
        token1.mint(arb, amountIn);
        vm.prank(arb);
        token1.approve(address(pair), type(uint256).max);
        uint256 in0 = token1.balanceOf(arb);
        uint256 out0 = token0.balanceOf(arb);
        vm.recordLogs();
        vm.prank(arb);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: arb })
        ) returns (
            uint128 out, uint128 used
        ) {
            (e_.ok, e_.out, e_.used) = (true, out, used);
        } catch (bytes memory err) {
            e_.err = err;
        }
        _readFills(e_, vm.getRecordedLogs());
        if (!e_.ok) return e_;
        assertEq(token0.balanceOf(arb) - out0, e_.out, "the fill pays what it returns");
        assertEq(in0 - token1.balanceOf(arb), e_.used, "the fill pulls what it returns");
        assertEq(e_.wallOut, e_.out, "the fill pays what its walls deliver");
        _check("after a fillTick");
    }

    function _execSwap(uint128 amountIn, uint128 minOut) internal returns (Exec memory e_) {
        token1.mint(taker, amountIn);
        vm.prank(taker);
        token1.approve(address(pair), type(uint256).max);
        uint256 in0 = token1.balanceOf(taker);
        uint256 out0 = token0.balanceOf(taker);
        vm.recordLogs();
        vm.prank(taker);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: minOut, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            e_.ok = true;
        } catch (bytes memory err) {
            e_.err = err;
        }
        _readFills(e_, vm.getRecordedLogs());
        if (!e_.ok) return e_;
        e_.out = token0.balanceOf(taker) - out0;
        e_.used = in0 - token1.balanceOf(taker);
        _check("after a swap");
    }

    function _quoteFillTick(int24 tick, uint128 amountIn)
        internal
        view
        returns (bool ok_, bytes memory err_, uint256 out_, uint256 used_)
    {
        try _p().quoteFillTick(true, tick, amountIn) returns (uint128 out, uint128 used) {
            (ok_, out_, used_) = (true, out, used);
        } catch (bytes memory err) {
            err_ = err;
        }
    }

    function _quoteSwap(uint128 amountIn)
        internal
        view
        returns (bool ok_, bytes memory err_, uint256 out_, uint256 wallOut_)
    {
        try _p().quoteAmountOut(true, amountIn) returns (uint128 out, uint256 wallOut, uint256, uint256) {
            (ok_, out_, wallOut_) = (true, out, wallOut);
        } catch (bytes memory err) {
            err_ = err;
        }
    }

    function _parkedByPreamble(Exec memory e) internal pure returns (bool parked_) {
        parked_ = !e.ok && bytes4(e.err) == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
    }

    function _assertSameOutcome(bool quoted, bytes memory quoteErr, Exec memory e, string memory what) internal pure {
        assertEq(e.ok, quoted, string.concat(what, ": the execution lands exactly when its quote does"));
        if (!quoted) assertEq(e.err, quoteErr, string.concat(what, ": the execution reverts with its quote's error"));
    }

    function _overCap() internal view returns (bool over_) {
        Ledger memory l = pair.ledger0();
        over_ = _p().getSideCap(true) < uint256(l.totalBorrowed) + l.frontedYield;
    }

    function _assertBlockedPastTheCap(Exec memory e, string memory what) internal view {
        if (_overCap()) assertEq(e.lentOut, 0, string.concat(what, ": a side past its cap fills no lent wall"));
    }

    function _fillTickCase(int24 tick, uint128 amountIn, string memory what, Census memory c)
        internal
        returns (Exec memory e_)
    {
        string memory label =
            string.concat(what, ", fillTick ", vm.toString(int256(tick)), " in ", vm.toString(amountIn));
        (bool quoted, bytes memory quoteErr, uint256 out, uint256 used) = _quoteFillTick(tick, amountIn);
        uint256 snap = vm.snapshotState();
        e_ = _execFillTick(tick, amountIn);
        vm.revertToStateAndDelete(snap);
        if (_parkedByPreamble(e_)) {
            ++c.parked;
            return e_;
        }
        _assertSameOutcome(quoted, quoteErr, e_, label);
        _assertBlockedPastTheCap(e_, label);
        ++c.comparisons;
        if (!quoted) {
            ++c.revertsCompared;
            return e_;
        }
        assertEq(e_.out, out, string.concat(label, ": the fill delivers its quote"));
        assertEq(e_.used, used, string.concat(label, ": the fill uses its quoted input"));
    }

    function _fillTickParity(uint256 k, uint256 amountSeed, string memory what, Census memory c)
        internal
        returns (Exec memory whole_)
    {
        uint128 huge = uint128(_reserveIn(true) * 4);
        whole_ = _fillTickCase(lentTicks[k], huge, what, c);
        if (whole_.ok && whole_.used > 1) _fillTickCase(lentTicks[k], uint128(whole_.used / 2), what, c);
        _fillTickCase(lentTicks[k], uint128(bound(uint256(keccak256(abi.encode(amountSeed, k))), 1, huge)), what, c);
    }

    function _swapCase(uint128 amountIn, string memory what, Census memory c) internal returns (Exec memory e_) {
        string memory label = string.concat(what, ", swap in ", vm.toString(amountIn));
        (bool quoted, bytes memory quoteErr, uint256 out, uint256 wallOut) = _quoteSwap(amountIn);
        uint256 snap = vm.snapshotState();
        e_ = _execSwap(amountIn, 0);
        vm.revertToStateAndDelete(snap);
        if (_parkedByPreamble(e_)) {
            ++c.parked;
            return e_;
        }
        _assertSameOutcome(quoted, quoteErr, e_, label);
        _assertBlockedPastTheCap(e_, label);
        ++c.comparisons;
        if (!quoted) {
            ++c.revertsCompared;
            return e_;
        }
        assertEq(e_.out, out, string.concat(label, ": the swap delivers its quote"));
        assertEq(e_.wallOut, wallOut, string.concat(label, ": the swap's walls deliver the quoted wall leg"));
        assertEq(e_.used, amountIn, string.concat(label, ": the swap uses its whole input"));
    }

    function _staticTakerFee() internal view returns (bool static_) {
        static_ = feeMode == STATIC_FEE || feeMode == MAKER_FEE;
    }

    function _exactOutCase(uint128 target, uint256 maxOut, string memory what, Census memory c) internal {
        string memory label = string.concat(what, ", exact out ", vm.toString(target));
        ++c.comparisons;
        try _p().quoteAmountIn(true, target) returns (uint128 needIn, uint128 delivered) {
            assertGe(delivered, target, string.concat(label, ": the exact-out quote delivers the target"));
            (bool quoted,, uint256 out, uint256 wallOut) = _quoteSwap(needIn);
            assertTrue(quoted, string.concat(label, ": the exact-out input quotes"));
            assertEq(out, delivered, string.concat(label, ": the exact-out quote is its own input's output"));
            uint256 snap = vm.snapshotState();
            Exec memory e = _execSwap(needIn, target);
            vm.revertToStateAndDelete(snap);
            if (_parkedByPreamble(e)) {
                ++c.parked;
                return;
            }
            assertTrue(e.ok, string.concat(label, ": the quoted input executes"));
            assertEq(e.out, delivered, string.concat(label, ": the quoted input delivers the quoted output"));
            assertEq(e.wallOut, wallOut, string.concat(label, ": the quoted input fills the quoted walls"));
            if (!_staticTakerFee() || needIn <= 1) return;
            snap = vm.snapshotState();
            e = _execSwap(needIn - 1, target);
            vm.revertToStateAndDelete(snap);
            assertFalse(e.ok, string.concat(label, ": one wei less falls short of the target"));
        } catch (bytes memory err) {
            ++c.revertsCompared;
            assertEq(
                bytes4(err),
                IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector,
                string.concat(label, ": the exact-out quote refuses only on the swap's liquidity gate")
            );
            if (!_staticTakerFee()) return;
            assertGe(
                uint256(target) + maxOut / 1e12,
                maxOut,
                string.concat(label, ": the exact-out quote refuses only an output at the top of the reachable range")
            );
        }
    }

    function _routedExactOut(uint128 target, string memory what) internal {
        uint128 needIn;
        uint128 delivered;
        try _p().quoteAmountIn(true, target) returns (uint128 quotedIn, uint128 quotedOut) {
            (needIn, delivered) = (quotedIn, quotedOut);
        } catch {
            return;
        }
        uint256 snap = vm.snapshotState();
        Run memory r = this.recordRoute(true, needIn, target, true, 0, false);
        vm.revertToStateAndDelete(snap);
        assertTrue(r.ok, string.concat(what, ": the routed exact-out swap executes"));
        assertEq(r.out, delivered, string.concat(what, ": the routed exact-out swap delivers the quoted output"));
    }

    function _swapParity(uint256 amountSeed, string memory what, Census memory c) internal returns (Exec memory top_) {
        uint128 largest = _largestSwap();
        top_ = _swapCase(largest, what, c);
        _swapCase(largest + 1, what, c);
        _swapCase(uint128(bound(amountSeed, 1, _reserveIn(true))), what, c);
        if (!top_.ok || top_.out == 0) return top_;
        uint256 n = top_.lentEndCount;
        for (uint256 j; j < n; ++j) {
            if (j != 0 && j + 1 != n) continue;
            uint256 end = top_.lentEnds[j];
            if (end > 1) _exactOutCase(uint128(end - 1), top_.out, what, c);
            _exactOutCase(uint128(end), top_.out, what, c);
            _exactOutCase(uint128(end + 1), top_.out, what, c);
        }
        _exactOutCase(uint128(top_.out), top_.out, what, c);
        _exactOutCase(uint128(top_.out + 1), top_.out, what, c);
        _exactOutCase(uint128(bound(amountSeed >> 128, 1, top_.out)), top_.out, what, c);
        _routedExactOut(uint128(n != 0 ? top_.lentEnds[0] : top_.out), what);
    }

    function _orderGrown(uint256 k) internal view returns (bool grown_) {
        OrderValue memory v = _p().getOrderValue(OrderBook.batchOf(address(pair), lentIds[k]), lentIds[k]);
        grown_ = v.value > v.principal;
    }

    function _orderValue(uint256 k) internal view returns (uint256 value_) {
        value_ = _p().getOrderValue(OrderBook.batchOf(address(pair), lentIds[k]), lentIds[k]).value;
    }

    function _classify(uint256 k, Exec memory e, Census memory c) internal {
        if (e.lentWholes != 0 || _orderValue(k) == 0 || _overCap()) return;
        uint128 huge = uint128(_reserveIn(true) * 4);
        uint256 snap = vm.snapshotState();
        factory.setBorrowLimitBps(9999, _pairList());
        uint256 widened = _execFillTick(lentTicks[k], huge).lentOut;
        vm.revertToState(snap);
        token0.mint(address(pair), _orderValue(k) + _unit(true));
        uint256 funded = _execFillTick(lentTicks[k], huge).lentOut;
        vm.revertToStateAndDelete(snap);
        bool capacity = widened > e.lentOut && funded == e.lentOut;
        if (funded > e.lentOut && widened == e.lentOut) ++c.cashBound;
        if (funded > e.lentOut && widened > e.lentOut) ++c.frontEnvelopeBound;
        if (capacity && _orderGrown(k)) ++c.growthCapacityBound;
        if (capacity && !_orderGrown(k)) ++c.capacityBound;
    }

    function _liftedBudget(bool grown) internal view returns (bool lifted_) {
        if (grown || _p().getLendBorrowBps() == 0 || lentIds.length == 0) return false;
        Ledger memory l = pair.ledger0();
        uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 cap = _p().getSideCap(true);
        uint256 lent = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
        lifted_ = cap > gross && cap - gross >= 2 * lent + _unit(true);
    }

    function _bpsIndex() internal view returns (uint256 index_) {
        uint256 bps = _p().getLendBorrowBps();
        index_ = bps == 0 ? 0 : bps == 5000 ? 1 : bps == 9000 ? 2 : bps == 10_000 ? 3 : 4;
    }

    function _censusState(uint256 i, Census memory c) internal {
        uint256 bookSeed = uint256(keccak256(abi.encode("census book", i)));
        string memory what = _open(uint256(keccak256(abi.encode("census shape", i))), bookSeed);
        uint256 coin = uint256(keccak256(abi.encode("census knobs", i)));
        uint256 knobs =
            (i % 4) | ((coin % 2) << 8) | (((i >> 2) % 8) << 16) | (((coin >> 1) % 2) << 24) | ((coin >> 2) % 3 << 32);
        bool grown = _buildBudgetState(bookSeed, knobs);
        uint256 amountSeed = uint256(keccak256(abi.encode("census amount", i)));
        ++c.states;
        c.curvesSeen |= 1 << curve;
        uint256 lentOut;
        for (uint256 k; k < lentTicks.length; ++k) {
            Exec memory e = _fillTickParity(k, amountSeed, what, c);
            lentOut += e.lentOut;
            _classify(k, e, c);
        }
        Exec memory top = _swapParity(amountSeed, what, c);
        lentOut += top.lentOut;
        if (top.lentFills >= 2) ++c.multiLent;
        if (top.lentFills >= 2 && top.lentPartials != 0) ++c.multiLentBound;
        if (_liftedBudget(grown) && lentOut != 0) ++c.lifted;
        if (_overCap() && _p().getLendBorrowBps() == 0 && lentIds.length != 0) ++c.overCapBlocked;
        uint256 b = _bpsIndex();
        if (b < 4 && lentOut != 0) ++c.lentByBps[b];
    }

    function _logCensus(Census memory c) internal {
        emit log_named_uint("states", c.states);
        emit log_named_uint("quote/execution comparisons", c.comparisons);
        emit log_named_uint("  of which both revert", c.revertsCompared);
        emit log_named_uint("executions refused by a parked liquidation preamble, not compared", c.parked);
        emit log_named_uint("lent walls cash-bound", c.cashBound);
        emit log_named_uint("lent walls bound by the growth front at its capacity envelope", c.frontEnvelopeBound);
        emit log_named_uint("lent walls capacity-bound, growth-free", c.capacityBound);
        emit log_named_uint("lent walls capacity-bound, grown", c.growthCapacityBound);
        emit log_named_uint("states with the capacity budget lifted and a lent fill", c.lifted);
        emit log_named_uint("states past the cap at lendBorrowBps 0 with lent walls", c.overCapBlocked);
        emit log_named_uint("swaps filling two lent walls or more", c.multiLent);
        emit log_named_uint("  of which a lent wall stays in part", c.multiLentBound);
        emit log_named_uint("states with a lent fill at lendBorrowBps 0", c.lentByBps[0]);
        emit log_named_uint("states with a lent fill at lendBorrowBps 5000", c.lentByBps[1]);
        emit log_named_uint("states with a lent fill at lendBorrowBps 9000", c.lentByBps[2]);
        emit log_named_uint("states with a lent fill at lendBorrowBps 10000", c.lentByBps[3]);
    }

    function test_quotes_lentBudgetRegimes_reachedAndExecutedAsQuoted() public {
        Census memory c;
        for (uint256 i; i < 128; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            _censusState(i, c);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
        }
        _logCensus(c);
        assertEq(c.curvesSeen, (1 << CURVES) - 1, "the census opens every curve of the matrix");
        assertGt(c.capacityBound, 0, "a growth-free lent wall bound by the principal-unit capacity");
        assertGt(c.growthCapacityBound, 0, "a grown lent wall bound by the capacity");
        assertGt(c.lifted, 0, "a pass with the capacity budget lifted");
        assertGt(c.overCapBlocked, 0, "a side past its cap at lendBorrowBps 0");
        assertGt(c.multiLent, 0, "a swap filling several lent walls");
        assertGt(c.multiLentBound, 0, "a swap filling several lent walls, one of them in part");
        for (uint256 b; b < 4; ++b) {
            assertGt(c.lentByBps[b], 0, "a lent fill at every lendBorrowBps");
        }
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_quoteFillTick_lentBudgetStates_isTheFillTickExecuted(
        uint256 shapeSeed,
        uint256 bookSeed,
        uint256 knobs,
        uint256 amountSeed
    ) public {
        string memory what = _open(shapeSeed, bookSeed);
        _buildBudgetState(bookSeed, knobs);
        Census memory c;
        for (uint256 k; k < lentTicks.length; ++k) {
            _fillTickParity(k, amountSeed, what, c);
        }
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_quoteSwaps_lentBudgetStates_areTheSwapsExecuted(
        uint256 shapeSeed,
        uint256 bookSeed,
        uint256 knobs,
        uint256 amountSeed
    ) public {
        string memory what = _open(shapeSeed, bookSeed);
        _buildBudgetState(bookSeed, knobs);
        Census memory c;
        _swapParity(amountSeed, what, c);
    }
}
