// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_D,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairEffectiveState as E } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract FailureAsValueHarness {
    function canonicalPoint(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 guess)
        external
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        (ok_, x0_, x1_) = E.canonicalPoint(ann, gamma, d, targetP, favorCredit, guess);
    }

    function tryFastReconstruct(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 uWarm)
        external
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_, uint256 p_)
    {
        (ok_, x0_, x1_, p_) = E.tryFastReconstruct(ann, gamma, d, targetP, favorCredit, uWarm);
    }

    function tryFastCanonical(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 uWarm)
        external
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        (ok_, x0_, x1_) = E.tryFastCanonical(ann, gamma, d, targetP, favorCredit, uWarm);
    }

    function latticePrice(uint256 ann, uint256 gamma, uint256 d, uint256 x0)
        external
        pure
        returns (uint256 p_, uint256 y_, bool priced_)
    {
        (p_, y_, priced_) = E._latticePrice(ann, gamma, d, x0);
    }

    function lattice(uint256 gamma, uint256 d) external pure returns (uint256 q_, uint256 jMin_, uint256 jMax_) {
        q_ = FixedPointMathLib.max(d >> E.CANON_SHIFT, 1);
        jMin_ = FixedPointMathLib.divUp(FixedPointMathLib.max(d / E.BRACKET_LO_DIV, E._bracketFloor(gamma, d)), q_);
        jMax_ = d * E.BRACKET_HI_MUL / q_;
    }

    function priceAt(uint256 ann, uint256 gamma, uint256 d, uint256 x0) external pure returns (uint256 p_) {
        p_ = CryptoSwapMath._getP(ann, gamma, x0, CryptoSwapMath._getY(ann, gamma, x0, d), d);
    }
}

