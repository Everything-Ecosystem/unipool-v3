// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ProjectedSide, TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairActorRoundingHarness is UniPoolPairFillHarness {
    function forceSideLedger(
        bool isToken0,
        uint128 pricingReserve,
        uint128 reserveShares,
        uint128 reserveDust,
        uint256 supplyIndex
    ) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        t.totalSupplyShares = t.totalSupplyShares - t.reserveShares + reserveShares;
        t.pricingReserve = pricingReserve;
        t.reserveShares = reserveShares;
        t.reserveDust = reserveDust;
        t.supplyIndex = supplyIndex;
    }

    function projectedSide(bool isToken0) external view returns (ProjectedSide memory side_) {
        (side_,) = LiquidatePreview.projectSide(isToken0);
    }

    function committedLendBudget(bool isToken0) external view returns (uint256 budget_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        budget_ = Availability._lendBudget(t, t.pricingReserve);
    }
}

function deployUniPoolPairActorRoundingHarness() returns (UniPoolPairActorRoundingHarness harness_) {
    harness_ = UniPoolPairActorRoundingHarness(
        deployArtifact("test/harness/UniPoolPairActorRoundingHarness.t.sol:UniPoolPairActorRoundingHarness", "")
    );
}
