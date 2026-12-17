// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Math } from "@openzeppelin-contracts-5/utils/math/Math.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

contract FixedPointMathReferenceTest is Test {
    function testFuzz_sqrt_isTheFloorSquareRoot(uint256 x) public pure {
        uint256 r = FixedPointMathLib.sqrt(x);
        assertLe(r, type(uint128).max);
        assertLe(r * r, x);
        if (r < type(uint128).max) assertGt((r + 1) * (r + 1), x);
    }

    function testFuzz_sqrt_matchesOpenZeppelin(uint256 x) public pure {
        assertEq(FixedPointMathLib.sqrt(x), Math.sqrt(x));
    }

    function testFuzz_sqrt_isExactAtAPerfectSquareAndFloorsJustBelowIt(uint128 r) public pure {
        uint256 square = uint256(r) * r;
        assertEq(FixedPointMathLib.sqrt(square), r);
        if (r > 0) assertEq(FixedPointMathLib.sqrt(square - 1), uint256(r) - 1);
    }

    function testFuzz_saturatingMul_isTheProductOrTheMax(uint256 x, uint256 y) public pure {
        uint256 z = FixedPointMathLib.saturatingMul(x, y);
        if (x == 0 || y <= type(uint256).max / x) assertEq(z, x * y);
        else assertEq(z, type(uint256).max);
    }

    function testFuzz_saturatingMul_saturatesExactlyPastTheMax(uint256 x) public pure {
        x = bound(x, 2, type(uint256).max);
        uint256 y = type(uint256).max / x;
        assertEq(FixedPointMathLib.saturatingMul(x, y), x * y);
        assertEq(FixedPointMathLib.saturatingMul(x, y + 1), type(uint256).max);
    }

    function fullMulDivOf(uint256 x, uint256 y, uint256 d) external pure returns (uint256 z_) {
        z_ = FixedPointMathLib.fullMulDiv(x, y, d);
    }

    function fullMulDivUpOf(uint256 x, uint256 y, uint256 d) external pure returns (uint256 z_) {
        z_ = FixedPointMathLib.fullMulDivUp(x, y, d);
    }

    function testFuzz_fullMulDiv_matchesOpenZeppelinOnTheWidePath(uint256 x, uint256 y, uint256 d) public pure {
        x = bound(x, 1 << 128, type(uint256).max);
        y = bound(y, 1 << 128, type(uint256).max);
        (uint256 high,) = Math.mul512(x, y);
        d = bound(d, high + 1, type(uint256).max);
        assertEq(FixedPointMathLib.fullMulDiv(x, y, d), Math.mulDiv(x, y, d));
    }

    function testFuzz_fullMulDivUp_matchesOpenZeppelinOnTheWidePath(uint256 x, uint256 y, uint256 d) public pure {
        x = bound(x, 1 << 128, type(uint256).max);
        y = bound(y, 1 << 128, type(uint256).max);
        (uint256 high,) = Math.mul512(x, y);
        d = bound(d, high + 1, type(uint256).max);
        vm.assume(Math.mulDiv(x, y, d) < type(uint256).max || mulmod(x, y, d) == 0);
        assertEq(FixedPointMathLib.fullMulDivUp(x, y, d), Math.mulDiv(x, y, d, Math.Rounding.Ceil));
    }

    function testFuzz_fullMulDiv_revertsWhenTheQuotientOverflows(uint256 x, uint256 y, uint256 d) public {
        x = bound(x, 1 << 128, type(uint256).max);
        y = bound(y, 1 << 128, type(uint256).max);
        (uint256 high,) = Math.mul512(x, y);
        d = bound(d, 0, high);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        this.fullMulDivOf(x, y, d);
    }

    function testFuzz_fullMulDivUp_revertsWhenTheCeilingOverflows(uint256 x, uint256 y) public {
        x = bound(x, type(uint256).max - (1 << 200), type(uint256).max - 1);
        y = bound(y, type(uint256).max - (1 << 200), type(uint256).max - 1);
        (uint256 high,) = Math.mul512(x, y);
        uint256 d = Math.mulDiv(x, y, type(uint256).max);
        vm.assume(d > high);
        vm.assume(Math.mulDiv(x, y, d) == type(uint256).max && mulmod(x, y, d) != 0);
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        this.fullMulDivUpOf(x, y, d);
    }
}
