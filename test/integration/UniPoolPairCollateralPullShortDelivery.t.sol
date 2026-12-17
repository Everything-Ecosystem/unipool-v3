// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import {
    BorrowMultipleParams,
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { FeeOnTransferToken } from "./UniPoolPairFlash.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { ITokenModel, UniPoolPairTokenModelFixture } from "./UniPoolPairTokenModelFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairCollateralPullShortDeliveryTest is UniPoolPairTokenModelFixture, IUniPoolPairBorrowCallback {
    uint256 internal constant LOANS = 3;
    int24 internal constant TICKS_UP = 9;

    uint256 internal _collateralShortfall;
    uint256 internal _loanFeeShortfall;

    function setUp() public override {
        super.setUp();
        _fund(address(this));
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ =
            interfaceId == type(IUniPoolPairBorrowCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata
    ) external {
        token.transfer(to, amount - _collateralShortfall);
        token.transfer(feeTo, loanFee - _loanFeeShortfall);
    }

    function test_borrow_token0DebtCollateralPulledOneWeiShortRevertsInsufficientLoanFee() public {
        _assertPulledBorrowIsExact(true);
    }

    function test_borrow_token1DebtCollateralPulledOneWeiShortRevertsInsufficientLoanFee() public {
        _assertPulledBorrowIsExact(false);
    }

    function test_borrow_token0DebtCallbackPayingTheCollateralOneWeiShortRevertsInsufficientLoanFee() public {
        _assertCallbackBorrowIsExact(true, 1, 0);
    }

    function test_borrow_token1DebtCallbackPayingTheCollateralOneWeiShortRevertsInsufficientLoanFee() public {
        _assertCallbackBorrowIsExact(false, 1, 0);
    }

    function test_borrow_token0DebtCallbackPayingTheLoanFeeOneWeiShortRevertsInsufficientLoanFee() public {
        _assertCallbackBorrowIsExact(true, 0, 1);
    }

    function test_borrow_token1DebtCallbackPayingTheLoanFeeOneWeiShortRevertsInsufficientLoanFee() public {
        _assertCallbackBorrowIsExact(false, 0, 1);
    }

    function test_borrowMultiple_token0DebtCollateralPulledOneWeiShortRevertsInsufficientLoanFee() public {
        _assertPulledBatchBorrowIsExact(true);
    }

    function test_borrowMultiple_token1DebtCollateralPulledOneWeiShortRevertsInsufficientLoanFee() public {
        _assertPulledBatchBorrowIsExact(false);
    }

    function test_moveLoanTick_token0DebtTopUpPulledOneWeiShortRevertsInsufficientLoanFee() public {
        _assertPulledTopUpIsExact(true);
    }

    function test_moveLoanTick_token1DebtTopUpPulledOneWeiShortRevertsInsufficientLoanFee() public {
        _assertPulledTopUpIsExact(false);
    }

    function _deployTokens() internal override returns (ITokenModel token0_, ITokenModel token1_) {
        token0_ = ITokenModel(address(new FeeOnTransferToken()));
        token1_ = ITokenModel(address(new FeeOnTransferToken()));
    }

    function _assertPulledBorrowIsExact(bool debtIsToken0) internal {
        BorrowParams memory params = _borrowParams(_borrower, debtIsToken0, _borrower);
        _deliverOneWeiShort(!debtIsToken0);
        vm.prank(_borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        _pair.borrow(params);

        _deliverInFull(!debtIsToken0);
        _assertBorrowPullsCollateralAndFee(_borrower, params);
    }

    function _assertCallbackBorrowIsExact(bool debtIsToken0, uint256 collateralShortfall, uint256 loanFeeShortfall)
        internal
    {
        BorrowParams memory params = _borrowParams(address(this), debtIsToken0, address(this));
        (_collateralShortfall, _loanFeeShortfall) = (collateralShortfall, loanFeeShortfall);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        _pair.borrow(params);

        (_collateralShortfall, _loanFeeShortfall) = (0, 0);
        _assertBorrowPullsCollateralAndFee(address(this), params);
    }

    function _assertBorrowPullsCollateralAndFee(address who, BorrowParams memory params) internal {
        uint256 pairBefore = _token(!params.isToken0).balanceOf(address(_pair));
        uint256 potBefore = _loanFeePot(!params.isToken0);
        uint256 debtBefore = _token(params.isToken0).balanceOf(who);
        vm.prank(who);
        (LoanId loanId, uint128 collateral) = _pair.borrowTracked(params);
        uint256 loanFee = _loanFeePot(!params.isToken0) - potBefore;

        assertGt(loanFee, 0, "the borrow books a loan fee");
        assertEq(_v().getLoan(loanId).owner, who, "the same borrow opens once the collateral arrives in full");
        assertEq(
            _token(!params.isToken0).balanceOf(address(_pair)) - pairBefore,
            uint256(collateral) + loanFee,
            "the pull is the collateral plus the loan fee"
        );
        assertEq(_token(params.isToken0).balanceOf(who) - debtBefore, LOAN, "the borrower received the loan");
    }

    function _assertPulledBatchBorrowIsExact(bool debtIsToken0) internal {
        BorrowMultipleParams memory params = _batchParams(debtIsToken0);
        _deliverOneWeiShort(!debtIsToken0);
        vm.prank(_borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        _pair.borrow(params);

        _deliverInFull(!debtIsToken0);
        uint256 pairBefore = _token(!debtIsToken0).balanceOf(address(_pair));
        uint256 potBefore = _loanFeePot(!debtIsToken0);
        vm.prank(_borrower);
        (LoanId[] memory loanIds, uint128 collateral) = _pair.borrowTracked(params);

        assertEq(loanIds.length, LOANS, "the same batch opens every loan once the collateral arrives in full");
        assertEq(
            _token(!debtIsToken0).balanceOf(address(_pair)) - pairBefore,
            uint256(collateral) + _loanFeePot(!debtIsToken0) - potBefore,
            "the pull is the batch's collateral plus its loan fee"
        );
    }

    function _assertPulledTopUpIsExact(bool debtIsToken0) internal {
        LoanId loanId = _openLoan(_borrower, debtIsToken0);
        LoanInfo memory loan = _v().getLoan(loanId);
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: loanId,
            tick: loan.tick + TICKS_UP,
            maxCollateralIn: type(uint128).max,
            to: address(0),
            callbackData: ""
        });
        _deliverOneWeiShort(!debtIsToken0);
        vm.prank(_borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        _pair.moveLoanTick(params);

        _deliverInFull(!debtIsToken0);
        uint256 pairBefore = _token(!debtIsToken0).balanceOf(address(_pair));
        uint256 potBefore = _loanFeePot(!debtIsToken0);
        vm.prank(_borrower);
        uint128 collateral = _pair.moveLoanTick(params);

        assertGt(collateral, loan.collateral, "the higher tick asks for more collateral");
        assertEq(
            _token(!debtIsToken0).balanceOf(address(_pair)) - pairBefore,
            collateral - loan.collateral,
            "the pull is exactly the top-up"
        );
        assertEq(_loanFeePot(!debtIsToken0), potBefore, "a move books no loan fee");
    }

    function _batchParams(bool debtIsToken0) internal returns (BorrowMultipleParams memory params_) {
        _pair.updateState();
        int24 liquidationTick = _liquidationTick(debtIsToken0);
        LoanParams[] memory loans = new LoanParams[](LOANS);
        for (uint256 i; i < LOANS; ++i) {
            loans[i] = LoanParams({
                amountOut: LOAN, liquidationTick: liquidationTick + int24(int256(i)), maxCollateralIn: type(uint128).max
            });
        }
        params_ = BorrowMultipleParams({
            isToken0: debtIsToken0, loanParams: loans, owner: _borrower, to: _borrower, callbackData: ""
        });
    }

    function _loanFeePot(bool isToken0) internal view returns (uint256 pot_) {
        (uint256 pot0, uint256 pot1) = _v().getAccumulatedProtocolFees();
        pot_ = isToken0 ? pot0 : pot1;
    }

    function _deliverOneWeiShort(bool isToken0) internal {
        FeeOnTransferToken(address(_token(isToken0))).setParams(10_000, 1);
    }

    function _deliverInFull(bool isToken0) internal {
        FeeOnTransferToken(address(_token(isToken0))).setParams(0, 0);
    }
}
