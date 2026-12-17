// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairClaim as Claim } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { SweepBudgetsHarness } from "./SweepBudgetsHarness.t.sol";

contract SweepBudgetLedgersHarness is SweepBudgetsHarness {
    function escrowExitBase() external view returns (uint256 base_) {
        base_ = Claim._escrowExitPayoutBase(Utils._getMainStorage().token0);
    }

    function escrowExitBaseAfterDebit(uint128 principal) external returns (uint256 base_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        t.orderBalance -= principal;
        t.lentOrderTotal -= principal;
        base_ = Claim._escrowExitPayoutBase(t);
        t.orderBalance += principal;
        t.lentOrderTotal += principal;
    }

    function freeReserve() external view returns (uint256 free_) {
        free_ = Availability._freeReserve(Utils._getMainStorage().token0);
    }

    function freeReserveAfterFills(uint256 growthBooked, uint256 custodyDebit, uint256 lentPrincipalFilled)
        external
        view
        returns (uint256 free_)
    {
        free_ = Claim.freeReserveAfterFills(
            Utils._getMainStorage().token0, growthBooked, custodyDebit, lentPrincipalFilled
        );
    }

    function applyFillsThenReadFreeReserve(uint256 growthBooked, uint256 custodyDebit, uint256 lentPrincipalFilled)
        external
        returns (uint256 free_, int256 frontedAfter_)
    {
        TokenStorage storage t = Utils._getMainStorage().token0;
        Claim._applyFillCustody(t, growthBooked, growthBooked, custodyDebit, lentPrincipalFilled);
        (free_, frontedAfter_) = (Availability._freeReserve(t), t.frontedYield);
    }
}

function deploySweepBudgetLedgersHarness() returns (SweepBudgetLedgersHarness harness_) {
    harness_ = SweepBudgetLedgersHarness(
        deployArtifact("test/harness/SweepBudgetLedgersHarness.t.sol:SweepBudgetLedgersHarness", "")
    );
}
