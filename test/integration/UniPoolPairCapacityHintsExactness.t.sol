// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { MAX_A, MAX_GAMMA, MAX_GAMMA_SMALL, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { UniPoolPairCapacityHintsExactnessFixture } from "./UniPoolPairCapacityHintsExactnessFixture.t.sol";

contract UniPoolPairCapacityHintsExactnessTest is UniPoolPairCapacityHintsExactnessFixture {
    function _borrowEvents(uint256[] memory events, string memory what) internal {
        for (uint256 i; i < events.length; ++i) {
            _matrixBorrow(true, 20, events[i], what);
        }
    }

    function _list(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory list_) {
        list_ = new uint256[](3);
        (list_[0], list_[1], list_[2]) = (a, b, c);
    }

    function test_borrow_everyHintBooksTheUnhintedBorrow_withoutAMoveOrAfterTime() public {
        uint256[] memory events = new uint256[](6);
        (events[0], events[1], events[2], events[3], events[4], events[5]) = (E_NONE, E_T1, E_T12, E_T60, E_T1H, E_T1D);
        _borrowEvents(events, "borrow token0");
        assertGt(tally.served, 0, "fresh hints were served");
        _report("borrow token0, time");
    }

    function test_borrow_everyHintBooksTheUnhintedBorrow_afterSwapsAndWallCrossings() public {
        uint256[] memory events = new uint256[](6);
        (events[0], events[1], events[2], events[3], events[4], events[5]) =
        (E_SW01_IN0, E_SW01_IN1, E_SW1_IN0, E_SW1_IN1, E_WALL_IN0, E_WALL_IN1);
        _borrowEvents(events, "borrow token0");
        _report("borrow token0, swaps");
    }

    function test_borrow_everyHintBooksTheUnhintedBorrow_afterAnotherActor() public {
        uint256[] memory events = new uint256[](5);
        (events[0], events[1], events[2], events[3], events[4]) = (E_SAME_TICK, E_SAME_RANGE, E_LEND, E_UNLEND, E_REPAY);
        _borrowEvents(events, "borrow token0");
        _report("borrow token0, other actors");
    }

    function test_borrow_everyHintBooksTheUnhintedBorrow_duringARamp() public {
        uint256[] memory events = new uint256[](2);
        (events[0], events[1]) = (E_RAMP_A, E_RAMP_GAMMA);
        _borrowEvents(events, "borrow token0");
        _report("borrow token0, ramps");
    }

    function test_borrow_everyHintBooksTheUnhintedBorrow_whenTheDoorsPreambleLiquidates() public {
        uint256[] memory events = new uint256[](1);
        events[0] = E_LIQ;
        _borrowEvents(events, "borrow token0");
        assertGt(tally.liquidations, 0, "the preamble liquidated");
        _report("borrow token0, liquidation");
    }

    function test_borrow_everyHintBooksTheUnhintedBorrow_afterACommittedRepeg() public {
        uint256[] memory events = new uint256[](1);
        events[0] = E_REPEG;
        _borrowEvents(events, "borrow token0");
        assertEq(tally.repegs, 1, "the repeg committed");
        _report("borrow token0, repeg");
    }

    function test_borrow_token1Side_everyHintBooksTheUnhintedBorrow() public {
        uint256[8] memory events = [E_NONE, E_T12, E_SW1_IN0, E_SW1_IN1, E_SAME_TICK, E_REPAY, E_LIQ, E_REPEG];
        for (uint256 i; i < events.length; ++i) {
            _matrixBorrow(false, 20, events[i], "borrow token1");
        }
        assertGt(tally.served, 0, "fresh hints were served");
        _report("borrow token1");
    }

    function test_borrow_nearTheFrontierOnATruncatedRange_everyHintBooksTheUnhintedBorrow() public {
        uint256[5] memory events = [E_NONE, E_T12, E_SW01_IN0, E_SAME_RANGE, E_REPAY];
        for (uint256 i; i < events.length; ++i) {
            _matrixBorrow(true, 2, events[i], "borrow token0 near the frontier");
        }
        _report("borrow token0, truncated range");
    }

    function test_borrowMultiple_nineLegsAtTheirMax_everyHintBooksTheUnhintedBorrow() public {
        uint256[7] memory events = [E_NONE, E_T12, E_SW1_IN0, E_SW1_IN1, E_SAME_RANGE, E_LIQ, E_REPEG];
        for (uint256 i; i < events.length; ++i) {
            _matrixMulti(9, events[i], "borrowMultiple x9");
        }
        assertGt(tally.served, 0, "fresh hints were served");
        _report("borrowMultiple x9");
    }

    function test_moveLoanTick_everyHintBooksTheUnhintedMove() public {
        uint256[7] memory events = [E_NONE, E_T12, E_SW1_IN0, E_SW1_IN1, E_SAME_TICK, E_LIQ, E_REPEG];
        for (uint256 i; i < events.length; ++i) {
            _matrixMove(30, 20, false, events[i], "moveLoanTick down");
            _matrixMove(20, 30, false, events[i], "moveLoanTick up");
            _matrixMove(20, 30, true, events[i], "moveLoanTick up to the max");
        }
        assertGt(tally.served, 0, "fresh hints were served");
        _report("moveLoanTick");
    }

    function test_placeOrder_lent_everyHintPlacesTheUnhintedOrder() public {
        uint256[11] memory events = [
            E_NONE,
            E_T12,
            E_SW01_IN0,
            E_SW01_IN1,
            E_SW1_IN0,
            E_SAME_TICK,
            E_SAME_RANGE,
            E_LEND,
            E_UNLEND,
            E_RAMP_A,
            E_T1D
        ];
        for (uint256 i; i < events.length; ++i) {
            uint256 freePointer = FrameMemory.mark();
            _matrixOrder(true, 3, events[i], "placeOrder lent token0-sell");
            _matrixOrder(false, 3, events[i], "placeOrder lent token1-sell");
            FrameMemory.release(freePointer);
        }
        assertGt(tally.served, 0, "fresh hints were served");
        _report("placeOrder");
    }

    function test_placeOrder_lent_everyHintPlacesTheUnhintedOrder_afterALiquidationOrARepeg() public {
        _matrixOrder(true, 3, E_LIQ, "placeOrder lent token0-sell");
        _matrixOrder(false, 3, E_LIQ, "placeOrder lent token1-sell");
        _matrixOrder(true, 3, E_REPEG, "placeOrder lent token0-sell");
        assertGt(tally.liquidations, 0, "the preamble liquidated");
        assertEq(tally.repegs, 1, "the repeg committed");
        _report("placeOrder, liquidation and repeg");
    }

    function test_placeOrders_lent_everyHintPlacesTheUnhintedBatch() public {
        uint256[4] memory events = [E_NONE, E_SW1_IN0, E_SAME_TICK, E_T1D];
        for (uint256 i; i < events.length; ++i) {
            _matrixOrders(true, events[i], "placeOrders lent token0-sell");
            _matrixOrders(false, events[i], "placeOrders lent token1-sell");
        }
        _report("placeOrders");
    }
}

