// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairDrainHarness is UniPoolPairFillHarness {
    function drainPricingReserve(bool isToken0) external {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        t.pricingReserve = 0;
    }
}

function deployUniPoolPairDrainHarness() returns (UniPoolPairDrainHarness harness_) {
    harness_ = UniPoolPairDrainHarness(
        deployArtifact("test/harness/UniPoolPairDrainHarness.t.sol:UniPoolPairDrainHarness", "")
    );
}
