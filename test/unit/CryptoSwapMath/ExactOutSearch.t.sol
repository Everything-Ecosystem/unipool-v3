// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import {
    A_MULTIPLIER,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { DefaultPairConfig, logUniform, randomCurve } from "../../utils/PairCreationConfig.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract ExactOutSearchHarness {
    function tryGetDx(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dy, uint256 dxMin)
        external
        pure
        returns (uint256 dx_, bool ok_)
    {
        (dx_, ok_) = CryptoSwapMath.tryGetDx(st, i, j, dy, dxMin);
    }

    function tryGetDy(CryptoSwapMath.CurveState memory st, uint256 i, uint256 j, uint256 dx)
        external
        pure
        returns (uint256 dy_, bool ok_)
    {
        (dy_, ok_) = CryptoSwapMath.tryGetDy(st, i, j, dx);
    }

    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._trySolveReserveD(st);
    }
}

contract CryptoSwapMathExactOutSearchTest is Test {
    uint256 internal constant CURVES = 10;
    uint256 internal constant SIDE_VALUE = 1e22 + 7919;
    uint256 internal constant SMALL_SIDE_VALUE = 1e18 + 197_291;
    uint256 internal constant Y_SOLVE_RESOLUTION = 1e12;
    uint256 internal constant SEARCH_GAS_CAP = 30_000_000;

    ExactOutSearchHarness internal h;

    struct Tally {
        uint256 targets;
        uint256 mostGas;
    }

    function setUp() public {
        placePinnedLibraries();
        h = new ExactOutSearchHarness();
    }

    function _curve(uint256 k) internal pure returns (uint256 ann_, uint256 gamma_) {
        k %= CURVES;
        if (k == 0) return (MIN_A, MIN_GAMMA);
        if (k == 1) return (MAX_A, MIN_GAMMA);
        if (k == 2) return (MIN_A, MAX_GAMMA);
        if (k == 3) return (10 * 4 * A_MULTIPLIER, 1e15);
        if (k == 4) return (DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        if (k == 5) return (1000 * 4 * A_MULTIPLIER, MAX_GAMMA_SMALL);
        if (k == 6) return (1000 * 4 * A_MULTIPLIER, MAX_GAMMA_SMALL + 1);
        if (k == 7) return (1000 * 4 * A_MULTIPLIER, 1e17);
        if (k == 8) return (MAX_A, 1e17);
        return (MAX_A, MAX_GAMMA);
    }

    function _decimals(uint256 k) internal pure returns (uint8 decimals0_, uint8 decimals1_) {
        uint8[2][5] memory pairs = [[uint8(6), 18], [uint8(18), 18], [uint8(18), 6], [uint8(6), 6], [uint8(8), 18]];
        (decimals0_, decimals1_) = (pairs[k % 5][0], pairs[k % 5][1]);
    }

    function _lowScale(uint256 k) internal pure returns (uint256 priceScale_) {
        uint256[4] memory scales = [PairConstants.MIN_PRICE_SCALE, 1e5, 1e6, 1e7];
        priceScale_ = scales[k % 4];
    }

    function _state(
        uint256 ann,
        uint256 gamma,
        uint256 priceScale,
        uint8 decimals0,
        uint8 decimals1,
        uint256 value0,
        uint256 value1
    ) internal view returns (CryptoSwapMath.CurveState memory st_, bool solved_) {
        st_.ann = ann;
        st_.gamma = gamma;
        st_.priceScale = priceScale;
        st_.precision0 = 10 ** (18 - decimals0);
        st_.precision1 = 10 ** (18 - decimals1);
        st_.reserve0 = value0 / st_.precision0;
        st_.reserve1 = value1 * WAD / (priceScale * st_.precision1);
        (st_.d, solved_) = h.trySolveReserveD(st_);
    }

    function _reaches(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dx, uint256 dy)
        internal
        view
        returns (bool reaches_)
    {
        (uint256 got, bool priced) = h.tryGetDy(st, i, 1 - i, dx);
        reaches_ = priced && got >= dy;
    }

    function _search(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dy, uint256 dxMin, string memory what)
        internal
        view
        returns (uint256 dx_, bool ok_)
    {
        try h.tryGetDx{ gas: SEARCH_GAS_CAP }(st, i, 1 - i, dy, dxMin) returns (uint256 dx, bool ok) {
            (dx_, ok_) = (dx, ok);
        } catch {
            assertTrue(false, string.concat(what, ": the search ends within its gas budget, as a value"));
        }
    }

    function _assertSmallestReaching(
        CryptoSwapMath.CurveState memory st,
        uint256 i,
        uint256 dy,
        uint256 reachingDx,
        string memory what
    ) internal view returns (uint256 dx_) {
        bool ok;
        (dx_, ok) = _search(st, i, dy, 0, what);
        assertTrue(ok, string.concat(what, ": the exact-out search answers a target the exact-in leg reaches"));
        assertTrue(_reaches(st, i, dx_, dy), string.concat(what, ": the answer delivers the target"));
        if (dx_ > 0) {
            assertFalse(_reaches(st, i, dx_ - 1, dy), string.concat(what, ": one raw unit less falls short"));
        }
        uint256 band = ((i == 0 ? st.reserve0 : st.reserve1) + reachingDx) / Y_SOLVE_RESOLUTION;
        assertLe(dx_, reachingDx + band, string.concat(what, ": never above an input known to reach, past the noise"));
    }

    function _sizedTarget(
        CryptoSwapMath.CurveState memory st,
        uint256 i,
        uint256 size,
        string memory what,
        Tally memory t
    ) internal view {
        (uint256 dy, bool priced) = h.tryGetDy(st, i, 1 - i, size);
        if (!priced || dy == 0) return;
        uint256 gasBefore = gasleft();
        _assertSmallestReaching(st, i, dy, size, what);
        uint256 spent = gasBefore - gasleft();
        if (spent > t.mostGas) t.mostGas = spent;
        ++t.targets;
        if (_reaches(st, i, 2 * size, dy + 1)) {
            _assertSmallestReaching(st, i, dy + 1, 2 * size, string.concat(what, ", one unit more"));
            ++t.targets;
        }
    }

    function _lowScaleCurve(CryptoSwapMath.CurveState memory st, string memory what, Tally memory t) internal view {
        for (uint256 i; i < 2; ++i) {
            uint256 reserveIn = i == 0 ? st.reserve0 : st.reserve1;
            uint256[5] memory sizes =
                [reserveIn / 1e12 + 3, reserveIn / 1e9 + 7, reserveIn / 1e6 + 77, reserveIn / 1e3 + 777, reserveIn / 7];
            for (uint256 k; k < sizes.length; ++k) {
                _sizedTarget(
                    st, i, sizes[k], string.concat(what, ", coin in ", vm.toString(i), ", size ", vm.toString(k)), t
                );
            }
        }
    }

    function _lowScaleTargets(uint256 scaleIndex, uint256 decimalsIndex, Tally memory t) internal view {
        (uint8 decimals0, uint8 decimals1) = _decimals(decimalsIndex);
        uint256 priceScale = _lowScale(scaleIndex);
        for (uint256 c; c < CURVES; ++c) {
            (uint256 ann, uint256 gamma) = _curve(c);
            (CryptoSwapMath.CurveState memory st, bool solved) =
                _state(ann, gamma, priceScale, decimals0, decimals1, SIDE_VALUE, 3 * SIDE_VALUE + 104_729);
            assertTrue(solved, "the fixture state solves");
            string memory what = string.concat(
                "scale ", vm.toString(priceScale), ", decimals ", vm.toString(decimalsIndex), ", curve ", vm.toString(c)
            );
            _lowScaleCurve(st, what, t);
        }
    }

    function test_tryGetDx_answersEveryTargetTheExactInLegReaches_minPriceScale_everyCurveAndDecimals() public {
        Tally memory t;
        for (uint256 dec; dec < 5; ++dec) {
            _lowScaleTargets(0, dec, t);
        }
        emit log_named_uint("targets", t.targets);
        emit log_named_uint("most gas for one search", t.mostGas);
        assertGt(t.targets, 400, "every curve, decimals and direction checked");
    }

    function test_tryGetDx_answersEveryTargetTheExactInLegReaches_lowPriceScales_everyCurveAndDecimals() public {
        Tally memory t;
        for (uint256 s = 1; s < 4; ++s) {
            for (uint256 dec; dec < 5; ++dec) {
                _lowScaleTargets(s, dec, t);
            }
        }
        emit log_named_uint("targets", t.targets);
        emit log_named_uint("most gas for one search", t.mostGas);
        assertGt(t.targets, 1200, "every scale, curve, decimals and direction checked");
    }

    function _dustTargets(uint256 dec, uint256 c) internal view {
        (uint8 decimals0, uint8 decimals1) = _decimals(dec);
        (uint256 ann, uint256 gamma) = _curve(c);
        (CryptoSwapMath.CurveState memory st,) = _state(
            ann, gamma, PairConstants.MIN_PRICE_SCALE, decimals0, decimals1, SIDE_VALUE, SIDE_VALUE + 15_485_863
        );
        for (uint256 i; i < 2; ++i) {
            uint256 reachingDx = (i == 0 ? st.reserve0 : st.reserve1) / 1e6 + 1;
            for (uint256 dy = 1; dy < 4; ++dy) {
                if (!_reaches(st, i, reachingDx, dy)) continue;
                string memory what = string.concat(
                    "dust ", vm.toString(dy), ", decimals ", vm.toString(dec), ", curve ", vm.toString(c)
                );
                _assertSmallestReaching(st, i, dy, reachingDx, string.concat(what, ", coin in ", vm.toString(i)));
            }
        }
    }

    function test_tryGetDx_answersTheDustTargets_minPriceScale_bothDirections_everyCurve() public view {
        for (uint256 dec; dec < 5; ++dec) {
            for (uint256 c; c < CURVES; ++c) {
                _dustTargets(dec, c);
            }
        }
    }

    function _smallPoolTargets(uint256 priceScale, uint8 decimals0, uint8 decimals1, uint256 c) internal view {
        (uint256 ann, uint256 gamma) = _curve(c);
        (CryptoSwapMath.CurveState memory st, bool solved) =
            _state(ann, gamma, priceScale, decimals0, decimals1, SMALL_SIDE_VALUE, SMALL_SIDE_VALUE + 104_729);
        if (!solved) return;
        string memory what = string.concat("small pool, scale ", vm.toString(priceScale), ", curve ", vm.toString(c));
        for (uint256 i; i < 2; ++i) {
            for (uint256 reachingDx = 1; reachingDx < 9; ++reachingDx) {
                (uint256 dy, bool priced) = h.tryGetDy(st, i, 1 - i, reachingDx);
                if (!priced || dy == 0) continue;
                _assertSmallestReaching(
                    st,
                    i,
                    dy,
                    reachingDx,
                    string.concat(what, ", coin in ", vm.toString(i), ", input ", vm.toString(reachingDx))
                );
            }
        }
    }

    function test_tryGetDx_answersTargetsUnderTheSeedSolvesResolution_smallPool_everyCurve() public view {
        uint256[3] memory scales = [PairConstants.MIN_PRICE_SCALE, 2_902_836_832_496, WAD];
        for (uint256 s; s < scales.length; ++s) {
            for (uint256 c; c < CURVES; ++c) {
                _smallPoolTargets(scales[s], 18, 18, c);
                _smallPoolTargets(scales[s], 6, 18, c);
            }
        }
    }

    function test_tryGetDx_answersAtOrAboveTheCallersFloor_minPriceScale_everyCurve() public view {
        for (uint256 c; c < CURVES; ++c) {
            (uint256 ann, uint256 gamma) = _curve(c);
            (CryptoSwapMath.CurveState memory st,) =
                _state(ann, gamma, PairConstants.MIN_PRICE_SCALE, 6, 18, SIDE_VALUE, 2 * SIDE_VALUE + 7);
            uint256 sized = st.reserve1 / 1e5 + 12_345;
            (uint256 dy,) = h.tryGetDy(st, 1, 0, sized);
            (uint256 smallest, bool ok) = _search(st, 1, dy, 0, "unfloored");
            assertTrue(ok, "the target is answered");
            (uint256 floored, bool okFloored) = _search(st, 1, dy, smallest / 2 + 1, "floored under");
            assertTrue(okFloored, "a floor under the answer answers too");
            assertEq(floored, smallest, "a floor under the answer leaves it unchanged");
            (uint256 raised, bool okRaised) = _search(st, 1, dy, smallest + 1_000_003, "floored above");
            assertTrue(okRaised, "a floor above the answer answers");
            assertEq(raised, smallest + 1_000_003, "a floor above the answer is the answer");
        }
    }

    function _reachEdge(CryptoSwapMath.CurveState memory st, uint256 i) internal view returns (uint256 edge_) {
        uint256 lo = (i == 0 ? st.reserve0 : st.reserve1) / 1000 + 1;
        (, bool pricedFrom) = h.tryGetDy(st, i, 1 - i, lo);
        assertTrue(pricedFrom, "the gallop to the reach starts from a priced input");
        uint256 hi = 2 * lo;
        while (true) {
            (, bool priced) = h.tryGetDy(st, i, 1 - i, hi);
            if (!priced) break;
            lo = hi;
            hi *= 2;
        }
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (, bool priced) = h.tryGetDy(st, i, 1 - i, mid);
            if (priced) lo = mid;
            else hi = mid;
        }
        edge_ = lo;
    }

    function _atTheReach(CryptoSwapMath.CurveState memory st, uint256 i, string memory what) internal {
        uint256 edge = _reachEdge(st, i);
        (uint256 most,) = h.tryGetDy(st, i, 1 - i, edge);
        uint256 gasBefore = gasleft();
        try h.tryGetDx{ gas: SEARCH_GAS_CAP }(st, i, 1 - i, most + most / Y_SOLVE_RESOLUTION + 1, 0) returns (
            uint256 dx, bool ok
        ) {
            emit log_named_uint("refusal gas", gasBefore - gasleft());
            assertFalse(ok, string.concat(what, ": past the reach is refused"));
            assertEq(dx, 0, string.concat(what, ": a refusal names no input"));
        } catch {
            fail(string.concat(what, ": a target past the reach is refused as a value, never a revert"));
        }
        _assertSmallestReaching(st, i, most - most / Y_SOLVE_RESOLUTION, edge, string.concat(what, ": under the reach"));
        for (uint256 under; under < 3 && under < most; ++under) {
            _assertNeverShort(
                st, i, most - under, string.concat(what, ": the reach less ", vm.toString(under), " units")
            );
        }
    }

    function _assertNeverShort(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dy, string memory what)
        internal
        view
    {
        (uint256 dx, bool ok) = _search(st, i, dy, 0, what);
        if (!ok) return;
        assertTrue(_reaches(st, i, dx, dy), string.concat(what, ": an answer delivers the target"));
        if (dx > 0) assertFalse(_reaches(st, i, dx - 1, dy), string.concat(what, ": one raw unit less falls short"));
    }

    function _reachCases(uint256 priceScale, uint8 decimals0, uint8 decimals1) internal {
        for (uint256 c; c < CURVES; ++c) {
            (uint256 ann, uint256 gamma) = _curve(c);
            (CryptoSwapMath.CurveState memory st, bool solved) =
                _state(ann, gamma, priceScale, decimals0, decimals1, SIDE_VALUE, SIDE_VALUE + 31_337);
            assertTrue(solved, "the fixture state solves");
            string memory what = string.concat(
                "scale ",
                vm.toString(priceScale),
                ", decimals ",
                vm.toString(uint256(decimals0)),
                ", curve ",
                vm.toString(c)
            );
            _atTheReach(st, 0, string.concat(what, ", coin in 0"));
            _atTheReach(st, 1, string.concat(what, ", coin in 1"));
        }
    }

    function test_tryGetDx_refusesAnOutputPastTheCurvesReach_asAValue_answersTheReach_everyCurveAndScale() public {
        uint256[6] memory scales = [PairConstants.MIN_PRICE_SCALE, 1e5, 1e6, 1e7, 1e12, WAD];
        for (uint256 s; s < scales.length; ++s) {
            _reachCases(scales[s], 6, 18);
            _reachCases(scales[s], 18, 18);
        }
    }

    function test_tryGetDx_answersTheReachAfterAProbePastTheLiquidityLimit_18Decimals_fourCurves_everyScale()
        public
        view
    {
        uint256[6] memory scales = [PairConstants.MIN_PRICE_SCALE, 1e5, 1e6, 1e7, 1e12, WAD];
        uint256[4] memory curves = [uint256(0), 1, 4, 9];
        for (uint256 s; s < scales.length; ++s) {
            for (uint256 c; c < curves.length; ++c) {
                (uint256 ann, uint256 gamma) = _curve(curves[c]);
                (CryptoSwapMath.CurveState memory st,) =
                    _state(ann, gamma, scales[s], 18, 18, SIDE_VALUE, SIDE_VALUE + 31_337);
                uint256 edge = _reachEdge(st, 0);
                (uint256 most,) = h.tryGetDy(st, 0, 1, edge);
                string memory what = string.concat(
                    "scale ", vm.toString(scales[s]), ", curve ", vm.toString(curves[c]), ", the reach less "
                );
                for (uint256 under; under < 3; ++under) {
                    _assertSmallestReaching(st, 0, most - under, edge, string.concat(what, vm.toString(under)));
                }
            }
        }
    }

    function test_tryGetDx_answersATargetItsSeedSolveLandsUnder_smallPool() public view {
        CryptoSwapMath.CurveState memory st = CryptoSwapMath.CurveState({
            ann: 4000,
            gamma: 83_192_456_158,
            priceScale: 2_902_836_832_496,
            d: 0,
            precision0: 1,
            precision1: 1,
            reserve0: 1_000_000_000_000_197_291,
            reserve1: 344_490_599_266_769_243_530_007
        });
        (st.d,) = h.trySolveReserveD(st);
        (uint256 dy,) = h.tryGetDy(st, 0, 1, 1);
        assertEq(dy, 344_490, "one raw unit of token0 buys this much token1");
        _assertSmallestReaching(st, 0, dy, 1, "the seed's solve lands under the IN balance");
        for (uint256 reachingDx = 2; reachingDx < 17; ++reachingDx) {
            (dy,) = h.tryGetDy(st, 0, 1, reachingDx);
            _assertSmallestReaching(st, 0, dy, reachingDx, string.concat("small pool, input ", vm.toString(reachingDx)));
        }
    }

    function testFuzz_tryGetDx_isTheSmallestInputReachingAnyReachableTarget(
        uint256 curveSeed,
        uint256 scaleSeed,
        uint256 valueSeed,
        uint256 skewSeed,
        uint256 sizeSeed,
        uint256 decimalsSeed,
        bool token1In
    ) public view {
        (uint256 ann, uint256 gamma) = randomCurve(curveSeed);
        (uint8 decimals0, uint8 decimals1) = _decimals(decimalsSeed);
        uint256 priceScale = logUniform(scaleSeed, PairConstants.MIN_PRICE_SCALE, 1e24);
        uint256 value0 = logUniform(valueSeed, 1e18, 1e31);
        uint256 value1 = value0 * logUniform(skewSeed, 1, 1000) / logUniform(skewSeed >> 128, 1, 1000);
        (CryptoSwapMath.CurveState memory st, bool solved) =
            _state(ann, gamma, priceScale, decimals0, decimals1, value0, value1);
        vm.assume(solved && st.reserve0 > 0 && st.reserve1 > 0);
        uint256 i = token1In ? 1 : 0;
        uint256 reachingDx = logUniform(sizeSeed, 1, 2 * (token1In ? st.reserve1 : st.reserve0) + 1);
        (uint256 dy, bool priced) = h.tryGetDy(st, i, 1 - i, reachingDx);
        vm.assume(priced && dy > 0);
        _assertSmallestReaching(st, i, dy, reachingDx, "fuzzed target");
    }
}
