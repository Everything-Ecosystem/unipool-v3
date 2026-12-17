// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairClaim as Claim } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { SweepBudgetsHarness } from "./SweepBudgetsHarness.t.sol";

contract PayoutBasesZeroClampHarness is SweepBudgetsHarness {
    function payoutBases() external view returns (uint256 fill_, uint256 orderEscrow_, uint256 escrowExit_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        (fill_, orderEscrow_, escrowExit_) =
        (Claim._fillPayoutBase(t), Claim.orderEscrowPayoutBase(t), Claim._escrowExitPayoutBase(t));
    }

    function freeReserve() external view returns (uint256 free_) {
        free_ = Availability._freeReserve(Utils._getMainStorage().token0);
    }
}

function deployPayoutBasesZeroClampHarness() returns (PayoutBasesZeroClampHarness harness_) {
    harness_ = PayoutBasesZeroClampHarness(
        deployArtifact("test/harness/PayoutBasesZeroClampHarness.t.sol:PayoutBasesZeroClampHarness", "")
    );
}
