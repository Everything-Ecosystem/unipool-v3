// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as M } from "../../../src/libraries/UniPoolPairExecMath.sol";

contract ExecMathApplyFillEdgesTest is Test {
    function test_applyFill_aRemainderFlooringToAZeroFactorClosesTheBucket() public pure {
        (uint256 factor, bool closed) = M._applyFill(1, 1e30, 1);
        assertEq(factor, 0, "the remainder floors to a zero factor");
        assertTrue(closed, "a zero factor closes the bucket instead of stranding its remainder");

        (factor, closed) = M._applyFill(M.MIN_ENTRY_FACTOR, 1e36, 1e36 - 1e17);
        assertEq(factor, 0, "a remainder under one factor unit floors to zero at the entry floor too");
        assertTrue(closed, "and closes the bucket");
    }

    function test_applyFill_theSmallestNonzeroFactorKeepsTheBucketOpen() public pure {
        (uint256 factor, bool closed) = M._applyFill(2, 2, 1);
        assertEq(factor, 1, "half of a two-unit factor is one unit");
        assertFalse(closed, "a nonzero factor leaves the bucket open");

        (factor, closed) = M._applyFill(M.MIN_ENTRY_FACTOR, 1e36, 1e36 - 1e18);
        assertEq(factor, 1, "one factor unit survives at the entry floor");
        assertFalse(closed, "and the bucket stays open");
    }

    function test_applyFill_consumingMoreThanTheRestingClosesTheBucket() public pure {
        (uint256 factor, bool closed) = M._applyFill(RAY, 10, 11);
        assertEq(factor, 0, "one unit past the resting closes at a zero factor");
        assertTrue(closed, "one unit past the resting closes the bucket");

        (factor, closed) = M._applyFill(M.MIN_ENTRY_FACTOR, 1, type(uint256).max);
        assertEq(factor, 0, "any overshoot closes at a zero factor");
        assertTrue(closed, "any overshoot closes the bucket");
    }

    function test_applyFill_aPartialFillStrictlyLowersTheFactor() public pure {
        uint256[4] memory factors = [RAY, RAY / 3, M.RESCALE_FLOOR, M.MIN_ENTRY_FACTOR];
        uint256[4] memory restings = [uint256(1e30), 1e24, 7e18, 2];
        for (uint256 i; i < factors.length; ++i) {
            for (uint256 j; j < restings.length; ++j) {
                _assertStrictlyLower(factors[i], restings[j], 1);
                _assertStrictlyLower(factors[i], restings[j], restings[j] - 1);
            }
        }
    }

    function test_applyFill_thePostFillFactorRoundsDown() public pure {
        (uint256 factor, bool closed) = M._applyFill(RAY, 3, 1);
        assertEq(factor, 666_666_666_666_666_666_666_666_666, "two thirds of RAY, floored");
        assertFalse(closed, "a two-thirds remainder stays open");

        (factor,) = M._applyFill(RAY, 1e30, 1);
        assertEq(factor, RAY - 1, "a one-unit fill of a deep bucket floors one unit off the factor");
    }

    function _assertStrictlyLower(uint256 factor, uint256 resting, uint256 consume) internal pure {
        (uint256 next, bool closed) = M._applyFill(factor, resting, consume);
        assertLt(next, factor, "a partial fill strictly lowers the factor");
        assertEq(closed, next == 0, "a partial fill closes the bucket only at a zero factor");
    }
}
