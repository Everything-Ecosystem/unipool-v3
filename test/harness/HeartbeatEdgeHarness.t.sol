// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { ScaledDebtUnwindHarness } from "./ScaledDebtUnwindHarness.t.sol";

contract HeartbeatEdgeHarness is ScaledDebtUnwindHarness {
    function drainPricingReserve(bool isToken0) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        t.pricingReserve = 0;
    }
}

function deployHeartbeatEdgeHarness() returns (HeartbeatEdgeHarness harness_) {
    harness_ = HeartbeatEdgeHarness(deployArtifact("test/harness/HeartbeatEdgeHarness.t.sol:HeartbeatEdgeHarness", ""));
}
