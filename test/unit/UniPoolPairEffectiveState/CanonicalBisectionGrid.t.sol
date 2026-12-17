// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_D, MAX_GAMMA, MIN_A, MIN_D, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairEffectiveState as E } from "../../../src/libraries/UniPoolPairEffectiveState.sol";

contract CanonicalBisectionGridHarness {
    function reconstruct(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit)
        external
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_)
    {
        (ok_, x0_, x1_) = favorCredit
            ? E._tryReconstructForCredit(ann, gamma, d, targetP)
            : E._tryReconstructForDebt(ann, gamma, d, targetP);
    }

    function window(uint256 ann, uint256 gamma, uint256 d)
        external
        pure
        returns (uint256 lo_, uint256 hi_, uint256 pLo_, uint256 pHi_)
    {
        (lo_, hi_, pLo_, pHi_) = E._canonicalBracket(ann, gamma, d);
    }

    function getY(uint256 ann, uint256 gamma, uint256 x0, uint256 d) external pure returns (uint256 y_) {
        y_ = CryptoSwapMath._getY(ann, gamma, x0, d);
    }

    function priceAt(uint256 ann, uint256 gamma, uint256 d, uint256 x0) external pure returns (uint256 p_) {
        p_ = CryptoSwapMath._getP(ann, gamma, x0, CryptoSwapMath._getY(ann, gamma, x0, d), d);
    }

    function tryFastReconstruct(uint256 ann, uint256 gamma, uint256 d, uint256 targetP, bool favorCredit, uint256 uWarm)
        external
        pure
        returns (bool ok_, uint256 x0_, uint256 x1_, uint256 p_)
    {
        (ok_, x0_, x1_, p_) = E.tryFastReconstruct(ann, gamma, d, targetP, favorCredit, uWarm);
    }

    function getP(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) external pure returns (uint256 p_) {
        p_ = CryptoSwapMath._getP(ann, gamma, x0, x1, d);
    }
}

contract EffectiveStateCanonicalBisectionGridTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant BPS = 10_000;

    struct Curve {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 lo;
        uint256 hi;
        uint256 pLo;
        uint256 pHi;
    }

    CanonicalBisectionGridHarness internal h;

    function setUp() public {
        h = new CanonicalBisectionGridHarness();
    }

    function _curve(uint256 ann, uint256 gamma, uint256 d) internal view returns (Curve memory c_) {
        (c_.ann, c_.gamma, c_.d) = (ann, gamma, d);
        (c_.lo, c_.hi, c_.pLo, c_.pHi) = h.window(ann, gamma, d);
    }

    function _grid() internal pure returns (uint256[3] memory anns_, uint256[3] memory gammas_, uint256[3] memory ds_) {
        anns_ = [MIN_A, uint256(400_000), MAX_A];
        gammas_ = [MIN_GAMMA, uint256(1e16), MAX_GAMMA];
        ds_ = [4 * MIN_D, uint256(4e24), MAX_D / 4];
    }

    function _assertReconstructsOnTheSolvencySides(Curve memory c, uint256 target) internal view {
        (bool okC, uint256 c0, uint256 c1) = h.reconstruct(c.ann, c.gamma, c.d, target, true);
        (bool okD, uint256 d0, uint256 d1) = h.reconstruct(c.ann, c.gamma, c.d, target, false);
        assertTrue(okC && okD, "an in-window target reconstructs");
        assertEq(c1, h.getY(c.ann, c.gamma, c0, c.d), "credit x1 is the exact curve partner of x0");
        assertEq(d1, h.getY(c.ann, c.gamma, d0, c.d), "debt x1 is the exact curve partner of x0");
        uint256 pC = h.priceAt(c.ann, c.gamma, c.d, c0);
        uint256 pD = h.priceAt(c.ann, c.gamma, c.d, d0);
        assertGe(pC, target, "credit implies a price at or above the target");
        assertLe(pD, target, "debt implies a price at or below the target");
        assertGe(c0, d0, "credit x0 is at or above debt x0");
        assertGe(c0, c.lo, "credit x0 inside the bracket");
        assertLe(c0, c.hi, "credit x0 inside the bracket");
        assertGe(d0, c.lo, "debt x0 inside the bracket");
        assertLe(d0, c.hi, "debt x0 inside the bracket");
        assertTrue(c0 - d0 <= 1 || pC - pD <= target.fullMulDiv(E.PRICE_TOL_WAD, WAD), "the bisection stopped narrow");
    }

    function _assertRefused(Curve memory c, uint256 target) internal view {
        for (uint256 side; side < 2; ++side) {
            (bool ok, uint256 x0, uint256 x1) = h.reconstruct(c.ann, c.gamma, c.d, target, side == 0);
            assertFalse(ok, "an out-of-window target fails as a value");
            assertEq(x0, 0, "with zero reserves");
            assertEq(x1, 0, "with zero reserves");
        }
    }

    function test_tryReconstruct_cornerCurvesAreOnCurveAndOnTheSolvencySide() public view {
        (uint256[3] memory anns, uint256[3] memory gammas, uint256[3] memory ds) = _grid();
        int256[9] memory offsetsBps = [int256(0), 1, -1, 500, -500, 6000, -6000, 3, -3];
        uint256 inWindow;
        uint256 outOfWindow;
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                for (uint256 k; k < 3; ++k) {
                    Curve memory c = _curve(anns[a], gammas[g], ds[k]);
                    _assertReconstructsOnTheSolvencySides(c, c.pLo);
                    _assertReconstructsOnTheSolvencySides(c, c.pHi);
                    _assertRefused(c, c.pLo - 1);
                    _assertRefused(c, c.pHi + 1);
                    uint256 spot = h.priceAt(c.ann, c.gamma, c.d, c.d / 2);
                    for (uint256 i; i < offsetsBps.length; ++i) {
                        uint256 target = uint256(int256(spot) + int256(spot) * offsetsBps[i] / int256(BPS));
                        if (target >= c.pLo && target <= c.pHi) {
                            _assertReconstructsOnTheSolvencySides(c, target);
                            ++inWindow;
                        } else {
                            _assertRefused(c, target);
                            ++outOfWindow;
                        }
                    }
                }
            }
        }
        assertEq(inWindow, 231, "the in-window grid targets");
        assertEq(outOfWindow, 12, "the grid targets past the window");
    }

    function test_tryReconstruct_atTheLiveSpotBracketsTheLiveX0() public view {
        (uint256[3] memory anns, uint256[3] memory gammas, uint256[3] memory ds) = _grid();
        uint256[3] memory shares = [uint256(2), 4, 8];
        for (uint256 a; a < 3; ++a) {
            for (uint256 g; g < 3; ++g) {
                for (uint256 k; k < 3; ++k) {
                    Curve memory c = _curve(anns[a], gammas[g], ds[k]);
                    for (uint256 s; s < shares.length; ++s) {
                        uint256 live = c.d / shares[s];
                        uint256 spot = h.priceAt(c.ann, c.gamma, c.d, live);
                        (bool okC, uint256 c0,) = h.reconstruct(c.ann, c.gamma, c.d, spot, true);
                        (bool okD, uint256 d0,) = h.reconstruct(c.ann, c.gamma, c.d, spot, false);
                        assertTrue(okC && okD, "the live spot reconstructs");
                        assertGe(c0, live, "credit x0 at or above the live x0");
                        assertLe(d0, live, "debt x0 at or below the live x0");
                        assertLe(c0 - d0, live / 1e8, "the two land within 1e-8 of the live x0");
                    }
                }
            }
        }
    }
}
