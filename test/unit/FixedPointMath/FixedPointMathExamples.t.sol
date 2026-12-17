// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Math } from "@openzeppelin-contracts-5/utils/math/Math.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

contract FixedPointMathExamplesTest is Test {
    uint256 internal constant MAX = type(uint256).max;

    function fullMulDivOf(uint256 x, uint256 y, uint256 d) external pure returns (uint256 z_) {
        z_ = FixedPointMathLib.fullMulDiv(x, y, d);
    }

    function fullMulDivUpOf(uint256 x, uint256 y, uint256 d) external pure returns (uint256 z_) {
        z_ = FixedPointMathLib.fullMulDivUp(x, y, d);
    }

    function _wideOperands() internal pure returns (uint256[3][4] memory operands_) {
        operands_ = [
            [(uint256(1) << 200) + 123, (uint256(1) << 180) + 456, (uint256(1) << 130) + 789],
            [MAX, MAX, MAX],
            [uint256(1) << 255, uint256(1) << 255, (uint256(1) << 254) + 1],
            [MAX - 1, (uint256(1) << 128) + 1, (uint256(1) << 129) + 5]
        ];
    }

    function test_fullMulDiv_matchesOpenZeppelinOnProductsWiderThanAWord() public pure {
        uint256[3][4] memory operands = _wideOperands();
        for (uint256 i; i < operands.length; ++i) {
            (uint256 x, uint256 y, uint256 d) = (operands[i][0], operands[i][1], operands[i][2]);
            (uint256 high,) = Math.mul512(x, y);
            assertGt(high, 0, "premise: the product is wider than a word");
            assertEq(FixedPointMathLib.fullMulDiv(x, y, d), Math.mulDiv(x, y, d));
        }
        assertEq(FixedPointMathLib.fullMulDiv(MAX, MAX, MAX), MAX);
        assertEq(FixedPointMathLib.fullMulDiv(1 << 255, 1 << 255, (1 << 254) + 1), MAX - 3, "floors a remainder of 4");
    }

    function test_fullMulDivUp_matchesOpenZeppelinsCeilingOnProductsWiderThanAWord() public pure {
        uint256[3][4] memory operands = _wideOperands();
        for (uint256 i; i < operands.length; ++i) {
            (uint256 x, uint256 y, uint256 d) = (operands[i][0], operands[i][1], operands[i][2]);
            assertEq(FixedPointMathLib.fullMulDivUp(x, y, d), Math.mulDiv(x, y, d, Math.Rounding.Ceil));
        }
        assertEq(FixedPointMathLib.fullMulDivUp(MAX, MAX, MAX), MAX, "an exact quotient is not raised");
        assertEq(FixedPointMathLib.fullMulDivUp(1 << 255, 1 << 255, (1 << 254) + 1), MAX - 2, "a remainder raises it");
    }

    function test_fullMulDiv_revertsWhenTheQuotientIsWiderThanAWord() public {
        uint256[3][4] memory overflowing = [
            [uint256(1) << 255, uint256(1) << 255, uint256(1) << 254],
            [MAX, 2, 1],
            [MAX, MAX, MAX - 1],
            [uint256(1) << 128, uint256(1) << 128, 1]
        ];
        for (uint256 i; i < overflowing.length; ++i) {
            vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
            this.fullMulDivOf(overflowing[i][0], overflowing[i][1], overflowing[i][2]);
            vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
            this.fullMulDivUpOf(overflowing[i][0], overflowing[i][1], overflowing[i][2]);
        }
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        this.fullMulDivOf(1, 1, 0);
    }

    function test_fullMulDivUp_revertsWhenOnlyTheCeilingIsWiderThanAWord() public {
        uint256 x = (uint256(1) << 192) - 1;
        uint256 y = (uint256(1) << 192) + 1;
        uint256 d = uint256(1) << 128;
        assertEq(this.fullMulDivOf(x, y, d), MAX, "the floor is the largest word");
        assertTrue(mulmod(x, y, d) != 0, "premise: with a remainder");
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        this.fullMulDivUpOf(x, y, d);
    }

    function test_sqrt_isTheFloorSquareRootAndMatchesOpenZeppelin() public pure {
        uint256[9] memory values = [
            uint256(0),
            1,
            2,
            1e36,
            1e36 - 1,
            ((uint256(1) << 64) + 13) * ((uint256(1) << 64) + 13) - 1,
            uint256(type(uint128).max) * type(uint128).max,
            MAX - 1,
            MAX
        ];
        for (uint256 i; i < values.length; ++i) {
            uint256 root = FixedPointMathLib.sqrt(values[i]);
            assertEq(root, Math.sqrt(values[i]));
            assertLe(root * root, values[i], "never above the root");
            if (root < type(uint128).max) assertGt((root + 1) * (root + 1), values[i], "and the largest such integer");
        }
        assertEq(FixedPointMathLib.sqrt(1e36), 1e18, "exact on a perfect square");
        assertEq(FixedPointMathLib.sqrt(1e36 - 1), 1e18 - 1, "and floors one under it");
        assertEq(FixedPointMathLib.sqrt(MAX), type(uint128).max);
        assertEq(FixedPointMathLib.sqrt(2), 1);
    }

    function test_saturatingMul_isTheProductOrTheLargestWord() public pure {
        assertEq(FixedPointMathLib.saturatingMul(1 << 128, (1 << 128) - 1), MAX - type(uint128).max, "the product");
        assertEq(FixedPointMathLib.saturatingMul(1 << 128, 1 << 128), MAX, "saturates one past the largest word");
        assertEq(FixedPointMathLib.saturatingMul(2, MAX / 2), MAX - 1, "the last product that fits");
        assertEq(FixedPointMathLib.saturatingMul(2, MAX / 2 + 1), MAX, "the first that does not");
        assertEq(FixedPointMathLib.saturatingMul(MAX, 1), MAX);
        assertEq(FixedPointMathLib.saturatingMul(MAX, MAX), MAX);
        assertEq(FixedPointMathLib.saturatingMul(0, MAX), 0);
        assertEq(FixedPointMathLib.saturatingMul(MAX, 0), 0);
        assertEq(FixedPointMathLib.saturatingMul(5.78e76, 1e12), MAX, "a tick price widened by twelve decimals");
    }
}
