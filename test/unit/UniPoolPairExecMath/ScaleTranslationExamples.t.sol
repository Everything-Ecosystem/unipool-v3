// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as M } from "../../../src/libraries/UniPoolPairExecMath.sol";

contract ScaleTranslationExamplesTest is Test {
    uint256 internal constant MAX_NORM = uint256(type(uint128).max) * (RAY / M.MIN_ENTRY_FACTOR);

    function _norms(uint256 lag) internal pure returns (uint256[6] memory norms_) {
        uint256 unit = M.SCALE_STEP ** lag;
        norms_ = [1, unit - 1, unit, 3 * unit + unit - 1, 123_456_789_123_456_789_123_456_789_123_456_789, MAX_NORM];
    }

    function test_translate_isTheFlooredQuotientAtEveryLagUnderTheBound() public pure {
        for (uint256 lag = 1; lag < M.MAX_SCALE_LAG; ++lag) {
            uint256 unit = M.SCALE_STEP ** lag;
            uint256[6] memory norms = _norms(lag);
            for (uint256 k; k < norms.length; ++k) {
                assertEq(M._translate(norms[k], lag), norms[k] / unit, "the translation is not the floored quotient");
            }
            assertEq(M._translate(unit - 1, lag), 0, "a norm under one translated unit floors to zero");
            assertEq(M._translate(unit, lag), 1, "one translated unit translates to one");
            assertEq(M._translate(3 * unit + unit - 1, lag), 3, "the remainder under one unit is floored away");
        }
    }

    function test_translate_aLagOfZeroIsTheIdentity() public pure {
        uint256[6] memory norms = _norms(1);
        for (uint256 k; k < norms.length; ++k) {
            assertEq(M._translate(norms[k], 0), norms[k], "a zero lag changed the norm");
        }
    }

    function test_translate_everyNormVanishesFromTheLagBoundOn() public pure {
        assertEq(M._translate(MAX_NORM, M.MAX_SCALE_LAG), 0, "the largest norm survived the lag bound");
        assertEq(M._translate(MAX_NORM, M.MAX_SCALE_LAG + 1), 0, "the largest norm survived past the lag bound");
        assertGt(M._translate(MAX_NORM, M.MAX_SCALE_LAG - 1), 0, "the largest norm vanished one lag early");
    }

    function test_translate_membersFlooredApartNeverOutweighTheirAggregate() public pure {
        for (uint256 lag = 1; lag < M.MAX_SCALE_LAG; ++lag) {
            uint256 unit = M.SCALE_STEP ** lag;
            assertEq(M._translate(1, lag) + M._translate(1, lag), 0, "two dust members translate to nothing");
            assertEq(M._translate(unit - 1, lag) + M._translate(unit - 1, lag), 0, "two sub-unit members to nothing");
            assertEq(M._translate(2 * unit - 2, lag), 1, "while their aggregate keeps one unit");
            assertEq(
                M._translate(unit, lag) + M._translate(2 * unit, lag),
                M._translate(3 * unit, lag),
                "whole-unit members translate exactly as their aggregate"
            );
            uint256[6] memory norms = _norms(lag);
            for (uint256 a; a < norms.length - 1; ++a) {
                for (uint256 b; b < norms.length - 1; ++b) {
                    assertLe(
                        M._translate(norms[a], lag) + M._translate(norms[b], lag),
                        M._translate(norms[a] + norms[b], lag),
                        "members translated apart outweigh their translated aggregate"
                    );
                }
            }
        }
    }
}
