// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { UniPoolPairMoveLoanTickFuzzTest } from "../integration/UniPoolPairMoveLoanTickFuzz.t.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.fuzz.runs = 256
contract UniPoolPairMoveLoanTickFuzzMatrix is UniPoolPairMoveLoanTickFuzzTest, MatrixPreset {
    function setUp() public override {
        _enterMatrix("core fuzz -random", "UniPoolPairMoveLoanTickFuzz");
        super.setUp();
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = _presetTier(super._tier());
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = _presetPairConfig(super._pairConfig());
    }

    function testFuzz_moveLoanTick_collateralAtATickIsPathIndependent(
        bool isToken0,
        uint128 amount,
        uint8 offset,
        int16 detour,
        uint16 warpHours
    ) public override {
        if (_onPreset("MaxAMaxGamma@1000")) {
            vm.skip(true, "max A and gamma on the 0.1 % grid leave the moves no room");
        }
        super.testFuzz_moveLoanTick_collateralAtATickIsPathIndependent(isToken0, amount, offset, detour, warpHours);
    }
}
