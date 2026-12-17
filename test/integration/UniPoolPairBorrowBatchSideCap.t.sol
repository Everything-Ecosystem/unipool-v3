// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairBorrowMultipleFixture } from "./UniPoolPairBorrowMultipleFixture.t.sol";

contract UniPoolPairBorrowBatchSideCapTest is UniPoolPairBorrowMultipleFixture {
    uint256 internal constant LOANS = 4;

    function test_borrowMultiple_token0BatchFillingTheSideCapBooksLikeFourSingleLoans() public {
        _assertFillsTheSideCapLikeTheSequence(true);
    }

    function test_borrowMultiple_token1BatchFillingTheSideCapBooksLikeFourSingleLoans() public {
        _assertFillsTheSideCapLikeTheSequence(false);
    }

    function test_borrowMultiple_token0LastLoanOneWeiPastTheSideCapRevertsLikeTheSequence() public {
        _assertOneWeiPastRevertsLikeTheSequence(true);
    }

    function test_borrowMultiple_token1LastLoanOneWeiPastTheSideCapRevertsLikeTheSequence() public {
        _assertOneWeiPastRevertsLikeTheSequence(false);
    }

    function _assertFillsTheSideCapLikeTheSequence(bool isToken0) internal {
        (LoanParams[] memory lps, uint256 room) = _ladder(isToken0, false);
        uint256 before = _totalBorrowed(isToken0);
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(isToken0, lps);
        vm.revertToState(snap);
        Book memory m = _multi(isToken0, lps);

        assertTrue(s.ok, "the four single loans that fill the side cap are refused");
        assertTrue(m.ok, "the batch that fills the side cap is refused");
        _assertSameBook(s, m);
        assertEq(m.totalBorrowed - before, room, "the batch did not book the whole side room");

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(BorrowParams({ isToken0: isToken0, loanParams: lps[0], owner: alice, to: alice, callbackData: "" }));
    }

    function _assertOneWeiPastRevertsLikeTheSequence(bool isToken0) internal {
        (LoanParams[] memory lps, uint256 room) = _ladder(isToken0, true);
        assertLe(lps[LOANS - 1].amountOut, room / 2, "arrangement: the last loan crosses the cap on its own");
        uint256 before = _totalBorrowed(isToken0);
        uint256 snap = vm.snapshotState();
        Book memory s = _singles(isToken0, lps);
        vm.revertToState(snap);
        Book memory m = _multi(isToken0, lps);

        bytes memory refusal = abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        assertFalse(s.ok, "the sequence crossed the side cap");
        assertNotEq(LoanId.unwrap(s.ids[LOANS - 2]), 0, "the sequence was refused before its last loan");
        assertEq(LoanId.unwrap(s.ids[LOANS - 1]), 0, "the sequence booked its last loan");
        assertEq(s.err, refusal, "the sequence's last loan is refused on another error");
        assertFalse(m.ok, "the batch crossed the side cap");
        assertEq(m.err, s.err, "the batch and the sequence refuse on different bytes");
        assertEq(_totalBorrowed(isToken0), before, "the refused batch booked debt");

        LoanParams[] memory head = new LoanParams[](LOANS - 1);
        for (uint256 i; i < LOANS - 1; ++i) {
            head[i] = lps[i];
        }
        assertTrue(_multi(isToken0, head).ok, "the batch without its last loan is refused");
    }

    function _ladder(bool isToken0, bool past) internal returns (LoanParams[] memory lps_, uint256 room_) {
        factory.setBorrowLimitBps(500, _only());
        _fundAlice();
        pair.updateState();
        int24 first = _entryTick(isToken0) + 30;
        room_ = _sideRoom(isToken0, first);
        lps_ = new LoanParams[](LOANS);
        for (uint256 i; i < LOANS; ++i) {
            lps_[i] = LoanParams({
                amountOut: uint128(room_ / LOANS),
                liquidationTick: first + int24(int256(i)),
                maxCollateralIn: type(uint128).max
            });
        }
        lps_[LOANS - 1].amountOut += uint128(room_ % LOANS) + (past ? 1 : 0);
    }

    function _sideRoom(bool isToken0, int24 tick) internal returns (uint256 room_) {
        (uint256 r0, uint256 r1) = _v().getReserves();
        uint256 hi = (isToken0 ? r0 : r1) * 2;
        while (hi - room_ > 1) {
            uint256 mid = (room_ + hi) / 2;
            uint256 snap = vm.snapshotState();
            vm.prank(alice);
            try pair.borrow(
                BorrowParams({
                    isToken0: isToken0,
                    loanParams: LoanParams({
                        amountOut: uint128(mid), liquidationTick: tick, maxCollateralIn: type(uint128).max
                    }),
                    owner: alice,
                    to: alice,
                    callbackData: ""
                })
            ) returns (
                LoanId, uint128, bytes memory batch
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                room_ = mid;
            } catch (bytes memory err) {
                if (bytes4(err) == IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector) hi = mid;
                else room_ = mid;
            }
            vm.revertToState(snap);
        }
    }

    function _totalBorrowed(bool isToken0) internal view returns (uint256 total_) {
        total_ = isToken0 ? _v().getTotalBorrowed0() : _v().getTotalBorrowed1();
    }
}
