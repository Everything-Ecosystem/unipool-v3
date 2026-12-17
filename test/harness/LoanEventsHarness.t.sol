// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract LoanEventsHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }
}

function deployLoanEventsHarness() returns (LoanEventsHarness harness_) {
    harness_ = LoanEventsHarness(deployArtifact("test/harness/LoanEventsHarness.t.sol:LoanEventsHarness", ""));
}
