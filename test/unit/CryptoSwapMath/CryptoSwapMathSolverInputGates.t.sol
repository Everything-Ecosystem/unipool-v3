// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import {
    MAX_A,
    MAX_GAMMA,
    MAX_X,
    MIN_A,
    MIN_D,
    MIN_GAMMA,
    MIN_X
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";

contract SolverInputGatesHarness {
    function tryGetD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function tryGetDSeeded(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dSeed)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDSeeded(ann, gamma, x0, x1, dSeed);
    }

    function tryGetDVerified(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dCandidate)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDVerified(ann, gamma, x0, x1, dCandidate);
    }

    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y_, bool ok_) {
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function tryGetYSeeded(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 ySeed)
        external
        pure
        returns (uint256 y_, bool ok_)
    {
        (y_, ok_) = CryptoSwapMath._tryGetYSeeded(ann, gamma, x, d, ySeed);
    }
}

contract CryptoSwapMathSolverInputGatesTest is Test {
    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant X0 = 2e24;
    uint256 internal constant X1 = 1.2e24;
    uint256 internal constant BALANCED = 1e24;
    uint256 internal constant D = 2e24;
    uint256 internal constant SMALL_SIDE = MAX_X / 100;

    SolverInputGatesHarness internal h;

    function setUp() public {
        h = new SolverInputGatesHarness();
    }

    function _atEachParameterBound() internal pure returns (uint256[2][4] memory annGamma_) {
        annGamma_ = [[MIN_A, GAMMA], [MAX_A, GAMMA], [ANN, MIN_GAMMA], [ANN, MAX_GAMMA]];
    }

    function _pastEachParameterBound() internal pure returns (uint256[2][4] memory annGamma_) {
        annGamma_ = [[MIN_A - 1, GAMMA], [MAX_A + 1, GAMMA], [ANN, MIN_GAMMA - 1], [ANN, MAX_GAMMA + 1]];
    }

    function test_tryGetD_annOrGammaOutOfRangeRevertsInvalidInput() public {
        uint256[2][4] memory bound = _atEachParameterBound();
        uint256[2][4] memory past = _pastEachParameterBound();
        for (uint256 i; i < 4; ++i) {
            (, bool ok) = h.tryGetD(bound[i][0], bound[i][1], X0, X1);
            assertTrue(ok, vm.toString(i));
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.tryGetD(past[i][0], past[i][1], X0, X1);
        }
    }

    function test_tryGetD_largestBalanceOutOfScaleRevertsInvalidInput() public {
        (uint256 d, bool ok) = h.tryGetD(ANN, GAMMA, MIN_X, MIN_X);
        assertFalse(ok);
        assertGt(d, 0);
        assertLt(d, MIN_D);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetD(ANN, GAMMA, MIN_X - 1, MIN_X - 1);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetD(ANN, GAMMA, 0, 0);

        (, ok) = h.tryGetD(ANN, GAMMA, MAX_X, SMALL_SIDE);
        assertTrue(ok);
        (, ok) = h.tryGetD(ANN, GAMMA, SMALL_SIDE, MAX_X);
        assertTrue(ok);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetD(ANN, GAMMA, MAX_X + 1, SMALL_SIDE);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetD(ANN, GAMMA, SMALL_SIDE, MAX_X + 1);
    }

    function test_tryGetDSeeded_annOrGammaOutOfRangeRevertsInvalidInputOnAWarmSeed() public {
        uint256[2][4] memory bound = _atEachParameterBound();
        uint256[2][4] memory past = _pastEachParameterBound();
        for (uint256 i; i < 4; ++i) {
            (uint256 d, bool ok) = h.tryGetDSeeded(bound[i][0], bound[i][1], X0, X1, X0 + X1);
            assertTrue(ok, vm.toString(i));
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.tryGetDSeeded(past[i][0], past[i][1], X0, X1, d);
        }
    }

    function test_tryGetDSeeded_largestBalanceOutOfScaleRevertsInvalidInputOnAWarmSeed() public {
        (uint256 d, bool ok) = h.tryGetDSeeded(ANN, GAMMA, MIN_X, MIN_X, 2 * MIN_X);
        assertFalse(ok);
        assertGt(d, 0);
        assertLt(d, MIN_D);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetDSeeded(ANN, GAMMA, MIN_X - 1, MIN_X - 1, d);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetDSeeded(ANN, GAMMA, 0, 0, d);

        (d, ok) = h.tryGetDSeeded(ANN, GAMMA, MAX_X, SMALL_SIDE, MAX_X);
        assertTrue(ok);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetDSeeded(ANN, GAMMA, MAX_X + 1, SMALL_SIDE, d);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetDSeeded(ANN, GAMMA, SMALL_SIDE, MAX_X + 1, d);
    }

    function test_tryGetDVerified_annOrGammaOutOfRangeRevertsInvalidInputOnACandidateInsideItsWindow() public {
        uint256[2][4] memory bound = _atEachParameterBound();
        uint256[2][4] memory past = _pastEachParameterBound();
        for (uint256 i; i < 4; ++i) {
            (uint256 d, bool ok) = h.tryGetDVerified(bound[i][0], bound[i][1], BALANCED, BALANCED, 2 * BALANCED + 1);
            assertTrue(ok, vm.toString(i));
            assertEq(d, 2 * BALANCED + 1, vm.toString(i));
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.tryGetDVerified(past[i][0], past[i][1], BALANCED, BALANCED, 2 * BALANCED + 1);
        }
    }

    function test_tryGetDVerified_largestBalanceOutOfScaleRevertsInvalidInputOnACandidateInsideItsWindow() public {
        (uint256 d, bool ok) = h.tryGetDVerified(ANN, GAMMA, MIN_X, MIN_X, 2 * MIN_X + 1);
        assertFalse(ok);
        assertEq(d, 2 * MIN_X + 1);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetDVerified(ANN, GAMMA, MIN_X - 1, MIN_X - 1, 2 * MIN_X - 1);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetDVerified(ANN, GAMMA, 0, 0, 1);

        (uint256 dCold,) = h.tryGetD(ANN, GAMMA, MAX_X, SMALL_SIDE);
        (d, ok) = h.tryGetDVerified(ANN, GAMMA, MAX_X, SMALL_SIDE, dCold + 1);
        assertTrue(ok);
        assertEq(d, dCold + 1);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetDVerified(ANN, GAMMA, MAX_X + 1, SMALL_SIDE, dCold + 1);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.tryGetDVerified(ANN, GAMMA, SMALL_SIDE, MAX_X + 1, dCold + 1);
    }

    function test_tryGetY_annOrGammaOutOfRangeRevertsInvalidInput() public {
        uint256[2][4] memory bound = _atEachParameterBound();
        uint256[2][4] memory past = _pastEachParameterBound();
        for (uint256 i; i < 4; ++i) {
            (, bool ok) = h.tryGetY(bound[i][0], bound[i][1], X1, D);
            assertTrue(ok, vm.toString(i));
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.tryGetY(past[i][0], past[i][1], X1, D);
        }
    }

    function test_tryGetYSeeded_annOrGammaOutOfRangeRevertsInvalidInputOnAWarmSeed() public {
        uint256[2][4] memory bound = _atEachParameterBound();
        uint256[2][4] memory past = _pastEachParameterBound();
        for (uint256 i; i < 4; ++i) {
            (uint256 y, bool ok) = h.tryGetYSeeded(bound[i][0], bound[i][1], X1, D, D / 2);
            assertTrue(ok, vm.toString(i));
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.tryGetYSeeded(past[i][0], past[i][1], X1, D, y);
        }
    }
}
