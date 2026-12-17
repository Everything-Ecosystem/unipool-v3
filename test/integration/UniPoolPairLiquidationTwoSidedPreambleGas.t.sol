// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairLiquidationLadderFixture } from "./UniPoolPairLiquidationLadderFixture.t.sol";

contract UniPoolPairLiquidationTwoSidedPreambleGasTest is UniPoolPairLiquidationLadderFixture {
    uint256 internal constant SPEC_BUDGET = 64;
    uint256 internal constant PER_SIDE = 2 * SPEC_BUDGET;
    uint256 internal constant AGE = 365 days;
    uint256 internal constant GAS_CEILING = 6_200_000;

    function _seedFirstTimeBacklogOnBothSides() internal {
        _seedDueLadders(PER_SIDE, AGE);
        (uint256 due0, uint256 due1) = _dueTicks();
        assertEq(due0, PER_SIDE, "every seeded token0 tick is due");
        assertEq(due1, PER_SIDE, "every seeded token1 tick is due");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_stabilize_twoSidedFirstTimeBacklogSettlesTheBudgetPerSideUnderTheCeiling() public {
        _seedFirstTimeBacklogOnBothSides();

        uint256 before = gasleft();
        pair.stabilize();
        uint256 used = before - gasleft();

        (uint256 live0, uint256 live1) = _liveLoans();
        assertEq(
            PER_SIDE - live0, SPEC_BUDGET, "spec: the preamble settles PREAMBLE_LIQUIDATION_ITER = 64 token0 ticks"
        );
        assertEq(PER_SIDE - live1, SPEC_BUDGET, "spec: and 64 token1 ticks, 2 x 64 in all");
        assertLt(
            used,
            GAS_CEILING,
            "spec: ~5.7M gas for 2 x 64 first-time ticks (via-IR); ceiling 6.2M, legacy codegen measures 5.87M"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swap_refusedByTheParkedFencePaysTheSameBoundedPreamble() public {
        _seedFirstTimeBacklogOnBothSides();
        token0.mint(taker, 1e18);
        vm.prank(taker);
        token0.approve(address(pair), type(uint256).max);
        bytes memory swapCall = abi.encodeWithSignature(
            "swap((uint128,uint128,bool,address,bytes))",
            SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" })
        );

        vm.prank(taker);
        uint256 before = gasleft();
        (bool ok, bytes memory ret) = address(pair).call(swapCall);
        uint256 used = before - gasleft();

        assertFalse(ok, "both sides stay parked past the budget, so the swap is fenced");
        assertEq(bytes4(ret), IUniPoolPairCore.UniPoolPairLiquidationParked.selector, "the parked fence refuses it");
        (uint256 live0, uint256 live1) = _liveLoans();
        assertEq(live0 + live1, 2 * PER_SIDE, "the refused entry rolls its settle back");
        assertLt(
            used,
            GAS_CEILING,
            "spec: the 2 x 64 settle is paid even when the fence then refuses the entry; ceiling 6.2M (spec ~5.7M)"
        );
    }
}
