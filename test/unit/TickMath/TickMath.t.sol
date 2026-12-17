// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";

contract TickMathTest is Test {
    uint64 internal constant LN_BASE_HALF_PCT = 4_987_541_511_039_074;

    uint64 internal constant LN_BASE_TENTH_PCT = 999_500_333_083_533;

    uint64 internal constant LN_BASE_BP = 99_995_000_333_308;

    uint64 internal constant MIN_LN_BASE = 16_192_818_309_276;

    int24 internal constant BITMAP_SPAN_MIN = -8_355_840;

    int24 internal constant BITMAP_SPAN_MAX = 8_388_607;

    uint256 internal constant WAD = 1e18;

    uint256 internal constant TIER_UNIT = 1e12;

    uint24 internal constant FINEST_TIER = 17;

    uint24 internal constant COARSEST_TIER = 1_718_281;

    function buildGrid(uint64 lnBase, uint16 rangeSize) external pure returns (TickGrid grid_) {
        grid_ = TickMath._buildGrid(lnBase, rangeSize);
    }

    function test_buildGrid_onePercentGridMatchesTheTestConstants() public pure {
        TickGrid grid = TickMath._buildGrid(OnePercentGrid.LN_BASE, DefaultPairConfig.TICK_RANGE_SIZE);
        assertEq(TickGrid.unwrap(grid), TickGrid.unwrap(OnePercentGrid.GRID), "built == the packed 1% grid");
        assertEq(TickMath._lnBase(grid), OnePercentGrid.LN_BASE, "lnBase");
        assertEq(TickMath._minTick(grid), -3702, "minTick");
        assertEq(TickMath._maxTick(grid), 13_598, "maxTick");
        assertEq(TickMath._minTick(grid), OnePercentGrid.MIN_TICK, "minTick == MIN_TICK");
        assertEq(TickMath._maxTick(grid), OnePercentGrid.MAX_TICK, "maxTick == MAX_TICK");
        assertEq(TickMath._rangeSize(grid), 10, "rangeSize");
        assertEq(TickMath._minPrice(grid), OnePercentGrid.MIN_PRICE, "minPrice == MIN_PRICE");
        assertEq(
            TickMath._calcPriceAtTick(OnePercentGrid.MAX_TICK, grid), TickMath.MAX_PRICE, "maxTick prices at MAX_PRICE"
        );
        assertEq(
            TickMath._calcPriceAtTick(OnePercentGrid.MIN_TICK, grid),
            OnePercentGrid.MIN_PRICE,
            "minTick prices at MIN_PRICE"
        );
    }

    function test_lnMaxPrice_isTheOnePercentCeilingExponent() public pure {
        assertEq(
            TickMath.LN_MAX_PRICE, int256(OnePercentGrid.MAX_TICK) * int256(uint256(OnePercentGrid.LN_BASE)), "exponent"
        );
        assertEq(uint256(FixedPointMathLib.expWad(TickMath.LN_MAX_PRICE)), TickMath.MAX_PRICE, "expWad of it");
    }

    function test_buildGrid_halfPercentDomain() public pure {
        _assertDomain(TickMath._buildGrid(LN_BASE_HALF_PCT, 10), LN_BASE_HALF_PCT, -7247, 27_128, 200);
    }

    function test_buildGrid_tenthPercentDomain() public pure {
        _assertDomain(TickMath._buildGrid(LN_BASE_TENTH_PCT, 10), LN_BASE_TENTH_PCT, -34_556, 135_372, 1000);
    }

    function test_buildGrid_basisPointDomain() public pure {
        _assertDomain(TickMath._buildGrid(LN_BASE_BP, 10), LN_BASE_BP, -322_378, 1_353_113, 10_000);
    }

    function test_buildGrid_onePercentDomain() public pure {
        _assertDomain(TickMath._buildGrid(OnePercentGrid.LN_BASE, 10), OnePercentGrid.LN_BASE, -3702, 13_598, 100);
    }

    function test_buildGrid_keepsTheRangeSize() public pure {
        assertEq(TickMath._rangeSize(TickMath._buildGrid(LN_BASE_BP, 1)), 1, "one");
        assertEq(TickMath._rangeSize(TickMath._buildGrid(LN_BASE_BP, 255)), 255, "max");
        assertEq(TickMath._minTick(TickMath._buildGrid(LN_BASE_BP, 255)), -322_378, "domain independent of the size");
    }

    function test_buildGrid_acceptsTheBoundLnBases() public pure {
        TickGrid coarsest = TickMath._buildGrid(TickMath.MAX_LN_BASE, 10);
        assertEq(TickMath._minPrice(coarsest), 1, "the coarsest grid resolves one wei");
        assertGe(TickMath._calcPriceAtTick(TickMath._minTick(coarsest), coarsest), 1, "its floor prices");
        TickGrid finest = TickMath._buildGrid(MIN_LN_BASE, 10);
        assertLe(TickMath._maxTick(finest), TickMath.TICK_CAP, "the finest grid fits the cap");
        assertLe(TickMath._calcPriceAtTick(TickMath._maxTick(finest), finest), TickMath.MAX_PRICE, "its ceiling prices");
    }

    function test_buildGrid_revertsOnAZeroLnBase() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.buildGrid(0, 10);
    }

    function test_buildGrid_revertsAboveTheLargestLnBase() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.buildGrid(TickMath.MAX_LN_BASE + 1, 10);
    }

    function test_buildGrid_revertsWhenTheCeilingPassesTheTickCap() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.buildGrid(MIN_LN_BASE - 1, 10);
    }

    function test_buildGrid_revertsOnAZeroRangeSize() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.buildGrid(OnePercentGrid.LN_BASE, 0);
    }

    function test_buildGrid_revertsAboveTheLargestRangeSize() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.buildGrid(OnePercentGrid.LN_BASE, TickMath.MAX_RANGE_SIZE + 1);
    }

    function test_tickCap_keepsTheUncheckedAdditionsInBounds() public pure {
        assertLt(int256(TickMath.TICK_CAP) + type(int16).max, type(int24).max, "cap plus any tick buffer");
        assertLe(int256(TickMath.TICK_CAP) + 1, BITMAP_SPAN_MAX, "cap plus one stays in the bitmap span");
        assertGe(-int256(TickMath.TICK_CAP) - 1, BITMAP_SPAN_MIN, "the low sentinel stays in the bitmap span");
        assertGt(TickMath.LN_MAX_PRICE / int256(uint256(MIN_LN_BASE - 1)), TickMath.TICK_CAP, "one below is refused");
    }

    function testFuzz_buildGrid_domainStaysInsideTheCap(uint64 lnBase, uint16 rangeSize) public pure {
        lnBase = uint64(bound(lnBase, MIN_LN_BASE, TickMath.MAX_LN_BASE));
        rangeSize = uint16(bound(rangeSize, 1, TickMath.MAX_RANGE_SIZE));
        TickGrid grid = TickMath._buildGrid(lnBase, rangeSize);
        int24 minTick = TickMath._minTick(grid);
        int24 maxTick = TickMath._maxTick(grid);
        assertLt(minTick, 0, "the floor sits below tick 0");
        assertGt(maxTick, 0, "the ceiling sits above tick 0");
        assertLe(maxTick, TickMath.TICK_CAP, "ceiling within the cap");
        assertGe(minTick, -TickMath.TICK_CAP, "floor within the cap");
        assertLe(TickMath._calcPriceAtTick(maxTick, grid), TickMath.MAX_PRICE, "the ceiling prices within MAX_PRICE");
        assertGe(TickMath._calcPriceAtTick(minTick, grid), TickMath._minPrice(grid), "the floor prices at minPrice");
        assertGt(
            TickMath._calcPriceAtTick(minTick + 1, grid),
            TickMath._calcPriceAtTick(minTick, grid),
            "prices strictly ascend from the floor"
        );
    }

    function _assertDomain(TickGrid grid, uint64 lnBase, int24 minTick, int24 maxTick, uint256 minPrice) internal pure {
        assertEq(TickMath._lnBase(grid), lnBase, "lnBase");
        assertEq(TickMath._minTick(grid), minTick, "minTick");
        assertEq(TickMath._maxTick(grid), maxTick, "maxTick");
        assertEq(TickMath._minPrice(grid), minPrice, "minPrice");
        assertEq(TickMath._calcPriceAtTick(minTick, grid), minPrice, "the floor prices at minPrice");
        assertLt(
            uint256(FixedPointMathLib.expWad((int256(minTick) - 1) * int256(uint256(lnBase)))),
            minPrice,
            "the tick under the floor prices under minPrice"
        );
        assertLe(TickMath._calcPriceAtTick(maxTick, grid), TickMath.MAX_PRICE, "the ceiling prices within MAX_PRICE");
        assertGt(
            (int256(maxTick) + 1) * int256(uint256(lnBase)),
            TickMath.LN_MAX_PRICE,
            "the tick over the ceiling exceeds it"
        );
    }

    function buildGridOfTier(uint24 tier, uint16 rangeSize) external pure returns (TickGrid grid_) {
        grid_ = TickMath._buildGrid(TickMath._calcLnBase(tier), rangeSize);
    }

    function withRangeSize(TickGrid grid, uint16 rangeSize) external pure returns (TickGrid grid_) {
        grid_ = TickMath._withRangeSize(grid, rangeSize);
    }

    function test_calcLnBase_pinsTheDocumentedTiers() public pure {
        assertEq(TickMath._calcLnBase(10_000), 9_950_330_853_168_083, "1%");
        assertEq(TickMath._calcLnBase(5000), 4_987_541_511_039_074, "0.5%");
        assertEq(TickMath._calcLnBase(1000), 999_500_333_083_533, "0.1%");
        assertEq(TickMath._calcLnBase(100), 99_995_000_333_308, "0.01%");
    }

    function test_calcLnBase_onePercentTierGivesTheOnePercentGridsLnBase() public pure {
        assertEq(TickMath._calcLnBase(10_000), OnePercentGrid.LN_BASE, "lnBase");
        assertEq(
            TickGrid.unwrap(TickMath._buildGrid(TickMath._calcLnBase(10_000), DefaultPairConfig.TICK_RANGE_SIZE)),
            TickGrid.unwrap(OnePercentGrid.GRID),
            "the 1% tier builds the 1% grid"
        );
    }

    function test_calcLnBase_pinsTheBoundTiers() public pure {
        assertEq(TickMath._calcLnBase(0), 0, "no step");
        assertEq(TickMath._calcLnBase(1), 999_999_500_000, "one unit");
        assertEq(TickMath._calcLnBase(FINEST_TIER - 1), 15_999_872_001_365, "one below the finest");
        assertEq(TickMath._calcLnBase(FINEST_TIER), 16_999_855_501_638, "finest");
        assertEq(TickMath._calcLnBase(1_000_000), 693_147_180_559_945_309, "ln 2");
        assertEq(TickMath._calcLnBase(COARSEST_TIER), 999_999_695_226_902_962, "coarsest");
        assertEq(TickMath._calcLnBase(COARSEST_TIER + 1), 1_000_000_063_106_388_586, "one above the coarsest");
        assertEq(TickMath._calcLnBase(type(uint24).max), 2_877_917_581_146_537_882, "largest tier");
    }

    function test_calcLnBase_roundsToTheNearestUnitAtTheClosestCalls() public pure {
        assertEq(TickMath._calcLnBase(178_804), 164_500_365_156_948_459, "a hair under one half rounds down");
        assertEq(TickMath._calcLnBase(356_396), 304_831_182_282_397_236, "a hair over one half rounds up");
        assertEq(TickMath._calcLnBase(2), 1_999_998_000_003, "two thirds round up");
        assertEq(TickMath._calcLnBase(100), 99_995_000_333_308, "one third rounds down");
    }

    function test_buildGrid_revertsOnTheLnBaseOfATierOutOfRange() public {
        uint24[4] memory refused = [uint24(0), FINEST_TIER - 1, COARSEST_TIER + 1, type(uint24).max];
        for (uint256 i; i < refused.length; ++i) {
            vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
            this.buildGridOfTier(refused[i], 10);
        }
    }

    function test_buildGrid_acceptsTheLnBaseOfTheBoundTiers() public pure {
        TickGrid finest = TickMath._buildGrid(TickMath._calcLnBase(FINEST_TIER), 10);
        assertLe(TickMath._maxTick(finest), TickMath.TICK_CAP, "the finest tier fits the tick cap");
        TickGrid coarsest = TickMath._buildGrid(TickMath._calcLnBase(COARSEST_TIER), 10);
        assertEq(TickMath._minPrice(coarsest), 1, "the coarsest tier resolves one wei");
    }

    function testFuzz_calcLnBase_pricesItsTierWithinTwoWei(uint24 tier) public pure {
        tier = uint24(bound(tier, FINEST_TIER, COARSEST_TIER));
        uint256 base = uint256(FixedPointMathLib.expWad(int256(uint256(TickMath._calcLnBase(tier)))));
        assertLe(FixedPointMathLib.dist(base, WAD + uint256(tier) * TIER_UNIT), 2, "base");
    }

    function testFuzz_calcLnBase_strictlyIncreasesWithTheTier(uint24 tier) public pure {
        tier = uint24(bound(tier, 0, type(uint24).max - 1));
        assertLt(TickMath._calcLnBase(tier), TickMath._calcLnBase(tier + 1), "lnBase");
    }

    function testFuzz_calcLnBase_staysWithinOneUnitOfTheLibraryLogarithm(uint24 tier) public pure {
        tier = uint24(bound(tier, 1, type(uint24).max));
        uint256 libraryLn = uint256(FixedPointMathLib.lnWad(int256(WAD + uint256(tier) * TIER_UNIT)));
        assertLe(FixedPointMathLib.dist(TickMath._calcLnBase(tier), libraryLn), 1, "lnBase");
    }

    function testFuzz_buildGrid_acceptsTheLnBaseOfEveryTierInRange(uint24 tier, uint16 rangeSize) public pure {
        tier = uint24(bound(tier, FINEST_TIER, COARSEST_TIER));
        rangeSize = uint16(bound(rangeSize, 1, TickMath.MAX_RANGE_SIZE));
        uint64 lnBase = TickMath._calcLnBase(tier);
        TickGrid grid = TickMath._buildGrid(lnBase, rangeSize);
        assertEq(TickMath._lnBase(grid), lnBase, "lnBase");
        assertEq(TickMath._rangeSize(grid), rangeSize, "rangeSize");
        assertLe(TickMath._maxTick(grid), TickMath.TICK_CAP, "ceiling within the cap");
        assertGe(TickMath._minTick(grid), -TickMath.TICK_CAP, "floor within the cap");
        assertGt(
            TickMath._calcPriceAtTick(1, grid),
            TickMath._calcPriceAtTick(0, grid),
            "one tick above par prices above par"
        );
    }

    function test_withRangeSize_replacesOnlyTheRangeSize() public pure {
        TickGrid grid = TickMath._buildGrid(LN_BASE_BP, 10);
        TickGrid resized = TickMath._withRangeSize(grid, 255);
        assertEq(TickMath._rangeSize(resized), 255, "rangeSize");
        assertEq(TickMath._lnBase(resized), LN_BASE_BP, "lnBase");
        assertEq(TickMath._minTick(resized), -322_378, "minTick");
        assertEq(TickMath._maxTick(resized), 1_353_113, "maxTick");
        assertEq(TickMath._minPrice(resized), 10_000, "minPrice");
        assertEq(
            TickGrid.unwrap(resized), TickGrid.unwrap(TickMath._buildGrid(LN_BASE_BP, 255)), "the grid built on 255"
        );
        assertEq(
            TickGrid.unwrap(TickMath._withRangeSize(resized, 10)),
            TickGrid.unwrap(grid),
            "resizing back is the identity"
        );
    }

    function test_withRangeSize_revertsOnAZeroRangeSize() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.withRangeSize(OnePercentGrid.GRID, 0);
    }

    function test_withRangeSize_revertsAboveTheLargestRangeSize() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.withRangeSize(OnePercentGrid.GRID, TickMath.MAX_RANGE_SIZE + 1);
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        this.withRangeSize(OnePercentGrid.GRID, type(uint16).max);
    }

    function testFuzz_withRangeSize_equalsTheGridBuiltOnThatSize(uint24 tier, uint16 from, uint16 to) public pure {
        tier = uint24(bound(tier, FINEST_TIER, COARSEST_TIER));
        from = uint16(bound(from, 1, TickMath.MAX_RANGE_SIZE));
        to = uint16(bound(to, 1, TickMath.MAX_RANGE_SIZE));
        uint64 lnBase = TickMath._calcLnBase(tier);
        assertEq(
            TickGrid.unwrap(TickMath._withRangeSize(TickMath._buildGrid(lnBase, from), to)),
            TickGrid.unwrap(TickMath._buildGrid(lnBase, to)),
            "grid"
        );
    }
}
