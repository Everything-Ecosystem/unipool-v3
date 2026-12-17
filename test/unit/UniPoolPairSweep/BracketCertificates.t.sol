// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairEffectiveState as EffState } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairSweep as Sweep } from "../../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../../src/libraries/UniPoolPairSweepPlan.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract BracketCertificatesHarness {
    function stopsShortCerts(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 budget, uint256 b)
        external
        pure
        returns (bool, uint256, uint256)
    {
        return Sweep._stopsShortCertsForTest(c, isToken0Out, budget, b);
    }

    function stopsShort(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 budget, uint256 b)
        external
        pure
        returns (bool)
    {
        return Sweep._stopsShortForTest(c, isToken0Out, budget, b);
    }

    function liveCert(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 spot0, uint256 reserveD)
        external
        pure
        returns (uint256, uint256)
    {
        return SweepPlan._liveCertForTest(c, isToken0Out, spot0, reserveD);
    }

    function bracket(uint256 ann, uint256 gamma, uint256 d) external pure returns (uint256 pLo_, uint256 pHi_) {
        EffState.Bracket memory g = EffState.bracket(ann, gamma, d);
        (pLo_, pHi_) = (g.pLo, g.pHi);
    }
}

contract SweepBracketCertificatesTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;

    BracketCertificatesHarness internal h;

    struct CurveSeed {
        uint256 ann;
        uint256 gamma;
        uint256 value0;
        uint256 skewBps;
        uint256 priceScale;
        bool sixDecimals0;
        bool sixDecimals1;
    }

    function setUp() public {
        placePinnedLibraries();
        h = new BracketCertificatesHarness();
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

    function _fuzzedCurve(CurveSeed memory seed) internal pure returns (CryptoSwapMath.CurveState memory c, bool ok) {
        (c, ok) = _curve(
            bound(seed.ann, MIN_A, MAX_A),
            bound(seed.gamma, MIN_GAMMA, MAX_GAMMA),
            bound(seed.value0, 1e21, 1e30),
            bound(seed.skewBps, 100, 1_000_000),
            bound(seed.priceScale, 1e15, 1e21),
            seed.sixDecimals0 ? 1e12 : 1,
            seed.sixDecimals1 ? 1e12 : 1
        );
    }

    function _spot(CryptoSwapMath.CurveState memory c) internal pure returns (uint256 spot_) {
        uint256 v0 = c.reserve0 * c.precision0;
        uint256 v1 = (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, WAD);
        spot_ = CryptoSwapMath._getP(c.ann, c.gamma, v0, v1, c.d).fullMulDiv(c.priceScale, WAD);
    }

    function _wall(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 ticksAway)
        internal
        pure
        returns (uint256 b)
    {
        int24 st = TickMath._calcTickAtPrice(_spot(c), TickMath.Rounding.Down, OnePercentGrid.GRID);
        int24 tick = isToken0Out ? st - int16(int256(ticksAway)) : st + int16(int256(ticksAway));
        b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
    }

    function testFuzz_stopsShortCerts_boundTheFarBracketEnd(CurveSeed memory seed, bool isToken0Out, uint256 budgetSeed)
        public
        view
    {
        (CryptoSwapMath.CurveState memory c, bool ok) = _fuzzedCurve(seed);
        vm.assume(ok);
        (uint256 certAbove, uint256 certBelow) =
            _stopsShortCerts(c, isToken0Out, bound(budgetSeed, 0, 8 * (isToken0Out ? c.reserve1 : c.reserve0)));
        (uint256 pLo, uint256 pHi) = h.bracket(c.ann, c.gamma, c.d);
        if (isToken0Out) {
            assertEq(certBelow, 0, "a falling budget certifies the floor side only");
            if (certAbove != 0) assertGe(certAbove, pLo, "a target at or above the certificate clears the floor");
        } else {
            assertEq(certAbove, 0, "a rising budget certifies the ceiling side only");
            if (certBelow != 0) assertLe(certBelow, pHi, "a target at or below the certificate clears the ceiling");
        }
    }

    function testFuzz_stopsShortCerts_aWallPastTheFarCertificateStopsShort(
        CurveSeed memory seed,
        bool isToken0Out,
        uint256 budgetSeed,
        uint256 ticksAway
    ) public view {
        (CryptoSwapMath.CurveState memory c, bool ok) = _fuzzedCurve(seed);
        vm.assume(ok);
        uint256 budget = bound(budgetSeed, 0, 2 * (isToken0Out ? c.reserve1 : c.reserve0));
        uint256 end;
        {
            (uint256 certAbove, uint256 certBelow) = _stopsShortCerts(c, isToken0Out, budget);
            end = isToken0Out ? certAbove : certBelow;
        }
        vm.assume(end != 0);
        _assertPastTheEndStopsShort(c, isToken0Out, budget, end, bound(ticksAway, 1, 200));
    }

    function _stopsShortCerts(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 budget)
        internal
        view
        returns (uint256 certAbove_, uint256 certBelow_)
    {
        uint256 b = _wall(c, isToken0Out, isToken0Out ? 0 : 1);
        (, certAbove_, certBelow_) = h.stopsShortCerts(c, isToken0Out, budget, b);
    }

    function _assertPastTheEndStopsShort(
        CryptoSwapMath.CurveState memory c,
        bool isToken0Out,
        uint256 budget,
        uint256 end,
        uint256 ticksAway
    ) internal view {
        uint256 b = _wall(c, isToken0Out, ticksAway);
        uint256 target = Sweep._targetPwad(b, c.priceScale);
        bool beyond = isToken0Out
            ? target < end && end - target > end / Sweep.STOP_SHORT_MARGIN_DIV
            : target > end && target - end > end / Sweep.STOP_SHORT_MARGIN_DIV;
        if (beyond) assertTrue(h.stopsShort(c, isToken0Out, budget, b), "a truncated wall is one the budget misses");
    }

    function testFuzz_liveCert_boundsTheNearBracketEnd(CurveSeed memory seed, bool isToken0Out) public view {
        (CryptoSwapMath.CurveState memory c, bool ok) = _fuzzedCurve(seed);
        vm.assume(ok);
        (uint256 certAbove, uint256 certBelow) = h.liveCert(c, isToken0Out, _spot(c), c.d);
        (uint256 pLo, uint256 pHi) = h.bracket(c.ann, c.gamma, c.d);
        if (isToken0Out) {
            assertEq(certAbove, 0, "a falling pass certifies the ceiling side only");
            if (certBelow != 0) assertLe(certBelow, pHi, "every in-path target clears the ceiling");
        } else {
            assertEq(certBelow, 0, "a rising pass certifies the floor side only");
            if (certAbove != 0) assertGe(certAbove, pLo, "every in-path target clears the floor");
        }
    }

    function test_liveCert_certifiesNothingOffTheSolvedReserves() public view {
        (CryptoSwapMath.CurveState memory c,) = _curve(100 * 4 * 10_000, 1e16, 2_000_000e18, 10_000, 2e18, 1, 1);
        uint256 spot = _spot(c);
        (uint256 above, uint256 below) = h.liveCert(c, true, spot, c.d);
        assertGt(below, 0, "the solved reserves certify the ceiling side");
        assertEq(above, 0, "and only it");
        (above, below) = h.liveCert(c, false, spot, c.d);
        assertGt(above, 0, "the solved reserves certify the floor side");
        (above, below) = h.liveCert(c, true, spot, 0);
        assertEq(above + below, 0, "no reserve solve: no certificate");
        (above, below) = h.liveCert(c, true, spot, c.d + 1);
        assertEq(above + below, 0, "a solve off the cached invariant: no certificate");
        (above, below) = h.liveCert(c, false, type(uint256).max, c.d);
        assertEq(above + below, 0, "the drain sentinel: no certificate");
    }
}
