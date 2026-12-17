// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_D, MAX_GAMMA, MIN_A, MIN_D, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairEffectiveState as E } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract FastCanonicalGuessHarness {
    function latticePrice(uint256 ann, uint256 gamma, uint256 d, uint256 x0)
        external
        pure
        returns (uint256 p_, uint256 y_, bool priced_)
    {
        (p_, y_, priced_) = E._latticePrice(ann, gamma, d, x0);
    }

    function tryFastCanonical(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 uWarm)
        external
        pure
        returns (bool, uint256, uint256)
    {
        return E.tryFastCanonical(ann, gamma, d, targetP, favorCredit, uWarm);
    }

    function bracket(uint256 ann, uint256 gamma, uint256 d) external pure returns (E.Bracket memory) {
        return E.bracket(ann, gamma, d);
    }

    function bracketLo(uint256 ann, uint256 gamma, uint256 d) external pure returns (uint256, uint256, uint256) {
        return E.bracketLo(ann, gamma, d);
    }

    function bracketHi(uint256 ann, uint256 gamma, uint256 d) external pure returns (uint256, uint256, uint256) {
        return E.bracketHi(ann, gamma, d);
    }
}

contract EffectiveStateFastCanonicalGuessTest is Test {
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

    FastCanonicalGuessHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new FastCanonicalGuessHarness();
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
        (c_.ann, c_.gamma, c_.d) = (ann, gamma, d);
        c_.q = FixedPointMathLib.max(d >> E.CANON_SHIFT, 1);
        E.Bracket memory g = h.bracket(ann, gamma, d);
        c_.jLo = g.lo.divUp(c_.q);
        c_.jHi = g.hi / c_.q;
    }

    function _target(Curve memory c, uint256 jSel, uint256 fracSel, bool favorCredit)
        internal
        view
        returns (uint256 j_, uint256 target_, uint256 expected_)
    {
        uint256 mode = jSel % 4;
        j_ = mode == 0 ? c.jLo : mode == 1 ? c.jHi - WINDOW : bound(jSel >> 2, c.jLo, c.jHi - WINDOW);
        (target_, expected_) = _targetAt(c, j_ + WINDOW / 2, fracSel, favorCredit);
        j_ += WINDOW / 2;
    }

    function _targetAt(Curve memory c, uint256 j, uint256 fracSel, bool favorCredit)
        internal
        view
        returns (uint256 target_, uint256 expected_)
    {
        (uint256 pJ,,) = h.latticePrice(c.ann, c.gamma, c.d, j * c.q);
        (uint256 pNext,,) = h.latticePrice(c.ann, c.gamma, c.d, (j + 1) * c.q);
        target_ = pJ + (pNext - pJ) * bound(fracSel, 0, 1000) / 1000;
        expected_ = favorCredit ? (target_ == pJ ? j : j + 1) : (target_ == pNext ? j + 1 : j);
    }

    /// forge-config: default.fuzz.runs = 5000
    function testFuzz_tryFastCanonical_landsOnTheTargetsCanonicalPoint(
        uint256 annSel,
        uint256 gammaSel,
        uint256 dSel,
        uint256 jSel,
        uint256 fracSel,
        bool favorCredit,
        uint256 warmSel
    ) public view {
        Curve memory c = _curve(annSel, gammaSel, dSel);
        vm.assume(c.jHi > c.jLo + WINDOW);
        (uint256 j, uint256 target, uint256 expected) = _target(c, jSel, fracSel, favorCredit);
        uint256 uWarm;
        if (warmSel % 3 == 1) {
            (, uint256 y,) = h.latticePrice(c.ann, c.gamma, c.d, j * c.q);
            uWarm = j * c.q * y;
        } else if (warmSel % 3 == 2) {
            uWarm = bound(warmSel >> 2, 1, c.d * c.d / 4);
        }
        (bool ok, uint256 x0, uint256 x1) = h.tryFastCanonical(c.ann, c.gamma, c.d, target, favorCredit, uWarm);
        if (!ok) return;
        assertEq(x0, expected * c.q, "the fast guess lands on the target's canonical point");
        (uint256 p, uint256 y,) = h.latticePrice(c.ann, c.gamma, c.d, x0);
        assertEq(x1, y, "with the lattice point's own balance");
        if (favorCredit) assertGe(p, target, "credit: on the clamp side");
        else assertLe(p, target, "debt: on the clamp side");
    }

    function test_tryFastCanonical_cornerCurves_landOnTheCanonicalPoint() public view {
        uint256[3] memory anns = [MIN_A, uint256(400_000), MAX_A];
        uint256[3] memory gammas = [MIN_GAMMA, uint256(1e16), MAX_GAMMA];
        uint256 hits;
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                Curve memory c = _fixed(anns[a], gammas[g], 4e24);
                uint256[3] memory js = [c.jLo + WINDOW, (c.jLo + c.jHi) / 2, c.jHi - WINDOW];
                for (uint256 k; k < 3; ++k) {
                    for (uint256 side; side < 2; ++side) {
                        (uint256 target, uint256 expected) = _targetAt(c, js[k], 500, side == 0);
                        (bool ok, uint256 x0,) = h.tryFastCanonical(c.ann, c.gamma, c.d, target, side == 0, 0);
                        if (!ok) continue;
                        assertEq(x0, expected * c.q, "a corner curve's fast guess lands on the canonical point");
                        ++hits;
                    }
                }
            }
        }
        assertGt(hits, 0, "the fast guess hits on corner targets");
    }

    function testFuzz_bracketEnds_areTheBracketsOwn(uint256 annSel, uint256 gammaSel, uint256 dSel) public view {
        uint256 ann = _logPick(annSel, MIN_A, MAX_A);
        uint256 gamma = _logPick(gammaSel, MIN_GAMMA, MAX_GAMMA);
        uint256 d = _logPick(dSel, 4 * MIN_D, MAX_D / 4);
        E.Bracket memory g = h.bracket(ann, gamma, d);
        (uint256 lo, uint256 yLo, uint256 pLo) = h.bracketLo(ann, gamma, d);
        (uint256 hi, uint256 yHi, uint256 pHi) = h.bracketHi(ann, gamma, d);
        assertEq(lo, g.lo, "the lower end alone is the bracket's");
        assertEq(yLo, g.yLo, "with its balance");
        assertEq(pLo, g.pLo, "and its price");
        assertEq(hi, g.hi, "the upper end alone is the bracket's");
        assertEq(yHi, g.yHi, "with its balance");
        assertEq(pHi, g.pHi, "and its price");
    }
}
