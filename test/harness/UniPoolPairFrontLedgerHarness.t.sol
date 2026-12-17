// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairFrontLedgerHarness is UniPoolPairFillHarness {
    function forceFrontedYield(bool isToken0, int128 frontedYield) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        t.frontedYield = frontedYield;
    }
}

function deployUniPoolPairFrontLedgerHarness() returns (UniPoolPairFrontLedgerHarness harness_) {
    harness_ = UniPoolPairFrontLedgerHarness(
        deployArtifact("test/harness/UniPoolPairFrontLedgerHarness.t.sol:UniPoolPairFrontLedgerHarness", "")
    );
}
