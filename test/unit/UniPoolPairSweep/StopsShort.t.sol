// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairSweep as Sweep } from "../../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../../src/libraries/UniPoolPairSweepPlan.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract StopsShortHarness {
    function stopsShort(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 budget, uint256 b)
        external
        pure
        returns (bool)
    {
        return Sweep._stopsShortForTest(c, isToken0Out, budget, b);
    }

    function inputToPrice(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 b)
        external
        pure
        returns (uint256, bool)
    {
        return SweepPlan._curveInputToPriceForTest(c, isToken0Out, b);
    }

    function getYAnalytic(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256) {
        return CryptoSwapMath.getYAnalytic(ann, gamma, x, d);
    }
}

contract SweepStopsShortTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;

    StopsShortHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new StopsShortHarness();
    }

    function _curve(
        uint256 ann,
        uint256 gamma,
        uint256 value0,
        uint256 skewBps,
        uint256 priceScale,
        uint256 precision0,
        uint256 precision1
    ) internal pure returns (CryptoSwapMath.CurveState memory c, bool ok) {
        uint256 reserve0 = value0 / precision0;
        uint256 reserve1 = (value0 * skewBps / 10_000).fullMulDiv(WAD, priceScale) / precision1;
        if (reserve0 == 0 || reserve1 == 0) return (c, false);
        uint256 v1 = (reserve1 * precision1).fullMulDiv(priceScale, WAD);
        uint256 d;
        (d, ok) = CryptoSwapMath._tryGetD(ann, gamma, reserve0 * precision0, v1);
        c = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: precision0,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function _defaultCurve() internal pure returns (CryptoSwapMath.CurveState memory c) {
        (c,) = _curve(100 * 4 * 10_000, 1e16, 2_000_000e18, 10_000, 2e18, 1, 1);
    }

    function _spotTick(CryptoSwapMath.CurveState memory c) internal pure returns (int24) {
        uint256 v0 = c.reserve0 * c.precision0;
        uint256 v1 = (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, WAD);
        uint256 spot = CryptoSwapMath._getP(c.ann, c.gamma, v0, v1, c.d).fullMulDiv(c.priceScale, WAD);
        return TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _wall(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 ticksAway)
        internal
        pure
        returns (uint256 b)
    {
        int24 st = _spotTick(c);
        int24 tick = isToken0Out ? st - int16(int256(ticksAway)) : st + int16(int256(ticksAway));
        b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
    }

    function testFuzz_stopsShort_neverSkipsAReachableCandidate(
        uint256 ann,
        uint256 gamma,
        uint256 value0,
        uint256 skewBps,
        uint256 priceScale,
        bool sixDecimals0,
        bool sixDecimals1,
        bool isToken0Out,
        uint256 ticksAway,
        uint256 budgetSeed
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        value0 = bound(value0, 1e21, 1e30);
        skewBps = bound(skewBps, 2000, 50_000);
        priceScale = bound(priceScale, 1e15, 1e21);
        (CryptoSwapMath.CurveState memory c, bool ok) =
            _curve(ann, gamma, value0, skewBps, priceScale, sixDecimals0 ? 1e12 : 1, sixDecimals1 ? 1e12 : 1);
        vm.assume(ok);

        uint256 b = _wall(c, isToken0Out, bound(ticksAway, isToken0Out ? 0 : 1, 80));
        (uint256 netIn, bool inRange) = h.inputToPrice(c, isToken0Out, b);
        vm.assume(inRange);

        uint256 budget;
        uint256 mode = budgetSeed % 4;
        uint256 near = bound(budgetSeed >> 2, 0, (mode == 3 ? netIn / 1e7 : netIn / 1000) + 1);
        if (mode == 0) budget = bound(budgetSeed >> 2, 0, 2 * netIn + 1);
        else if (mode == 2) budget = netIn + near;
        else budget = netIn > near ? netIn - near : 0;

        if (h.stopsShort(c, isToken0Out, budget, b)) {
            assertLt(budget, netIn, "a skipped plan never drops a reachable candidate");
        }
    }

    function test_stopsShort_halfTheInputStopsShortOfAFallingWall() public view {
        CryptoSwapMath.CurveState memory c = _defaultCurve();
        uint256 b = _wall(c, true, 5);
        (uint256 netIn, bool ok) = h.inputToPrice(c, true, b);
        assertTrue(ok, "in range");
        assertGt(netIn, 0, "the wall is ahead");
        assertTrue(h.stopsShort(c, true, netIn / 2, b), "half the input stops short");
        assertFalse(h.stopsShort(c, true, netIn, b), "the exact input reaches it");
    }

    function test_stopsShort_halfTheInputStopsShortOfARisingWall() public view {
        CryptoSwapMath.CurveState memory c = _defaultCurve();
        uint256 b = _wall(c, false, 5);
        (uint256 netIn, bool ok) = h.inputToPrice(c, false, b);
        assertTrue(ok, "in range");
        assertGt(netIn, 0, "the wall is ahead");
        assertTrue(h.stopsShort(c, false, netIn / 2, b), "half the input stops short");
        assertFalse(h.stopsShort(c, false, netIn, b), "the exact input reaches it");
    }

    function test_stopsShort_aSmallSwapStopsShortOfAFarWall() public view {
        CryptoSwapMath.CurveState memory c = _defaultCurve();
        assertTrue(h.stopsShort(c, true, 20_000e18, _wall(c, true, 40)), "falling");
        assertTrue(h.stopsShort(c, false, 20_000e18, _wall(c, false, 40)), "rising");
    }

    function test_stopsShort_aBudgetPastTheBracketDefersToTheSolve() public view {
        CryptoSwapMath.CurveState memory c = _defaultCurve();
        assertFalse(h.stopsShort(c, true, 1e30, _wall(c, true, 5)), "falling");
        assertFalse(h.stopsShort(c, false, 1e30, _wall(c, false, 5)), "rising");
    }

    function test_stopsShort_aBudgetPastTheSolveFloorDefersWithoutReverting() public {
        (CryptoSwapMath.CurveState memory c, bool ok) = _curve(MAX_A, MAX_GAMMA, 1_000_000e18, 10_000, WAD, 1, 1);
        assertTrue(ok, "the corner curve solves");
        uint256 budget = 3 * c.d;
        uint256 xIn = c.reserve0 + budget + 1;
        assertLe(xIn, c.d * 4, "the end state sits under the bracket's 4D cap");
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.getYAnalytic(c.ann, c.gamma, xIn, c.d);
        assertFalse(h.stopsShort(c, false, budget, _wall(c, false, 5)), "rising");
        assertFalse(h.stopsShort(c, true, budget, _wall(c, true, 5)), "falling");
    }
}
