// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { LiquidationResult, TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairLiquidateCommit as LiquidateCommit } from "../../src/libraries/UniPoolPairLiquidateCommit.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

struct SideSeed {
    uint128 pricingReserve;
    uint128 totalBorrowed;
    uint128 reserveShares;
    uint128 frontedYield;
    uint256 totalSupplyShares;
}

struct SideState {
    uint128 pricingReserve;
    uint128 totalBorrowed;
    uint128 reserveShares;
    uint128 reserveDust;
    uint128 frontedYield;
    uint256 totalSupplyShares;
}

contract UpdateLiquidationStorageHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function seedSide(bool isToken0, SideSeed memory seed) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        t.pricingReserve = seed.pricingReserve;
        t.totalBorrowed = seed.totalBorrowed;
        t.reserveShares = seed.reserveShares;
        t.frontedYield = int128(seed.frontedYield);
        t.totalSupplyShares = uint160(seed.totalSupplyShares);
        t.supplyIndex = RAY;
        t.interestMultiplier = uint184(RAY);
        t.scaledBorrow = 0;
        t.reserveDust = 0;
    }

    function commit(int24 lastLiqTick0, int24 lastLiqTick1, LiquidationResult memory r) external {
        LiquidateCommit._updateLiquidationStorage(Utils._getMainStorage(), lastLiqTick0, lastLiqTick1, r);
    }

    function readSide(bool isToken0) external view returns (SideState memory st) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        st = SideState({
            pricingReserve: t.pricingReserve,
            totalBorrowed: t.totalBorrowed,
            reserveShares: t.reserveShares,
            reserveDust: t.reserveDust,
            frontedYield: t.frontedYield > 0 ? uint128(t.frontedYield) : 0,
            totalSupplyShares: t.totalSupplyShares
        });
    }
}

function deployUpdateLiquidationStorageHarness() returns (UpdateLiquidationStorageHarness harness_) {
    harness_ = UpdateLiquidationStorageHarness(
        deployArtifact("test/harness/UpdateLiquidationStorageHarness.t.sol:UpdateLiquidationStorageHarness", "")
    );
}
