// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, InterestParams, LoanId, LoanParams, PairToken, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairBorrowAtCappedMultiplierTest is UniPoolPairFillFixture {
    uint128 internal constant FIRST_LOAN = 1e28;
    uint128 internal constant LAST_REFUSED = 999e27;
    uint128 internal constant FIRST_BOOKED = 999e27 + 1;
    uint256 internal constant SCALED_AT_THE_CAP = 1000;

    address internal latecomer = address(0x1A7E);

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (4e31, 2e31);
    }

    function _setMaxRatesOnToken1() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 1,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _borrowParams(address who, uint128 amount) internal returns (BorrowParams memory bp_) {
        IUniPoolPair p = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = p.previewReserves();
        int24 tick = p.calcTickAtPrice(
            (r0 * WAD) / r1,
            p.previewInterestMultiplier1(vm.getBlockTimestamp()),
            p.previewYieldAccumulator(false),
            true
        ) + p.getTickBuffer() + 2;
        bp_ = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: who,
            to: who,
            callbackData: ""
        });
        token0.mint(who, 1e33);
        vm.prank(who);
        token0.approve(address(pair), type(uint256).max);
    }

    function _borrow(address who, uint128 amount) internal returns (LoanId id_) {
        BorrowParams memory bp = _borrowParams(who, amount);
        vm.prank(who);
        (id_,) = pair.borrowTracked(bp);
    }

    function _saturateToken1() internal returns (LoanId first_) {
        first_ = _borrow(borrower, FIRST_LOAN);
        _setMaxRatesOnToken1();
        for (uint256 i; i < 21; ++i) {
            vm.warp(vm.getBlockTimestamp() + 730 days);
            pair.updateState();
        }
        Ledger memory l = pair.ledger1();
        assertEq(l.interestMultiplier, State.MAX_INTEREST_MULTIPLIER, "setup: token1's multiplier sits at the cap");
        assertEq(l.totalBorrowed, FIRST_LOAN, "setup: accrual alone left the first loan open");
    }

    function _bookAtTheCap() internal returns (LoanId first_, LoanId booked_) {
        first_ = _saturateToken1();
        booked_ = _borrow(latecomer, FIRST_BOOKED);
    }

    function test_borrow_clearingACappedSideRevertsBelowTheScaledDebtFloor() public {
        _saturateToken1();
        BorrowParams memory bp = _borrowParams(latecomer, LAST_REFUSED);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        vm.prank(latecomer);
        IUniPoolPairCore(address(pair)).borrow(bp);

        bp = _borrowParams(latecomer, 1000e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        vm.prank(latecomer);
        IUniPoolPairCore(address(pair)).borrow(bp);
    }

    function test_borrow_clearingACappedSideBooksTheLoanAtTheCap() public {
        (LoanId first, LoanId booked) = _bookAtTheCap();
        Ledger memory l = pair.ledger1();
        IUniPoolPair p = IUniPoolPair(address(pair));
        assertFalse(p.getIsLoanActive(first), "the borrow's own preamble liquidated the side's last loan");
        assertEq(l.totalBorrowed, FIRST_BOOKED, "the new loan is the side's whole debt");
        assertEq(l.interestMultiplier, State.MAX_INTEREST_MULTIPLIER, "the reset is deferred past the borrow");
        assertEq(p.getLoan(booked).scaledDebt, SCALED_AT_THE_CAP, "booked at the capped multiplier, ceiled");
        assertEq(l.scaledBorrow, SCALED_AT_THE_CAP, "the side's scaled debt is the new loan's alone");
    }

    function test_updateState_sideHoldingALoanBookedAtTheCapAccruesNothing() public {
        _bookAtTheCap();
        Ledger memory before = pair.ledger1();
        for (uint256 i; i < 3; ++i) {
            vm.warp(vm.getBlockTimestamp() + 365 days);
            pair.updateState();
        }
        Ledger memory post = pair.ledger1();
        assertEq(post.interestMultiplier, State.MAX_INTEREST_MULTIPLIER, "the multiplier stays at the cap");
        assertEq(post.supplyIndex, before.supplyIndex, "the suppliers earn nothing");
        assertEq(post.protocolFeesAccumulated, before.protocolFeesAccumulated, "the protocol books no cut");
        assertEq(post.unrealizedInterestCut, before.unrealizedInterestCut);
        assertEq(post.interestCutFraction, before.interestCutFraction);
        assertEq(post.scaledBorrow, SCALED_AT_THE_CAP);
        assertEq(post.totalBorrowed, FIRST_BOOKED);
    }

    function test_repay_loanBookedAtTheCapPaysItsCeiledPrincipalThenTheNextAccrualResets() public {
        (, LoanId booked) = _bookAtTheCap();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        uint256 owed = SCALED_AT_THE_CAP * State.MAX_INTEREST_MULTIPLIER / RAY;
        token1.mint(latecomer, owed - FIRST_BOOKED);
        uint256 balanceBefore = token1.balanceOf(latecomer);
        vm.startPrank(latecomer);
        token1.approve(address(pair), type(uint256).max);
        (bool success, uint256 remaining) = pair.repay(
            RepayParams({
                loanId: booked,
                amount: FIRST_BOOKED,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(success, "the loan closes");
        assertEq(remaining, 0);
        assertEq(balanceBefore - token1.balanceOf(latecomer), 1e30, "a year later it costs the ceiled principal only");
        Ledger memory l = pair.ledger1();
        assertEq(l.totalBorrowed, 0, "the side is clear");
        assertEq(l.scaledBorrow, 0);
        assertEq(l.interestMultiplier, State.MAX_INTEREST_MULTIPLIER, "the repay's preamble ran while debt was open");

        pair.updateState();
        assertEq(pair.ledger1().interestMultiplier, RAY, "the first accrual after the close resets the side");
    }

    function test_borrow_afterAKeeperClearsTheCappedSideBooksAtRay() public {
        _saturateToken1();
        pair.liquidate(type(uint256).max);
        Ledger memory l = pair.ledger1();
        assertEq(l.totalBorrowed, 0, "the keeper cleared the side");
        assertEq(l.interestMultiplier, State.MAX_INTEREST_MULTIPLIER, "setup: no accrual ran since the clear");

        LoanId id = _borrow(latecomer, 1000e18);
        l = pair.ledger1();
        assertEq(l.interestMultiplier, RAY, "the borrow's preamble reset the side before the loan booked");
        assertEq(IUniPoolPair(address(pair)).getLoan(id).scaledDebt, 1000e18, "booked at RAY");
        assertEq(l.scaledBorrow, 1000e18);
    }
}
