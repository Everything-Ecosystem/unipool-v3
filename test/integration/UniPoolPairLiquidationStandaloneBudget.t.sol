// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { UniPoolPairLiquidationLadderFixture } from "./UniPoolPairLiquidationLadderFixture.t.sol";

contract UniPoolPairLiquidationStandaloneBudgetTest is UniPoolPairLiquidationLadderFixture {
    uint256 internal constant SPEC_BUDGET = 10;
    uint256 internal constant AGE = 30 days;

    function _seedDue(uint256 perSide) internal {
        _seedDueLadders(perSide, AGE);
        (uint256 due0, uint256 due1) = _dueTicks();
        assertEq(due0, perSide, "every seeded token0 tick is due");
        assertEq(due1, perSide, "every seeded token1 tick is due");
    }

    function test_liquidate_zeroArgSettlesTenTicksPerSideThenTheRest() public {
        _seedDue(SPEC_BUDGET + 1);

        LiquidationResult memory first = pair.liquidate();

        assertEq(first.liquidatedTicks0, SPEC_BUDGET, "spec: liquidate() settles STANDALONE_LIQUIDATION_ITER = 10");
        assertEq(first.liquidatedTicks1, SPEC_BUDGET, "the 10 is per side, not shared between the sides");
        assertTrue(first.parked0, "a due token0 tick past the budget parks the side");
        assertTrue(first.parked1, "a due token1 tick past the budget parks the side");
        (uint256 live0, uint256 live1) = _liveLoans();
        assertEq(live0, 1, "one token0 loan waits for the next call");
        assertEq(live1, 1, "one token1 loan waits for the next call");

        LiquidationResult memory second = pair.liquidate();

        assertEq(second.liquidatedTicks0, 1, "the second call settles the token0 remainder");
        assertEq(second.liquidatedTicks1, 1, "the second call settles the token1 remainder");
        assertFalse(second.parked0, "both flags false: the token0 backlog drained");
        assertFalse(second.parked1, "both flags false: the token1 backlog drained");
        (live0, live1) = _liveLoans();
        assertEq(live0 + live1, 0, "no loan left");
    }

    function test_liquidate_zeroArgDrainsAnExactFitBacklogWithoutParking() public {
        _seedDue(SPEC_BUDGET);

        LiquidationResult memory res = pair.liquidate();

        assertEq(res.liquidatedTicks0, SPEC_BUDGET, "the budget covers every due token0 tick");
        assertEq(res.liquidatedTicks1, SPEC_BUDGET, "the budget covers every due token1 tick");
        assertFalse(res.parked0, "a budget that ends on the last due tick does not park token0");
        assertFalse(res.parked1, "a budget that ends on the last due tick does not park token1");
        (uint256 live0, uint256 live1) = _liveLoans();
        assertEq(live0 + live1, 0, "the backlog drained in one call");
    }
}
