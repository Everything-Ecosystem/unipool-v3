// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairPriceSurfaceFixture } from "./UniPoolPairPriceSurfaceFixture.t.sol";

contract UniPoolPairRepegOracleWindowTest is UniPoolPairPriceSurfaceFixture {
    uint64 internal constant NO_STEP = 1e18 - 1;

    function setUp() public override {
        super.setUp();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        _setMaTime(DefaultPairConfig.MA_TIME);
    }

    function _setMaTime(uint256 maTime) internal {
        factory.setRepegParams(DefaultPairConfig.ALLOWED_EXTRA_PROFIT, NO_STEP, uint64(maTime), _pairs());
    }

    function _average(Surface memory from, uint256 elapsed, uint256 maTime) internal pure returns (uint256 oracle_) {
        uint256 alpha = uint256(FixedPointMathLib.expWad(-int256(elapsed * WAD / maTime)));
        uint256 held = FixedPointMathLib.min(from.lastPrices, 2 * from.priceScale);
        oracle_ = (held * (WAD - alpha) + from.priceOracle * alpha) / WAD;
    }

    function _holdADisplacedSpot() internal returns (Surface memory held_) {
        _swap(true, 50_000e18);
        held_ = _surface();
        assertGt(held_.lastPrices, held_.priceOracle, "the swap left a spot above the oracle");
        assertEq(held_.lastPrices, pair.spotWad(), "the held spot is the committed one");
        assertEq(held_.priceTimestamp, vm.getBlockTimestamp());
    }

    function test_swap_sameBlockWickLeavesTheRepegOracleAndOnlyTheLastSpotIsHeld() public {
        Surface memory held = _holdADisplacedSpot();
        vm.warp(vm.getBlockTimestamp() + 600);
        _swap(true, 1e18);
        Surface memory first = _surface();
        assertEq(first.priceOracle, _average(held, 600, DefaultPairConfig.MA_TIME), "the block's first swap averages");
        assertEq(first.priceTimestamp, vm.getBlockTimestamp(), "and stamps the oracle clock");

        uint256 bought = _swap(true, 400_000e18);
        Surface memory wick = _surface();
        assertEq(wick.priceOracle, first.priceOracle, "a second swap of the block moved the oracle");
        assertEq(wick.priceTimestamp, first.priceTimestamp, "a second swap of the block moved the oracle clock");
        assertGt(wick.lastPrices, first.lastPrices * 105 / 100, "the wick is held until the next swap");

        _swap(false, bought);
        Surface memory restored = _surface();
        assertEq(restored.priceOracle, first.priceOracle, "the reversal moved the oracle");
        assertEq(restored.priceTimestamp, first.priceTimestamp, "the reversal moved the oracle clock");
        assertEq(restored.lastPrices, pair.spotWad(), "the block's last spot is the held one");
        assertLt(restored.lastPrices, wick.lastPrices * 100 / 105, "the wick was overwritten");
        assertEq(restored.priceScale, first.priceScale, "no step ran");

        vm.warp(vm.getBlockTimestamp() + 12);
        _swap(true, 1e18);
        Surface memory next = _surface();
        assertEq(
            next.priceOracle, _average(restored, 12, DefaultPairConfig.MA_TIME), "the next block averages the last"
        );
        assertLt(next.priceOracle, _average(wick, 12, DefaultPairConfig.MA_TIME), "the wick entered the oracle");
        assertEq(next.priceTimestamp, vm.getBlockTimestamp());
    }

    function test_swap_aWickAloneInItsBlockIsWhatTheNextBlockAverages() public {
        Surface memory held = _holdADisplacedSpot();
        vm.warp(vm.getBlockTimestamp() + 600);
        _swap(true, 400_000e18);
        Surface memory wick = _surface();
        assertEq(wick.priceOracle, _average(held, 600, DefaultPairConfig.MA_TIME), "the window before the wick");

        vm.warp(vm.getBlockTimestamp() + 12);
        _swap(true, 1e18);

        assertEq(
            _surface().priceOracle, _average(wick, 12, DefaultPairConfig.MA_TIME), "a spot held over a block counts"
        );
    }

    function test_setRepegParams_leavesThePendingWindowAndTheNextSwapPricesAllOfItAtTheNewMaTime() public {
        Surface memory held = _holdADisplacedSpot();
        vm.warp(vm.getBlockTimestamp() + 600);

        _setMaTime(60);

        Surface memory unsettled = _surface();
        assertEq(unsettled.priceOracle, held.priceOracle, "the setter advanced the oracle");
        assertEq(unsettled.priceTimestamp, held.priceTimestamp, "the setter stamped the oracle clock");
        assertEq(unsettled.lastPrices, held.lastPrices, "the setter moved the held spot");

        _swap(true, 1e18);

        uint256 oracle = _surface().priceOracle;
        assertEq(oracle, _average(held, 600, 60), "the whole pending window is priced at the new maTime");
        assertGt(oracle, _average(held, 600, DefaultPairConfig.MA_TIME), "the old maTime would have moved it less");
    }

    function test_swap_atTheShortestMaTimeTheOracleLandsOnTheHeldSpotOnceTheGapSaturates() public {
        _setMaTime(FactoryConstants.MIN_MA_TIME);
        Surface memory held = _holdADisplacedSpot();
        uint256 snapshot = vm.snapshotState();

        vm.warp(vm.getBlockTimestamp() + 41);
        _swap(true, 1e18);
        uint256 short = _surface().priceOracle;
        assertEq(short, _average(held, 41, FactoryConstants.MIN_MA_TIME));
        assertLt(short, held.lastPrices, "41 seconds on, the old oracle still weighs");

        vm.revertToState(snapshot);
        vm.warp(vm.getBlockTimestamp() + 42);
        _swap(true, 1e18);
        assertEq(_surface().priceOracle, held.lastPrices, "42 seconds on, the oracle is the held spot");
    }

    function test_swap_atTheLongestMaTimeOneBlockBarelyMovesTheOracle() public {
        _setMaTime(FactoryConstants.MAX_MA_TIME);
        Surface memory held = _holdADisplacedSpot();

        vm.warp(vm.getBlockTimestamp() + 12);
        _swap(true, 1e18);

        uint256 oracle = _surface().priceOracle;
        assertEq(oracle, _average(held, 12, FactoryConstants.MAX_MA_TIME), "twelve seconds of a seven day average");
        assertGt(oracle, held.priceOracle, "the oracle did not move");
        assertLt(
            (oracle - held.priceOracle) * WAD / (held.lastPrices - held.priceOracle),
            3e13,
            "one block closed more than 3e-5 of the gap"
        );
    }
}
