// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolPairSupplyIndex as S } from "../../../src/libraries/UniPoolPairSupplyIndex.sol";

contract CashedInterestCutRoundingTest is Test {
    function test_cashedInterestCut_partialRepayRealizesTheCeiledProRataSlice() public pure {
        assertEq(S._cashedInterestCut(1, 1, 3), 1, "a third of a one-unit cut realizes the whole unit, not zero");
        assertEq(S._cashedInterestCut(2, 5, 7), 2, "ten sevenths realize two units, not one");
        assertEq(
            S._cashedInterestCut(1e18, 15e16 + 1, 3e18),
            5e16 + 1,
            "a third of the unpaid realizes a third of the cut, rounded up"
        );
    }

    function test_cashedInterestCut_exactProRataSliceIsNotRoundedFurther() public pure {
        assertEq(S._cashedInterestCut(3, 6, 9), 2, "an exact third stays the third");
        assertEq(S._cashedInterestCut(7, 3, 7), 3, "clearing the whole unpaid realizes the whole cut");
    }

    function test_cashedInterestCut_noCashRealizesNothing() public pure {
        assertEq(S._cashedInterestCut(0, 5, 7), 0, "no interest cash");
        assertEq(S._cashedInterestCut(0, 0, 0), 0, "no interest cash and nothing unpaid");
    }

    function test_cashedInterestCut_noUnpaidInterestRealizesNothing() public pure {
        assertEq(S._cashedInterestCut(3, 5, 0), 0, "nothing unpaid: no slice, and no division by zero");
        assertEq(S._cashedInterestCut(type(uint256).max, type(uint256).max, 0), 0, "at any cash or cut");
    }

    function test_cashedInterestCut_neverRealizesMoreThanTheArrivingCash() public pure {
        assertEq(S._cashedInterestCut(1, 5, 3), 1, "a cut above the unpaid is cashed at most one unit per unit paid");
    }

    function test_cashedInterestCut_neverRealizesMoreThanTheTrackedCut() public pure {
        assertEq(S._cashedInterestCut(5, 2, 3), 2, "cash above the unpaid realizes at most the tracked cut");
    }
}
