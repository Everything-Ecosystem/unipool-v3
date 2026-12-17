// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract FrontSeedHarness is UniPoolPairFillHarness {
    function seedFrontedYield0(int128 front) external {
        Utils._getMainStorage().token0.frontedYield = front;
    }
}

function deployFrontSeedHarness() returns (FrontSeedHarness harness_) {
    harness_ = FrontSeedHarness(deployArtifact("test/harness/FrontSeedHarness.t.sol:FrontSeedHarness", ""));
}
