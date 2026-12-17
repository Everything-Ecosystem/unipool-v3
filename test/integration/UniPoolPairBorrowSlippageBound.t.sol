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

contract UniPoolPairBorrowSlippageBoundTest is UniPoolPairFillFixture {
    uint128 internal constant LOAN = 1000e18;
    uint128 internal constant SEARCH_STEP = 2500;
    uint256 internal constant SEARCH_TRIES = 12;

    address internal recipient = address(0xCAFE);

    function setUp() public override {
        super.setUp();
        token0.mint(borrower, 50_000_000e18);
        token1.mint(borrower, 50_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_borrow_token1LoanAdmitsAtCollateralPlusFeeAndRevertsOneWeiUnder() public {
        _assertSingleBound(false);
    }

    function test_borrow_token0LoanAdmitsAtCollateralPlusFeeAndRevertsOneWeiUnder() public {
        _assertSingleBound(true);
    }

    function test_borrowMultiple_token1LoansEachBoundAtItsCollateralPlusItsFee() public {
        _assertBatchBound(false);
    }

    function test_borrowMultiple_token0LoansEachBoundAtItsCollateralPlusItsFee() public {
        _assertBatchBound(true);
    }

    function test_borrowMultiple_perLoanFeeRefusesABoundTheChargedTotalFeeFits() public {
        (BorrowMultipleParams memory params, uint128[] memory collateral, uint128 perLoanFee, uint128 totalFee) =
            _splitWherePerLoanFeesExceedTheTotal();
        assertEq(uint256(totalFee) + 1, 2 * uint256(perLoanFee), "the total fee is one wei under the per-loan fees");

        params.loanParams[0].maxCollateralIn = collateral[0] + perLoanFee;
        params.loanParams[1].maxCollateralIn = collateral[1] + totalFee - perLoanFee;
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded.selector);
        pair.borrow(params);

        params.loanParams[1].maxCollateralIn = collateral[1] + perLoanFee;
        (uint128[] memory posted, uint128 charged) = _runBatch(params);
        assertEq(posted[1], collateral[1], "the later loan opens at its collateral plus its own fee");
        assertEq(charged, totalFee, "the batch charges the fee on its total, under the per-loan sum");
    }

    function _assertSingleBound(bool isToken0) internal {
        BorrowParams memory params = _single(isToken0);
        uint256 snap = vm.snapshotState();
        (uint128 collateral, uint128 fee) = _openSingle(params);
        vm.revertToState(snap);
        assertGt(fee, 0, "the default rate charges a fee");

        params.loanParams.maxCollateralIn = collateral + fee - 1;
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded.selector);
        pair.borrow(params);

        params.loanParams.maxCollateralIn = collateral + fee;
        (uint128 posted, uint128 charged) = _openSingle(params);
        assertEq(posted, collateral, "the loan posts the collateral it posted unbounded");
        assertEq(charged, fee, "the loan charges the fee it charged unbounded");
    }

    function _assertBatchBound(bool isToken0) internal {
        BorrowMultipleParams memory params = _batch(isToken0, LOAN);
        uint256 snap = vm.snapshotState();
        uint128[] memory fee = new uint128[](2);
        for (uint256 i; i < 2; ++i) {
            (, fee[i]) = _openSingle(_alone(params, i));
            vm.revertToState(snap);
            assertGt(fee[i], 0, "the default rate charges a fee");
        }
        (uint128[] memory collateral,) = _runBatch(params);
        vm.revertToState(snap);

        params.loanParams[0].maxCollateralIn = collateral[0] + fee[0] - 1;
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded.selector);
        pair.borrow(params);

        params.loanParams[0].maxCollateralIn = collateral[0] + fee[0];
        params.loanParams[1].maxCollateralIn = collateral[1] + fee[1] - 1;
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded.selector);
        pair.borrow(params);

        params.loanParams[1].maxCollateralIn = collateral[1] + fee[1];
        (uint128[] memory posted,) = _runBatch(params);
        assertEq(posted[0], collateral[0], "the first loan opens at its exact bound");
        assertEq(posted[1], collateral[1], "the later loan opens at its exact bound");
    }

    function _splitWherePerLoanFeesExceedTheTotal()
        internal
        returns (
            BorrowMultipleParams memory params_,
            uint128[] memory collateral_,
            uint128 perLoanFee_,
            uint128 totalFee_
        )
    {
        uint256 snap = vm.snapshotState();
        for (uint256 j; j < SEARCH_TRIES; ++j) {
            params_ = _batch(false, LOAN + uint128(j) * SEARCH_STEP);
            (, perLoanFee_) = _openSingle(_alone(params_, 0));
            vm.revertToState(snap);
            (collateral_, totalFee_) = _runBatch(params_);
            vm.revertToState(snap);
            if (uint256(totalFee_) < 2 * uint256(perLoanFee_)) break;
        }
        assertLt(totalFee_, 2 * uint256(perLoanFee_), "a split whose per-loan fees exceed the total fee");
    }

    function _openSingle(BorrowParams memory params) internal returns (uint128 collateral_, uint128 fee_) {
        uint256 balanceBefore = _collateralBalance(params.isToken0);
        vm.prank(borrower);
        (, collateral_) = pair.borrowTracked(params);
        fee_ = uint128(balanceBefore - _collateralBalance(params.isToken0) - collateral_);
    }

    function _runBatch(BorrowMultipleParams memory params)
        internal
        returns (uint128[] memory collateral_, uint128 fee_)
    {
        uint256 balanceBefore = _collateralBalance(params.isToken0);
        vm.prank(borrower);
        (LoanId[] memory ids, uint128 posted) = pair.borrowTracked(params);
        fee_ = uint128(balanceBefore - _collateralBalance(params.isToken0) - posted);
        collateral_ = new uint128[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            collateral_[i] = IUniPoolPair(address(pair)).getLoan(ids[i]).collateral;
        }
    }

    function _collateralBalance(bool isToken0) internal view returns (uint256 balance_) {
        balance_ = (isToken0 ? token1 : token0).balanceOf(borrower);
    }

    function _single(bool isToken0) internal returns (BorrowParams memory params_) {
        params_ = isToken0 ? _token0BorrowParams(LOAN, 6) : _token1BorrowParams(borrower, LOAN, 4);
        params_.to = recipient;
    }

    function _batch(bool isToken0, uint128 amount) internal returns (BorrowMultipleParams memory params_) {
        BorrowParams memory single =
            isToken0 ? _token0BorrowParams(amount, 6) : _token1BorrowParams(borrower, amount, 4);
        LoanParams[] memory loanParams = new LoanParams[](2);
        loanParams[0] = single.loanParams;
        loanParams[1] = LoanParams({
            amountOut: amount,
            liquidationTick: single.loanParams.liquidationTick + 1,
            maxCollateralIn: type(uint128).max
        });
        params_ = BorrowMultipleParams({
            isToken0: isToken0, loanParams: loanParams, owner: borrower, to: recipient, callbackData: ""
        });
    }

    function _alone(BorrowMultipleParams memory params, uint256 i) internal pure returns (BorrowParams memory alone_) {
        alone_ = BorrowParams({
            isToken0: params.isToken0,
            loanParams: params.loanParams[i],
            owner: params.owner,
            to: params.to,
            callbackData: ""
        });
    }

    function _token0BorrowParams(uint128 amount, int16 tickOffset) internal returns (BorrowParams memory params_) {
        pair.updateState();
        IUniPoolPair views = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = views.getReserves();
        int24 liquidationTick = views.calcTickAtPrice(
            (r1 * WAD) / r0, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        ) + views.getTickBuffer() + tickOffset;
        params_ = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }
}
