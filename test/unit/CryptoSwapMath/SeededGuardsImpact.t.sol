// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test, console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    A_MULTIPLIER,
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MAX_ITER,
    MIN_A,
    MIN_D,
    MIN_GAMMA,
    SEEDED_MAX_ITER
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";

library NewtonYShadow {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant HALVE_GATE_MARGIN = 1e9;

    enum Variant {
        Unguarded,
        Halve,
        Reset
    }

    struct Run {
        uint256 y;
        bool ok;
        bool panicked;
        bool fellCold;
        bool unconverged;
        uint256 iters;
        uint256 warmIters;
        uint256 gateFires;
        uint256 fPrimeZeroFires;
    }

    struct Ctx {
        uint256 ann;
        uint256 gamma;
        uint256 x;
        uint256 d;
        uint256 k0i;
        uint256 limMul;
        uint256 convergenceLimit;
    }

    function solve(Variant v, uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 ySeed)
        internal
        pure
        returns (Run memory r_)
    {
        if (d < MIN_D || d > MAX_D) return r_;
        Ctx memory c = Ctx({
            ann: ann,
            gamma: gamma,
            x: x,
            d: d,
            k0i: (2 * WAD).fullMulDiv(x, d),
            limMul: 100 * WAD,
            convergenceLimit: FixedPointMathLib.max(FixedPointMathLib.max(x / 1e14, d / 1e14), 100)
        });
        if (gamma > MAX_GAMMA_SMALL) c.limMul = c.limMul * MAX_GAMMA_SMALL / gamma;
        if (c.k0i < 1e36 / c.limMul || c.k0i > c.limMul) return r_;
        if (ySeed != 0) {
            bool skipWarm = v == Variant.Reset && (c.k0i * 2).fullMulDiv(ySeed, c.d) > WAD + gamma / 2;
            if (!skipWarm) {
                if (_loop(v, c, ySeed, SEEDED_MAX_ITER, r_)) return r_;
                if (r_.panicked) return r_;
            }
            r_.fellCold = true;
            r_.warmIters = r_.iters;
        }
        if (!_loop(v, c, _coldSeed(c), MAX_ITER, r_)) r_.unconverged = !r_.panicked;
    }

    function _loop(Variant v, Ctx memory c, uint256 y, uint256 maxIter, Run memory r)
        private
        pure
        returns (bool done_)
    {
        for (uint256 j; j < maxIter; ++j) {
            uint256 yPrev = y;
            bool skipCheck;
            (y, skipCheck) = _step(v, c, y, r);
            ++r.iters;
            if (r.panicked) return false;
            if (skipCheck) continue;
            uint256 diff = y > yPrev ? y - yPrev : yPrev - y;
            if (diff < FixedPointMathLib.max(c.convergenceLimit, y / 1e14)) {
                uint256 frac = y * WAD / c.d;
                r.ok = !(frac < 1e36 / 2 / c.limMul || frac > c.limMul / 2);
                r.y = r.ok ? y : 0;
                return true;
            }
        }
        return false;
    }

    function _step(Variant v, Ctx memory c, uint256 y, Run memory r) private pure returns (uint256 yNext_, bool skip_) {
        uint256 k0 = (c.k0i * 2).fullMulDiv(y, c.d);
        if (v == Variant.Halve && k0 + HALVE_GATE_MARGIN > c.gamma + WAD) {
            ++r.gateFires;
            return (y / 2, true);
        }
        if (v == Variant.Reset && k0 > WAD + c.gamma / 2) {
            ++r.gateFires;
            return (_coldSeed(c), true);
        }
        (uint256 mul1, uint256 yfPrime, uint256 dyfPrime) = _derivative(c, y, k0);
        if (yfPrime < dyfPrime) return (y / 2, true);
        if (v != Variant.Unguarded && yfPrime < dyfPrime + y) {
            ++r.fPrimeZeroFires;
            return (v == Variant.Halve ? y / 2 : _coldSeed(c), true);
        }
        yfPrime -= dyfPrime;
        if (yfPrime / y == 0) {
            r.panicked = true;
            return (y, true);
        }
        yNext_ = _tail(c, y, k0, mul1, yfPrime);
    }

    function _derivative(Ctx memory c, uint256 y, uint256 k0)
        private
        pure
        returns (uint256 mul1_, uint256 yfPrime_, uint256 dyfPrime_)
    {
        uint256 g1k0 = c.gamma + WAD;
        g1k0 = g1k0 > k0 ? g1k0 - k0 + 1 : k0 - g1k0 + 1;
        mul1_ = WAD.fullMulDiv(c.d, c.gamma);
        mul1_ = mul1_.fullMulDiv(g1k0, c.gamma);
        mul1_ = mul1_.fullMulDiv(g1k0 * A_MULTIPLIER, c.ann);
        uint256 mul2 = WAD + (2 * WAD).fullMulDiv(k0, g1k0);
        yfPrime_ = WAD * y + (c.x + y) * mul2 + mul1_;
        dyfPrime_ = c.d * mul2;
    }

    function _coldSeed(Ctx memory c) private pure returns (uint256 y0_) {
        y0_ = c.d.fullMulDiv(c.d, c.x * 4);
    }

    function _tail(Ctx memory c, uint256 y, uint256 k0, uint256 mul1, uint256 yfPrime)
        private
        pure
        returns (uint256 yNext_)
    {
        uint256 fPrime = yfPrime / y;
        uint256 yMinus = mul1 / fPrime;
        uint256 yPlus = (yfPrime + WAD * c.d) / fPrime + yMinus.fullMulDiv(WAD, k0);
        yMinus += WAD * (c.x + y) / fPrime;
        yNext_ = yPlus < yMinus ? y / 2 : yPlus - yMinus;
    }
}

