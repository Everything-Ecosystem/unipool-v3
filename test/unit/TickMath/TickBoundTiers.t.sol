// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

contract TickBoundTiersTest is Test {
    uint24 internal constant FINEST_TIER = 17;
    uint24 internal constant DOUBLING_TIER = 1_000_000;
    uint24 internal constant COARSEST_TIER = 1_718_281;
    uint24 internal constant TIER_WITH_A_GAP_AT_THE_FLOOR = 1_691_234;
    uint24 internal constant TIER_WITH_A_FLAT_BOTTOM_STEP = 4875;
    uint24 internal constant TIER_STRIDE = 997;

    function tickAtPrice(uint256 price, TickMath.Rounding dir, TickGrid grid) external pure returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(price, dir, grid);
    }

    function _gridOf(uint24 tier) internal pure returns (TickGrid grid_) {
        grid_ = TickMath._buildGrid(TickMath._calcLnBase(tier), 10);
    }

    function _down(uint256 price, TickGrid grid) internal pure returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(price, TickMath.Rounding.Down, grid);
    }

    function _up(uint256 price, TickGrid grid) internal pure returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(price, TickMath.Rounding.Up, grid);
    }

    function _assertRoundsPerDirectionAround(int24 tick, TickGrid grid) internal pure {
        int24 minTick = TickMath._minTick(grid);
        int24 maxTick = TickMath._maxTick(grid);
        uint256 price = TickMath._calcPriceAtTick(tick, grid);
        assertEq(_down(price, grid), tick, "a tick's own price converts back to it, rounding down");
        assertEq(_up(price, grid), tick, "and rounding up");
        if (tick > minTick) {
            uint256 below = TickMath._calcPriceAtTick(tick - 1, grid);
            assertLt(below, price, "prices strictly ascend");
            assertEq(_down(price - 1, grid), tick - 1, "one wei under a tick's price floors to the tick below");
            assertEq(_up(price - 1, grid), below == price - 1 ? tick - 1 : tick, "and rounds up to the tick itself");
        }
        if (tick < maxTick) {
            uint256 above = TickMath._calcPriceAtTick(tick + 1, grid);
            assertEq(_up(price + 1, grid), tick + 1, "one wei over a tick's price rounds up to the tick above");
            assertEq(_down(price + 1, grid), above == price + 1 ? tick + 1 : tick, "and floors to the tick itself");
        }
    }

    function _assertConvertsAtItsEdgesAndThePeg(uint24 tier) internal pure {
        TickGrid grid = _gridOf(tier);
        int24 minTick = TickMath._minTick(grid);
        int24 maxTick = TickMath._maxTick(grid);
        int24[10] memory ticks = [minTick, minTick + 1, minTick + 2, int24(-2), -1, 0, 1, 2, maxTick - 1, maxTick];
        for (uint256 i; i < ticks.length; ++i) {
            _assertRoundsPerDirectionAround(ticks[i], grid);
        }
        assertEq(TickMath._calcPriceAtTick(0, grid), 1e18, "tick zero is par");
        assertEq(_down(TickMath.MAX_PRICE, grid), maxTick, "the highest price saturates at the ceiling tick");
        assertEq(_up(TickMath.MAX_PRICE, grid), maxTick, "in both directions");
        assertLe(TickMath._calcPriceAtTick(maxTick, grid), TickMath.MAX_PRICE);
    }

    function test_calcTickAtPrice_roundTripsAndRoundsPerDirectionOnTheFinestTier() public pure {
        _assertConvertsAtItsEdgesAndThePeg(FINEST_TIER);
    }

    function test_calcTickAtPrice_roundTripsAndRoundsPerDirectionOnTheDoublingTier() public pure {
        _assertConvertsAtItsEdgesAndThePeg(DOUBLING_TIER);
    }

    function test_calcTickAtPrice_roundTripsAndRoundsPerDirectionOnTheCoarsestTier() public pure {
        _assertConvertsAtItsEdgesAndThePeg(COARSEST_TIER);
    }

    function test_calcPriceAtTick_everyTickOfTheTwoCoarsestBoundTiersStrictlyAscendsAndRoundTrips() public pure {
        uint24[2] memory tiers = [DOUBLING_TIER, COARSEST_TIER];
        for (uint256 i; i < tiers.length; ++i) {
            TickGrid grid = _gridOf(tiers[i]);
            int24 maxTick = TickMath._maxTick(grid);
            assertLt(int256(maxTick) - TickMath._minTick(grid), 300, "premise: a grid small enough to walk whole");
            for (int24 tick = TickMath._minTick(grid); tick <= maxTick; ++tick) {
                _assertRoundsPerDirectionAround(tick, grid);
            }
        }
    }

    function test_buildGrid_theFloorTickOfTheBoundTiersAndTheReferenceGridsPricesAtTheLowestPrice() public pure {
        uint24[7] memory tiers = [FINEST_TIER, 100, 1000, 5000, OnePercentGrid.TIER, DOUBLING_TIER, COARSEST_TIER];
        for (uint256 i; i < tiers.length; ++i) {
            TickGrid grid = _gridOf(tiers[i]);
            assertEq(
                TickMath._calcPriceAtTick(TickMath._minTick(grid), grid),
                TickMath._minPrice(grid),
                "no price of the domain lies under the floor tick's"
            );
        }
    }

    function test_calcTickAtPrice_onATierWhoseFloorTickPricesAboveTheLowestPrice_aPriceUnderItReadsAsTheFloorTick()
        public
        pure
    {
        TickGrid grid = _gridOf(TIER_WITH_A_GAP_AT_THE_FLOOR);
        int24 minTick = TickMath._minTick(grid);
        assertEq(TickMath._minPrice(grid), 1, "premise: the domain starts at one wei");
        assertEq(TickMath._calcPriceAtTick(minTick, grid), 2, "premise: the floor tick prices at two");

        assertEq(_down(1, grid), minTick, "rounding down returns a tick priced above the price");
        assertEq(_up(1, grid), minTick, "rounding up returns the same tick");
        assertEq(_down(2, grid), minTick);
        assertEq(_up(2, grid), minTick);
        assertEq(
            Ticks._calcTickAtPrice(1, RAY, RAY, false, grid),
            minTick,
            "the pair's wrapper reads the floor tick, not its under-the-floor sentinel"
        );
        assertEq(Ticks._calcTickAtPrice(1, RAY, RAY, true, grid), minTick);
    }

    function _expAt(int256 tick, uint64 lnBase) internal pure returns (uint256 price_) {
        price_ = uint256(FixedPointMathLib.expWad(tick * int256(uint256(lnBase))));
    }

    function _lowestTickByTheLogarithm(uint64 lnBase) internal pure returns (int256 tick_) {
        tick_ = FixedPointMathLib.lnWad(int256(1e18 / uint256(lnBase))) / int256(uint256(lnBase));
    }

    function test_buildGrid_onATierWhoseBottomTicksPriceAlike_theFloorMovesUpToWherePricesStrictlyAscend() public pure {
        uint64 lnBase = TickMath._calcLnBase(TIER_WITH_A_FLAT_BOTTOM_STEP);
        TickGrid grid = TickMath._buildGrid(lnBase, 10);
        int24 minTick = TickMath._minTick(grid);
        uint256 minPrice = TickMath._minPrice(grid);
        int256 lowest = _lowestTickByTheLogarithm(lnBase);
        assertGe(_expAt(lowest, lnBase), minPrice, "premise: the lowest tick priced at or above the lowest price");
        assertLt(_expAt(lowest - 1, lnBase), minPrice, "premise: the tick under it prices under the domain");
        assertEq(_expAt(lowest + 1, lnBase), _expAt(lowest, lnBase), "premise: its neighbour prices alike");

        assertGt(minTick, lowest, "the floor moved up past the flat step");
        for (int256 tick = lowest; tick < minTick; ++tick) {
            assertEq(_expAt(tick, lnBase), _expAt(minTick, lnBase), "every tick left under the floor prices as it does");
        }
        assertGt(TickMath._calcPriceAtTick(minTick + 1, grid), TickMath._calcPriceAtTick(minTick, grid));
        _assertRoundsPerDirectionAround(minTick, grid);
        _assertRoundsPerDirectionAround(minTick + 1, grid);
        assertEq(_down(TickMath._calcPriceAtTick(minTick, grid), grid), minTick, "a shared price reads as the floor");
    }

    function test_buildGrid_theLogarithmAloneFindsTheLowestPricedTickOnASweepOfTheTiers() public pure {
        uint256 flatBottomSteps;
        uint256 gapsAtTheFloor;
        for (uint24 tier = FINEST_TIER; tier <= COARSEST_TIER; tier += TIER_STRIDE) {
            uint64 lnBase = TickMath._calcLnBase(tier);
            TickGrid grid = TickMath._buildGrid(lnBase, 10);
            int24 minTick = TickMath._minTick(grid);
            uint256 minPrice = TickMath._minPrice(grid);
            int256 lowest = _lowestTickByTheLogarithm(lnBase);
            assertGe(_expAt(lowest, lnBase), minPrice, "the logarithm's tick prices inside the domain");
            assertLt(_expAt(lowest - 1, lnBase), minPrice, "and the tick under it prices under it");
            assertGe(minTick, lowest, "the floor is that tick, or above it past a flat step");
            assertEq(_expAt(minTick, lnBase), _expAt(lowest, lnBase), "at the same price");
            if (minTick > lowest) ++flatBottomSteps;
            if (TickMath._calcPriceAtTick(minTick, grid) > minPrice) ++gapsAtTheFloor;
        }
        assertGt(flatBottomSteps, 20, "the sweep meets tiers whose bottom ticks price alike");
        assertGt(gapsAtTheFloor, 50, "and tiers whose floor tick prices above the lowest price");
    }

    function test_calcTickAtPrice_revertsUnderTheLowestPriceOnEveryBoundTier() public {
        uint24[3] memory tiers = [FINEST_TIER, DOUBLING_TIER, COARSEST_TIER];
        for (uint256 i; i < tiers.length; ++i) {
            TickGrid grid = _gridOf(tiers[i]);
            uint256 minPrice = TickMath._minPrice(grid);
            assertEq(this.tickAtPrice(minPrice, TickMath.Rounding.Down, grid), TickMath._minTick(grid));
            vm.expectRevert(TickMath.TickMathInvalidPrice.selector);
            this.tickAtPrice(minPrice - 1, TickMath.Rounding.Down, grid);
            vm.expectRevert(TickMath.TickMathInvalidPrice.selector);
            this.tickAtPrice(TickMath.MAX_PRICE + 1, TickMath.Rounding.Up, grid);
            assertEq(
                Ticks._calcTickAtPrice(minPrice - 1, RAY, RAY, false, grid),
                TickMath._minTick(grid) - 1,
                "the pair's wrapper saturates under the domain"
            );
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_calcTickAtPrice_everyPriceFromTheLowestToTheFloorTicksReadsAsTheFloorTickOnAnyTier(uint24 tier)
        public
        pure
    {
        tier = uint24(bound(tier, FINEST_TIER, COARSEST_TIER));
        TickGrid grid = _gridOf(tier);
        int24 minTick = TickMath._minTick(grid);
        uint256 minPrice = TickMath._minPrice(grid);
        uint256 floorPrice = TickMath._calcPriceAtTick(minTick, grid);
        assertGe(floorPrice, minPrice, "the floor tick prices inside the domain");
        assertLe(floorPrice, 2 * minPrice + 1, "and within one step of its start");
        for (uint256 price = minPrice; price <= floorPrice; ++price) {
            assertEq(_down(price, grid), minTick, "rounding down");
            assertEq(_up(price, grid), minTick, "rounding up");
        }
        assertEq(_up(floorPrice + 1, grid), minTick + 1, "the first price above the floor tick's rounds up past it");
        assertGt(TickMath._calcPriceAtTick(minTick + 1, grid), floorPrice, "the bottom step strictly ascends");
    }
}
