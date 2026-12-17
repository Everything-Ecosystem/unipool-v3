// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ProjectedSide, TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairFeePotSaturationHarness is UniPoolPairFillHarness {
    function forceFeePot(bool isToken0, uint128 pot, uint128 unrealizedCut) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        t.protocolFeesAccumulated = pot;
        t.unrealizedInterestCut = unrealizedCut;
    }

    function projectedSide(bool isToken0) external view returns (ProjectedSide memory side_) {
        (side_,) = LiquidatePreview.projectSide(isToken0);
    }
}

function deployUniPoolPairFeePotSaturationHarness() returns (UniPoolPairFeePotSaturationHarness harness_) {
    harness_ = UniPoolPairFeePotSaturationHarness(
        deployArtifact("test/harness/UniPoolPairFeePotSaturationHarness.t.sol:UniPoolPairFeePotSaturationHarness", "")
    );
}
