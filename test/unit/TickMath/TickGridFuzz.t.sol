// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

abstract contract TickGridFuzzBase is Test {
    using FixedPointMathLib for uint256;

    TickGrid internal grid;
    int24 internal minTick;
    int24 internal maxTick;
    uint256 internal minPrice;

    function _lnBase() internal pure virtual returns (uint64);

    function setUp() public {
        grid = TickMath._buildGrid(_lnBase(), 10);
        minTick = TickMath._minTick(grid);
        maxTick = TickMath._maxTick(grid);
        minPrice = TickMath._minPrice(grid);
    }

    function priceAtTick(int24 tick) external view returns (uint256 price_) {
        price_ = TickMath._calcPriceAtTick(tick, grid);
    }

    function tickAtPrice(uint256 price) external view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(price, TickMath.Rounding.Down, grid);
    }

    function rangeBounds(int24 tick, TickGrid rangeGrid) external pure returns (int24 lower_, int24 upper_) {
        (lower_, upper_) = Ticks._calcTickRangeBounds(tick, rangeGrid);
    }

    function testFuzz_calcTickAtPrice_roundTripsEveryTick(int24 tick) public view {
        tick = int24(bound(tick, minTick, maxTick));
        uint256 price = TickMath._calcPriceAtTick(tick, grid);
        assertEq(TickMath._calcTickAtPrice(price, TickMath.Rounding.Down, grid), tick, "down");
        assertEq(TickMath._calcTickAtPrice(price, TickMath.Rounding.Up, grid), tick, "up");
    }

    function testFuzz_calcPriceAtTick_strictlyAscends(int24 tick) public view {
        tick = int24(bound(tick, minTick, maxTick - 1));
        assertLt(TickMath._calcPriceAtTick(tick, grid), TickMath._calcPriceAtTick(tick + 1, grid));
    }

    function testFuzz_calcTickAtPrice_roundsPerDirection(uint256 price) public view {
        price = bound(price, minPrice, TickMath.MAX_PRICE);
        int24 down = TickMath._calcTickAtPrice(price, TickMath.Rounding.Down, grid);
        int24 up = TickMath._calcTickAtPrice(price, TickMath.Rounding.Up, grid);
        assertLe(TickMath._calcPriceAtTick(down, grid), price, "down never prices above");
        if (down < maxTick) assertGt(TickMath._calcPriceAtTick(down + 1, grid), price, "down is the floor");
        if (up < maxTick) assertGe(TickMath._calcPriceAtTick(up, grid), price, "up never prices below");
        if (up > minTick) assertLt(TickMath._calcPriceAtTick(up - 1, grid), price, "up is the ceiling");
        assertTrue(up == down || up == down + 1, "the two directions differ by at most one tick");
    }

    function testFuzz_calcTickAtPrice_saturatesAtTheCeiling(uint256 price) public view {
        price = bound(price, TickMath._calcPriceAtTick(maxTick, grid), TickMath.MAX_PRICE);
        assertEq(TickMath._calcTickAtPrice(price, TickMath.Rounding.Down, grid), maxTick, "down");
        assertEq(TickMath._calcTickAtPrice(price, TickMath.Rounding.Up, grid), maxTick, "up");
    }

    function testFuzz_calcTickAtPrice_wrapperSaturatesOutsideTheDomain(uint256 price, uint256 m, bool roundUp)
        public
        view
    {
        m = bound(m, RAY, State.MAX_INTEREST_MULTIPLIER);
        int24 tick = Ticks._calcTickAtPrice(price, m, RAY, roundUp, grid);
        assertLe(tick, maxTick, "never above the ceiling sentinel");
        assertGe(tick, minTick - 1, "never below the floor sentinel");
        if (price > TickMath.MAX_PRICE.fullMulDiv(RAY, m)) {
            assertEq(tick, maxTick, "above the domain");
        } else if ((roundUp ? price.fullMulDivUp(m, RAY) : price.fullMulDiv(m, RAY)) < minPrice) {
            assertEq(tick, minTick - 1, "below the domain");
        } else {
            assertGe(tick, minTick, "inside the domain");
        }
    }

    function testFuzz_calcPriceAtTick_wrapperRoundTrips(int24 tick, bool roundUp) public view {
        tick = int24(bound(tick, minTick, maxTick));
        uint256 price = Ticks._calcPriceAtTick(tick, RAY, RAY, roundUp, grid);
        assertEq(Ticks._calcTickAtPrice(price, RAY, RAY, roundUp, grid), tick);
    }

    function testFuzz_calcTickRangeBounds_partitionsTheDomain(int24 tick, uint16 rangeSize) public view {
        rangeSize = uint16(bound(rangeSize, 1, TickMath.MAX_RANGE_SIZE));
        TickGrid sized = TickMath._buildGrid(_lnBase(), rangeSize);
        tick = int24(bound(tick, minTick, maxTick - 1));
        int24 size = int24(uint24(rangeSize));
        (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(tick, sized);
        assertLe(lower, tick, "the band starts at or below its tick");
        assertLt(tick, upper, "the band contains its tick");
        assertGe(lower, minTick, "never below the floor");
        assertLe(upper, maxTick, "never above the ceiling");
        assertLe(upper - lower, size, "at most one range wide");
        assertTrue(lower % size == 0 || lower == minTick, "aligned low edge unless clamped");
        assertTrue(upper % size == 0 || upper == maxTick, "aligned high edge unless clamped");
        (int24 lowerAtEnd, int24 upperAtEnd) = Ticks._calcTickRangeBounds(upper - 1, sized);
        assertEq(lowerAtEnd, lower, "the band's last tick shares its low edge");
        assertEq(upperAtEnd, upper, "the band's last tick shares its high edge");
    }

    function testFuzz_calcTickRangeBounds_tenTickDefault(int24 tick) public view {
        tick = int24(bound(tick, minTick, maxTick - 1));
        (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(tick, grid);
        assertTrue(lower % 10 == 0 || lower == minTick, "aligned low edge unless clamped");
        assertTrue(upper % 10 == 0 || upper == maxTick, "aligned high edge unless clamped");
        assertLe(upper - lower, 10, "at most ten ticks");
        assertTrue(lower <= tick && tick < upper, "contains its tick");
    }

    function test_calcPriceAtTick_revertsOutsideTheGrid() public {
        vm.expectRevert(TickMath.TickMathInvalidTick.selector);
        this.priceAtTick(maxTick + 1);
        vm.expectRevert(TickMath.TickMathInvalidTick.selector);
        this.priceAtTick(minTick - 1);
    }

    function test_calcTickAtPrice_revertsOutsideThePriceDomain() public {
        vm.expectRevert(TickMath.TickMathInvalidPrice.selector);
        this.tickAtPrice(minPrice - 1);
        vm.expectRevert(TickMath.TickMathInvalidPrice.selector);
        this.tickAtPrice(TickMath.MAX_PRICE + 1);
    }

    function test_calcTickRangeBounds_rejectsTheCeilingAndOutside() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        this.rangeBounds(maxTick, grid);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        this.rangeBounds(minTick - 1, grid);
    }

    function test_calcTickAtPrice_domainEdgesStayExact() public view {
        assertEq(Ticks._calcTickAtPrice(minPrice, RAY, RAY, false, grid), minTick, "minPrice is the floor");
        assertEq(Ticks._calcTickAtPrice(minPrice - 1, RAY, RAY, false, grid), minTick - 1, "below it saturates");
        assertEq(Ticks._calcTickAtPrice(TickMath.MAX_PRICE, RAY, RAY, true, grid), maxTick, "MAX_PRICE is the ceiling");
        assertEq(Ticks._calcTickAtPrice(TickMath.MAX_PRICE + 1, RAY, RAY, true, grid), maxTick, "above saturates");
    }
}

contract TickGridOnePercentFuzzTest is TickGridFuzzBase {
    function _lnBase() internal pure override returns (uint64) {
        return OnePercentGrid.LN_BASE;
    }
}

contract TickGridHalfPercentFuzzTest is TickGridFuzzBase {
    function _lnBase() internal pure override returns (uint64) {
        return 4_987_541_511_039_074;
    }
}

contract TickGridTenthPercentFuzzTest is TickGridFuzzBase {
    function _lnBase() internal pure override returns (uint64) {
        return 999_500_333_083_533;
    }
}

contract TickGridBasisPointFuzzTest is TickGridFuzzBase {
    function _lnBase() internal pure override returns (uint64) {
        return 99_995_000_333_308;
    }
}
