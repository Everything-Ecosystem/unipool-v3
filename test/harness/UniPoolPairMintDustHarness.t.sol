// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairInternalsHarness } from "./UniPoolPairInternalsHarness.t.sol";

contract UniPoolPairMintDustHarness is UniPoolPairInternalsHarness {
    function forceSideLedger(
        bool isToken0,
        uint128 pricingReserve,
        uint128 reserveShares,
        uint128 reserveDust,
        uint256 supplyIndex
    ) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        t.totalSupplyShares = uint160(t.totalSupplyShares - t.reserveShares + reserveShares);
        t.pricingReserve = pricingReserve;
        t.reserveShares = reserveShares;
        t.reserveDust = reserveDust;
        t.supplyIndex = supplyIndex;
    }
}

function deployUniPoolPairMintDustHarness() returns (UniPoolPairMintDustHarness harness_) {
    harness_ = UniPoolPairMintDustHarness(
        deployArtifact("test/harness/UniPoolPairMintDustHarness.t.sol:UniPoolPairMintDustHarness", "")
    );
}
