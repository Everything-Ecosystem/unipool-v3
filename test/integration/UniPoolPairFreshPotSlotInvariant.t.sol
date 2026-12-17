// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";

import { FreshPotSlotHandler, UniPoolPairFreshPotSlotFixture } from "./UniPoolPairFreshPotSlotFixture.t.sol";

contract UniPoolPairFreshPotSlotInvariantTest is UniPoolPairFreshPotSlotFixture {
    FreshPotSlotHandler internal handler;

    function setUp() public override {
        super.setUp();
        uint256 seed = vm.envOr("UNIPOOL_V3_CURVE_SEED", vm.randomUint());
        console.log("pair seed", seed);
        _open(_comboOf(seed));
        handler = new FreshPotSlotHandler(pair, token0, token1, pair.spotTick());
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = FreshPotSlotHandler.deposit.selector;
        selectors[1] = FreshPotSlotHandler.depositBoth.selector;
        selectors[2] = FreshPotSlotHandler.place.selector;
        selectors[3] = FreshPotSlotHandler.fill.selector;
        selectors[4] = FreshPotSlotHandler.swap.selector;
        selectors[5] = FreshPotSlotHandler.close.selector;
        selectors[6] = FreshPotSlotHandler.exitOrder.selector;
        selectors[7] = FreshPotSlotHandler.warp.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_everyCellSlotReadsThroughItsTag() public view {
        _assertWindow(handler.center(), handler.window(), "invariant");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_thePoolIsNeverShortOfItsFreshPots() public {
        _check("invariant");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_noCellOwesOrLosesMoreThanItsDepositsAndFills() public view {
        _assertCellBooks(handler, "invariant");
    }

    function afterInvariant() public view {
        console.log("calls", handler.calls());
        console.log("fresh bookings", handler.freshBookings());
        console.log("fresh drains", handler.freshDrains());
        console.log("fresh slots written by a fill or a join", handler.freshMaterializations());
        console.log("dirty drains", handler.dirtyDrains());
        console.log("drained reopens", handler.drainedReopens());
        console.log("exits paid exactly their quote", handler.quotedExits());
    }
}
