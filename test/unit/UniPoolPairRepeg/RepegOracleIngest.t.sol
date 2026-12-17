// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { RepegSurfaceHarness, RepegSurfaceTest } from "./RepegCandidateFoldDomain.t.sol";

contract RepegOracleIngestTest is RepegSurfaceTest {
    uint256 internal constant MA_TIME = 866;
    uint256 internal constant ADJUSTMENT_STEP = 2e15;
    uint256 internal constant TWO_MINUS_ONE_OVER_E = 1_632_120_558_828_557_678;

    function _alpha(uint256 elapsed, uint256 maTime) internal pure returns (uint256 alpha_) {
        alpha_ = uint256(FixedPointMathLib.expWad(-int256(elapsed * WAD / maTime)));
    }

    function _average(uint256 held, uint256 oracle, uint256 elapsed, uint256 maTime)
        internal
        pure
        returns (uint256 oracle_)
    {
        uint256 alpha = _alpha(elapsed, maTime);
        oracle_ = (held * (WAD - alpha) + oracle * alpha) / WAD;
    }

    function _candidate(uint256 priceScale, uint256 oracle) internal pure returns (uint256 candidate_) {
        uint256 norm = oracle * WAD / priceScale;
        norm = norm > WAD ? norm - WAD : WAD - norm;
        uint256 step = FixedPointMathLib.max(ADJUSTMENT_STEP, norm / 5);
        candidate_ = (priceScale * (norm - step) + step * oracle) / norm;
    }

    function _holding(uint256 priceScale, uint256 held, uint256 elapsed)
        internal
        returns (RepegSurfaceHarness harness_)
    {
        harness_ = _seeded(priceScale, priceScale, WAD);
        harness_.setOracle(priceScale, held, NOW);
        vm.warp(NOW + elapsed);
    }

    function _oracleAfterATweakThatTakesNoStep(uint256 priceScale, uint256 held, uint256 elapsed)
        internal
        returns (uint256 oracle_)
    {
        RepegSurfaceHarness harness = _holding(priceScale, held, elapsed);
        harness.setLastStepTimestamp(NOW + elapsed);
        assertTrue(harness.tweak());
        RepegSurfaceHarness.Surface memory after_ = harness.surface();
        assertEq(after_.priceScale, priceScale, "the tweak took a step");
        assertEq(after_.priceTimestamp, NOW + elapsed, "the oracle clock was not stamped");
        oracle_ = after_.priceOracle;
        vm.warp(NOW);
    }

    function _oracleAfterARefresh(uint256 priceScale, uint256 held, uint256 elapsed)
        internal
        returns (uint256 oracle_)
    {
        RepegSurfaceHarness harness = _holding(priceScale, held, elapsed);
        assertTrue(harness.refresh());
        RepegSurfaceHarness.Surface memory after_ = harness.surface();
        assertEq(after_.priceTimestamp, NOW + elapsed, "the oracle clock was not stamped");
        oracle_ = after_.priceOracle;
        vm.warp(NOW);
    }

    function test_tweakPrice_oracleIngestsAtMostTwiceThePriceScale() public {
        uint256[2] memory scales = [uint256(1e18), 3e18];
        for (uint256 i; i < scales.length; ++i) {
            uint256 scale = scales[i];
            uint256 capped = _average(2 * scale, scale, MA_TIME, MA_TIME);

            assertEq(_oracleAfterATweakThatTakesNoStep(scale, 5 * scale, MA_TIME), capped, "a held spot of 5x");
            assertEq(_oracleAfterATweakThatTakesNoStep(scale, 2 * scale + 1, MA_TIME), capped, "one wei past 2x");
            assertEq(_oracleAfterATweakThatTakesNoStep(scale, 2 * scale, MA_TIME), capped, "exactly 2x");

            uint256 under = _oracleAfterATweakThatTakesNoStep(scale, 2 * scale - 1e9, MA_TIME);
            assertEq(under, _average(2 * scale - 1e9, scale, MA_TIME, MA_TIME), "a held spot under 2x is taken whole");
            assertLt(under, capped, "the cap bound a spot under it");
        }
        assertApproxEqAbs(
            _oracleAfterATweakThatTakesNoStep(1e18, 5e18, MA_TIME),
            TWO_MINUS_ONE_OVER_E,
            8,
            "one averaging window toward the cap"
        );
    }

    function test_refreshCheckpoint_oracleIngestsAtMostTwiceThePriceScale() public {
        uint256 capped = _average(2e18, 1e18, MA_TIME, MA_TIME);

        assertEq(_oracleAfterARefresh(1e18, 5e18, MA_TIME), capped, "a held spot of 5x");
        assertEq(_oracleAfterARefresh(1e18, 2e18 + 1, MA_TIME), capped, "one wei past 2x");
        assertEq(_oracleAfterARefresh(1e18, 2e18, MA_TIME), capped, "exactly 2x");
        assertEq(
            _oracleAfterARefresh(1e18, 2e18 - 1e9, MA_TIME),
            _average(2e18 - 1e9, 1e18, MA_TIME, MA_TIME),
            "a held spot under 2x is taken whole"
        );
    }

    function test_previewRepeg_andTheStepItAnnouncesChaseTheCappedOracle() public {
        uint256 capped = _average(2e18, 1e18, MA_TIME, MA_TIME);
        uint256 uncapped = _average(5e18, 1e18, MA_TIME, MA_TIME);
        assertLt(_candidate(1e18, capped), _candidate(1e18, uncapped), "the cap changes the step");
        RepegSurfaceHarness harness = _holding(1e18, 5e18, MA_TIME);

        Preview memory v = _preview(harness);
        assertTrue(v.available && v.gatePassed, "the step is funded");
        assertEq(v.priceScaleCandidate, _candidate(1e18, capped), "the previewed step chases the capped oracle");

        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), _candidate(1e18, capped), "the committed step chases the capped oracle");
        assertEq(harness.surface().priceOracle, capped);
    }

    function test_tweakPrice_oracleLandsExactlyOnTheHeldSpotOnceTheGapSaturatesTheAverage() public {
        assertEq(_alpha(42, 1), 0, "42 windows leave no weight on the old oracle");
        assertGt(_alpha(41, 1), 0, "41 windows still leave some");

        assertEq(_oracleAfterATweakThatTakesNoStep(1e18, 1.5e18, 42), _average(1.5e18, 1e18, 42, MA_TIME));
        RepegSurfaceHarness harness = _holding(1e18, 1.5e18, 42);
        harness.setMaTime(1);
        harness.setLastStepTimestamp(NOW + 42);
        assertTrue(harness.tweak());
        assertEq(harness.surface().priceOracle, 1.5e18, "a one second window, 42 seconds on");

        vm.warp(NOW);
        harness = _holding(1e18, 1.5e18, 41);
        harness.setMaTime(1);
        harness.setLastStepTimestamp(NOW + 41);
        assertTrue(harness.tweak());
        assertEq(harness.surface().priceOracle, _average(1.5e18, 1e18, 41, 1), "41 seconds on");
        assertLt(harness.surface().priceOracle, 1.5e18, "41 seconds on, the old oracle still weighs");

        vm.warp(NOW);
        assertEq(_oracleAfterATweakThatTakesNoStep(1e18, 1.5e18, 42 * MA_TIME), 1.5e18, "42 default windows");
        assertEq(_oracleAfterATweakThatTakesNoStep(1e18, 7e18, 42 * MA_TIME), 2e18, "a saturated gap lands on the cap");
        assertEq(_oracleAfterARefresh(1e18, 0.6e18, 42 * MA_TIME), 0.6e18, "42 default windows, downward");
    }

    function test_tweakPrice_oracleBarelyMovesInOneBlockAtTheLongestAverage() public {
        uint256 maTime = FactoryConstants.MAX_MA_TIME;
        RepegSurfaceHarness harness = _holding(1e18, 1.5e18, 12);
        harness.setMaTime(uint48(maTime));
        harness.setLastStepTimestamp(NOW + 12);

        assertTrue(harness.tweak());

        uint256 oracle = harness.surface().priceOracle;
        assertEq(oracle, _average(1.5e18, 1e18, 12, maTime), "the average over twelve seconds of seven days");
        assertGt(oracle, 1e18, "the oracle did not move");
        assertLt(oracle - 1e18, 3e13, "one block moved the oracle by more than 3e-5");
    }

    function test_tweakPrice_aMaTimeChangedMidWindowPricesTheWholeWindow() public {
        RepegSurfaceHarness harness = _holding(1e18, 1.5e18, 600);
        harness.setMaTime(60);
        harness.setLastStepTimestamp(NOW + 600);

        assertTrue(harness.tweak());

        uint256 oracle = harness.surface().priceOracle;
        assertEq(oracle, _average(1.5e18, 1e18, 600, 60), "the pending window is priced at the new maTime");
        assertGt(oracle, _average(1.5e18, 1e18, 600, MA_TIME), "the old maTime would have moved it less");
    }

    function test_tweakPrice_aSecondCallOfTheBlockOverwritesTheHeldSpotAndLeavesTheOracle() public {
        RepegSurfaceHarness harness = _holding(1e18, 1.5e18, MA_TIME);
        harness.setLastStepTimestamp(NOW + MA_TIME);
        assertTrue(harness.tweak());
        RepegSurfaceHarness.Surface memory first = harness.surface();
        assertEq(first.priceOracle, _average(1.5e18, 1e18, MA_TIME, MA_TIME));

        harness.setOracle(first.priceOracle, 1.9e18, first.priceTimestamp);
        harness.setReserves(1.3e18, 0.8e18);
        assertTrue(harness.tweak());

        RepegSurfaceHarness.Surface memory second = harness.surface();
        assertEq(second.priceOracle, first.priceOracle, "the oracle moved twice in one block");
        assertEq(second.priceTimestamp, first.priceTimestamp, "the oracle clock moved");
        assertGt(second.lastPrices, first.lastPrices, "the held spot is the last call's");
        assertLt(second.lastPrices, 1.9e18, "the held spot is the state's, not the stale one");
    }
}
