// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    UniPoolPairLiquidityPositionInvariantsBase
} from "../integration/UniPoolPairLiquidityPositionInvariants.t.sol";
import { CurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
contract UniPoolPairLiquidityPositionInvariantsMatrix is UniPoolPairLiquidityPositionInvariantsBase, MatrixPreset {
    function setUp() public override {
        _enterMatrix("core", "UniPoolPairLiquidityPositionInvariants");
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

    function _spreadGuardOff() internal view override returns (bool off_) {
        off_ = _onPreset("MinAMinGamma MinAMaxGamma MaxAMinGamma VeryConcentrated GammaKnee") || super._spreadGuardOff();
    }

    function test_positionHandler_batchDoorsLandAndPayWhatTheyReport() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_positionHandler_batchDoorsLandAndPayWhatTheyReport();
    }

    function test_positionHandler_transfersLandAndMoveSharesOnly() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_positionHandler_transfersLandAndMoveSharesOnly();
    }
}
