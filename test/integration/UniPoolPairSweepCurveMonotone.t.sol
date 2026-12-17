// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairSweepTraceFixture } from "./UniPoolPairSplitPlanSolveCount.t.sol";

contract UniPoolPairSweepCurveMonotoneTest is UniPoolPairSweepTraceFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant WALLS = 10;
    uint256 internal constant SIZE = 20_000e18;
    uint256 internal constant FIRST = 8;

    function _spotOf(CryptoSwapMath.CurveState memory c, uint256 d) internal pure returns (uint256 spot_) {
        uint256 x0 = c.reserve0 * c.precision0;
        uint256 x1 = (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, WAD);
        spot_ = CryptoSwapMath._getP(c.ann, c.gamma, x0, x1, d).fullMulDiv(c.priceScale, WAD);
    }

    function _segmentEnd(Trace memory t, bool isToken0Out)
        internal
        view
        returns (CryptoSwapMath.CurveState memory end_)
    {
        (uint256 i, uint256 j) = isToken0Out ? (uint256(1), uint256(0)) : (uint256(0), uint256(1));
        (uint256 out, bool ok) = t.segmentD == 0
            ? CryptoSwapMath.tryGetDy(t.segmentStart, i, j, t.segmentNet)
            : CryptoSwapMath.tryGetDyOn(t.segmentStart, i, j, t.segmentNet, t.segmentD);
        assertTrue(ok, "the segment prices");
        end_ = t.segmentStart;
        if (isToken0Out) {
            end_.reserve1 += t.segmentNet;
            end_.reserve0 -= out;
        } else {
            end_.reserve0 += t.segmentNet;
            end_.reserve1 -= out;
        }
    }

    function _assertOneDirection(bool isToken0Out, uint256 budget, uint256 walls, string memory what) internal {
        uint256 snap = vm.snapshotState();
        uint256 spotBefore = pair.spotWad();
        Trace memory t = _tracedSwap(isToken0Out, budget);
        assertEq(t.sweeps, 1, string.concat(what, ": one sweep"));
        assertEq(t.plans, 1, string.concat(what, ": one split plan"));
        assertEq(t.fillTicks.length, walls, string.concat(what, ": the walls the budget reaches fill"));
        assertEq(t.segments, 1, string.concat(what, ": the memory curve moves in one priced segment"));
        uint256 d = t.segmentD == 0 ? t.segmentStart.d : t.segmentD;
        uint256 start = _spotOf(t.segmentStart, d);
        uint256 end = _spotOf(_segmentEnd(t, isToken0Out), d);
        for (uint256 f; f < t.fillTicks.length; ++f) {
            assertEq(t.fillTicks[f], wallTicks[f], string.concat(what, ": the walls fill in price order"));
            uint256 b = TickMath._calcPriceAtTick(t.fillTicks[f], tickGrid);
            if (isToken0Out) {
                assertLt(b, start, string.concat(what, ": a filled wall lies below the segment's start"));
                assertGe(b, end, string.concat(what, ": the segment ends at or past every filled wall"));
            } else {
                assertGt(b, start, string.concat(what, ": a filled wall lies above the segment's start"));
                assertLe(b, end, string.concat(what, ": the segment ends at or past every filled wall"));
            }
        }
        if (isToken0Out) {
            assertLt(end, start, string.concat(what, ": the memory curve's spot falls"));
            assertLt(pair.spotWad(), spotBefore, string.concat(what, ": the committed spot falls"));
        } else {
            assertGt(end, start, string.concat(what, ": the memory curve's spot rises"));
            assertGt(pair.spotWad(), spotBefore, string.concat(what, ": the committed spot rises"));
        }
        vm.revertToState(snap);
    }

    function _run(bool isToken0Out) internal {
        uint256 size = isToken0Out ? SIZE : SIZE / 2;
        _walls(WALLS, size, isToken0Out, FIRST);
        uint256[] memory reach = _reach(isToken0Out, size);
        uint256[4] memory stops = [uint256(1), 3, 6, 9];
        for (uint256 i; i < stops.length; ++i) {
            uint256 k = stops[i];
            string memory what = string.concat("stop at wall ", vm.toString(k));
            _assertOneDirection(isToken0Out, (reach[k] + reach[k - 1]) / 2, k, what);
        }
    }

    function test_swap_fallingSweep_movesTheMemoryCurveOnceDownPastEveryFilledWall() public {
        _run(true);
    }

    function test_swap_risingSweep_movesTheMemoryCurveOnceUpPastEveryFilledWall() public {
        _run(false);
    }
}
