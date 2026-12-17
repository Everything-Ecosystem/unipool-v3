// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { UniPoolPairCancelOrderFuzzTest } from "../integration/UniPoolPairCancelOrderFuzz.t.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.fuzz.runs = 128
contract UniPoolPairCancelOrderFuzzMatrix is UniPoolPairCancelOrderFuzzTest, MatrixPreset {
    function setUp() public override {
        _enterMatrix("core fuzz -MinAMaxGamma -random", "UniPoolPairCancelOrderFuzz");
        super.setUp();
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = _presetTier(super._tier());
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = _presetPairConfig(super._pairConfig());
    }
}
