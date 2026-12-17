// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { WipeSideHarness } from "./WipeSideHarness.t.sol";

contract BurnClaimSideHarness is WipeSideHarness {
    function setSideClaim(bool isToken0, uint128 pricingReserve, uint128 reserveShares) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        t.totalSupplyShares = t.totalSupplyShares - t.reserveShares + reserveShares;
        t.reserveShares = reserveShares;
        t.reserveDust = 0;
        t.reserveDustFraction = 0;
        t.pricingReserve = pricingReserve;
    }
}

function deployBurnClaimSideHarness() returns (BurnClaimSideHarness harness_) {
    harness_ = BurnClaimSideHarness(deployArtifact("test/harness/BurnClaimSideHarness.t.sol:BurnClaimSideHarness", ""));
}
