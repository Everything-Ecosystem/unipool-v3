// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

contract TicksRangeBoundsExamplesTest is Test {
    int24 internal constant MIN = OnePercentGrid.MIN_TICK;
    int24 internal constant MAX = OnePercentGrid.MAX_TICK;

    function withRangeSize(uint16 size) external pure returns (TickGrid grid_) {
        grid_ = TickMath._withRangeSize(OnePercentGrid.GRID, size);
    }

    function _assertBounds(uint16 size, int24 tick, int24 lower, int24 upper) internal pure {
        (int24 gotLower, int24 gotUpper) =
            Ticks._calcTickRangeBounds(tick, TickMath._withRangeSize(OnePercentGrid.GRID, size));
        assertEq(
            gotLower, lower, string.concat("lower bound of tick ", vm.toString(tick), " at size ", vm.toString(size))
        );
        assertEq(
            gotUpper, upper, string.concat("upper bound of tick ", vm.toString(tick), " at size ", vm.toString(size))
        );
    }

    function test_calcTickRangeBounds_tenTickRangesOnBothSidesOfZero() public pure {
        assertEq(TickMath._rangeSize(OnePercentGrid.GRID), 10, "the default grid's range size");
        _assertBounds(10, 0, 0, 10);
        _assertBounds(10, 9, 0, 10);
        _assertBounds(10, 10, 10, 20);
        _assertBounds(10, -1, -10, 0);
        _assertBounds(10, -9, -10, 0);
        _assertBounds(10, -10, -10, 0);
        _assertBounds(10, -11, -20, -10);
        _assertBounds(10, -20, -20, -10);
    }

    function test_calcTickRangeBounds_tenTickRangesClampAtTheGridEdges() public pure {
        _assertBounds(10, MIN, MIN, -3700);
        _assertBounds(10, MIN + 1, MIN, -3700);
        _assertBounds(10, MIN + 2, -3700, -3690);
        _assertBounds(10, MIN + 3, -3700, -3690);
        _assertBounds(10, MAX - 1, 13_590, MAX);
        _assertBounds(10, 13_590, 13_590, MAX);
        _assertBounds(10, 13_589, 13_580, 13_590);
    }

    function test_calcTickRangeBounds_oneTickRangesHoldTheirTickAlone() public pure {
        _assertBounds(1, 0, 0, 1);
        _assertBounds(1, 9, 9, 10);
        _assertBounds(1, 10, 10, 11);
        _assertBounds(1, -1, -1, 0);
        _assertBounds(1, -10, -10, -9);
        _assertBounds(1, -11, -11, -10);
        _assertBounds(1, MIN, MIN, MIN + 1);
        _assertBounds(1, MIN + 1, MIN + 1, MIN + 2);
        _assertBounds(1, MAX - 1, MAX - 1, MAX);
    }

    function test_calcTickRangeBounds_widestRangesOnBothSidesOfZeroAndAtTheClamps() public {
        _assertBounds(255, 0, 0, 255);
        _assertBounds(255, 9, 0, 255);
        _assertBounds(255, 10, 0, 255);
        _assertBounds(255, 254, 0, 255);
        _assertBounds(255, 255, 255, 510);
        _assertBounds(255, -1, -255, 0);
        _assertBounds(255, -10, -255, 0);
        _assertBounds(255, -11, -255, 0);
        _assertBounds(255, -255, -255, 0);
        _assertBounds(255, -256, -510, -255);
        _assertBounds(255, MIN, MIN, -3570);
        _assertBounds(255, MIN + 1, MIN, -3570);
        _assertBounds(255, -3570, -3570, -3315);
        _assertBounds(255, MAX - 1, 13_515, MAX);
        _assertBounds(255, 13_514, 13_260, 13_515);
        assertEq(TickMath.MAX_RANGE_SIZE, 255, "the widest range a grid takes");
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.withRangeSize(256);
    }
}
