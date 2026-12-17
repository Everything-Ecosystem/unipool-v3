// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { BPS, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { TweakPriceGuardedHarness } from "./TweakPriceGuarded.t.sol";

contract RepegStepCapHarness is TweakPriceGuardedHarness {
    function setAdjustmentStep(uint64 adjustmentStep) external {
        Utils._getMainStorage().adjustmentStep = adjustmentStep;
    }

    function force() external returns (bool committed_) {
        committed_ = Repeg.forceRepeg();
    }
}

contract RepegTweakPriceStepCapTest is Test {
    using SafeCastLib for uint256;

    RepegStepCapHarness internal harness;
    RepegStepCapHarness internal twin;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
        harness = new RepegStepCapHarness();
        twin = new RepegStepCapHarness();
    }

    function _seeded(RepegStepCapHarness h, uint256 oracle, uint16 tolBps) internal {
        h.seed(1e22, 1e22, WAD, oracle);
        h.setGuard(tolBps, 1, 1);
    }

    function test_tweakPrice_capsAnUpwardStepAtHalfTheTolerance() public {
        _seeded(harness, 2 * WAD, 400);

        assertTrue(harness.tweak());

        assertEq(harness.priceScaleView(), 1.02e18);
    }

    function test_tweakPrice_capsADownwardStepAtHalfTheTolerance() public {
        _seeded(harness, WAD / 2, 400);

        assertTrue(harness.tweak());

        assertEq(harness.priceScaleView(), 0.98e18);
    }

    function test_tweakPrice_leavesAStepAtOrBelowTheCapUnchanged() public {
        _seeded(harness, 2 * WAD, 4000);
        _seeded(twin, 2 * WAD, 6000);

        assertTrue(harness.tweak());
        assertTrue(twin.tweak());

        assertEq(harness.priceScaleView(), 1.2e18);
        assertEq(twin.priceScaleView(), 1.2e18);
    }

    function test_tweakPrice_leavesTheStepUncappedWithTheGuardDisabled() public {
        _seeded(harness, 2 * WAD, type(uint16).max);

        assertTrue(harness.tweak());

        assertEq(harness.priceScaleView(), 1.2e18);
    }

    function test_tweakPrice_takesNoStepWhileTheDriftIsWithinAdjustmentStep_evenAboveTheCap() public {
        _seeded(harness, 1.04e18, 400);
        harness.setAdjustmentStep(5e16);
        _seeded(twin, 1.1e18, 400);
        twin.setAdjustmentStep(5e16);

        assertTrue(harness.tweak());
        assertTrue(twin.tweak());

        assertEq(harness.priceScaleView(), WAD);
        assertEq(twin.priceScaleView(), 1.02e18);
    }

    function test_forceRepeg_commitsTheSameCappedStepAsTweakPrice() public {
        _seeded(harness, 2 * WAD, 400);
        _seeded(twin, 2 * WAD, 400);

        assertTrue(harness.force());
        assertTrue(twin.tweak());

        assertEq(harness.priceScaleView(), 1.02e18);
        assertEq(twin.priceScaleView(), 1.02e18);
    }

    function testFuzz_tweakPrice_aStepMovesTheScaleAndTheSpotByAtMostHalfTheTolerance(
        uint256 reserveSeed,
        uint256 scaleSeed,
        uint256 oracleSeed,
        uint256 tolSeed
    ) public {
        uint256 priceScale = bound(scaleSeed, 0.5e18, 2e18);
        uint256 reserve0 = bound(reserveSeed, 1e20, 1e26);
        uint256 reserve1 = reserve0 * WAD / priceScale;
        reserve1 = bound(reserveSeed >> 128, reserve1 - reserve1 / 20, reserve1 + reserve1 / 20);
        uint256 oracle = priceScale * bound(oracleSeed, 0.5e18, 2e18) / WAD;
        uint16 tolBps = uint16(bound(tolSeed, 1, 6000));
        harness.seed(reserve0.toUint128(), reserve1.toUint128(), priceScale, oracle);
        harness.setGuard(tolBps, 1, 1);
        (bool pricedBefore, uint256 spotBefore) = harness.spot();

        try harness.tweak() returns (bool priceable) {
            (bool pricedAfter, uint256 spotAfter) = harness.spot();
            uint256 scaleAfter = harness.priceScaleView();
            uint256 scaleMove = scaleAfter > priceScale ? scaleAfter - priceScale : priceScale - scaleAfter;
            assertLe(
                scaleMove * 2 * BPS,
                uint256(tolBps) * priceScale + 2 * BPS * (priceScale / WAD + 1),
                "the scale moves at most half"
            );
            if (!priceable || !pricedBefore || !pricedAfter) return;
            uint256 spotMove = spotAfter > spotBefore ? spotAfter - spotBefore : spotBefore - spotAfter;
            assertLe(spotMove * 2 * BPS, uint256(tolBps) * spotBefore + 4 * BPS, "the spot moves at most half");
        } catch { }
    }
}
