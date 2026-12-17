// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    FlipCell,
    LoanId,
    OrderFilledData,
    OrderValue,
    PairToken,
    SwapFlowData,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_FEE_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS, BPS_TO_PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairWallSwapMatrixFixture } from "../integration/UniPoolPairWallSwapMatrixFixture.t.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";

abstract contract HumanSpecSwapFixture is UniPoolPairWallSwapMatrixFixture {
    uint256 internal constant UNITS = 20_000;

    struct Settings {
        bool on;
        bool afterOrders;
        uint24 lp;
        uint24 protocol;
        uint24 makerLent;
        uint24 makerNonLent;
        uint24 outFee;
        uint64 feeGamma;
        uint24 utilizationMax;
        uint16 utilizationKink;
        uint64 priceDecay;
    }

    Settings internal settings;
    uint16 internal tickLimit = 3;

    function _feeEnvelope() internal pure returns (uint256 envelope_) {
        envelope_ = FixedPointMathLib.min(
            uint256(FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS),
            uint256(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS) * BPS_TO_PIPS - 1
        );
    }

    function _mix(uint256 seed, uint256 salt) internal pure returns (uint256 mixed_) {
        mixed_ = uint256(keccak256(abi.encode(seed, salt)));
    }

    function _edge(uint256 seed, uint256 lo, uint256 hi) internal pure returns (uint256 v_) {
        if (seed % 8 == 0) return lo;
        if (seed % 8 == 1) return hi;
        v_ = lo + (seed >> 3) % (hi - lo + 1);
    }

    function _drawGamma(uint256 seed) internal pure returns (uint256 gamma_) {
        if (seed % 8 == 0) return 1;
        if (seed % 8 == 1) return MAX_FEE_GAMMA;
        gamma_ = FixedPointMathLib.min(((seed >> 3) % 9 + 1) * 10 ** ((seed >> 16) % 18), MAX_FEE_GAMMA);
    }

    function _drawSettings(uint256 seed) internal pure returns (Settings memory c_) {
        uint256 envelope = _feeEnvelope();
        c_.on = true;
        c_.afterOrders = _mix(seed, 0) % 2 == 1;
        c_.lp = uint24(_edge(_mix(seed, 1), FactoryConstants.MIN_LP_SWAP_FEE_PIPS, envelope));
        c_.protocol = uint24(_edge(_mix(seed, 2), 0, envelope - c_.lp));
        c_.makerLent = uint24(_edge(_mix(seed, 3), 0, ONE_PIPS));
        c_.makerNonLent = uint24(_edge(_mix(seed, 4), 0, ONE_PIPS));
        uint256 top = c_.lp;
        if (_mix(seed, 5) % 2 == 1) {
            c_.outFee = uint24(_edge(_mix(seed, 6), c_.lp, envelope - c_.protocol));
            c_.feeGamma = uint64(_drawGamma(_mix(seed, 7)));
            top = c_.outFee;
        }
        if (_mix(seed, 8) % 2 == 1) {
            c_.utilizationMax = uint24(_edge(_mix(seed, 9), 0, envelope - c_.protocol - top));
        }
        c_.utilizationKink = uint16(_edge(_mix(seed, 10), BPS, type(uint16).max));
    }

    function _applySettings() internal {
        Settings memory c = settings;
        IUniPoolPair[] memory pairs = _pairList();
        uint256 worst = uint256(c.feeGamma == 0 ? c.lp : c.outFee) + c.protocol + c.utilizationMax;
        if (worst >= uint256(_p().getLiquidationPenaltyBps()) * BPS_TO_PIPS) {
            factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, pairs);
        }
        (, uint16 kink) = _p().getUtilizationFee();
        (,, uint24 burn) = _p().getFeesPips();
        factory.setDynamicFee(0, 0, pairs);
        factory.setUtilizationFee(0, kink, pairs);
        factory.setFees(c.lp, c.protocol, burn, 0, 0, 0, 0, pairs);
        if (c.feeGamma != 0) factory.setDynamicFee(c.outFee, c.feeGamma, pairs);
        factory.setUtilizationFee(c.utilizationMax, c.utilizationKink, pairs);
        factory.setMakerFees(c.makerLent, c.makerNonLent, pairs);
        if (c.priceDecay != 0) factory.setPriceDecay(c.priceDecay, pairs);
    }

    function _open(Shape memory s) internal {
        _openShape(s);
        if (settings.on && !settings.afterOrders) _applySettings();
    }

    function _ordersPlaced() internal {
        if (settings.on && settings.afterOrders) _applySettings();
    }

    function _makerShares() internal {
        if (!settings.on) factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
    }

    function _shapeAt(uint256 i) internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: _matrixTier(i + 1), curve: i, fee: uint8(i % 4), decimals0: 18, decimals1: 18 });
    }

    function _label(Shape memory s, bool isToken0Out) internal view returns (string memory label_) {
        label_ = string.concat(_shapeName(s), isToken0Out ? ", token0 out" : ", token1 out");
    }

    function _wallSize(bool isToken0Out) internal view returns (uint128 size_) {
        size_ = uint128(UNITS * _unit(isToken0Out));
    }

    function _tickAway(bool isToken0Out, uint256 steps) internal view returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = isToken0Out ? st - int24(int256(steps)) : st + 1 + int24(int256(steps));
    }

    function _value(uint256 id) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(_p(), id);
    }

    function _placeStrict(address who, bool inputIsToken0, uint128 amount, int24 tick, bool lent)
        internal
        returns (bool ok_, uint256 id_)
    {
        MockERC20Flex tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, amount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        try pair.placeOrder(inputIsToken0, tick, amount, lent, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            (ok_, id_) = (true, id);
        } catch { }
        vm.stopPrank();
    }

    function _placeLiquidityStrict(address who, bool inputIsToken0, uint128 amount, int24 tick)
        internal
        returns (bool ok_)
    {
        MockERC20Flex tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, amount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        try pair.placeLiquidity(tick, inputIsToken0 ? amount : 0, inputIsToken0 ? 0 : amount, 0, address(0)) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _curveOnlySwap(uint128 amountIn, bool isToken0Out) internal returns (bool ok_) {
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

    function _pushPast(bool isToken0Out, int24 tick) internal returns (bool passed_) {
        uint256 target = TickMath._calcPriceAtTick(tick, grid);
        for (uint256 i; i < 80; ++i) {
            uint256 spot = pair.spotWad();
            if (isToken0Out ? spot < target : spot > target) return true;
            if (!_curveOnlySwap(uint128(_reserveIn(isToken0Out) / 200), isToken0Out)) return false;
        }
    }

    function _quotedWallOut(bool isToken0Out, uint256 amountIn) internal view returns (bool ok_, uint256 wallOut_) {
        try _p().quoteAmountOut(isToken0Out, uint128(amountIn)) returns (uint128, uint256 wallOut, uint256, uint256) {
            (ok_, wallOut_) = (true, wallOut);
        } catch { }
    }

    function _amountForWallOut(bool isToken0Out, uint256 target)
        internal
        view
        returns (bool found_, uint128 amountIn_)
    {
        uint256 reserveIn = _reserveIn(isToken0Out);
        uint256[3] memory tops = [reserveIn / 8, reserveIn / 2, reserveIn];
        uint256 hi;
        for (uint256 i; i < tops.length && !found_; ++i) {
            (bool ok, uint256 wallOut) = _quotedWallOut(isToken0Out, tops[i]);
            if (ok && wallOut >= target) (found_, hi) = (true, tops[i]);
        }
        if (!found_) return (false, 0);
        uint256 lo = 1;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (bool ok, uint256 wallOut) = _quotedWallOut(isToken0Out, mid);
            if (ok && wallOut >= target) hi = mid;
            else lo = mid;
        }
        amountIn_ = uint128(hi);
    }

    function _swapOrFail(bool isToken0Out, uint128 amountIn, string memory what) internal returns (uint256 out_) {
        (bool quoted, uint128 quote) = _quotedOut(isToken0Out, amountIn);
        Run memory u = this.recordSwap(isToken0Out, amountIn, 0, false, 0);
        assertTrue(u.ok, string.concat(what, ": the swap lands"));
        assertTrue(quoted, string.concat(what, ": the quote lands"));
        assertEq(u.out, quote, string.concat(what, ": the swap pays what the quote said"));
        _check(what);
        out_ = u.out;
    }

    function _reserveOut(bool isToken0Out) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        reserve_ = isToken0Out ? r0 : r1;
    }

    function _spotAfter(bool isToken0Out, uint256 amountIn) internal returns (bool ok_, uint256 spot_) {
        if (amountIn == 0 || amountIn > type(uint128).max) return (false, 0);
        uint256 snap = vm.snapshotState();
        ok_ = _otherSwap(uint128(amountIn), isToken0Out);
        if (ok_) spot_ = pair.spotWad();
        vm.revertToStateAndDelete(snap);
    }

    function _amountToReach(bool isToken0Out, uint256 target) internal returns (bool found_, uint256 amountIn_) {
        uint256 hi = _reserveIn(isToken0Out);
        uint256 lo;
        for (uint256 i; i < 48 && hi - lo > 1; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            (bool ok, uint256 spot) = _spotAfter(isToken0Out, mid);
            if (ok && (isToken0Out ? spot > target : spot < target)) lo = mid;
            else hi = mid;
        }
        (bool landed, uint256 reached) = _spotAfter(isToken0Out, hi);
        found_ = landed && (isToken0Out ? reached <= target : reached >= target);
        amountIn_ = hi;
    }

    function _gapToThePoolPrice(int24 tick) internal view returns (uint256 gap_) {
        uint256 price = TickMath._calcPriceAtTick(tick, grid);
        uint256 spot = pair.spotWad();
        gap_ = price > spot ? price - spot : spot - price;
    }

    function _ordersPricedBetterThanTheCurveFillFirst(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _walls(3, UNITS, isToken0Out, false);
        _ordersPlaced();
        uint128 wall = _wallSize(isToken0Out);
        if (!_pushPast(isToken0Out, isToken0Out ? wallTicks[2] - 2 : wallTicks[2] + 2)) return false;
        assertGt(
            _gapToThePoolPrice(wallTicks[0]),
            _gapToThePoolPrice(wallTicks[1]),
            string.concat(what, ": the first order is the farthest from the pool price")
        );
        assertGt(
            _gapToThePoolPrice(wallTicks[1]),
            _gapToThePoolPrice(wallTicks[2]),
            string.concat(what, ": the third order is the nearest to the pool price")
        );
        for (uint256 i; i < 3; ++i) {
            assertEq(_value(orderIds[i]).fixedOutput, 0, string.concat(what, ": the curve-only swaps fill no order"));
            assertEq(_value(orderIds[i]).principal, wall, string.concat(what, ": every order still rests whole"));
        }

        (bool found, uint128 small) = _amountForWallOut(isToken0Out, wall / 4);
        if (!found) return false;
        {
            (uint128 out, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) =
                _p().quoteAmountOut(isToken0Out, small);
            assertEq(residualNetIn, 0, string.concat(what, ": nothing goes to the curve"));
            assertEq(residualOut, 0, string.concat(what, ": the curve pays nothing"));
            assertEq(wallOut, out, string.concat(what, ": the orders pay the whole output"));
            assertGt(out, pair.pureCurveOut(isToken0Out, small), string.concat(what, ": the taker beats the curve"));
        }
        uint256 reserveOut = _reserveOut(isToken0Out);
        _swapOrFail(isToken0Out, small, string.concat(what, ", small swap"));
        assertEq(_reserveOut(isToken0Out), reserveOut, string.concat(what, ": the curve's out reserve did not move"));
        assertGt(
            _value(orderIds[0]).fixedOutput,
            0,
            string.concat(what, ": the order farthest from the pool price is filled first")
        );
        assertEq(_value(orderIds[1]).fixedOutput, 0, string.concat(what, ": the next farthest order waits"));
        assertEq(_value(orderIds[1]).principal, wall, string.concat(what, ": the second-best order rests whole"));
        assertEq(_value(orderIds[2]).fixedOutput, 0, string.concat(what, ": the third-best order waits"));

        (found, small) = _amountForWallOut(isToken0Out, wall);
        if (!found) return false;
        _swapOrFail(isToken0Out, small, string.concat(what, ", second swap"));
        assertEq(
            _reserveOut(isToken0Out), reserveOut, string.concat(what, ": the curve's out reserve still did not move")
        );
        assertTrue(_value(orderIds[0]).closed, string.concat(what, ": the best-priced order is filled whole"));
        assertGt(_value(orderIds[1]).fixedOutput, 0, string.concat(what, ": then the second-best order starts"));
        assertGt(_value(orderIds[1]).principal, 0, string.concat(what, ": the second-best order is not finished"));
        assertEq(_value(orderIds[2]).fixedOutput, 0, string.concat(what, ": the third-best order still waits"));
        assertEq(_value(orderIds[2]).principal, wall, string.concat(what, ": the third-best order rests whole"));
        ran_ = true;
    }

    function _curveMovesOnlyUntilTheNextTickWithOrders(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        uint256[3] memory ids;
        for (uint256 i; i < 3; ++i) {
            ids[i] = _place(i % 2 == 0 ? maker : maker2, isToken0Out, wall, _tickAway(isToken0Out, 2 + i), false);
        }
        _ordersPlaced();

        (bool found, uint128 first) = _amountForWallOut(isToken0Out, 1);
        if (!found || first < 1000) return false;
        {
            uint128 before = first - 1;
            (bool quotedBefore,) = _quotedOut(isToken0Out, before);
            if (!quotedBefore) return false;
            (uint128 out, uint256 wallOut, uint256 residualNetIn,) = _p().quoteAmountOut(isToken0Out, before);
            assertEq(wallOut, 0, string.concat(what, ": one unit short of the first tick, no order pays"));
            assertGt(residualNetIn, 0, string.concat(what, ": one unit short of the first tick, the curve trades"));
            assertEq(
                out,
                pair.pureCurveOut(isToken0Out, before),
                string.concat(what, ": short of the first tick it is a curve swap")
            );
            uint256 snap = vm.snapshotState();
            _swapOrFail(isToken0Out, before, string.concat(what, ", short of the first tick"));
            for (uint256 i; i < 3; ++i) {
                assertEq(
                    _value(ids[i]).fixedOutput, 0, string.concat(what, ": short of the first tick, no order fills")
                );
                assertEq(_value(ids[i]).principal, wall, string.concat(what, ": short of the first tick, orders rest"));
            }
            vm.revertToStateAndDelete(snap);
        }

        uint128 some;
        (found, some) = _amountForWallOut(isToken0Out, wall / 2);
        if (!found) return false;
        {
            (uint128 out,, uint256 residualNetIn, uint256 residualOut) = _p().quoteAmountOut(isToken0Out, some);
            assertGt(residualNetIn, 0, string.concat(what, ": the curve trades up to the first tick"));
            assertGt(residualOut, 0, string.concat(what, ": the curve pays its part"));
            assertGe(out, pair.pureCurveOut(isToken0Out, some), string.concat(what, ": orders never worsen the swap"));
            uint256 snap = vm.snapshotState();
            _swapOrFail(isToken0Out, some, string.concat(what, ", into the first tick"));
            assertGt(_value(ids[0]).fixedOutput, 0, string.concat(what, ": the first tick's order fills"));
            assertEq(_value(ids[1]).fixedOutput, 0, string.concat(what, ": the second tick's order waits"));
            assertEq(_value(ids[1]).principal, wall, string.concat(what, ": the second tick's order rests whole"));
            assertEq(_value(ids[2]).fixedOutput, 0, string.concat(what, ": the third tick's order waits"));
            vm.revertToStateAndDelete(snap);
        }

        (found, some) = _amountForWallOut(isToken0Out, 2 * uint256(wall) + wall / 2);
        if (!found) return false;
        _swapOrFail(isToken0Out, some, string.concat(what, ", into the third tick"));
        assertTrue(_value(ids[0]).closed, string.concat(what, ": the first tick's order is filled whole"));
        assertTrue(_value(ids[1]).closed, string.concat(what, ": the second tick's order is filled whole"));
        assertGt(_value(ids[2]).fixedOutput, 0, string.concat(what, ": the third tick's order fills"));
        assertGt(_value(ids[2]).principal, 0, string.concat(what, ": the third tick's order is not finished"));
        ran_ = true;
    }

    function _sameTickOrdersWithoutYieldFillFirst(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placedLent, uint256 lentId) = _placeStrict(maker2, isToken0Out, wall, tick, true);
        (bool placedPlain, uint256 plainId) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placedLent || !placedPlain) return false;
        _ordersPlaced();
        OrderValue memory lentBefore = _value(lentId);
        assertGt(lentBefore.shares, 0, string.concat(what, ": the lent order holds supply shares"));

        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, wall / 2);
        if (!found) return false;
        _swapOrFail(isToken0Out, amountIn, string.concat(what, ", half of the plain order"));
        assertGt(_value(plainId).fixedOutput, 0, string.concat(what, ": the order without yield fills first"));
        assertFalse(_value(plainId).closed, string.concat(what, ": the order without yield is not finished"));
        assertEq(_value(lentId).yieldOutput, 0, string.concat(what, ": the order with yield waits"));
        assertEq(_value(lentId).shares, lentBefore.shares, string.concat(what, ": the order with yield rests whole"));

        (found, amountIn) = _amountForWallOut(isToken0Out, wall);
        if (!found) return false;
        _swapOrFail(isToken0Out, amountIn, string.concat(what, ", past the plain order"));
        assertTrue(_value(plainId).closed, string.concat(what, ": the order without yield is filled whole"));
        assertGt(_value(lentId).yieldOutput, 0, string.concat(what, ": then the order with yield fills"));
        ran_ = true;
    }

    function _sameTickPlainOrderAndLiquidityOrderShareTheFill(Shape memory s, bool isToken0Out)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placedPlain, uint256 plainId) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placedPlain || !_placeLiquidityStrict(maker2, isToken0Out, wall, tick)) return false;
        _ordersPlaced();
        uint256 plainBefore = _value(plainId).principal;
        (uint256 legBefore, uint256 otherBefore) = _liquidityLegs(isToken0Out, tick);
        assertGt(legBefore, 0, string.concat(what, ": the liquidity order rests on the swap's out token"));
        assertEq(otherBefore, 0, string.concat(what, ": the liquidity order holds none of the swap's in token"));

        {
            (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, wall / 2);
            if (!found) return false;
            _swapOrFail(isToken0Out, amountIn, string.concat(what, ", a quarter of each"));
        }
        _assertBothAreFilledInProportion(isToken0Out, tick, plainId, plainBefore, legBefore, what);
        ran_ = true;
    }

    function _assertBothAreFilledInProportion(
        bool isToken0Out,
        int24 tick,
        uint256 plainId,
        uint256 plainBefore,
        uint256 legBefore,
        string memory what
    ) internal view {
        uint256 plainAfter = _value(plainId).principal;
        (uint256 legAfter, uint256 otherAfter) = _liquidityLegs(isToken0Out, tick);
        assertLt(plainAfter, plainBefore, string.concat(what, ": the plain order is filled"));
        assertLt(legAfter, legBefore, string.concat(what, ": the liquidity order is filled"));
        assertGt(otherAfter, 0, string.concat(what, ": the liquidity order holds its proceeds"));
        assertApproxEqRel(
            plainAfter * legBefore, legAfter * plainBefore, 1e12, string.concat(what, ": both are filled in proportion")
        );
    }

    function _liquidityLegs(bool isToken0Out, int24 tick) internal view returns (uint256 leg_, uint256 other_) {
        (uint256 amount0, uint256 amount1) = _p().previewLiquidityClose(maker2, tick, 1e18);
        (leg_, other_) = isToken0Out ? (amount0, amount1) : (amount1, amount0);
    }

    function _betterPricedTickFillsFirstEvenWhenItsOrderYields(Shape memory s, bool isToken0Out)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        (bool placedPlain, uint256 plainId) = _placeStrict(maker, isToken0Out, wall, _tickAway(isToken0Out, 3), false);
        (bool placedLent, uint256 lentId) = _placeStrict(maker2, isToken0Out, wall, _tickAway(isToken0Out, 2), true);
        if (!placedLent || !placedPlain) return false;
        _ordersPlaced();

        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, wall / 2);
        if (!found) return false;
        _swapOrFail(isToken0Out, amountIn, string.concat(what, ", into the nearer tick"));
        assertGt(_value(lentId).yieldOutput, 0, string.concat(what, ": the nearer tick's order with yield fills"));
        assertEq(_value(plainId).fixedOutput, 0, string.concat(what, ": the farther tick's plain order waits"));
        assertEq(_value(plainId).principal, wall, string.concat(what, ": the farther tick's plain order rests whole"));
        ran_ = true;
    }

    function _aBorrowInTheSwapsTransactionMakesTheOrderWithYieldWait(Shape memory s, bool isToken0Out)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        int24 far = _tickAway(isToken0Out, 3);
        (bool placedPlain, uint256 plainId) = _placeStrict(maker, isToken0Out, wall, far, false);
        (bool placedLent, uint256 lentId) = _placeStrict(maker2, isToken0Out, wall, _tickAway(isToken0Out, 2), true);
        if (!placedLent || !placedPlain) return false;
        _ordersPlaced();
        if (!_pushPast(isToken0Out, isToken0Out ? far - 1 : far + 1)) return false;
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, wall / 4);
        if (!found) return false;
        ran_ = _assertTheOrderWithYieldWaitsForTheNextTransaction(isToken0Out, amountIn, plainId, lentId, what);
    }

    function _assertTheOrderWithYieldWaitsForTheNextTransaction(
        bool isToken0Out,
        uint128 amountIn,
        uint256 plainId,
        uint256 lentId,
        string memory what
    ) internal returns (bool ran_) {
        BorrowParams memory loan =
            _borrowParams(isToken0Out, uint128(_reserveOut(isToken0Out) / 100), _ticksFor(0.4e18));
        if (!_borrowLands(isToken0Out, loan)) return false;
        uint256 lentShares = _value(lentId).shares;
        uint256 paidAlone;
        {
            uint256 snap = vm.snapshotState();
            paidAlone = _swapOrFail(isToken0Out, amountIn, string.concat(what, ", no borrow in the transaction"));
            assertGt(
                _value(lentId).yieldOutput,
                0,
                string.concat(what, ": with no borrow in its transaction, the swap fills the order with yield first")
            );
            assertEq(
                _value(plainId).fixedOutput,
                0,
                string.concat(what, ": with no borrow in its transaction, the worse-priced plain order waits")
            );
            vm.revertToStateAndDelete(snap);
        }
        uint256 paid = _borrowThenSwapInOneTransaction(isToken0Out, loan, amountIn);
        _check(string.concat(what, ", borrow then swap in one transaction"));
        console2.log(
            string.concat(
                "BORROW-THEN-SWAP|",
                what,
                "|the same swap pays its taker, with no borrow in its transaction ",
                vm.toString(paidAlone),
                "|after a borrow of the token in its transaction ",
                vm.toString(paid)
            )
        );
        assertEq(
            _value(lentId).yieldOutput,
            0,
            string.concat(what, ": in the transaction of a borrow of its token, the order with yield is not filled")
        );
        assertEq(
            _value(lentId).shares,
            lentShares,
            string.concat(what, ": in the transaction of a borrow of its token, the order with yield rests whole")
        );
        uint256 plainEarned = _value(plainId).fixedOutput;
        assertGt(plainEarned, 0, string.concat(what, ": that swap fills the worse-priced plain order instead"));
        assertLt(
            paid, paidAlone, string.concat(what, ": that swap pays its taker less than the order with yield would")
        );
        _swapOrFail(isToken0Out, amountIn, string.concat(what, ", next transaction"));
        assertGt(
            _value(lentId).yieldOutput,
            0,
            string.concat(what, ": in the next transaction the order with yield fills first again")
        );
        assertEq(
            _value(plainId).fixedOutput,
            plainEarned,
            string.concat(what, ": in the next transaction the worse-priced plain order waits again")
        );
        ran_ = true;
    }

    function _borrowLands(bool isToken0, BorrowParams memory loan) internal returns (bool lands_) {
        uint256 snap = vm.snapshotState();
        MockERC20Flex collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, _reserveIn(isToken0));
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(loan) returns (LoanId, uint128, bytes memory) {
            lands_ = true;
        } catch { }
        vm.stopPrank();
        vm.revertToStateAndDelete(snap);
    }

    function _borrowThenSwapInOneTransaction(bool isToken0Out, BorrowParams memory loan, uint128 amountIn)
        internal
        returns (uint256 paid_)
    {
        HumanSpecBorrowThenSwapActor actor = new HumanSpecBorrowThenSwapActor();
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(address(actor), _reserveIn(isToken0Out) + amountIn);
        uint256 before = _tokenOut(isToken0Out).balanceOf(taker);
        bytes memory batch = actor.borrowThenSwap(
            _p(),
            tin,
            loan,
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        paid_ = _tokenOut(isToken0Out).balanceOf(taker) - before;
    }

    uint256 internal constant ONE_PIPS = 1_000_000;
    uint24 internal constant MAKER_SHARE_LENT = 100_000;
    uint24 internal constant MAKER_SHARE_NON_LENT = 900_000;

    struct Flow {
        SwapFlowData d;
        uint256 fills;
        uint256 filledInput;
        uint256 makerOutput;
        uint256 makerFee;
        uint256 recentered;
        OrderFilledData[] each;
        int24[] ticks;
    }

    struct Booked {
        uint256 out;
        uint256 used;
        uint256 fills;
        uint256 filledInput;
        uint256 makerOutput;
        uint256 makerFee;
        uint256 protocolFees0;
        uint256 protocolFees1;
        uint256 reserve0;
        uint256 reserve1;
        uint256 liquidityLeg;
        uint256 liquidityOther;
        bytes32 pairState;
        uint256 pairWrites;
        OrderValue plain;
        OrderValue lent;
    }

    struct TickProbe {
        bool isToken0Out;
        int24 tick;
        uint128 amountIn;
        uint256 plainId;
        uint256 lentId;
    }

    function _everyShape(function(Shape memory, bool) internal returns (bool) rule, uint256 atLeast) internal {
        uint256 ran;
        for (uint256 i; i < 10; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                Shape memory s = _shapeAt(i);
                bool ok = rule(s, d == 0);
                console2.log(string.concat(ok ? "RAN|" : "SKIPPED|", _label(s, d == 0)));
                if (ok) ++ran;
                vm.revertToStateAndDelete(root);
            }
        }
        assertGe(ran, atLeast, "the rule is exercised across the matrix");
    }

    function _decode(Vm.Log[] memory logs) internal view returns (Flow memory f_) {
        f_.each = new OrderFilledData[](logs.length);
        f_.ticks = new int24[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                f_.d = abi.decode(logs[i].data, (SwapFlowData));
            } else if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory o = abi.decode(logs[i].data, (OrderFilledData));
                f_.each[f_.fills] = o;
                f_.ticks[f_.fills] = int24(uint24(uint256(logs[i].topics[1]) >> 232));
                ++f_.fills;
                f_.filledInput += o.filledInput;
                f_.makerOutput += o.makerOutput;
                f_.makerFee += o.makerFee;
            } else if (logs[i].topics[0] == IUniPoolPairCore.RepegCommitted.selector) {
                ++f_.recentered;
            }
        }
    }

    function _swapFlow(bool isToken0Out, uint128 amountIn, string memory what) internal returns (Flow memory f_) {
        (bool quoted, uint128 quote) = _quotedOut(isToken0Out, amountIn);
        (Run memory u, Vm.Log[] memory logs) = _swapRunLogged(isToken0Out, amountIn, 0, false, 0);
        assertTrue(u.ok, string.concat(what, ": the swap lands"));
        assertTrue(quoted, string.concat(what, ": the quote lands"));
        assertEq(u.out, quote, string.concat(what, ": the swap pays what the quote said"));
        _check(what);
        f_ = _decode(logs);
        assertEq(f_.d.amountOut, u.out, string.concat(what, ": the Swap event carries the output"));
        assertEq(f_.d.amountIn, amountIn, string.concat(what, ": the Swap event carries the input"));
    }

    function _cappedSwapFlow(bool isToken0Out, uint128 amountIn, uint16 cap)
        internal
        returns (Flow memory f_, uint256 out_)
    {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(taker, amountIn);
        vm.prank(taker);
        tin.approve(address(pair), type(uint256).max);
        uint256 before = tout.balanceOf(taker);
        vm.recordLogs();
        vm.prank(taker);
        _p()
            .swap(
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" }),
                cap
            );
        f_ = _decode(vm.getRecordedLogs());
        out_ = tout.balanceOf(taker) - before;
    }

    function _fillRun(bool isToken0Out, int24 tick, uint128 amountIn)
        internal
        returns (Run memory r_, Flow memory f_, uint128 used_)
    {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(arb, amountIn);
        vm.prank(arb);
        tin.approve(address(pair), type(uint256).max);
        uint256 before = tout.balanceOf(arb);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(arb);
        try _p()
            .fillTick(
                FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: arb })
            ) returns (
            uint128, uint128 used
        ) {
            (r_.ok, used_) = (true, used);
        } catch (bytes memory reason) {
            r_.ret = reason;
        }
        Vm.Log[] memory logs = _close(r_, tout.balanceOf(arb) - before);
        f_ = _decode(logs);
    }

    function _fillFlow(bool isToken0Out, int24 tick, uint128 amountIn, string memory what)
        internal
        returns (Run memory r_, Flow memory f_, uint128 used_)
    {
        (bool quoted, uint256 quotedOut, uint256 quotedUsed) = _quotedFill(isToken0Out, tick, amountIn);
        (r_, f_, used_) = _fillRun(isToken0Out, tick, amountIn);
        assertTrue(r_.ok, string.concat(what, ": the tick fill lands"));
        assertTrue(quoted, string.concat(what, ": the tick fill quote lands"));
        assertEq(r_.out, quotedOut, string.concat(what, ": the tick fill pays what its quote said"));
        assertEq(used_, quotedUsed, string.concat(what, ": the tick fill charges what its quote said"));
        _check(what);
    }

    function _quotedFill(bool isToken0Out, int24 tick, uint256 amountIn)
        internal
        view
        returns (bool ok_, uint256 out_, uint256 used_)
    {
        try _p().quoteFillTick(isToken0Out, tick, uint128(amountIn)) returns (uint128 out, uint128 used) {
            (ok_, out_, used_) = (true, out, used);
        } catch { }
    }

    function _amountForTickOut(bool isToken0Out, int24 tick, uint256 target)
        internal
        view
        returns (bool found_, uint128 amountIn_)
    {
        uint256 hi = _reserveIn(isToken0Out);
        (bool ok, uint256 out,) = _quotedFill(isToken0Out, tick, hi);
        if (!ok || out < target) return (false, 0);
        uint256 lo = 1;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (ok, out,) = _quotedFill(isToken0Out, tick, mid);
            if (ok && out >= target) hi = mid;
            else lo = mid;
        }
        (found_, amountIn_) = (true, uint128(hi));
    }

    function _precisions() internal view returns (uint256 p0_, uint256 p1_) {
        p0_ = uint256(10) ** (18 - token0.decimals());
        p1_ = uint256(10) ** (18 - token1.decimals());
    }

    function _tickPriceGap(bool isToken0Out, int24 tick, OrderFilledData memory o)
        internal
        view
        returns (uint256 gap_, uint256 allowed_)
    {
        uint256 b = TickMath._calcPriceAtTick(tick, grid);
        (uint256 p0, uint256 p1) = _precisions();
        (uint256 v0, uint256 v1) =
            isToken0Out ? (o.filledInput * p0, o.makerOutput * p1) : (o.makerOutput * p0, o.filledInput * p1);
        uint256 atTick = FixedPointMathLib.fullMulDiv(v1, b, 1e18);
        gap_ = v0 > atTick ? v0 - atTick : atTick - v0;
        allowed_ = p0 + FixedPointMathLib.fullMulDivUp(p1, b, 1e18) + 1;
    }

    function _crumb(bool isToken0Out, int24 tick) internal view returns (uint256 crumb_) {
        uint256 b = TickMath._calcPriceAtTick(tick, grid);
        (uint256 p0, uint256 p1) = _precisions();
        crumb_ = isToken0Out
            ? FixedPointMathLib.fullMulDivUp(p0, 1e18, b) / p1 + 3
            : FixedPointMathLib.fullMulDivUp(p1, b, 1e18) / p0 + 3;
    }

    function _assertPaidTheTickPrice(bool isToken0Out, int24 tick, OrderFilledData memory o, string memory what)
        internal
        view
    {
        (uint256 gap, uint256 allowed) = _tickPriceGap(isToken0Out, tick, o);
        assertLe(gap, allowed, string.concat(what, ": the maker is paid the tick's price on all it sold"));
    }

    function _assertMakerFeeIsItsShareOfTheBaseFee(OrderFilledData memory o, string memory what) internal view {
        (uint24 lentPips, uint24 nonLentPips) = _p().getMakerFeesPips();
        (uint24 lpPips,,) = _p().getFeesPips();
        uint256 ceiling = o.makerOutput * lpPips * (o.isLent ? lentPips : nonLentPips);
        assertLe(
            o.makerFee * ONE_PIPS * ONE_PIPS, ceiling, string.concat(what, ": the maker's fee is at most its share")
        );
        assertGe(
            (o.makerFee + 2) * ONE_PIPS * ONE_PIPS,
            ceiling,
            string.concat(what, ": the maker's fee is its share of the base fee")
        );
    }

    function _assertFeeRates(SwapFlowData memory d, string memory what) internal view {
        (uint24 lpPips, uint24 protocolPips,) = _p().getFeesPips();
        (uint24 outPips, uint64 feeGamma) = _p().getDynamicFeeParams();
        (uint24 utilizationPips,) = _p().getUtilizationFee();
        uint256 base = uint256(lpPips) + protocolPips;
        assertGe(d.totalSwapFeePips, base, string.concat(what, ": the taker pays at least the base fee"));
        assertLe(
            d.totalSwapFeePips,
            uint256(feeGamma == 0 ? lpPips : outPips) + protocolPips + utilizationPips,
            string.concat(what, ": the taker pays at most the worst-case fee")
        );
        if (feeGamma == 0 && utilizationPips == 0) {
            assertEq(d.totalSwapFeePips, base, string.concat(what, ": with no surcharge the fee is the base fee"));
        }
        assertLe(
            uint256(d.protocolFee) * ONE_PIPS,
            uint256(d.amountIn) * protocolPips,
            string.concat(what, ": the protocol takes at most its rate")
        );
        assertGt(
            (uint256(d.protocolFee) + 1) * ONE_PIPS,
            uint256(d.amountIn) * protocolPips,
            string.concat(what, ": the protocol takes its rate on all the taker sent")
        );
    }

    function _liquidityLegsOf(address holder, bool isToken0Out, int24 tick)
        internal
        view
        returns (uint256 leg_, uint256 other_)
    {
        (uint256 amount0, uint256 amount1) = _p().previewLiquidityClose(holder, tick, 1e18);
        (leg_, other_) = isToken0Out ? (amount0, amount1) : (amount1, amount0);
    }

    function _protocolFeesIn(bool isToken0Out) internal view returns (uint256 fees_) {
        (uint256 fees0, uint256 fees1) = _p().getAccumulatedProtocolFees();
        fees_ = isToken0Out ? fees1 : fees0;
    }

    function _borrowedBps(bool isToken0) internal view returns (uint256 bps_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint256 borrowed = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
        bps_ = borrowed * 10_000 / (isToken0 ? r0 : r1);
    }

    function _borrowHeavily(bool isToken0, uint256 targetBps) internal returns (uint256 reachedBps_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        MockERC20Flex collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, (isToken0 ? r1 : r0) * 4);
        uint128 slice = uint128((isToken0 ? r0 : r1) / 25);
        for (uint256 i; i < 30; ++i) {
            if (_borrowedBps(isToken0) >= targetBps) break;
            BorrowParams memory bp = _borrowParams(isToken0, slice, _ticksFor(0.4e18) + int24(int256(i)));
            vm.startPrank(borrower);
            collateral.approve(address(pair), type(uint256).max);
            try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            } catch { }
            vm.stopPrank();
        }
        reachedBps_ = _borrowedBps(isToken0);
    }

    function cancelWhole(address who, uint256 id) external returns (uint256 cancelled_) {
        vm.prank(who);
        cancelled_ = OrderBook.cancelOrder(_p(), id, 0, true, who);
    }

    function _collect(address who, uint256 id) internal returns (uint256 collected_) {
        vm.startPrank(who);
        (collected_,) = OrderBook.collectOrder(_p(), id, who);
        vm.stopPrank();
    }

    function _assertSameValue(OrderValue memory a, OrderValue memory b, string memory what) internal pure {
        assertEq(b.closed, a.closed, string.concat(what, ": filled whole on both paths or on neither"));
        assertEq(b.principal, a.principal, string.concat(what, ": the same principal still rests"));
        assertEq(b.shares, a.shares, string.concat(what, ": the same shares still rest"));
        assertEq(b.value, a.value, string.concat(what, ": the same value still rests"));
        assertEq(b.fixedOutput, a.fixedOutput, string.concat(what, ": the same proceeds without yield"));
        assertEq(b.yieldOutput, a.yieldOutput, string.concat(what, ": the same proceeds with yield"));
    }

    function _swapFlowNoWorseThanTheCurve(bool isToken0Out, uint128 amountIn, string memory what)
        internal
        returns (Flow memory f_)
    {
        uint256 curveAlone = pair.pureCurveOut(isToken0Out, amountIn);
        f_ = _swapFlow(isToken0Out, amountIn, what);
        assertGe(
            f_.d.amountOut, curveAlone, string.concat(what, ": the orders never cost the taker more than the curve")
        );
    }

    function _assertEveryFillPaysItsMaker(Flow memory f, bool isToken0Out, int24 tick, string memory what)
        internal
        view
    {
        (uint24 lentShare, uint24 nonLentShare) = _p().getMakerFeesPips();
        for (uint256 i; i < f.fills; ++i) {
            assertEq(f.ticks[i], tick, string.concat(what, ": the fill is on the orders' tick"));
            _assertPaidTheTickPrice(isToken0Out, tick, f.each[i], what);
            _assertMakerFeeIsItsShareOfTheBaseFee(f.each[i], what);
            if ((f.each[i].isLent ? lentShare : nonLentShare) == 0) {
                assertEq(f.each[i].makerFee, 0, string.concat(what, ": a kind of order with no share earns no fee"));
            }
        }
        assertEq(f.d.makerFee, f.makerFee, string.concat(what, ": the swap's maker fee is the sum of its fills'"));
        assertLe(
            uint256(f.d.makerFee) * ONE_PIPS,
            (uint256(f.d.lpFee) + f.d.makerFee) * FixedPointMathLib.max(uint256(lentShare), uint256(nonLentShare)),
            string.concat(what, ": the makers take at most their share of the LPs' fee")
        );
        if (f.fills == 2 && !f.each[0].isLent && f.each[1].isLent) {
            assertApproxEqAbs(
                f.each[0].makerFee * f.each[1].makerOutput * lentShare,
                f.each[1].makerFee * f.each[0].makerOutput * nonLentShare,
                2 * (f.each[1].makerOutput * lentShare + f.each[0].makerOutput * nonLentShare),
                string.concat(what, ": each kind of order has its own share")
            );
        }
    }

    function _takerFeeIsSplitBetweenMakerLpAndProtocol(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _makerShares();
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placedLent, uint256 lentId) = _placeStrict(maker2, isToken0Out, wall, tick, true);
        (bool placedPlain, uint256 plainId) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placedPlain) return false;
        _ordersPlaced();
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, uint256(wall) + (placedLent ? wall / 2 : 0));
        if (!found) (found, amountIn) = _amountForWallOut(isToken0Out, wall);
        if (!found) return false;
        Flow memory f = _assertTheTakerFeeIsSharedOut(isToken0Out, tick, amountIn, plainId, what);
        if (f.fills == 2) {
            assertTrue(f.each[1].isLent, string.concat(what, ": the order with yield fills second"));
            assertApproxEqAbs(
                _value(lentId).yieldOutput,
                f.each[1].makerOutput + f.each[1].makerFee,
                2,
                string.concat(what, ": the lent maker is owed its tick-price proceeds plus its fee")
            );
            console2.log(string.concat("ALSO|lent share|", what));
        }
        ran_ = true;
    }

    function _assertTheTakerFeeIsSharedOut(
        bool isToken0Out,
        int24 tick,
        uint128 amountIn,
        uint256 plainId,
        string memory what
    ) internal returns (Flow memory f_) {
        uint256 protocolBefore = _protocolFeesIn(isToken0Out);
        uint256 reserveInBefore = _reserveIn(isToken0Out);
        uint256 reserveOutBefore = _reserveOut(isToken0Out);
        f_ = _swapFlowNoWorseThanTheCurve(isToken0Out, amountIn, what);
        assertGe(f_.fills, 1, string.concat(what, ": the order without yield fills"));
        assertFalse(f_.each[0].isLent, string.concat(what, ": the order without yield fills first"));
        _assertEveryFillPaysItsMaker(f_, isToken0Out, tick, what);
        assertApproxEqAbs(
            _value(plainId).fixedOutput,
            f_.each[0].makerOutput + f_.each[0].makerFee,
            2,
            string.concat(what, ": the plain maker is owed its tick-price proceeds plus its fee")
        );
        _assertFeeRates(f_.d, what);
        assertEq(
            _protocolFeesIn(isToken0Out) - protocolBefore,
            f_.d.protocolFee,
            string.concat(what, ": the protocol's part is booked to the protocol")
        );
        assertGt(f_.d.lpFee, 0, string.concat(what, ": the LPs keep their part"));
        assertEq(
            _reserveIn(isToken0Out) - reserveInBefore,
            f_.d.residualNetIn + f_.d.lpFee,
            string.concat(what, ": the LPs' part stays in the reserve")
        );
        assertEq(
            reserveOutBefore - _reserveOut(isToken0Out),
            f_.d.residualOut,
            string.concat(what, ": only the curve part leaves the reserve")
        );
        uint256 accounted = uint256(f_.d.protocolFee) + f_.d.lpFee + f_.d.makerFee + f_.makerOutput + f_.d.residualNetIn;
        assertLe(accounted, amountIn, string.concat(what, ": nobody receives more than the taker paid"));
        assertLe(
            amountIn - accounted,
            _crumb(isToken0Out, tick) * f_.fills + 2,
            string.concat(what, ": all the taker paid is shared out")
        );
    }

    function _dynamicSurplusGoesToThePool(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        if (s.fee != DYNAMIC_FEE && s.fee != UTILIZATION_FEE) return false;
        string memory what = _label(s, isToken0Out);
        _openShape(s);
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placedPlain,) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placedPlain) return false;
        if (s.fee == UTILIZATION_FEE) {
            if (!_pushPast(isToken0Out, isToken0Out ? tick - 1 : tick + 1)) return false;
            console2.log("BORROWED-BPS|", _borrowHeavily(isToken0Out, uint256(_p().getBorrowLimitBps()) - 100), what);
        } else {
            _placeStrict(maker2, isToken0Out, wall, tick, true);
        }
        (bool found, uint128 amountIn) =
            _amountForWallOut(isToken0Out, s.fee == DYNAMIC_FEE ? 2 * uint256(wall) : uint256(wall));
        if (!found) return false;
        if (s.fee == UTILIZATION_FEE) {
            uint128 deeper = amountIn + uint128(_reserveIn(isToken0Out) / 40);
            (bool quoted,) = _quotedOut(isToken0Out, deeper);
            if (quoted) amountIn = deeper;
        }
        uint256 snap = vm.snapshotState();
        Flow memory on = _swapFlow(isToken0Out, amountIn, string.concat(what, ", surcharge on"));
        vm.revertToStateAndDelete(snap);
        if (s.fee == DYNAMIC_FEE) {
            factory.setDynamicFee(0, 0, _pairList());
        } else {
            (, uint16 kink) = _p().getUtilizationFee();
            factory.setUtilizationFee(0, kink, _pairList());
        }
        Flow memory off = _swapFlow(isToken0Out, amountIn, string.concat(what, ", surcharge off"));
        ran_ = _assertTheSurplusWentToThePool(on, off, what) != 0;
    }

    function _assertTheSurplusWentToThePool(Flow memory on, Flow memory off, string memory what)
        internal
        view
        returns (uint256 surchargePips_)
    {
        assertEq(on.fills, off.fills, string.concat(what, ": the same orders fill with and without the surcharge"));
        assertGe(on.fills, 1, string.concat(what, ": an order fills"));
        for (uint256 i; i < on.fills; ++i) {
            assertEq(on.each[i].filledInput, off.each[i].filledInput, string.concat(what, ": the same amount fills"));
            assertEq(on.each[i].makerOutput, off.each[i].makerOutput, string.concat(what, ": the same proceeds"));
            assertEq(
                on.each[i].makerFee,
                off.each[i].makerFee,
                string.concat(what, ": the maker's fee ignores the surcharge")
            );
            _assertMakerFeeIsItsShareOfTheBaseFee(on.each[i], what);
        }
        assertEq(
            on.d.protocolFee, off.d.protocolFee, string.concat(what, ": the protocol's part ignores the surcharge")
        );
        assertGe(on.d.totalSwapFeePips, off.d.totalSwapFeePips, string.concat(what, ": the surcharge only adds"));
        surchargePips_ = on.d.totalSwapFeePips - off.d.totalSwapFeePips;
        assertApproxEqAbs(
            uint256(on.d.lpFee) - off.d.lpFee,
            uint256(on.d.amountIn) * surchargePips_ / ONE_PIPS,
            2,
            string.concat(what, ": the whole surcharge goes to the LPs")
        );
        if (surchargePips_ != 0) console2.log("SURCHARGE-PIPS|", surchargePips_, what);
    }

    function _sameKindOrdersShareAFillInProportion(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        (bool withoutYield, bool withYield, uint256[4] memory ids) =
            _placeTwoOrdersOfEachKind(isToken0Out, _tickAway(isToken0Out, 2));
        if (!withoutYield) return false;
        _ordersPlaced();
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, 2 * uint256(wall));
        if (!found) return false;
        _swapOrFail(isToken0Out, amountIn, string.concat(what, ", half of the orders without yield"));
        {
            OrderValue memory a = _value(ids[0]);
            OrderValue memory b = _value(ids[1]);
            assertFalse(a.closed, string.concat(what, ": the first order placed is not served first"));
            assertGt(b.fixedOutput, 0, string.concat(what, ": the second order placed fills too"));
            assertApproxEqRel(a.principal * 3, b.principal, 1e10, string.concat(what, ": both rest in proportion"));
            assertApproxEqRel(a.fixedOutput * 3, b.fixedOutput, 1e10, string.concat(what, ": both earn in proportion"));
            assertApproxEqRel(a.principal, wall / 2, 1e10, string.concat(what, ": each is half filled"));
        }
        ran_ = true;
        if (!withYield) return ran_;
        (found, amountIn) = _amountForWallOut(isToken0Out, 2 * uint256(wall) + 3 * uint256(wall) / 2);
        if (!found) return ran_;
        _swapOrFail(isToken0Out, amountIn, string.concat(what, ", half of the orders with yield"));
        assertTrue(_value(ids[0]).closed, string.concat(what, ": the orders without yield are filled whole first"));
        assertTrue(_value(ids[1]).closed, string.concat(what, ": the orders without yield are filled whole first"));
        {
            OrderValue memory c = _value(ids[2]);
            OrderValue memory d = _value(ids[3]);
            assertFalse(c.closed, string.concat(what, ": the first order with yield is not served first"));
            assertGt(c.yieldOutput, 0, string.concat(what, ": the first order with yield fills"));
            assertApproxEqRel(c.yieldOutput * 2, d.yieldOutput, 1e10, string.concat(what, ": yield orders earn alike"));
            assertApproxEqRel(c.shares * 2, d.shares, 1e10, string.concat(what, ": yield orders rest alike"));
        }
        console2.log(string.concat("ALSO|lent group|", what));
    }

    function _placeTwoOrdersOfEachKind(bool isToken0Out, int24 tick)
        internal
        returns (bool withoutYield_, bool withYield_, uint256[4] memory ids_)
    {
        uint128 wall = _wallSize(isToken0Out);
        bool placedFirst;
        bool placedSecond;
        (placedFirst, ids_[0]) = _placeStrict(maker, isToken0Out, wall, tick, false);
        (placedSecond, ids_[1]) = _placeStrict(maker2, isToken0Out, 3 * wall, tick, false);
        withoutYield_ = placedFirst && placedSecond;
        if (!withoutYield_) return (false, false, ids_);
        (placedFirst, ids_[2]) = _placeStrict(maker, isToken0Out, wall, tick, true);
        (placedSecond, ids_[3]) = _placeStrict(maker2, isToken0Out, 2 * wall, tick, true);
        withYield_ = placedFirst && placedSecond;
    }

    function _changeEveryFeeSetting() internal {
        (uint24 lentShare, uint24 nonLentShare) = _p().getMakerFeesPips();
        (uint24 lpPips, uint24 protocolPips, uint24 burn) = _p().getFeesPips();
        (, uint16 kink) = _p().getUtilizationFee();
        IUniPoolPair[] memory pairs = _pairList();
        factory.setMakerFees(uint24(ONE_PIPS - lentShare), uint24(ONE_PIPS - nonLentShare), pairs);
        factory.setDynamicFee(0, 0, pairs);
        factory.setUtilizationFee(0, kink, pairs);
        factory.setFees(lpPips == 1 ? 2 : 1, protocolPips == 0 ? 1 : 0, burn, 0, 0, 0, 0, pairs);
    }

    function _filledOrdersWaitForTheirMakerToCollect(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _makerShares();
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placedLent, uint256 lentId) = _placeStrict(maker2, isToken0Out, wall, tick, true);
        (bool placedPlain, uint256 plainId) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placedPlain) return false;
        _ordersPlaced();
        MockERC20Flex proceeds = _tokenIn(isToken0Out);
        uint256 makerBefore = proceeds.balanceOf(maker);
        uint256 maker2Before = proceeds.balanceOf(maker2);
        {
            (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, uint256(wall) + (placedLent ? wall / 2 : 0));
            if (!found) (found, amountIn) = _amountForWallOut(isToken0Out, wall);
            if (!found) return false;
            _swapOrFail(isToken0Out, amountIn, what);
        }
        assertEq(proceeds.balanceOf(maker), makerBefore, string.concat(what, ": the swap sends the maker nothing"));
        assertEq(proceeds.balanceOf(maker2), maker2Before, string.concat(what, ": the swap sends the maker nothing"));
        uint256 owed = _value(plainId).fixedOutput;
        assertGt(owed, 0, string.concat(what, ": the plain order's proceeds wait in the pool"));
        {
            uint256 lentOwed = placedLent ? _value(lentId).yieldOutput : 0;
            _changeEveryFeeSetting();
            assertEq(
                _value(plainId).fixedOutput,
                owed,
                string.concat(what, ": a later change of the fee settings leaves what the maker earned")
            );
            if (placedLent) {
                assertEq(
                    _value(lentId).yieldOutput,
                    lentOwed,
                    string.concat(what, ": a later change of the fee settings leaves what the lent maker earned")
                );
            }
        }
        assertEq(_collect(maker, plainId), owed, string.concat(what, ": the collect pays what the view said"));
        assertEq(proceeds.balanceOf(maker) - makerBefore, owed, string.concat(what, ": the maker receives it"));
        assertEq(_value(plainId).fixedOutput, 0, string.concat(what, ": nothing is left to collect"));
        _check(string.concat(what, ", plain collect"));
        ran_ = true;
        owed = placedLent ? _value(lentId).yieldOutput : 0;
        if (owed == 0) return ran_;
        assertEq(_collect(maker2, lentId), owed, string.concat(what, ": the lent collect pays what the view said"));
        assertEq(proceeds.balanceOf(maker2) - maker2Before, owed, string.concat(what, ": the lent maker receives it"));
        _check(string.concat(what, ", lent collect"));
        console2.log(string.concat("ALSO|lent collect|", what));
    }

    function _filledLiquidityOrderRestsOnTheOtherSideAtTheSameTick(Shape memory s, bool isToken0Out)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _makerShares();
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        if (!_placeLiquidityStrict(maker2, isToken0Out, wall, tick)) return false;
        _ordersPlaced();
        (uint256 legBefore,) = _liquidityLegsOf(maker2, isToken0Out, tick);
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, wall);
        if (!found) return false;
        Flow memory f = _swapFlow(isToken0Out, amountIn, what);
        assertEq(f.fills, 1, string.concat(what, ": the liquidity order fills"));
        _assertPaidTheTickPrice(isToken0Out, tick, f.each[0], what);
        _assertMakerFeeIsItsShareOfTheBaseFee(f.each[0], what);
        (uint256 leg, uint256 other) = _liquidityLegsOf(maker2, isToken0Out, tick);
        assertEq(leg, 0, string.concat(what, ": nothing is left on the side it sold"));
        assertApproxEqAbs(
            other,
            f.each[0].makerOutput + f.each[0].makerFee,
            2,
            string.concat(what, ": it holds its proceeds, fee included")
        );
        {
            ExecBucket memory opposite = _p().getExecBucketDead(tick, !isToken0Out);
            FlipCell memory cell = _p().getFlipCell(tick);
            assertGt(opposite.potNorm, 0, string.concat(what, ": the proceeds rest on the other side, same tick"));
            assertEq(isToken0Out ? cell.idle1 : cell.idle0, 0, string.concat(what, ": none of it sits idle"));
        }
        (found, amountIn) = _amountForWallOut(!isToken0Out, other);
        if (!found) return false;
        _assertTheWayBack(isToken0Out, tick, amountIn, legBefore, f.each[0].makerFee, what);
        ran_ = true;
    }

    function _assertTheWayBack(
        bool isToken0Out,
        int24 tick,
        uint128 amountIn,
        uint256 legBefore,
        uint256 feeOnTheWayThere,
        string memory what
    ) internal {
        Flow memory g = _swapFlow(!isToken0Out, amountIn, string.concat(what, ", the way back"));
        bool refilled;
        uint256 feeOnTheWayBack;
        for (uint256 i; i < g.fills; ++i) {
            if (g.ticks[i] != tick) continue;
            refilled = true;
            feeOnTheWayBack += g.each[i].makerFee;
            _assertPaidTheTickPrice(!isToken0Out, tick, g.each[i], string.concat(what, ", the way back"));
            _assertMakerFeeIsItsShareOfTheBaseFee(g.each[i], string.concat(what, ", the way back"));
        }
        assertTrue(refilled, string.concat(what, ": the way back fills it at the same tick"));
        (uint256 leg, uint256 other) = _liquidityLegsOf(maker2, isToken0Out, tick);
        assertEq(other, 0, string.concat(what, ": the way back takes all the proceeds"));
        uint256 slack = 4 * _crumb(!isToken0Out, tick) + 4;
        assertGe(
            leg + slack,
            legBefore + feeOnTheWayBack,
            string.concat(what, ": after a round trip it holds what it started with plus the fees it earned")
        );
        (, uint24 nonLentShare) = _p().getMakerFeesPips();
        if (nonLentShare == 0) {
            assertLe(leg, legBefore, string.concat(what, ": with no maker share a round trip earns nothing"));
        }
        if (feeOnTheWayThere != 0 && feeOnTheWayBack > slack) {
            assertGt(leg, legBefore, string.concat(what, ": with a maker share a round trip earns the fees"));
        }
    }

    function _assertOnlyTheBestFill(bool isToken0Out, uint128 amountIn, bool stale, string memory what)
        internal
        returns (bool ran_)
    {
        uint128 wall = _wallSize(isToken0Out);
        factory.setFillTicks(0, tickLimit, _pairList());
        (, uint16 limit) = _p().getFillTicks();
        {
            (, uint256 wallOut,,) = _p().quoteAmountOut(isToken0Out, amountIn);
            assertEq(wallOut, uint256(limit) * wall, string.concat(what, ": the quote counts the limit's ticks"));
        }
        Flow memory f = _swapFlow(isToken0Out, amountIn, what);
        assertEq(f.d.wallOut, uint256(limit) * wall, string.concat(what, ": the limit's ticks of orders fill"));
        assertGt(f.d.residualNetIn, 0, string.concat(what, ": the rest of the swap goes to the curve"));
        for (uint256 i; i < 5; ++i) {
            OrderValue memory v = _value(orderIds[i]);
            if (i < limit) {
                assertTrue(v.closed, string.concat(what, ": the best-priced orders are filled whole"));
            } else {
                assertEq(v.fixedOutput, 0, string.concat(what, ": the orders past the limit are not filled"));
                assertEq(v.principal, wall, string.concat(what, ": the orders past the limit rest whole"));
            }
        }
        uint256 spot = pair.spotWad();
        uint256 next = TickMath._calcPriceAtTick(wallTicks[limit], grid);
        if (isToken0Out ? spot >= next : spot <= next) return stale;
        (bool found, uint128 small) = _amountForWallOut(isToken0Out, wall / 2);
        if (!found) return false;
        Flow memory g = _swapFlow(isToken0Out, small, string.concat(what, ", next swap"));
        assertEq(g.d.residualNetIn, 0, string.concat(what, ": the next swap starts with the orders left behind"));
        assertGt(
            _value(orderIds[limit]).fixedOutput, 0, string.concat(what, ": the best order left behind fills first")
        );
        if (limit < 4) {
            assertEq(
                _value(orderIds[limit + 1]).fixedOutput, 0, string.concat(what, ": the other order left behind waits")
            );
        }
        ran_ = true;
    }

    function _swapFillsAtMostTheTickLimitThenUsesTheCurve(Shape memory s, bool isToken0Out)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _walls(5, UNITS, isToken0Out, false);
        _ordersPlaced();
        (bool found, uint128 amountIn) =
            _amountForWallOut(isToken0Out, 4 * uint256(_wallSize(isToken0Out)) + _wallSize(isToken0Out) / 2);
        if (!found) return false;
        ran_ = _assertOnlyTheBestFill(isToken0Out, amountIn, false, what);
    }

    function _moreOvertakenTicksThanTheLimit(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _walls(5, UNITS, isToken0Out, false);
        _ordersPlaced();
        if (!_pushPast(isToken0Out, isToken0Out ? wallTicks[4] - 1 : wallTicks[4] + 1)) return false;
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, 5 * uint256(_wallSize(isToken0Out)));
        if (!found) return false;
        ran_ = _assertOnlyTheBestFill(isToken0Out, amountIn, true, string.concat(what, ", overtaken"));
    }

    function _cappedSwapPaysItsCappedQuote(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _walls(5, UNITS, isToken0Out, false);
        _ordersPlaced();
        uint128 wall = _wallSize(isToken0Out);
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, 4 * uint256(wall) + wall / 2);
        if (!found) return false;
        ran_ = _assertCapsAreClampedToThePairBounds(isToken0Out, amountIn, what);
    }

    function _assertCapsAreClampedToThePairBounds(bool isToken0Out, uint128 amountIn, string memory what)
        internal
        returns (bool ran_)
    {
        (uint16 minTicks, uint16 maxTicks) = _p().getFillTicks();
        (, uint256 uncapped,,) = _p().quoteAmountOut(isToken0Out, amountIn);
        uint16[6] memory caps = [uint16(0), 1, 2, 4, 64, type(uint16).max];
        for (uint256 i; i < caps.length; ++i) {
            uint256 snap = vm.snapshotState();
            uint256 effective = caps[i] < minTicks ? minTicks : caps[i] > maxTicks ? maxTicks : caps[i];
            _assertTheCappedSwapFillsItsTicks(isToken0Out, amountIn, caps[i], effective, uncapped, what);
            vm.revertToStateAndDelete(snap);
        }
        ran_ = true;
    }

    function _assertTheCappedSwapFillsItsTicks(
        bool isToken0Out,
        uint128 amountIn,
        uint16 cap,
        uint256 effective,
        uint256 uncapped,
        string memory what
    ) internal {
        uint128 wall = _wallSize(isToken0Out);
        (uint128 quote, uint256 quotedWall,,) = _p().quoteAmountOut(isToken0Out, amountIn, cap);
        (Flow memory f, uint256 out) = _cappedSwapFlow(isToken0Out, amountIn, cap);
        assertEq(out, quote, string.concat(what, ": the capped swap pays its capped quote"));
        assertEq(f.d.wallOut, quotedWall, string.concat(what, ": the capped swap fills what its quote said"));
        assertEq(
            f.d.wallOut,
            effective >= 5 ? uncapped : effective * wall,
            string.concat(what, ": one tick of orders per unit of cap, inside the pair's bounds")
        );
        for (uint256 j; j < 5; ++j) {
            if (j < effective) continue;
            assertEq(_value(orderIds[j]).principal, wall, string.concat(what, ": the orders past the cap rest whole"));
        }
        _check(string.concat(what, ", capped swap"));
    }

    function _routedSwapBooksTheDirectSwap(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _walls(3, UNITS, isToken0Out, true);
        _ordersPlaced();
        uint128 wall = _wallSize(isToken0Out);
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, 2 * uint256(wall));
        if (!found) return false;
        uint256 snap = vm.snapshotState();
        Run memory direct = this.recordSwap(isToken0Out, amountIn, 0, false, 0);
        OrderValue memory first = _value(orderIds[0]);
        (uint256 d0, uint256 d1) = _p().getReserves();
        vm.revertToStateAndDelete(snap);
        Run memory routed = this.recordRoute(isToken0Out, amountIn, 0, false, 0, false);
        assertTrue(direct.ok, string.concat(what, ": the direct swap lands"));
        assertTrue(routed.ok, string.concat(what, ": the routed swap lands"));
        assertEq(routed.out, direct.out, string.concat(what, ": the router pays what the pair pays"));
        assertEq(routed.fills, direct.fills, string.concat(what, ": the router fills the same orders"));
        _assertSameValue(first, _value(orderIds[0]), what);
        (uint256 r0, uint256 r1) = _p().getReserves();
        assertEq(r0, d0, string.concat(what, ": the same token0 reserve"));
        assertEq(r1, d1, string.concat(what, ": the same token1 reserve"));
        assertEq(routed.pairState, direct.pairState, string.concat(what, ": the same pair storage"));
        _check(string.concat(what, ", routed"));
        ran_ = true;
    }

    function _curvePriceWad(bool isToken0Out, uint256 netIn, uint256 curveOut) internal view returns (uint256 price_) {
        (uint256 p0, uint256 p1) = _precisions();
        price_ = isToken0Out
            ? FixedPointMathLib.fullMulDiv(curveOut * p0, 1e18, netIn * p1)
            : FixedPointMathLib.fullMulDiv(netIn * p0, 1e18, curveOut * p1);
    }

    function _quotedCurvePrice(bool isToken0Out, uint128 amountIn) internal view returns (bool ok_, uint256 price_) {
        try _p().quoteAmountOut(isToken0Out, amountIn) returns (uint128, uint256, uint256 netIn, uint256 curveOut) {
            if (netIn == 0 || curveOut == 0) return (false, 0);
            (ok_, price_) = (true, _curvePriceWad(isToken0Out, netIn, curveOut));
        } catch { }
    }

    function _curveLegPaysTheBandPriceNotTheRawSpot(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _ordersPlaced();
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
        uint256 spotBefore = pair.spotWad();
        {
            (uint256 buy0, uint256 sell0) = _p().getPriceBand();
            assertApproxEqRel(buy0, spotBefore, 1e9, string.concat(what, ": a rested band sits on the spot (buy)"));
            assertApproxEqRel(sell0, spotBefore, 1e9, string.concat(what, ": a rested band sits on the spot (sell)"));
        }
        if (!_curveOnlySwap(uint128(_reserveIn(isToken0Out) / 40), isToken0Out)) return false;
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        uint256 spot = pair.spotWad();
        assertTrue(
            isToken0Out ? spot < spotBefore : spot > spotBefore, string.concat(what, ": the swap moved the spot")
        );
        uint256 anchor = isToken0Out ? buy : sell;
        assertApproxEqRel(anchor, spotBefore, 1e9, string.concat(what, ": the band keeps the price before the swap"));
        uint128 small = uint128(_reserveIn(!isToken0Out) / 20_000);
        (bool ok, uint256 back) = _quotedCurvePrice(!isToken0Out, small);
        if (!ok) return false;
        if (isToken0Out) {
            assertGe(back + back / 1e6, anchor, string.concat(what, ": buying back costs the band's buy price"));
        } else {
            assertLe(back, anchor + anchor / 1e6, string.concat(what, ": selling back earns the band's sell price"));
        }
        assertApproxEqRel(
            back, spotBefore, 1e15, string.concat(what, ": the trade back pays the price before the swap")
        );
        _assertATradeOnwardPaysTheRawSpot(isToken0Out, spot, what);
        ran_ = isToken0Out ? anchor > spot + spot / 1e5 : anchor + anchor / 1e5 < spot;
        {
            Flow memory f = _swapFlow(!isToken0Out, small, string.concat(what, ", trade back"));
            assertApproxEqRel(
                _curvePriceWad(!isToken0Out, f.d.residualNetIn, f.d.residualOut),
                back,
                1e9,
                string.concat(what, ": the swap pays the price its quote showed")
            );
        }
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
        (buy, sell) = _p().getPriceBand();
        spot = pair.spotWad();
        assertApproxEqRel(buy, spot, 1e9, string.concat(what, ": the band's buy price comes back to the spot"));
        assertApproxEqRel(sell, spot, 1e9, string.concat(what, ": the band's sell price comes back to the spot"));
        (ok, back) = _quotedCurvePrice(!isToken0Out, small);
        if (ok) assertApproxEqRel(back, spot, 1e15, string.concat(what, ": once the band closes, the spot is paid"));
    }

    function _assertATradeOnwardPaysTheRawSpot(bool isToken0Out, uint256 spot, string memory what) internal view {
        (bool okOnward, uint256 onward) = _quotedCurvePrice(isToken0Out, uint128(_reserveIn(isToken0Out) / 20_000));
        if (!okOnward) return;
        assertApproxEqRel(onward, spot, 1e15, string.concat(what, ": a trade onward pays the raw spot"));
        if (isToken0Out) {
            assertLe(onward, spot + spot / 1e6, string.concat(what, ": onward never beats the spot"));
        } else {
            assertGe(onward + onward / 1e6, spot, string.concat(what, ": onward never beats the spot"));
        }
    }

    function _fillTickBooksWhatASwapBooks(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _makerShares();
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placedPlain, uint256 plainId) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placedPlain) return false;
        (bool placedLent, uint256 lentId) = _placeStrict(maker2, isToken0Out, wall, tick, true);
        bool placedCell = _placeLiquidityStrict(lp2, isToken0Out, wall, tick);
        _ordersPlaced();
        if (!_pushPast(isToken0Out, isToken0Out ? tick - 1 : tick + 1)) return false;
        uint128 amountIn;
        {
            uint256 dead = uint256(wall) + (placedCell ? wall : 0);
            bool found;
            (found, amountIn) = _amountForWallOut(isToken0Out, placedLent ? dead + wall / 2 : dead / 2);
            if (!found) (found, amountIn) = _amountForWallOut(isToken0Out, dead / 2);
            if (!found) return false;
        }
        {
            (,, uint256 residualNetIn,) = _p().quoteAmountOut(isToken0Out, amountIn);
            if (residualNetIn != 0) return false;
        }
        TickProbe memory probe = TickProbe({
            isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, plainId: plainId, lentId: placedLent ? lentId : 0
        });
        (Booked memory viaSwap, SwapFlowData memory swapped) = _assertATickFillBooksTheSwap(probe, what);
        assertEq(swapped.residualNetIn, 0, string.concat(what, ": the swap only fills the tick"));
        ran_ = true;
        if (placedLent && viaSwap.lent.yieldOutput != 0) console2.log(string.concat("ALSO|lent part|", what));
        if (placedCell) console2.log(string.concat("ALSO|liquidity order|", what));
    }

    function _assertATickFillBooksTheSwap(TickProbe memory p, string memory what)
        internal
        returns (Booked memory viaSwap_, SwapFlowData memory swapped_)
    {
        uint256 snap = vm.snapshotState();
        {
            (Run memory u, Vm.Log[] memory logs) = _swapRunLogged(p.isToken0Out, p.amountIn, 0, false, 0);
            assertTrue(u.ok, string.concat(what, ": the swap lands"));
            Flow memory f = _decode(logs);
            swapped_ = f.d;
            viaSwap_ = _booked(u, f, p.amountIn, p);
            _check(string.concat(what, ", by swap"));
        }
        vm.revertToStateAndDelete(snap);
        (Run memory r, Flow memory g, uint128 used) = _fillFlow(p.isToken0Out, p.tick, p.amountIn, what);
        _assertSameBooked(viaSwap_, _booked(r, g, used, p), what);
    }

    function _booked(Run memory r, Flow memory f, uint256 used, TickProbe memory p)
        internal
        view
        returns (Booked memory b_)
    {
        b_.out = r.out;
        b_.used = used;
        b_.fills = f.fills;
        b_.filledInput = f.filledInput;
        b_.makerOutput = f.makerOutput;
        b_.makerFee = f.makerFee;
        (b_.protocolFees0, b_.protocolFees1) = _p().getAccumulatedProtocolFees();
        (b_.reserve0, b_.reserve1) = _p().getReserves();
        (b_.liquidityLeg, b_.liquidityOther) = _liquidityLegsOf(lp2, p.isToken0Out, p.tick);
        (b_.pairState, b_.pairWrites) = (r.pairState, r.pairWrites);
        b_.plain = _value(p.plainId);
        if (p.lentId != 0) b_.lent = _value(p.lentId);
    }

    function _assertSameBooked(Booked memory a, Booked memory b, string memory what) internal pure {
        assertEq(b.out, a.out, string.concat(what, ": the filler receives what the taker would"));
        assertEq(b.used, a.used, string.concat(what, ": the filler pays what the taker would"));
        assertEq(b.fills, a.fills, string.concat(what, ": the same number of fills"));
        assertEq(b.filledInput, a.filledInput, string.concat(what, ": the same amount of orders filled"));
        assertEq(b.makerOutput, a.makerOutput, string.concat(what, ": the same proceeds to the makers"));
        assertEq(b.makerFee, a.makerFee, string.concat(what, ": the same fee to the makers"));
        assertEq(b.protocolFees0, a.protocolFees0, string.concat(what, ": the same protocol fee, token0"));
        assertEq(b.protocolFees1, a.protocolFees1, string.concat(what, ": the same protocol fee, token1"));
        assertEq(b.reserve0, a.reserve0, string.concat(what, ": the same LP reserve, token0"));
        assertEq(b.reserve1, a.reserve1, string.concat(what, ": the same LP reserve, token1"));
        assertEq(b.liquidityLeg, a.liquidityLeg, string.concat(what, ": the liquidity order rests the same"));
        assertEq(b.liquidityOther, a.liquidityOther, string.concat(what, ": the liquidity order flips the same"));
        _assertSameValue(a.plain, b.plain, string.concat(what, ", plain order"));
        _assertSameValue(a.lent, b.lent, string.concat(what, ", lent order"));
        assertEq(b.pairState, a.pairState, string.concat(what, ": the same pair storage, every slot"));
    }

    function _fillTickFillsOrdersWithoutYieldFirst(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placedLent, uint256 lentId) = _placeStrict(maker2, isToken0Out, wall, tick, true);
        (bool placedPlain, uint256 plainId) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placedLent || !placedPlain || !_placeLiquidityStrict(lp2, isToken0Out, wall, tick)) return false;
        _ordersPlaced();
        uint256 lentShares = _value(lentId).shares;
        (bool found, uint128 amountIn) = _amountForTickOut(isToken0Out, tick, wall);
        if (!found) return false;
        (, Flow memory f,) =
            _fillFlow(isToken0Out, tick, amountIn, string.concat(what, ", half of the orders without yield"));
        assertEq(f.fills, 1, string.concat(what, ": one group fills"));
        assertFalse(f.each[0].isLent, string.concat(what, ": it is the group without yield"));
        assertEq(_value(lentId).yieldOutput, 0, string.concat(what, ": the order with yield waits"));
        assertEq(_value(lentId).shares, lentShares, string.concat(what, ": the order with yield rests whole"));
        _assertThePlainOrderRestsLikeTheLiquidityOrder(isToken0Out, tick, plainId, what);
        (found, amountIn) = _amountForTickOut(isToken0Out, tick, uint256(wall) + wall / 2);
        if (!found) return false;
        (, f,) = _fillFlow(isToken0Out, tick, amountIn, string.concat(what, ", past the orders without yield"));
        assertEq(f.fills, 2, string.concat(what, ": both groups fill"));
        assertFalse(f.each[0].isLent, string.concat(what, ": the group without yield fills first"));
        assertTrue(f.each[1].isLent, string.concat(what, ": the group with yield fills second"));
        assertTrue(_value(plainId).closed, string.concat(what, ": the plain order is filled whole"));
        assertGt(_value(lentId).yieldOutput, 0, string.concat(what, ": then the order with yield fills"));
        ran_ = true;
    }

    function _assertThePlainOrderRestsLikeTheLiquidityOrder(
        bool isToken0Out,
        int24 tick,
        uint256 plainId,
        string memory what
    ) internal view {
        (uint256 leg, uint256 other) = _liquidityLegsOf(lp2, isToken0Out, tick);
        assertApproxEqRel(_value(plainId).principal, leg, 1e10, string.concat(what, ": plain and liquidity alike"));
        assertGt(other, 0, string.concat(what, ": the liquidity order holds its proceeds"));
    }

    function _anyoneFillsATickThePriceHasNotReached(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _makerShares();
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 4);
        (bool placed, uint256 id) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placed) return false;
        _ordersPlaced();
        {
            uint256 b = TickMath._calcPriceAtTick(tick, grid);
            uint256 spot = pair.spotWad();
            assertTrue(
                isToken0Out ? spot > b : spot < b, string.concat(what, ": the pool's price is short of the tick")
            );
        }
        (bool found, uint128 amountIn) = _amountForTickOut(isToken0Out, tick, wall / 2);
        if (!found) return false;
        uint256 snap = vm.snapshotState();
        Flow memory sameSizeSwap = _swapFlow(isToken0Out, amountIn, string.concat(what, ", swap of the same size"));
        vm.revertToStateAndDelete(snap);
        _assertTheTickFillPaysLikeASwap(isToken0Out, tick, amountIn, id, sameSizeSwap.d, what);
        ran_ = true;
        if (sameSizeSwap.d.wallOut == 0) {
            console2.log(string.concat("ALSO|a swap of the same size does not reach the tick|", what));
        }
    }

    function _assertTheTickFillPaysLikeASwap(
        bool isToken0Out,
        int24 tick,
        uint128 amountIn,
        uint256 id,
        SwapFlowData memory sameSizeSwap,
        string memory what
    ) internal {
        uint256 protocolBefore = _protocolFeesIn(isToken0Out);
        uint256 reserveOutBefore = _reserveOut(isToken0Out);
        (Run memory r, Flow memory f, uint128 used) = _fillFlow(isToken0Out, tick, amountIn, what);
        assertEq(_reserveOut(isToken0Out), reserveOutBefore, string.concat(what, ": the curve gives nothing"));
        assertEq(f.fills, 1, string.concat(what, ": the order fills"));
        assertEq(f.ticks[0], tick, string.concat(what, ": at its own tick"));
        assertGe(r.out, _wallSize(isToken0Out) / 2, string.concat(what, ": the filler receives the order's tokens"));
        assertEq(r.out, f.each[0].filledInput, string.concat(what, ": the filler receives exactly what filled"));
        _assertPaidTheTickPrice(isToken0Out, tick, f.each[0], what);
        _assertMakerFeeIsItsShareOfTheBaseFee(f.each[0], what);
        assertApproxEqAbs(
            _value(id).fixedOutput,
            f.each[0].makerOutput + f.each[0].makerFee,
            2,
            string.concat(what, ": the maker is owed its tick-price proceeds plus its fee")
        );
        assertEq(used, amountIn, string.concat(what, ": the whole offer is used"));
        assertEq(
            _protocolFeesIn(isToken0Out) - protocolBefore,
            sameSizeSwap.protocolFee,
            string.concat(what, ": the protocol takes what it takes on a swap of the same size")
        );
        assertApproxEqAbs(
            uint256(used) - f.each[0].makerOutput,
            uint256(used) * sameSizeSwap.totalSwapFeePips / ONE_PIPS,
            _crumb(isToken0Out, tick),
            string.concat(what, ": the filler pays the fee rate of a swap of the same size")
        );
    }

    uint256 internal constant KIND_WITHOUT_YIELD = 0;
    uint256 internal constant KIND_WITH_YIELD = 1;
    uint256 internal constant KIND_LIQUIDITY = 2;
    uint256 internal constant HALF_WAY_BACK = 5000;

    struct Inside {
        bool back;
        uint256 kind;
        int24 tick;
        uint128 size;
        uint256 id;
    }

    function _kindName(uint256 kind) internal pure returns (string memory name_) {
        if (kind == KIND_WITHOUT_YIELD) return ", order without yield";
        name_ = kind == KIND_WITH_YIELD ? ", order with yield" : ", liquidity order";
    }

    function _curveAlone(bool isToken0Out, uint128 amountIn) internal view returns (uint256 out_) {
        try pair.pureCurveOut(isToken0Out, amountIn) returns (uint128 out) {
            out_ = out;
        } catch { }
    }

    function _bandPriceFor(bool isToken0Out) internal view returns (uint256 price_) {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        price_ = isToken0Out ? sell : buy;
    }

    function _isInsideTheBand(bool back, int24 tick) internal view returns (bool inside_) {
        uint256 price = TickMath._calcPriceAtTick(tick, grid);
        uint256 band = _bandPriceFor(back);
        uint256 spot = pair.spotWad();
        uint256 margin = price / 1e5;
        inside_ = back ? band + margin < price && price + margin < spot : spot + margin < price && price + margin < band;
    }

    function _tickInsideTheBand(bool back) internal view returns (bool inside_, int24 tick_) {
        tick_ = TickMath._calcTickAtPrice((_bandPriceFor(back) + pair.spotWad()) / 2, TickMath.Rounding.Down, grid);
        inside_ = _isInsideTheBand(back, tick_);
        if (inside_) return (true, tick_);
        tick_ += 1;
        inside_ = _isInsideTheBand(back, tick_);
    }

    function _openTheBandAgainst(bool back, uint256 waitBps) internal returns (bool open_, int24 tick_) {
        uint256 decay = _p().getPriceDecay();
        if (waitBps != 0 && decay * waitBps < BPS) return (false, 0);
        _nextBlock(decay + 1);
        pair.updateState();
        for (uint256 i; i < 12; ++i) {
            if (!_curveOnlySwap(uint128(_reserveIn(!back) / 20), !back)) return (false, 0);
            (open_, tick_) = _tickInsideTheBand(back);
            if (!open_) continue;
            if (waitBps == 0) return (true, tick_);
            uint256 snap = vm.snapshotState();
            (open_, tick_) = _waitThenTickInsideTheBand(back, decay * waitBps / BPS);
            if (open_) {
                vm.deleteStateSnapshot(snap);
                return (true, tick_);
            }
            vm.revertToStateAndDelete(snap);
        }
        return (false, 0);
    }

    function _waitThenTickInsideTheBand(bool back, uint256 wait) internal returns (bool inside_, int24 tick_) {
        uint256 atOnce = _bandPriceFor(back);
        _nextBlock(wait);
        pair.updateState();
        uint256 onItsWay = _bandPriceFor(back);
        assertTrue(back ? onItsWay > atOnce : onItsWay < atOnce, "the band has come part of the way back");
        (inside_, tick_) = _tickInsideTheBand(back);
    }

    function _placeOfKind(bool inputIsToken0, uint128 size, int24 tick, uint256 kind)
        internal
        returns (bool placed_, uint256 id_)
    {
        if (kind == KIND_LIQUIDITY) return (_placeLiquidityStrict(maker2, inputIsToken0, size, tick), 0);
        bool lent = kind == KIND_WITH_YIELD;
        (placed_, id_) = _placeStrict(lent ? maker2 : maker, inputIsToken0, size, tick, lent);
    }

    function _anOrderInsideTheOpenBandFillsBeforeTheCurve(Shape memory s, bool back, uint256 kind, uint256 waitBps)
        internal
        returns (bool ran_)
    {
        string memory what =
            string.concat(_label(s, back), _kindName(kind), waitBps == 0 ? ", same block" : ", band on its way back");
        _open(s);
        _makerShares();
        (bool open, int24 tick) = _openTheBandAgainst(back, waitBps);
        if (!open) return false;
        Inside memory o = Inside({ back: back, kind: kind, tick: tick, size: _wallSize(back), id: 0 });
        bool placed;
        (placed, o.id) = _placeOfKind(back, o.size, tick, kind);
        if (!placed) return false;
        _ordersPlaced();
        _check(string.concat(what, ", order placed"));
        _assertThePoolPriceHasNotReachedTheOrder(back, tick, what);
        if (!_assertASmallSwapBackOnlyFillsTheOrder(o, what)) return false;
        ran_ = _assertALargerSwapBackFillsTheOrderThenTheCurve(o, what);
    }

    function _assertThePoolPriceHasNotReachedTheOrder(bool back, int24 tick, string memory what) internal view {
        uint256 price = TickMath._calcPriceAtTick(tick, grid);
        uint256 band = _bandPriceFor(back);
        uint256 spot = pair.spotWad();
        assertTrue(
            back ? spot > price : spot < price, string.concat(what, ": the pool price has not reached the order")
        );
        assertTrue(
            back ? band < price : band > price,
            string.concat(what, ": the band price, which the curve pays this taker, is already past the order")
        );
    }

    function _assertASmallSwapBackOnlyFillsTheOrder(Inside memory o, string memory what) internal returns (bool ok_) {
        (bool found, uint128 small) = _amountForWallOut(o.back, o.size / 4);
        if (!found) return false;
        uint256 snap = vm.snapshotState();
        {
            (uint128 out, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) =
                _p().quoteAmountOut(o.back, small);
            assertEq(residualNetIn, 0, string.concat(what, ": nothing of a small swap back goes to the curve"));
            assertEq(residualOut, 0, string.concat(what, ": the curve pays nothing of a small swap back"));
            assertEq(wallOut, out, string.concat(what, ": the order pays the whole small swap back"));
            assertGt(out, _curveAlone(o.back, small), string.concat(what, ": the order beats the curve at the band"));
        }
        uint256 reserveOut = _reserveOut(o.back);
        Flow memory f = _swapFlow(o.back, small, string.concat(what, ", small swap back"));
        assertEq(_reserveOut(o.back), reserveOut, string.concat(what, ": the curve's out reserve did not move"));
        _assertOneFillAtTheTickPrice(o, f, what);
        vm.revertToStateAndDelete(snap);
        ok_ = true;
    }

    function _assertOneFillAtTheTickPrice(Inside memory o, Flow memory f, string memory what) internal view {
        assertEq(f.fills, 1, string.concat(what, ": the order is the only fill"));
        assertEq(f.ticks[0], o.tick, string.concat(what, ": the fill is on the order's tick"));
        assertEq(f.each[0].isLent, o.kind == KIND_WITH_YIELD, string.concat(what, ": the fill is the order's kind"));
        assertEq(f.d.wallOut, f.each[0].filledInput, string.concat(what, ": the taker receives what the order sold"));
        _assertPaidTheTickPrice(o.back, o.tick, f.each[0], what);
        _assertMakerFeeIsItsShareOfTheBaseFee(f.each[0], what);
    }

    function _quotedCurveLeg(bool isToken0Out, uint128 amountIn, uint16 cap)
        internal
        view
        returns (uint256 netIn_, uint256 curveOut_)
    {
        try _p().quoteAmountOut(isToken0Out, amountIn, cap) returns (
            uint128, uint256, uint256 netIn, uint256 curveOut
        ) {
            (netIn_, curveOut_) = (netIn, curveOut);
        } catch { }
    }

    function _assertALargerSwapBackFillsTheOrderThenTheCurve(Inside memory o, string memory what)
        internal
        returns (bool ran_)
    {
        (bool found, uint128 amountIn) = _amountForWallOut(o.back, o.size);
        if (!found) return false;
        amountIn += amountIn / 2;
        (uint256 netIn, uint256 curveOut) = _quotedCurveLeg(o.back, amountIn, type(uint16).max);
        if (netIn == 0 || curveOut == 0) return false;
        if (!_assertTheRestPaysTheBandPrice(o.back, amountIn, netIn, curveOut, what)) return false;
        Flow memory f = _swapFlow(o.back, amountIn, string.concat(what, ", larger swap back"));
        _assertOneFillAtTheTickPrice(o, f, what);
        assertEq(f.d.residualNetIn, netIn, string.concat(what, ": the rest goes to the curve as quoted"));
        assertEq(f.d.residualOut, curveOut, string.concat(what, ": the curve pays the rest as quoted"));
        if (o.kind == KIND_LIQUIDITY) {
            (uint256 leg,) = _liquidityLegsOf(maker2, o.back, o.tick);
            assertEq(leg, 0, string.concat(what, ": the liquidity order is filled whole"));
        } else {
            assertTrue(_value(o.id).closed, string.concat(what, ": the order is filled whole"));
        }
        if (o.kind != KIND_WITH_YIELD) {
            assertEq(f.each[0].filledInput, o.size, string.concat(what, ": the taker receives the whole order"));
        }
        ran_ = true;
    }

    function _assertTheRestPaysTheBandPrice(
        bool back,
        uint128 amountIn,
        uint256 netIn,
        uint256 curveOut,
        string memory what
    ) internal view returns (bool compared_) {
        uint256 band = _bandPriceFor(back);
        uint256 paid = _curvePriceWad(back, netIn, curveOut);
        if (back) {
            assertLe(paid, band + band / 1e6, string.concat(what, ": the rest sells at the band's sell price"));
        } else {
            assertGe(paid + paid / 1e6, band, string.concat(what, ": the rest buys at the band's buy price"));
        }
        (uint16 minTicks,) = _p().getFillTicks();
        if (minTicks != 0) return false;
        uint128 gross;
        (compared_, gross) = _grossOfACurveOnlySwap(back, netIn, amountIn);
        if (compared_) _assertTheRestIsPricedLikeACurveOnlySwap(back, gross, netIn, curveOut, what);
    }

    function _assertTheRestIsPricedLikeACurveOnlySwap(
        bool back,
        uint128 gross,
        uint256 netIn,
        uint256 curveOut,
        string memory what
    ) internal view {
        (uint256 netAt, uint256 outAt) = _quotedCurveLeg(back, gross, 0);
        console2.log(netAt == netIn ? "REST|priced like a curve-only swap of the same size" : "REST|between two sizes");
        assertGe(outAt, curveOut, string.concat(what, ": the rest gets no more than a curve-only swap of its size"));
        if (netAt == netIn) {
            assertEq(outAt, curveOut, string.concat(what, ": the rest is priced like a swap that asks for no order"));
        } else {
            (, uint256 outBelow) = _quotedCurveLeg(back, gross - 1, 0);
            assertLe(outBelow, curveOut, string.concat(what, ": the rest gets no less than a smaller curve-only swap"));
        }
    }

    function _grossOfACurveOnlySwap(bool isToken0Out, uint256 net, uint128 top)
        internal
        view
        returns (bool found_, uint128 gross_)
    {
        (uint256 netAtTop,) = _quotedCurveLeg(isToken0Out, top, 0);
        if (netAtTop < net) return (false, 0);
        uint256 lo;
        uint256 hi = top;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (uint256 netAt,) = _quotedCurveLeg(isToken0Out, uint128(mid), 0);
            if (netAt >= net) hi = mid;
            else lo = mid;
        }
        (found_, gross_) = (true, uint128(hi));
    }

    function _aLiquidityOrderFilledInsideTheOpenBandIsTakenBackFirst(Shape memory s, bool back, uint256 waitBps)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_label(s, back), waitBps == 0 ? ", same block" : ", band on its way back");
        _open(s);
        _makerShares();
        (bool open, int24 tick) = _openTheBandAgainst(back, waitBps);
        if (!open || !_placeLiquidityStrict(maker2, back, _wallSize(back), tick)) return false;
        _ordersPlaced();
        (uint256 legBefore,) = _liquidityLegsOf(maker2, back, tick);
        (bool found, uint128 amountIn) = _amountForWallOut(back, _wallSize(back));
        if (!found) return false;
        Flow memory f = _swapFlow(back, amountIn, string.concat(what, ", the seller"));
        uint256 proceeds = _assertTheSellerFilledItAndItRestsOnTheOtherSide(back, tick, f, what);
        if (!_isBetterThanTheCurveForTheBuyer(back, tick)) return false;
        (found, amountIn) = _amountForWallOut(!back, proceeds);
        if (!found) return false;
        _assertTheBuyerIsServedBeforeTheCurve(back, amountIn, proceeds, what);
        _assertTheWayBack(back, tick, amountIn, legBefore, f.each[0].makerFee, what);
        ran_ = true;
    }

    function _assertTheSellerFilledItAndItRestsOnTheOtherSide(bool back, int24 tick, Flow memory f, string memory what)
        internal
        view
        returns (uint256 proceeds_)
    {
        assertEq(f.fills, 1, string.concat(what, ": the liquidity order is the seller's only fill"));
        assertEq(f.ticks[0], tick, string.concat(what, ": the seller's fill is on the order's tick"));
        assertEq(f.each[0].filledInput, _wallSize(back), string.concat(what, ": the seller receives the whole order"));
        _assertPaidTheTickPrice(back, tick, f.each[0], what);
        _assertMakerFeeIsItsShareOfTheBaseFee(f.each[0], what);
        uint256 leg;
        (leg, proceeds_) = _liquidityLegsOf(maker2, back, tick);
        assertEq(leg, 0, string.concat(what, ": nothing is left on the side the maker sold"));
        assertEq(
            proceeds_,
            f.each[0].makerOutput + f.each[0].makerFee,
            string.concat(what, ": the maker holds its tick-price proceeds plus its fee")
        );
        ExecBucket memory opposite = _p().getExecBucketDead(tick, !back);
        FlipCell memory cell = _p().getFlipCell(tick);
        assertGt(opposite.potNorm, 0, string.concat(what, ": the proceeds rest for sale on the other side, same tick"));
        assertEq(back ? cell.idle1 : cell.idle0, 0, string.concat(what, ": none of the proceeds sits idle"));
    }

    function _isBetterThanTheCurveForTheBuyer(bool back, int24 tick) internal view returns (bool better_) {
        uint256 price = TickMath._calcPriceAtTick(tick, grid);
        uint256 band = _bandPriceFor(!back);
        uint256 spot = pair.spotWad();
        uint256 margin = price / 1e5;
        better_ = back
            ? price + margin < FixedPointMathLib.max(band, spot)
            : price > FixedPointMathLib.min(band, spot) + margin;
    }

    function _assertTheBuyerIsServedBeforeTheCurve(bool back, uint128 amountIn, uint256 proceeds, string memory what)
        internal
        view
    {
        {
            (uint128 out, uint256 wallOut,,) = _p().quoteAmountOut(!back, amountIn);
            assertEq(wallOut, proceeds, string.concat(what, ": a buyer of all of it takes all the maker had for sale"));
            assertGt(
                out, _curveAlone(!back, amountIn), string.concat(what, ": the buyer gets more than the curve gives")
            );
        }
        (bool found, uint128 half) = _amountForWallOut(!back, proceeds / 2);
        assertTrue(found, string.concat(what, ": a buyer of half of it is sized"));
        (uint128 halfOut, uint256 halfWallOut, uint256 netIn, uint256 curveOut) = _p().quoteAmountOut(!back, half);
        assertEq(netIn, 0, string.concat(what, ": nothing of a smaller buyer's swap goes to the curve"));
        assertEq(curveOut, 0, string.concat(what, ": the curve gives a smaller buyer nothing"));
        assertEq(halfWallOut, halfOut, string.concat(what, ": the reposted order serves a smaller buyer's whole swap"));
        assertGt(halfOut, _curveAlone(!back, half), string.concat(what, ": a smaller buyer beats the curve too"));
    }

    function _largestFillableByASwap(bool isToken0Out) internal view returns (uint256 wallOut_) {
        uint256 reserveIn = _reserveIn(isToken0Out);
        uint256[5] memory tops = [reserveIn / 2000, reserveIn / 500, reserveIn / 100, reserveIn / 30, reserveIn / 10];
        for (uint256 i; i < tops.length; ++i) {
            (bool ok, uint256 wallOut) = _quotedWallOut(isToken0Out, tops[i]);
            if (ok && wallOut > wallOut_) wallOut_ = wallOut;
        }
    }

    struct LentExit {
        bool placed;
        uint256 id;
        uint256 borrowedBps;
        uint256 resting;
        uint256 bySwap;
        uint256 handWhole;
        uint256 handAtTheFill;
        uint256 handPastTheFill;
        bytes4 refusalPastTheFill;
    }

    function _cashCancelTry(uint256 id, uint256 amount) internal returns (uint256 paid_, bytes4 err_) {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        uint256 snap = vm.snapshotState();
        vm.prank(maker2);
        try _p().cancelOrder(id, amount, true, maker2, batch) returns (uint256 cancelled, bytes memory) {
            paid_ = cancelled;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _cashCancelPays(uint256 id, uint256 amount) internal returns (uint256 paid_) {
        (paid_,) = _cashCancelTry(id, amount);
    }

    function _overtakenLentOrderAndHeavyBorrow(bool isToken0Out)
        internal
        returns (bool ok_, uint256 id_, uint256 borrowedBps_)
    {
        int24 tick = _tickAway(isToken0Out, 2);
        (ok_, id_) = _placeStrict(maker2, isToken0Out, _wallSize(isToken0Out), tick, true);
        if (!ok_) return (false, 0, 0);
        if (!_pushPast(isToken0Out, isToken0Out ? tick - 1 : tick + 1)) return (false, 0, 0);
        borrowedBps_ = _borrowHeavily(isToken0Out, 7000);
    }

    function _setBorrowable(bool isToken0, uint16 borrowLimit, uint16 lendBorrow, uint32 lendFactor) internal {
        IUniPoolPair[] memory pairs = _pairList();
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        if (borrowLimit != type(uint16).max) factory.setBorrowLimitBps(borrowLimit, pairs);
        if (lendBorrow != type(uint16).max) factory.setLendBorrowBps(lendBorrow, pairs);
        if (lendFactor != type(uint32).max) factory.setLendFactor(lendFactor, sides);
    }

    function _swapFillsOfTheLentOrder(bool isToken0Out) internal returns (uint256 bySwap_) {
        uint256 fillable = _largestFillableByASwap(isToken0Out);
        if (fillable == 0) return 0;
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, fillable);
        if (!found) return 0;
        bySwap_ = _swapFlow(isToken0Out, amountIn, "lent order filled by a swap").filledInput;
    }

    function _lentExitAt(bool isToken0Out, uint16 borrowLimit, uint16 lendBorrow, uint32 lendFactor)
        internal
        returns (LentExit memory x_)
    {
        (x_.placed, x_.id, x_.borrowedBps) = _overtakenLentOrderAndHeavyBorrow(isToken0Out);
        if (!x_.placed) return x_;
        _setBorrowable(isToken0Out, borrowLimit, lendBorrow, lendFactor);
        x_.resting = _value(x_.id).value;
        x_.handWhole = _cashCancelPays(x_.id, 0);
        uint256 snap = vm.snapshotState();
        x_.bySwap = _swapFillsOfTheLentOrder(isToken0Out);
        vm.revertToStateAndDelete(snap);
        if (x_.handWhole != 0) return x_;
        if (x_.bySwap != 0) x_.handAtTheFill = _cashCancelPays(x_.id, x_.bySwap);
        uint256 past = (x_.handAtTheFill > x_.bySwap ? x_.handAtTheFill : x_.bySwap) + 1;
        (x_.handPastTheFill, x_.refusalPastTheFill) = _cashCancelTry(x_.id, past);
    }

    function _lentExitText(LentExit memory x, uint256 unit) internal pure returns (string memory text_) {
        text_ = string.concat(
            "|borrowed bps ",
            vm.toString(x.borrowedBps),
            "|resting ",
            vm.toString(x.resting),
            "|whole cash cancel pays ",
            vm.toString(x.handWhole),
            "|swap takes ",
            vm.toString(x.bySwap),
            " (",
            _tokens(x.bySwap, unit),
            ")|cash cancel of that pays ",
            vm.toString(x.handAtTheFill),
            "|one unit more pays ",
            vm.toString(x.handPastTheFill)
        );
    }

    function _tokens(uint256 x, uint256 unit) internal pure returns (string memory s_) {
        uint256 frac = (x % unit) * 10_000 / unit;
        string memory pad = frac < 10 ? "000" : frac < 100 ? "00" : frac < 1000 ? "0" : "";
        s_ = string.concat(vm.toString(x / unit), ".", pad, vm.toString(frac));
    }

    function _assertTheFillExitsWhatTheHandCancelPays(LentExit memory x, string memory what) internal pure {
        if (x.handWhole != 0) {
            assertEq(x.handWhole, x.resting, string.concat(what, ": the whole cash cancel pays all that rests"));
            assertEq(x.bySwap, x.handWhole, string.concat(what, ": the swap takes the whole order, as the cancel"));
            return;
        }
        if (x.bySwap != 0) {
            assertEq(
                x.handAtTheFill, x.bySwap, string.concat(what, ": a cash cancel of what the swap took pays exactly it")
            );
        }
        assertEq(x.handPastTheFill, 0, string.concat(what, ": a cash cancel of one unit more is refused"));
    }
}

