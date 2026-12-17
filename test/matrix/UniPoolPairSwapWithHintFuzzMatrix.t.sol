// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairSwapWithHintFuzzTest } from "../integration/UniPoolPairSwapWithHintFuzz.t.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.fuzz.runs = 256
contract UniPoolPairSwapWithHintFuzzMatrix is UniPoolPairSwapWithHintFuzzTest, MatrixPreset {
    function setUp() public override {
        _enterMatrix(
            "Default@17 Default@100 Default@1000 MinAMinGamma MinAMaxGamma MaxAMinGamma GammaKnee VeryConcentrated "
            "MinAMinGamma@17 MinAMinGamma@100 MinAMinGamma@1000 VeryConcentrated@17 VeryConcentrated@100 "
            "VeryConcentrated@1000 random",
            "UniPoolPairSwapWithHintFuzz"
        );
        if (_matrixRandom) _drawRandomDecimals();
        super.setUp();
        if (_matrixRandom) _applyRandomFees(IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner);
    }

    function _decimals0() internal view override returns (uint8 decimals_) {
        decimals_ = _matrixRandom ? randomDecimals0 : super._decimals0();
    }

    function _decimals1() internal view override returns (uint8 decimals_) {
        decimals_ = _matrixRandom ? randomDecimals1 : super._decimals1();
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
