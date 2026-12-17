// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract UniPoolFactoryNextGeneration is UniPoolFactory {
    function generation() external pure returns (uint256 generation_) {
        generation_ = 2;
    }
}

function deployUniPoolFactoryNextGeneration() returns (UniPoolFactoryNextGeneration factory_) {
    factory_ = UniPoolFactoryNextGeneration(
        deployArtifact("test/harness/UniPoolFactoryNextGeneration.t.sol:UniPoolFactoryNextGeneration", "")
    );
}
