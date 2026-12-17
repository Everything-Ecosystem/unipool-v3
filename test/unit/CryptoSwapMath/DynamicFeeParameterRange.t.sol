// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { MAX_A, MAX_GAMMA, MIN_A, MIN_D, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";

contract DynamicFeeParameterRangeHarness {
    function dynamicFee(CryptoSwapMath.CurveState memory st, uint256 i, uint256 dx) external pure returns (uint256) {
        return CryptoSwapMath._getDynamicFeePips(st, i, dx, 42_500, 85_000, 23e14);
    }
}

contract CryptoSwapMathDynamicFeeParameterRangeTest is Test {
    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant MID = 42_500;
    uint256 internal constant OUT = 85_000;

    DynamicFeeParameterRangeHarness internal h;

    function setUp() public {
        h = new DynamicFeeParameterRangeHarness();
    }

    function _state(uint256 ann, uint256 gamma, uint256 d) internal pure returns (CryptoSwapMath.CurveState memory) {
        return CryptoSwapMath.CurveState({
            ann: ann, gamma: gamma, priceScale: WAD, d: d, precision0: 1, precision1: 1, reserve0: 1e24, reserve1: 1e24
        });
    }

    function _curves() internal pure returns (uint256[2][4] memory atBound_, uint256[2][4] memory pastBound_) {
        atBound_ = [[MIN_A, GAMMA], [MAX_A, GAMMA], [ANN, MIN_GAMMA], [ANN, MAX_GAMMA]];
        pastBound_ = [[MIN_A - 1, GAMMA], [MAX_A + 1, GAMMA], [ANN, MIN_GAMMA - 1], [ANN, MAX_GAMMA + 1]];
    }

    function test_getDynamicFeePips_aCurveParameterPastItsRangeRevertsInsteadOfPricingTheFee() public {
        (uint256[2][4] memory atBound, uint256[2][4] memory pastBound) = _curves();
        for (uint256 k; k < 4; ++k) {
            uint256 fee = h.dynamicFee(_state(atBound[k][0], atBound[k][1], 2e24), 0, 1e21);
            assertGe(fee, MID, "a curve at its range edge prices the fee");
            assertLe(fee, OUT);
            for (uint256 i; i < 2; ++i) {
                vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
                h.dynamicFee(_state(pastBound[k][0], pastBound[k][1], 2e24), i, 1e21);
            }
        }
    }

    function test_getDynamicFeePips_aCorruptCurveRevertsEvenWhereThePostStateIsUnpriceable() public {
        (uint256[2][4] memory atBound, uint256[2][4] memory pastBound) = _curves();
        for (uint256 k; k < 4; ++k) {
            assertEq(
                h.dynamicFee(_state(atBound[k][0], atBound[k][1], MIN_D - 1), 0, 1e21),
                OUT,
                "an invariant under the domain prices the out fee"
            );
            assertEq(
                h.dynamicFee(_state(atBound[k][0], atBound[k][1], 2e24), 0, 1e30),
                OUT,
                "a post-state past the drift bound prices the out fee"
            );
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.dynamicFee(_state(pastBound[k][0], pastBound[k][1], MIN_D - 1), 0, 1e21);
            vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
            h.dynamicFee(_state(pastBound[k][0], pastBound[k][1], 2e24), 0, 1e30);
        }
    }
}
