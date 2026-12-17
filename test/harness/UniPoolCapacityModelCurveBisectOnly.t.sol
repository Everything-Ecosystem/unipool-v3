// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolCapacityModelCurve } from "../../src/models/UniPoolCapacityModelCurve.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract UniPoolCapacityModelCurveBisectOnly is UniPoolCapacityModelCurve {
    function _secantSteps() internal pure override returns (uint256 steps_) {
        steps_ = 0;
    }
}

function deployUniPoolCapacityModelCurveBisectOnly() returns (UniPoolCapacityModelCurveBisectOnly model_) {
    model_ = UniPoolCapacityModelCurveBisectOnly(
        deployArtifact("test/harness/UniPoolCapacityModelCurveBisectOnly.t.sol:UniPoolCapacityModelCurveBisectOnly", "")
    );
}
