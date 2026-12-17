// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairLockInvariant6x18Test } from "../integration/UniPoolPairLockInvariant.t.sol";
import { CurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLockInvariantMatrix is UniPoolPairLockInvariant6x18Test, MatrixPreset {
    function setUp() public override {
        _enterMatrix("core", "UniPoolPairLockInvariant");
        if (_matrixRandom) _drawRandomDecimals();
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

    function _genesis() internal view override returns (uint8 d0_, uint8 d1_, uint256 raw0_, uint256 raw1_) {
        if (!_matrixRandom) return super._genesis();
        (d0_, d1_) = (randomDecimals0, randomDecimals1);
        (raw0_, raw1_) = (2_400_000 * uint256(10) ** d0_ + 3, 1000 * uint256(10) ** d1_ + 7);
    }

    function test_lockCampaign_handlerDrivesEveryActionAndTheRitualReenters() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_lockCampaign_handlerDrivesEveryActionAndTheRitualReenters();
    }
}
