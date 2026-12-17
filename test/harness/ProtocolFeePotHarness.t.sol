// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ProjectedSide } from "../../src/UniPoolTypes.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract ProtocolFeePotHarness is UniPoolPairFillHarness {
    function projectedSide(bool isToken0) external view returns (ProjectedSide memory side_) {
        (side_,) = LiquidatePreview.projectSide(isToken0);
    }
}

function deployProtocolFeePotHarness() returns (ProtocolFeePotHarness harness_) {
    harness_ =
        ProtocolFeePotHarness(deployArtifact("test/harness/ProtocolFeePotHarness.t.sol:ProtocolFeePotHarness", ""));
}
