// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract SpotHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function spotWad() external view returns (uint256 spot_) {
        spot_ = PriceEma._spotPriceWad(Utils._getMainStorage());
    }
}

function deploySpotHarness() returns (SpotHarness harness_) {
    harness_ = SpotHarness(deployArtifact("test/harness/SpotHarness.t.sol:SpotHarness", ""));
}