contract HumanSpecBorrowThenSwapActor {
    function borrowThenSwap(
        IUniPoolPair pair,
        MockERC20Flex paid,
        BorrowParams calldata loan,
        SwapParams calldata trade
    ) external returns (bytes memory loanBatch_) {
        paid.approve(address(pair), type(uint256).max);
        (,, loanBatch_) = pair.borrow(loan);
        pair.swap(trade);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSwapTest is HumanSpecSwapFixture {
    uint256 internal constant REPOSTED = 3;

    struct Split {
        uint256 bandPrice;
        uint256 tickPrice;
        uint256 poolPrice;
        uint256 makerStartsWith;
        uint256 makerHolds;
        uint256 makerEndsWith;
        Flow seller;
        Flow buyer;
    }

    function test_swap_ordersPricedBetterThanTheCurveFillFirst_bestPriceFirst_everyCurve() public {
        _everyShape(_ordersPricedBetterThanTheCurveFillFirst, 1);
    }

    function test_swap_curveMovesOnlyUntilTheNextTickWithOrders_thenFillsIt_everyCurve() public {
        _everyShape(_curveMovesOnlyUntilTheNextTickWithOrders, 1);
    }

    function test_swap_sameTick_ordersWithoutYieldFillBeforeOrdersWithYield_everyCurve() public {
        _everyShape(_sameTickOrdersWithoutYieldFillFirst, 1);
    }

    function test_swap_sameTick_plainOrderAndLiquidityOrderShareTheFill_everyCurve() public {
        _everyShape(_sameTickPlainOrderAndLiquidityOrderShareTheFill, 1);
    }

    function test_swap_betterPricedTickFillsFirst_evenWhenItsOrderYields_everyCurve() public {
        _everyShape(_betterPricedTickFillsFirstEvenWhenItsOrderYields, 1);
    }

    function test_swap_borrowThenSwapInOneTransaction_orderWithYieldOfTheBorrowedTokenWaits_everyCurve() public {
        _everyShape(_aBorrowInTheSwapsTransactionMakesTheOrderWithYieldWait, 1);
    }

    function test_swap_borrowThenSwapInOneTransaction_orderWithYieldOfTheBorrowedTokenWaits_onePercentGrid_everyCurve()
        public
    {
        uint256 ran;
        for (uint256 i; i < 10; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                Shape memory s = Shape({ tier: 10_000, curve: i, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
                bool ok = _aBorrowInTheSwapsTransactionMakesTheOrderWithYieldWait(s, d == 0);
                console2.log(string.concat(ok ? "RAN|" : "SKIPPED|", _label(s, d == 0)));
                if (ok) ++ran;
                vm.revertToStateAndDelete(root);
            }
        }
        assertGe(ran, 1, "a borrow lands on the one per cent grid");
    }

    function _lentExitOnShape(Shape memory s, bool isToken0Out, uint16 borrowLimit)
        internal
        returns (LentExit memory x_)
    {
        _openShape(s);
        x_ = _lentExitAt(isToken0Out, borrowLimit, type(uint16).max, type(uint32).max);
        string memory what = string.concat(_label(s, isToken0Out), ", reserve ratio ", vm.toString(borrowLimit));
        console2.log(string.concat(x_.placed ? "LENTEXIT|" : "LENTEXIT-SKIPPED|", what, _lentExitText(x_, 1)));
        if (x_.placed) _assertTheFillExitsWhatTheHandCancelPays(x_, what);
    }

    function test_swap_lentOrderFilledBySwap_exitsExactlyWhatAHandCancelPays_everyCurve() public {
        uint256[3] memory regimes;
        for (uint256 k; k < 2; ++k) {
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 root = vm.snapshotState();
                    Shape memory s = k == 0
                        ? _shapeAt(i)
                        : Shape({ tier: 10_000, curve: i, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
                    LentExit memory x = _lentExitOnShape(s, d == 0, k == 0 ? type(uint16).max : 7000);
                    if (x.placed) ++regimes[x.handWhole != 0 ? 0 : x.bySwap != 0 ? 1 : 2];
                    vm.revertToStateAndDelete(root);
                }
            }
        }
        console2.log("LENTEXIT|regimes: whole, part, nothing", regimes[0], regimes[1], regimes[2]);
        assertGe(regimes[0], 13, "the swap takes lent orders whole on most shapes");
        assertGe(regimes[1], 10, "the swap takes part of lent orders under a lowered reserve ratio");
        assertGe(regimes[2], 4, "a lowered reserve ratio leaves nothing to take on some shapes");
    }

    function testFuzz_swap_lentOrderFilledBySwap_exitsExactlyWhatAHandCancelPays_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out,
        uint16 borrowLimit
    ) public {
        _lentExitOnShape(
            _seededShape(shapeSeed), isToken0Out, borrowLimit % 3 == 0 ? type(uint16).max : borrowLimit % uint16(BPS)
        );
    }

    function test_swap_takerFeeIsSplitBetweenMakerLpAndProtocol_makerPaysNone_everyCurve() public {
        _everyShape(_takerFeeIsSplitBetweenMakerLpAndProtocol, 1);
    }

    function test_swap_dynamicSurplusGoesToThePool_makerShareOnBaseFeeOnly_everyCurve() public {
        _everyShape(_dynamicSurplusGoesToThePool, 1);
    }

    function test_swap_utilizationSurplusGoesToThePool_onePercentGrid_everyCurve() public {
        uint256 ran;
        for (uint256 i; i < 10; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                Shape memory s = Shape({ tier: 10_000, curve: i, fee: UTILIZATION_FEE, decimals0: 18, decimals1: 18 });
                bool ok = _dynamicSurplusGoesToThePool(s, d == 0);
                console2.log(string.concat(ok ? "RAN|" : "SKIPPED|", _label(s, d == 0)));
                if (ok) ++ran;
                vm.revertToStateAndDelete(root);
            }
        }
        assertGe(ran, 1, "the utilization surcharge is exercised");
    }

    function test_swap_sameKindOrdersShareAFillInProportion_everyCurve() public {
        _everyShape(_sameKindOrdersShareAFillInProportion, 1);
    }

    function test_swap_filledOrdersWaitForTheirMakerToCollect_everyCurve() public {
        _everyShape(_filledOrdersWaitForTheirMakerToCollect, 1);
    }

    function test_swap_filledLiquidityOrderRestsOnTheOtherSideAtTheSameTick_everyCurve() public {
        _everyShape(_filledLiquidityOrderRestsOnTheOtherSideAtTheSameTick, 1);
    }

    function test_swap_fillsAtMostTheTickLimit_thenUsesTheCurve_everyCurve() public {
        _everyShape(_swapFillsAtMostTheTickLimitThenUsesTheCurve, 1);
    }

    function test_swap_moreOvertakenTicksThanTheLimit_bestThreeFill_everyCurve() public {
        _everyShape(_moreOvertakenTicksThanTheLimit, 1);
    }

    function test_swap_cappedSwapPaysItsCappedQuote_everyCurve() public {
        _everyShape(_cappedSwapPaysItsCappedQuote, 1);
    }

    function test_swap_routedSwapBooksTheDirectSwap_everyCurve() public {
        _everyShape(_routedSwapBooksTheDirectSwap, 1);
    }

    function test_swap_curveLegPaysTheBandPrice_notTheRawSpot_everyCurve() public {
        _everyShape(_curveLegPaysTheBandPriceNotTheRawSpot, 1);
    }

    function _insideTheOpenBand(Shape memory s, bool back, uint256 kind, uint256 waitBps) internal returns (bool ran_) {
        ran_ = kind == REPOSTED
            ? _aLiquidityOrderFilledInsideTheOpenBandIsTakenBackFirst(s, back, waitBps)
            : _anOrderInsideTheOpenBandFillsBeforeTheCurve(s, back, kind, waitBps);
    }

    function _everyShapeInsideTheOpenBand(uint256 kind) internal {
        uint256[2] memory waits = [uint256(0), HALF_WAY_BACK];
        for (uint256 w; w < waits.length; ++w) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    bool ok = _insideTheOpenBand(_shapeAt(i), d == 0, kind, waits[w]);
                    console2.log(
                        string.concat(
                            ok ? "RAN|" : "SKIPPED|",
                            _label(_shapeAt(i), d == 0),
                            w == 0 ? ", same block" : ", band on its way back"
                        )
                    );
                    if (ok) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            assertGe(
                ran,
                1,
                w == 0
                    ? "the rule is exercised in the block of the big swap"
                    : "the rule is exercised while the band comes back"
            );
        }
    }

    function test_swap_openBand_orderWithoutYieldInsideTheBand_fillsFirstAtItsTick_restAtTheBandPrice_everyCurve()
        public
    {
        _everyShapeInsideTheOpenBand(KIND_WITHOUT_YIELD);
    }

    function test_swap_openBand_orderWithYieldInsideTheBand_fillsFirstAtItsTick_restAtTheBandPrice_everyCurve() public {
        _everyShapeInsideTheOpenBand(KIND_WITH_YIELD);
    }

    function test_swap_openBand_liquidityOrderInsideTheBand_fillsFirstAtItsTick_restAtTheBandPrice_everyCurve() public {
        _everyShapeInsideTheOpenBand(KIND_LIQUIDITY);
    }

    function test_swap_openBand_filledLiquidityOrderRestsOnTheOtherSide_takenBackBeforeTheCurve_everyCurve() public {
        _everyShapeInsideTheOpenBand(REPOSTED);
    }

    function _measuredSplit() internal returns (Split memory m_) {
        _openShape(Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 }));
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        (bool open, int24 tick) = _openTheBandAgainst(true, 0);
        assertTrue(open, "the band is open and a tick lies inside it");
        assertTrue(_placeLiquidityStrict(maker2, true, _wallSize(true), tick), "the liquidity order is placed");
        (m_.bandPrice, m_.tickPrice, m_.poolPrice) =
        (_bandPriceFor(true), TickMath._calcPriceAtTick(tick, grid), pair.spotWad());
        (m_.makerStartsWith,) = _liquidityLegsOf(maker2, true, tick);
        (bool found, uint128 amountIn) = _amountForWallOut(true, _wallSize(true));
        assertTrue(found, "the seller's swap is sized");
        m_.seller = _swapFlow(true, amountIn, "the seller");
        (, m_.makerHolds) = _liquidityLegsOf(maker2, true, tick);
        (found, amountIn) = _amountForWallOut(false, m_.makerHolds);
        assertTrue(found, "the buyer's swap is sized");
        m_.buyer = _swapFlow(false, amountIn, "the buyer");
        (m_.makerEndsWith,) = _liquidityLegsOf(maker2, true, tick);
    }

    function _saySplit(Split memory m) internal pure {
        console2.log("SPLIT|band price, tick price, pool price", m.bandPrice, m.tickPrice, m.poolPrice);
        console2.log("SPLIT|seller pays token1, receives token0", m.seller.d.amountIn, m.seller.d.amountOut);
        console2.log("SPLIT|seller: from the order, to the curve", m.seller.d.wallOut, m.seller.d.residualNetIn);
        console2.log(
            "SPLIT|seller fee: protocol, LPs, maker", m.seller.d.protocolFee, m.seller.d.lpFee, m.seller.makerFee
        );
        console2.log("SPLIT|maker: starts with token0, sold for token1", m.makerStartsWith, m.seller.makerOutput);
        console2.log("SPLIT|maker holds token1 between the two swaps", m.makerHolds);
        console2.log("SPLIT|buyer pays token0, receives token1", m.buyer.d.amountIn, m.buyer.d.amountOut);
        console2.log("SPLIT|buyer: from the order, to the curve", m.buyer.d.wallOut, m.buyer.d.residualNetIn);
        console2.log("SPLIT|buyer fee: protocol, LPs, maker", m.buyer.d.protocolFee, m.buyer.d.lpFee, m.buyer.makerFee);
        console2.log("SPLIT|maker: bought back token0, ends with token0", m.buyer.makerOutput, m.makerEndsWith);
    }

    function test_swap_openBand_filledLiquidityOrderTakenBackFirst_theMeasuredSplit_defaultCurve() public {
        Split memory m = _measuredSplit();
        _saySplit(m);
        assertApproxEqRel(m.bandPrice, 2.000369664555688914e18, 1e12, "the band's sell price");
        assertEq(m.tickPrice, 2.006763368395383734e18, "the order's tick price, above the band's sell price");
        assertApproxEqRel(m.poolPrice, 2.026784105898510292e18, 1e12, "the pool price, above the order");
        _assertTheSellersSide(m);
        _assertTheBuyersSide(m);
        assertEq(m.makerEndsWith, m.buyer.makerOutput + m.buyer.makerFee, "the maker ends with its proceeds and fee");
        assertEq(m.makerEndsWith, 21_559.261249999999999995e18, "the maker ends with more token0 than it started with");
    }

    function _assertTheSellersSide(Split memory m) internal pure {
        assertEq(m.makerStartsWith, 20_000e18, "the maker starts with the order's token0");
        assertEq(m.seller.d.wallOut, 20_000e18, "the seller receives the whole order");
        assertLt(m.seller.d.residualNetIn, 1e9, "all but a dust of the seller's swap goes to the order");
        assertApproxEqAbs(m.seller.d.amountIn, 10_490.83908472035799532e18, 1e12, "what the seller pays");
        assertApproxEqAbs(m.seller.d.protocolFee, 78.681293135402684964e18, 1e12, "the seller's fee to the protocol");
        assertApproxEqAbs(m.seller.d.lpFee, 64.649795859589236169e18, 1e12, "the seller's fee kept by the LPs");
        assertEq(m.seller.makerOutput, 9966.2971304843393107e18, "the maker sold at its tick price");
        assertEq(m.seller.makerFee, 381.210865241025978633e18, "the maker's part of the seller's fee");
        assertEq(m.makerHolds, m.seller.makerOutput + m.seller.makerFee, "the maker holds its proceeds and its fee");
    }

    function _assertTheBuyersSide(Split memory m) internal pure {
        assertEq(m.buyer.d.wallOut, m.makerHolds, "the buyer receives all the maker held");
        assertLt(m.buyer.d.residualNetIn, 1e9, "all but a dust of the buyer's swap goes to the order");
        assertApproxEqAbs(m.buyer.d.amountIn, 21_857.89473684210581212e18, 1e12, "what the buyer pays");
        assertApproxEqAbs(m.buyer.d.protocolFee, 163.93421052631579359e18, 1e12, "the buyer's fee to the protocol");
        assertApproxEqAbs(m.buyer.d.lpFee, 134.699276315789497017e18, 1e12, "the buyer's fee kept by the LPs");
        assertEq(m.buyer.makerOutput, 20_764.999999999999999996e18, "the maker bought back at its tick price");
        assertEq(m.buyer.makerFee, 794.261249999999999999e18, "the maker's part of the buyer's fee");
    }

    function testFuzz_swap_openBand_orderInsideTheBand_fillsFirstAtItsTick_restAtTheBandPrice_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out,
        uint256 pick
    ) public {
        uint256 waitBps = (pick >> 8) % 2 == 0 ? 0 : 1000 + (pick >> 16) % 8001;
        vm.assume(_insideTheOpenBand(_seededShape(shapeSeed), isToken0Out, pick % 3, waitBps));
    }

    function testFuzz_swap_openBand_filledLiquidityOrderRestsOnTheOtherSide_takenBackBeforeTheCurve_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out,
        uint256 pick
    ) public {
        uint256 waitBps = pick % 2 == 0 ? 0 : 1000 + (pick >> 16) % 8001;
        vm.assume(_insideTheOpenBand(_seededShape(shapeSeed), isToken0Out, REPOSTED, waitBps));
    }

    function testFuzz_swap_ordersPricedBetterThanTheCurveFillFirst_bestPriceFirst_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _ordersPricedBetterThanTheCurveFillFirst(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_curveMovesOnlyUntilTheNextTickWithOrders_thenFillsIt_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _curveMovesOnlyUntilTheNextTickWithOrders(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_sameTick_ordersWithoutYieldFillBeforeOrdersWithYield_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _sameTickOrdersWithoutYieldFillFirst(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_sameTick_plainOrderAndLiquidityOrderShareTheFill_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _sameTickPlainOrderAndLiquidityOrderShareTheFill(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_betterPricedTickFillsFirst_evenWhenItsOrderYields_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _betterPricedTickFillsFirstEvenWhenItsOrderYields(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_takerFeeIsSplitBetweenMakerLpAndProtocol_makerPaysNone_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _takerFeeIsSplitBetweenMakerLpAndProtocol(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_dynamicSurplusGoesToThePool_makerShareOnBaseFeeOnly_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _dynamicSurplusGoesToThePool(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_sameKindOrdersShareAFillInProportion_anyMatrixPair(uint256 shapeSeed, bool isToken0Out)
        public
    {
        _sameKindOrdersShareAFillInProportion(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_filledOrdersWaitForTheirMakerToCollect_anyMatrixPair(uint256 shapeSeed, bool isToken0Out)
        public
    {
        _filledOrdersWaitForTheirMakerToCollect(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_filledLiquidityOrderRestsOnTheOtherSideAtTheSameTick_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _filledLiquidityOrderRestsOnTheOtherSideAtTheSameTick(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_fillsAtMostTheTickLimit_thenUsesTheCurve_anyMatrixPair(uint256 shapeSeed, bool isToken0Out)
        public
    {
        _swapFillsAtMostTheTickLimitThenUsesTheCurve(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_moreOvertakenTicksThanTheLimit_bestThreeFill_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _moreOvertakenTicksThanTheLimit(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_cappedSwapPaysItsCappedQuote_anyMatrixPair(uint256 shapeSeed, bool isToken0Out) public {
        _cappedSwapPaysItsCappedQuote(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_routedSwapBooksTheDirectSwap_anyMatrixPair(uint256 shapeSeed, bool isToken0Out) public {
        _routedSwapBooksTheDirectSwap(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_swap_curveLegPaysTheBandPrice_notTheRawSpot_anyMatrixPair(uint256 shapeSeed, bool isToken0Out)
        public
    {
        _curveLegPaysTheBandPriceNotTheRawSpot(_seededShape(shapeSeed), isToken0Out);
    }

    function _fmt(uint256 x, uint256 unit) internal view returns (string memory s_) {
        uint256 whole = x / unit;
        uint256 frac = (x % unit) * 10_000 / unit;
        string memory pad = frac < 10 ? "000" : frac < 100 ? "00" : frac < 1000 ? "0" : "";
        s_ = string.concat(vm.toString(whole), ".", pad, vm.toString(frac));
    }

    function _say(string memory what, uint256 x) internal view {
        console2.log(string.concat("EXAMPLE|", what, " = ", _fmt(x, 1e18)));
    }

    function _open() internal {
        _openShape(Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 }));
        (uint256 r0, uint256 r1) = _p().getReserves();
        _say("reserve token0", r0);
        _say("reserve token1", r1);
        _say("spot (token0 per token1)", pair.spotWad());
    }

    function _swapSay(string memory what, uint128 amountIn) internal {
        (uint128 out, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) = _p().quoteAmountOut(true, amountIn);
        _say(string.concat(what, ": taker pays token1"), amountIn);
        _say(string.concat(what, ": taker receives token0"), out);
        _say(string.concat(what, ": of which from orders"), wallOut);
        _say(string.concat(what, ": of which from the curve"), residualOut);
        _say(string.concat(what, ": token1 sent to the curve after fee"), residualNetIn);
        _say(string.concat(what, ": the curve alone would pay token0"), pair.pureCurveOut(true, amountIn));
        _swapOrFail(true, amountIn, what);
        _say(string.concat(what, ": spot after"), pair.spotWad());
    }

    function _orderSay(string memory who, uint256 id) internal view {
        OrderValue memory v = _value(id);
        console2.log(string.concat("EXAMPLE|", who, v.closed ? " is filled whole" : " is not filled whole"));
        _say(string.concat(who, ": token0 still resting"), v.principal);
        _say(string.concat(who, ": token0 value still resting"), v.value);
        _say(string.concat(who, ": token1 earned, order without yield"), v.fixedOutput);
        _say(string.concat(who, ": token1 earned, order with yield"), v.yieldOutput);
    }

    function test_example_ordersPricedBetterThanTheCurveFillFirst() public {
        _open();
        _walls(3, UNITS, true, false);
        for (uint256 i; i < 3; ++i) {
            _say(string.concat("order ", vm.toString(i), " price"), TickMath._calcPriceAtTick(wallTicks[i], grid));
        }
        assertTrue(_pushPast(true, wallTicks[2] - 2), "pushed");
        _say("spot after the curve-only swaps", pair.spotWad());
        (, uint128 small) = _amountForWallOut(true, _wallSize(true) / 4);
        _swapSay("first swap", small);
        for (uint256 i; i < 3; ++i) {
            _orderSay(string.concat("after first swap, order ", vm.toString(i)), orderIds[i]);
        }
        (, small) = _amountForWallOut(true, _wallSize(true));
        _swapSay("second swap", small);
        for (uint256 i; i < 3; ++i) {
            _orderSay(string.concat("after second swap, order ", vm.toString(i)), orderIds[i]);
        }
    }

    function test_example_curveMovesOnlyUntilTheNextTickWithOrders() public {
        _open();
        uint256[3] memory ids;
        for (uint256 i; i < 3; ++i) {
            int24 tick = _tickAway(true, 2 + i);
            ids[i] = _place(i % 2 == 0 ? maker : maker2, true, _wallSize(true), tick, false);
            _say(string.concat("order ", vm.toString(i), " price"), TickMath._calcPriceAtTick(tick, grid));
        }
        (, uint128 first) = _amountForWallOut(true, 1);
        uint256 snap = vm.snapshotState();
        _swapSay("one unit short of the first tick", first - 1);
        vm.revertToState(snap);
        (, uint128 some) = _amountForWallOut(true, _wallSize(true) / 2);
        _swapSay("into the first tick", some);
        for (uint256 i; i < 3; ++i) {
            _orderSay(string.concat("after the swap into the first tick, order ", vm.toString(i)), ids[i]);
        }
        vm.revertToStateAndDelete(snap);
        (, some) = _amountForWallOut(true, 2 * uint256(_wallSize(true)) + _wallSize(true) / 2);
        _swapSay("into the third tick", some);
        for (uint256 i; i < 3; ++i) {
            _orderSay(string.concat("after the swap into the third tick, order ", vm.toString(i)), ids[i]);
        }
    }

    function test_example_sameTick_ordersWithoutYieldFillFirst() public {
        _open();
        int24 tick = _tickAway(true, 2);
        _say("tick price", TickMath._calcPriceAtTick(tick, grid));
        (, uint256 lentId) = _placeStrict(maker2, true, _wallSize(true), tick, true);
        (, uint256 plainId) = _placeStrict(maker, true, _wallSize(true), tick, false);
        (, uint128 amountIn) = _amountForWallOut(true, _wallSize(true) / 2);
        _swapSay("first swap", amountIn);
        _orderSay("after first swap, order without yield", plainId);
        _orderSay("after first swap, order with yield", lentId);
        (, amountIn) = _amountForWallOut(true, _wallSize(true));
        _swapSay("second swap", amountIn);
        _orderSay("after second swap, order without yield", plainId);
        _orderSay("after second swap, order with yield", lentId);
    }

    function test_example_sameTick_plainOrderAndLiquidityOrderShareTheFill() public {
        _open();
        int24 tick = _tickAway(true, 2);
        _say("tick price", TickMath._calcPriceAtTick(tick, grid));
        (, uint256 plainId) = _placeStrict(maker, true, _wallSize(true), tick, false);
        assertTrue(_placeLiquidityStrict(maker2, true, _wallSize(true), tick), "liquidity placed");
        (uint256 leg, uint256 other) = _liquidityLegs(true, tick);
        _say("before, liquidity order token0", leg);
        _say("before, liquidity order token1", other);
        (, uint128 amountIn) = _amountForWallOut(true, _wallSize(true) / 2);
        _swapSay("swap", amountIn);
        _orderSay("after, plain order", plainId);
        (leg, other) = _liquidityLegs(true, tick);
        _say("after, liquidity order token0", leg);
        _say("after, liquidity order token1", other);
    }

    function test_example_betterPricedTickFillsFirst_evenWhenItsOrderYields() public {
        _open();
        _say("nearer tick price", TickMath._calcPriceAtTick(_tickAway(true, 2), grid));
        _say("farther tick price", TickMath._calcPriceAtTick(_tickAway(true, 3), grid));
        (, uint256 plainId) = _placeStrict(maker, true, _wallSize(true), _tickAway(true, 3), false);
        (, uint256 lentId) = _placeStrict(maker2, true, _wallSize(true), _tickAway(true, 2), true);
        (, uint128 amountIn) = _amountForWallOut(true, _wallSize(true) / 2);
        _swapSay("swap", amountIn);
        _orderSay("after, nearer order with yield", lentId);
        _orderSay("after, farther order without yield", plainId);
    }

    function _sayFlow(string memory what, Flow memory f) internal view {
        _say(string.concat(what, ": taker pays"), f.d.amountIn);
        _say(string.concat(what, ": taker receives"), f.d.amountOut);
        console2.log(
            string.concat("EXAMPLE|", what, ": fee rate in pips = ", vm.toString(uint256(f.d.totalSwapFeePips)))
        );
        _say(string.concat(what, ": fee to the protocol"), f.d.protocolFee);
        _say(string.concat(what, ": fee kept by the LPs"), f.d.lpFee);
        _say(string.concat(what, ": fee to the makers"), f.d.makerFee);
        _say(string.concat(what, ": sent to the curve after fee"), f.d.residualNetIn);
        for (uint256 i; i < f.fills; ++i) {
            string memory who = string.concat(what, f.each[i].isLent ? ", order with yield" : ", order without yield");
            _say(string.concat(who, ": sold"), f.each[i].filledInput);
            _say(string.concat(who, ": proceeds at the tick price"), f.each[i].makerOutput);
            _say(string.concat(who, ": fee earned"), f.each[i].makerFee);
        }
    }

    function test_example_feeSplit_makerLpProtocol() public {
        _open();
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        int24 tick = _tickAway(true, 2);
        _say("tick price", TickMath._calcPriceAtTick(tick, grid));
        _placeStrict(maker2, true, _wallSize(true), tick, true);
        _placeStrict(maker, true, _wallSize(true), tick, false);
        assertTrue(_pushPast(true, tick - 1), "pushed");
        (bool found, uint128 amountIn) = _amountForWallOut(true, uint256(_wallSize(true)) + _wallSize(true) / 2);
        assertTrue(found, "sized");
        _sayFlow("swap", _swapFlow(true, amountIn, "fee split"));
    }

    function test_example_dynamicSurplusGoesToThePool() public {
        _openShape(Shape({ tier: 10_000, curve: 4, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 18 }));
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        int24 tick = _tickAway(true, 2);
        _placeStrict(maker, true, _wallSize(true), tick, false);
        (, uint128 amountIn) = _amountForWallOut(true, _wallSize(true));
        uint256 snap = vm.snapshotState();
        _sayFlow("dynamic fee on", _swapFlow(true, amountIn, "on"));
        vm.revertToStateAndDelete(snap);
        factory.setDynamicFee(0, 0, _pairList());
        _sayFlow("dynamic fee off", _swapFlow(true, amountIn, "off"));
    }

    function test_example_liquidityOrderFlipsToTheOtherSide() public {
        _open();
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        int24 tick = _tickAway(true, 2);
        _say("tick price", TickMath._calcPriceAtTick(tick, grid));
        assertTrue(_placeLiquidityStrict(maker2, true, _wallSize(true), tick), "placed");
        (uint256 leg, uint256 other) = _liquidityLegs(true, tick);
        _say("before: liquidity order token0", leg);
        _say("before: liquidity order token1", other);
        (, uint128 amountIn) = _amountForWallOut(true, _wallSize(true));
        _sayFlow("swap", _swapFlow(true, amountIn, "there"));
        (leg, other) = _liquidityLegs(true, tick);
        _say("after the swap: liquidity order token0", leg);
        _say("after the swap: liquidity order token1", other);
        (, amountIn) = _amountForWallOut(false, other);
        _sayFlow("swap back", _swapFlow(false, amountIn, "back"));
        (leg, other) = _liquidityLegs(true, tick);
        _say("after the swap back: liquidity order token0", leg);
        _say("after the swap back: liquidity order token1", other);
    }

    function test_example_tickLimit_threeTicksPerSwap() public {
        _open();
        _walls(5, UNITS, true, false);
        (, uint128 amountIn) = _amountForWallOut(true, 4 * uint256(_wallSize(true)) + _wallSize(true) / 2);
        uint256 snap = vm.snapshotState();
        _sayFlow("limit 64", _swapFlow(true, amountIn, "limit 64"));
        vm.revertToStateAndDelete(snap);
        factory.setFillTicks(0, 3, _pairList());
        _sayFlow("limit 3", _swapFlow(true, amountIn, "limit 3"));
        for (uint256 i; i < 5; ++i) {
            _say(
                string.concat("limit 3, order ", vm.toString(i), " price"),
                TickMath._calcPriceAtTick(wallTicks[i], grid)
            );
            _orderSay(string.concat("limit 3, order ", vm.toString(i)), orderIds[i]);
        }
        _say("limit 3: spot after", pair.spotWad());
    }

    function test_example_fillTickBeforeThePriceReachesIt() public {
        _open();
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        int24 tick = _tickAway(true, 4);
        _say("tick price", TickMath._calcPriceAtTick(tick, grid));
        (, uint256 id) = _placeStrict(maker, true, _wallSize(true), tick, false);
        (, uint128 amountIn) = _amountForTickOut(true, tick, _wallSize(true) / 2);
        uint256 snap = vm.snapshotState();
        _sayFlow("swap of the same size", _swapFlow(true, amountIn, "swap"));
        vm.revertToStateAndDelete(snap);
        uint256 protocolBefore = _protocolFeesIn(true);
        (Run memory r, Flow memory f, uint128 used) = _fillFlow(true, tick, amountIn, "fill");
        _say("tick fill: filler pays", used);
        _say("tick fill: filler receives", r.out);
        _say("tick fill: maker proceeds at the tick price", f.each[0].makerOutput);
        _say("tick fill: maker fee", f.each[0].makerFee);
        _say("tick fill: fee to the protocol", _protocolFeesIn(true) - protocolBefore);
        _say("tick fill: spot after", pair.spotWad());
        _orderSay("tick fill, order", id);
    }

    function test_example_bandPrice_andSplitTrade() public {
        _open();
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
        _say("spot before", pair.spotWad());
        uint128 push = uint128(_reserveIn(true) / 10);
        Run memory moved = this.recordSwap(true, push, 0, false, 0);
        _say("big swap: taker pays token1", push);
        _say("big swap: taker receives token0", moved.out);
        _say("spot after the big swap", pair.spotWad());
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        _say("band buy price", buy);
        _say("band sell price", sell);
        uint128 back = uint128(moved.out / 2);
        (, uint256 backPrice) = _quotedCurvePrice(false, uint128(_reserveIn(false) / 20_000));
        _say("small trade back, same block: price paid", backPrice);
        (, uint256 onwardPrice) = _quotedCurvePrice(true, uint128(_reserveIn(true) / 20_000));
        _say("small trade onward, same block: price paid", onwardPrice);
        uint256 snap = vm.snapshotState();
        Run memory single = this.recordSwap(false, back, 0, false, 0);
        _say("trade back in one swap: pays token0", back);
        _say("trade back in one swap: receives token1", single.out);
        vm.revertToState(snap);
        uint256 total;
        for (uint256 i; i < 5; ++i) {
            total += this.recordSwap(false, back / 5, 0, false, 0).out;
        }
        _say("trade back in five swaps: receives token1", total);
        vm.revertToStateAndDelete(snap);
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
        single = this.recordSwap(false, back, 0, false, 0);
        _say("trade back after the band closed: receives token1", single.out);
    }

    function test_example_lentFillAgainstHandCancel_everyCurve() public {
        uint256 ran;
        for (uint256 i; i < 10; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 root = vm.snapshotState();
                if (_sayLentFillAgainstHandCancel(_shapeAt(i), d == 0)) ++ran;
                vm.revertToStateAndDelete(root);
            }
        }
        assertGe(ran, 1, "a lent order is filled and cancelled on at least one curve");
    }

    function _sayLentFillAgainstHandCancel(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        _openShape(s);
        LentExit memory x = _lentExitAt(isToken0Out, type(uint16).max, type(uint16).max, type(uint32).max);
        console2.log(
            string.concat(
                x.placed ? "LENTGAP|" : "LENTGAP-SKIPPED|",
                _label(s, isToken0Out),
                "|borrowed bps of reserve ",
                vm.toString(x.borrowedBps),
                "|whole hand cancel pays ",
                _fmt(x.handWhole, _unit(isToken0Out)),
                "|swap fills ",
                _fmt(x.bySwap, _unit(isToken0Out))
            )
        );
        if (!x.placed) return false;
        _assertTheFillExitsWhatTheHandCancelPays(x, _label(s, isToken0Out));
        ran_ = true;
    }

    function test_example_openBand_orderFillsBeforeTheRawSpotReachesIt() public {
        _open();
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
        _say("spot before", pair.spotWad());
        this.recordSwap(false, uint128(_reserveIn(false) / 10), 0, false, 0);
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        uint256 spot = pair.spotWad();
        _say("spot after a big swap up", spot);
        _say("band buy price", buy);
        _say("band sell price", sell);
        int24 tick = _tickAway(true, 0);
        uint256 b = TickMath._calcPriceAtTick(tick, grid);
        _say("order price", b);
        (bool placed, uint256 id) = _placeStrict(maker, true, _wallSize(true), tick, false);
        console2.log(
            string.concat(
                "EXAMPLE|order placed between the band sell price and the spot: ",
                placed && b > sell && b < spot ? "yes" : "no"
            )
        );
        _swapSay("small swap down", uint128(_reserveIn(true) / 1000));
        _orderSay("after the small swap down, order", id);
        _say("spot after the small swap down", pair.spotWad());
    }

    function test_fillTick_booksWhatASwapBooks_sameMakerSameFees_everyCurve() public {
        _everyShape(_fillTickBooksWhatASwapBooks, 1);
    }

    function test_fillTick_fillsOrdersWithoutYieldFirst_everyCurve() public {
        _everyShape(_fillTickFillsOrdersWithoutYieldFirst, 1);
    }

    function test_fillTick_anyoneFillsATickThePriceHasNotReached_sameFeeAsASwap_everyCurve() public {
        _everyShape(_anyoneFillsATickThePriceHasNotReached, 1);
    }

    function testFuzz_fillTick_booksWhatASwapBooks_sameMakerSameFees_anyMatrixPair(uint256 shapeSeed, bool isToken0Out)
        public
    {
        _fillTickBooksWhatASwapBooks(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_fillTick_fillsOrdersWithoutYieldFirst_anyMatrixPair(uint256 shapeSeed, bool isToken0Out) public {
        _fillTickFillsOrdersWithoutYieldFirst(_seededShape(shapeSeed), isToken0Out);
    }

    function testFuzz_fillTick_anyoneFillsATickThePriceHasNotReached_sameFeeAsASwap_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        _anyoneFillsATickThePriceHasNotReached(_seededShape(shapeSeed), isToken0Out);
    }
}

contract HumanSpecSwapInvariantHandler {
    HumanSpecSwapInvariantBase internal immutable suite;

    constructor(HumanSpecSwapInvariantBase suite_) {
        suite = suite_;
    }

    function swap(uint256 seed) external {
        suite.actSwap(seed);
    }

    function fillTick(uint256 seed) external {
        suite.actFillTick(seed);
    }

    function place(uint256 seed) external {
        suite.actPlace(seed);
    }

    function wait(uint256 seed) external {
        suite.actWait(seed);
    }

    function changeSettings(uint256 seed) external {
        suite.actSettings(seed);
    }
}

abstract contract HumanSpecSwapInvariantBase is HumanSpecSwapFixture {
    HumanSpecSwapInvariantHandler internal handler;
    uint256 public fillsSeen;
    uint256 public fillsOffTheTickPrice;
    uint256 public fillsWithAnOversizedMakerFee;
    uint256 public settingsChanges;
    uint256 public swapsWorseThanTheCurve;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public override {
        super.setUp();
        _openShape(_invariantShape());
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        _walls(4, UNITS, true, true);
        _walls(4, UNITS, false, true);
        _liquidityWalls(2, UNITS, true);
        handler = new HumanSpecSwapInvariantHandler(this);
        targetContract(address(handler));
    }

    function _scan(bool isToken0Out, Flow memory f) internal {
        (uint24 lentPips, uint24 nonLentPips) = _p().getMakerFeesPips();
        (uint24 lpPips,,) = _p().getFeesPips();
        for (uint256 i; i < f.fills; ++i) {
            ++fillsSeen;
            (uint256 gap, uint256 allowed) = _tickPriceGap(isToken0Out, f.ticks[i], f.each[i]);
            if (gap > allowed) ++fillsOffTheTickPrice;
            uint256 ceiling = f.each[i].makerOutput * lpPips * (f.each[i].isLent ? lentPips : nonLentPips);
            if (f.each[i].makerFee * ONE_PIPS * ONE_PIPS > ceiling) ++fillsWithAnOversizedMakerFee;
        }
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        uint256 reserveIn = _reserveIn(isToken0Out);
        uint128 amountIn = uint128(bound(seed >> 8, reserveIn / 100_000 + 1, reserveIn / 20 + 1));
        uint256 curveAlone;
        try quoter.getAmountOut(address(pair), address(_tokenIn(isToken0Out)), amountIn) returns (uint128 out) {
            curveAlone = out;
        } catch { }
        (Run memory u, Vm.Log[] memory logs) = _swapRunLogged(isToken0Out, amountIn, 0, false, 0);
        if (!u.ok) return;
        _scan(isToken0Out, _decode(logs));
        if (u.out < curveAlone) ++swapsWorseThanTheCurve;
        _check("after the campaign's swap");
    }

    function _swapAfterADueLoanIsLiquidated(uint256[] memory swapsBefore, uint256 waitSeed, uint256 lastSwap) internal {
        for (uint256 i; i < swapsBefore.length; ++i) {
            handler.swap(swapsBefore[i]);
        }
        handler.wait(waitSeed);
        uint256 debtBefore = _p().getTotalBorrowed0();
        handler.swap(lastSwap);
        assertLt(_p().getTotalBorrowed0(), debtBefore, "the last swap's preamble liquidates the loan that came due");
        assertEq(swapsWorseThanTheCurve, 0, "a swap through orders paid less than the curve alone");
    }

    function actFillTick(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        int24 tick = _tickAway(isToken0Out, bound(seed >> 8, 0, 6));
        uint128 amountIn = uint128(bound(seed >> 16, 1, UNITS * _unit(!isToken0Out)));
        (Run memory r, Flow memory f,) = _fillRun(isToken0Out, tick, amountIn);
        if (!r.ok) return;
        _scan(isToken0Out, f);
        _check("after the campaign's tick fill");
    }

    function actPlace(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        int24 tick = _tickAway(isToken0Out, bound(seed >> 8, 0, 6));
        uint128 size = uint128(bound(seed >> 16, 10, UNITS) * _unit(isToken0Out));
        uint256 kind = (seed >> 80) % 3;
        if (kind == 0) _placeStrict(maker, isToken0Out, size, tick, false);
        else if (kind == 1) _placeStrict(maker2, isToken0Out, size, tick, true);
        else _placeLiquidityStrict(lp2, isToken0Out, size, tick);
        _check("after the campaign's order");
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 600));
    }

    function actSettings(uint256 seed) external {
        settings = _drawSettings(seed);
        _applySettings();
        uint16 maxTicks = uint16(bound(_mix(seed, 11), 1, PairConstants.HARD_MAX_FILL_TICKS));
        factory.setFillTicks(uint16(bound(_mix(seed, 12), 0, maxTicks)), maxTicks, _pairList());
        ++settingsChanges;
        _check("after the campaign's change of settings");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_everyFillPaysTheMakerItsTickPrice() public view {
        assertEq(fillsOffTheTickPrice, 0, "a fill paid a maker off its tick's price");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_noMakerFeeAboveItsShareOfTheBaseFee() public view {
        assertEq(fillsWithAnOversizedMakerFee, 0, "a maker's fee went past its share of the base fee");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_ordersNeverCostTheTakerMoreThanTheCurve() public view {
        assertEq(swapsWorseThanTheCurve, 0, "a swap through orders paid less than the curve alone");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_thePoolIsNeverShort() public {
        _check("invariant");
    }

    function afterInvariant() public view {
        console2.log("FILLS-SEEN|", fillsSeen);
        console2.log("SETTINGS-CHANGES|", settingsChanges);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSwapInvariantDefaultCurve is HumanSpecSwapInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }

    function test_swap_afterADueLoanIsLiquidated_paysNoLessThanTheCurveAlone() public {
        uint256[] memory swapsBefore = new uint256[](9);
        for (uint256 i; i < 8; ++i) {
            swapsBefore[i] = 698_554_012;
        }
        swapsBefore[8] = 939_448_540_766_260_395_173_421_148_444_959_840_313_912_785_220;
        _swapAfterADueLoanIsLiquidated(
            swapsBefore, 546_716_189_189_897_945_556_999_672_805_133_602_714_051_221_266, 2_044_940_112_451_052_565_420
        );
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSwapInvariantFlatCurveDynamicFee is HumanSpecSwapInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 100, curve: 1, fee: DYNAMIC_FEE, decimals0: 6, decimals1: 18 });
    }

    function test_swap_afterADueLoanIsLiquidated_paysNoLessThanTheCurveAlone() public {
        uint256[] memory swapsBefore = new uint256[](6);
        for (uint256 i; i < 6; ++i) {
            swapsBefore[i] = 4218;
        }
        _swapAfterADueLoanIsLiquidated(swapsBefore, 2543, 4218);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSwapInvariantSteepCurveUtilizationFee is HumanSpecSwapInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 7, fee: UTILIZATION_FEE, decimals0: 18, decimals1: 6 });
    }

    function test_swap_afterADueLoanIsLiquidated_paysNoLessThanTheCurveAlone() public {
        uint256[] memory swapsBefore = new uint256[](15);
        swapsBefore[0] = 2_628_801_743_317_417_208_800;
        for (uint256 i = 1; i < 15; ++i) {
            swapsBefore[i] = 8628;
        }
        _swapAfterADueLoanIsLiquidated(swapsBefore, 600, 8628);
    }
}