contract SeededGuardsImpactHarness {
    function coldY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y, bool ok) {
        return CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function seededY(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 seed)
        external
        pure
        returns (uint256 y, bool ok)
    {
        return CryptoSwapMath._tryGetYSeeded(ann, gamma, x, d, seed);
    }

    function dOf(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d, bool ok) {
        return CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function shadow(NewtonYShadow.Variant v, uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 seed)
        external
        pure
        returns (NewtonYShadow.Run memory r)
    {
        return NewtonYShadow.solve(v, ann, gamma, x, d, seed);
    }
}

contract CryptoSwapMathSeededGuardsImpactTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant WAD = 1e18;
    uint256 constant ANN = 100 * 4 * 10_000;
    uint256 constant GAMMA = 1e16;
    uint256 constant X_UNIT = 1e24;

    NewtonYShadow.Variant constant UNGUARDED = NewtonYShadow.Variant.Unguarded;
    NewtonYShadow.Variant constant HALVE = NewtonYShadow.Variant.Halve;
    NewtonYShadow.Variant constant RESET = NewtonYShadow.Variant.Reset;

    SeededGuardsImpactHarness internal h;

    function setUp() public {
        h = new SeededGuardsImpactHarness();
    }

    function _pole(uint256 gamma, uint256 x, uint256 d) internal pure returns (uint256) {
        return (WAD + gamma).fullMulDiv(d, 4 * x).fullMulDiv(d, WAD);
    }

    function _tol(uint256 x, uint256 d, uint256 y) internal pure returns (uint256) {
        return FixedPointMathLib.max(FixedPointMathLib.max(x, d) / 1e14, 100) + y / 1e14;
    }

    function _dOf(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) internal view returns (uint256 d) {
        bool ok;
        (d, ok) = h.dOf(ann, gamma, x0, x1);
        assertTrue(ok, "pool solvable");
    }

    function _cold(uint256 ann, uint256 gamma, uint256 x, uint256 d) internal view returns (uint256 y) {
        bool ok;
        (y, ok) = h.coldY(ann, gamma, x, d);
        assertTrue(ok, "cold reference solvable");
    }

    function _assertLibraryMatchesResetShadow(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 seed)
        internal
        view
        returns (NewtonYShadow.Run memory nw)
    {
        nw = h.shadow(RESET, ann, gamma, x, d, seed);
        (uint256 yLib, bool okLib) = h.seededY(ann, gamma, x, d, seed);
        assertEq(yLib, nw.y, "reset shadow y == library y");
        assertEq(okLib, nw.ok, "reset shadow ok == library ok");
    }

    function _assertWithinTolOfCold(uint256 y, uint256 yCold, uint256 x, uint256 d, string memory label) internal pure {
        uint256 diff = y > yCold ? y - yCold : yCold - y;
        assertLe(diff, _tol(x, d, yCold), label);
    }

    function _assertStraightCold(NewtonYShadow.Run memory nw, uint256 yCold, uint256 coldIters) internal pure {
        assertTrue(nw.fellCold, "seed pre-check skips the warm attempt");
        assertEq(nw.warmIters, 0, "no warm iteration spent");
        assertEq(nw.gateFires + nw.fPrimeZeroFires, 0, "no in-loop guard fired");
        assertEq(nw.iters, coldIters, "exactly the cold solve");
        assertEq(nw.y, yCold, "exactly the cold result");
    }

    function test_seededY_singularSeedSmallSide_goesStraightColdWhereHalvingCycled() public view {
        uint256 d = _dOf(ANN, GAMMA, 3 * X_UNIT, X_UNIT);
        uint256 x = X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = _pole(GAMMA, x, d);

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertTrue(old.ok && !old.fellCold, "unguarded accepts the singular seed");
        assertEq(old.iters, 1, "unguarded accepts it after a single step");
        assertGt(old.y, yCold * 116 / 100, "unguarded result is 16% above the root");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertTrue(hv.fellCold, "halving exhausts the warm budget");
        assertEq(hv.warmIters, SEEDED_MAX_ITER, "all 16 warm iterations spent");
        assertEq(hv.gateFires, 8, "halve / step alternate for the whole budget");
        assertEq(hv.iters, 29, "16 wasted + 13 cold iterations");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed), yCold, 13);
    }

    function test_seededY_singularSeedLargeSide_goesStraightCold() public view {
        uint256 d = _dOf(ANN, GAMMA, 3 * X_UNIT, X_UNIT);
        uint256 x = 3 * X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = _pole(GAMMA, x, d);

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertEq(old.iters, 1, "unguarded accepts after a single step");
        assertGt(old.y, yCold * 116 / 100, "unguarded result is 16% above the root");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertFalse(hv.fellCold, "halving converges warm here");
        assertEq(hv.iters, 14, "1 halving + 13 steps");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed), yCold, 12);
    }

    function test_seededY_singularSeedBalanced_goesStraightColdInOneStep() public view {
        uint256 d = _dOf(ANN, GAMMA, X_UNIT, X_UNIT);
        uint256 x = X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = _pole(GAMMA, x, d);

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertEq(old.iters, 1, "unguarded accepts after a single step");
        assertGt(old.y, yCold * 1009 / 1000, "unguarded result is 1% above the root");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertTrue(hv.fellCold, "halving exhausts the warm budget");
        assertEq(hv.gateFires, 8, "halve / step alternate for the whole budget");
        assertEq(hv.iters, 17, "16 wasted + 1 cold iteration");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed), yCold, 1);
    }

    function test_seededY_singularSeedTwentyToOne_goesStraightCold() public view {
        uint256 d = _dOf(ANN, GAMMA, 20 * X_UNIT, X_UNIT);
        uint256 x = X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = _pole(GAMMA, x, d);

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertEq(old.iters, 1, "unguarded accepts after a single step");
        assertGt(old.y, yCold * 143 / 100, "unguarded result is 43% above the root");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertFalse(hv.fellCold, "halving converges warm here");
        assertEq(hv.iters, 9, "1 halving + 8 steps");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed), yCold, 15);
    }

    function test_seededY_fPrimeZeroBandSeed_restartsFromTheColdSeedInTwoIterations() public view {
        uint256 d = 1e24;
        uint256 x = 500e21;
        uint256 seed = 494_895_765_191_800_523_401_615;
        uint256 yCold = _cold(ANN, GAMMA, x, d);

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertTrue(old.panicked, "unguarded divides by a zero derivative");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertTrue(hv.fellCold, "halving exhausts the warm budget");
        assertEq(hv.fPrimeZeroFires, 1, "the zero-derivative guard fires once");
        assertEq(hv.gateFires, 7, "then the K0 gate cycles");
        assertEq(hv.iters, 17, "16 wasted + 1 cold iteration");

        NewtonYShadow.Run memory nw = _assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed);
        assertFalse(nw.fellCold, "reset stays warm");
        assertEq(nw.fPrimeZeroFires, 1, "the zero-derivative guard fires once");
        assertEq(nw.gateFires, 0, "the K0 gate never fires");
        assertEq(nw.iters, 2, "restart + one step");
        assertEq(nw.y, yCold, "restart lands on the root");
    }

    function test_seededY_seedFarAboveRootLargeSide_goesStraightColdWhereHalvingConvergedWarm() public view {
        uint256 d = _dOf(ANN, GAMMA, 3 * X_UNIT, X_UNIT);
        uint256 x = 3 * X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = yCold * 25;

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertTrue(old.fellCold, "unguarded wastes the warm budget");
        assertEq(old.iters, 28, "16 wasted + 12 cold iterations");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertFalse(hv.fellCold, "halving converges warm");
        assertEq(hv.gateFires, 5, "five halvings bring K0 under the pole");
        assertEq(hv.iters, 15, "and ten steps finish");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed), yCold, 12);
    }

    function test_seededY_seedFarAboveRootSmallSide_goesStraightColdWhereHalvingCycled() public view {
        uint256 d = _dOf(ANN, GAMMA, 3 * X_UNIT, X_UNIT);
        uint256 x = X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = yCold * 25;

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertTrue(old.fellCold, "unguarded wastes the warm budget");
        assertEq(old.iters, 29, "16 wasted + 13 cold iterations");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertTrue(hv.fellCold, "halving wastes the warm budget too");
        assertEq(hv.gateFires, 10, "five halvings to get under the pole, then halve / step cycles");
        assertEq(hv.iters, 29, "16 wasted + 13 cold iterations");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed), yCold, 13);
    }

    function test_seededY_seedHalfRoot_restartsOnceWhereUnguardedAndHalvingCycled() public view {
        uint256 d = _dOf(ANN, GAMMA, 3 * X_UNIT, X_UNIT);
        uint256 x = X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = yCold / 2;

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertTrue(old.fellCold, "unguarded overshoots the pole and crawls");
        assertEq(old.iters, 29, "16 wasted + 13 cold iterations");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertTrue(hv.fellCold, "halving overshoots the pole and cycles");
        assertEq(hv.gateFires, 8, "halve / step alternate for the whole budget");
        assertEq(hv.iters, 29, "16 wasted + 13 cold iterations");

        NewtonYShadow.Run memory nw = _assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed);
        assertFalse(nw.fellCold, "reset stays warm");
        assertEq(nw.gateFires, 1, "the overshoot restarts once");
        assertEq(nw.iters, 15, "1 step + 1 restart + 13 cold-trajectory iterations");
        _assertWithinTolOfCold(nw.y, yCold, x, d, "restart lands on the root");
    }

    function test_seededY_seedUnderThePoleInsideTheGate_goesStraightColdWhereBothCrawled() public view {
        uint256 d = _dOf(ANN, GAMMA, 3 * X_UNIT, X_UNIT);
        uint256 x = X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = 3_485_855_449_064_636_602_607_797;
        assertLt(seed, _pole(GAMMA, x, d), "seed sits under the pole");

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        assertTrue(old.fellCold, "unguarded crawls away from the pole and runs out of budget");
        assertEq(old.iters, 29, "16 wasted + 13 cold iterations");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        assertTrue(hv.fellCold, "the 1e-9 margin leaves the crawl band unguarded");
        assertEq(hv.gateFires, 0, "gate never fires");
        assertEq(hv.iters, 29, "16 wasted + 13 cold iterations");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed), yCold, 13);
    }

    function test_seededY_seedUnderTheGate_stepsAsBefore() public view {
        uint256 d = _dOf(ANN, GAMMA, 3 * X_UNIT, X_UNIT);
        uint256 x = X_UNIT;
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        uint256 seed = 3_463_399_492_256_985_323_467_108;

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ANN, GAMMA, x, d, seed);
        NewtonYShadow.Run memory hv = h.shadow(HALVE, ANN, GAMMA, x, d, seed);
        NewtonYShadow.Run memory nw = _assertLibraryMatchesResetShadow(ANN, GAMMA, x, d, seed);
        assertEq(old.iters, 14, "unguarded converges warm in 14");
        assertEq(hv.iters, 14, "halving variant identical");
        assertEq(nw.iters, 14, "reset variant identical");
        assertEq(nw.gateFires + nw.fPrimeZeroFires, 0, "no guard fires under the gate");
        assertEq(nw.y, old.y, "same iterate as the unguarded step");
        _assertWithinTolOfCold(nw.y, yCold, x, d, "lands on the root");
    }

    function test_seededY_seedJustAbovePole_goesStraightColdWhereHalvingOverranTheBudget() public view {
        uint256 ann = 10 * 4 * 10_000;
        uint256 gamma = 1e14;
        uint256 x = 333_333_333_333_333_327_740_928;
        uint256 d = _dOf(ann, gamma, X_UNIT, x);
        uint256 yCold = _cold(ann, gamma, x, d);
        uint256 seed = 1_086_734_862_526_058_200_039_424;
        assertGt(seed, _pole(gamma, x, d), "seed sits above the pole");

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ann, gamma, x, d, seed);
        assertFalse(old.fellCold, "unguarded steps straight under the pole and converges warm");
        assertEq(old.iters, SEEDED_MAX_ITER, "using the whole budget");
        _assertWithinTolOfCold(old.y, yCold, x, d, "unguarded lands on the root");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ann, gamma, x, d, seed);
        assertTrue(hv.fellCold, "one halving is one iteration too many");
        assertEq(hv.iters, 30, "16 wasted + 14 cold iterations");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ann, gamma, x, d, seed), yCold, 14);
    }

    // The only fixture parameterised by the admission box instead of by the suite's fixed (ANN, GAMMA), so its
    // assertions are structural rather than pinned. It sits at the knee `MAX_GAMMA_SMALL`: above it the y/D floor
    // (`gamma/4`) rejects this deep imbalance outright, so the singular-seed question only exists at or below the knee.
    // `D` is monotone in `gamma` at these reserves and the pole seed scales with `D^2` -- a magnitude worth no pin.
    // What holds is the shape below: the unguarded step is a no-op AT the pole, so it returns the seed itself and the
    // y/D band accepts it as a root. Verified stable for `gamma` anywhere in [1e16, 6e16]; below ~1e15 the halving
    // variant stops converging warm and falls cold, so "halving converges warm" would then be reporting a real regime
    // change, not a stale number.
    function test_seededY_singularSeedDeepImbalanceAtTheKnee_goesStraightColdWhereUnguardedAcceptedThePole()
        public
        view
    {
        uint256 ann = MAX_A;
        uint256 gamma = MAX_GAMMA_SMALL;
        uint256 x = X_UNIT;
        uint256 d = _dOf(ann, gamma, x, 2e22);
        uint256 yCold = _cold(ann, gamma, x, d);
        uint256 seed = _pole(gamma, x, d);
        uint256 coldIters = h.shadow(RESET, ann, gamma, x, d, 0).iters;

        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, ann, gamma, x, d, seed);
        assertTrue(old.ok, "unguarded accepts the singular seed");
        assertEq(old.iters, 1, "after a single step");
        uint256 drift = old.y > seed ? old.y - seed : seed - old.y;
        assertLe(drift, _tol(x, d, seed), "the accepted iterate is the pole seed itself");
        assertGt(old.y, yCold + _tol(x, d, yCold), "which is multiples of the root, not the root");

        NewtonYShadow.Run memory hv = h.shadow(HALVE, ann, gamma, x, d, seed);
        assertFalse(hv.fellCold, "halving converges warm");
        assertEq(hv.gateFires, 1, "after exactly one halving");
        assertEq(hv.fPrimeZeroFires, 0, "with no f' guard fire");

        _assertStraightCold(_assertLibraryMatchesResetShadow(ann, gamma, x, d, seed), yCold, coldIters);
    }

    struct Pool {
        uint256 ann;
        uint256 gamma;
        uint256 x;
        uint256 d;
    }

    function _fuzzPool(uint256 ann, uint256 gamma, uint256 x0, uint256 ratioBps, bool smallSide)
        internal
        view
        returns (Pool memory p)
    {
        p.ann = bound(ann, MIN_A, MAX_A);
        p.gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        x0 = bound(x0, 1e12, 1e32);
        uint256 x1 = x0.fullMulDiv(bound(ratioBps, 1, 10_000), 10_000);
        bool okD;
        (p.d, okD) = h.dOf(p.ann, p.gamma, x0, x1);
        vm.assume(okD);
        p.x = smallSide ? x1 : x0;
    }

    function testFuzz_coldY_guardsNeverFire_resultBitExactAcrossVariants(
        uint256 ann,
        uint256 gamma,
        uint256 x0,
        uint256 ratioBps,
        uint256 probeBps
    ) public view {
        Pool memory p = _fuzzPool(ann, gamma, x0, ratioBps, probeBps % 2 == 1);
        p.x = p.x.fullMulDiv(bound(probeBps, 100, 100_000), 10_000);
        vm.assume(p.x > 0);
        _assertColdParity(p);
    }

    function _assertColdParity(Pool memory p) internal view {
        NewtonYShadow.Run memory old = h.shadow(UNGUARDED, p.ann, p.gamma, p.x, p.d, 0);
        NewtonYShadow.Run memory hv = h.shadow(HALVE, p.ann, p.gamma, p.x, p.d, 0);
        NewtonYShadow.Run memory nw = h.shadow(RESET, p.ann, p.gamma, p.x, p.d, 0);
        (uint256 yLib, bool okLib) = h.coldY(p.ann, p.gamma, p.x, p.d);

        assertFalse(old.panicked || old.unconverged, "unguarded cold path never panics or stalls");
        assertEq(hv.gateFires + hv.fPrimeZeroFires, 0, "cold path never reaches either guard (halve)");
        assertEq(nw.gateFires + nw.fPrimeZeroFires, 0, "cold path never reaches either guard (reset)");
        assertEq(nw.iters, old.iters, "iteration count unchanged");
        assertEq(nw.y, old.y, "cold y unchanged");
        assertEq(nw.ok, old.ok, "cold ok unchanged");
        assertEq(hv.y, old.y, "cold y unchanged (halve)");
        assertEq(yLib, nw.y, "library cold y == shadow");
        assertEq(okLib, nw.ok, "library cold ok == shadow");
    }

    function testFuzz_seededY_resetShadow_matchesLibraryBitExact(
        uint256 ann,
        uint256 gamma,
        uint256 x0,
        uint256 ratioBps,
        uint256 seedBps
    ) public view {
        Pool memory p = _fuzzPool(ann, gamma, x0, ratioBps, seedBps % 2 == 1);
        (uint256 yCold, bool okCold) = h.coldY(p.ann, p.gamma, p.x, p.d);
        vm.assume(okCold);
        uint256 seed = seedBps % 3 == 0
            ? _pole(p.gamma, p.x, p.d).fullMulDiv(bound(seedBps, 999_999_990, 1_000_000_010), 1_000_000_000)
            : yCold.fullMulDiv(bound(seedBps, 100, 4_000_000), 10_000);
        vm.assume(seed > 0);
        _assertSeededParity(p, seed, yCold);
    }

    function _assertSeededParity(Pool memory p, uint256 seed, uint256 yCold) internal view {
        NewtonYShadow.Run memory nw = h.shadow(RESET, p.ann, p.gamma, p.x, p.d, seed);
        (uint256 yLib, bool okLib) = h.seededY(p.ann, p.gamma, p.x, p.d, seed);
        assertFalse(nw.panicked, "reset shadow never panics");
        assertFalse(nw.unconverged, "reset shadow never stalls");
        assertLe(nw.gateFires + nw.fPrimeZeroFires, 1, "a restart never fires twice");
        assertEq(yLib, nw.y, "reset shadow y == library y");
        assertEq(okLib, nw.ok, "reset shadow ok == library ok");
        if (okLib) _assertWithinTolOfCold(yLib, yCold, p.x, p.d, "library seeded y lands on the cold root");
        bool aboveGate = (4 * p.x).fullMulDiv(seed, p.d) > (WAD + p.gamma / 2).fullMulDiv(p.d, WAD);
        if (aboveGate) assertEq(yLib, yCold, "a seed above the gate returns exactly the cold result");
    }

    function test_seededY_seedTopology_visualizeMainVsHalvingVsRestart() public view {
        console2.log("legend: outcome iters gGuardFires | ok = warm-converged within tolerance of the cold root");
        console2.log(
            "        cold = warm attempt skipped or exhausted, cold restart answered | WRONG = accepted off the root"
        );
        console2.log("        PANIC = division by a zero derivative | gas = harness call gas for that variant");
        console2.log(
            "        main = unguarded step, halve = 8a14e4e9 halving guard, new = cold-seed restart + seed pre-check"
        );
        _visualizePool("balanced pool, x = 1e24", X_UNIT, X_UNIT, X_UNIT);
        _visualizePool("3:1 pool, small side x = 1e24", 3 * X_UNIT, X_UNIT, X_UNIT);
        _visualizePool("3:1 pool, large side x = 3e24", 3 * X_UNIT, X_UNIT, 3 * X_UNIT);
        _visualizePool("20:1 pool, small side x = 1e24", 20 * X_UNIT, X_UNIT, X_UNIT);
    }

    function _visualizePool(string memory label, uint256 x0, uint256 x1, uint256 x) internal view {
        uint256 d = _dOf(ANN, GAMMA, x0, x1);
        uint256 yCold = _cold(ANN, GAMMA, x, d);
        _logPoolHeader(label, x, d, yCold);
        for (uint256 i = 0; i < 11; i++) {
            (uint256 num, uint256 den) = _seedMultiplier(i);
            _visualizeSeed(x, d, yCold, yCold * num / den, string.concat("root*", _fixed4(num, den)));
        }
        uint256 pole = _pole(GAMMA, x, d);
        _visualizeSeed(x, d, yCold, pole - pole / 1e9, "pole*(1-1e-9)");
        _visualizeSeed(x, d, yCold, pole, "pole");
        _visualizeSeed(x, d, yCold, pole + pole / 1e9, "pole*(1+1e-9)");
        _visualizeSeed(x, d, yCold, pole + pole / 1000, "pole*1.001");
    }

    function _logPoolHeader(string memory label, uint256 x, uint256 d, uint256 yCold) internal view {
        NewtonYShadow.Run memory cold = h.shadow(RESET, ANN, GAMMA, x, d, 0);
        console2.log("");
        console2.log(string.concat("== ", label, " | cold solve ", vm.toString(cold.iters), " iters"));
        console2.log(string.concat("   pole/root = ", _fixed4(_pole(GAMMA, x, d), yCold)));
    }

    function _seedMultiplier(uint256 i) internal pure returns (uint256 num_, uint256 den_) {
        uint256[11] memory num = [uint256(1), 1, 1, 9, 99, 101, 11, 3, 7, 5, 25];
        uint256[11] memory den = [uint256(32), 8, 2, 10, 100, 100, 10, 2, 3, 1, 1];
        return (num[i], den[i]);
    }

    function _visualizeSeed(uint256 x, uint256 d, uint256 yCold, uint256 seed, string memory label) internal view {
        string memory row = string.concat(_pad(label, 14), " K0=", _fixed4((4 * x).fullMulDiv(seed, d), d));
        row = string.concat(row, " | main ", _cell(UNGUARDED, x, d, yCold, seed));
        row = string.concat(row, " | halve ", _cell(HALVE, x, d, yCold, seed));
        row = string.concat(row, " | new ", _cell(RESET, x, d, yCold, seed));
        uint256 g = gasleft();
        h.seededY(ANN, GAMMA, x, d, seed);
        g -= gasleft();
        console2.log(string.concat(row, " | lib gas ", vm.toString(g)));
    }

    function _cell(NewtonYShadow.Variant v, uint256 x, uint256 d, uint256 yCold, uint256 seed)
        internal
        view
        returns (string memory)
    {
        uint256 g = gasleft();
        NewtonYShadow.Run memory r = h.shadow(v, ANN, GAMMA, x, d, seed);
        g -= gasleft();
        string memory outcome;
        if (r.panicked) {
            outcome = "PANIC";
        } else if (r.fellCold) {
            outcome = "cold ";
        } else if (!r.ok) {
            outcome = "rejct";
        } else {
            uint256 diff = r.y > yCold ? r.y - yCold : yCold - r.y;
            outcome = diff <= _tol(x, d, yCold) ? "ok   " : string.concat("WRONG+", _fixed4(diff * 100, yCold), "%");
        }
        outcome = string.concat(
            outcome, " ", _pad(vm.toString(r.iters), 2), "it g", vm.toString(r.gateFires + r.fPrimeZeroFires)
        );
        return string.concat(outcome, " gas ", _pad(vm.toString(g), 6));
    }

    function _fixed4(uint256 num, uint256 den) internal pure returns (string memory) {
        uint256 whole = num / den;
        uint256 frac = (num % den) * 10_000 / den;
        string memory f = vm.toString(frac);
        while (bytes(f).length < 4) {
            f = string.concat("0", f);
        }
        return string.concat(vm.toString(whole), ".", f);
    }

    function _pad(string memory s, uint256 width) internal pure returns (string memory) {
        while (bytes(s).length < width) {
            s = string.concat(s, " ");
        }
        return s;
    }
}
