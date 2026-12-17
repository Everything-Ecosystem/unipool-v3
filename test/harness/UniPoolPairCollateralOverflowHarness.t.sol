// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract UniPoolPairCollateralOverflowHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function seedTickCollateral(bool isToken0, int24 tick, uint128 collateral) external {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        t.tick[Ticks._calcTickId(tick, t.tickVersion[tick])].collateral = collateral;
    }
}

function deployUniPoolPairCollateralOverflowHarness() returns (UniPoolPairCollateralOverflowHarness harness_) {
    harness_ = UniPoolPairCollateralOverflowHarness(
        deployArtifact(
            "test/harness/UniPoolPairCollateralOverflowHarness.t.sol:UniPoolPairCollateralOverflowHarness", ""
        )
    );
}
