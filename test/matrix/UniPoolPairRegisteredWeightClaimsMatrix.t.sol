// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRegisteredWeightInvariantsTest } from "../integration/UniPoolPairRegisteredWeightClaims.t.sol";
import { CurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 32
contract UniPoolPairRegisteredWeightInvariantsMatrix is UniPoolPairRegisteredWeightInvariantsTest, MatrixPreset {
    function setUp() public override {
        _enterMatrix("core", "UniPoolPairRegisteredWeightInvariants");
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
