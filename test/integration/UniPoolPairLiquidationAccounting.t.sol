// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { FrontSeedHarness, deployFrontSeedHarness } from "../harness/FrontSeedHarness.t.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidationAccountingTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    struct Book {
        uint256 claims;
        uint256 backing;
        uint256 reserveClaim;
        uint256 pricingReserve;
        uint256 survivingNet;
        uint256 front;
        uint256 supplyIndex;
        uint256 reserveShares;
        uint256 totalSupplyShares;
    }

    address internal senior = address(0x5E7108);
    address internal senior2 = address(0x5E7109);
    address internal survivor = address(0xDEEB);
    address internal lp2 = address(0xA11CE2);

    uint256 internal constant BOOK_TOLERANCE = 10;
    uint256 constant TOL = 1e9; // rounding dust (ceil share floor, per-loan repay basis), ≪ the ~e20 protocol cut

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function test_liquidate_keepsOnlyTheReserveSliceOfTheSurvivingReceivable() public {
        _configure(100_000, 1_000_000);
        _seedUnderwaterBook(4_000_000e18, 1_000_000e18, 73 days, 5 days);
        Book memory pre = _book();
        assertLe(pre.claims, pre.backing, "claims backed before the pass");

        assertFalse(_liquidate().parked0, "pass drains");

        Book memory post = _book();
        assertGt(post.survivingNet, 0, "surviving receivable remains");
        assertLt(post.reserveClaim, post.pricingReserve + post.survivingNet, "reserve keeps only its slice");
        assertLe(post.claims, post.backing, "claims backed after the pass");
        assertApproxEqAbs(post.claims, post.backing, BOOK_TOLERANCE, "reserve absorbs exactly the loss");
    }

    function test_liquidate_keepsOnlyTheReserveSliceAtOrdinaryRates() public {
        _configure(2000, 10_000);
        _seedUnderwaterBook(1_500_000e18, 400_000e18, 3650 days, 250 days);

        assertFalse(_liquidate().parked0, "pass drains");

        Book memory post = _book();
        assertGt(post.survivingNet, 0, "surviving receivable remains");
        assertLe(post.claims, post.backing, "claims backed after the pass");
        assertApproxEqAbs(post.claims, post.backing, BOOK_TOLERANCE, "reserve absorbs exactly the loss");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_splitsOnlyTheReceivableTheRetainedFrontHasNotDrawn() public {
        _configure(100_000, 1_000_000);
        _supply(senior, 4_000_000e18);
        _supply(senior2, 1_000_000e18);
        _openUnderwaterTicks();
        for (uint256 i; i < 4; ++i) {
            _openToken0Loan(survivor, 40_000e18, 150 + int16(uint16(11 * i)));
        }
        _accrue(20 days);
        vm.prank(senior2);
        pair.unlendShares(true, 50_000e18, address(0));
        _accrue(53 days);
        _accrue(5 days);
        uint256 frontBefore = _book().front;
        assertGt(frontBefore, 0, "exit fronted its interest");

        LiquidationResult memory res = _liquidate();

        Book memory post = _book();
        assertLt(res.frontLoss0, frontBefore, "front partly retained");
        assertLe(post.claims, post.backing, "claims backed after the pass");
        assertApproxEqAbs(post.claims, post.backing, BOOK_TOLERANCE, "reserve absorbs exactly the loss");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_frontLossWithASeniorBookAbsorbsExactlyTheLoss() public {
        _configure(100_000, 1_000_000);
        _supply(senior, 4_000_000e18);
        _supply(senior2, 1_000_000e18);
        for (uint256 i; i < 3; ++i) {
            _openToken0Loan(borrower, 70_000e18, 109 + int16(uint16(i)));
        }
        _openToken0Loan(survivor, 1000e18, 200);
        _accrue(60 days);
        vm.prank(senior2);
        pair.unlendShares(true, 990_000e18, address(0));
        _accrue(18 days);
        Book memory pre = _book();
        assertGt(pre.front, 0, "exit fronted its interest");
        int256 before = _surplus();

        _liquidate();

        Book memory post = _book();
        assertGt(pre.front - post.front, 0, "the survivor's receivable no longer backs the whole front");
        assertLe(post.claims, post.backing, "claims backed after the pass");
        _assertPassKeepsTheBook(before);
    }

    function test_liquidate_keepsTheRepaidInterestOfAnotherLoanInTheReserveClaim() public {
        _configure(100_000, 1_000_000);
        _openUnderwaterTicks();
        LoanId payerLoan = _openToken0Loan(survivor, 40_000e18, 200);
        _accrue(73 days);
        _repayToken0Full(payerLoan);
        assertLt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the repaid interest sits as a prepaid credit");
        _accrue(5 days);
        int256 before = _surplus();

        assertFalse(_liquidate().parked0, "pass drains");

        _assertPassKeepsTheBook(before);
        assertLt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the credit survives the pass");
    }

    function test_liquidate_keepsTheRepaidInterestInTheReserveClaimWithASeniorBook() public {
        _configure(100_000, 1_000_000);
        _supply(senior, 4_000_000e18);
        _openUnderwaterTicks();
        LoanId payerLoan = _openToken0Loan(survivor, 40_000e18, 200);
        _accrue(73 days);
        _repayToken0Full(payerLoan);
        assertLt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the repaid interest sits as a prepaid credit");
        _accrue(5 days);
        int256 before = _surplus();

        assertFalse(_liquidate().parked0, "pass drains");

        _assertPassKeepsTheBook(before);
    }

    function test_liquidate_keepsTheMintSurplusInTheReserveClaim() public {
        _configure(100_000, 1_000_000);
        _supply(senior, 1_000_000e18);
        _openUnderwaterTicks();
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(73 days);
        _mintHalfTheClaimBasis();
        _accrue(5 days);
        int256 before = _surplus();

        assertFalse(_liquidate().parked0, "pass drains");

        _assertPassKeepsTheBook(before);
    }

    function test_liquidate_seniorEnteringAfterTheAccrualAbsorbsExactlyTheLoss() public {
        _configure(100_000, 1_000_000);
        _openUnderwaterTicks();
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(73 days);
        _supply(senior, 4_000_000e18);
        _accrue(5 days);
        int256 before = _surplus();

        assertFalse(_liquidate().parked0, "pass drains");

        _assertPassKeepsTheBook(before);
    }

    function test_liquidate_seniorEnteringAfterTheAccrualIsChargedOnlyItsGrowth() public {
        _configure(100_000, 1_000_000);
        _openUnderwaterTicks();
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(73 days);
        _supply(senior, 4_000_000e18);
        _accrue(5 days);
        Ledger memory pre = pair.ledger0();
        int256 before = _surplus();

        LiquidationResult memory res = _liquidate();

        uint256 charge = pre.pricingReserve - res.totalAmount0 - pair.ledger0().pricingReserve;
        assertGt(charge, 0, "the senior's own growth is charged");
        assertEq(charge, _seniorGrowth(pre), "the charge stops at the senior's growth");
        _assertPassKeepsTheBook(before);
    }

    function test_liquidate_seniorEnteringBeforeAPriceDrivenCascadeIsChargedOnlyItsGrowth() public {
        _configureKinkedRates();
        for (uint256 i; i < 8; ++i) {
            _openToken0Loan(borrower, 70_000e18, int16(uint16(1 + i)));
        }
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(90 days);
        _supply(senior, 1_000_000e18);
        _pushToken0UpUntilDue();
        pair.updateState();
        Ledger memory pre = pair.ledger0();
        int256 before = _surplus();

        LiquidationResult memory res = _liquidate();

        uint256 charge = pre.pricingReserve - res.totalAmount0 - pair.ledger0().pricingReserve;
        assertEq(charge, _seniorGrowth(pre), "the charge stops at the senior's growth");
        _assertPassKeepsTheBook(before);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_frontWriteOffAndChargeNeverExceedTheDeadInterest() public {
        _seedFrontAndLateSenior();
        Ledger memory pre = pair.ledger0();
        assertGt(pre.frontedYield, 0, "the exit fronted its interest");
        int256 before = _surplus();

        LiquidationResult memory res = _liquidate();

        Ledger memory post = pair.ledger0();
        assertLt(post.frontedYield, pre.frontedYield, "the pass writes part of the front off");
        assertLe(
            pre.pricingReserve - res.totalAmount0 - post.pricingReserve,
            _deadNet(pre, post, res.totalAmount0),
            "the reserve gives up at most the principal and the dead interest"
        );
        _assertPassKeepsTheBook(before);
    }

    function test_previewReserves_matchesTheCommitWhenTheSeniorGrowthCapsTheCharge() public {
        _configure(100_000, 1_000_000);
        _openUnderwaterTicks();
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(73 days);
        _supply(senior, 4_000_000e18);
        _accrue(5 days);

        _assertStabilizeLandsOnThePreview();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_previewReserves_matchesTheCommitWhenTheFrontWriteOffCapsTheCharge() public {
        _seedFrontAndLateSenior();

        _assertStabilizeLandsOnThePreview();
    }

    function test_previewReserves_matchesTheCommitWhenATwoSidedPassSeizesLentCollateral() public {
        _configure(100_000, 1_000_000);
        _configureToken1(100_000);
        _openUnderwaterTicks();
        for (uint256 i; i < 4; ++i) {
            _openToken1Loan(borrower, 35_000e18, 109 + int16(uint16(i)), true);
        }
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(73 days);
        _supply(senior, 4_000_000e18);
        _accrueUntilDue();
        uint256 lentBefore = pair.ledger0().lentCollatTotal;

        _assertStabilizeLandsOnThePreview();

        assertLt(pair.ledger0().lentCollatTotal, lentBefore, "the pass seized lent collateral into token0");
    }

    function test_liquidate_afterAReserveOutflowAbsorbsExactlyTheLoss() public {
        _configure(100_000, 1_000_000);
        _supply(senior, 4_000_000e18);
        _openUnderwaterTicks();
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(60 days);
        _swapToken0Out(100_000e18);
        _accrueUntilDue();
        int256 before = _surplus();

        assertFalse(_liquidate().parked0, "pass drains");

        _assertPassKeepsTheBook(before);
    }

    function test_liquidate_afterAReserveInflowNeverOverCreditsTheReserve() public {
        _configure(100_000, 1_000_000);
        _supply(senior, 4_000_000e18);
        _openUnderwaterTicks();
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(60 days);
        _crashToken0In(300_000e18);
        _accrueUntilDue();
        int256 before = _surplus();

        assertFalse(_liquidate().parked0, "pass drains");

        _assertPassKeepsTheBook(before);
    }

    function test_liquidate_twoSidedPassAbsorbsExactlyTheLossOnEachSide() public {
        _configure(100_000, 1_000_000);
        _configureToken1(100_000);
        _supply(senior, 4_000_000e18);
        _openUnderwaterTicks();
        for (uint256 i; i < 4; ++i) {
            _openToken1Loan(borrower, 35_000e18, 109 + int16(uint16(i)));
        }
        _openToken0Loan(survivor, 10_000e18, 200);
        _accrueUntilDue();
        int256 before = _surplus();

        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertGt(res.liquidatedTicks0, 0, "token0 ticks settle");
        assertGt(res.liquidatedTicks1, 0, "token1 ticks settle in the same pass");
        assertGt(res.totalCollateral0, 0, "token1 loans' collateral is seized into the token0 reserve");
        _assertPassKeepsTheBook(before);
    }

    function test_repay_capLegCutsTheReserveClaimByTheWriteOffOnly() public {
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployFrontSeedHarness()));
        LoanId loan = _openToken0Loan(survivor, 60_000e18, 200);
        _accrue(365 days);
        Ledger memory l = pair.ledger0();
        uint256 receivable =
            l.scaledBorrow.fullMulDiv(l.interestMultiplier, RAY) - l.totalBorrowed - l.unrealizedInterestCut;
        FrontSeedHarness(address(pair)).seedFrontedYield0(int128(int256(receivable + 1000e18)));
        uint256 claimBefore = _reserveClaim();
        uint256 reserveBefore = pair.ledger0().pricingReserve;

        _repayToken0(loan, 30_000e18);

        uint256 claimAfter = _reserveClaim();
        uint256 reserveAfter = pair.ledger0().pricingReserve;
        assertGt(reserveBefore - reserveAfter, 0, "the cap leg writes the un-backed front off");
        assertApproxEqAbs(claimBefore - claimAfter, reserveBefore - reserveAfter, 1, "the claim drops by it only");
        assertGe(claimAfter, reserveAfter, "reserve claim covers the curve reserve");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_lpExitAheadOfTheEscrowsLeavesBothPaidInFull() public {
        _configure(100_000, 1_000_000);
        LoanId survivorLoan = _seedUnderwaterBook(4_000_000e18, 1_000_000e18, 73 days, 5 days);
        assertFalse(_liquidate().parked0, "pass drains");
        _repayToken0Full(survivorLoan);

        Book memory book = _book();
        (, uint128 seniorShares,) = IUniPoolPair(address(pair)).getSupplyPosition(senior, true);
        (, uint128 senior2Shares,) = IUniPoolPair(address(pair)).getSupplyPosition(senior2, true);

        uint256 bal = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        (uint128 lpPaid,) = pair.burn(bal, lp);
        assertLe(lpPaid, book.reserveClaim, "lp paid at most its claim");

        assertEq(_unlendAll(senior, seniorShares), uint256(seniorShares).fullMulDiv(book.supplyIndex, RAY));
        assertEq(_unlendAll(senior2, senior2Shares), uint256(senior2Shares).fullMulDiv(book.supplyIndex, RAY));
    }

    function test_liquidate_booksTheReserveKeptForTheSeniorsAsAPrepaidCredit() public {
        _seedSeniorDefaultBook();

        assertLt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the seniors' reserve is a prepaid credit");
        assertApproxEqAbs(_untrackedCash(), 0, BOOK_TOLERANCE, "no cash sits outside the ledgers");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendShares_afterADefaultAdvancesOnlyTheLegTheHeldReserveDoesNotPay() public {
        _seedSeniorDefaultBook();
        int256 creditBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        (, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(senior, true);

        int256 leg = int256(_unlendAll(senior, shares)) - 1_000_000e18;

        int256 frontAfter = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertEq(frontAfter, creditBefore + leg, "the leg consumes the credit before it advances");
        assertLt(frontAfter, leg, "only the slice the held reserve does not pay is advanced");
        assertApproxEqAbs(_untrackedCash(), 0, BOOK_TOLERANCE, "no cash sits outside the ledgers");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_survivorDefaultAfterASeniorExitLandsTheReserveOnTheClaim() public {
        _seedSeniorDefaultBook();
        (, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(senior, true);
        _unlendAll(senior, shares);
        _accrueWeeksUntilDue();

        assertGt(_liquidate().frontLoss0, 0, "the survivor's advance is written off");

        assertEq(pair.ledger0().totalBorrowed, 0, "the survivor defaults");
        assertApproxEqAbs(
            pair.ledger0().pricingReserve, _reserveClaim(), BOOK_TOLERANCE, "the reserve lands on the claim"
        );
        assertApproxEqAbs(_untrackedCash(), 0, BOOK_TOLERANCE, "no cash sits outside the ledgers");
        uint256 bal = lpOf(address(pair)).balanceOf(lp);
        uint256 claimShare = _reserveClaim() * bal / lpOf(address(pair)).totalSupply();
        vm.prank(lp);
        (uint128 lpPaid,) = pair.burn(bal, lp);
        assertApproxEqAbs(lpPaid, claimShare, BOOK_TOLERANCE, "the lp is paid its claim");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_survivorAfterASeniorExitKeepsTheHeldReserveCredited() public {
        LoanId loan = _seedSeniorDefaultBook();
        (, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(senior, true);
        _unlendAll(senior, shares);
        _accrue(30 days);

        _repayToken0Full(loan);

        assertEq(pair.ledger0().totalBorrowed, 0, "the survivor repays");
        assertApproxEqAbs(
            -IUniPoolPair(address(pair)).getFrontedYield(true),
            int256(_reserveClaim()) - int256(uint256(pair.ledger0().pricingReserve)),
            BOOK_TOLERANCE,
            "the claim's off-curve leg is all prepaid credit"
        );
        assertApproxEqAbs(_untrackedCash(), 0, BOOK_TOLERANCE, "no cash sits outside the ledgers");
    }

    function _configure(uint32 baseRateBps, uint32 lendFactorBps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: baseRateBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        factory.setLendFactor(lendFactorBps, tokens);
    }

    function _configureToken1(uint32 baseRateBps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: baseRateBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _configureKinkedRates() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 0,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            tokens
        );
        factory.setLendFactor(10_000, tokens);
    }

    function _seedFrontAndLateSenior() internal {
        _configure(100_000, 1_000_000);
        _supply(senior, 8_000_000e18);
        _openUnderwaterTicks();
        for (uint256 i; i < 4; ++i) {
            _openToken0Loan(survivor, 40_000e18, 150 + int16(uint16(11 * i)));
        }
        _accrue(78 days);
        // the late senior's entry settles the first default, whose reserve kept for the seniors is a prepaid credit:
        // the exit after it consumes the credit and advances the rest against the surviving loans
        _supply(senior2, 8_000_000e18);
        vm.prank(senior);
        pair.unlendShares(true, 7_000_000e18, address(0));
        _accrue(5 days);
    }

    function _pushToken0UpUntilDue() internal {
        for (uint256 i; i < 120; ++i) {
            (uint256 previewed,) = IUniPoolPair(address(pair)).previewReserves();
            if (previewed != pair.ledger0().pricingReserve) return;
            _swapToken0Out(25_000e18);
            vm.warp(vm.getBlockTimestamp() + 1 hours);
        }
        fail();
    }

    function _assertStabilizeLandsOnThePreview() internal {
        uint256 borrowedBefore = pair.ledger0().totalBorrowed;
        (uint256 previewed0, uint256 previewed1) = IUniPoolPair(address(pair)).previewReserves();

        pair.stabilize();

        assertLt(pair.ledger0().totalBorrowed, borrowedBefore, "the preamble settles the token0 backlog");
        assertEq(pair.ledger0().pricingReserve, previewed0, "token0 reserve lands on the preview");
        assertEq(pair.ledger1().pricingReserve, previewed1, "token1 reserve lands on the preview");
    }

    function _seedUnderwaterBook(uint128 seniorSupply, uint128 senior2Supply, uint256 firstStep, uint256 secondStep)
        internal
        returns (LoanId survivorLoan_)
    {
        _supply(senior, seniorSupply);
        _supply(senior2, senior2Supply);
        _openUnderwaterTicks();
        survivorLoan_ = _openToken0Loan(survivor, 10_000e18, 200);
        _accrue(firstStep);
        _accrue(secondStep);
    }

    function _seedSeniorDefaultBook() internal returns (LoanId survivorLoan_) {
        _configure(2000, 1_000_000);
        _supply(senior, 1_000_000e18);
        for (uint256 i; i < 4; ++i) {
            _openToken0Loan(borrower, 50_000e18, 4);
        }
        survivorLoan_ = _openToken0Loan(survivor, 100_000e18, 16);
        _accrueUntilDue();
        assertFalse(_liquidate().parked0, "the group defaults");
        assertEq(pair.ledger0().totalBorrowed, 100_000e18, "the survivor stays open");
    }

    function _openUnderwaterTicks() internal {
        for (uint256 i; i < 8; ++i) {
            _openToken0Loan(borrower, 70_000e18, 109 + int16(uint16(i)));
        }
    }

    function _liquidate() internal returns (LiquidationResult memory res_) {
        res_ = pair.liquidate(type(uint256).max);
        assertGt(res_.liquidatedTicks0, 0, "underwater ticks settle");
        assertEq(res_.liquidatedTicks1, 0, "token1 side untouched");
    }

    function _supply(address who, uint128 assets) internal {
        token0.mint(who, assets);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, assets, address(0));
        vm.stopPrank();
    }

    function _mintHalfTheClaimBasis() internal {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        uint256 add0 = (uint256(l0.reserveShares).fullMulDiv(l0.supplyIndex, RAY) + l0.reserveDust) / 2;
        uint256 add1 = (uint256(l1.reserveShares).fullMulDiv(l1.supplyIndex, RAY) + l1.reserveDust) / 2;
        token0.mint(lp2, add0);
        token1.mint(lp2, add1);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(uint128(add0), uint128(add1), lp2, "");
        vm.stopPrank();
    }

    function _openToken0Loan(address who, uint128 amount, int16 tickOffset) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        token1.mint(who, 10_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _repayToken0Full(LoanId loanId) internal {
        _repayToken0(loanId, IUniPoolPair(address(pair)).getLoan(loanId).amount);
    }

    function _repayToken0(LoanId loanId, uint128 amount) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(loan.owner, amountToRepay + 1e18);
        vm.startPrank(loan.owner);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _unlendAll(address who, uint128 shares) internal returns (uint256 paid_) {
        uint256 before = token0.balanceOf(who);
        vm.prank(who);
        pair.unlendShares(true, shares, address(0));
        paid_ = token0.balanceOf(who) - before;
    }

    function _accrue(uint256 duration) internal {
        vm.warp(vm.getBlockTimestamp() + duration);
        pair.updateState();
    }

    function _accrueUntilDue() internal {
        for (uint256 i; i < 365; ++i) {
            (uint256 previewed,) = IUniPoolPair(address(pair)).previewReserves();
            if (previewed != pair.ledger0().pricingReserve) return;
            _accrue(1 days);
        }
        fail();
    }

    function _accrueWeeksUntilDue() internal {
        for (uint256 i; i < 520; ++i) {
            (uint256 previewed,) = IUniPoolPair(address(pair)).previewReserves();
            if (previewed != pair.ledger0().pricingReserve) return;
            _accrue(7 days);
        }
        fail();
    }

    function _untrackedCash() internal view returns (int256 untracked_) {
        Ledger memory l = pair.ledger0();
        int256 named = int256(uint256(l.pricingReserve)) + int256(uint256(l.supplyBalance))
            + int256(uint256(l.orderBalance)) + int256(uint256(l.collateralBalance)) + int256(l.fillClaimsOwed)
            + int256(uint256(l.protocolFeesAccumulated)) - int256(uint256(l.unrealizedInterestCut))
            - int256(l.totalBorrowed) - IUniPoolPair(address(pair)).getFrontedYield(true);
        untracked_ = int256(token0.balanceOf(address(pair))) - named;
    }

    function _reserveClaim() internal view returns (uint256 claim_) {
        Ledger memory l = pair.ledger0();
        claim_ = (uint256(l.reserveShares) * l.supplyIndex + l.reserveDustFraction) / RAY + l.reserveDust;
    }

    function _surplus() internal view returns (int256 surplus_) {
        Ledger memory l = pair.ledger0();
        uint256 backing = token0.balanceOf(address(pair)) + l.scaledBorrow.fullMulDivUp(l.interestMultiplier, RAY)
            - l.protocolFeesAccumulated - l.collateralBalance;
        uint256 claims = l.totalSupplyShares.fullMulDiv(l.supplyIndex, RAY) + l.reserveDust;
        surplus_ = int256(backing) - int256(claims);
    }

    function _seniorGrowth(Ledger memory l) internal pure returns (uint256 growth_) {
        growth_ = (l.totalSupplyShares - l.reserveShares).fullMulDiv(l.supplyIndex, RAY)
            .zeroFloorSub(uint256(l.supplyBalance) + l.lentOrderTotal + l.lentCollatTotal);
    }

    function _deadNet(Ledger memory pre, Ledger memory post, uint256 principal) internal pure returns (uint256 dead_) {
        uint256 debtBefore = pre.scaledBorrow.fullMulDivUp(pre.interestMultiplier, RAY);
        uint256 debtAfter = post.scaledBorrow.fullMulDivUp(post.interestMultiplier, RAY);
        dead_ = (debtBefore - debtAfter - principal) - (pre.unrealizedInterestCut - post.unrealizedInterestCut);
    }

    function _assertPassKeepsTheBook(int256 before) internal view {
        assertApproxEqAbs(_surplus(), before, BOOK_TOLERANCE, "the pass moves claims and backing together");
        assertGe(_reserveClaim(), pair.ledger0().pricingReserve, "reserve claim covers the curve reserve");
    }

    function _book() internal view returns (Book memory b_) {
        Ledger memory l = pair.ledger0();
        uint256 debt = l.scaledBorrow.fullMulDivUp(l.interestMultiplier, RAY);
        b_.supplyIndex = l.supplyIndex;
        b_.reserveShares = l.reserveShares;
        b_.totalSupplyShares = l.totalSupplyShares;
        b_.claims = l.totalSupplyShares.fullMulDiv(l.supplyIndex, RAY);
        b_.backing = token0.balanceOf(address(pair)) + debt - l.protocolFeesAccumulated;
        b_.reserveClaim = uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY);
        b_.pricingReserve = l.pricingReserve;
        b_.survivingNet =
            l.totalBorrowed == 0 ? 0 : debt.zeroFloorSub(l.totalBorrowed).zeroFloorSub(l.unrealizedInterestCut);
        b_.front = l.frontedYield;
    }

    function _setLendFactor0(uint32 factorBps) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, factorBps);
    }

    function _placeLentToken0Order(address who, uint128 inputAmount, int24 tick) internal returns (uint256 orderId) {
        token0.mint(who, inputAmount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, inputAmount, true, address(0));
        vm.stopPrank();
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * WAD) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: maker,
            to: maker,
            callbackData: ""
        });
        token1.mint(maker, 5_000_000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _buyToken0Out(uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _wedgeHolds0() internal view returns (bool) {
        Ledger memory l = pair.ledger0();
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        return claim + 64 >= l.pricingReserve;
    }

    function _loanIsLiquidatable0(LoanId loanId) internal returns (bool) {
        pair.updateState();
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * WAD) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, false);
        return loan.tick <= currentTick;
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_liquidatesStaleLoanBeforeFronting() public {
        _setLendFactor0(10_000);

        int24 tick = 60;
        uint128 orderInput = 5000e18;
        uint256 orderId = _placeLentToken0Order(maker, orderInput, tick);

        LoanId loanId = _openToken0Loan(15_000e18, 8);
        LoanInfo memory loanAtOpen = IUniPoolPair(address(pair)).getLoan(loanId);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);

        assertTrue(_loanIsLiquidatable0(loanId), "loan must be liquidatable at cancel entry (pre-condition)");
        uint256 versionBefore = IUniPoolPair(address(pair)).getTickVersion(loanAtOpen.tick, true);
        assertEq(versionBefore, loanAtOpen.tickVersion, "loan tick not yet liquidated before cancel");

        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));

        uint256 versionAfter = IUniPoolPair(address(pair)).getTickVersion(loanAtOpen.tick, true);
        assertGt(versionAfter, versionBefore, "cancel liquidated the stale loan before fronting (preamble)");
        assertEq(_totalLoans0(), 0, "the stale token0 loan is gone");

        assertTrue(_wedgeHolds0(), "junior LP reserve not written down by a phantom frontLoss");
        int128 fronted = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertLe(
            fronted > 0 ? uint256(uint128(fronted)) : 0,
            _receivable0(),
            "front bounded by the POST-liquidation receivable"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_preFix_wouldFrontAgainstInflatedReceivable() public {
        _setLendFactor0(10_000);

        _placeLentToken0Order(maker, 5000e18, 60);
        _openToken0Loan(15_000e18, 8);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);

        pair.updateState();
        uint256 receivablePreLiquidation = _receivable0();

        pair.liquidate(100);
        uint256 receivablePostLiquidation = _receivable0();

        assertGt(
            receivablePreLiquidation,
            receivablePostLiquidation,
            "the stale loan inflates the receivable an unsettled cancel would front against"
        );
    }

    function test_placeOrder_settlesPendingLiquidationOnEntry() public {
        _setLendFactor0(10_000);

        LoanId loanId = _openToken0Loan(15_000e18, 8);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);

        assertTrue(_loanIsLiquidatable0(loanId), "loan liquidatable before placeOrder (pre-condition)");
        uint256 versionBefore = IUniPoolPair(address(pair)).getTickVersion(loan.tick, true);

        _placeLentToken0Order(maker, 5000e18, _belowSpotTick0());

        assertGt(
            IUniPoolPair(address(pair)).getTickVersion(loan.tick, true),
            versionBefore,
            "placeOrder settled the pending liquidation"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_collectOrder_settlesPendingLiquidationOnEntry() public {
        _setLendFactor0(10_000);

        LoanId loanId = _openToken0Loan(1000e18, 2);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);

        uint256 orderId = _placeLentToken0Order(maker, 150_000e18, _spotTick());
        _buyToken0Out(400_000e18);
        assertGt(pair.ledger1().fillClaimsOwed, 0, "the token0-out swap filled the resting order (pre-condition)");

        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertTrue(_loanIsLiquidatable0(loanId), "loan liquidatable before collectOrder (pre-condition)");
        uint256 versionBefore = IUniPoolPair(address(pair)).getTickVersion(loan.tick, true);

        vm.prank(maker);
        (uint256 collected,) = pair.collectOrder(orderId, address(0));
        assertGt(collected, 0, "collect delivered the filled output");
        assertGt(
            IUniPoolPair(address(pair)).getTickVersion(loan.tick, true),
            versionBefore,
            "collectOrder settled the pending liquidation"
        );
    }

    function test_borrowMultiple_settlesThePendingLiquidationAndAccruesBeforeBooking() public {
        _setLendFactor0(10_000);

        LoanId doomed = _openToken0Loan(15_000e18, 8);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(doomed);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertTrue(_loanIsLiquidatable0(doomed), "loan liquidatable before the open (pre-condition)");
        vm.warp(vm.getBlockTimestamp() + 1 days);

        uint256 versionBefore = IUniPoolPair(address(pair)).getTickVersion(loan.tick, true);
        uint256 freshMultiplier = IUniPoolPair(address(pair)).previewInterestMultiplier0(vm.getBlockTimestamp());
        assertGt(freshMultiplier, IUniPoolPair(address(pair)).getInterestMultiplier0(), "interest is pending");
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liquidationTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0, freshMultiplier, IUniPoolPair(address(pair)).previewYieldAccumulator(true), true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + 200;
        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] =
            LoanParams({ amountOut: 1000e18, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max });
        loans[1] = LoanParams({
            amountOut: 1000e18, liquidationTick: liquidationTick + 1, maxCollateralIn: type(uint128).max
        });

        vm.prank(maker);
        pair.borrowTracked(
            BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: maker, to: maker, callbackData: "" })
        );

        assertGt(
            IUniPoolPair(address(pair)).getTickVersion(loan.tick, true),
            versionBefore,
            "the open settled the pending liquidation"
        );
        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(), freshMultiplier, "the open accrued interest first"
        );
    }

    function test_transferLoan_revertsWhenLoanIsLiquidatable() public {
        _setLendFactor0(10_000);

        LoanId doomed = _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);

        assertTrue(_loanIsLiquidatable0(doomed), "loan liquidatable before transferLoan (pre-condition)");

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.transferLoan(doomed, address(0xF00D));
    }

    function test_executeFor_repayOfALiquidatableLoan_revertsTheBatch() public {
        _setLendFactor0(10_000);

        LoanId doomed = _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);

        assertTrue(_loanIsLiquidatable0(doomed), "loan liquidatable before the batch (pre-condition)");

        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: doomed,
                    amount: 1e18,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            )
        });
        Delegation memory d = Delegation({
            actions: actions,
            executor: address(0),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1),
            reusable: false
        });

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.executeFor(maker, d, "");
    }

    function test_transferLoan_settlesPendingLiquidationOnEntry() public {
        _setLendFactor0(10_000);

        LoanId healthy = _openToken0Loan(10e18, 400);
        LoanId doomed = _openToken0Loan(15_000e18, 8);
        LoanInfo memory doomedLoan = IUniPoolPair(address(pair)).getLoan(doomed);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);

        assertTrue(_loanIsLiquidatable0(doomed), "doomed loan liquidatable before transferLoan (pre-condition)");
        assertFalse(_loanIsLiquidatable0(healthy), "healthy loan not liquidatable (pre-condition)");
        uint256 versionBefore = IUniPoolPair(address(pair)).getTickVersion(doomedLoan.tick, true);

        vm.prank(maker);
        pair.transferLoan(healthy, address(0xF00D));

        assertGt(
            IUniPoolPair(address(pair)).getTickVersion(doomedLoan.tick, true),
            versionBefore,
            "transferLoan settled the pending liquidation"
        );
        assertEq(
            IUniPoolPair(address(pair)).getLoan(healthy).owner,
            address(0xF00D),
            "the healthy loan transferred to the new owner"
        );
    }

    function test_distributeProtocolFees_settlesPendingLiquidationOnEntry() public {
        _setLendFactor0(10_000);

        LoanId loanId = _openToken0Loan(15_000e18, 8);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);

        assertTrue(_loanIsLiquidatable0(loanId), "loan liquidatable before distributeProtocolFees (pre-condition)");
        uint256 versionBefore = IUniPoolPair(address(pair)).getTickVersion(loan.tick, true);

        pair.distributeProtocolFees();

        assertGt(
            IUniPoolPair(address(pair)).getTickVersion(loan.tick, true),
            versionBefore,
            "distributeProtocolFees settled the liquidation"
        );
    }

    function _belowSpotTick0() internal view returns (int24) {
        return _spotTick() - 200;
    }

    function _receivable0() internal view returns (uint256) {
        Ledger memory l = pair.ledger0();
        uint256 aggregateDebt = l.scaledBorrow.fullMulDivUp(l.interestMultiplier, RAY);
        return aggregateDebt.zeroFloorSub(l.totalBorrowed).zeroFloorSub(l.frontedYield);
    }

    function _totalLoans0() internal view returns (uint256 loans0) {
        (loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
    }

    function _grossUnpaid1(Ledger memory l) internal pure returns (uint256) {
        return l.scaledBorrow.fullMulDivUp(l.interestMultiplier, RAY).zeroFloorSub(l.totalBorrowed);
    }

    /// @notice Partial-liquidation solvency proofs: a PARTIAL liquidation (one tick dies, one survives with accrued
    /// unpaid interest) must back the borrowed side's junior slice with SUPPLIER-ONLY surviving interest — the
    /// UP-rounded protocol cut on the survivors' unpaid interest is the protocol fee pot's claim on the SAME future
    /// repay cash ({UniPoolPairClaim._realizedFeeReserve}), so gross backing promises that cash twice and the side
    /// goes insolvent by the cut once the survivor repays.
    /// @dev Doomed loan hugs the buffer (+2), the survivor sits far above (+400); a year of accrual books both
    /// loans' protocol cuts, then a partial token0 crash takes out ONLY the doomed tick.
    function _partialLiquidationWithSurvivor() internal returns (LoanId survivorId_) {
        _openToken1Loan(borrower, 8000e18, 2);
        (survivorId_,) = _openToken1Loan(maker, 1000e18, 400);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        _crashToken0In(400_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);

        (, uint256 loans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans1, 1, "PARTIAL liquidation: exactly the survivor remains (pre-condition)");
    }

    function test_partialLiquidation_juniorSliceExcludesSurvivingProtocolCut() public {
        _partialLiquidationWithSurvivor();

        Ledger memory l = pair.ledger1();
        uint256 surviving = _grossUnpaid1(l);
        uint256 cut = surviving.fullMulDivUp(l.protocolInterestFeePips, PIPS);
        assertGt(cut, TOL, "survivor carries a live protocol cut (pre-condition)");

        uint256 claim = uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY);
        assertLe(
            claim,
            uint256(l.pricingReserve) + surviving - cut + TOL,
            "junior slice backed by the protocol fee pot's surviving cut"
        );
    }

    function test_partialLiquidation_solventAfterSurvivorRepays() public {
        LoanId survivorId = _partialLiquidationWithSurvivor();

        LoanInfo memory survivor = IUniPoolPair(address(pair)).getLoan(survivorId);
        token1.mint(maker, 1_000_000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (bool ok,) = pair.repay(
            RepayParams({
                loanId: survivorId,
                amount: survivor.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(ok, "survivor repaid in full (pre-condition)");
        pair.updateState();

        Ledger memory l = pair.ledger1();
        assertEq(l.totalBorrowed, 0, "no debt left (pre-condition)");
        assertEq(l.frontedYield, 0, "no fronting in this flow (pre-condition)");
        uint256 receivable = _grossUnpaid1(l);
        uint256 realizedFee = IUniPoolPair(address(pair)).getRealizedFeeReserve(false);
        assertGt(realizedFee, TOL, "the survivor's cut realized into the fee claim (pre-condition)");

        uint256 claim = uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY);
        uint256 obligations =
            claim + realizedFee + uint256(l.collateralBalance) + l.orderBalance + l.supplyBalance + l.fillClaimsOwed;
        assertLe(
            obligations,
            token1.balanceOf(address(pair)) + l.totalBorrowed + receivable + TOL,
            "obligations exceed balance + genuine receivables: the surviving cut was promised twice"
        );
    }

    function _lendToken0(uint128 amount) internal {
        token0.mint(lp, amount);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _openToken0LoanTracked(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * WAD) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: maker, to: maker, callbackData: "" });
        token1.mint(maker, 5_000_000e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _supplierInterestFor(LoanId loanId, uint128 repayAmount) internal view returns (uint256 supplier) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 slice = uint256(loan.scaledDebt).fullMulDiv(repayAmount, loan.amount);
        uint256 amountToRepay = Repay._calcAmountToRepay(slice, m0);
        uint256 interestPaid = amountToRepay - repayAmount;
        supplier = interestPaid - interestPaid.fullMulDivUp(pair.ledger0().protocolInterestFeePips, PIPS);
    }

    function _repayToken0Slice(LoanId loanId, uint128 amount) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 slice = uint256(loan.scaledDebt).fullMulDiv(amount, loan.amount);
        uint256 amountToRepay = Repay._calcAmountToRepay(slice, m0);
        token0.mint(maker, amountToRepay + 1e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _grossReceivable0() internal view returns (uint256 receivable) {
        Ledger memory l0 = pair.ledger0();
        receivable = l0.scaledBorrow.fullMulDivUp(l0.interestMultiplier, RAY).zeroFloorSub(l0.totalBorrowed);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_partialRepay_unwindsFrontBySupplierInterestPaid() public {
        _setLendFactor0(10_000);
        _lendToken0(200_000e18);
        LoanId id = _openToken0LoanTracked(15_000e18, 8);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));

        int128 frontBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(frontBefore, 0, "setup: a front must be admitted");

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint128 repayAmount = loan.amount / 20;
        uint256 supplier = _supplierInterestFor(id, repayAmount);
        assertGt(supplier, 0, "setup: the repay must realize supplier interest");
        assertLt(supplier, uint256(uint128(frontBefore)), "setup: partial unwind, not a full one");

        _repayToken0Slice(id, repayAmount);

        assertLt(
            uint256(uint128(frontBefore)) - supplier,
            _grossReceivable0(),
            "setup: the receivable cap must not bind post-repay"
        );
        assertEq(
            int256(IUniPoolPair(address(pair)).getFrontedYield(true)),
            int256(frontBefore) - int256(supplier),
            "front must drop by the supplier interest cash actually paid"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fullRepayOfOneLoan_tbNonZero_unwindsFront() public {
        _setLendFactor0(10_000);
        _lendToken0(200_000e18);
        LoanId idA = _openToken0LoanTracked(800e18, 8);
        LoanId idB = _openToken0LoanTracked(14_200e18, 8);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));

        int128 frontBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(frontBefore, 0, "setup: a front must be admitted");

        LoanInfo memory loanA = IUniPoolPair(address(pair)).getLoan(idA);
        uint256 supplier = _supplierInterestFor(idA, loanA.amount);
        assertGt(supplier, 0, "setup: the close must realize supplier interest");
        assertLt(supplier, uint256(uint128(frontBefore)), "setup: partial unwind, not a full one");

        _repayToken0Slice(idA, loanA.amount);

        assertGt(pair.ledger0().totalBorrowed, 0, "setup: the sibling keeps the side borrowed");
        assertLt(
            uint256(uint128(frontBefore)) - supplier,
            _grossReceivable0(),
            "setup: the receivable cap must not bind post-repay"
        );
        assertEq(
            int256(IUniPoolPair(address(pair)).getFrontedYield(true)),
            int256(frontBefore) - int256(supplier),
            "closing one loan must unwind the front by its supplier interest"
        );
        idB;
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_partialRepay_thenTerminalLiquidation_noStaleFrontWriteDown() public {
        _setLendFactor0(10_000);
        _lendToken0(200_000e18);
        LoanId id = _openToken0LoanTracked(15_000e18, 8);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lp, true);
        vm.prank(lp);
        pair.unlendShares(true, held, address(0));

        int128 frontBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertGt(frontBefore, 0, "setup: a front must be admitted");

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint128 repayAmount = loan.amount / 2;
        uint256 supplier = _supplierInterestFor(id, repayAmount);
        assertGt(
            supplier, uint256(uint128(frontBefore)), "setup: the repay's supplier interest must cover the whole front"
        );

        _repayToken0Slice(id, repayAmount);

        int128 frontAfterRepay = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertEq(
            int256(frontAfterRepay),
            int256(frontBefore) - int256(supplier),
            "the reimbursing interest cash unwinds the front and accrues the excess as the prepaid credit"
        );
        assertLt(frontAfterRepay, 0, "the credit is recorded while debt stays open");

        _buyToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);

        Ledger memory l0 = pair.ledger0();
        assertEq(l0.totalBorrowed, 0, "terminal: the remainder is swept");
        int128 frontTerminal = IUniPoolPair(address(pair)).getFrontedYield(true);
        assertLe(frontTerminal, 0, "terminal: no POSITIVE front survives");
        assertEq(int256(frontTerminal), int256(frontAfterRepay), "terminal: the cash-backed credit survives untouched");
        _assertWedge(l0, "token0 after terminal liquidation");
    }

    /// @notice A liquidated loan is REPORTED by {IUniPoolPairCore.repay}, never reverted.
    /// The outcome must not split on WHEN the tick died: a caller cannot observe whether the liquidation landed
    /// in its own preamble or in an earlier transaction, and the prior-transaction case is the common one (keepers
    /// liquidate in their own txs). The gate therefore baselines on the loan's own `tickVersion` stamp, the same
    /// baseline {UniPoolPairLend} and {UniPoolPairTransferLoan} use.
    function _repayFull(LoanId loanId) internal returns (bool success, uint256 remaining) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        token1.mint(borrower, uint256(loan.amount) * 5);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (success, remaining) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function test_repay_reportsFalse_loanLiquidatedInPrevTx() public {
        (LoanId loanId,) = _openToken1Loan(borrower, 8000e18, 1);

        _crashAndLiquidate();

        (bool success, uint256 remaining) = _repayFull(loanId);

        assertFalse(success, "a loan liquidated in an EARLIER tx is reported, not reverted");
        assertEq(remaining, 0, "a dead loan has no remaining size");
    }

    function test_repay_reportsFalse_loanLiquidatedInSameTx() public {
        (LoanId loanId,) = _openToken1Loan(borrower, 8000e18, 1);

        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();

        (bool success, uint256 remaining) = _repayFull(loanId);

        assertFalse(success, "a loan liquidated by repay's OWN preamble is reported");
        assertEq(remaining, 0, "a dead loan has no remaining size");
    }

    function test_repay_liquidationTimingDoesNotChangeTheOutcome() public {
        (LoanId prevTxLoan,) = _openToken1Loan(borrower, 8000e18, 1);
        uint256 snap = vm.snapshotState();

        _crashAndLiquidate();
        (bool prevTxSuccess, uint256 prevTxRemaining) = _repayFull(prevTxLoan);

        vm.revertToState(snap);

        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        (bool sameTxSuccess, uint256 sameTxRemaining) = _repayFull(prevTxLoan);

        assertEq(prevTxSuccess, sameTxSuccess, "same success flag whenever the tick died");
        assertEq(prevTxRemaining, sameTxRemaining, "same remaining whenever the tick died");
    }
}
