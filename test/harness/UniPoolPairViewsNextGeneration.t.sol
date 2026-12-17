// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract UniPoolPairViewsNextGeneration is UniPoolPairViews {
    function generation() external pure returns (uint256 generation_) {
        generation_ = 2;
    }
}

function deployUniPoolPairViewsNextGeneration() returns (UniPoolPairViewsNextGeneration views_) {
    views_ = UniPoolPairViewsNextGeneration(
        deployArtifact("test/harness/UniPoolPairViewsNextGeneration.t.sol:UniPoolPairViewsNextGeneration", "")
    );
}
