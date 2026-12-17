// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { OrderValue, SwapParams } from "../../src/UniPoolTypes.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairEffectiveState as EffState } from "../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../src/libraries/UniPoolPairSweepPlan.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

contract NearBracketPositioning {
    function positioning(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 b)
        external
        pure
        returns (uint256 netIn_, bool ok_)
    {
        (netIn_, ok_) = SweepPlan._curveInputToPriceForTest(c, isToken0Out, b);
    }
}

abstract contract UniPoolPairSweepNearBracketFixture is UniPoolPairWallSwapMatrixFixture {
    uint256 internal constant SETTLE_ROUNDS = 6;
    uint256 internal constant PUSH_STEPS = 96;
    uint256 internal constant EXACT_OUT_SLACK = 4;

    struct Book {
        int24 near;
        int24 inner;
        uint256 nearId;
        uint256 innerId;
        uint128 nearSize;
        uint128 innerSize;
        uint128 amountIn;
    }

    struct Outcome {
        uint256 out;
        uint256 nearOut;
        uint256 innerOut;
        uint256 nearLeft;
        uint256 innerLeft;
    }

    function _bracketEnds() internal view returns (uint256 pLo_, uint256 pHi_, uint256 scale_) {
        (uint64 ann, uint64 gamma, uint256 scale, uint256 d,,) = _p().getCurveParams();
        (,, pLo_) = EffState.bracketLo(ann, gamma, d);
        (,, pHi_) = EffState.bracketHi(ann, gamma, d);
        scale_ = scale;
    }

    function _pricePastNearEnd(bool isToken0Out, uint256 price) internal view returns (bool past_) {
        (uint256 pLo, uint256 pHi, uint256 scale) = _bracketEnds();
        uint256 target = Sweep._targetPwad(price, scale);
        past_ = isToken0Out ? target > pHi : target < pLo;
    }

    function _pastNearEnd(bool isToken0Out, int24 tick) internal view returns (bool past_) {
        past_ = _pricePastNearEnd(isToken0Out, TickMath._calcPriceAtTick(tick, grid));
    }

    function _step(bool isToken0Out, int24 tick, uint256 n) internal pure returns (int24 next_) {
        next_ = isToken0Out ? tick - int24(int256(n)) : tick + int24(int256(n));
    }

    function _firstInPath(bool isToken0Out) internal view returns (int24 tick_) {
        uint256 spot = pair.spotWad();
        tick_ = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, grid);
        if (isToken0Out) {
            if (TickMath._calcPriceAtTick(tick_, grid) >= spot) --tick_;
        } else {
            while (TickMath._calcPriceAtTick(tick_, grid) <= spot) ++tick_;
        }
    }

    function _nearTicks(bool isToken0Out, uint256 atLeast) internal view returns (bool enough_) {
        int24 tick = _firstInPath(isToken0Out);
        for (uint256 i; i < atLeast; ++i) {
            if (!_pastNearEnd(isToken0Out, _step(isToken0Out, tick, i))) return false;
        }
        enough_ = true;
    }

    function _nearSpan(bool isToken0Out, uint256 cap) internal view returns (uint256 span_) {
        int24 tick = _firstInPath(isToken0Out);
        while (span_ < cap && _pastNearEnd(isToken0Out, _step(isToken0Out, tick, span_))) ++span_;
    }

    function _firstInside(bool isToken0Out) internal view returns (int24 tick_) {
        tick_ = _firstInPath(isToken0Out);
        while (_pastNearEnd(isToken0Out, tick_)) tick_ = _step(isToken0Out, tick_, 1);
    }

    function _curveOnly(uint128 amountIn, bool isToken0Out) internal returns (bool ok_) {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(arb, amountIn);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        try _p()
            .swap(
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: arb, callBackData: "" }),
                uint16(0)
            ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _curveOnlyOut(bool isToken0Out, uint128 amountIn) internal returns (bool ok_, uint256 out_) {
        uint256 snap = vm.snapshotState();
        MockERC20Flex tout = _tokenOut(isToken0Out);
        uint256 before = tout.balanceOf(arb);
        ok_ = _curveOnly(amountIn, isToken0Out);
        out_ = tout.balanceOf(arb) - before;
        vm.revertToState(snap);
    }

    function _pushPastNearEnd(bool isToken0Out) internal returns (bool ok_) {
        uint128 amount = uint128(_reserveIn(!isToken0Out) / 16);
        for (uint256 i; i < PUSH_STEPS; ++i) {
            if (_nearTicks(isToken0Out, 2)) return true;
            if (amount == 0) return false;
            if (_curveOnly(amount, !isToken0Out)) amount += amount / 2;
            else amount /= 2;
        }
    }

    function _pullInside(bool isToken0Out) internal returns (bool ok_) {
        uint128 amount = uint128(_reserveIn(isToken0Out) / 400);
        for (uint256 i; i < PUSH_STEPS * 4; ++i) {
            if (!_pricePastNearEnd(isToken0Out, pair.spotWad())) return true;
            if (!_curveOnly(amount, isToken0Out)) amount /= 2;
            if (amount == 0) return false;
        }
    }

    function _settle() internal {
        _nextBlock(1 hours);
        pair.updateState();
    }

    function _settledPastNearEnd(bool isToken0Out) internal returns (bool ok_) {
        for (uint256 i; i < SETTLE_ROUNDS; ++i) {
            if (!_pushPastNearEnd(isToken0Out)) return false;
            _settle();
            if (_nearTicks(isToken0Out, 2)) return _unanchored(isToken0Out);
        }
    }

    function _anchoredPastNearEnd(bool isToken0Out) internal returns (bool ok_) {
        for (uint256 i; i < SETTLE_ROUNDS; ++i) {
            if (!_settledPastNearEnd(isToken0Out) || !_pullInside(isToken0Out)) return false;
            _settle();
            if (_pricePastNearEnd(isToken0Out, pair.spotWad())) continue;
            if (_pushPastNearEnd(isToken0Out)) return _anchorInside(isToken0Out);
        }
    }

    function _anchorInside(bool isToken0Out) internal view returns (bool inside_) {
        (uint256 priceBuy, uint256 priceSell) = _p().getPriceBand();
        uint256 anchor = isToken0Out ? priceSell : priceBuy;
        uint256 spot = pair.spotWad();
        inside_ = (isToken0Out ? anchor < spot : anchor > spot) && !_pricePastNearEnd(isToken0Out, anchor);
    }

    function _unanchored(bool isToken0Out) internal view returns (bool raw_) {
        (uint256 priceBuy, uint256 priceSell) = _p().getPriceBand();
        uint256 spot = pair.spotWad();
        raw_ = isToken0Out ? priceSell >= spot : priceBuy <= spot;
    }

    function _minSize(bool isToken0Out) internal view returns (uint128 size_) {
        (uint128 min0, uint128 min1) = _p().getMinTokenAmounts();
        size_ = isToken0Out ? min0 : min1;
    }

    function _planningCurve() internal view returns (CryptoSwapMath.CurveState memory c_) {
        (uint64 ann, uint64 gamma, uint256 scale, uint256 d, uint64 p0, uint64 p1) = _p().getCurveParams();
        (uint256 r0, uint256 r1) = _p().getReserves();
        c_ = CryptoSwapMath.CurveState({
            ann: ann, gamma: gamma, priceScale: scale, d: d, precision0: p0, precision1: p1, reserve0: r0, reserve1: r1
        });
    }

    function _precision(bool isToken0) internal view returns (uint256 precision_) {
        (,,,, uint64 p0, uint64 p1) = _p().getCurveParams();
        precision_ = isToken0 ? p0 : p1;
    }

    function _nearCost(bool isToken0Out, int24 tick, uint256 size) internal view returns (uint256 cost_) {
        cost_ = Sweep._outToInCeil(
            isToken0Out, size, TickMath._calcPriceAtTick(tick, grid), _precision(true), _precision(false)
        );
    }

    function _crumb(bool isToken0Out, int24 tick) internal view returns (uint256 crumb_) {
        uint256 b = TickMath._calcPriceAtTick(tick, grid);
        (uint256 p0, uint256 p1) = (_precision(true), _precision(false));
        crumb_ = isToken0Out
            ? FixedPointMathLib.fullMulDivUp(p1, b, 1e18) / p0 + 3
            : FixedPointMathLib.fullMulDivUp(p0, 1e18, b) / p1 + 3;
    }

    function _outcome(Book memory b, uint256 out) internal view returns (Outcome memory o_) {
        o_.out = out;
        if (b.nearId != 0) {
            OrderValue memory v = OrderBook.getOrderValue(_p(), b.nearId);
            (o_.nearOut, o_.nearLeft) = (v.fixedOutput, v.value);
        }
        if (b.innerId != 0) {
            OrderValue memory w = OrderBook.getOrderValue(_p(), b.innerId);
            (o_.innerOut, o_.innerLeft) = (w.fixedOutput, w.value);
        }
    }

    function _swapBook(bool isToken0Out, Book memory b, uint128 amountIn, string memory what)
        internal
        returns (Outcome memory o_)
    {
        (bool ok,) = _assertWallSwap(isToken0Out, amountIn, 0, what);
        assertTrue(ok, string.concat(what, ": the swap lands"));
        Run memory r = this.recordSwap(isToken0Out, amountIn, 0, false, 0);
        _check(what);
        o_ = _outcome(b, r.out);
    }

    function _wallOut(bool isToken0Out, uint256 amountIn) internal view returns (bool ok_, uint256 wallOut_) {
        try _p().quoteAmountOut(isToken0Out, uint128(amountIn)) returns (uint128, uint256 wallOut, uint256, uint256) {
            (ok_, wallOut_) = (true, wallOut);
        } catch { }
    }

    function _wallFillAmount(bool isToken0Out, uint256 wallOut) internal view returns (bool found_, uint128 amount_) {
        uint256 amount = _reserveIn(isToken0Out) / 64;
        for (uint256 i; i < 40 && amount <= _reserveIn(isToken0Out) * 64; ++i) {
            (bool ok, uint256 got) = _wallOut(isToken0Out, amount);
            if (ok && got >= wallOut) return (true, uint128(amount));
            amount += amount / 2;
        }
    }

    function _exactIn(bool isToken0Out, uint128 amountOut) internal view returns (bool ok_, uint128 amountIn_) {
        try _p().quoteAmountIn(isToken0Out, amountOut) returns (uint128 needIn, uint128) {
            (ok_, amountIn_) = (true, needIn);
        } catch { }
    }

    function _book(bool isToken0Out) internal returns (bool ok_, Book memory b_) {
        b_.near = _firstInPath(isToken0Out);
        b_.inner = _firstInside(isToken0Out);
        b_.nearSize = _minSize(isToken0Out);
        b_.innerSize = uint128(_reserveIn(!isToken0Out) / 400);
        b_.innerId = _place(maker, isToken0Out, b_.innerSize, b_.inner, false);
        (ok_, b_.amountIn) = _wallFillAmount(isToken0Out, b_.innerSize);
    }

    function _copy(Book memory b) internal pure returns (Book memory c_) {
        c_ = Book({
            near: b.near,
            inner: b.inner,
            nearId: b.nearId,
            innerId: b.innerId,
            nearSize: b.nearSize,
            innerSize: b.innerSize,
            amountIn: b.amountIn
        });
    }

    function _placeNear(bool isToken0Out, Book memory b, uint128 size) internal {
        b.nearId = _place(maker2, isToken0Out, size, b.near, false);
        assertTrue(_pastNearEnd(isToken0Out, b.near), "the near wall lies past the bracket's near end");
        assertTrue(!_pastNearEnd(isToken0Out, b.inner), "the inner wall lies inside the bracket");
    }

    function _assertSimulated(bool isToken0Out, uint128 amountIn, uint128 amountOut, string memory what) internal {
        uint256 snap = vm.snapshotState();
        address tin = address(_tokenIn(isToken0Out));
        (uint128 quotedOut,,,) = _p().quoteAmountOut(isToken0Out, amountIn);
        (uint128 quotedIn, uint128 delivered) = _p().quoteAmountIn(isToken0Out, amountOut);
        (uint128 simulatedOut,,,) = quoter.simulateAmountOut(address(pair), tin, amountIn);
        vm.revertToState(snap);
        (uint128 simulatedIn, uint128 simulatedDelivered) = quoter.simulateAmountIn(address(pair), tin, amountOut);
        vm.revertToState(snap);
        assertEq(simulatedOut, quotedOut, string.concat(what, ": the simulated exact-in is the quote"));
        assertEq(simulatedIn, quotedIn, string.concat(what, ": the simulated exact-out is the quote"));
        assertEq(simulatedDelivered, delivered, string.concat(what, ": the simulated exact-out delivers the quote"));
        assertGe(delivered, amountOut, string.concat(what, ": the exact-out quote delivers the output"));
    }

    function _assertNearWallHidesNothing(bool isToken0Out, Book memory book, string memory what) internal {
        uint256 snap = vm.snapshotState();
        (Outcome memory control, uint128 target, uint128 controlIn) = _control(isToken0Out, _copy(book), what);
        vm.revertToState(snap);
        _assertWithNearWall(isToken0Out, _copy(book), control, target, controlIn, what);
        vm.revertToState(snap);
        _assertInnerDustHidesNothing(isToken0Out, _copy(book), what);
        vm.revertToState(snap);
    }

    function _control(bool isToken0Out, Book memory b, string memory what)
        internal
        returns (Outcome memory control_, uint128 target_, uint128 controlIn_)
    {
        (target_,,,) = _p().quoteAmountOut(isToken0Out, b.amountIn);
        bool exact;
        (exact, controlIn_) = _exactIn(isToken0Out, target_);
        assertTrue(exact, string.concat(what, ": the control's exact-out quotes"));
        control_ = _swapBook(isToken0Out, b, b.amountIn, string.concat(what, ", no near wall"));
        assertEq(control_.innerLeft, 0, string.concat(what, ": without the near wall the inner wall fills whole"));
    }

    function _assertWithNearWall(
        bool isToken0Out,
        Book memory b,
        Outcome memory control,
        uint128 target,
        uint128 controlIn,
        string memory what
    ) internal {
        _placeNear(isToken0Out, b, b.nearSize);
        (bool exact, uint128 nearIn) = _exactIn(isToken0Out, target);
        assertTrue(exact, string.concat(what, ": the exact-out quotes with the near wall"));
        assertLe(
            nearIn, controlIn + EXACT_OUT_SLACK, string.concat(what, ": the exact-out costs no more with the near wall")
        );
        _assertSimulated(isToken0Out, b.amountIn, target, what);
        Outcome memory dust = _swapBook(isToken0Out, b, b.amountIn, string.concat(what, ", near wall"));
        _assertNothingHidden(isToken0Out, b, control, dust, what);
    }

    function _assertInnerDustHidesNothing(bool isToken0Out, Book memory c, string memory what) internal {
        c.near = _step(isToken0Out, c.inner, 1);
        c.nearId = _place(maker2, isToken0Out, c.nearSize, c.near, false);
        Outcome memory inside = _swapBook(isToken0Out, c, c.amountIn, string.concat(what, ", inner dust wall"));
        assertEq(inside.innerLeft, 0, string.concat(what, ": with a dust wall inside the bracket the inner wall fills"));
    }

    function _assertNothingHidden(
        bool isToken0Out,
        Book memory b,
        Outcome memory control,
        Outcome memory dust,
        string memory what
    ) internal view {
        assertEq(dust.innerOut, control.innerOut, string.concat(what, ": the inner wall fills exactly as without it"));
        assertEq(
            dust.innerLeft, control.innerLeft, string.concat(what, ": the inner wall is left exactly as without it")
        );
        assertGe(
            dust.out + _crumb(isToken0Out, b.near),
            control.out,
            string.concat(what, ": the taker receives at least as much, up to the near fill's rounding")
        );
        assertEq(dust.nearLeft, 0, string.concat(what, ": the near wall the swap passes fills whole"));
        assertGe(
            dust.nearOut,
            Sweep._outToIn(
                isToken0Out, b.nearSize, TickMath._calcPriceAtTick(b.near, grid), _precision(true), _precision(false)
            ),
            string.concat(what, ": the near wall's maker receives its tick price")
        );
    }

    function _boundaryBudget(bool isToken0Out, Book memory b, string memory what)
        internal
        view
        returns (uint128 amountIn_)
    {
        (bool reached, uint16 plan) = _quotedPlan(isToken0Out, b.amountIn);
        assertTrue(reached && plan >= 1, string.concat(what, ": a budget reaches the inner wall"));
        uint256 lo = 1;
        uint256 hi = b.amountIn;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (reached, plan) = _quotedPlan(isToken0Out, uint128(mid));
            if (reached && plan >= 1) hi = mid;
            else lo = mid;
        }
        amountIn_ = uint128(hi + _nearCost(isToken0Out, b.near, b.innerSize) / 2);
    }

    function _assertNearWallIsTheBoundary(bool isToken0Out, Book memory book, string memory what) internal {
        Book memory b = _copy(book);
        uint256 snap = vm.snapshotState();
        uint128 amountIn = _boundaryBudget(isToken0Out, b, what);
        Outcome memory control = _swapBook(isToken0Out, b, amountIn, string.concat(what, ", boundary control"));
        vm.revertToState(snap);

        _placeNear(isToken0Out, b, b.innerSize);
        (bool planned, uint16 plan) = _quotedPlan(isToken0Out, amountIn);
        assertTrue(planned && plan == 1, string.concat(what, ": the near wall is the swap's boundary"));
        _assertPositionedAtTheInnerWall(isToken0Out, b, amountIn, what);
        _assertTheInnerWallWaits(
            isToken0Out,
            b,
            control.out,
            _swapBook(isToken0Out, b, amountIn, string.concat(what, ", near boundary")),
            what
        );
        vm.revertToState(snap);
    }

    function _assertPositionedAtTheInnerWall(bool isToken0Out, Book memory b, uint128 amountIn, string memory what)
        internal
    {
        (,, uint256 residualNetIn,) = _p().quoteAmountOut(isToken0Out, amountIn);
        (uint256 positioning, bool inBracket) = new NearBracketPositioning()
            .positioning(_planningCurve(), isToken0Out, TickMath._calcPriceAtTick(b.inner, grid));
        assertTrue(inBracket, string.concat(what, ": the inner wall lies inside the bracket"));
        assertEq(residualNetIn, positioning, string.concat(what, ": the curve leg positions at the inner wall's price"));
    }

    function _assertTheInnerWallWaits(
        bool isToken0Out,
        Book memory b,
        uint256 controlOut,
        Outcome memory near,
        string memory what
    ) internal view {
        assertGt(near.nearOut, 0, string.concat(what, ": the near wall fills"));
        assertGt(near.nearLeft, 0, string.concat(what, ": in part"));
        assertEq(near.innerOut, 0, string.concat(what, ": the inner wall waits"));
        assertGe(
            near.out + _crumb(isToken0Out, b.near),
            controlOut,
            string.concat(what, ": the taker receives at least what the inner wall alone gave")
        );
    }

    function _assertAnchoredNearWallFillsFirst(bool isToken0Out, Book memory book, string memory what) internal {
        Book memory b = _copy(book);
        uint256 snap = vm.snapshotState();
        _placeNear(isToken0Out, b, b.innerSize);
        uint128 amountIn = uint128(_nearCost(isToken0Out, b.near, b.innerSize) / 4);
        (bool curveOk, uint256 curveOut) = _curveOnlyOut(isToken0Out, amountIn);
        assertTrue(curveOk, string.concat(what, ": the curve alone takes the swap"));
        (, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) = _p().quoteAmountOut(isToken0Out, amountIn);
        assertGt(wallOut, 0, string.concat(what, ": the quote fills the near wall"));
        assertEq(residualNetIn + residualOut, 0, string.concat(what, ": with no curve leg"));
        Outcome memory near = _swapBook(isToken0Out, b, amountIn, string.concat(what, ", near wall first"));
        assertGt(near.nearOut, 0, string.concat(what, ": the near wall behind the band price fills first"));
        assertGt(near.nearLeft, 0, string.concat(what, ": in part"));
        assertGe(
            near.out + _crumb(isToken0Out, b.near),
            curveOut,
            string.concat(what, ": the taker receives at least what the curve alone pays")
        );
        vm.revertToState(snap);
    }

    function _matrixShape(uint256 i) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        s_ = Shape({
            tier: _matrixTier(i),
            curve: i % CURVES,
            fee: uint8(i % 4),
            decimals0: decimals[i % 5][0],
            decimals1: decimals[i % 5][1]
        });
    }

    function _defaultShape() internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }

    function _what(Shape memory s, bool isToken0Out, bool anchored) internal view returns (string memory what_) {
        what_ = string.concat(
            _shapeName(s), isToken0Out ? ", token0 out" : ", token1 out", anchored ? ", band anchored" : ", raw"
        );
    }

    function _unanchoredCase(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        _openShape(s);
        if (!_settledPastNearEnd(isToken0Out)) return false;
        (bool ok, Book memory b) = _book(isToken0Out);
        if (!ok) return false;
        string memory what = _what(s, isToken0Out, false);
        _assertNearWallHidesNothing(isToken0Out, b, what);
        _assertNearWallIsTheBoundary(isToken0Out, b, what);
        ran_ = true;
    }

    function _anchoredCase(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        _openShape(s);
        if (!_anchoredPastNearEnd(isToken0Out)) return false;
        (bool ok, Book memory b) = _book(isToken0Out);
        if (!ok) return false;
        string memory what = _what(s, isToken0Out, true);
        _assertNearWallHidesNothing(isToken0Out, b, what);
        _assertAnchoredNearWallFillsFirst(isToken0Out, b, what);
        ran_ = true;
    }

    function _everyCurve(function(Shape memory, bool) internal returns (bool) run, uint256 atLeast) internal {
        uint256 ran;
        for (uint256 i; i < CURVES; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 snap = vm.snapshotState();
                if (run(_matrixShape(i), d == 0)) ++ran;
                vm.revertToState(snap);
            }
        }
        emit log_named_uint("matrix cases past the near end", ran);
        assertGe(ran, atLeast, "enough matrix cases reach the near side of the bracket");
    }

    function _bothDirections(function(Shape memory, bool) internal returns (bool) run, Shape memory s) internal {
        for (uint256 d; d < 2; ++d) {
            uint256 snap = vm.snapshotState();
            assertTrue(run(s, d == 0), "the pair reaches the near side of the bracket");
            vm.revertToState(snap);
        }
    }

    function _curveOnlyRefusal(bool isToken0Out, uint128 amountIn) internal returns (bytes4 selector_) {
        uint256 snap = vm.snapshotState();
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(arb, amountIn);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        try _p()
            .swap(
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: arb, callBackData: "" }),
                uint16(0)
            ) {
            vm.stopPrank();
        } catch (bytes memory reason) {
            vm.stopPrank();
            selector_ = bytes4(reason);
        }
        vm.revertToState(snap);
    }
}
