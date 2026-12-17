// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    MoveLoanTickParams,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BlocklistPausableToken } from "../utils/BlocklistPausableToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { ITokenModel, UniPoolPairTokenModelFixture } from "./UniPoolPairTokenModelFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairBlockedAccountTest is UniPoolPairTokenModelFixture {
    uint128 internal constant SUPPLY = 10_000e18;
    int24 internal constant TICKS_UP = 9;
    int24 internal constant TICKS_DOWN = 5;

    address internal _other = address(0x07E4);
    address internal _payee = address(0xFA1EE);

    function setUp() public override {
        super.setUp();
        _fund(_other);
    }

    function test_liquidate_commitsABlockedBorrowersToken0Loan() public {
        _assertBlockedBorrowerIsLiquidated(true);
    }

    function test_liquidate_commitsABlockedBorrowersToken1Loan() public {
        _assertBlockedBorrowerIsLiquidated(false);
    }

    function test_repay_token0DebtCollateralOwedToABlockedOwnerRevertsUntilItNamesAnotherRecipient() public {
        _assertBlockedOwnerRepaysOnlyToAnotherRecipient(true);
    }

    function test_repay_token1DebtCollateralOwedToABlockedOwnerRevertsUntilItNamesAnotherRecipient() public {
        _assertBlockedOwnerRepaysOnlyToAnotherRecipient(false);
    }

    function test_moveLoanTick_token0DebtCollateralReleasedToABlockedOwnerRevertsUntilItNamesAnotherRecipient() public {
        _assertBlockedOwnerIsReleasedOnlyToAnotherRecipient(true);
    }

    function test_moveLoanTick_token1DebtCollateralReleasedToABlockedOwnerRevertsUntilItNamesAnotherRecipient() public {
        _assertBlockedOwnerIsReleasedOnlyToAnotherRecipient(false);
    }

    function test_collectOrder_token0OrderOfABlockedMakerRevertsWhileTheOtherMakerAtItsTickCollects() public {
        _assertOnlyTheBlockedMakersCollectReverts(true);
    }

    function test_collectOrder_token1OrderOfABlockedMakerRevertsWhileTheOtherMakerAtItsTickCollects() public {
        _assertOnlyTheBlockedMakersCollectReverts(false);
    }

    function test_cancelOrder_token0OrderOfABlockedMakerRevertsWhileTheOtherMakerAtItsTickCancels() public {
        _assertOnlyTheBlockedMakersCancelReverts(true);
    }

    function test_cancelOrder_token1OrderOfABlockedMakerRevertsWhileTheOtherMakerAtItsTickCancels() public {
        _assertOnlyTheBlockedMakersCancelReverts(false);
    }

    function test_unlendShares_token0SupplyOfABlockedLenderRevertsWhileTheOtherLenderExits() public {
        _assertOnlyTheBlockedLendersExitReverts(true);
    }

    function test_unlendShares_token1SupplyOfABlockedLenderRevertsWhileTheOtherLenderExits() public {
        _assertOnlyTheBlockedLendersExitReverts(false);
    }

    function test_burn_providerBlockedOnToken0RevertsWhileAnotherProviderBurns() public {
        _assertOnlyTheBlockedProvidersBurnReverts(true);
    }

    function test_burn_providerBlockedOnToken1RevertsWhileAnotherProviderBurns() public {
        _assertOnlyTheBlockedProvidersBurnReverts(false);
    }

    function test_swap_namingABlockedRecipientOfToken0RevertsAndTheSameSwapPaysAnotherRecipient() public {
        _assertSwapPaysOnlyAnUnblockedRecipient(true);
    }

    function test_swap_namingABlockedRecipientOfToken1RevertsAndTheSameSwapPaysAnotherRecipient() public {
        _assertSwapPaysOnlyAnUnblockedRecipient(false);
    }

    function test_borrow_namingABlockedRecipientOfToken0RevertsAndTheSameBorrowPaysAnotherRecipient() public {
        _assertBorrowPaysOnlyAnUnblockedRecipient(true);
    }

    function test_borrow_namingABlockedRecipientOfToken1RevertsAndTheSameBorrowPaysAnotherRecipient() public {
        _assertBorrowPaysOnlyAnUnblockedRecipient(false);
    }

    function _deployTokens() internal override returns (ITokenModel token0_, ITokenModel token1_) {
        token0_ = ITokenModel(address(new BlocklistPausableToken("Blockable A", "BLKA")));
        token1_ = ITokenModel(address(new BlocklistPausableToken("Blockable B", "BLKB")));
    }

    function _assertBlockedBorrowerIsLiquidated(bool debtIsToken0) internal {
        LoanId loanId = _openLoan(_borrower, debtIsToken0);
        LoanInfo memory loan = _v().getLoan(loanId);
        _block(true, _borrower);
        _block(false, _borrower);
        uint256 borrowerCollateral = _token(!debtIsToken0).balanceOf(_borrower);
        _makeLoansDue(debtIsToken0);
        uint256 multiplierBefore = _multiplier(debtIsToken0);

        _pair.updateState();
        assertGt(_multiplier(debtIsToken0), multiplierBefore, "the blocked borrower's debt keeps accruing");
        LiquidationResult memory result = _pair.liquidate(100);

        assertEq(debtIsToken0 ? result.totalPositions0 : result.totalPositions1, 1, "the loan was liquidated");
        assertEq(debtIsToken0 ? result.totalAmount0 : result.totalAmount1, loan.amount, "for its whole debt");
        assertEq(
            debtIsToken0 ? result.totalCollateral1 : result.totalCollateral0,
            loan.collateral,
            "and its whole collateral"
        );
        assertFalse(debtIsToken0 ? result.parked0 : result.parked1, "nothing is left due");
        assertFalse(_v().getIsLoanActive(loanId), "the loan is closed");
        assertEq(_token(!debtIsToken0).balanceOf(_borrower), borrowerCollateral, "no token moved to the borrower");
        _check("after liquidating a blocked borrower");
    }

    function _assertBlockedOwnerRepaysOnlyToAnotherRecipient(bool debtIsToken0) internal {
        LoanId blockedLoan = _openLoan(_borrower, debtIsToken0);
        LoanId otherLoan = _openLoan(_other, debtIsToken0);
        uint128 collateral = _v().getLoan(blockedLoan).collateral;
        uint128 otherCollateral = _v().getLoan(otherLoan).collateral;
        RepayParams memory toTheOwner = _repayInFull(blockedLoan, address(0));
        RepayParams memory toThePayee = _repayInFull(blockedLoan, _payee);
        RepayParams memory otherToItsOwner = _repayInFull(otherLoan, address(0));
        _block(!debtIsToken0, _borrower);

        vm.prank(_borrower);
        vm.expectRevert(_blockedError(_borrower));
        _pair.repay(toTheOwner);

        uint256 otherBefore = _token(!debtIsToken0).balanceOf(_other);
        vm.prank(_other);
        (bool otherRepaid,) = _pair.repay(otherToItsOwner);
        assertTrue(otherRepaid, "another borrower repays meanwhile");
        assertEq(
            _token(!debtIsToken0).balanceOf(_other) - otherBefore, otherCollateral, "and takes its collateral back"
        );

        vm.prank(_borrower);
        (bool repaid, uint256 remaining) = _pair.repay(toThePayee);
        assertTrue(repaid, "the blocked owner repays once it names another recipient");
        assertEq(remaining, 0, "the loan is closed");
        assertEq(_token(!debtIsToken0).balanceOf(_payee), collateral, "the named recipient received the collateral");
        _check("after a blocked owner's repay");
    }

    function _assertBlockedOwnerIsReleasedOnlyToAnotherRecipient(bool debtIsToken0) internal {
        LoanId loanId = _openLoan(_borrower, debtIsToken0);
        int24 tick = _v().getLoan(loanId).tick;
        vm.prank(_borrower);
        uint128 toppedUp = _pair.moveLoanTick(_moveParams(loanId, tick + TICKS_UP, address(0)));
        _block(!debtIsToken0, _borrower);

        vm.prank(_borrower);
        vm.expectRevert(_blockedError(_borrower));
        _pair.moveLoanTick(_moveParams(loanId, tick + TICKS_UP - TICKS_DOWN, address(0)));

        vm.prank(_borrower);
        uint128 released = _pair.moveLoanTick(_moveParams(loanId, tick + TICKS_UP - TICKS_DOWN, _payee));
        assertLt(released, toppedUp, "the lower tick asks for less collateral");
        assertEq(
            _token(!debtIsToken0).balanceOf(_payee), toppedUp - released, "the named recipient received the release"
        );
        _check("after a blocked owner's loan move");
    }

    function _assertOnlyTheBlockedMakersCollectReverts(bool inputIsToken0) internal {
        uint256 blockedOrder = _placeOrder(_maker, inputIsToken0, false);
        uint256 otherOrder = _placeOrder(_other, inputIsToken0, false);
        _fillOrdersOf(inputIsToken0);
        _block(!inputIsToken0, _maker);

        vm.prank(_maker);
        vm.expectRevert(_blockedError(_maker));
        _pair.collectOrder(blockedOrder, address(0));

        uint256 otherBefore = _token(!inputIsToken0).balanceOf(_other);
        vm.prank(_other);
        (uint256 otherCollected,) = _pair.collectOrder(otherOrder, address(0));
        assertGt(otherCollected, 0, "the other maker's order was filled");
        assertEq(_token(!inputIsToken0).balanceOf(_other) - otherBefore, otherCollected, "and it collects its fill");

        vm.prank(_maker);
        (uint256 collected,) = _pair.collectOrder(blockedOrder, _payee);
        assertEq(collected, otherCollected, "the blocked maker's equal order is owed the same fill");
        assertEq(_token(!inputIsToken0).balanceOf(_payee), collected, "paid to the recipient it named");
        _check("after a blocked maker's collect");
    }

    function _assertOnlyTheBlockedMakersCancelReverts(bool inputIsToken0) internal {
        uint256 blockedOrder = _placeOrder(_maker, inputIsToken0, false);
        uint256 otherOrder = _placeOrder(_other, inputIsToken0, false);
        _block(inputIsToken0, _maker);

        vm.prank(_maker);
        vm.expectRevert(_blockedError(_maker));
        _pair.cancelOrder(blockedOrder, 0, false, address(0));

        uint256 otherBefore = _token(inputIsToken0).balanceOf(_other);
        vm.prank(_other);
        uint256 otherCancelled = _pair.cancelOrder(otherOrder, 0, false, address(0));
        assertEq(otherCancelled, ORDER, "the other maker cancels its whole order");
        assertEq(_token(inputIsToken0).balanceOf(_other) - otherBefore, ORDER, "and takes its input back");

        vm.prank(_maker);
        uint256 cancelled = _pair.cancelOrder(blockedOrder, 0, false, _payee);
        assertEq(cancelled, ORDER, "the blocked maker cancels once it names another recipient");
        assertEq(_token(inputIsToken0).balanceOf(_payee), ORDER, "which received the input");
        _check("after a blocked maker's cancel");
    }

    function _assertOnlyTheBlockedLendersExitReverts(bool isToken0) internal {
        vm.prank(_lender);
        (uint128 blockedShares,) = _pair.lendAssets(isToken0, SUPPLY, address(0));
        vm.prank(_other);
        (uint128 otherShares,) = _pair.lendAssets(isToken0, SUPPLY, address(0));
        _block(isToken0, _lender);

        vm.prank(_lender);
        vm.expectRevert(_blockedError(_lender));
        _pair.unlendShares(isToken0, blockedShares, address(0));

        uint256 otherBefore = _token(isToken0).balanceOf(_other);
        vm.prank(_other);
        (uint256 otherWithdrawn,) = _pair.unlendShares(isToken0, otherShares, address(0));
        assertEq(otherWithdrawn, SUPPLY, "the other lender exits whole");
        assertEq(_token(isToken0).balanceOf(_other) - otherBefore, SUPPLY, "and is paid");

        vm.prank(_lender);
        (uint256 withdrawn,) = _pair.unlendShares(isToken0, blockedShares, _payee);
        assertEq(withdrawn, SUPPLY, "the blocked lender exits once it names another recipient");
        assertEq(_token(isToken0).balanceOf(_payee), SUPPLY, "which received the supply");
        _check("after a blocked lender's exit");
    }

    function _assertOnlyTheBlockedProvidersBurnReverts(bool blockedIsToken0) internal {
        vm.prank(_other);
        uint256 otherLiquidity = _pair.mint(GENESIS0 / 10, GENESIS1 / 10, _other, "");
        uint256 liquidity = _lpBalance(_lp) / 10;
        _block(blockedIsToken0, _lp);

        vm.prank(_lp);
        vm.expectRevert(_blockedError(_lp));
        _pair.burn(liquidity, address(0));

        uint256 other0Before = _token0.balanceOf(_other);
        uint256 other1Before = _token1.balanceOf(_other);
        vm.prank(_other);
        (uint128 other0, uint128 other1) = _pair.burn(otherLiquidity, address(0));
        assertGt(other0, 0, "another provider burns for token0");
        assertGt(other1, 0, "and token1");
        assertEq(_token0.balanceOf(_other) - other0Before, other0, "and is paid its token0");
        assertEq(_token1.balanceOf(_other) - other1Before, other1, "and its token1");

        vm.prank(_lp);
        (uint128 amount0, uint128 amount1) = _pair.burn(liquidity, _payee);
        assertEq(_token0.balanceOf(_payee), amount0, "the blocked provider's token0 went to the recipient it named");
        assertEq(_token1.balanceOf(_payee), amount1, "as did its token1");
        assertGt(uint256(amount0) * amount1, 0, "both legs were paid");
        _check("after a blocked provider's burn");
    }

    function _assertSwapPaysOnlyAnUnblockedRecipient(bool isToken0Out) internal {
        uint128 amountIn = isToken0Out ? 1000e18 : 2000e18;
        _block(isToken0Out, _payee);
        uint256 takerBefore = _token(!isToken0Out).balanceOf(_taker);

        vm.prank(_taker);
        vm.expectRevert(_blockedError(_payee));
        _pair.swap(_swapParams(isToken0Out, amountIn, _payee));
        assertEq(_token(!isToken0Out).balanceOf(_taker), takerBefore, "the refused swap pulled nothing");

        uint256 otherBefore = _token(isToken0Out).balanceOf(_other);
        vm.prank(_taker);
        _pair.swap(_swapParams(isToken0Out, amountIn, _other));
        assertGt(_token(isToken0Out).balanceOf(_other), otherBefore, "the same swap pays an unblocked recipient");
        assertEq(takerBefore - _token(!isToken0Out).balanceOf(_taker), amountIn, "for the input it named");
        _check("after a swap to an unblocked recipient");
    }

    function _assertBorrowPaysOnlyAnUnblockedRecipient(bool debtIsToken0) internal {
        _block(debtIsToken0, _payee);
        BorrowParams memory params = _borrowParams(_borrower, debtIsToken0, _payee);
        uint256 collateralBefore = _token(!debtIsToken0).balanceOf(_borrower);

        vm.prank(_borrower);
        vm.expectRevert(_blockedError(_payee));
        _pair.borrow(params);
        assertEq(_token(!debtIsToken0).balanceOf(_borrower), collateralBefore, "the refused borrow pulled nothing");

        params.to = _other;
        uint256 otherBefore = _token(debtIsToken0).balanceOf(_other);
        vm.prank(_borrower);
        (LoanId loanId,) = _pair.borrowTracked(params);
        assertEq(_v().getLoan(loanId).owner, _borrower, "the same borrow opens for the borrower");
        assertEq(_token(debtIsToken0).balanceOf(_other) - otherBefore, LOAN, "and pays the unblocked recipient");
        _check("after a borrow to an unblocked recipient");
    }

    function _moveParams(LoanId loanId, int24 tick, address to)
        internal
        pure
        returns (MoveLoanTickParams memory params_)
    {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: to, callbackData: ""
        });
    }

    function _block(bool isToken0, address account) internal {
        BlocklistPausableToken(address(_token(isToken0))).setBlocked(account, true);
    }

    function _blockedError(address account) internal pure returns (bytes memory error_) {
        error_ = abi.encodeWithSelector(BlocklistPausableToken.BlocklistPausableTokenBlocked.selector, account);
    }

    function _multiplier(bool isToken0) internal view returns (uint256 multiplier_) {
        multiplier_ = isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1();
    }
}
