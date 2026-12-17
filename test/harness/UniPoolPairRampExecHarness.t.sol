// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

/// @title Ramp-exec harness: the fill harness (two-ledger windows, versioned bucket reads, spot, pure-curve and
/// net-only-landed previews) + the CACHED invariant `D` window. View getter only ⇒ deploy-compatible.
/// @dev `getCurveParams` resolves `D` through {UniPoolPairRamp.currentAGammaAndD} (FRESH mid-ramp), so the raw
/// `s.invariantD` slot — the value the last committed `tweakPrice` froze at an EARLIER interpolation step — is not
/// otherwise observable. The ramp-vs-execution premise ("`D` changes between the scan and the fill") is pinned as
/// `cachedInvariantD() != getCurveParams().d` while a ramp is in progress.
contract UniPoolPairRampExecHarness is UniPoolPairFillHarness {
    function cachedInvariantD() external view returns (uint256) {
        return Utils._getMainStorage().invariantD;
    }
}

function deployUniPoolPairRampExecHarness() returns (UniPoolPairRampExecHarness harness_) {
    harness_ = UniPoolPairRampExecHarness(
        deployArtifact("test/harness/UniPoolPairRampExecHarness.t.sol:UniPoolPairRampExecHarness", "")
    );
}
