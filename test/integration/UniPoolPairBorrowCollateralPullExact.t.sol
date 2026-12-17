// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import {
    ReentrancyGuardTransientUpgradeable
} from "@openzeppelin-contracts-upgradeable-5/utils/ReentrancyGuardTransientUpgradeable.sol";

import { BorrowMultipleParams, BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../../src/interfaces/IUniPoolPairLoanTransferCallback.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract MisPayingCollateralBorrower is IUniPoolPairBorrowCallback {
    int256 internal _delta;

    function setDelta(int256 delta) external {
        _delta = delta;
    }

    function borrowOne(IUniPoolPairCore pair, BorrowParams calldata params)
        external
        returns (LoanId loanId_, uint128 collateral_)
    {
        (loanId_, collateral_,) = pair.borrow(params);
    }

    function borrowMany(IUniPoolPairCore pair, BorrowMultipleParams calldata params)
        external
        returns (LoanId[] memory loanIds_, uint128 collateral_)
    {
        (loanIds_, collateral_,) = pair.borrow(params);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address,
        bytes calldata
    ) external {
        token.transfer(to, uint256(int256(amount + loanFee) + _delta));
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supports_) {
        supports_ =
            interfaceId == type(IUniPoolPairBorrowCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract YesToEveryInterface is IUniPoolPairBorrowCallback, IUniPoolPairLoanTransferCallback {
    error CalledBack();

    bool public borrowCallbackCalled;

    function borrowOne(IUniPoolPairCore pair, BorrowParams calldata params)
        external
        returns (LoanId loanId_, uint128 collateral_)
    {
        (loanId_, collateral_,) = pair.borrow(params);
    }

    function approve(IERC20 token, address spender, uint256 amount) external {
        token.approve(spender, amount);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address,
        bytes calldata
    ) external {
        borrowCallbackCalled = true;
        token.transfer(to, amount + loanFee);
    }

    function uniPoolPairLoanTransferCallback(LoanId, address) external pure {
        revert CalledBack();
    }

    function uniPoolPairLoansTransferCallback(LoanId[] calldata, address) external pure {
        revert CalledBack();
    }

    function supportsInterface(bytes4) external pure returns (bool supports_) {
        supports_ = true;
    }
}

contract LoanTransferCallbackOwner is IUniPoolPairLoanTransferCallback {
    error RejectedAtCreation(LoanId loanId);
    error RejectedBatchAtCreation(uint256 count);

    IUniPoolPairCore internal immutable PAIR;
    bool internal immutable REENTER;

    constructor(IUniPoolPairCore pair, bool reenter) {
        PAIR = pair;
        REENTER = reenter;
    }

    function uniPoolPairLoanTransferCallback(LoanId loanId, address) external {
        if (REENTER) PAIR.lendCollateral(loanId, "");
        else revert RejectedAtCreation(loanId);
    }

    function uniPoolPairLoansTransferCallback(LoanId[] calldata loanIds, address) external {
        if (REENTER) PAIR.lendCollateral(loanIds[0], "");
        else revert RejectedBatchAtCreation(loanIds.length);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supports_) {
        supports_ = interfaceId == type(IUniPoolPairLoanTransferCallback).interfaceId
            || interfaceId == type(IERC165).interfaceId;
    }
}

contract UniPoolPairBorrowCollateralPullExactTest is UniPoolPairFillFixture {
    uint128 internal constant LOAN = 1000e18;

    address internal recipient = address(0xCAFE);
    MisPayingCollateralBorrower internal payer;

    function setUp() public override {
        super.setUp();
        payer = new MisPayingCollateralBorrower();
        token0.mint(address(payer), 50_000_000e18);
        token0.mint(borrower, 50_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
    }

    function test_borrow_aCollateralCallbackPayingOneWeiMoreRevertsInsufficientLoanFee() public {
        BorrowParams memory params = _single(address(payer));
        uint256 borrowedBefore = pair.ledger1().totalBorrowed;

        payer.setDelta(1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        payer.borrowOne(pair, params);
        assertEq(pair.ledger1().totalBorrowed, borrowedBefore, "no loan was booked");

        payer.setDelta(0);
        payer.borrowOne(pair, params);
        assertEq(pair.ledger1().totalBorrowed, borrowedBefore + LOAN, "the exact pay opens the loan");
        assertEq(token1.balanceOf(recipient), LOAN, "the recipient holds the principal");
    }

    function test_borrow_aCollateralCallbackPayingOneWeiShortRevertsInsufficientLoanFee() public {
        BorrowParams memory params = _single(address(payer));
        uint256 borrowedBefore = pair.ledger1().totalBorrowed;

        payer.setDelta(-1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        payer.borrowOne(pair, params);
        assertEq(pair.ledger1().totalBorrowed, borrowedBefore, "no loan was booked");
    }

    function test_borrowMultiple_aCollateralCallbackPayingOneWeiMoreRevertsInsufficientLoanFee() public {
        BorrowMultipleParams memory params = _batch(address(payer));
        uint256 borrowedBefore = pair.ledger1().totalBorrowed;

        payer.setDelta(1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        payer.borrowMany(pair, params);
        assertEq(pair.ledger1().totalBorrowed, borrowedBefore, "no loan was booked");

        payer.setDelta(0);
        payer.borrowMany(pair, params);
        assertEq(pair.ledger1().totalBorrowed, borrowedBefore + 2 * LOAN, "the exact pay opens both loans");
        assertEq(token1.balanceOf(recipient), 2 * LOAN, "the recipient holds both principals");
    }

    function test_borrow_aCallerAnsweringYesToEveryInterfaceIsPulledByTransferFrom() public {
        YesToEveryInterface caller = new YesToEveryInterface();
        token0.mint(address(caller), 50_000_000e18);
        caller.approve(IERC20(address(token0)), address(pair), 10_000_000e18);
        BorrowParams memory params = _single(address(caller));
        uint256 balanceBefore = token0.balanceOf(address(caller));
        uint256 allowanceBefore = token0.allowance(address(caller), address(pair));

        uint256 borrowedBefore = pair.ledger1().totalBorrowed;
        (, uint128 collateral) = caller.borrowOne(pair, params);

        uint256 fee = balanceBefore - token0.balanceOf(address(caller)) - collateral;
        assertFalse(caller.borrowCallbackCalled(), "an invalid ERC-165 answer is not called back");
        assertGt(fee, 0, "the default rate charges a fee");
        assertEq(
            allowanceBefore - token0.allowance(address(caller), address(pair)),
            uint256(collateral) + fee,
            "the pair pulled collateral + fee by transferFrom"
        );
        assertEq(pair.ledger1().totalBorrowed, borrowedBefore + LOAN, "the loan opened");
    }

    function test_borrow_anOwnerAnsweringYesToEveryInterfaceIsNotCalledBackAtCreation() public {
        YesToEveryInterface yesOwner = new YesToEveryInterface();
        BorrowParams memory params = _single(address(yesOwner));

        vm.prank(borrower);
        (LoanId loanId,) = pair.borrowTracked(params);

        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, address(yesOwner), "the loan opened for the owner");
    }

    function test_borrow_anOwnerWhoseLoanTransferCallbackRevertsRevertsTheBorrow() public {
        LoanTransferCallbackOwner rejecting = new LoanTransferCallbackOwner(pair, false);
        BorrowParams memory params = _single(address(rejecting));
        uint256 nextLoanId = _nextLoanId(params);

        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(LoanTransferCallbackOwner.RejectedAtCreation.selector, LoanId.wrap(nextLoanId))
        );
        pair.borrow(params);
    }

    function test_borrowMultiple_anOwnerWhoseLoanTransferCallbackRevertsRevertsTheBorrow() public {
        LoanTransferCallbackOwner rejecting = new LoanTransferCallbackOwner(pair, false);
        BorrowMultipleParams memory params = _batch(address(rejecting));
        uint256 borrowedBefore = pair.ledger1().totalBorrowed;

        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(LoanTransferCallbackOwner.RejectedBatchAtCreation.selector, 2));
        pair.borrow(params);
        assertEq(pair.ledger1().totalBorrowed, borrowedBefore, "no loan was booked");
    }

    function test_borrow_anOwnerReenteringFromTheLoanTransferCallbackRevertsReentrantCall() public {
        LoanTransferCallbackOwner reentering = new LoanTransferCallbackOwner(pair, true);
        BorrowParams memory params = _single(address(reentering));

        vm.prank(borrower);
        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        pair.borrow(params);
    }

    function test_borrowMultiple_anOwnerReenteringFromTheLoanTransferCallbackRevertsReentrantCall() public {
        LoanTransferCallbackOwner reentering = new LoanTransferCallbackOwner(pair, true);
        BorrowMultipleParams memory params = _batch(address(reentering));

        vm.prank(borrower);
        vm.expectRevert(ReentrancyGuardTransientUpgradeable.ReentrancyGuardReentrantCall.selector);
        pair.borrow(params);
    }

    function _nextLoanId(BorrowParams memory params) internal returns (uint256 id_) {
        uint256 snap = vm.snapshotState();
        address loanOwner = params.owner;
        params.owner = borrower;
        vm.prank(borrower);
        (LoanId loanId,) = pair.borrowTracked(params);
        vm.revertToState(snap);
        params.owner = loanOwner;
        id_ = LoanId.unwrap(loanId);
    }

    function _single(address loanOwner) internal returns (BorrowParams memory params_) {
        params_ = _token1BorrowParams(loanOwner, LOAN, 4);
        params_.to = recipient;
    }

    function _batch(address loanOwner) internal returns (BorrowMultipleParams memory params_) {
        BorrowParams memory single = _single(loanOwner);
        LoanParams[] memory loanParams = new LoanParams[](2);
        loanParams[0] = single.loanParams;
        loanParams[1] = LoanParams({
            amountOut: LOAN, liquidationTick: single.loanParams.liquidationTick + 1, maxCollateralIn: type(uint128).max
        });
        params_ = BorrowMultipleParams({
            isToken0: false, loanParams: loanParams, owner: loanOwner, to: recipient, callbackData: ""
        });
    }
}