contract EffectiveStateFailureAsValueTest is Test {
    uint256 internal constant ANN = 400_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant D = 4e24;

    FailureAsValueHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new FailureAsValueHarness();
    }

    function _guesses(uint256 d, uint256 q, uint256 jMin, uint256 jMax) internal pure returns (uint256[6] memory g_) {
        g_ = [0, jMin * q, d / 2, jMax * q, jMax * q + q, 10 * d];
    }

    function _assertRefused(uint256 ann, uint256 gamma, uint256 d, uint256 target, bool favorCredit, uint256 guess)
        internal
        view
    {
        (bool ok, uint256 x0, uint256 x1) = h.canonicalPoint(ann, gamma, d, target, favorCredit, guess);
        assertFalse(ok, "no canonical point");
        assertEq(x0, 0, "zero reserves");
        assertEq(x1, 0, "zero reserves");
    }

    function test_canonicalPoint_creditTargetAboveTheLastLatticePriceIsRefusedFromEveryGuess() public view {
        uint256[3] memory gammas = [MIN_GAMMA, GAMMA, MAX_GAMMA_SMALL];
        for (uint256 i; i < gammas.length; ++i) {
            (uint256 q, uint256 jMin, uint256 jMax) = h.lattice(gammas[i], D);
            (uint256 pEnd, uint256 yEnd, bool priced) = h.latticePrice(ANN, gammas[i], D, jMax * q);
            assertTrue(priced, "the last lattice point is priced");
            uint256[6] memory guesses = _guesses(D, q, jMin, jMax);
            for (uint256 k; k < guesses.length; ++k) {
                _assertRefused(ANN, gammas[i], D, pEnd + 1, true, guesses[k]);
                (bool ok, uint256 x0, uint256 x1) = h.canonicalPoint(ANN, gammas[i], D, pEnd, true, guesses[k]);
                assertTrue(ok, "a credit target at the last lattice price lands on it");
                assertEq(x0, jMax * q, "on the last lattice point");
                assertEq(x1, yEnd, "with its own partner");
            }
        }
    }

    function test_canonicalPoint_debtTargetBelowTheFirstLatticePriceIsRefusedFromEveryGuess() public view {
        uint256[3] memory gammas = [MIN_GAMMA, GAMMA, MAX_GAMMA_SMALL];
        for (uint256 i; i < gammas.length; ++i) {
            (uint256 q, uint256 jMin, uint256 jMax) = h.lattice(gammas[i], D);
            (uint256 pStart, uint256 yStart, bool priced) = h.latticePrice(ANN, gammas[i], D, jMin * q);
            assertTrue(priced, "the first lattice point is priced");
            uint256[6] memory guesses = _guesses(D, q, jMin, jMax);
            for (uint256 k; k < guesses.length; ++k) {
                _assertRefused(ANN, gammas[i], D, pStart - 1, false, guesses[k]);
                (bool ok, uint256 x0, uint256 x1) = h.canonicalPoint(ANN, gammas[i], D, pStart, false, guesses[k]);
                assertTrue(ok, "a debt target at the first lattice price lands on it");
                assertEq(x0, jMin * q, "on the first lattice point");
                assertEq(x1, yStart, "with its own partner");
            }
        }
    }

    function test_canonicalPoint_emptyLatticeIsRefusedBeforeAnyPriceIsRead() public view {
        uint256 gamma = 2e19;
        (, uint256 jMin, uint256 jMax) = h.lattice(gamma, D);
        assertGt(jMin, jMax, "the bracket floor passes 4D: the lattice is empty");
        for (uint256 side; side < 2; ++side) {
            _assertRefused(ANN, gamma, D, 1e18, side == 0, D / 2);
            _assertRefused(ANN, gamma, D, 1e18, side == 0, 0);
        }
    }

    function test_canonicalPoint_nonEmptyLatticeOnAnOutOfBoxGammaRevertsAtTheFirstPrice() public {
        uint256 gamma = 1e19;
        (, uint256 jMin, uint256 jMax) = h.lattice(gamma, D);
        assertLe(jMin, jMax, "the lattice is not empty");
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.canonicalPoint(ANN, gamma, D, 1e18, true, D / 2);
    }

    function test_canonicalPoint_unpricedLatticeIsRefusedFromEveryGuess() public view {
        uint256[2] memory ds = [MIN_D - 1, MAX_D + 1];
        for (uint256 i; i < ds.length; ++i) {
            (uint256 q, uint256 jMin, uint256 jMax) = h.lattice(GAMMA, ds[i]);
            assertLe(jMin, jMax, "the lattice is not empty");
            (,, bool priced) = h.latticePrice(ANN, GAMMA, ds[i], ds[i] / 2);
            assertFalse(priced, "get_y refuses a D outside the curve's range");
            uint256[6] memory guesses = _guesses(ds[i], q, jMin, jMax);
            for (uint256 k; k < guesses.length; ++k) {
                _assertRefused(ANN, GAMMA, ds[i], 1e18, true, guesses[k]);
                _assertRefused(ANN, GAMMA, ds[i], 1e18, false, guesses[k]);
            }
        }
    }

    function _lastPriced(uint256 gamma) internal view returns (uint256 q_, uint256 last_, uint256 jMax_) {
        uint256 jMin;
        (q_, jMin, jMax_) = h.lattice(gamma, D);
        (,, bool topPriced) = h.latticePrice(ANN, gamma, D, jMax_ * q_);
        assertFalse(topPriced, "above the box the lattice's top is unpriced");
        uint256 hi = jMax_;
        last_ = jMin;
        while (hi - last_ > 1) {
            uint256 mid = (last_ + hi) / 2;
            (,, bool priced) = h.latticePrice(ANN, gamma, D, mid * q_);
            if (priced) last_ = mid;
            else hi = mid;
        }
    }

    function test_canonicalPoint_creditWalkIntoTheUnpricedTailIsRefused() public view {
        (uint256 q, uint256 last, uint256 jMax) = _lastPriced(MAX_GAMMA);
        (uint256 pLast, uint256 yLast,) = h.latticePrice(ANN, MAX_GAMMA, D, last * q);
        _assertRefused(ANN, MAX_GAMMA, D, pLast + 1, true, (last - 10) * q);
        _assertRefused(ANN, MAX_GAMMA, D, pLast + 1, true, D / 2);
        _assertRefused(ANN, MAX_GAMMA, D, pLast, true, jMax * q);
        (bool ok, uint256 x0, uint256 x1) = h.canonicalPoint(ANN, MAX_GAMMA, D, pLast, true, last * q);
        assertTrue(ok, "a credit target at the last priced point lands on it from there");
        assertEq(x0, last * q, "on the last priced point");
        assertEq(x1, yLast, "with its own partner");
    }

    function test_canonicalPoint_debtWalkIntoTheUnpricedTailIsRefused() public view {
        (uint256 q, uint256 last,) = _lastPriced(MAX_GAMMA);
        (uint256 pLast,,) = h.latticePrice(ANN, MAX_GAMMA, D, last * q);
        _assertRefused(ANN, MAX_GAMMA, D, pLast + 1, false, (last - 10) * q);
        _assertRefused(ANN, MAX_GAMMA, D, pLast, false, (last - 10) * q);
        (uint256 pBelow,,) = h.latticePrice(ANN, MAX_GAMMA, D, (last - 1000) * q);
        (bool ok, uint256 x0,) = h.canonicalPoint(ANN, MAX_GAMMA, D, pBelow, false, (last - 1000) * q);
        assertTrue(ok, "a debt target whose walk stays priced lands");
        assertEq(x0, (last - 1000) * q, "on its own lattice point");
    }

    function _assertFastMiss(uint256 ann, uint256 gamma, uint256 d, uint256 target) internal view {
        for (uint256 side; side < 2; ++side) {
            (bool ok, uint256 x0, uint256 x1, uint256 p) = h.tryFastReconstruct(ann, gamma, d, target, side == 0, 0);
            assertFalse(ok, "outside the box the fast tier misses");
            assertEq(x0 | x1 | p, 0, "a miss returns zeros");
            (bool okC, uint256 c0, uint256 c1) = h.tryFastCanonical(ann, gamma, d, target, side == 0, 0);
            assertFalse(okC, "outside the box the fast canonical tier misses");
            assertEq(c0 | c1, 0, "a miss returns zeros");
        }
    }

    function _assertFastHit(uint256 ann, uint256 gamma, uint256 d, uint256 target) internal view {
        for (uint256 side; side < 2; ++side) {
            (bool ok,,,) = h.tryFastReconstruct(ann, gamma, d, target, side == 0, 0);
            assertTrue(ok, "at the box edge the fast tier hits");
            (bool okC,,) = h.tryFastCanonical(ann, gamma, d, target, side == 0, 0);
            assertTrue(okC, "at the box edge the fast canonical tier hits");
        }
    }

    function test_tryFastReconstruct_annOnePastTheBoxMissesWithoutReverting() public view {
        uint256 highTarget = h.priceAt(MAX_A, GAMMA, D, D / 4);
        _assertFastHit(MAX_A, GAMMA, D, highTarget);
        _assertFastMiss(MAX_A + 1, GAMMA, D, highTarget);
        _assertFastMiss(MIN_A - 1, GAMMA, D, h.priceAt(MIN_A, GAMMA, D, D / 4));
    }

    function test_tryFastReconstruct_gammaOnePastTheBoxMissesWithoutReverting() public view {
        uint256 highTarget = h.priceAt(ANN, MAX_GAMMA, D, D / 4);
        _assertFastHit(ANN, MAX_GAMMA, D, highTarget);
        _assertFastMiss(ANN, MAX_GAMMA + 1, D, highTarget);
        _assertFastMiss(ANN, MIN_GAMMA - 1, D, h.priceAt(ANN, MIN_GAMMA, D, D / 4));
    }

    function test_tryFastReconstruct_dOnePastTheBoxMissesWithoutReverting() public view {
        _assertFastMiss(ANN, GAMMA, MIN_D - 1, h.priceAt(ANN, GAMMA, MIN_D, MIN_D / 4));
        _assertFastMiss(ANN, GAMMA, MAX_D + 1, h.priceAt(ANN, GAMMA, MAX_D, MAX_D / 4));
    }

    function test_tryFastReconstruct_parametersFarOutsideTheBoxMissWithoutReverting() public view {
        uint256 target = h.priceAt(ANN, GAMMA, D, D / 4);
        _assertFastMiss(0, GAMMA, D, target);
        _assertFastMiss(type(uint64).max, GAMMA, D, target);
        _assertFastMiss(ANN, 0, D, target);
        _assertFastMiss(ANN, 1e18, D, target);
        _assertFastMiss(ANN, GAMMA, 0, target);
        _assertFastMiss(ANN, GAMMA, 1 << 200, target);
    }
}
