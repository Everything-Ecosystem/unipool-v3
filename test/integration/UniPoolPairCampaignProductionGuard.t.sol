// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairCampaignInvariantHarness } from "./UniPoolPairCampaignInvariantHarness.t.sol";

/// forge-config: default.invariant.runs = 16
/// forge-config: default.invariant.depth = 64
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 16
/// forge-config: ci.invariant.depth = 64
/// forge-config: ci.invariant.fail-on-revert = false
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairCampaignProductionGuardTest is UniPoolPairCampaignInvariantHarness {
    string internal constant GUARD_REFUSES_THE_REPLAYS_FILL =
        "the replay reaches a lent re-home past the cap only through one large same-block fill, which the swap price guard refuses";

    string internal constant OWN_PAIR_ONLY = "the harness replays this sequence on its own pair only";

    function test_twoBucketCap_aRehomedLentCancelPastTheCapMovesTheCapByItsRoundingCutOnly() public override {
        vm.skip(true, GUARD_REFUSES_THE_REPLAYS_FILL);
    }

    function test_burn_refusedWhereItsInterestCannotBeFronted_isARefusalItsDoorNames() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_moveLoan_refusedWhereTheSideIsPastItsCap_isARefusalItsDoorNames() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_setUp_theCampaignRunsUnderTheProductionSwapPriceGuard() public view {
        assertEq(
            _v().getSwapPriceToleranceBps(),
            DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS,
            "the campaign's pair keeps the default ten percent swap price guard"
        );
        assertGe(_v().getTickBuffer(), DefaultPairConfig.TICK_BUFFER, "and at least the guarded tick buffer");
    }

    function _spreadGuardOff() internal pure override returns (bool off_) { }
}
