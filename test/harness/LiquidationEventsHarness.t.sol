// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract LiquidationEventsHarness is UniPoolPairFillHarness {
    function forceInterestMultiplier(bool isToken0, uint256 m) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).interestMultiplier = uint184(m);
    }
}

function deployLiquidationEventsHarness() returns (LiquidationEventsHarness harness_) {
    harness_ = LiquidationEventsHarness(
        deployArtifact("test/harness/LiquidationEventsHarness.t.sol:LiquidationEventsHarness", "")
    );
}
