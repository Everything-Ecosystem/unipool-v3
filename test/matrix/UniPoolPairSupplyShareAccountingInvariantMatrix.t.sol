// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    UniPoolPairSupplyShareAccountingInvariantTest
} from "../integration/UniPoolPairSupplyShareAccountingInvariant.t.sol";
import { CurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 96
/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairSupplyShareAccountingInvariantMatrix is
    UniPoolPairSupplyShareAccountingInvariantTest,
    MatrixPreset
{
    function setUp() public override {
        _enterMatrix("core fuzz wide", "UniPoolPairSupplyShareAccountingInvariant");
        super.setUp();
        if (_matrixRandom) {
            _applyRandomFees(IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner);
            targetContract(
                address(new CurveRampHandler(IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner))
            );
        }
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = _presetTier(super._tier());
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = _presetPairConfig(super._pairConfig());
    }

    function test_theSlicingProbeSeparatesTheTwoPathsOnADeterministicWalk() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_theSlicingProbeSeparatesTheTwoPathsOnADeterministicWalk();
    }

    function test_unlendShares_slicingIsCashAndPrincipalNeutral() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_unlendShares_slicingIsCashAndPrincipalNeutral();
    }

    function test_unlendAssets_slicingBurnsMoreSharesForTheSameCash() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_unlendAssets_slicingBurnsMoreSharesForTheSameCash();
    }

    function test_unlendShares_slicingForfeitsTheSubShareRemainder() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_unlendShares_slicingForfeitsTheSubShareRemainder();
    }

    function test_unlendSharesAndUnlendAssets_agreeOnAFullExit() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_unlendSharesAndUnlendAssets_agreeOnAFullExit();
    }

    function test_lendUnlend_atTheGenesisIndexTheOfferAndThePullCoincide() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_lendUnlend_atTheGenesisIndexTheOfferAndThePullCoincide();
    }

    function test_lendUnlend_atAGrownIndexReturnsTheShareImageNotTheOffer() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_lendUnlend_atAGrownIndexReturnsTheShareImageNotTheOffer();
    }

    function test_theBorrowLadderStillPlantsLentCollateralLoans() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) {
            _assertTheLadderOpensNoLoan("max A and gamma lend at no tick past the 0.3 % grid's tick buffer either");
        } else {
            super.test_theBorrowLadderStillPlantsLentCollateralLoans();
        }
    }
}
