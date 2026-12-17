// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    UniPoolPairRoundingAttackAimedInvariantsTest,
    UniPoolPairRoundingAttackInvariantsTest,
    UniPoolPairRoundingAttackQuietSideInvariantsTest
} from "../integration/UniPoolPairRoundingAttackInvariants.t.sol";
import { CurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

contract UniPoolPairRoundingAttackInvariantsMatrix is UniPoolPairRoundingAttackInvariantsTest, MatrixPreset {
    function setUp() public override {
        _enterMatrix("core", "UniPoolPairRoundingAttackInvariants");
        super.setUp();
        if (_matrixRandom) {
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
}

contract UniPoolPairRoundingAttackAimedInvariantsMatrix is UniPoolPairRoundingAttackAimedInvariantsTest, MatrixPreset {
    function setUp() public override {
        _enterMatrix("core", "UniPoolPairRoundingAttackAimedInvariants");
        super.setUp();
        if (_matrixRandom) {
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
}

contract UniPoolPairRoundingAttackQuietSideInvariantsMatrix is
    UniPoolPairRoundingAttackQuietSideInvariantsTest,
    MatrixPreset
{
    function setUp() public override {
        _enterMatrix("core", "UniPoolPairRoundingAttackQuietSideInvariants");
        super.setUp();
        if (_matrixRandom) {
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
}
