// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    A_MULTIPLIER,
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_D,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairEffectiveState as EffState } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../../src/libraries/UniPoolPairSweepPlan.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract WholeBookShortcutHarness {
    function endsPast(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 net, uint256 b)
        external
        pure
        returns (uint256)
    {
        return SweepPlan._endsPastForTest(c, isToken0Out, net, b);
    }

    function inputToPrice(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 b)
        external
        pure
        returns (uint256, bool)
    {
        return SweepPlan._curveInputToPriceForTest(c, isToken0Out, b);
    }

    function canonicalInputToPrice(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 b)
        external
        pure
        returns (uint256, bool)
    {
        return SweepPlan._canonicalInputToPriceForTest(c, isToken0Out, b);
    }

    function tryGetDyOn(CryptoSwapMath.CurveState memory c, uint256 i, uint256 j, uint256 dx, uint256 d)
        external
        pure
        returns (uint256, bool)
    {
        return CryptoSwapMath.tryGetDyOn(c, i, j, dx, d);
    }

    function tryDyAtY(CryptoSwapMath.CurveState memory c, uint256 i, uint256 j, uint256 dx, uint256 y)
        external
        pure
        returns (uint256, bool)
    {
        return CryptoSwapMath._tryDyAtY(c, i, j, dx, y);
    }

    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256, bool) {
        return CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }
}

contract SweepWholeBookShortcutTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant PRESETS = 10;
    uint256 internal constant WINDOW_STEPS = 32;
    uint256 internal constant FOURTH_ROOT_OF_TWO_WAD = 1_189_207_115_002_721_066;

    WholeBookShortcutHarness internal h;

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
        h = new WholeBookShortcutHarness();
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
            bound(seed.skewBps, 2000, 50_000),
            bound(seed.priceScale, 1e15, 1e21),
            seed.sixDecimals0 ? 1e12 : 1,
            seed.sixDecimals1 ? 1e12 : 1
        );
    }

    function _defaultCurve() internal pure returns (CryptoSwapMath.CurveState memory c) {
        (c,) = _curve(100 * 4 * 10_000, 1e16, 2_000_000e18, 10_000, 2e18, 1, 1);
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

    function _valueIn(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 net)
        internal
        pure
        returns (uint256 x_)
    {
        x_ = isToken0Out
            ? ((c.reserve1 + net) * c.precision1).fullMulDiv(c.priceScale, WAD)
            : (c.reserve0 + net) * c.precision0;
    }

    function testFuzz_endsPast_neverBooksAWallItsPositioningMisses(
        CurveSeed memory seed,
        bool isToken0Out,
        uint256 ticksAway,
        uint256 budgetSeed
    ) public view {
        (CryptoSwapMath.CurveState memory c, bool ok) = _fuzzedCurve(seed);
        vm.assume(ok);
        _assertBooksOnlyFundedWalls(
            c, isToken0Out, _wall(c, isToken0Out, bound(ticksAway, isToken0Out ? 0 : 1, 80)), budgetSeed
        );
    }

    function _assertBooksOnlyFundedWalls(
        CryptoSwapMath.CurveState memory c,
        bool isToken0Out,
        uint256 b,
        uint256 budgetSeed
    ) internal view {
        (uint256 netIn, bool inRange) = h.inputToPrice(c, isToken0Out, b);
        vm.assume(inRange);
        uint256 budget = _budgetAround(netIn, budgetSeed);
        if (h.endsPast(c, isToken0Out, budget, b) == 0) return;
        assertGe(budget, netIn, "a whole book booked past a wall funds the wall's positioning");
        (uint256 snapIn, bool snapOk) = h.canonicalInputToPrice(c, isToken0Out, b);
        if (snapOk) assertGe(budget, snapIn, "and the wall's canonical positioning");
    }

    function _budgetAround(uint256 netIn, uint256 budgetSeed) internal pure returns (uint256 budget_) {
        uint256 mode = budgetSeed % 4;
        uint256 near = bound(budgetSeed >> 2, 0, (mode == 3 ? netIn / 1e7 : netIn / 1000) + 1);
        if (mode == 0) budget_ = bound(budgetSeed >> 2, 0, 3 * netIn + 1);
        else if (mode == 1) budget_ = netIn + near;
        else budget_ = netIn > near ? netIn - near : 0;
    }

    function testFuzz_endsPast_handsTheResidualItsOwnSolve(
        CurveSeed memory seed,
        bool isToken0Out,
        uint256 ticksAway,
        uint256 budgetSeed
    ) public view {
        (CryptoSwapMath.CurveState memory c, bool ok) = _fuzzedCurve(seed);
        vm.assume(ok);
        _assertHandsTheResidualItsSolve(
            c, isToken0Out, _wall(c, isToken0Out, bound(ticksAway, isToken0Out ? 0 : 1, 80)), budgetSeed
        );
    }

    function _assertHandsTheResidualItsSolve(
        CryptoSwapMath.CurveState memory c,
        bool isToken0Out,
        uint256 b,
        uint256 budgetSeed
    ) internal view {
        (uint256 netIn, bool inRange) = h.inputToPrice(c, isToken0Out, b);
        vm.assume(inRange && netIn != 0);
        uint256 budget = bound(budgetSeed, netIn, 4 * netIn);
        uint256 y = h.endsPast(c, isToken0Out, budget, b);
        vm.assume(y != 0);
        _assertPricesTheResidual(c, isToken0Out, budget, y);
    }

    function _assertPricesTheResidual(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 net, uint256 y)
        internal
        view
    {
        (uint256 inCoin, uint256 outCoin) = isToken0Out ? (uint256(1), uint256(0)) : (uint256(0), uint256(1));
        (uint256 dyOn, bool okOn) = h.tryGetDyOn(c, inCoin, outCoin, net, c.d);
        (uint256 dyAt, bool okAt) = h.tryDyAtY(c, inCoin, outCoin, net, y);
        assertEq(okAt, okOn, "the handed solve prices the residual exactly when its own does");
        assertEq(dyAt, dyOn, "the handed solve pays the residual's own output");
    }

    function testFuzz_tryDyAtY_paysWhatTryGetDyOnPays(CurveSeed memory seed, bool isToken0Out, uint256 dxSeed)
        public
        view
    {
        (CryptoSwapMath.CurveState memory c, bool ok) = _fuzzedCurve(seed);
        vm.assume(ok);
        _assertLegPaysWhatTryGetDyOnPays(c, isToken0Out, bound(dxSeed, 1, 3 * (isToken0Out ? c.reserve1 : c.reserve0)));
    }

    function _assertLegPaysWhatTryGetDyOnPays(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 dx)
        internal
        view
    {
        (uint256 y, bool okY) = h.tryGetY(c.ann, c.gamma, _valueIn(c, isToken0Out, dx), c.d);
        (uint256 inCoin, uint256 outCoin) = isToken0Out ? (uint256(1), uint256(0)) : (uint256(0), uint256(1));
        (uint256 dyOn, bool okOn) = h.tryGetDyOn(c, inCoin, outCoin, dx, c.d);
        if (!okY) {
            assertFalse(okOn, "a refused solve refuses the leg");
            return;
        }
        (uint256 dyAt, bool okAt) = h.tryDyAtY(c, inCoin, outCoin, dx, y);
        assertEq(okAt, okOn, "the leg is priced on the solve exactly when tryGetDyOn prices it");
        assertEq(dyAt, dyOn, "the leg pays what tryGetDyOn pays");
    }

    function test_endsPast_aBudgetTwiceThePositioningEndsPastTheWall() public view {
        CryptoSwapMath.CurveState memory c = _defaultCurve();
        for (uint256 dir; dir < 2; ++dir) {
            bool isToken0Out = dir == 0;
            uint256 b = _wall(c, isToken0Out, 3);
            (uint256 netIn,) = h.inputToPrice(c, isToken0Out, b);
            assertGt(h.endsPast(c, isToken0Out, 2 * netIn, b), 0, "twice the positioning input ends past the wall");
            assertEq(h.endsPast(c, isToken0Out, netIn / 2, b), 0, "half of it stops short");
            assertEq(h.endsPast(c, isToken0Out, netIn, b), 0, "the positioning input itself ends on the wall");
        }
    }

    function test_endsPast_aBudgetPastTheBracketCeilingDefersWithoutReverting() public view {
        CryptoSwapMath.CurveState memory c = _defaultCurve();
        uint256 b = _wall(c, false, 3);
        assertEq(h.endsPast(c, false, type(uint128).max, b), 0, "past the bracket ceiling: no shortcut");
        assertEq(h.endsPast(c, true, type(uint128).max, _wall(c, true, 3)), 0, "in either direction");
    }

    function _preset(uint256 i) internal pure returns (uint256 ann_, uint256 gamma_) {
        if (i == 0) return (MIN_A, MIN_GAMMA);
        if (i == 1) return (MAX_A, MIN_GAMMA);
        if (i == 2) return (MIN_A, MAX_GAMMA);
        if (i == 3) return (10 * 4 * A_MULTIPLIER, 1e15);
        if (i == 4) return (DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        if (i == 5) return (1000 * 4 * A_MULTIPLIER, MAX_GAMMA_SMALL);
        if (i == 6) return (1000 * 4 * A_MULTIPLIER, MAX_GAMMA_SMALL + 1);
        if (i == 7) return (1000 * 4 * A_MULTIPLIER, 1e17);
        if (i == 8) return (MAX_A, 1e17);
        return (MAX_A, MAX_GAMMA);
    }

    function _windowBalances(uint256 gamma, uint256 d) internal pure returns (uint256[] memory x_) {
        uint256 lo = d / EffState.BRACKET_LO_DIV;
        uint256 hi = d * EffState.BRACKET_HI_MUL;
        uint256 limMul = CryptoSwapMath._limMul(gamma);
        uint256[5] memory edges = [lo, (1e36 / limMul).fullMulDiv(d, 2 * WAD), limMul.fullMulDiv(d, 2 * WAD), d, hi];
        x_ = new uint256[](3 * edges.length + WINDOW_STEPS + 1);
        uint256 n;
        for (uint256 e; e < edges.length; ++e) {
            for (uint256 k; k < 3; ++k) {
                uint256 x = edges[e] + k - 1;
                if (x >= lo && x <= hi) x_[n++] = x;
            }
        }
        uint256 step = lo;
        for (uint256 k; k <= WINDOW_STEPS; ++k) {
            x_[n++] = FixedPointMathLib.min(step, hi);
            step = step.fullMulDiv(FOURTH_ROOT_OF_TWO_WAD, WAD);
        }
        assembly ("memory-safe") {
            mstore(x_, n)
        }
    }

    function test_tryGetY_returnsOnEveryWholeBookBalanceOfEveryPresetAndScale() public view {
        uint256[5] memory ds = [MIN_D, 1e20, 1e24, 1e28, MAX_D];
        for (uint256 i; i < PRESETS; ++i) {
            (uint256 ann, uint256 gamma) = _preset(i);
            for (uint256 j; j < ds.length; ++j) {
                _assertSolvesTheWindow(ann, gamma, ds[j], string.concat("preset ", vm.toString(i)));
            }
        }
    }

    function _assertSolvesTheWindow(uint256 ann, uint256 gamma, uint256 d, string memory what) internal view {
        uint256[] memory xs = _windowBalances(gamma, d);
        for (uint256 k; k < xs.length; ++k) {
            try h.tryGetY(ann, gamma, xs[k], d) returns (uint256, bool) { }
            catch {
                assertTrue(
                    false, string.concat(what, ": get_y stalls inside the whole-book window, D ", vm.toString(d))
                );
            }
        }
    }

    function test_endsPast_refusesOnlyWhatMainsResidualRefusesAtTheSolverEdges() public view {
        uint256[3] memory skews = [uint256(2000), 10_000, 50_000];
        for (uint256 i; i < PRESETS; ++i) {
            (uint256 ann, uint256 gamma) = _preset(i);
            for (uint256 s; s < skews.length; ++s) {
                (CryptoSwapMath.CurveState memory c, bool ok) = _curve(ann, gamma, 2_000_000e18, skews[s], 2e18, 1, 1);
                if (!ok) continue;
                _assertWindowRefusesAsMain(c, true);
                _assertWindowRefusesAsMain(c, false);
            }
        }
    }

    function _assertWindowRefusesAsMain(CryptoSwapMath.CurveState memory c, bool isToken0Out) internal view {
        uint256[] memory xs = _windowBalances(c.gamma, c.d);
        uint256 b = _wall(c, isToken0Out, isToken0Out ? 0 : 1);
        for (uint256 k; k < xs.length; ++k) {
            (bool reachable, uint256 net) = _netReaching(c, isToken0Out, xs[k]);
            if (reachable) _assertRefusesOnlyAsMain(c, isToken0Out, net, b);
        }
    }

    function _netReaching(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 x)
        internal
        pure
        returns (bool ok_, uint256 net_)
    {
        uint256 raw = isToken0Out
            ? FixedPointMathLib.divUp(x.fullMulDivUp(WAD, c.priceScale), c.precision1)
            : FixedPointMathLib.divUp(x, c.precision0);
        uint256 reserveIn = isToken0Out ? c.reserve1 : c.reserve0;
        if (raw > reserveIn) (ok_, net_) = (true, raw - reserveIn);
    }

    function testFuzz_endsPast_refusesOnlyWhatMainsResidualRefuses(
        CurveSeed memory seed,
        bool isToken0Out,
        uint256 budgetSeed,
        uint256 ticksAway
    ) public view {
        (CryptoSwapMath.CurveState memory c, bool ok) = _fuzzedCurve(seed);
        vm.assume(ok);
        _assertRefusesOnlyAsMain(
            c,
            isToken0Out,
            bound(budgetSeed, 0, 16 * (isToken0Out ? c.reserve1 : c.reserve0)),
            _wall(c, isToken0Out, bound(ticksAway, isToken0Out ? 0 : 1, 80))
        );
    }

    function _assertRefusesOnlyAsMain(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 net, uint256 b)
        internal
        view
    {
        uint256 y = _endsPastOrFail(c, isToken0Out, net, b);
        (uint256 yCold, bool okY) = h.tryGetY(c.ann, c.gamma, _valueIn(c, isToken0Out, net), c.d);
        (, bool okOn) = h.tryGetDyOn(c, isToken0Out ? 1 : 0, isToken0Out ? 0 : 1, net, c.d);
        if (okOn) assertTrue(okY, "the shortcut's solve refuses only a residual main's own solve refuses");
        if (y == 0) return;
        assertEq(y, yCold, "the shortcut hands over the residual's own solve");
        _assertPricesTheResidual(c, isToken0Out, net, y);
    }

    function _endsPastOrFail(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 net, uint256 b)
        internal
        view
        returns (uint256 y_)
    {
        try h.endsPast(c, isToken0Out, net, b) returns (uint256 y) {
            y_ = y;
        } catch {
            assertTrue(false, "the whole-book check never reverts");
        }
    }
}
