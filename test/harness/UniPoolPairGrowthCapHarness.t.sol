// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairGrowthCapHarness is UniPoolPairFillHarness {
    function setSupplyIndex(bool isToken0, uint256 supplyIndex) external {
        if (isToken0) {
            Utils._getMainStorage().token0.supplyIndex = supplyIndex;
        } else {
            Utils._getMainStorage().token1.supplyIndex = supplyIndex;
        }
    }
}

function deployUniPoolPairGrowthCapHarness() returns (UniPoolPairGrowthCapHarness harness_) {
    harness_ = UniPoolPairGrowthCapHarness(
        deployArtifact("test/harness/UniPoolPairGrowthCapHarness.t.sol:UniPoolPairGrowthCapHarness", "")
    );
}
