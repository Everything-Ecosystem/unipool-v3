// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, InterestParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_D } from "../../src/libraries/CryptoSwapConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairUnlendCollateralFoldDomainTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant PENALTY = 1500;
    uint128 internal constant GENESIS = 2e32;
    uint128 internal constant DRIVER_LOAN = 4e30;
    uint256 internal constant HEADROOM = 5e29;
    int16 internal constant DRIVER_TICK_OFFSET = 150;
    int24 internal constant COLLATERAL_TICK = 1500;

    address internal driver = address(0xB1B1);

    IUniPoolPair internal views;
    LoanId internal loanId;
    uint128 internal collateral;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = views;
        vm.startPrank(address(factory));
        pair.setLendFactor(false, 40_000);
        pair.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 10_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            false
        );
        vm.stopPrank();

        token0.mint(driver, GENESIS);
        _openToken1Loan(driver, DRIVER_LOAN, DRIVER_TICK_OFFSET);
        _openLentLoanUpToTheFoldDomain();
    }

    function test_unlendCollateral_yieldInsideTheFoldDomainIsAdmitted() public {
        _accrue(1 days);
        (uint256 grownValue, uint256 folded) = _afterOptOut();
        assertGt(grownValue, collateral, "arrangement: the collateral earned no yield");
        assertLe(folded, MAX_D, "arrangement: the yield already leaves the fold domain");

        vm.prank(borrower);
        pair.unlendCollateral(loanId);

        LoanInfo memory loan = views.getLoan(loanId);
        assertFalse(loan.isLent, "the collateral is still lent");
        assertEq(loan.collateral, grownValue, "the yield did not join the custody");
    }

    function test_unlendCollateral_yieldThatLeavesTheFoldDomainRevertsCollateralReserveOverflow() public {
        _accrue(365 days);
        (uint256 grownValue, uint256 folded) = _afterOptOut();
        assertLe(grownValue, type(uint128).max, "arrangement: the grown value no longer fits the ledger");
        assertGt(folded, MAX_D, "arrangement: the yield still fits the fold domain");

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.unlendCollateral(loanId);
    }

    function test_repay_returnsTheCollateralAfterTheOptOutLeftTheFoldDomain() public {
        _accrue(365 days);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.unlendCollateral(loanId);

        uint128 owed = views.getLoan(loanId).amount;
        token0.mint(borrower, owed);
        uint256 balanceBefore = token1.balanceOf(borrower);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool repaid,) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: owed,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        assertTrue(repaid, "the full repay could not close the loan");
        assertFalse(views.getIsLoanActive(loanId), "the loan survived its own full repay");
        (,, uint256 rehomed) = views.getSupplyPosition(borrower, false);
        assertGe(
            token1.balanceOf(borrower) - balanceBefore + rehomed, collateral, "the repay returned less than was posted"
        );
    }

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (GENESIS, GENESIS);
    }

    function _openLentLoanUpToTheFoldDomain() internal {
        (,, uint256 priceScale,, uint64 precision0, uint64 precision1) = views.getCurveParams();
        assertEq(priceScale, WAD, "arrangement: the price scale left par");
        assertEq(uint256(precision0) * precision1, 1, "arrangement: a token is not 18-decimal");

        uint256 target = MAX_D - HEADROOM - _folded();
        uint256 price = views.calcPriceAtTick(
            COLLATERAL_TICK, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        );
        token1.mint(borrower, target + HEADROOM);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId, collateral) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: uint128(target * BPS * WAD / ((BPS + PENALTY) * price)),
                    liquidationTick: COLLATERAL_TICK,
                    maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        pair.lendCollateral(loanId);
        vm.stopPrank();

        assertGt(collateral, target - HEADROOM, "arrangement: the collateral stops short of the fold domain");
        assertTrue(views.getLoan(loanId).isLent, "arrangement: the collateral is not lent");
    }

    function _accrue(uint256 elapsed) internal {
        vm.warp(vm.getBlockTimestamp() + elapsed);
        pair.updateState();
    }

    function _afterOptOut() internal view returns (uint256 grownValue_, uint256 folded_) {
        LoanInfo memory loan = views.getLoan(loanId);
        grownValue_ = uint256(loan.collateralShares).fullMulDiv(pair.ledger1().supplyIndex, RAY) + loan.collateralWedge;
        folded_ = _folded() - loan.collateral + grownValue_;
    }

    function _folded() internal view returns (uint256 folded_) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        folded_ = uint256(l0.pricingReserve) + l0.collateralBalance + l1.pricingReserve + l1.collateralBalance;
    }
}
