// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test, console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairSweep as Sweep } from "../../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../../src/libraries/UniPoolPairSweepPlan.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract BoundaryMarginHarness {
    function cold(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 b)
        external
        pure
        returns (uint256, bool)
    {
        return SweepPlan._curveInputToPriceForTest(c, isToken0Out, b);
    }

    function canonical(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 b)
        external
        pure
        returns (uint256, bool)
    {
        return SweepPlan._canonicalInputToPriceForTest(c, isToken0Out, b);
    }

    function stopsShort(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 budget, uint256 b)
        external
        pure
        returns (bool)
    {
        return Sweep._stopsShortForTest(c, isToken0Out, budget, b);
    }
}

contract SweepBoundaryMarginTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint24 internal constant FINEST_TIER = 17;
    uint24 internal constant ONE_PERCENT_TIER = 10_000;

    struct Probe {
        uint256 coldK;
        uint256 coldNext;
        uint256 canonK;
        uint256 canonNext;
    }

    BoundaryMarginHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new BoundaryMarginHarness();
    }

    function _curve(
        uint256 ann,
        uint256 gamma,
        uint256 value0,
        uint256 skewBps,
        uint256 priceScale,
        uint256 p0,
        uint256 p1
    ) internal pure returns (CryptoSwapMath.CurveState memory c_, bool ok_) {
        uint256 reserve0 = value0 / p0;
        uint256 reserve1 = (value0 * skewBps / 10_000).fullMulDiv(WAD, priceScale) / p1;
        if (reserve0 == 0 || reserve1 == 0) return (c_, false);
        uint256 v1 = (reserve1 * p1).fullMulDiv(priceScale, WAD);
        uint256 d;
        (d, ok_) = CryptoSwapMath._tryGetD(ann, gamma, reserve0 * p0, v1);
        c_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: p0,
            precision1: p1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function _grid(uint24 tier) internal pure returns (TickGrid grid_) {
        grid_ = TickMath._buildGrid(TickMath._calcLnBase(tier), 10);
    }

    function _spotTick(CryptoSwapMath.CurveState memory c, TickGrid grid) internal pure returns (int24 tick_) {
        uint256 v0 = c.reserve0 * c.precision0;
        uint256 v1 = (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, WAD);
        uint256 spot = CryptoSwapMath._getP(c.ann, c.gamma, v0, v1, c.d).fullMulDiv(c.priceScale, WAD);
        tick_ = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, grid);
    }

    function _probe(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 bK, uint256 bNext)
        internal
        view
        returns (Probe memory p_, bool ok_)
    {
        bool okA;
        bool okB;
        bool okC;
        bool okD;
        (p_.coldK, okA) = h.cold(c, isToken0Out, bK);
        (p_.coldNext, okB) = h.cold(c, isToken0Out, bNext);
        (p_.canonK, okC) = h.canonical(c, isToken0Out, bK);
        (p_.canonNext, okD) = h.canonical(c, isToken0Out, bNext);
        ok_ = okA && okB && okC && okD && p_.coldK != 0;
    }

    function _adjacent(CryptoSwapMath.CurveState memory c, bool isToken0Out, TickGrid grid, uint256 away)
        internal
        pure
        returns (uint256 bK_, uint256 bNext_)
    {
        int24 st = _spotTick(c, grid);
        int24 tick = isToken0Out ? st - int24(int256(away)) : st + 1 + int24(int256(away));
        bK_ = TickMath._calcPriceAtTick(tick, grid);
        bNext_ = TickMath._calcPriceAtTick(isToken0Out ? tick - 1 : tick + 1, grid);
    }

    function _assertMargin(CryptoSwapMath.CurveState memory c, bool isToken0Out, TickGrid grid, uint256 away)
        internal
        view
        returns (bool measured_, uint256 gap_, uint256 err_)
    {
        (uint256 bK, uint256 bNext) = _adjacent(c, isToken0Out, grid, away);
        Probe memory p;
        (p, measured_) = _probe(c, isToken0Out, bK, bNext);
        if (!measured_) return (false, 0, 0);
        assertGe(p.canonNext, p.canonK, "deciding inputs rise along the walk: canonical to canonical");
        assertGe(p.canonNext, p.coldK, "deciding inputs rise along the walk: the cold first count to the next");
        assertGe(p.coldNext, p.canonK, "deciding inputs rise along the walk: an interior count to the cold last");
        assertGe(p.coldNext, p.coldK, "deciding inputs rise along the walk: cold to cold");
        gap_ = p.canonNext - p.canonK;
        err_ = p.canonK > p.coldK ? p.canonK - p.coldK : p.coldK - p.canonK;
        assertGt(gap_, 2 * err_, "one tick of curve input clears twice the landing error");
        if (p.canonK > 0 && h.stopsShort(c, isToken0Out, p.canonK - 1, bK)) {
            assertLt(p.canonK - 1, p.coldK, "stop-short stays sound against the cold positioning");
        }
        if (h.stopsShort(c, isToken0Out, p.coldK > 0 ? p.coldK - 1 : 0, bK)) {
            assertLt(p.coldK > 0 ? p.coldK - 1 : 0, p.canonK, "stop-short stays sound against the canonical point");
        }
    }

    function _pick(uint256 sel, uint256 lo, uint256 hi) internal pure returns (uint256 v_) {
        uint256 mode = sel % 4;
        if (mode == 0) return lo;
        if (mode == 1) return hi;
        v_ = bound(sel >> 2, lo, hi);
    }

    /// forge-config: default.fuzz.runs = 5000
    function testFuzz_boundaryMargin_tickGapClearsTheLandingError(
        uint256 curveSeed,
        uint256 shapeSeed,
        bool finest,
        bool isToken0Out,
        uint256 away
    ) public view {
        (CryptoSwapMath.CurveState memory c, bool ok) = _fuzzCurve(curveSeed, shapeSeed);
        vm.assume(ok);
        TickGrid grid = _grid(finest ? FINEST_TIER : ONE_PERCENT_TIER);
        (bool measured,,) = _assertMargin(c, isToken0Out, grid, bound(away, 0, finest ? 4000 : 60));
        vm.assume(measured);
    }

    function _fuzzCurve(uint256 curveSeed, uint256 shapeSeed)
        internal
        pure
        returns (CryptoSwapMath.CurveState memory c_, bool ok_)
    {
        uint256 ann = _pick(curveSeed, MIN_A, MAX_A);
        uint256 gamma = _pick(uint256(keccak256(abi.encode(curveSeed))), MIN_GAMMA, MAX_GAMMA);
        uint256 value0 = bound(shapeSeed, 1e21, 1e30);
        uint256 skewBps = bound(shapeSeed >> 100, 2000, 50_000);
        uint256 priceScale = bound(uint256(keccak256(abi.encode(shapeSeed))), 1e15, 1e21);
        uint256 decimalsSel = shapeSeed >> 200;
        uint256 p0 = decimalsSel % 3 == 0 ? 1e12 : (decimalsSel % 3 == 1 ? 1e10 : 1);
        uint256 p1 = (decimalsSel / 3) % 2 == 0 ? 1 : 1e12;
        (c_, ok_) = _curve(ann, gamma, value0, skewBps, priceScale, p0, p1);
    }

    function test_boundaryMargin_extremeCurvesAtTheFinestGrid_reportsTheSmallestRatio() public view {
        uint256[3] memory anns = [MIN_A, uint256(400_000), MAX_A];
        uint256[3] memory gammas = [MIN_GAMMA, uint256(1e16), MAX_GAMMA];
        uint256[4] memory aways = [uint256(0), 10, 400, 4000];
        uint256 minRatio = type(uint256).max;
        uint256 cases;
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                (CryptoSwapMath.CurveState memory c, bool ok) =
                    _curve(anns[a], gammas[g], 2_000_000e18, 10_000, 2e18, 1, 1);
                if (!ok) continue;
                for (uint256 w; w < 4; ++w) {
                    for (uint256 dir; dir < 2; ++dir) {
                        (bool measured, uint256 gap, uint256 err) =
                            _assertMargin(c, dir == 0, _grid(FINEST_TIER), aways[w]);
                        if (!measured) continue;
                        ++cases;
                        uint256 ratio = err == 0 ? type(uint256).max : gap / err;
                        if (ratio < minRatio) minRatio = ratio;
                    }
                }
            }
        }
        console2.log("MARGIN|cases", cases);
        console2.log("MARGIN|min tick gap / landing error", minRatio);
        assertGt(cases, 30, "the extreme curves are measured");
    }
}
