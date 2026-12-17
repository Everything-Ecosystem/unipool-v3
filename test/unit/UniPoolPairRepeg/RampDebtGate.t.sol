// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRamp as Ramp } from "../../../src/libraries/UniPoolPairRamp.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract RampDebtGateHarness {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint128 internal constant RESERVE = 1e22;

    function seed(uint64 futureAGammaTime, uint256 virtualPrice) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = RESERVE;
        s.token1.pricingReserve = RESERVE;
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = WAD;
        s.initialAnn = ANN;
        s.futureAnn = ANN;
        s.initialGamma = GAMMA;
        s.futureGamma = GAMMA;
        s.initialAGammaTime = uint64(block.timestamp);
        s.futureAGammaTime = futureAGammaTime;
        // oracle parked on the scale so the repeg step is skipped and tweakPrice always takes the fall-through exit
        s.priceOracle = WAD;
        s.lastPrices = WAD;
        s.priceTimestamp = uint40(block.timestamp);
        s.maTime = 866;
        s.allowedExtraProfit = 0;
        s.adjustmentStep = 2e15;
        s.swapPriceToleranceBps = type(uint16).max;
        s.virtualPrice = virtualPrice;
        s.xcpProfit = WAD;
        Utils._getMainStorage().lpSupply = WAD;
    }

    function tweak() external returns (bool priceable_) {
        priceable_ = Repeg.tweakPrice(Utils._getMainStorage());
    }

    function stopRampAGamma() external {
        Ramp.stopRampAGamma();
    }

    function rampDebt() external view returns (uint64 rampDebt_) {
        rampDebt_ = Utils._getMainStorage().futureAGammaTime;
    }

    function virtualPriceView() external view returns (uint256 virtualPrice_) {
        virtualPrice_ = Utils._getMainStorage().virtualPrice;
    }
}

contract RepegRampDebtGateTest is Test {
    // above the ~1e22 virtual price the seeded reserves/supply produce, so every tweak below is a decrease
    uint256 internal constant STALE_HIGH_VIRTUAL_PRICE = 2e22;
    uint256 internal constant NOW = 1_000_000;

    RampDebtGateHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(NOW);
        harness = new RampDebtGateHarness();
    }

    function test_tweakPrice_revertsOnDecreaseWhenNoRampDebtIsOpen() public {
        harness.seed(0, STALE_HIGH_VIRTUAL_PRICE);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector);
        harness.tweak();
    }

    function test_tweakPrice_completionPassAbsorbsDecreaseAndDischargesTheDebt() public {
        harness.seed(uint64(NOW - 1 days), STALE_HIGH_VIRTUAL_PRICE);
        harness.tweak();
        assertLt(harness.virtualPriceView(), STALE_HIGH_VIRTUAL_PRICE, "completion pass did not re-baseline");
        assertEq(harness.rampDebt(), 0, "completion pass did not discharge the debt");
    }

    function test_tweakPrice_gateReArmsAfterTheCompletionPass() public {
        harness.seed(uint64(NOW - 1 days), STALE_HIGH_VIRTUAL_PRICE);
        harness.tweak();

        harness.seed(harness.rampDebt(), STALE_HIGH_VIRTUAL_PRICE);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector);
        harness.tweak();
    }

    function test_tweakPrice_midRampDecreaseKeepsTheDebtOutstanding() public {
        uint64 rampEnd = uint64(NOW + 1 days);
        harness.seed(rampEnd, STALE_HIGH_VIRTUAL_PRICE);
        harness.tweak();
        assertEq(harness.rampDebt(), rampEnd, "a mid-ramp pass discharged the debt early");
    }

    function test_tweakPrice_debtDischargesExactlyAtTheRampDeadline() public {
        harness.seed(uint64(NOW), STALE_HIGH_VIRTUAL_PRICE);
        harness.tweak();
        assertEq(harness.rampDebt(), 0, "the pass at the ramp deadline did not discharge the debt");
    }

    function test_stopRampAGamma_revertsWithNoRampRunning() public {
        harness.seed(0, STALE_HIGH_VIRTUAL_PRICE);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNoRampInProgress.selector);
        harness.stopRampAGamma();
    }

    function test_stopRampAGamma_revertsAtTheRampDeadline() public {
        harness.seed(uint64(NOW), STALE_HIGH_VIRTUAL_PRICE);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNoRampInProgress.selector);
        harness.stopRampAGamma();
    }

    function test_stopRampAGamma_midRampEndsTheDebtAtTheStop() public {
        harness.seed(uint64(NOW + 10 days), STALE_HIGH_VIRTUAL_PRICE);
        vm.warp(NOW + 1 days);
        harness.stopRampAGamma();
        assertEq(harness.rampDebt(), NOW + 1 days, "the stop did not end the open debt at its own block");

        harness.tweak();
        assertLt(harness.virtualPriceView(), STALE_HIGH_VIRTUAL_PRICE, "the post-stop pass did not re-baseline");
        assertEq(harness.rampDebt(), 0, "the post-stop pass did not discharge the debt");
    }

    function testFuzz_stopRampAGamma_revertsIffNoRampIsRunning(uint64 futureAGammaTime) public {
        harness.seed(futureAGammaTime, STALE_HIGH_VIRTUAL_PRICE);
        if (futureAGammaTime <= NOW) {
            vm.expectRevert(IUniPoolPairCore.UniPoolPairNoRampInProgress.selector);
        }
        harness.stopRampAGamma();
    }

    function testFuzz_tweakPrice_decreaseRevertsIffTheDebtIsDischarged(uint64 futureAGammaTime) public {
        harness.seed(futureAGammaTime, STALE_HIGH_VIRTUAL_PRICE);
        if (futureAGammaTime == 0) {
            vm.expectRevert(IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector);
        }
        harness.tweak();
    }
}
