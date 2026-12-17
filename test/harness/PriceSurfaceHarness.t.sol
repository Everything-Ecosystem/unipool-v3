// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract PriceSurfaceHarness is UniPoolPairFillHarness {
    function seedStarvedRepeg(uint256 oracleBps, uint256 xcpProfitMultiple) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 oracle = s.priceScale * oracleBps / 10_000;
        s.priceOracle = oracle;
        s.lastPrices = oracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.xcpProfit = s.xcpProfit * xcpProfitMultiple;
    }

    function starveRepeg(uint256 oracleBps, uint256 shortfallBps) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 oracle = s.priceScale * oracleBps / 10_000;
        s.priceOracle = oracle;
        s.lastPrices = oracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.xcpProfit = s.virtualPrice * s.virtualPrice / 1e18 * (10_000 + shortfallBps) / 10_000;
    }
}

function deployPriceSurfaceHarness() returns (PriceSurfaceHarness harness_) {
    harness_ = PriceSurfaceHarness(deployArtifact("test/harness/PriceSurfaceHarness.t.sol:PriceSurfaceHarness", ""));
}
