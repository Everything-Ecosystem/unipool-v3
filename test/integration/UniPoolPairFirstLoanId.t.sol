// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowMultipleParams, BorrowParams, LoanId, LoanInfo, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairFirstLoanIdTest is UniPoolPairFillFixture {
    uint128 internal constant PRINCIPAL = 1000e18;
    int16 internal constant FAR_OFFSET = 30;

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _nextLoanId() internal view returns (uint256 id_) {
        id_ = LoanId.unwrap(_views().getNextLoanId());
    }

    function _fund(address who) internal {
        token0.mint(who, 5_000_000e18);
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _borrowOne(address who) internal returns (LoanId id_, bytes memory batch_) {
        BorrowParams memory params = _token1BorrowParams(who, PRINCIPAL, FAR_OFFSET);
        vm.prank(who);
        (id_,, batch_) = pair.borrow(params);
    }

    function _borrowThree(address who) internal returns (LoanId[] memory ids_, bytes memory batch_) {
        BorrowParams memory one = _token1BorrowParams(who, PRINCIPAL, FAR_OFFSET);
        LoanParams[] memory loans = new LoanParams[](3);
        for (uint256 i; i < 3; ++i) {
            loans[i] = LoanParams({
                amountOut: PRINCIPAL,
                liquidationTick: one.loanParams.liquidationTick + int24(int256(i)),
                maxCollateralIn: type(uint128).max
            });
        }
        vm.prank(who);
        (ids_,, batch_) = pair.borrow(
            BorrowMultipleParams({ isToken0: false, loanParams: loans, owner: who, to: who, callbackData: "" })
        );
    }

    function test_getNextLoanId_isOneOnAFreshPair() public view {
        assertEq(_nextLoanId(), 1, "the first id a fresh pair hands out");
        assertEq(_views().getLoanBatch(0), bytes32(0), "no record is keyed by the id never assigned");
        assertEq(_views().getLoanBatch(1), bytes32(0), "nor by the first id before its loan");
    }

    function test_borrow_firstLoanIsIdOneAndIdsCountUpAcrossCalls() public {
        _fund(borrower);
        _fund(maker);

        (LoanId first, bytes memory firstBatch) = _borrowOne(borrower);
        assertEq(LoanId.unwrap(first), 1, "the first loan");
        assertEq(_nextLoanId(), 2, "one id is consumed");

        (LoanId[] memory batch, bytes memory batchDetail) = _borrowThree(maker);
        assertEq(batch.length, 3, "three loans");
        assertEq(LoanId.unwrap(batch[0]), 2, "the batch's first loan");
        assertEq(LoanId.unwrap(batch[1]), 3, "the batch's second loan");
        assertEq(LoanId.unwrap(batch[2]), 4, "the batch's third loan");
        assertEq(_nextLoanId(), 5, "three more ids are consumed");

        (LoanId last, bytes memory lastBatch) = _borrowOne(borrower);
        assertEq(LoanId.unwrap(last), 5, "a loan after the batch");
        assertEq(_nextLoanId(), 6, "and the counter moves on");

        assertEq(_views().getLoan(firstBatch, first).owner, borrower, "id 1 reads its owner");
        assertEq(_views().getLoan(batchDetail, batch[2]).owner, maker, "id 4 reads its owner");
        assertEq(_views().getLoan(lastBatch, last).owner, borrower, "id 5 reads its owner");
        assertEq(_views().getLoanBatch(1), keccak256(firstBatch), "id 1 keys its own record");
        assertEq(_views().getLoanBatch(2), keccak256(batchDetail), "the batch is keyed by its first id");
        assertEq(_views().getLoanBatch(3), bytes32(0), "not by its second");
        assertEq(_views().getLoanBatch(5), keccak256(lastBatch), "id 5 keys its own record");
    }

    function test_getLoan_idZeroReadsAsNoLoanWhateverTheDetail() public {
        _fund(borrower);
        (LoanId first, bytes memory firstBatch) = _borrowOne(borrower);
        LoanId none = LoanId.wrap(0);

        assertEq(_views().getLoanBatch(0), bytes32(0), "no record is keyed by id 0 after a borrow");
        LoanInfo memory loan = _views().getLoan(firstBatch, none);
        assertEq(loan.owner, address(0), "id 0 has no owner in the first loan's detail");
        assertEq(loan.amount, 0, "and no principal");
        assertFalse(_views().getIsLoanActive(firstBatch, none), "id 0 is not active");
        assertFalse(_views().getIsLoanActive("", none), "nor with an empty detail");
        assertTrue(_views().getIsLoanActive(firstBatch, first), "id 1 is");
    }

    function test_borrow_aRefusedBorrowConsumesNoId() public {
        _fund(borrower);
        BorrowParams memory params = _token1BorrowParams(borrower, PRINCIPAL, FAR_OFFSET);
        params.loanParams.maxCollateralIn = 1;

        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded.selector);
        vm.prank(borrower);
        pair.borrow(params);
        assertEq(_nextLoanId(), 1, "a reverted borrow leaves the counter");

        (LoanId first,) = _borrowOne(borrower);
        assertEq(LoanId.unwrap(first), 1, "the next loan still takes the first id");
    }
}
