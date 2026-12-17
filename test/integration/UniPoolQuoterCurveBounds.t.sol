// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairFees } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { UniPoolPairSweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { HumanSpecQuotesFixture } from "../human-spec/HumanSpecQuotes.t.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { amountOutMargin } from "../utils/QuoterMargin.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolQuoterCurveBoundsTest is HumanSpecQuotesFixture {
    struct Swapped {
        bool ok;
        uint256 out;
        uint256 fills;
    }

    function test_floorAndCeiling_dustOnBothSubBucketsOfEveryFillableTick_holdWhereTheCurveAloneOverpromises() public {
        _openShape(Shape({ tier: 17, curve: 4, fee: STATIC_FEE, decimals0: 6, decimals1: 18 }));
        _lowestMinOrder(false);
        _dustOnBothSubBuckets(false, PairConstants.HARD_MAX_FILL_TICKS);
        (bool found,, uint256 hi) = _planReaching(false, PairConstants.HARD_MAX_FILL_TICKS);
        assertTrue(found, "a swap reaches every dust tick");
        uint128 amountIn = uint128(hi + hi / 1e6);
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(token0));
        uint128 curveAlone = UniPoolPairFees.getAmountOut(info.curve, false, amountIn, info.fees);
        Swapped memory s = _swapCounted(false, amountIn);
        assertTrue(s.ok, "the swap lands");
        assertEq(s.fills, 2 * PairConstants.HARD_MAX_FILL_TICKS, "the swap fills both sub-buckets of every tick");
        assertGt(curveAlone, s.out, "the curve alone prices above a swap through dust walls");
        assertLe(quoter.getAmountOut(address(pair), address(token0), amountIn), s.out, "the floor stays under the swap");
        uint128 ceiling = quoter.getAmountIn(address(pair), address(token0), curveAlone);
        assertGe(_swapCounted(false, ceiling).out, curveAlone, "the swap of the ceiling delivers the curve's output");
    }

    function test_floorAndCeiling_matrixStatesWhereTheCurveAloneOverpromised_hold() public {
        uint16[9] memory states = [210, 327, 651, 728, 878, 1111, 1171, 1307, 1499];
        for (uint256 i; i < states.length; ++i) {
            uint256 mark = FrameMemory.mark();
            uint256 snap = vm.snapshotState();
            assertTrue(
                _boundsHoldWhereTheCurveAloneOverpromises(uint256(keccak256(abi.encode(7, uint256(states[i]))))),
                "the curve alone promises more than the swap delivers"
            );
            vm.revertToStateAndDelete(snap);
            FrameMemory.release(mark);
        }
    }

    function test_floor_refusesExactlyWhereTheCurveLegOfTheWholeInputRefuses() public {
        _openShape(Shape({ tier: 100, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 }));
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(token0));
        uint256 lo = 1;
        uint256 hi = type(uint128).max;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_floorQuotes(info, uint128(mid))) lo = mid;
            else hi = mid;
        }
        assertTrue(_curveAloneQuotes(info, uint128(lo)), "the curve leg of the largest quoted input prices");
        assertFalse(_curveAloneQuotes(info, uint128(hi)), "the curve leg of one more unit refuses");
    }

    function curveAloneOut(UniPoolPairSwap.SwapInfo memory info, uint128 amountIn) external pure returns (uint128) {
        return UniPoolPairFees.getAmountOut(info.curve, info.isToken0Out, amountIn, info.fees);
    }

    function test_floorAndCeiling_noWall_theSwapDeliversAtMostTheMarginAboveTheFloor_everyCurve() public {
        uint8[2][3] memory decimals = [[18, 18], [6, 18], [18, 6]];
        for (uint256 c; c < CURVES; ++c) {
            for (uint256 d; d < 3; ++d) {
                for (uint256 side; side < 2; ++side) {
                    uint256 snap = vm.snapshotState();
                    _openShape(
                        Shape({
                            tier: _matrixTier(c + d),
                            curve: c,
                            fee: uint8((c + d + side) % 3),
                            decimals0: decimals[d][0],
                            decimals1: decimals[d][1]
                        })
                    );
                    _assertBoundsWithoutWalls(side == 1, _reserveIn(side == 1) / 1000);
                    _assertBoundsWithoutWalls(side == 1, _reserveIn(side == 1) / 20);
                    vm.revertToStateAndDelete(snap);
                }
            }
        }
    }

    function _boundsHoldWhereTheCurveAloneOverpromises(uint256 seed) internal returns (bool overpromised_) {
        bool isToken0Out = (seed >> 250) & 1 == 1;
        Tally memory t;
        _openShape(_seededShape(seed));
        uint256 n = _randomBook(seed, isToken0Out);
        _grow(isToken0Out, bound(seed >> 64, 1 hours, 120 days), t);
        pair.stabilize();
        uint128 amountIn = _amount(seed >> 3, isToken0Out, n);
        address tokenIn = address(_tokenIn(isToken0Out));
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), tokenIn);
        uint128 curveAlone = UniPoolPairFees.getAmountOut(info.curve, isToken0Out, amountIn, info.fees);
        Swapped memory s = _swapCounted(isToken0Out, amountIn);
        assertTrue(s.ok, "the swap lands");
        overpromised_ = curveAlone > s.out;
        assertLe(quoter.getAmountOut(address(pair), tokenIn, amountIn), s.out, "the floor stays under the swap");
        uint128 ceiling = quoter.getAmountIn(address(pair), tokenIn, curveAlone);
        assertGe(_swapCounted(isToken0Out, ceiling).out, curveAlone, "the swap of the ceiling delivers the target");
    }

    function _assertBoundsWithoutWalls(bool isToken0Out, uint256 amount) internal {
        address tokenIn = address(_tokenIn(isToken0Out));
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), tokenIn);
        uint256 margin = amountOutMargin(info.curve, isToken0Out, info.fees);
        uint128 floor = quoter.getAmountOut(address(pair), tokenIn, uint128(amount));
        Swapped memory s = _swapCounted(isToken0Out, uint128(amount));
        assertTrue(s.ok, "the swap lands");
        assertEq(s.fills, 0, "no wall rests on the path");
        assertLe(floor, s.out, "the floor stays under the swap");
        assertLe(s.out - floor, margin, "the swap delivers at most the margin above the floor");
        uint128 target = uint128(s.out / 2);
        uint128 ceiling = quoter.getAmountIn(address(pair), tokenIn, target);
        assertGe(
            ceiling,
            UniPoolPairFees.getAmountIn(info.curve, isToken0Out, target, info.fees),
            "the ceiling covers the curve's own input"
        );
        assertLe(
            ceiling,
            UniPoolPairFees.getAmountIn(info.curve, isToken0Out, uint128(target + margin), info.fees),
            "the ceiling costs at most the curve's input of the target and the margin"
        );
        assertGe(_swapCounted(isToken0Out, ceiling).out, target, "the swap of the ceiling delivers the target");
    }

    function _floorQuotes(UniPoolPairSwap.SwapInfo memory info, uint128 amountIn) internal view returns (bool ok_) {
        try quoter.getAmountOut(info.curve, info.isToken0Out, amountIn, info.fees) returns (uint128) {
            ok_ = true;
        } catch { }
    }

    function _curveAloneQuotes(UniPoolPairSwap.SwapInfo memory info, uint128 amountIn)
        internal
        view
        returns (bool ok_)
    {
        try this.curveAloneOut(info, amountIn) returns (uint128) {
            ok_ = true;
        } catch { }
    }

    function _lowestMinOrder(bool isToken0) internal {
        (,,,, uint64 precision0, uint64 precision1) = _p().getCurveParams();
        uint256 precision = isToken0 ? precision0 : precision1;
        uint256 lowest = (FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR + precision - 1) / precision;
        if (lowest < FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS) lowest = FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS;
        factory.setMinTokenAmount(isToken0, uint128(lowest), _pairList());
    }

    function _dustOnBothSubBuckets(bool isToken0Out, uint256 ticks) internal {
        (,,,, uint64 precision0, uint64 precision1) = _p().getCurveParams();
        (uint128 min0, uint128 min1) = _p().getMinTokenAmounts();
        int24 st = _spotTick();
        for (uint256 k = 1; k <= ticks; ++k) {
            int24 tick = isToken0Out ? st + 1 - int24(int256(k)) : st + int24(int256(k));
            uint128 size = _justPastAnInputUnit(
                isToken0Out, isToken0Out ? min0 : min1, TickMath._calcPriceAtTick(tick, grid), precision0, precision1
            );
            _place(maker, isToken0Out, size, tick, false);
            _place(maker2, isToken0Out, size, tick, true);
        }
    }

    function _justPastAnInputUnit(bool isToken0Out, uint256 min, uint256 b, uint256 precision0, uint256 precision1)
        internal
        pure
        returns (uint128 size_)
    {
        uint256 units = UniPoolPairSweep._outToIn(isToken0Out, min, b, precision0, precision1) + 1;
        uint256 lo = min;
        uint256 hi = min * 4 + 1e36;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (UniPoolPairSweep._outToIn(isToken0Out, mid, b, precision0, precision1) >= units) hi = mid;
            else lo = mid;
        }
        if (UniPoolPairSweep._outToInCeil(isToken0Out, hi, b, precision0, precision1) == units) ++hi;
        size_ = uint128(hi);
    }

    function _swapCounted(bool isToken0Out, uint128 amountIn) internal returns (Swapped memory s_) {
        uint256 snap = vm.snapshotState();
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            s_.ok = true;
        } catch { }
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(pair) && logs[i].topics.length != 0
                    && logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector
            ) ++s_.fills;
        }
        s_.out = tout.balanceOf(taker) - before;
        vm.revertToStateAndDelete(snap);
    }
}
