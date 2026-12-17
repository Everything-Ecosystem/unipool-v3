// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    FillTickParams,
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
import { FlashBorrowerMock } from "./UniPoolPairFlash.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { ITokenModel, UniPoolPairTokenModelFixture } from "./UniPoolPairTokenModelFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairPausedTokenTest is UniPoolPairTokenModelFixture {
    bytes4 internal constant PAUSED = BlocklistPausableToken.BlocklistPausableTokenPaused.selector;
    uint128 internal constant SUPPLY = 10_000e18;
    uint256 internal constant FLASH = 25_000e18;
    int24 internal constant TICKS_UP = 9;
    int24 internal constant TICKS_DOWN = 5;

    function test_updateState_accruesInterestWhileBothTokensArePaused() public {
        _openLoan(_borrower, true);
        _openLoan(_borrower, false);
        _setPaused(true, true);
        _setPaused(false, true);
        (uint256 multiplier0, uint256 multiplier1) = (_v().getInterestMultiplier0(), _v().getInterestMultiplier1());
        vm.warp(vm.getBlockTimestamp() + 30 days);

        _pair.updateState();

        assertGt(_v().getInterestMultiplier0(), multiplier0, "the token0 debt accrued");
        assertGt(_v().getInterestMultiplier1(), multiplier1, "the token1 debt accrued");
        assertEq(_v().getLastUpdateTimestamp(), vm.getBlockTimestamp(), "the state is current");
        _check("after an accrual under the pause");
    }

    function test_liquidate_commitsADueToken0LoanWhileBothTokensArePaused() public {
        _assertLiquidationCommitsUnderThePause(true);
    }

    function test_liquidate_commitsADueToken1LoanWhileBothTokensArePaused() public {
        _assertLiquidationCommitsUnderThePause(false);
    }

    function test_mint_revertsWhileEitherTokenIsPausedAndIssuesLiquidityAfterTheUnpause() public {
        _assertMintWaitsForTheUnpause(true);
        _assertMintWaitsForTheUnpause(false);
    }

    function test_burn_revertsWhileEitherTokenIsPausedAndPaysAfterTheUnpause() public {
        _assertBurnWaitsForTheUnpause(true);
        _assertBurnWaitsForTheUnpause(false);
    }

    function test_swap_token0OutRevertsWhileEitherTokenIsPausedAndTradesAfterTheUnpause() public {
        _assertSwapWaitsForTheUnpause(true, true);
        _assertSwapWaitsForTheUnpause(true, false);
    }

    function test_swap_token1OutRevertsWhileEitherTokenIsPausedAndTradesAfterTheUnpause() public {
        _assertSwapWaitsForTheUnpause(false, true);
        _assertSwapWaitsForTheUnpause(false, false);
    }

    function test_fillTick_ofAToken0OrderRevertsWhileEitherTokenIsPausedAndFillsAfterTheUnpause() public {
        _assertFillWaitsForTheUnpause(true, true);
        _assertFillWaitsForTheUnpause(true, false);
    }

    function test_fillTick_ofAToken1OrderRevertsWhileEitherTokenIsPausedAndFillsAfterTheUnpause() public {
        _assertFillWaitsForTheUnpause(false, true);
        _assertFillWaitsForTheUnpause(false, false);
    }

    function test_placeOrder_andItsCancelRevertWhileTheInputTokenIsPausedAndSettleAfterTheUnpause() public {
        _assertOrderEntryAndCancelWaitForTheUnpause(true);
        _assertOrderEntryAndCancelWaitForTheUnpause(false);
    }

    function test_collectOrder_revertsWhileTheOutputTokenIsPausedAndPaysAfterTheUnpause() public {
        _assertCollectWaitsForTheUnpause(true);
        _assertCollectWaitsForTheUnpause(false);
    }

    function test_placeLiquidity_andItsCloseRevertWhileTheTokenIsPausedAndSettleAfterTheUnpause() public {
        _assertLiquidityPositionWaitsForTheUnpause(true);
        _assertLiquidityPositionWaitsForTheUnpause(false);
    }

    function test_borrow_token0DebtAndItsRepayRevertWhileEitherTokenIsPausedAndSettleAfterTheUnpause() public {
        _assertLoanWaitsForTheUnpause(true, true);
        _assertLoanWaitsForTheUnpause(true, false);
    }

    function test_borrow_token1DebtAndItsRepayRevertWhileEitherTokenIsPausedAndSettleAfterTheUnpause() public {
        _assertLoanWaitsForTheUnpause(false, true);
        _assertLoanWaitsForTheUnpause(false, false);
    }

    function test_moveLoanTick_topUpAndReleaseRevertWhileTheCollateralTokenIsPausedAndSettleAfterTheUnpause() public {
        _assertLoanMoveWaitsForTheUnpause(true);
        _assertLoanMoveWaitsForTheUnpause(false);
    }

    function test_lendAssets_andTheExitRevertWhileTheTokenIsPausedAndSettleAfterTheUnpause() public {
        _assertSupplyWaitsForTheUnpause(true);
        _assertSupplyWaitsForTheUnpause(false);
    }

    function test_flashLoan_revertsWhileItsTokenIsPausedAndLendsAfterTheUnpause() public {
        _assertFlashWaitsForTheUnpause(true);
        _assertFlashWaitsForTheUnpause(false);
    }

    function test_distributeProtocolFees_revertsWhileThePotsTokenIsPausedAndPaysAfterTheUnpause() public {
        _assertFeePayoutWaitsForTheUnpause(true);
        _assertFeePayoutWaitsForTheUnpause(false);
    }

    function _deployTokens() internal override returns (ITokenModel token0_, ITokenModel token1_) {
        token0_ = ITokenModel(address(new BlocklistPausableToken("Pausable A", "PSEA")));
        token1_ = ITokenModel(address(new BlocklistPausableToken("Pausable B", "PSEB")));
    }

    function _assertLiquidationCommitsUnderThePause(bool debtIsToken0) internal {
        LoanId loanId = _openLoan(_borrower, debtIsToken0);
        LoanInfo memory loan = _v().getLoan(loanId);
        uint256 restingOrder = _placeOrder(_maker, !debtIsToken0, false);
        _makeLoansDue(debtIsToken0);
        _setPaused(true, true);
        _setPaused(false, true);
        uint256 held0 = _token0.balanceOf(address(_pair));
        uint256 held1 = _token1.balanceOf(address(_pair));

        LiquidationResult memory result = _liquidate();
        _pair.stabilize();

        assertEq(debtIsToken0 ? result.totalPositions0 : result.totalPositions1, 1, "the loan was liquidated");
        assertEq(debtIsToken0 ? result.totalAmount0 : result.totalAmount1, loan.amount, "for its whole debt");
        assertEq(
            debtIsToken0 ? result.totalCollateral1 : result.totalCollateral0,
            loan.collateral,
            "and its whole collateral"
        );
        assertFalse(_v().getIsLoanActive(loanId), "the loan is closed");
        assertEq(_token0.balanceOf(address(_pair)), held0, "no token0 moved");
        assertEq(_token1.balanceOf(address(_pair)), held1, "no token1 moved");
        _check("after a liquidation under the pause");

        _setPaused(true, false);
        _setPaused(false, false);
        vm.prank(_maker);
        assertEq(_pair.cancelOrder(restingOrder, 0, false, address(0)), ORDER, "a maker exits after the unpause");
        _check("after an exit that follows the paused liquidation");
    }

    function _assertMintWaitsForTheUnpause(bool pausedIsToken0) internal {
        (uint256 reserve0, uint256 reserve1) = _v().getReserves();
        (uint128 amount0, uint128 amount1) = (uint128(reserve0 / 10), uint128(reserve1 / 10));
        _setPaused(pausedIsToken0, true);
        vm.prank(_lender);
        vm.expectRevert(PAUSED);
        _pair.mint(amount0, amount1, _lender, "");

        _setPaused(pausedIsToken0, false);
        uint256 held = _lpBalance(_lender);
        vm.prank(_lender);
        uint256 liquidity = _pair.mint(amount0, amount1, _lender, "");
        assertGt(liquidity, 0, "the same mint issues liquidity after the unpause");
        assertEq(_lpBalance(_lender) - held, liquidity, "to the provider");
        _check("after a mint that waited for the unpause");
    }

    function _assertBurnWaitsForTheUnpause(bool pausedIsToken0) internal {
        uint256 liquidity = _lpBalance(_lp) / 10;
        _setPaused(pausedIsToken0, true);
        vm.prank(_lp);
        vm.expectRevert(PAUSED);
        _pair.burn(liquidity, address(0));

        _setPaused(pausedIsToken0, false);
        uint256 held0 = _token0.balanceOf(_lp);
        uint256 held1 = _token1.balanceOf(_lp);
        vm.prank(_lp);
        (uint128 amount0, uint128 amount1) = _pair.burn(liquidity, address(0));
        assertGt(uint256(amount0) * amount1, 0, "the same burn pays both legs after the unpause");
        assertEq(_token0.balanceOf(_lp) - held0, amount0, "its token0");
        assertEq(_token1.balanceOf(_lp) - held1, amount1, "and its token1");
        _check("after a burn that waited for the unpause");
    }

    function _assertSwapWaitsForTheUnpause(bool isToken0Out, bool pausedIsToken0) internal {
        uint128 amountIn = isToken0Out ? 1000e18 : 2000e18;
        _setPaused(pausedIsToken0, true);
        vm.prank(_taker);
        vm.expectRevert(PAUSED);
        _pair.swap(_swapParams(isToken0Out, amountIn, _taker));

        _setPaused(pausedIsToken0, false);
        uint256 paid = _token(!isToken0Out).balanceOf(_taker);
        uint256 received = _token(isToken0Out).balanceOf(_taker);
        vm.prank(_taker);
        _pair.swap(_swapParams(isToken0Out, amountIn, _taker));
        assertEq(
            paid - _token(!isToken0Out).balanceOf(_taker), amountIn, "the same swap pulls its input after the unpause"
        );
        assertGt(_token(isToken0Out).balanceOf(_taker), received, "and pays its output");
        _check("after a swap that waited for the unpause");
    }

    function _assertFillWaitsForTheUnpause(bool inputIsToken0, bool pausedIsToken0) internal {
        int24 tick = _restingTick(inputIsToken0);
        vm.prank(_maker);
        _pair.placeOrderTracked(inputIsToken0, tick, ORDER, false, address(0));
        FillTickParams memory params =
            FillTickParams({ isToken0Out: inputIsToken0, tick: tick, amountIn: FUNDING / 2, amountOut: 0, to: _taker });
        _setPaused(pausedIsToken0, true);
        vm.prank(_taker);
        vm.expectRevert(PAUSED);
        _pair.fillTick(params);

        _setPaused(pausedIsToken0, false);
        uint256 paid = _token(!inputIsToken0).balanceOf(_taker);
        uint256 received = _token(inputIsToken0).balanceOf(_taker);
        vm.prank(_taker);
        (uint128 amountOut, uint128 amountInUsed) = _pair.fillTick(params);
        assertEq(amountOut, ORDER, "the same fill takes the whole order after the unpause");
        assertEq(_token(inputIsToken0).balanceOf(_taker) - received, amountOut, "the filler received it");
        assertEq(paid - _token(!inputIsToken0).balanceOf(_taker), amountInUsed, "and paid what the fill used");
        _check("after a fill that waited for the unpause");
    }

    function _assertOrderEntryAndCancelWaitForTheUnpause(bool inputIsToken0) internal {
        int24 tick = _restingTick(inputIsToken0);
        _setPaused(inputIsToken0, true);
        vm.prank(_maker);
        vm.expectRevert(PAUSED);
        _pair.placeOrder(inputIsToken0, tick, ORDER, false, address(0));

        _setPaused(inputIsToken0, false);
        vm.prank(_maker);
        (uint256 orderId, uint128 rested) = _pair.placeOrderTracked(inputIsToken0, tick, ORDER, false, address(0));
        assertEq(rested, ORDER, "the same order rests after the unpause");

        _setPaused(inputIsToken0, true);
        vm.prank(_maker);
        vm.expectRevert(PAUSED);
        _pair.cancelOrder(orderId, 0, false, address(0));

        _setPaused(inputIsToken0, false);
        uint256 held = _token(inputIsToken0).balanceOf(_maker);
        vm.prank(_maker);
        assertEq(_pair.cancelOrder(orderId, 0, false, address(0)), ORDER, "the same cancel pays after the unpause");
        assertEq(_token(inputIsToken0).balanceOf(_maker) - held, ORDER, "the maker has its input back");
        _check("after an order that waited for the unpause");
    }

    function _assertCollectWaitsForTheUnpause(bool inputIsToken0) internal {
        uint256 orderId = _placeOrder(_maker, inputIsToken0, false);
        _fillOrdersOf(inputIsToken0);
        _setPaused(!inputIsToken0, true);
        vm.prank(_maker);
        vm.expectRevert(PAUSED);
        _pair.collectOrder(orderId, address(0));

        _setPaused(!inputIsToken0, false);
        uint256 held = _token(!inputIsToken0).balanceOf(_maker);
        vm.prank(_maker);
        (uint256 collected,) = _pair.collectOrder(orderId, address(0));
        assertGt(collected, 0, "the same collect pays the fill after the unpause");
        assertEq(_token(!inputIsToken0).balanceOf(_maker) - held, collected, "to the maker");
        _check("after a collect that waited for the unpause");
    }

    function _assertLiquidityPositionWaitsForTheUnpause(bool isToken0) internal {
        int24 tick = _restingTick(isToken0);
        (uint128 amount0, uint128 amount1) = isToken0 ? (ORDER, uint128(0)) : (uint128(0), ORDER);
        _setPaused(isToken0, true);
        vm.prank(_maker);
        vm.expectRevert(PAUSED);
        _pair.placeLiquidity(tick, amount0, amount1, 0, address(0));

        _setPaused(isToken0, false);
        vm.prank(_maker);
        (uint128 shares, uint128 pulled0, uint128 pulled1) = _pair.placeLiquidity(tick, amount0, amount1, 0, address(0));
        assertGt(shares, 0, "the same deposit mints shares after the unpause");
        assertEq(pulled0 + pulled1, ORDER, "for the whole offer");

        _setPaused(isToken0, true);
        vm.prank(_maker);
        vm.expectRevert(PAUSED);
        _pair.closeLiquidity(tick, WAD, address(0));

        _setPaused(isToken0, false);
        uint256 held = _token(isToken0).balanceOf(_maker);
        vm.prank(_maker);
        (uint256 closed0, uint256 closed1) = _pair.closeLiquidity(tick, WAD, address(0));
        assertEq(closed0 + closed1, ORDER, "the same close pays the deposit back after the unpause");
        assertEq(_token(isToken0).balanceOf(_maker) - held, ORDER, "to the maker");
        _check("after a liquidity position that waited for the unpause");
    }

    function _assertLoanWaitsForTheUnpause(bool debtIsToken0, bool pausedIsToken0) internal {
        BorrowParams memory params = _borrowParams(_borrower, debtIsToken0, _borrower);
        _setPaused(pausedIsToken0, true);
        vm.prank(_borrower);
        vm.expectRevert(PAUSED);
        _pair.borrow(params);

        _setPaused(pausedIsToken0, false);
        uint256 held = _token(debtIsToken0).balanceOf(_borrower);
        vm.prank(_borrower);
        (LoanId loanId, uint128 collateral) = _pair.borrowTracked(params);
        assertEq(_token(debtIsToken0).balanceOf(_borrower) - held, LOAN, "the same borrow pays after the unpause");

        RepayParams memory repayParams = _repayInFull(loanId, address(0));
        _setPaused(pausedIsToken0, true);
        vm.prank(_borrower);
        vm.expectRevert(PAUSED);
        _pair.repay(repayParams);

        _setPaused(pausedIsToken0, false);
        held = _token(!debtIsToken0).balanceOf(_borrower);
        vm.prank(_borrower);
        (bool repaid, uint256 remaining) = _pair.repay(repayParams);
        assertTrue(repaid, "the same repay settles after the unpause");
        assertEq(remaining, 0, "the loan is closed");
        assertEq(_token(!debtIsToken0).balanceOf(_borrower) - held, collateral, "the collateral is handed back");
        _check("after a loan that waited for the unpause");
    }

    function _assertLoanMoveWaitsForTheUnpause(bool debtIsToken0) internal {
        LoanId loanId = _openLoan(_borrower, debtIsToken0);
        LoanInfo memory loan = _v().getLoan(loanId);
        MoveLoanTickParams memory up = _moveParams(loanId, loan.tick + TICKS_UP);
        MoveLoanTickParams memory down = _moveParams(loanId, loan.tick + TICKS_UP - TICKS_DOWN);
        _setPaused(!debtIsToken0, true);
        vm.prank(_borrower);
        vm.expectRevert(PAUSED);
        _pair.moveLoanTick(up);

        _setPaused(!debtIsToken0, false);
        uint256 held = _token(!debtIsToken0).balanceOf(_borrower);
        vm.prank(_borrower);
        uint128 toppedUp = _pair.moveLoanTick(up);
        assertGt(toppedUp, loan.collateral, "the higher tick asks for more collateral");
        assertEq(
            held - _token(!debtIsToken0).balanceOf(_borrower), toppedUp - loan.collateral, "pulled after the unpause"
        );

        _setPaused(!debtIsToken0, true);
        vm.prank(_borrower);
        vm.expectRevert(PAUSED);
        _pair.moveLoanTick(down);

        _setPaused(!debtIsToken0, false);
        held = _token(!debtIsToken0).balanceOf(_borrower);
        vm.prank(_borrower);
        uint128 released = _pair.moveLoanTick(down);
        assertLt(released, toppedUp, "the lower tick asks for less collateral");
        assertEq(
            _token(!debtIsToken0).balanceOf(_borrower) - held, toppedUp - released, "handed back after the unpause"
        );
        _check("after a loan move that waited for the unpause");
    }

    function _assertSupplyWaitsForTheUnpause(bool isToken0) internal {
        _setPaused(isToken0, true);
        vm.prank(_lender);
        vm.expectRevert(PAUSED);
        _pair.lendAssets(isToken0, SUPPLY, address(0));

        _setPaused(isToken0, false);
        vm.prank(_lender);
        (uint128 shares, uint128 booked) = _pair.lendAssets(isToken0, SUPPLY, address(0));
        assertEq(booked, SUPPLY, "the same deposit is booked after the unpause");

        _setPaused(isToken0, true);
        vm.prank(_lender);
        vm.expectRevert(PAUSED);
        _pair.unlendShares(isToken0, shares, address(0));

        _setPaused(isToken0, false);
        uint256 held = _token(isToken0).balanceOf(_lender);
        vm.prank(_lender);
        (uint256 withdrawn,) = _pair.unlendShares(isToken0, shares, address(0));
        assertEq(withdrawn, SUPPLY, "the same exit pays the supply after the unpause");
        assertEq(_token(isToken0).balanceOf(_lender) - held, SUPPLY, "to the lender");
        _check("after a supply that waited for the unpause");
    }

    function _assertFlashWaitsForTheUnpause(bool isToken0) internal {
        FlashBorrowerMock flashBorrower = new FlashBorrowerMock();
        flashBorrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        address token = address(_token(isToken0));
        uint256 held = _token(isToken0).balanceOf(address(_pair));
        _setPaused(isToken0, true);
        vm.expectRevert(PAUSED);
        flashBorrower.flash(_v(), token, FLASH);

        _setPaused(isToken0, false);
        vm.expectEmit(true, true, true, true, address(_pair));
        emit IUniPoolPairCore.FlashLoan(address(flashBorrower), token, FLASH, 0);
        flashBorrower.flash(_v(), token, FLASH);
        assertEq(_token(isToken0).balanceOf(address(_pair)), held, "the flash was repaid in full");
        _check("after a flash that waited for the unpause");
    }

    function _assertFeePayoutWaitsForTheUnpause(bool isToken0) internal {
        _swap(_taker, !isToken0, isToken0 ? 2000e18 : 1000e18);
        uint256 pot = _v().getRealizedFeeReserve(isToken0);
        assertGt(pot, 0, "the swap realized a protocol fee on its input side");
        uint256 held = _token(isToken0).balanceOf(_feeCollector);
        _setPaused(isToken0, true);
        vm.expectRevert(PAUSED);
        _pair.distributeProtocolFees();

        _setPaused(isToken0, false);
        _pair.distributeProtocolFees();
        assertEq(
            _token(isToken0).balanceOf(_feeCollector) - held, pot, "the same payout pays the pot after the unpause"
        );
        assertEq(_v().getRealizedFeeReserve(isToken0), 0, "and empties it");
        _check("after a fee payout that waited for the unpause");
    }

    function _moveParams(LoanId loanId, int24 tick) internal pure returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
    }

    function _setPaused(bool isToken0, bool isPaused) internal {
        BlocklistPausableToken(address(_token(isToken0))).setPaused(isPaused);
    }
}
