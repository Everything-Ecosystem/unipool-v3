// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { RepegCandidateFloorHarness } from "./TweakPriceCandidateFloor.t.sol";

contract RepegParkedHarness is RepegCandidateFloorHarness {
    function tweakWithVerdict(bool parked0, bool parked1) external returns (bool priceable_) {
        Utils._setParked(parked0, parked1);
        priceable_ = Repeg.tweakPrice(Utils._getMainStorage());
    }
}

contract RepegTweakPriceParkedFreezeTest is Test {
    uint256 internal constant PRICE_SCALE = 2e18;

    RepegParkedHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
        harness = new RepegParkedHarness();
        harness.seed(PRICE_SCALE, 0);
    }

    function test_tweakPrice_repegsWhenNoSideIsParked() public {
        assertTrue(harness.tweakWithVerdict(false, false));
        assertLt(harness.priceScaleView(), PRICE_SCALE);
    }

    function test_tweakPrice_freezesRepegWhileToken0IsParked() public {
        assertTrue(harness.tweakWithVerdict(true, false));
        assertEq(harness.priceScaleView(), PRICE_SCALE);
        assertGt(harness.virtualPriceView(), WAD);
    }

    function test_tweakPrice_freezesRepegWhileToken1IsParked() public {
        assertTrue(harness.tweakWithVerdict(false, true));
        assertEq(harness.priceScaleView(), PRICE_SCALE);
        assertGt(harness.virtualPriceView(), WAD);
    }
}
