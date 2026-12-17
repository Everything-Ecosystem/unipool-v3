// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_GAMMA, MAX_GAMMA_SMALL, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { BigSign } from "../../utils/BigSign.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";

contract VerifiedCheckpointHarness {
    function cold(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function verified(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dCandidate)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDVerified(ann, gamma, x0, x1, dCandidate);
    }

    function dWithin(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d, uint256 below, uint256 above)
        external
        pure
        returns (bool within_)
    {
        within_ = CryptoSwapMath._dWithin(ann, gamma, x0, x1, d, below, above);
    }

    function y(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_, bool ok_) {
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function yWithin(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 solved, uint256 below, uint256 above)
        external
        pure
        returns (bool within_)
    {
        within_ = CryptoSwapMath._yWithin(ann, gamma, x, d, solved, below, above);
    }
}

contract CryptoSwapMathVerifiedCheckpointTest is Test {
    VerifiedCheckpointHarness internal h;

    function setUp() public {
        h = new VerifiedCheckpointHarness();
    }

    function _curves() internal pure returns (uint256[2][7] memory curves_) {
        curves_ = [
            [MIN_A, MIN_GAMMA],
            [MIN_A, MAX_GAMMA],
            [MAX_A, MIN_GAMMA],
            [MAX_A, MAX_GAMMA],
            [MIN_A, MAX_GAMMA_SMALL],
            [MAX_A, MAX_GAMMA_SMALL],
            [uint256(DefaultPairConfig.ANN), uint256(DefaultPairConfig.GAMMA)]
        ];
    }

    function _states() internal pure returns (uint256[2][5] memory states_) {
        states_ = [
            [uint256(2e24), 12e23],
            [uint256(1e24), 1e24],
            [uint256(3e23), 1e24],
            [uint256(5e31), 4e31],
            [uint256(3e17), 2e17]
        ];
    }

    function _dWindow(uint256 d) internal pure returns (uint256 window_) {
        window_ = (d >> 60) + 16;
    }

    function _yWindow(uint256 x, uint256 d, uint256 solved) internal pure returns (uint256 window_) {
        window_ = (FixedPointMathLib.max(FixedPointMathLib.max(x, d), solved) >> 50) + 256;
    }

    function _assertInsideTheWindowOfTheExactRoot(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d)
        internal
        pure
    {
        uint256 window = _dWindow(d);
        assertLe(BigSign.signF(ann, gamma, x0, x1, d + window), 0, "the exact root is not above the window");
        assertGe(BigSign.signF(ann, gamma, x0, x1, d - window), 0, "the exact root is not under the window");
    }

    function test_tryGetDVerified_servesTheColdSolveAndItsNeighbourAsTheyAre() public view {
        uint256[2][7] memory curves = _curves();
        uint256[2][5] memory states = _states();
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) =
                    (curves[i][0], curves[i][1], states[k][0], states[k][1]);
                (uint256 dCold, bool okCold) = h.cold(ann, gamma, x0, x1);
                assertTrue(okCold, "the state prices");
                _assertInsideTheWindowOfTheExactRoot(ann, gamma, x0, x1, dCold);

                (uint256 d, bool ok) = h.verified(ann, gamma, x0, x1, dCold);
                assertTrue(ok);
                assertEq(d, dCold, "the cold solve is served from itself");
                (d, ok) = h.verified(ann, gamma, x1, x0, dCold);
                assertTrue(ok);
                assertEq(d, dCold, "in either order of the balances");
                (d, ok) = h.verified(ann, gamma, x0, x1, dCold + 1);
                assertTrue(ok);
                assertEq(d, dCold + 1, "a checkpoint one wei off is served as it is, not re-solved");
                _assertInsideTheWindowOfTheExactRoot(ann, gamma, x0, x1, dCold + 1);
            }
        }
    }

    function test_tryGetDVerified_solvesColdOnACheckpointOutsideTheWindow() public view {
        uint256[2][7] memory curves = _curves();
        uint256[2][5] memory states = _states();
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) =
                    (curves[i][0], curves[i][1], states[k][0], states[k][1]);
                (uint256 dCold,) = h.cold(ann, gamma, x0, x1);
                uint256[8] memory stale = [
                    dCold + dCold / 1e9 + 1,
                    dCold - dCold / 1e9 - 1,
                    dCold + 8 * _dWindow(dCold),
                    dCold - 8 * _dWindow(dCold),
                    1,
                    type(uint128).max,
                    1 << 128,
                    2 * (x0 + x1)
                ];
                for (uint256 s; s < stale.length; ++s) {
                    (uint256 d, bool ok) = h.verified(ann, gamma, x0, x1, stale[s]);
                    assertTrue(ok);
                    assertEq(d, dCold, "a stale checkpoint returns exactly the cold solve");
                }
                (uint256 zero, bool okZero) = h.verified(ann, gamma, x0, x1, 0);
                assertTrue(okZero);
                assertEq(zero, dCold, "no checkpoint is the cold solve");
            }
        }
    }

    function test_tryGetDVerified_keepsTheFailureValuesOfTheColdSolveWhateverTheCheckpoint() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            (uint256 ann, uint256 gamma) = (curves[i][0], curves[i][1]);
            uint256[4] memory candidates = [uint256(1), 1e24, 2e12, 1e24 + 1];
            for (uint256 s; s < candidates.length; ++s) {
                (uint256 d, bool ok) = h.verified(ann, gamma, 1e24, 1, candidates[s]);
                assertFalse(ok, "out of ratio");
                assertEq(d, 0, "relative geometry fails as zero");
            }

            (uint256 dust, bool okDust) = h.cold(ann, gamma, 4e16, 3e16);
            assertFalse(okDust);
            (uint256 served, bool okServed) = h.verified(ann, gamma, 4e16, 3e16, dust);
            assertFalse(okServed, "under the domain of D");
            assertEq(served, dust, "the solved value rides along from the checkpoint");
            (served, okServed) = h.verified(ann, gamma, 4e16, 3e16, dust + 1);
            assertFalse(okServed);
            assertTrue(served == dust + 1 || served == dust, "served as it is, or the cold failure value");
            (served, okServed) = h.verified(ann, gamma, 4e16, 3e16, 2 * dust);
            assertFalse(okServed);
            assertEq(served, dust, "a stale one returns the cold failure value");
        }
    }

    function test_tryGetDVerified_aboveTheKneeAStateTheBandRefusesFailsAsZeroWhateverTheCheckpoint() public view {
        (uint256 dKnee, bool okKnee) = h.cold(MAX_A, MAX_GAMMA_SMALL, 1e24, 32e21);
        assertTrue(okKnee, "premise: the 3% side prices at the knee");
        uint256[5] memory candidates = [uint256(1), dKnee, dKnee + 1, 1e24 + 32e21, 2 * FixedPointMathLib.sqrt(32e45)];
        for (uint256 s; s < candidates.length; ++s) {
            (uint256 d, bool ok) = h.verified(MAX_A, MAX_GAMMA, 1e24, 32e21, candidates[s]);
            assertFalse(ok, "at the ceiling the 3% side is under the band");
            assertEq(d, 0, "relative geometry fails as zero");
        }
    }

    function test_dWithin_acceptsTheColdSolveInItsWindowAndNothingFourWindowsAway() public view {
        uint256[2][7] memory curves = _curves();
        uint256[2][5] memory states = _states();
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) =
                    (curves[i][0], curves[i][1], states[k][0], states[k][1]);
                (uint256 dCold,) = h.cold(ann, gamma, x0, x1);
                uint256 window = _dWindow(dCold);
                assertTrue(h.dWithin(ann, gamma, x0, x1, dCold, window, window), "the cold solve sits in its window");
                assertFalse(h.dWithin(ann, gamma, x0, x1, dCold + 4 * window, window, window), "four windows above");
                assertFalse(h.dWithin(ann, gamma, x0, x1, dCold - 4 * window, window, window), "four windows under");
                assertFalse(h.dWithin(ann, gamma, x0, x1, dCold + 4 * window, 0, 2 * window), "a one-sided window");
                assertFalse(h.dWithin(ann, gamma, x0, x1, dCold - 4 * window, 2 * window, 0), "on either side");
            }
        }
    }

    function test_dWithin_whatItAcceptsTheExactSignOfTheInvariantConfirms() public view {
        uint256[2][7] memory curves = _curves();
        uint256[2][5] memory states = _states();
        uint256 accepted;
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                (uint256 ann, uint256 gamma, uint256 x0, uint256 x1) =
                    (curves[i][0], curves[i][1], states[k][0], states[k][1]);
                (uint256 dCold,) = h.cold(ann, gamma, x0, x1);
                uint256 window = _dWindow(dCold);
                for (uint256 step; step < 7; ++step) {
                    uint256 d = dCold + step * window - 3 * window;
                    uint256[2][3] memory sides = [[window, window], [4 * window, 0], [uint256(0), 4 * window]];
                    for (uint256 s; s < sides.length; ++s) {
                        if (!h.dWithin(ann, gamma, x0, x1, d, sides[s][0], sides[s][1])) continue;
                        ++accepted;
                        assertLe(BigSign.signF(ann, gamma, x0, x1, d + sides[s][0]), 0, "the root is not above");
                        assertGe(BigSign.signF(ann, gamma, x0, x1, d - sides[s][1]), 0, "the root is not under");
                    }
                }
            }
        }
        assertGe(accepted, 35, "the sweep was accepted at least once per state");
    }

    function test_yWithin_acceptsTheColdBalanceInItsWindowAndNothingFourWindowsAway() public view {
        uint256[2][7] memory curves = _curves();
        uint256[2][5] memory states = _states();
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                (uint256 ann, uint256 gamma) = (curves[i][0], curves[i][1]);
                (uint256 d,) = h.cold(ann, gamma, states[k][0], states[k][1]);
                uint256 x = states[k][0] + states[k][0] / 10;
                (uint256 solved, bool ok) = h.y(ann, gamma, x, d);
                assertTrue(ok, "the grown balance solves");
                uint256 window = _yWindow(x, d, solved);
                assertTrue(h.yWithin(ann, gamma, x, d, solved, window, window), "the cold balance sits in its window");
                assertGe(BigSign.signF(ann, gamma, x, solved + window, d), 0, "the exact balance is not above it");
                assertLe(BigSign.signF(ann, gamma, x, solved - window, d), 0, "the exact balance is not under it");
                assertFalse(h.yWithin(ann, gamma, x, d, solved + 4 * window, window, window), "four windows above");
                assertFalse(h.yWithin(ann, gamma, x, d, solved - 4 * window, window, window), "four windows under");
            }
        }
    }
}
