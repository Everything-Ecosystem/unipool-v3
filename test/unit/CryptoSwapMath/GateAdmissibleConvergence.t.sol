// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import {
    MAX_A,
    MAX_GAMMA,
    MAX_X,
    MIN_A,
    MIN_D,
    MIN_GAMMA,
    MIN_X,
    MIN_X_RATIO
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";

contract GateAdmissibleConvergenceHarness {
    function tryGetD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256, bool) {
        return CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256, bool) {
        return CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function limMul(uint256 gamma) external pure returns (uint256) {
        return CryptoSwapMath._limMul(gamma);
    }
}

contract CryptoSwapMathGateAdmissibleConvergenceTest is Test {
    GateAdmissibleConvergenceHarness internal harness;

    function setUp() public {
        harness = new GateAdmissibleConvergenceHarness();
    }

    /// forge-config: default.fuzz.runs = 16384
    function testFuzz_tryGetD_neverRevertsOnGateAdmissibleStates(
        uint256 ann,
        uint256 gamma,
        uint256 hi,
        uint256 ratioWad
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        hi = bound(hi, MIN_X, MAX_X);
        ratioWad = bound(ratioWad, MIN_X_RATIO, WAD);
        uint256 lo = hi * ratioWad / WAD;
        if (lo * WAD / hi < MIN_X_RATIO) {
            lo += 1;
        }
        try harness.tryGetD(ann, gamma, hi, lo) returns (uint256, bool) { }
        catch {
            assertTrue(false, "getD reverted inside the gate-admissible domain");
        }
    }

    function test_tryGetD_dustLimitCycleAboveTheKneeFailsAsAValue() public view {
        (uint256 d, bool ok) =
            harness.tryGetD(213_172_075, 144_467_139_459_463_024, 281_472_829_236_712, 79_226_349_137);
        assertFalse(ok, "a dust state is out of the D domain");
        assertEq(d, 0, "its smaller balance is under the x/D band, as a converged iterate would be");
    }

    function test_tryGetD_dustStateInsideTheBandFailsAsTheMinDValue() public view {
        uint256 hi = 1e15;
        for (uint256 r = 3e17; r <= 1e18; r += 1e17) {
            (uint256 d, bool ok) = harness.tryGetD(MAX_A, MAX_GAMMA, hi, hi * r / WAD);
            assertFalse(ok, "a dust state is out of the D domain");
            assertGt(d, 0, "inside the x/D band the solved D rides along");
            assertLt(d, MIN_D, "and sits under MIN_D");
        }
    }

    /// forge-config: default.fuzz.runs = 16384
    function testFuzz_tryGetD_dustStatesFailAsAValueAcrossTheBox(
        uint256 ann,
        uint256 gamma,
        uint256 hi,
        uint256 ratioWad
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        hi = bound(hi, MIN_X, MIN_D / 4);
        ratioWad = bound(ratioWad, MIN_X_RATIO, WAD);
        uint256 lo = hi * ratioWad / WAD;
        if (lo * WAD / hi < MIN_X_RATIO) lo += 1;
        (, bool ok) = harness.tryGetD(ann, gamma, hi, lo);
        assertFalse(ok, "every dust state fails as a value");
    }

    /// forge-config: default.fuzz.runs = 16384
    function testFuzz_tryGetD_pricedStatesAreSolvableByGetYAtBothBalances(
        uint256 ann,
        uint256 gamma,
        uint256 hi,
        uint256 ratioWad
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        hi = bound(hi, MIN_D, MAX_X);
        ratioWad = bound(ratioWad, MIN_X_RATIO, WAD);
        uint256 lo = hi * ratioWad / WAD;
        (uint256 d, bool ok) = harness.tryGetD(ann, gamma, hi, lo);
        vm.assume(ok);
        uint256 lower = 10 ** 36 / 2 / harness.limMul(gamma);
        uint256 loShare = lo * WAD / d;
        assertGe(loShare, lower, "a priced state's smaller balance clears get_y's floor");
        // within 1e-9 of the floor the two solves' own roundings decide; the band itself is asserted above
        vm.assume(loShare > lower + lower / 1e9);
        (, bool okHi) = harness.tryGetY(ann, gamma, hi, d);
        (, bool okLo) = harness.tryGetY(ann, gamma, lo, d);
        assertTrue(okHi, "get_y solves at the larger balance of a priced state");
        assertTrue(okLo, "get_y solves at the smaller balance of a priced state");
    }

    function test_tryGetD_refusesAboveTheKneeWhatGetYCannotSolve() public view {
        uint256 hi = 1_000_000e18;
        uint256 lo = 32_000e18;
        (uint256 dKnee, bool okKnee) = harness.tryGetD(MAX_A, 2e16, hi, lo);
        assertTrue(okKnee, "the 3% side prices at the knee");
        (, bool okY) = harness.tryGetY(MAX_A, 2e16, lo, dKnee);
        assertTrue(okY, "and get_y solves it there");
        (uint256 d, bool ok) = harness.tryGetD(MAX_A, MAX_GAMMA, hi, lo);
        assertFalse(ok, "at the ceiling the 3% side is under the gamma/4 floor");
        assertEq(d, 0, "refused as relative geometry, the drain orientation");
    }
}

