// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairCampaignInvariantHarness } from "../integration/UniPoolPairCampaignInvariantHarness.t.sol";
import { ObservedCurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 96
/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairCampaignInvariantHarnessMatrix is UniPoolPairCampaignInvariantHarness, MatrixPreset {
    string internal constant OWN_PAIR_ONLY = "the harness runs this test on its own pair only";

    function setUp() public override {
        _enterMatrix("core fuzz wide", "UniPoolPairCampaignInvariantHarness");
        super.setUp();
        if (_matrixRandom) {
            _applyRandomFees(IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner);
            targetContract(
                address(
                    new ObservedCurveRampHandler(
                        IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner, handler
                    )
                )
            );
        }
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = _presetTier(super._tier());
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = _presetPairConfig(super._pairConfig());
    }

    function test_coverage_everyActionClassFiresOnADeterministicWalk() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_twoBucketCap_aRehomedLentCancelPastTheCapMovesTheCapByItsRoundingCutOnly() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_getLentExitCapacity_quoteStaysWithinDustOfTheAcceptedExit() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_burn_refusedWhereItsInterestCannotBeFronted_isARefusalItsDoorNames() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_moveLoan_refusedWhereTheSideIsPastItsCap_isARefusalItsDoorNames() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function testFuzz_2_lentCycleNeverPaysPastTheRetiredShares(uint256) public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function testFuzz_2_filledLentOrderCycleNeverPaysPastTheRetiredShares(uint256) public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function testFuzz_skimSurplus_changesNoActorPayout(uint256) public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function testFuzz_skimThenWindDown_everyActorExitsInFull(uint256) public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }
}
