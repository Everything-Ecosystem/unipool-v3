// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairSweep as Sweep } from "../../../src/libraries/UniPoolPairSweep.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { BoundaryMarginHarness } from "./BoundaryMargin.t.sol";
import { BracketCertificatesHarness } from "./BracketCertificates.t.sol";
import { StopsShortHarness } from "./StopsShort.t.sol";
import { WholeBookShortcutHarness } from "./WholeBookShortcut.t.sol";

contract SweepPlannerSoundnessGridTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint24 internal constant FINEST_TIER = 17;
    uint24 internal constant ONE_PERCENT_TIER = 10_000;

    struct Shape {
        uint256 ann;
        uint256 gamma;
        uint256 skewBps;
        uint256 p0;
        uint256 p1;
        uint256 priceScale;
        uint256 value0;
    }

    struct Tally {
        uint256 curves;
        uint256 certs;
        uint256 truncated;
        uint256 skipped;
        uint256 reached;
        uint256 booked;
        uint256 measured;
        uint256 minRatio;
    }

    struct Probe {
        uint256 coldK;
        uint256 coldNext;
        uint256 canonK;
        uint256 canonNext;
    }

    BracketCertificatesHarness internal certs;
    StopsShortHarness internal shorts;
    WholeBookShortcutHarness internal book;
    BoundaryMarginHarness internal margin;

    function setUp() public {
        placePinnedLibraries();
        certs = new BracketCertificatesHarness();
        shorts = new StopsShortHarness();
        book = new WholeBookShortcutHarness();
        margin = new BoundaryMarginHarness();
    }

    function _ann(uint256 i) internal pure returns (uint256 ann_) {
        ann_ = i == 0 ? MIN_A : (i == 1 ? DefaultPairConfig.ANN : MAX_A);
    }

    function _gamma(uint256 i) internal pure returns (uint256 gamma_) {
        gamma_ = i == 0 ? MIN_GAMMA : (i == 1 ? 1e16 : MAX_GAMMA);
    }

    function _precisions(uint256 i) internal pure returns (uint256 p0_, uint256 p1_) {
        if (i == 0) return (1, 1);
        if (i == 1) return (1e12, 1);
        if (i == 2) return (1, 1e12);
        return (1e10, 1e12);
    }

    function _shape(uint256 a, uint256 g, uint256 skewBps, uint256 d) internal pure returns (Shape memory s_) {
        (uint256 p0, uint256 p1) = _precisions(d);
        uint256 pick = a + 2 * g + 3 * d + skewBps;
        s_ = Shape({
            ann: _ann(a),
            gamma: _gamma(g),
            skewBps: skewBps,
            p0: p0,
            p1: p1,
            priceScale: [uint256(1e15), 2e18, 1e21][pick % 3],
            value0: [uint256(1e21), 2_000_000e18, 1e30][(pick / 3) % 3]
        });
    }

    function _curve(Shape memory s) internal pure returns (CryptoSwapMath.CurveState memory c_, bool ok_) {
        uint256 reserve0 = s.value0 / s.p0;
        uint256 reserve1 = (s.value0 * s.skewBps / 10_000).fullMulDiv(WAD, s.priceScale) / s.p1;
        if (reserve0 == 0 || reserve1 == 0) return (c_, false);
        uint256 v1 = (reserve1 * s.p1).fullMulDiv(s.priceScale, WAD);
        uint256 d;
        (d, ok_) = CryptoSwapMath._tryGetD(s.ann, s.gamma, reserve0 * s.p0, v1);
        c_ = CryptoSwapMath.CurveState({
            ann: s.ann,
            gamma: s.gamma,
            priceScale: s.priceScale,
            d: d,
            precision0: s.p0,
            precision1: s.p1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function _spot(CryptoSwapMath.CurveState memory c) internal pure returns (uint256 spot_) {
        uint256 v0 = c.reserve0 * c.precision0;
        uint256 v1 = (c.reserve1 * c.precision1).fullMulDiv(c.priceScale, WAD);
        spot_ = CryptoSwapMath._getP(c.ann, c.gamma, v0, v1, c.d).fullMulDiv(c.priceScale, WAD);
    }

    function _wall(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 ticksAway, TickGrid grid)
        internal
        pure
        returns (uint256 b_)
    {
        int24 st = TickMath._calcTickAtPrice(_spot(c), TickMath.Rounding.Down, grid);
        int24 tick = isToken0Out ? st - int24(int256(ticksAway)) : st + int24(int256(ticksAway));
        b_ = TickMath._calcPriceAtTick(tick, grid);
    }

    function _onePercent() internal pure returns (TickGrid grid_) {
        grid_ = TickMath._buildGrid(TickMath._calcLnBase(ONE_PERCENT_TIER), 10);
    }

    function _finest() internal pure returns (TickGrid grid_) {
        grid_ = TickMath._buildGrid(TickMath._calcLnBase(FINEST_TIER), 10);
    }

    function _reserveIn(CryptoSwapMath.CurveState memory c, bool isToken0Out) internal pure returns (uint256 r_) {
        r_ = isToken0Out ? c.reserve1 : c.reserve0;
    }

    function test_certificates_onTheExtremeCurveGrid_certifyOnlyTargetsInsideTheBracket() public view {
        uint256[5] memory skews = [uint256(100), 2000, 10_000, 50_000, 1_000_000];
        Tally memory t;
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                for (uint256 k; k < skews.length; ++k) {
                    for (uint256 d; d < 4; ++d) {
                        (CryptoSwapMath.CurveState memory c, bool ok) = _curve(_shape(a, g, skews[k], d));
                        if (!ok) continue;
                        ++t.curves;
                        _assertCertificates(c, true, t);
                        _assertCertificates(c, false, t);
                    }
                }
            }
        }
        assertGt(t.curves, 100, "the grid solves most of its curves");
        assertGt(t.certs, 200, "the grid issues certificates on both sides");
        assertGt(t.truncated, 50, "the grid truncates walls past a far certificate");
    }

    function _assertCertificates(CryptoSwapMath.CurveState memory c, bool isToken0Out, Tally memory t) internal view {
        (uint256 pLo, uint256 pHi) = certs.bracket(c.ann, c.gamma, c.d);
        (uint256 above, uint256 below) = certs.liveCert(c, isToken0Out, _spot(c), c.d);
        if (isToken0Out) {
            assertEq(above, 0, "a falling pass certifies the ceiling side only");
            if (below != 0) assertLe(below, pHi, "a near certificate never certifies past the ceiling");
        } else {
            assertEq(below, 0, "a rising pass certifies the floor side only");
            if (above != 0) assertGe(above, pLo, "a near certificate never certifies past the floor");
        }
        if (above + below != 0) ++t.certs;
        uint256 reserveIn = _reserveIn(c, isToken0Out);
        uint256[4] memory budgets = [reserveIn / 1000, reserveIn / 10, reserveIn, 4 * reserveIn];
        for (uint256 i; i < budgets.length; ++i) {
            uint256 end = _farEnd(c, isToken0Out, budgets[i], pLo, pHi);
            if (end == 0) continue;
            ++t.certs;
            _assertTruncatedStopShort(c, isToken0Out, budgets[i], end, t);
        }
    }

    function _farEnd(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 budget, uint256 pLo, uint256 pHi)
        internal
        view
        returns (uint256 end_)
    {
        (, uint256 above, uint256 below) =
            certs.stopsShortCerts(c, isToken0Out, budget, _wall(c, isToken0Out, isToken0Out ? 0 : 1, _onePercent()));
        if (isToken0Out) {
            assertEq(below, 0, "a falling budget certifies the floor side only");
            if (above != 0) assertGe(above, pLo, "a far certificate never certifies past the floor");
            end_ = above;
        } else {
            assertEq(above, 0, "a rising budget certifies the ceiling side only");
            if (below != 0) assertLe(below, pHi, "a far certificate never certifies past the ceiling");
            end_ = below;
        }
    }

    function _assertTruncatedStopShort(
        CryptoSwapMath.CurveState memory c,
        bool isToken0Out,
        uint256 budget,
        uint256 end,
        Tally memory t
    ) internal view {
        uint256[5] memory aways = [uint256(1), 3, 10, 40, 200];
        for (uint256 i; i < aways.length; ++i) {
            uint256 b = _wall(c, isToken0Out, aways[i], _onePercent());
            if (!_beyond(c, isToken0Out, end, b)) continue;
            ++t.truncated;
            assertTrue(certs.stopsShort(c, isToken0Out, budget, b), "a wall truncated past the far end stops short");
        }
    }

    function _beyond(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 end, uint256 b)
        internal
        pure
        returns (bool beyond_)
    {
        uint256 target = Sweep._targetPwad(b, c.priceScale);
        beyond_ = isToken0Out
            ? target < end && end - target > end / Sweep.STOP_SHORT_MARGIN_DIV
            : target > end && target - end > end / Sweep.STOP_SHORT_MARGIN_DIV;
    }

    function test_stopsShort_onTheExtremeCurveGrid_neverSkipsAReachableCandidate() public view {
        uint256[5] memory skews = [uint256(100), 2000, 10_000, 50_000, 1_000_000];
        Tally memory t;
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                for (uint256 k; k < skews.length; ++k) {
                    for (uint256 d; d < 4; ++d) {
                        (CryptoSwapMath.CurveState memory c, bool ok) = _curve(_shape(a, g, skews[k], d));
                        if (!ok) continue;
                        ++t.curves;
                        _assertNeverSkips(c, true, 4 * (a + g + k + d) % 60, t);
                        _assertNeverSkips(c, false, 1 + 7 * (a + g + k + d) % 60, t);
                    }
                }
            }
        }
        assertGt(t.skipped, 100, "the grid has budgets the stop-short check skips");
        assertGt(t.reached, 100, "the grid has budgets reaching their wall");
    }

    function _assertNeverSkips(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 away, Tally memory t)
        internal
        view
    {
        uint256 b = _wall(c, isToken0Out, away, _onePercent());
        (uint256 netIn, bool inRange) = shorts.inputToPrice(c, isToken0Out, b);
        if (!inRange || netIn < 2) return;
        uint256[8] memory budgets = [
            netIn / 2,
            netIn - netIn / 1000,
            netIn - netIn / 1e7 - 1,
            netIn - 1,
            netIn,
            netIn + 1,
            netIn + netIn / 1000,
            2 * netIn
        ];
        for (uint256 i; i < budgets.length; ++i) {
            if (shorts.stopsShort(c, isToken0Out, budgets[i], b)) {
                ++t.skipped;
                assertLt(budgets[i], netIn, "a skipped plan never drops a reachable candidate");
            } else if (budgets[i] >= netIn) {
                ++t.reached;
            }
        }
    }

    function test_endsPast_onTheExtremeCurveGrid_booksOnlyFundedWallsOnTheResidualsOwnSolve() public view {
        uint256[5] memory skews = [uint256(100), 2000, 10_000, 50_000, 1_000_000];
        Tally memory t;
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                for (uint256 k; k < skews.length; ++k) {
                    for (uint256 d; d < 4; ++d) {
                        (CryptoSwapMath.CurveState memory c, bool ok) = _curve(_shape(a, g, skews[k], d));
                        if (!ok) continue;
                        ++t.curves;
                        _assertBooksOnlyFunded(c, true, 3 * (a + g + k + d) % 50, t);
                        _assertBooksOnlyFunded(c, false, 1 + 5 * (a + g + k + d) % 50, t);
                    }
                }
            }
        }
        assertGt(t.booked, 100, "the grid books whole books past their last wall");
    }

    function _assertBooksOnlyFunded(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 away, Tally memory t)
        internal
        view
    {
        uint256 b = _wall(c, isToken0Out, away, _onePercent());
        (uint256 netIn, bool inRange) = book.inputToPrice(c, isToken0Out, b);
        if (!inRange || netIn < 2) return;
        (uint256 snapIn, bool snapOk) = book.canonicalInputToPrice(c, isToken0Out, b);
        uint256[6] memory budgets =
            [netIn - netIn / 1000, netIn, netIn + netIn / 1e7, netIn + netIn / 1000, 2 * netIn, 3 * netIn];
        for (uint256 i; i < budgets.length; ++i) {
            uint256 y = book.endsPast(c, isToken0Out, budgets[i], b);
            if (y == 0) continue;
            ++t.booked;
            assertGe(budgets[i], netIn, "a whole book booked past a wall funds the wall's positioning");
            if (snapOk) assertGe(budgets[i], snapIn, "and the wall's canonical positioning");
            _assertHandsItsSolve(c, isToken0Out, budgets[i], y);
        }
    }

    function _assertHandsItsSolve(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 net, uint256 y)
        internal
        view
    {
        (uint256 yCold, bool okY) = book.tryGetY(c.ann, c.gamma, _valueIn(c, isToken0Out, net), c.d);
        assertTrue(okY, "the residual's own solve prices the booked end");
        assertEq(y, yCold, "the shortcut hands over the residual's own solve");
        _assertPricesTheResidual(c, isToken0Out ? 1 : 0, net, y);
    }

    function _valueIn(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 net)
        internal
        pure
        returns (uint256 x_)
    {
        x_ = isToken0Out
            ? ((c.reserve1 + net) * c.precision1).fullMulDiv(c.priceScale, WAD)
            : (c.reserve0 + net) * c.precision0;
    }

    function _assertPricesTheResidual(CryptoSwapMath.CurveState memory c, uint256 inCoin, uint256 net, uint256 y)
        internal
        view
    {
        (uint256 dyOn, bool okOn) = book.tryGetDyOn(c, inCoin, 1 - inCoin, net, c.d);
        (uint256 dyAt, bool okAt) = book.tryDyAtY(c, inCoin, 1 - inCoin, net, y);
        assertEq(okAt, okOn, "the handed solve prices the residual exactly when its own does");
        assertEq(dyAt, dyOn, "the handed solve pays the residual's own output");
    }

    function test_boundaryMargin_onSixEightAndEighteenDecimals_oneTickClearsTwiceTheLandingError() public view {
        uint256[3] memory skews = [uint256(2000), 10_000, 50_000];
        Tally memory t;
        t.minRatio = type(uint256).max;
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                for (uint256 k; k < skews.length; ++k) {
                    for (uint256 d; d < 4; ++d) {
                        (CryptoSwapMath.CurveState memory c, bool ok) = _curve(_shape(a, g, skews[k], d));
                        if (!ok) continue;
                        ++t.curves;
                        uint256 i = a + g + k + d;
                        _assertMargin(c, i % 2 == 0, _onePercent(), 7 * i % 61, t);
                        _assertMargin(c, i % 2 == 1, _finest(), 397 * i % 4001, t);
                    }
                }
            }
        }
        assertGt(t.measured, 80, "the grid measures most of its curves");
        assertGt(t.minRatio, 2, "the smallest tick gap clears twice the largest landing error");
    }

    function _assertMargin(
        CryptoSwapMath.CurveState memory c,
        bool isToken0Out,
        TickGrid grid,
        uint256 away,
        Tally memory t
    ) internal view {
        int24 st = TickMath._calcTickAtPrice(_spot(c), TickMath.Rounding.Down, grid);
        int24 tick = isToken0Out ? st - int24(int256(away)) : st + 1 + int24(int256(away));
        uint256 bK = TickMath._calcPriceAtTick(tick, grid);
        uint256 bNext = TickMath._calcPriceAtTick(isToken0Out ? tick - 1 : tick + 1, grid);
        (Probe memory p, bool measured) = _probe(c, isToken0Out, bK, bNext);
        if (!measured) return;
        ++t.measured;
        assertGe(p.canonNext, p.canonK, "deciding inputs rise along the walk: canonical to canonical");
        assertGe(p.canonNext, p.coldK, "deciding inputs rise along the walk: the cold first count to the next");
        assertGe(p.coldNext, p.canonK, "deciding inputs rise along the walk: an interior count to the cold last");
        assertGe(p.coldNext, p.coldK, "deciding inputs rise along the walk: cold to cold");
        uint256 gap = p.canonNext - p.canonK;
        uint256 err = p.canonK > p.coldK ? p.canonK - p.coldK : p.coldK - p.canonK;
        assertGt(gap, 2 * err, "one tick of curve input clears twice the landing error");
        uint256 ratio = err == 0 ? type(uint256).max : gap / err;
        if (ratio < t.minRatio) t.minRatio = ratio;
        if (p.canonK > 0 && margin.stopsShort(c, isToken0Out, p.canonK - 1, bK)) {
            assertLt(p.canonK - 1, p.coldK, "stop-short stays sound against the cold positioning");
        }
        if (margin.stopsShort(c, isToken0Out, p.coldK - 1, bK)) {
            assertLt(p.coldK - 1, p.canonK, "stop-short stays sound against the canonical point");
        }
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
        (p_.coldK, okA) = margin.cold(c, isToken0Out, bK);
        (p_.coldNext, okB) = margin.cold(c, isToken0Out, bNext);
        (p_.canonK, okC) = margin.canonical(c, isToken0Out, bK);
        (p_.canonNext, okD) = margin.canonical(c, isToken0Out, bNext);
        ok_ = okA && okB && okC && okD && p_.coldK != 0;
    }
}
