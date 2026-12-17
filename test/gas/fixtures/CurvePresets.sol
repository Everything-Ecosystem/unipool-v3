// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    A_MULTIPLIER,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";

struct CurvePreset {
    string name;
    uint64 ann;
    uint64 gamma;
}

library CurvePresets {
    uint64 internal constant ANN_A10 = uint64(10 * 4 * A_MULTIPLIER);
    uint64 internal constant ANN_A1000 = uint64(1000 * 4 * A_MULTIPLIER);
    uint64 internal constant GAMMA_0_001 = 1e15;
    uint64 internal constant GAMMA_0_1 = 1e17;

    function flattest() internal pure returns (CurvePreset memory preset_) {
        preset_ = CurvePreset({ name: unicode"A 0.1, γ 1e-8", ann: uint64(MIN_A), gamma: uint64(MIN_GAMMA) });
    }

    function maxAMinGamma() internal pure returns (CurvePreset memory preset_) {
        preset_ = CurvePreset({ name: unicode"A 10000, γ 1e-8", ann: uint64(MAX_A), gamma: uint64(MIN_GAMMA) });
    }

    function minAMaxGamma() internal pure returns (CurvePreset memory preset_) {
        preset_ = CurvePreset({ name: unicode"A 0.1, γ 0.2", ann: uint64(MIN_A), gamma: uint64(MAX_GAMMA) });
    }

    function defaultCurve() internal pure returns (CurvePreset memory preset_) {
        preset_ =
            CurvePreset({ name: unicode"A 100, γ 0.01", ann: DefaultPairConfig.ANN, gamma: DefaultPairConfig.GAMMA });
    }

    function ceiling() internal pure returns (CurvePreset memory preset_) {
        preset_ = CurvePreset({ name: unicode"A 10000, γ 0.2", ann: uint64(MAX_A), gamma: uint64(MAX_GAMMA) });
    }

    function every() internal pure returns (CurvePreset[] memory presets_) {
        presets_ = new CurvePreset[](10);
        presets_[0] = flattest();
        presets_[1] = maxAMinGamma();
        presets_[2] = minAMaxGamma();
        presets_[3] = CurvePreset({ name: unicode"A 10, γ 0.001", ann: ANN_A10, gamma: GAMMA_0_001 });
        presets_[4] = defaultCurve();
        presets_[5] = CurvePreset({ name: unicode"A 1000, γ 0.02", ann: ANN_A1000, gamma: uint64(MAX_GAMMA_SMALL) });
        presets_[6] =
            CurvePreset({ name: unicode"A 1000, γ 0.02 + 1e-18", ann: ANN_A1000, gamma: uint64(MAX_GAMMA_SMALL + 1) });
        presets_[7] = CurvePreset({ name: unicode"A 1000, γ 0.1", ann: ANN_A1000, gamma: GAMMA_0_1 });
        presets_[8] = CurvePreset({ name: unicode"A 10000, γ 0.1", ann: uint64(MAX_A), gamma: GAMMA_0_1 });
        presets_[9] = ceiling();
    }

    function corners() internal pure returns (CurvePreset[] memory presets_) {
        presets_ = new CurvePreset[](5);
        presets_[0] = flattest();
        presets_[1] = maxAMinGamma();
        presets_[2] = minAMaxGamma();
        presets_[3] = defaultCurve();
        presets_[4] = ceiling();
    }
}
