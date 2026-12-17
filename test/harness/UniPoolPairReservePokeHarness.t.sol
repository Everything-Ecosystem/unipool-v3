// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairReservePokeHarness is UniPoolPairFillHarness {
    function pokePricingReserve(bool isToken0, uint128 value) external {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        t.pricingReserve = value;
    }
}

function deployUniPoolPairReservePokeHarness() returns (UniPoolPairReservePokeHarness harness_) {
    harness_ = UniPoolPairReservePokeHarness(
        deployArtifact("test/harness/UniPoolPairReservePokeHarness.t.sol:UniPoolPairReservePokeHarness", "")
    );
}
