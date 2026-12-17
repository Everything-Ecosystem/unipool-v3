// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairSwap as SwapLib } from "../../src/libraries/UniPoolPairSwap.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract ReconstructCurveHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function extCurve() external view returns (CryptoSwapMath.CurveState memory) {
        return SwapLib._getSwapInfoFromStorage(true).curve;
    }
}

function deployReconstructCurveHarness() returns (ReconstructCurveHarness harness_) {
    harness_ = ReconstructCurveHarness(
        deployArtifact("test/harness/ReconstructCurveHarness.t.sol:ReconstructCurveHarness", "")
    );
}
