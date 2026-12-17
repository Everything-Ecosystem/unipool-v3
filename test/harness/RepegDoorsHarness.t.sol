// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract RepegDoorsHarness is UniPoolPairFillHarness {
    function seedStarvedRepeg(uint256 oracleBps, uint256 xcpProfitMultiple) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 oracle = s.priceScale * oracleBps / 10_000;
        s.priceOracle = oracle;
        s.lastPrices = oracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.xcpProfit = s.xcpProfit * xcpProfitMultiple;
    }

    function priceScaleView() external view returns (uint256 priceScale_) {
        priceScale_ = Utils._getMainStorage().priceScale;
    }

    function virtualPriceView() external view returns (uint256 virtualPrice_) {
        virtualPrice_ = Utils._getMainStorage().virtualPrice;
    }
}

function deployRepegDoorsHarness() returns (RepegDoorsHarness harness_) {
    harness_ = RepegDoorsHarness(deployArtifact("test/harness/RepegDoorsHarness.t.sol:RepegDoorsHarness", ""));
}
