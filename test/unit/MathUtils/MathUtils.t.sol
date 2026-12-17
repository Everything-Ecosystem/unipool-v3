// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Math } from "@openzeppelin-contracts-5/utils/math/Math.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { MathUtils } from "../../../src/libraries/MathUtils.sol";

contract MathUtilsHarness {
    function fullMulDiv(uint128 x, uint256 y, uint256 d) external pure returns (uint256 z_) {
        z_ = MathUtils.fullMulDiv(x, y, d);
    }

    function mulDivChecked(uint128 x, uint128 y, uint256 d) external pure returns (uint128 z_) {
        z_ = MathUtils.mulDivChecked(x, y, d);
    }

    function mulDivUnchecked(uint128 x, uint128 y, uint256 d) external pure returns (uint128 z_) {
        z_ = MathUtils.mulDivUnchecked(x, y, d);
    }

    function rawSub(uint128 x, uint128 y) external pure returns (uint128 z_) {
        z_ = MathUtils.rawSub(x, y);
    }
}

contract MathUtilsTest is Test {
    uint128 internal constant MAX128 = type(uint128).max;

    MathUtilsHarness internal h;

    function setUp() public {
        h = new MathUtilsHarness();
    }

    function test_mulDivChecked_revertsAboveUint128_whileUncheckedTruncates() public {
        assertEq(h.mulDivUnchecked(MAX128, MAX128, 1), 1, "the low 128 bits of (2^128 - 1) squared");
        vm.expectRevert(SafeCastLib.Overflow.selector);
        h.mulDivChecked(MAX128, MAX128, 1);

        assertEq(h.mulDivUnchecked(1 << 127, 2, 1), 0, "2^128 truncates to zero");
        vm.expectRevert(SafeCastLib.Overflow.selector);
        h.mulDivChecked(1 << 127, 2, 1);

        assertEq(h.mulDivUnchecked(MAX128, 3, 2), uint128((uint256(MAX128) * 3 / 2) & MAX128), "one bit over the cast");
        vm.expectRevert(SafeCastLib.Overflow.selector);
        h.mulDivChecked(MAX128, 3, 2);
    }

    function test_mulDivChecked_acceptsTheLargestUint128AndFloors() public view {
        assertEq(h.mulDivChecked(MAX128, 1, 1), MAX128, "the largest result that fits");
        assertEq(h.mulDivChecked(MAX128, MAX128, MAX128), MAX128);
        assertEq(h.mulDivChecked(MAX128, 2, 2), MAX128);
        assertEq(h.mulDivChecked(7, 3, 2), 10, "floors");
        assertEq(h.mulDivChecked(1, 1, 2), 0);
        assertEq(h.mulDivChecked(0, MAX128, 1), 0);
        assertEq(h.mulDivUnchecked(7, 3, 2), 10, "the unchecked form floors alike");
        assertEq(h.mulDivUnchecked(MAX128, 1, 1), MAX128);
    }

    function test_mulDiv_zeroDivisorRevertsInAllThreeForms() public {
        vm.expectRevert(FixedPointMathLib.MulDivFailed.selector);
        h.mulDivChecked(1, 1, 0);
        vm.expectRevert(FixedPointMathLib.MulDivFailed.selector);
        h.mulDivUnchecked(1, 1, 0);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.fullMulDiv(1, 1, 0);
        vm.expectRevert(FixedPointMathLib.MulDivFailed.selector);
        h.mulDivChecked(0, 0, 0);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.fullMulDiv(0, 0, 0);
    }

    function test_fullMulDiv_floorsAProductWiderThanAWord_andRevertsWhenTheQuotientIsWider() public {
        assertEq(
            h.fullMulDiv(MAX128, type(uint256).max, 1 << 255), (1 << 129) - 3, "floor((2^128 - 1)(2^256 - 1) / 2^255)"
        );
        assertEq(h.fullMulDiv(MAX128, type(uint256).max, type(uint256).max), MAX128, "a wide product divides back");
        assertEq(h.fullMulDiv(MAX128, type(uint256).max, MAX128), type(uint256).max);
        assertEq(h.fullMulDiv(7, 3, 2), 10, "floors");
        assertEq(h.fullMulDiv(0, type(uint256).max, 1), 0);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.fullMulDiv(2, type(uint256).max, 1);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.fullMulDiv(MAX128, type(uint256).max, uint256(MAX128) - 1);
    }

    function test_rawSub_wrapsAtTwoToThe128() public view {
        assertEq(h.rawSub(0, 1), MAX128, "one under zero wraps to the largest uint128");
        assertEq(h.rawSub(5, 3), 2);
        assertEq(h.rawSub(MAX128, MAX128), 0);
        assertEq(h.rawSub(0, MAX128), 1);
        assertEq(h.rawSub(1, MAX128), 2);
        assertEq(h.rawSub(MAX128, 0), MAX128);
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_mulDiv_theCheckedFormIsTheFloorOrRevertsAndTheUncheckedFormIsItsLow128Bits(
        uint128 x,
        uint128 y,
        uint256 d
    ) public view {
        d = bound(d, 1, type(uint256).max);
        uint256 floor = Math.mulDiv(x, y, d);
        assertEq(h.mulDivUnchecked(x, y, d), uint128(floor & MAX128), "the low 128 bits of the floor");
        assertEq(h.fullMulDiv(x, y, d), floor, "the full form is the floor");
        try h.mulDivChecked(x, y, d) returns (uint128 z) {
            assertEq(z, floor, "the floor, where it fits");
            assertLe(floor, MAX128);
        } catch (bytes memory reason) {
            assertGt(floor, MAX128, "refused only where the floor does not fit");
            assertEq(bytes4(reason), SafeCastLib.Overflow.selector);
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_fullMulDiv_matchesTheWideReference(uint128 x, uint256 y, uint256 d) public view {
        (uint256 high,) = Math.mul512(x, y);
        d = bound(d, high + 1, type(uint256).max);
        assertEq(h.fullMulDiv(x, y, d), Math.mulDiv(x, y, d));
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_rawSub_isTheDifferenceModuloTwoToThe128(uint128 x, uint128 y) public view {
        uint256 expected;
        unchecked {
            expected = (uint256(x) - uint256(y)) & MAX128;
        }
        assertEq(h.rawSub(x, y), expected);
        if (x >= y) assertEq(h.rawSub(x, y), x - y, "the plain difference where there is no borrow");
    }
}
