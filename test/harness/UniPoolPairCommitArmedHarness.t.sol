// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { UniPoolPairLiquidate as Liquidate } from "../../src/libraries/UniPoolPairLiquidate.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairCommitArmedHarness is UniPoolPairFillHarness {
    function stabilizeWithResult() external returns (LiquidationResult memory result_) {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
    }

    function previewPreambleResult() external view returns (LiquidationResult memory result_) {
        result_ = LiquidatePreview.previewPreamble();
    }
}

function deployUniPoolPairCommitArmedHarness() returns (UniPoolPairCommitArmedHarness harness_) {
    harness_ = UniPoolPairCommitArmedHarness(
        deployArtifact("test/harness/UniPoolPairCommitArmedHarness.t.sol:UniPoolPairCommitArmedHarness", "")
    );
}
