// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { openPair } from "../utils/OpenPair.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactoryPauseBatchTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;

    IUniPoolPair internal open;
    IUniPoolPair internal born;

    function setUp() public override {
        super.setUp();
        open = IUniPoolPair(address(pair));
        born = _create();
    }

    function _create() internal returns (IUniPoolPair created_) {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        (created_,) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, defaultPairCreationConfig()
        );
    }

    function _list(IUniPoolPair a) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = a;
    }

    function _list(IUniPoolPair a, IUniPoolPair b) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](2);
        pairs_[0] = a;
        pairs_[1] = b;
    }

    function _expectInvalidMask() internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPauseMask.selector);
    }

    function test_pausePresets_matchTheNumbersTheRunbookTellsOperatorsToPass() public pure {
        assertEq(PairConstants.PAUSE_SWAP, 0x1, "PAUSE_SWAP");
        assertEq(PairConstants.PAUSE_TRADE_GROUP, 0x10000003, "PAUSE_TRADE_GROUP");
        assertEq(PairConstants.PAUSE_ENTRY, 0x190007ff, "PAUSE_ENTRY");
        assertEq(PairConstants.PAUSE_EXIT, 0x668ff800, "PAUSE_EXIT");
        assertEq(PairConstants.PAUSE_ENTRY | PairConstants.PAUSE_EXIT, 0x7f8fffff, "PAUSE_ENTRY | PAUSE_EXIT");
        assertEq(PairConstants.PAUSE_EXECUTE_FOR, 0x80000, "PAUSE_EXECUTE_FOR");
        assertEq(PairConstants.PAUSE_LIQUIDATION_GROUP, 0x300000, "PAUSE_LIQUIDATION_GROUP");
        assertEq(PairConstants.PAUSE_DISTRIBUTE_PROTOCOL_FEES, 0x400000, "PAUSE_DISTRIBUTE_PROTOCOL_FEES");
        assertEq(PairConstants.PAUSE_PLACE_ORDERS, 0x1000000, "PAUSE_PLACE_ORDERS");
        assertEq(PairConstants.PAUSE_EXIT_ORDERS, 0x2000000, "PAUSE_EXIT_ORDERS");
        assertEq(PairConstants.PAUSE_MOVE_LOAN_UP, 0x4000000, "PAUSE_MOVE_LOAN_UP");
        assertEq(PairConstants.PAUSE_MOVE_LOAN_DOWN, 0x8000000, "PAUSE_MOVE_LOAN_DOWN");
        assertEq(PairConstants.PAUSE_REPEG_DONATE, 0x10000000, "PAUSE_REPEG_DONATE");
        assertEq(PairConstants.PAUSE_TRANSFER_LIQUIDITY, 0x20000000, "PAUSE_TRANSFER_LIQUIDITY");
        assertEq(PairConstants.PAUSE_TRANSFER_ORDER, 0x40000000, "PAUSE_TRANSFER_ORDER");
        assertEq(PairConstants.PAUSE_ALL, 0xffffffffffffffff, "PAUSE_ALL");
    }

    function test_pausePresets_sitOnTheBitsTheRunbookNames() public pure {
        assertEq(PairConstants.PAUSE_PLACE_LIQUIDITY, 1 << 9, "PAUSE_PLACE_LIQUIDITY");
        assertEq(PairConstants.PAUSE_CANCEL_ORDER, 1 << 15, "PAUSE_CANCEL_ORDER");
        assertEq(PairConstants.PAUSE_CLOSE_LIQUIDITY, 1 << 23, "PAUSE_CLOSE_LIQUIDITY");
        assertEq(PairConstants.PAUSE_PLACE_ORDERS, 1 << 24, "PAUSE_PLACE_ORDERS");
        assertEq(PairConstants.PAUSE_EXIT_ORDERS, 1 << 25, "PAUSE_EXIT_ORDERS");
        assertEq(PairConstants.PAUSE_MOVE_LOAN_UP, 1 << 26, "PAUSE_MOVE_LOAN_UP");
        assertEq(PairConstants.PAUSE_MOVE_LOAN_DOWN, 1 << 27, "PAUSE_MOVE_LOAN_DOWN");
        assertEq(PairConstants.PAUSE_REPEG_DONATE, 1 << 28, "PAUSE_REPEG_DONATE");
        assertEq(PairConstants.PAUSE_ENTRY & PairConstants.PAUSE_EXIT, 0, "an entry bit is no exit bit");
        assertEq(PairConstants.PAUSE_ENTRY & PairConstants.PAUSE_MOVE_LOAN_DOWN, 1 << 27, "moving down is an entry");
        assertEq(PairConstants.PAUSE_EXIT & PairConstants.PAUSE_MOVE_LOAN_UP, 1 << 26, "moving up is an exit");
        assertEq(
            PairConstants.PAUSE_ENTRY | PairConstants.PAUSE_EXIT | PairConstants.PAUSE_LIQUIDATION_GROUP
                | PairConstants.PAUSE_DISTRIBUTE_PROTOCOL_FEES,
            0x7fffffff,
            "bits 0 to 30 are assigned, contiguously"
        );
    }

    function test_factoryUnpause_revertsWholeWhenOneListedPairWouldKeepALiquidationBitAlone() public {
        _expectInvalidMask();
        factory.unpause(PairConstants.PAUSE_ENTRY, _list(open, born));
        _expectInvalidMask();
        factory.unpause(PairConstants.PAUSE_ENTRY, _list(born, open));
        assertEq(open.getPausedMask(), 0, "a refused batch leaves the open pair");
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL, "a refused batch leaves the paused pair");

        factory.pause(PairConstants.PAUSE_ENTRY, _list(open));
        _expectInvalidMask();
        factory.unpause(PairConstants.PAUSE_ENTRY, _list(open, born));
        assertEq(open.getPausedMask(), PairConstants.PAUSE_ENTRY, "the pair the batch would have reopened stays paused");

        factory.unpause(PairConstants.PAUSE_ENTRY, _list(open));
        assertEq(open.getPausedMask(), 0, "stepped on its own, it reopens");
    }

    function test_factoryPause_revertsWholeWhenOneListedPairWouldTakeALiquidationBitAlone() public {
        _expectInvalidMask();
        factory.pause(PairConstants.PAUSE_LIQUIDATION_GROUP, _list(born, open));
        _expectInvalidMask();
        factory.pause(PairConstants.PAUSE_LIQUIDATION_GROUP, _list(open, born));
        _expectInvalidMask();
        factory.pause(PairConstants.PAUSE_ENTRY | PairConstants.PAUSE_LIQUIDATE, _list(born, open));
        assertEq(open.getPausedMask(), 0, "a refused batch leaves the open pair");
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL, "a refused batch leaves the paused pair");

        factory.pause(PairConstants.PAUSE_LIQUIDATION_GROUP, _list(born));
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL, "on a fully paused pair the bits are already set");

        factory.pause(PairConstants.PAUSE_ALL, _list(open, born));
        assertEq(open.getPausedMask(), PairConstants.PAUSE_ALL, "every bit is a valid mask on any pair");
    }

    function test_factoryPause_appliesTheSameBitsToPairsInDifferentStates() public {
        IUniPoolPair other = _create();
        openPair(factory, other);
        factory.pause(PairConstants.PAUSE_SWAP, _list(open));
        factory.pause(PairConstants.PAUSE_BURN, _list(other));

        factory.pause(PairConstants.PAUSE_BORROW, _list(open, other));
        assertEq(open.getPausedMask(), PairConstants.PAUSE_SWAP | PairConstants.PAUSE_BORROW, "first pair");
        assertEq(other.getPausedMask(), PairConstants.PAUSE_BURN | PairConstants.PAUSE_BORROW, "second pair");

        factory.unpause(PairConstants.PAUSE_SWAP | PairConstants.PAUSE_BORROW, _list(other, open));
        assertEq(open.getPausedMask(), 0, "the bits it held are cleared");
        assertEq(other.getPausedMask(), PairConstants.PAUSE_BURN, "a bit left out of the flags keeps its state");
    }

    function test_recoverFromPauseAll_readsTheMasksTheRunbookStatesStepByStep() public {
        factory.pause(0xffffffffffffffff, _list(open));
        IUniPoolPair[] memory both = _list(open, born);

        _expectInvalidMask();
        factory.unpause(0x668ff800, both);
        _expectInvalidMask();
        factory.unpause(0x190007ff, both);
        _expectInvalidMask();
        factory.unpause(0x400000, both);

        factory.unpause(0x300000, both);
        assertEq(open.getPausedMask(), 0xffffffffffcfffff, "step 1 on the first pair");
        assertEq(born.getPausedMask(), 0xffffffffffcfffff, "step 1 on the second pair");

        factory.unpause(0x668ff800, both);
        assertEq(open.getPausedMask(), 0xffffffff994007ff, "step 3 on the first pair");
        assertEq(born.getPausedMask(), 0xffffffff994007ff, "step 3 on the second pair");

        factory.unpause(0x190007ff, both);
        assertEq(open.getPausedMask(), 0xffffffff80400000, "step 4 on the first pair");
        assertEq(born.getPausedMask(), 0xffffffff80400000, "step 4 on the second pair");

        factory.unpause(0xffffffffffffffff, both);
        assertEq(open.getPausedMask(), 0, "step 5 on the first pair");
        assertEq(born.getPausedMask(), 0, "step 5 on the second pair");
    }

    function test_openingANewPair_oneUnpauseOfEveryBitReadsZero() public {
        factory.unpause(0xffffffffffffffff, _list(born));
        assertEq(born.getPausedMask(), 0, "the new pair is open");
        assertEq(open.getPausedMask(), 0, "the pair left out is untouched");
    }
}
