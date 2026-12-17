// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { MAX_A, MAX_D, MAX_ITER, MIN_GAMMA, MIN_X_RATIO } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";

contract ConvergenceHeadroomHarness {
    function tryGetDGas(uint256 ann, uint256 gamma, uint256 x0, uint256 x1)
        external
        view
        returns (uint256 d_, bool ok_, uint256 gas_)
    {
        uint256 before = gasleft();
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
        gas_ = before - gasleft();
    }

    function tryGetYGas(uint256 ann, uint256 gamma, uint256 x, uint256 d)
        external
        view
        returns (uint256 y_, bool ok_, uint256 gas_)
    {
        uint256 before = gasleft();
        (y_, ok_) = CryptoSwapMath._tryGetY(ann, gamma, x, d);
        gas_ = before - gasleft();
    }
}

contract CryptoSwapMathConvergenceHeadroomTest is Test {
    uint256 internal constant HI = 1e24;
    uint256 internal constant D = 2e24;

    ConvergenceHeadroomHarness internal h;

    function setUp() public {
        h = new ConvergenceHeadroomHarness();
    }

    function test_tryGetD_theSlowestSolveOfTheBoxEndsUnderAQuarterOfTheIterationCap() public view {
        (uint256 d, bool ok, uint256 oneStep) = h.tryGetDGas(MAX_A, MIN_GAMMA, MAX_D / 2, MAX_D / 2);
        assertTrue(ok);
        assertEq(d, MAX_D, "premise: a balanced state settles on its first step");

        uint256 floorSide = HI * MIN_X_RATIO / WAD;
        uint256 slowest;
        (d, ok, slowest) = h.tryGetDGas(MAX_A, MIN_GAMMA, HI, floorSide);
        assertFalse(ok, "the flattest curve on the ratio floor is refused by the band");
        assertEq(d, 0, "as relative geometry, never as a revert");
        assertGt(slowest, oneStep * 8, "premise: the solve iterates well past its first step");
        assertLt(slowest, oneStep * (MAX_ITER / 4), "the slowest settled solve is far from the iteration cap");
    }

    function test_tryGetY_theSlowestSolveOfTheBoxEndsUnderAQuarterOfTheIterationCap() public view {
        (uint256 y, bool ok, uint256 oneStep) = h.tryGetYGas(MAX_A, MIN_GAMMA, D / 2, D);
        assertTrue(ok);
        assertEq(y, D / 2, "premise: a balanced state settles at once");

        uint256 slowest;
        (y, ok, slowest) = h.tryGetYGas(MAX_A, MIN_GAMMA, D / 200, D);
        assertTrue(ok, "the flattest curve on the drift floor solves");
        assertGt(y, D, "the solved balance is the far side of the peg");
        assertGt(slowest, oneStep * 8, "premise: the solve iterates well past its first step");
        assertLt(slowest, oneStep * (MAX_ITER / 4), "the slowest solve is far from the iteration cap");
    }
}
