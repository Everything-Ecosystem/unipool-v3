// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract PartialUnlendHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function seedToken0Index(uint256 supplyIndex) external {
        TokenStorage storage t = Utils._getMainStorage().token0;
        uint128 shares = uint128(uint256(t.pricingReserve) * RAY / supplyIndex);
        t.reserveShares = shares;
        t.totalSupplyShares = uint160(shares);
        t.supplyIndex = supplyIndex;
    }

    function supplyBalance0() external view returns (uint128 balance_) {
        balance_ = Utils._getMainStorage().token0.supplyBalance;
    }

    function totalSupplyShares0() external view returns (uint256 shares_) {
        shares_ = Utils._getMainStorage().token0.totalSupplyShares;
    }
}

function deployPartialUnlendHarness() returns (PartialUnlendHarness harness_) {
    harness_ = PartialUnlendHarness(deployArtifact("test/harness/PartialUnlendHarness.t.sol:PartialUnlendHarness", ""));
}
