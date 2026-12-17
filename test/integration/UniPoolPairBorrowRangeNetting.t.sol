// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanId, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairBorrowMultipleFixture } from "./UniPoolPairBorrowMultipleFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;
using LoanBook for IUniPoolPair;

contract UniPoolPairBorrowRangeNettingTest is UniPoolPairBorrowMultipleFixture {
    int16 internal constant RANGE = 10;

    function setUp() public override {
        super.setUp();
        _fundAlice();
    }

    function _rangeOf(int24 tick) internal pure returns (int24 lower_, int24 upper_) {
        int24 bound = tick - tick % RANGE;
        if (tick >= 0 || tick % RANGE == 0) {
            lower_ = bound;
            upper_ = bound + RANGE;
        } else {
            lower_ = bound - RANGE;
            upper_ = bound;
        }
    }

    function _firstTickOfAWholeRangeAbove(int24 tick) internal pure returns (int24 first_) {
        (, int24 upper) = _rangeOf(tick);
        first_ = upper;
    }

    function _borrowAt(bool isToken0, int24 tick, uint128 amount) internal returns (LoanId id_) {
        vm.prank(alice);
        (id_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: alice,
                to: alice,
                callbackData: ""
            })
        );
    }

    function _repayInFull(LoanId id) internal {
        uint128 outstanding = _v().getLoan(id).amount;
        vm.prank(alice);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: outstanding,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function _inRange(int24 tick, bool isToken0) internal view returns (uint256 inRange_) {
        (, inRange_) = _v().getAvailableBorrow(tick, isToken0);
    }

    function _scenario(bool isToken0)
        internal
        view
        returns (int24 queryTick, int24 nearTick, int24 farTick, int24 outsideTick, uint128 amount)
    {
        int24 lower = _firstTickOfAWholeRangeAbove(_entryTick(isToken0) + 1);
        (queryTick, nearTick, farTick) = (lower, lower + 1, lower + int16(RANGE - 1));
        outsideTick = lower + RANGE;
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(farTick, isToken0);
        uint256 room = onTick < inRange ? onTick : inRange;
        amount = uint128(room / 4);
        assertGt(amount, 0, "the fixture leaves borrowable room in the range");
    }

    function test_getAvailableBorrow_rangeLegNetsATickTheQueryTickIsNot() public {
        (int24 queryTick, int24 nearTick,,, uint128 amount) = _scenario(true);
        (uint256 onTickBefore, uint256 inRangeBefore) = _v().getAvailableBorrow(queryTick, true);

        _borrowAt(true, nearTick, amount);

        (uint256 onTickAfter, uint256 inRangeAfter) = _v().getAvailableBorrow(queryTick, true);
        assertEq(onTickAfter, onTickBefore, "the tick leg reads the query tick only");
        assertEq(inRangeAfter, inRangeBefore - amount, "the range leg nets a sibling tick 1:1");
    }

    function testFuzz_getAvailableBorrow_rangeLegIsIndifferentToWhichTickHoldsIt(bool isToken0, uint8 offset) public {
        (int24 queryTick,, int24 farTick, int24 outsideTick, uint128 amount) = _scenario(isToken0);
        int24 movedTick = queryTick + int16(uint16(offset % uint8(uint16(RANGE))));

        uint256 snap = vm.snapshotState();
        _borrowAt(isToken0, farTick, amount);
        uint256 atFar = _inRange(queryTick, isToken0);
        vm.revertToState(snap);

        _borrowAt(isToken0, movedTick, amount);
        uint256 atMoved = _inRange(queryTick, isToken0);
        vm.revertToState(snap);

        _borrowAt(isToken0, outsideTick, amount);
        uint256 atOutside = _inRange(queryTick, isToken0);

        assertEq(atMoved, atFar, "every tick inside the range nets the same");
        assertGt(atOutside, atFar, "a tick outside the range is not netted");
    }

    function test_getAvailableBorrow_rangeLegDropsATickEmptiedByRepay() public {
        (int24 queryTick,, int24 farTick,, uint128 amount) = _scenario(true);
        uint256 inRangeBefore = _inRange(queryTick, true);

        LoanId id = _borrowAt(true, farTick, amount);
        assertEq(_inRange(queryTick, true), inRangeBefore - amount, "the open loan is netted");

        _repayInFull(id);
        assertEq(_inRange(queryTick, true), inRangeBefore, "the emptied tick nets nothing");
    }
}
