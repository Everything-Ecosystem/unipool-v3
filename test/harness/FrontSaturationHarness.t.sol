// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract FrontSaturationHarness is UniPoolPairFillHarness {
    function forceFrontedYield(bool isToken0, int128 front) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).frontedYield = front;
    }

    function signedFront(bool isToken0) external view returns (int128 front_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        front_ = (isToken0 ? s.token0 : s.token1).frontedYield;
    }
}

function deployFrontSaturationHarness() returns (FrontSaturationHarness harness_) {
    harness_ =
        FrontSaturationHarness(deployArtifact("test/harness/FrontSaturationHarness.t.sol:FrontSaturationHarness", ""));
}
