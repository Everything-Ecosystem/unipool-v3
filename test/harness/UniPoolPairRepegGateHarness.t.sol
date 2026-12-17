// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepeg as Repeg } from "../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract UniPoolPairRepegGateHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function forcePostLossCheckpoint(uint128 reserve) external returns (bool ok_, uint256 virtualPrice_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = reserve;
        s.token1.pricingReserve = reserve;
        s.token0.reserveShares = reserve;
        s.token1.reserveShares = reserve;
        s.token0.totalSupplyShares = uint160(reserve);
        s.token1.totalSupplyShares = uint160(reserve);
        ok_ = Repeg.refreshCheckpoint(s, Utils._lpSupply(s));
        virtualPrice_ = s.virtualPrice;
    }

    function allowedExtraProfitView() external view returns (uint256 allowedExtraProfit_) {
        allowedExtraProfit_ = Utils._getMainStorage().allowedExtraProfit;
    }

    function virtualPriceView() external view returns (uint256 virtualPrice_) {
        virtualPrice_ = Utils._getMainStorage().virtualPrice;
    }
}

function deployUniPoolPairRepegGateHarness() returns (UniPoolPairRepegGateHarness harness_) {
    harness_ = UniPoolPairRepegGateHarness(
        deployArtifact("test/harness/UniPoolPairRepegGateHarness.t.sol:UniPoolPairRepegGateHarness", "")
    );
}
