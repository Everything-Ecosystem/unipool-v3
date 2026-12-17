// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, SwapParams } from "../../src/UniPoolTypes.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { logUniform } from "../utils/PairCreationConfig.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

contract UniPoolPairQuoteAmountInLowPriceScaleTest is UniPoolPairWallSwapMatrixFixture {
    uint256 internal constant GENESIS_UNITS0 = 10_000;

    uint256 internal genesisScale;

    struct Quoted {
        bool ok;
        uint128 amountIn;
        uint128 delivered;
    }

    struct Tally {
        uint256 targets;
        uint256 dustTargets;
        uint256 mostGas;
        uint256 remnants;
    }

    function _genesis() internal view override returns (uint128 amount0_, uint128 amount1_) {
        if (genesisScale == 0) return super._genesis();
        uint256 precision0 = 10 ** (18 - token0.decimals());
        uint256 precision1 = 10 ** (18 - token1.decimals());
        amount0_ = uint128(GENESIS_UNITS0 * 10 ** token0.decimals());
        amount1_ = uint128(uint256(amount0_) * precision0 * WAD / (genesisScale * precision1));
    }

    function _lowScale(uint256 s) internal pure returns (uint256 priceScale_) {
        uint256[4] memory scales = [PairConstants.MIN_PRICE_SCALE, 1e5, 1e6, 1e7];
        priceScale_ = scales[s % 4];
    }

    function _lowScaleShape(uint256 s, uint256 c) internal pure returns (Shape memory shape_) {
        uint8[2][4] memory decimals = [[uint8(6), 18], [uint8(18), 18], [uint8(18), 6], [uint8(6), 6]];
        uint256 pick = (c + s) % 4;
        shape_ = Shape({
            tier: _matrixTier(c + s),
            curve: c,
            fee: uint8((c / 2 + s) % 4),
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1]
        });
    }

    function _openLowScale(uint256 priceScale, Shape memory shape) internal returns (string memory what_) {
        genesisScale = priceScale;
        _openShape(shape);
        (,, uint256 livePriceScale,,,) = _p().getCurveParams();
        what_ = string.concat("scale ", vm.toString(livePriceScale), ", ", _shapeName(shape));
    }

    function _quoteIn(bool isToken0Out, uint128 target) internal view returns (Quoted memory q_) {
        try _p().quoteAmountIn(isToken0Out, target) returns (uint128 amountIn, uint128 delivered) {
            (q_.ok, q_.amountIn, q_.delivered) = (true, amountIn, delivered);
        } catch { }
    }

    function _swapExactIn(bool isToken0Out, uint128 amountIn, uint128 minOut) internal returns (uint256 out_) {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        uint256 before = tout.balanceOf(taker);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: minOut, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out_ = tout.balanceOf(taker) - before;
    }

    function _assertQuoterRelays(bool isToken0Out, uint128 target, Quoted memory q, string memory what) internal {
        address tokenIn = address(_tokenIn(isToken0Out));
        (uint128 viaQuoter, uint128 deliveredViaQuoter) = quoter.quoteAmountIn(address(pair), tokenIn, target);
        assertEq(viaQuoter, q.amountIn, string.concat(what, ": the Quoter relays the pair's input"));
        assertEq(deliveredViaQuoter, q.delivered, string.concat(what, ": the Quoter relays the pair's output"));
        uint256 snap = vm.snapshotState();
        (uint128 simulated, uint128 deliveredSimulated) = quoter.simulateAmountIn(address(pair), tokenIn, target);
        vm.revertToState(snap);
        assertEq(simulated, q.amountIn, string.concat(what, ": the simulation names the same input"));
        assertEq(deliveredSimulated, q.delivered, string.concat(what, ": the simulation names the same output"));
    }

    function _assertSwapDelivers(bool isToken0Out, uint128 target, Quoted memory q, string memory what) internal {
        uint256 snap = vm.snapshotState();
        uint256 out = _swapExactIn(isToken0Out, q.amountIn, target);
        assertEq(out, q.delivered, string.concat(what, ": the swap of the quoted input delivers the quote"));
        _check(what);
        vm.revertToState(snap);
    }

    function _assertExactOut(bool isToken0Out, uint128 target, bool minimal, string memory what, Tally memory t)
        internal
        returns (Quoted memory q_)
    {
        uint256 gasBefore = gasleft();
        q_ = _quoteIn(isToken0Out, target);
        uint256 spent = gasBefore - gasleft();
        if (spent > t.mostGas) t.mostGas = spent;
        assertTrue(q_.ok, string.concat(what, ": the exact-out quote answers a target the swap fills"));
        assertGe(q_.delivered, target, string.concat(what, ": the quote delivers the target"));
        _assertQuoterRelays(isToken0Out, target, q_, what);
        _assertSwapDelivers(isToken0Out, target, q_, what);
        if (minimal && q_.amountIn > 1) {
            (bool okLess, uint128 less) = _quotedOut(isToken0Out, q_.amountIn - 1);
            assertTrue(!okLess || less < target, string.concat(what, ": one raw unit less falls short"));
        }
        ++t.targets;
    }

    function _minimal(Shape memory shape) internal pure returns (bool minimal_) {
        minimal_ = shape.fee == STATIC_FEE || shape.fee == MAKER_FEE;
    }

    function _targetsBothWays(Shape memory shape, string memory what, Tally memory t) internal {
        for (uint256 dir; dir < 2; ++dir) {
            bool isToken0Out = dir == 0;
            uint256 reserveOut = _reserveIn(!isToken0Out);
            uint256[6] memory targets = [
                uint256(1),
                3,
                reserveOut / 1e9 + 7,
                reserveOut / 1e6 + 77,
                reserveOut / 1e3 + 777,
                reserveOut / 50 + 7777
            ];
            for (uint256 k; k < targets.length; ++k) {
                _assertExactOut(
                    isToken0Out,
                    uint128(targets[k]),
                    _minimal(shape),
                    string.concat(
                        what, isToken0Out ? ", token0 out, target " : ", token1 out, target ", vm.toString(k)
                    ),
                    t
                );
                if (k < 2) ++t.dustTargets;
            }
        }
    }

    function _everyCurveAtScale(uint256 s) internal {
        Tally memory t;
        for (uint256 c; c < CURVES; ++c) {
            Shape memory shape = _lowScaleShape(s, c);
            string memory what = _openLowScale(_lowScale(s), shape);
            _targetsBothWays(shape, what, t);
        }
        emit log_named_uint("targets", t.targets);
        emit log_named_uint("most gas for one quoteAmountIn", t.mostGas);
        assertEq(t.targets, CURVES * 12, "every curve, both directions, every target");
    }

    function test_quoteAmountIn_answersWhatTheSwapFills_minPriceScale_everyCurve() public {
        _everyCurveAtScale(0);
    }

    function test_quoteAmountIn_answersWhatTheSwapFills_priceScale1e5_everyCurve() public {
        _everyCurveAtScale(1);
    }

    function test_quoteAmountIn_answersWhatTheSwapFills_priceScale1e6_everyCurve() public {
        _everyCurveAtScale(2);
    }

    function test_quoteAmountIn_answersWhatTheSwapFills_priceScale1e7_everyCurve() public {
        _everyCurveAtScale(3);
    }

    function _deadResting0(int24 tick) internal view returns (uint256 resting_) {
        ExecBucket memory b = _p().getExecBucketDead(tick, true);
        resting_ = ExecMath._bucketResting(b.orderFixedNorm, b.remainingFactor);
    }

    function _pinStaleRemnant(int24 tick) internal returns (bool pinned_) {
        uint232 version = _p().getExecTickVersionDead(tick, true);
        uint128 lo = 1;
        uint128 hi = uint128(_reserveIn(true) / 4);
        uint256 snap = vm.snapshotState();
        _otherSwap(hi, true);
        bool consumed = _p().getExecTickVersionDead(tick, true) != version;
        vm.revertToState(snap);
        if (!consumed) return false;
        while (hi - lo > 1) {
            uint128 mid = lo + (hi - lo) / 2;
            _otherSwap(mid, true);
            consumed = _p().getExecTickVersionDead(tick, true) != version;
            vm.revertToState(snap);
            if (consumed) hi = mid;
            else lo = mid;
        }
        _otherSwap(lo, true);
        pinned_ = _deadResting0(tick) > 0 && pair.spotWad() < TickMath._calcPriceAtTick(tick, grid);
    }

    function _placeToken0Wall(uint128 size) internal returns (bool placed_, int24 tick_) {
        int24 spot = _spotTick();
        token0.mint(maker, 9 * uint256(size));
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        for (int24 k; k < 9 && !placed_; ++k) {
            tick_ = spot - k;
            try pair.placeOrder(true, tick_, size, false, address(0)) returns (uint256, uint128, bytes memory batch) {
                OrderBook.keep(OrderBook.BOOK, address(pair), batch);
                placed_ = true;
            } catch { }
        }
        vm.stopPrank();
    }

    function _pastTheRemnant(Shape memory shape, string memory what, Tally memory t) internal {
        (bool placed, int24 tick) = _placeToken0Wall(uint128(_reserveIn(false) / 20 + 12_345));
        if (!placed || !_pinStaleRemnant(tick)) return;
        uint256 remnant = _deadResting0(tick);
        Quoted memory whole = _quoteIn(true, uint128(remnant));
        assertTrue(whole.ok, string.concat(what, ": the remnant's full fill is quoted"));
        uint256[4] memory targets = [remnant / 2 + 1, remnant / 3 + 1, remnant / 5 + 3, remnant / 7 + 5];
        for (uint256 k; k < targets.length; ++k) {
            string memory at = string.concat(what, ", past the remnant, target ", vm.toString(k));
            Quoted memory q = _assertExactOut(true, uint128(targets[k]), _minimal(shape), at, t);
            (, uint256 wallOut,,) = _p().quoteAmountOut(true, q.amountIn);
            assertEq(wallOut, 0, string.concat(at, ": the quote passes the remnant to the curve"));
            assertLt(q.amountIn, whole.amountIn, string.concat(at, ": cheaper than filling the remnant whole"));
        }
        ++t.remnants;
    }

    function test_quoteAmountIn_pastAStaleRemnant_namesTheCurveLegNotTheWholeFill_minPriceScale_everyCurve() public {
        Tally memory t;
        uint8[2][3] memory decimals = [[uint8(18), 18], [uint8(18), 6], [uint8(6), 6]];
        uint24[5] memory tiers = [uint24(100), 500, 1000, 3000, 10_000];
        for (uint256 c; c < CURVES; ++c) {
            Shape memory shape = _lowScaleShape(0, c);
            (shape.decimals0, shape.decimals1) = (decimals[c % 3][0], decimals[c % 3][1]);
            shape.tier = tiers[c % 5];
            _pastTheRemnant(shape, _openLowScale(PairConstants.MIN_PRICE_SCALE, shape), t);
        }
        emit log_named_uint("curves with a stale remnant", t.remnants);
        emit log_named_uint("targets", t.targets);
        assertGe(t.remnants, 6, "the stale remnant is built on most curves");
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_quoteAmountIn_answersWhatTheSwapFills_anyLowPriceScale(
        uint256 seed,
        uint256 scaleSeed,
        uint256 targetSeed,
        bool isToken0Out
    ) public {
        Shape memory shape = _seededShape(seed);
        string memory what = _openLowScale(logUniform(scaleSeed, PairConstants.MIN_PRICE_SCALE, 1e9), shape);
        uint256 reserveOut = _reserveIn(!isToken0Out);
        Tally memory t;
        _assertExactOut(isToken0Out, uint128(logUniform(targetSeed, 1, reserveOut / 20)), _minimal(shape), what, t);
    }
}
