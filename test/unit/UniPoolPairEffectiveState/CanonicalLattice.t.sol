// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test, console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_D, MAX_GAMMA, MIN_A, MIN_D, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairEffectiveState as E } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { BigSign } from "../../utils/BigSign.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract CanonicalLatticeHarness {
    function latticePrice(uint256 ann, uint256 gamma, uint256 d, uint256 x0)
        external
        pure
        returns (uint256 p_, uint256 y_, bool priced_)
    {
        (p_, y_, priced_) = E._latticePrice(ann, gamma, d, x0);
    }

    function canonicalPoint(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 guess)
        external
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        (ok_, x0_, x1_) = E.canonicalPoint(ann, gamma, d, targetP, favorCredit, guess);
    }

    function bracket(uint256 ann, uint256 gamma, uint256 d) external pure returns (uint256 lo_, uint256 hi_) {
        E.Bracket memory b = E.bracket(ann, gamma, d);
        (lo_, hi_) = (b.lo, b.hi);
    }
}

contract CanonicalLatticeTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WINDOW = 12;

    struct Curve {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 q;
        uint256 jLo;
        uint256 jHi;
    }

    CanonicalLatticeHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new CanonicalLatticeHarness();
    }

    function _logPick(uint256 sel, uint256 lo, uint256 hi) internal pure returns (uint256 v_) {
        uint256 mode = sel % 5;
        if (mode == 0) return lo;
        if (mode == 1) return hi;
        uint256 span = FixedPointMathLib.log2(hi / lo);
        uint256 e = bound(sel >> 3, 0, span);
        v_ = bound(sel >> 11, lo << e > hi ? hi : lo << e, lo << (e + 1) > hi ? hi : lo << (e + 1));
    }

    function _curve(uint256 annSel, uint256 gammaSel, uint256 dSel) internal view returns (Curve memory c_) {
        c_ = _fixed(
            _logPick(annSel, MIN_A, MAX_A),
            _logPick(gammaSel, MIN_GAMMA, MAX_GAMMA),
            _logPick(dSel, 4 * MIN_D, MAX_D / 4)
        );
    }

    function _fixed(uint256 ann, uint256 gamma, uint256 d) internal view returns (Curve memory c_) {
        c_.ann = ann;
        c_.gamma = gamma;
        c_.d = d;
        c_.q = FixedPointMathLib.max(d >> E.CANON_SHIFT, 1);
        (uint256 lo, uint256 hi) = h.bracket(ann, gamma, d);
        c_.jLo = lo.divUp(c_.q);
        c_.jHi = hi / c_.q;
    }

    function _start(Curve memory c, uint256 jSel) internal pure returns (uint256 j_) {
        uint256 mode = jSel % 4;
        if (mode == 0) return c.jLo;
        if (mode == 1) return c.jHi - WINDOW;
        j_ = bound(jSel >> 2, c.jLo, c.jHi - WINDOW);
    }

    function _assertOnTheExactCurve(Curve memory c, uint256 x, uint256 y) internal pure {
        uint256 slack = FixedPointMathLib.max(FixedPointMathLib.max(x, c.d), y) / 1e13 + 1000;
        assertGe(BigSign.signF(c.ann, c.gamma, x, y + slack, c.d), 0, "the lattice point sits on the exact curve");
        assertLe(BigSign.signF(c.ann, c.gamma, x, y - slack, c.d), 0, "the lattice point sits on the exact curve");
    }

    /// forge-config: default.fuzz.runs = 20000
    function testFuzz_latticePrice_risesAlongTheFixedDCurve(
        uint256 annSel,
        uint256 gammaSel,
        uint256 dSel,
        uint256 jSel
    ) public view {
        Curve memory c = _curve(annSel, gammaSel, dSel);
        vm.assume(c.jHi > c.jLo + WINDOW);
        uint256 j = _start(c, jSel);
        (uint256 pPrev, uint256 yPrev, bool priced) = h.latticePrice(c.ann, c.gamma, c.d, j * c.q);
        assertTrue(priced, "every lattice point inside the bracket is priced");
        _assertOnTheExactCurve(c, j * c.q, yPrev);
        for (uint256 i = 1; i <= WINDOW; ++i) {
            (pPrev, yPrev) = _assertNextPoint(c, (j + i) * c.q, pPrev, yPrev);
        }
    }

    function _assertNextPoint(Curve memory c, uint256 x, uint256 pPrev, uint256 yPrev)
        internal
        view
        returns (uint256 p_, uint256 y_)
    {
        bool ok;
        (p_, y_, ok) = h.latticePrice(c.ann, c.gamma, c.d, x);
        assertTrue(ok, "every lattice point inside the bracket is priced");
        _assertOnTheExactCurve(c, x, y_);
        assertGt(p_, pPrev, "the price rises strictly from one lattice point to the next");
        assertLt(y_, yPrev, "the other balance falls strictly from one lattice point to the next");
    }

    /// forge-config: default.fuzz.runs = 5000
    function testFuzz_canonicalPoint_isTheSameFromEveryGuess(
        uint256 annSel,
        uint256 gammaSel,
        uint256 dSel,
        uint256 jSel,
        uint256 fracSel,
        bool favorCredit
    ) public view {
        Curve memory c = _curve(annSel, gammaSel, dSel);
        vm.assume(c.jHi > c.jLo + WINDOW);
        (uint256 j, uint256 target, uint256 expected) = _target(c, jSel, fracSel, favorCredit);
        int256[8] memory offsets = [int256(0), -1, 1, -2, 3, -6, 6, -int256(WINDOW / 2)];
        for (uint256 i; i < offsets.length; ++i) {
            uint256 within = bound(uint256(keccak256(abi.encode(fracSel, i))), 0, c.q - 1);
            _assertCanonical(c, target, favorCredit, uint256(int256(j) + offsets[i]) * c.q + within, expected);
        }
    }

    function _target(Curve memory c, uint256 jSel, uint256 fracSel, bool favorCredit)
        internal
        view
        returns (uint256 j_, uint256 target_, uint256 expected_)
    {
        j_ = _start(c, jSel) + WINDOW / 2;
        (uint256 pJ,,) = h.latticePrice(c.ann, c.gamma, c.d, j_ * c.q);
        (uint256 pNext,,) = h.latticePrice(c.ann, c.gamma, c.d, (j_ + 1) * c.q);
        target_ = pJ + (pNext - pJ) * bound(fracSel, 0, 1000) / 1000;
        expected_ = favorCredit ? (target_ == pJ ? j_ : j_ + 1) : (target_ == pNext ? j_ + 1 : j_);
    }

    function _assertCanonical(Curve memory c, uint256 target, bool favorCredit, uint256 guess, uint256 expected)
        internal
        view
    {
        (bool ok, uint256 x0, uint256 x1) = h.canonicalPoint(c.ann, c.gamma, c.d, target, favorCredit, guess);
        assertTrue(ok, "a target inside the lattice has a canonical point");
        assertEq(x0, expected * c.q, "the canonical point does not depend on the guess");
        (uint256 p, uint256 y,) = h.latticePrice(c.ann, c.gamma, c.d, x0);
        assertEq(x1, y, "the canonical balance is the lattice point's own");
        if (favorCredit) assertGe(p, target, "credit: on the clamp side");
        else assertLe(p, target, "debt: on the clamp side");
    }

    function test_latticePrice_extremeCurves_reportsTheSmallestRelativeStep() public view {
        uint256[3] memory anns = [MIN_A, uint256(400_000), MAX_A];
        uint256[3] memory gammas = [MIN_GAMMA, uint256(1e16), MAX_GAMMA];
        uint256[3] memory ds = [4 * MIN_D, uint256(4e24), MAX_D / 4];
        uint256 minStep = type(uint256).max;
        uint256 pairs;
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                for (uint256 k; k < 3; ++k) {
                    Curve memory c = _fixed(anns[a], gammas[g], ds[k]);
                    uint256 mid = c.d / 2 / c.q;
                    uint256[3] memory starts = [c.jLo, mid, c.jHi - WINDOW];
                    for (uint256 s; s < 3; ++s) {
                        (uint256 pPrev,,) = h.latticePrice(c.ann, c.gamma, c.d, starts[s] * c.q);
                        for (uint256 i = 1; i <= WINDOW; ++i) {
                            (uint256 p,,) = h.latticePrice(c.ann, c.gamma, c.d, (starts[s] + i) * c.q);
                            assertGt(p, pPrev, "the price rises strictly along the lattice");
                            uint256 step = (p - pPrev).fullMulDiv(1e36, pPrev);
                            if (step < minStep) minStep = step;
                            pPrev = p;
                            ++pairs;
                        }
                    }
                }
            }
        }
        console2.log("LATTICE|adjacent pairs", pairs);
        console2.log("LATTICE|smallest relative price step (1e36)", minStep);
    }
}
