// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { MAX_X, MIN_X } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRamp as Ramp } from "../../../src/libraries/UniPoolPairRamp.sol";
import { RepegSurfaceHarness, RepegSurfaceTest } from "./RepegCandidateFoldDomain.t.sol";

contract RepegUnpriceableSkipTest is RepegSurfaceTest {
    uint8 internal constant PRICED = 0;
    uint8 internal constant OUT_OF_RATIO = 1;
    uint8 internal constant OUT_OF_BOUNDS = 2;

    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;
    uint256 internal constant SEEDED_D = 1.99e18;

    function _seededWithDistinctFields() internal returns (RepegSurfaceHarness harness_) {
        harness_ = _seeded(1e18, 1.3e18, 3 * WAD);
        harness_.setOracle(1.3e18, 1.7e18, NOW - 500);
        harness_.setProfit(1.01e18, 1.02e18);
        harness_.setCheckpoint(SEEDED_D, ANN, GAMMA);
        harness_.setLastStepTimestamp(NOW - 700);
        vm.warp(NOW + 1000);
    }

    function _assertSameSurface(
        RepegSurfaceHarness.Surface memory a,
        RepegSurfaceHarness.Surface memory b,
        bool flagged,
        string memory where
    ) internal pure {
        assertEq(a.priceScale, b.priceScale, string.concat(where, ": price scale"));
        assertEq(a.invariantD, b.invariantD, string.concat(where, ": invariant"));
        assertEq(a.invariantDAnn, b.invariantDAnn, string.concat(where, ": invariant's ann stamp"));
        assertEq(
            a.invariantDGamma,
            flagged ? b.invariantDGamma | Ramp.CHECKPOINT_UNSOLVED : b.invariantDGamma,
            string.concat(where, ": invariant's gamma stamp")
        );
        assertEq(a.priceOracle, b.priceOracle, string.concat(where, ": oracle"));
        assertEq(a.lastPrices, b.lastPrices, string.concat(where, ": held spot"));
        assertEq(a.priceTimestamp, b.priceTimestamp, string.concat(where, ": oracle clock"));
        assertEq(a.lastStepTimestamp, b.lastStepTimestamp, string.concat(where, ": step date"));
        assertEq(a.virtualPrice, b.virtualPrice, string.concat(where, ": virtual price"));
        assertEq(a.xcpProfit, b.xcpProfit, string.concat(where, ": xcpProfit"));
        assertEq(a.rampDebt, b.rampDebt, string.concat(where, ": ramp debt"));
    }

    function _assertEveryDoorSkips(uint128 reserve0, uint128 reserve1, uint8 status, string memory where) internal {
        RepegSurfaceHarness harness = _seededWithDistinctFields();
        harness.setReserves(reserve0, reserve1);
        assertEq(harness.status(), status, string.concat(where, ": the status of the reserves"));
        RepegSurfaceHarness.Surface memory seeded = harness.surface();
        assertEq(seeded.invariantDGamma & Ramp.CHECKPOINT_UNSOLVED, 0, "the seeded checkpoint is a solved one");

        _assertUnavailable(harness, where);

        assertFalse(harness.tweak(), string.concat(where, ": tweakPrice priced the state"));
        _assertSameSurface(harness.surface(), seeded, false, string.concat(where, ", after tweakPrice"));

        assertFalse(harness.forceRepegWrapper(), string.concat(where, ": forceRepeg committed"));
        _assertSameSurface(harness.surface(), seeded, false, string.concat(where, ", after forceRepeg"));

        assertFalse(harness.refresh(), string.concat(where, ": refreshCheckpoint priced the state"));
        _assertSameSurface(harness.surface(), seeded, true, string.concat(where, ", after refreshCheckpoint"));
        (uint256 ann, uint256 gamma, uint256 d) = harness.currentAGammaAndD();
        assertEq(d, SEEDED_D, string.concat(where, ": the flagged checkpoint is still served"));
        assertEq(ann, ANN);
        assertEq(gamma, GAMMA);

        assertFalse(harness.refresh(), string.concat(where, ": a second refresh priced the state"));
        _assertSameSurface(harness.surface(), seeded, true, string.concat(where, ", after a second refresh"));
        vm.warp(NOW);
    }

    function test_drainedSkip_outOfRatioReservesLeaveEveryOracleAndProfitFieldUntouched() public {
        _assertEveryDoorSkips(1e17, 1e22, OUT_OF_RATIO, "token0 drained");
        _assertEveryDoorSkips(1e22, 1e17, OUT_OF_RATIO, "token1 drained");
        _assertEveryDoorSkips(0, 1e22, OUT_OF_RATIO, "token0 empty");
        _assertEveryDoorSkips(1e22, 0, OUT_OF_RATIO, "token1 empty");
    }

    function test_drainedSkip_dustReservesLeaveEveryOracleAndProfitFieldUntouched() public {
        _assertEveryDoorSkips(100, 100, OUT_OF_BOUNDS, "under the smallest balance the solver takes");
        _assertEveryDoorSkips(uint128(MIN_X - 1), uint128(MIN_X - 1), OUT_OF_BOUNDS, "one unit under it");
        _assertEveryDoorSkips(1e10, 1e10, OUT_OF_BOUNDS, "an invariant under the smallest one");
    }

    function test_drainedSkip_reservesAboveTheLargestBalanceSkipWithoutReverting() public {
        _assertEveryDoorSkips(2e33, 2e33, OUT_OF_BOUNDS, "both balances above the largest");
        _assertEveryDoorSkips(uint128(MAX_X + 1), 1e32, OUT_OF_BOUNDS, "token0 one unit above the largest");
        _assertEveryDoorSkips(1e32, uint128(MAX_X + 1), OUT_OF_BOUNDS, "token1 one unit above the largest");
        _assertEveryDoorSkips(2e33, 1e18, OUT_OF_BOUNDS, "one balance above the largest, the other ordinary");
    }

    function test_tweakPrice_pricesTheLargestBalanceTheSolverTakes() public {
        (uint256 d, bool ok) = CryptoSwapMath._tryGetD(ANN, GAMMA, MAX_X, 1e32);
        assertTrue(ok, "the largest balance solves against a tenth of it");
        RepegSurfaceHarness harness = _seeded(1e18, 1e18, WAD);
        harness.setLpSupply(1e32);
        harness.setReserves(uint128(MAX_X), 1e32);

        assertEq(harness.status(), PRICED);
        assertTrue(harness.tweak(), "the largest balance did not price");
        assertEq(harness.surface().invariantD, d);
        assertTrue(harness.refresh(), "the largest balance did not refresh");
        assertEq(harness.surface().invariantD, d);
    }

    function test_currentAGammaAndD_servesTheCheckpointAboveTheLargestBalanceAndSolvesAtIt() public {
        (uint256 solved, bool ok) = CryptoSwapMath._tryGetD(ANN, GAMMA, MAX_X, 1e32);
        assertTrue(ok);
        RepegSurfaceHarness harness = _seeded(1e18, 1e18, WAD);
        harness.setCheckpoint(SEEDED_D, ANN + 1, GAMMA);

        harness.setReserves(uint128(MAX_X), 1e32);
        (,, uint256 d) = harness.currentAGammaAndD();
        assertEq(d, solved, "a stale stamp re-solves the largest balance");

        harness.setReserves(uint128(MAX_X + 1), 1e32);
        (,, d) = harness.currentAGammaAndD();
        assertEq(d, SEEDED_D, "one unit above it the checkpoint is served");

        harness.setReserves(1e32, uint128(MAX_X + 1));
        (,, d) = harness.currentAGammaAndD();
        assertEq(d, SEEDED_D, "the same on token1");

        harness.setReserves(2e33, 2e33);
        (,, d) = harness.currentAGammaAndD();
        assertEq(d, SEEDED_D, "and with both balances above it");
    }
}
