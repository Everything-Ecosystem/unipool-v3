// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowMultipleParams, BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairBorrowZeroAddressTest is UniPoolPairFillFixture {
    uint128 internal constant LOAN = 100e18;

    address internal recipient = address(0xCAFE);

    function setUp() public override {
        super.setUp();
        token0.mint(borrower, 5_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
    }

    function test_borrow_zeroOwnerRevertsZeroAddress() public {
        BorrowParams memory params = _single();
        params.owner = address(0);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        pair.borrow(params);

        params.owner = borrower;
        _assertSingleOpens(params);
    }

    function test_borrow_zeroRecipientRevertsZeroAddress() public {
        BorrowParams memory params = _single();
        params.to = address(0);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        pair.borrow(params);

        params.to = recipient;
        _assertSingleOpens(params);
    }

    function test_borrowMultiple_zeroOwnerRevertsZeroAddress() public {
        BorrowMultipleParams memory params = _batch();
        params.owner = address(0);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        pair.borrow(params);

        params.owner = borrower;
        _assertBatchOpens(params);
    }

    function test_borrowMultiple_zeroRecipientRevertsZeroAddress() public {
        BorrowMultipleParams memory params = _batch();
        params.to = address(0);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        pair.borrow(params);

        params.to = recipient;
        _assertBatchOpens(params);
    }

    function _single() internal returns (BorrowParams memory params_) {
        params_ = _token1BorrowParams(borrower, LOAN, 4);
        params_.to = recipient;
    }

    function _batch() internal returns (BorrowMultipleParams memory params_) {
        BorrowParams memory single = _single();
        LoanParams[] memory loanParams = new LoanParams[](2);
        loanParams[0] = single.loanParams;
        loanParams[1] = LoanParams({
            amountOut: LOAN, liquidationTick: single.loanParams.liquidationTick + 1, maxCollateralIn: type(uint128).max
        });
        params_ = BorrowMultipleParams({
            isToken0: false, loanParams: loanParams, owner: borrower, to: recipient, callbackData: ""
        });
    }

    function _assertSingleOpens(BorrowParams memory params) internal {
        vm.prank(borrower);
        (LoanId loanId,) = pair.borrowTracked(params);

        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, borrower, "the named owner holds the loan");
        assertEq(token1.balanceOf(recipient), LOAN, "the named recipient holds the principal");
    }

    function _assertBatchOpens(BorrowMultipleParams memory params) internal {
        vm.prank(borrower);
        (LoanId[] memory loanIds,) = pair.borrowTracked(params);

        assertEq(IUniPoolPair(address(pair)).getLoan(loanIds[1]).owner, borrower, "the named owner holds the loans");
        assertEq(token1.balanceOf(recipient), 2 * uint256(LOAN), "the named recipient holds the principal");
    }
}