contract UniPoolPairCapacityHintsExactnessFinestGridTest is UniPoolPairCapacityHintsExactnessTest {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }

    function _span() internal pure override returns (int24 span_) {
        span_ = 50;
    }
}

abstract contract UniPoolPairCapacityHintsExactnessExtremesTest is UniPoolPairCapacityHintsExactnessFixture {
    function test_extremePool_everyHintBooksTheUnhintedBorrowMoveAndPlacement() public {
        uint256[4] memory events = [E_NONE, E_SW1_IN0, E_REPAY, E_T1D];
        for (uint256 i; i < events.length; ++i) {
            _matrixBorrow(true, 20, events[i], "borrow token0");
            _matrixBorrow(false, 20, events[i], "borrow token1");
            _matrixOrder(true, 3, events[i], "placeOrder lent token0-sell");
        }
        _matrixMulti(9, E_NONE, "borrowMultiple x9");
        _matrixMove(20, 30, true, E_NONE, "moveLoanTick up to the max");
        _matrixOrders(false, E_NONE, "placeOrders lent token1-sell");
        _report("extreme pool");
    }
}

contract UniPoolPairCapacityHintsExactnessMinATest is UniPoolPairCapacityHintsExactnessExtremesTest {
    function _ann() internal pure override returns (uint64 ann_) {
        ann_ = uint64(MIN_A);
    }
}

contract UniPoolPairCapacityHintsExactnessMaxATest is UniPoolPairCapacityHintsExactnessExtremesTest {
    function _ann() internal pure override returns (uint64 ann_) {
        ann_ = uint64(MAX_A);
    }
}

contract UniPoolPairCapacityHintsExactnessMinGammaTest is UniPoolPairCapacityHintsExactnessExtremesTest {
    function _gamma() internal pure override returns (uint64 gamma_) {
        gamma_ = uint64(MIN_GAMMA);
    }
}

contract UniPoolPairCapacityHintsExactnessKneeGammaTest is UniPoolPairCapacityHintsExactnessExtremesTest {
    function _gamma() internal pure override returns (uint64 gamma_) {
        gamma_ = uint64(MAX_GAMMA_SMALL);
    }
}

contract UniPoolPairCapacityHintsExactnessMaxGammaTest is UniPoolPairCapacityHintsExactnessExtremesTest {
    function _gamma() internal pure override returns (uint64 gamma_) {
        gamma_ = uint64(MAX_GAMMA);
    }
}

contract UniPoolPairCapacityHintsExactnessSixEighteenDecimalsTest is UniPoolPairCapacityHintsExactnessExtremesTest {
    function _decimals0() internal pure override returns (uint8 decimals_) {
        decimals_ = 6;
    }
}

contract UniPoolPairCapacityHintsExactnessEightEighteenDecimalsTest is UniPoolPairCapacityHintsExactnessExtremesTest {
    function _decimals0() internal pure override returns (uint8 decimals_) {
        decimals_ = 8;
    }
}

contract UniPoolPairCapacityHintsExactnessFinestGridMaxATest is UniPoolPairCapacityHintsExactnessExtremesTest {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }

    function _span() internal pure override returns (int24 span_) {
        span_ = 50;
    }

    function _ann() internal pure override returns (uint64 ann_) {
        ann_ = uint64(MAX_A);
    }
}
