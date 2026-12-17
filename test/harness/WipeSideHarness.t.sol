// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract WipeSideHarness is UniPoolPairFillHarness {
    function wipeSide(bool isToken0) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        t.totalSupplyShares -= t.reserveShares;
        t.reserveShares = 0;
        t.reserveDust = 0;
        t.pricingReserve = 0;
    }
}

function deployWipeSideHarness() returns (WipeSideHarness harness_) {
    harness_ = WipeSideHarness(deployArtifact("test/harness/WipeSideHarness.t.sol:WipeSideHarness", ""));
}
