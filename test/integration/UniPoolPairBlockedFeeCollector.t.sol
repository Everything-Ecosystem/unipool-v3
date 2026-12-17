// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult, LoanId, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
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

contract UniPoolPairBlockedFeeCollectorTest is UniPoolPairTokenModelFixture {
    uint128 internal constant SUPPLY = 10_000e18;

    address internal _rotatedCollector = address(0xFEE2);

    function test_distributeProtocolFees_revertsWhileRealizedToken0FeesAreOwedToABlockedCollector() public {
        _assertPayoutToABlockedCollectorReverts(true);
    }

    function test_distributeProtocolFees_revertsWhileRealizedToken1FeesAreOwedToABlockedCollector() public {
        _assertPayoutToABlockedCollectorReverts(false);
    }

    function test_burn_ofEveryProviderRevertsWhileRealizedToken0FeesAreOwedToABlockedCollector() public {
        _assertBurnRevertsUntilThePayoutIsPaused(true);
    }

    function test_burn_ofEveryProviderRevertsWhileRealizedToken1FeesAreOwedToABlockedCollector() public {
        _assertBurnRevertsUntilThePayoutIsPaused(false);
    }

    function test_mint_revertsWhileRealizedToken0FeesAreOwedToABlockedCollector() public {
        _assertMintRevertsUntilThePayoutIsPaused(true);
    }

    function test_mint_revertsWhileRealizedToken1FeesAreOwedToABlockedCollector() public {
        _assertMintRevertsUntilThePayoutIsPaused(false);
    }

    function test_burn_paysWhileTheCollectorIsBlockedOnlyOnTheTokenThatOwesItNothing() public {
        _assertBurnPaysWhenTheBlockedSideOwesNothing(true);
        _assertBurnPaysWhenTheBlockedSideOwesNothing(false);
    }

    function test_setFeeCollector_afterThePayoutPauseTheRotatedCollectorIsPaidTheHeldToken0Pot() public {
        _assertRotatedCollectorIsPaidTheHeldPot(true);
    }

    function test_setFeeCollector_afterThePayoutPauseTheRotatedCollectorIsPaidTheHeldToken1Pot() public {
        _assertRotatedCollectorIsPaidTheHeldPot(false);
    }

    function test_liquidate_commitsAToken0LoanWhileRealizedFeesAreOwedToABlockedCollector() public {
        _assertLiquidationCommitsUnderABlockedCollector(true);
    }

    function test_liquidate_commitsAToken1LoanWhileRealizedFeesAreOwedToABlockedCollector() public {
        _assertLiquidationCommitsUnderABlockedCollector(false);
    }

    function test_repay_andTheOrderAndSupplyExitsPayWhileRealizedFeesAreOwedToABlockedCollector() public {
        LoanId loanId = _openLoan(_borrower, true);
        uint256 restingOrder = _placeOrder(_maker, false, false);
        uint256 filledOrder = _placeOrder(_lender, true, false);
        vm.prank(_lender);
        (uint128 shares,) = _pair.lendAssets(false, SUPPLY, address(0));
        _fillOrdersOf(true);
        _realizeFeesAndBlockTheCollector(true);
        _realizeFeesAndBlockTheCollector(false);
        RepayParams memory repayParams = _repayInFull(loanId, address(0));

        vm.prank(_borrower);
        (bool repaid,) = _pair.repay(repayParams);
        assertTrue(repaid, "the borrower repays");
        vm.prank(_maker);
        assertEq(_pair.cancelOrder(restingOrder, 0, false, address(0)), ORDER, "the maker cancels its resting order");
        vm.prank(_lender);
        (uint256 collected,) = _pair.collectOrder(filledOrder, address(0));
        assertGt(collected, 0, "the filled maker collects");
        vm.prank(_lender);
        (uint256 withdrawn,) = _pair.unlendShares(false, shares, address(0));
        assertEq(withdrawn, SUPPLY, "the lender exits whole");
        assertGt(_v().getRealizedFeeReserve(true), 0, "the token0 pot is still held");
        assertGt(_v().getRealizedFeeReserve(false), 0, "the token1 pot is still held");
        _check("after the exits under a blocked collector");
    }

    function _deployTokens() internal override returns (ITokenModel token0_, ITokenModel token1_) {
        token0_ = ITokenModel(address(new BlocklistPausableToken("Blockable A", "BLKA")));
        token1_ = ITokenModel(address(new BlocklistPausableToken("Blockable B", "BLKB")));
    }

    function _assertPayoutToABlockedCollectorReverts(bool isToken0) internal {
        _realizeFeesAndBlockTheCollector(isToken0);

        vm.expectRevert(_blockedError(_feeCollector));
        _pair.distributeProtocolFees();
    }

    function _assertBurnRevertsUntilThePayoutIsPaused(bool isToken0) internal {
        _realizeFeesAndBlockTheCollector(isToken0);
        uint256 pot = _v().getRealizedFeeReserve(isToken0);
        uint256 liquidity = _lpBalance(_lp) / 10;

        vm.prank(_lp);
        vm.expectRevert(_blockedError(_feeCollector));
        _pair.burn(liquidity, address(0));

        _factory.pause(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES, _only());
        uint256 paid0Before = _token0.balanceOf(_lp);
        uint256 paid1Before = _token1.balanceOf(_lp);
        vm.prank(_lp);
        (uint128 amount0, uint128 amount1) = _pair.burn(liquidity, address(0));
        assertEq(_token0.balanceOf(_lp) - paid0Before, amount0, "the same burn pays token0 once the payout is paused");
        assertEq(_token1.balanceOf(_lp) - paid1Before, amount1, "and token1");
        assertGt(uint256(amount0) * amount1, 0, "both legs were paid");
        assertEq(_v().getRealizedFeeReserve(isToken0), pot, "the pot stays held in the pair");
        _check("after a burn under the payout pause");
    }

    function _assertMintRevertsUntilThePayoutIsPaused(bool isToken0) internal {
        _realizeFeesAndBlockTheCollector(isToken0);
        uint256 pot = _v().getRealizedFeeReserve(isToken0);
        (uint256 reserve0, uint256 reserve1) = _v().getReserves();
        (uint128 amount0, uint128 amount1) = (uint128(reserve0 / 10), uint128(reserve1 / 10));

        vm.prank(_lender);
        vm.expectRevert(_blockedError(_feeCollector));
        _pair.mint(amount0, amount1, _lender, "");

        _factory.pause(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES, _only());
        vm.prank(_lender);
        uint256 liquidity = _pair.mint(amount0, amount1, _lender, "");
        assertGt(liquidity, 0, "the same mint issues liquidity once the payout is paused");
        assertEq(_lpBalance(_lender), liquidity, "to the provider");
        assertEq(_v().getRealizedFeeReserve(isToken0), pot, "the pot stays held in the pair");
        _check("after a mint under the payout pause");
    }

    function _assertBurnPaysWhenTheBlockedSideOwesNothing(bool feesAreToken0) internal {
        uint256 snapshot = vm.snapshotState();
        _realizeFees(feesAreToken0);
        _block(!feesAreToken0, _feeCollector);
        uint256 pot = _v().getRealizedFeeReserve(feesAreToken0);
        assertEq(_v().getRealizedFeeReserve(!feesAreToken0), 0, "the blocked side owes the collector nothing");
        uint256 liquidity = _lpBalance(_lp) / 10;

        vm.prank(_lp);
        (uint128 amount0, uint128 amount1) = _pair.burn(liquidity, address(0));

        assertGt(uint256(amount0) * amount1, 0, "the burn pays both legs");
        assertEq(_token(feesAreToken0).balanceOf(_feeCollector), pot, "and the collector is paid the other side's pot");
        vm.revertToState(snapshot);
    }

    function _assertRotatedCollectorIsPaidTheHeldPot(bool isToken0) internal {
        _realizeFeesAndBlockTheCollector(isToken0);
        uint128 pot = uint128(_v().getRealizedFeeReserve(isToken0));
        (uint256 booked0, uint256 booked1) = _v().getAccumulatedProtocolFees();
        _factory.pause(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES, _only());

        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES
            )
        );
        _pair.distributeProtocolFees();

        _factory.setFeeCollector(_rotatedCollector, _only());
        _factory.unpause(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES, _only());
        vm.expectEmit(true, true, true, true, address(_pair));
        emit IUniPoolPairCore.ProtocolFeesDistributed(
            _rotatedCollector,
            isToken0 ? pot : 0,
            isToken0 ? 0 : pot,
            uint128(booked0) - (isToken0 ? pot : 0),
            uint128(booked1) - (isToken0 ? 0 : pot)
        );
        _pair.distributeProtocolFees();

        assertEq(_token(isToken0).balanceOf(_rotatedCollector), pot, "the rotated collector received the held pot");
        assertEq(_token(isToken0).balanceOf(_feeCollector), 0, "the blocked collector received nothing");
        assertEq(_v().getRealizedFeeReserve(isToken0), 0, "the pot is paid out");
        _check("after the payout to the rotated collector");
    }

    function _assertLiquidationCommitsUnderABlockedCollector(bool debtIsToken0) internal {
        LoanId loanId = _openLoan(_borrower, debtIsToken0);
        _block(true, _feeCollector);
        _block(false, _feeCollector);
        _makeLoansDue(debtIsToken0);
        assertGt(_v().getRealizedFeeReserve(!debtIsToken0), 0, "the crash realized a fee owed to the collector");

        LiquidationResult memory result = _liquidate();

        assertEq(debtIsToken0 ? result.totalPositions0 : result.totalPositions1, 1, "the loan was liquidated");
        assertFalse(_v().getIsLoanActive(loanId), "the loan is closed");
        _pair.stabilize();
        _check("after a liquidation under a blocked collector");
    }

    function _realizeFeesAndBlockTheCollector(bool isToken0) internal {
        _realizeFees(isToken0);
        _block(isToken0, _feeCollector);
    }

    function _realizeFees(bool isToken0) internal {
        _swap(_taker, !isToken0, isToken0 ? 2000e18 : 1000e18);
        assertGt(_v().getRealizedFeeReserve(isToken0), 0, "the swap realized a protocol fee on its input side");
    }

    function _block(bool isToken0, address account) internal {
        BlocklistPausableToken(address(_token(isToken0))).setBlocked(account, true);
    }

    function _blockedError(address account) internal pure returns (bytes memory error_) {
        error_ = abi.encodeWithSelector(BlocklistPausableToken.BlocklistPausableTokenBlocked.selector, account);
    }
}
