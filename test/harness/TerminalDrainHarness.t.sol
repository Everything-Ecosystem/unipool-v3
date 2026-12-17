// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract TerminalDrainHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function spotWad() external view returns (uint256 spot_) {
        spot_ = PriceEma._spotPriceWad(Utils._getMainStorage());
    }

    function drainPricingReserve(bool isToken0) external {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        t.pricingReserve = 0;
    }
}

function deployTerminalDrainHarness() returns (TerminalDrainHarness harness_) {
    harness_ = TerminalDrainHarness(deployArtifact("test/harness/TerminalDrainHarness.t.sol:TerminalDrainHarness", ""));
}
