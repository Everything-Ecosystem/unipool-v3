// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairAllExitsSolvencyInvariantBase } from "../integration/UniPoolPairLenderProtectionInvariant.t.sol";
import { ObservedCurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.invariant.runs = 50
/// forge-config: default.invariant.depth = 90
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairAllExitsSolvencyInvariantMatrix is UniPoolPairAllExitsSolvencyInvariantBase, MatrixPreset {
    function setUp() public override {
        _enterMatrix("core fuzz wide", "UniPoolPairAllExitsSolvencyInvariant");
        super.setUp();
        if (_matrixRandom) {
            _applyRandomFees(IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner);
            targetContract(
                address(
                    new ObservedCurveRampHandler(
                        IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner, handler
                    )
                )
            );
        }
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = _presetTier(super._tier());
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = _presetPairConfig(super._pairConfig());
    }

    function test_inv1_borrowWarpBurn_gapIsRoundingDust() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_inv1_borrowWarpBurn_gapIsRoundingDust();
    }

    function test_driverStillReachesTheLentCollateralState() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) {
            _assertTheDriverOpensNoLoan("max A and gamma lend at no tick past the 0.3 % grid's tick buffer either");
        } else {
            super.test_driverStillReachesTheLentCollateralState();
        }
    }
}
