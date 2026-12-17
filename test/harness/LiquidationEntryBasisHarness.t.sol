// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairLedgerHarness } from "./UniPoolPairLedgerHarness.t.sol";

/// @title Harness: the ledger-reading pair plus a direct interest-multiplier forcer, so the borrow↔liquidation
/// multiplier-basis mismatch is exercised on a deterministic seasoned state without warp/utilization
/// calibration (the {UniPoolPairInternalsHarness} `forceSupplyIndex` pattern, for the borrow multiplier `M`).
contract LiquidationEntryBasisHarness is UniPoolPairLedgerHarness {
    function forceInterestMultiplier(bool isToken0, uint256 m) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).interestMultiplier = uint184(m);
    }
}

function deployLiquidationEntryBasisHarness() returns (LiquidationEntryBasisHarness harness_) {
    harness_ = LiquidationEntryBasisHarness(
        deployArtifact("test/harness/LiquidationEntryBasisHarness.t.sol:LiquidationEntryBasisHarness", "")
    );
}
