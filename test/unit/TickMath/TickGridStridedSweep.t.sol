// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

abstract contract TickGridStridedSweepBase is Test {
    int24 internal constant SWEPT_TICKS = 2500;
    int24 internal constant DENSE_WINDOW = 48;

    TickGrid internal grid;
    int24 internal minTick;
    int24 internal maxTick;
    int256 internal lnBase;

    struct Corrections {
        uint256 raisedOnATickPrice;
        uint256 loweredUnderATickPrice;
        uint256 checked;
    }

    function _lnBase() internal pure virtual returns (uint64);

    function setUp() public {
        grid = TickMath._buildGrid(_lnBase(), 10);
        minTick = TickMath._minTick(grid);
        maxTick = TickMath._maxTick(grid);
        lnBase = int256(uint256(_lnBase()));
    }

    function _price(int24 tick) internal view returns (uint256 price_) {
        price_ = TickMath._calcPriceAtTick(tick, grid);
    }

    function _down(uint256 price) internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(price, TickMath.Rounding.Down, grid);
    }

    function _up(uint256 price) internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(price, TickMath.Rounding.Up, grid);
    }

    function _quotientOfTheLogarithm(uint256 price) internal view returns (int256 quotient_) {
        int256 ln = FixedPointMathLib.lnWad(int256(price));
        quotient_ = ln >= 0 ? ln / lnBase : -int256(FixedPointMathLib.divUp(uint256(-ln), uint256(lnBase)));
    }

    function _assertRoundsPerDirectionAround(int24 tick, Corrections memory seen) internal view {
        uint256 price = _price(tick);
        assertEq(_down(price), tick, "a tick's own price converts back to it, rounding down");
        assertEq(_up(price), tick, "and rounding up");
        if (_quotientOfTheLogarithm(price) < tick) ++seen.raisedOnATickPrice;
        ++seen.checked;

        if (tick > minTick) {
            uint256 below = _price(tick - 1);
            assertLt(below, price, "prices strictly ascend");
            assertEq(_down(price - 1), tick - 1, "one wei under a tick's price floors to the tick below");
            assertEq(_up(price - 1), below == price - 1 ? tick - 1 : tick, "and rounds up to the tick itself");
            if (_quotientOfTheLogarithm(price - 1) > tick - 1) ++seen.loweredUnderATickPrice;
        }
        if (tick < maxTick) {
            uint256 above = _price(tick + 1);
            assertEq(_up(price + 1), tick + 1, "one wei over a tick's price rounds up to the tick above");
            assertEq(_down(price + 1), above == price + 1 ? tick + 1 : tick, "and floors to the tick itself");
        }
    }

    function test_calcTickAtPrice_roundsPerDirectionOnAStridedSweepOfTheGrid() public view {
        Corrections memory seen;
        int24 stride = (maxTick - minTick) / SWEPT_TICKS + 1;
        for (int24 tick = minTick; tick <= maxTick; tick += stride) {
            _assertRoundsPerDirectionAround(tick, seen);
        }
        assertGe(seen.checked, 2400, "the sweep covered the grid");
        assertGt(seen.raisedOnATickPrice, 0, "the logarithm alone would have floored a tick's own price one tick low");
        assertGt(seen.loweredUnderATickPrice, 0, "and kept a price one wei under a tick on that tick");
    }

    function test_calcTickAtPrice_roundsPerDirectionOnEveryTickAtTheFloorThePegAndTheCeiling() public view {
        Corrections memory seen;
        for (int24 offset; offset < DENSE_WINDOW; ++offset) {
            _assertRoundsPerDirectionAround(minTick + offset, seen);
            _assertRoundsPerDirectionAround(maxTick - offset, seen);
            _assertRoundsPerDirectionAround(offset - DENSE_WINDOW / 2, seen);
        }
        assertEq(seen.checked, 3 * uint256(uint24(DENSE_WINDOW)));
    }

    function test_calcPriceAtTick_strictlyAscendsOnAStridedSweepOfTheGrid() public view {
        int24 stride = (maxTick - minTick) / SWEPT_TICKS + 1;
        uint256 previous = _price(minTick);
        for (int24 tick = minTick + stride; tick <= maxTick; tick += stride) {
            uint256 price = _price(tick);
            assertGt(price, previous, "a higher tick prices higher");
            assertGt(_price(tick), _price(tick - 1), "and each tick prices above the one under it");
            previous = price;
        }
        assertEq(_price(0), 1e18, "tick zero is par");
    }
}

contract TickGridOnePercentStridedSweepTest is TickGridStridedSweepBase {
    function _lnBase() internal pure override returns (uint64 lnBase_) {
        lnBase_ = OnePercentGrid.LN_BASE;
    }
}

contract TickGridHalfPercentStridedSweepTest is TickGridStridedSweepBase {
    function _lnBase() internal pure override returns (uint64 lnBase_) {
        lnBase_ = 4_987_541_511_039_074;
    }
}

contract TickGridTenthPercentStridedSweepTest is TickGridStridedSweepBase {
    function _lnBase() internal pure override returns (uint64 lnBase_) {
        lnBase_ = 999_500_333_083_533;
    }
}

contract TickGridBasisPointStridedSweepTest is TickGridStridedSweepBase {
    function _lnBase() internal pure override returns (uint64 lnBase_) {
        lnBase_ = 99_995_000_333_308;
    }
}
