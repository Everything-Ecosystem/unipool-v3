// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairCapacityHintsExactnessExtremesTest } from "../integration/UniPoolPairCapacityHintsExactness.t.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

contract UniPoolPairCapacityHintsExactnessExtremesMatrix is
    UniPoolPairCapacityHintsExactnessExtremesTest,
    MatrixPreset
{
    function setUp() public override {
        _enterMatrix(
            "MinAMinGamma MinAMaxGamma MaxAMinGamma GammaKnee PastGammaKnee VeryConcentrated MaxAMaxGamma@100",
            "UniPoolPairCapacityHintsExactnessExtremes"
        );
        super.setUp();
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = _presetTier(super._tier());
    }

    function _ann() internal view override returns (uint64 ann_) {
        ann_ = _presetAnn(super._ann());
    }

    function _gamma() internal view override returns (uint64 gamma_) {
        gamma_ = _presetGamma(super._gamma());
    }
}
