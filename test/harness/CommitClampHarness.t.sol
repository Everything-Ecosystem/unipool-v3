// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UpdateLiquidationStorageHarness } from "./UpdateLiquidationStorageHarness.t.sol";

struct ClampLedgers {
    uint128 pricingReserve;
    uint128 totalBorrowed;
    uint128 reserveShares;
    uint256 totalSupplyShares;
    uint128 lentCollatTotal;
    int128 frontedYield;
}

contract CommitClampHarness is UpdateLiquidationStorageHarness {
    function seedLentCollateral(bool isToken0, uint128 lentCollatTotal) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).lentCollatTotal = lentCollatTotal;
    }

    function seedFront(bool isToken0, int128 frontedYield) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).frontedYield = frontedYield;
    }

    function ledgers(bool isToken0) external view returns (ClampLedgers memory l_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        l_ = ClampLedgers({
            pricingReserve: t.pricingReserve,
            totalBorrowed: t.totalBorrowed,
            reserveShares: t.reserveShares,
            totalSupplyShares: t.totalSupplyShares,
            lentCollatTotal: t.lentCollatTotal,
            frontedYield: t.frontedYield
        });
    }
}

function deployCommitClampHarness() returns (CommitClampHarness harness_) {
    harness_ = CommitClampHarness(deployArtifact("test/harness/CommitClampHarness.t.sol:CommitClampHarness", ""));
}
