// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    UniPoolLiquidityPositionManagerInvariantsTest
} from "../integration/UniPoolLiquidityPositionManagerInvariants.t.sol";
import { CurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
contract UniPoolLiquidityPositionManagerInvariantsMatrix is
    UniPoolLiquidityPositionManagerInvariantsTest,
    MatrixPreset
{
    function setUp() public override {
        _enterMatrix("core", "UniPoolLiquidityPositionManagerInvariants");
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

    function test_managerHandler_everyDoorLandsAndKeepsTheBooks() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_managerHandler_everyDoorLandsAndKeepsTheBooks();
    }

    function test_managerHandler_closesPayTheirPreviewOverElapsedTimeAndTheirOwnLiquidation() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_managerHandler_closesPayTheirPreviewOverElapsedTimeAndTheirOwnLiquidation();
    }
}
