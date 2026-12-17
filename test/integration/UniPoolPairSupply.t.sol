// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderCancelledData,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @title Standalone single-asset lending - supply one token (no order, no loan) to earn the supplier yield + add
/// borrow capacity, withdraw cash-at-exit (principal + earned yield), block-and-retry when borrowed out / yield not yet
/// realized, and share the ONE per-token lend budget with orders + collateral. Supply is token0 (the collateral side
/// under test); its yield is driven by token0 borrowers (a counterparty loan that repays realizes the interest cash).
contract UniPoolPairSupplyTest is UniPoolPairFillFixture {
    address internal lender = address(0x1E4D);

    address internal seed = address(0xBEEF);

    using FixedPointMathLib for uint256;

    address internal entrant = address(0xE17);

    function _setLendFactor0(uint32 factorBps) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, factorBps);
    }

    function _lend0(address who, uint128 amount) internal returns (uint128 shares) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (shares,) = pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function _openToken0LoanFor(address who, uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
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
            BorrowParams({ isToken0: true, loanParams: lpar, owner: who, to: who, callbackData: "" });
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _repayToken0Full(LoanId id, address who) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(who, owed + 1e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _assertBacked(uint128 rawBefore, uint128 sharesBefore, uint128 rawAfter, uint128 sharesAfter)
        internal
        pure
    {
        assertTrue(rawAfter == 0 || sharesAfter > 0, "no share-less principal survives a withdrawal");
        assertLe(
            uint256(rawAfter) * sharesBefore,
            uint256(sharesAfter) * rawBefore,
            "the remainder keeps at least its share backing"
        );
    }

    function _ceilMulDiv(uint256 a, uint256 b, uint256 c) internal pure returns (uint256 q) {
        q = (a * b + c - 1) / c;
    }

    function _accrueSupplySide() internal {
        LoanId id = _openToken0LoanFor(maker, 15_000e18, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayToken0Full(id, maker);
        pair.updateState();
    }

    function test_lend_addsCapacityBooksSharesTracksPosition() public {
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;

        uint128 shares = _lend0(lender, 100_000e18);

        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true) - capBefore,
            90_000e18,
            "supply adds lendBorrowBps (90%) of its amount to borrow capacity"
        );
        assertEq(pair.ledger0().supplyBalance, 100_000e18, "supplyBalance == deposit");
        assertEq(pair.ledger0().totalSupplyShares - sharesBefore, 100_000e18, "shares booked (L == RAY at genesis)");
        assertEq(shares, 100_000e18, "returned shares == deposit at genesis");
        (uint128 raw, uint128 s, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, 100_000e18, "position raw");
        assertEq(s, shares, "position shares");
        assertEq(value, 100_000e18, "position value == principal at genesis");
        assertEq(
            IUniPoolPair(address(pair)).getAvailableSupplyEscrow(true),
            100_000e18,
            "nothing borrowed => fully available"
        );
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lend_earnsYieldWithdrawnAtUnlend() public {
        uint128 shares = _lend0(lender, 100_000e18);
        _accrueSupplySide();

        uint256 L = pair.ledger0().supplyIndex;
        uint256 expected = (uint256(shares) * L) / RAY;
        assertGt(expected, 100_000e18, "supply grew above the deposit (yield accrued)");

        uint256 balBefore = token0.balanceOf(lender);
        vm.prank(lender);
        (uint256 withdrawn,) = pair.unlendShares(true, shares, address(0));

        assertEq(token0.balanceOf(lender) - balBefore, withdrawn, "the withdrawal was paid out");
        assertGt(withdrawn, 100_000e18, "the lender EARNED yield (more than the deposit back)");
        assertApproxEqAbs(withdrawn, expected, 2, "cash-at-exit: principal + earned yield, exact (no LP leak)");
        (uint128 raw,,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, 0, "position cleared on full withdraw");
        assertEq(pair.ledger0().supplyBalance, 0, "supplyBalance released");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_partialProportionalYield() public {
        uint128 shares = _lend0(lender, 100_000e18);
        _accrueSupplySide();

        uint256 L = pair.ledger0().supplyIndex;
        uint128 sharesHalf = uint128((uint256(50_000e18) * shares) / 100_000e18);
        uint256 expectedHalf = (uint256(sharesHalf) * L) / RAY;

        vm.prank(lender);
        (uint256 withdrawn,) = pair.unlendShares(true, sharesHalf, address(0));
        assertApproxEqAbs(withdrawn, expectedHalf, 2, "partial withdraw returns the proportional grown value");

        (uint128 raw, uint128 s,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, 50_000e18, "half the principal remains");
        assertApproxEqAbs(s, shares - sharesHalf, 1, "half the shares remain");
        assertEq(pair.ledger0().supplyBalance, 50_000e18, "supplyBalance halved");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_frontsUnrealizedYieldFromReserve() public {
        uint128 shares = _lend0(lender, 100_000e18);
        // a token0 borrower accrues the index but does NOT repay: the earned yield is not yet cash in the pool.
        _openToken0LoanFor(maker, 15_000e18, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertGt(pair.ledger0().supplyIndex, RAY, "index accrued (unrealized yield exists)");

        // the LP reserve FRONTS the unrealized yield: the lender exits with grown value NOW (no more block-and-retry).
        uint256 balBefore = token0.balanceOf(lender);
        vm.prank(lender);
        (uint256 withdrawn,) = pair.unlendShares(true, shares, address(0));

        assertGt(withdrawn, 100_000e18, "paid grown value (principal + fronted yield)");
        assertEq(token0.balanceOf(lender) - balBefore, withdrawn, "received the grown value in cash");
        (uint128 raw,,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, 0, "position fully withdrawn");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_front_unwindsOnCounterpartyRepay() public {
        uint128 shares = _lend0(lender, 100_000e18);
        LoanId id = _openToken0LoanFor(maker, 15_000e18, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        // unlend fronts the unrealized yield from the reserve — the front is recorded on the borrowed side.
        vm.prank(lender);
        pair.unlendShares(true, shares, address(0));
        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "front recorded on unlend of unrealized yield");

        // the borrower repays in full: the interest cash physically arrives, unwinding the front back to zero.
        _repayToken0Full(id, maker);
        pair.updateState();
        assertLe(
            IUniPoolPair(address(pair)).getFrontedYield(true),
            0,
            "the counterparty repay unwinds the front; the excess supplier cash accrues as the prepaid credit"
        );
    }

    function test_lend_fcfsBudgetSharedWithCollateral() public {
        _setLendFactor0(5); // budget = 5 * pricingReserve0(2_000_000e18) / BPS == 1000e18
        _lend0(lender, 1000e18); // fills the whole shared budget
        assertEq(pair.ledger0().supplyBalance, 1000e18, "supply occupies the full budget");

        // a lent-collateral opt-in now can't be admitted - the budget is shared and exhausted. The borrow itself
        // still goes through: it admits PURE CUSTODY and consumes no budget.
        BorrowParams memory bp = _token1BorrowParams(borrower, 5000e18, 6);
        token0.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (LoanId id,) = pair.borrowTracked(bp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.lendCollateral(id);
        vm.stopPrank();
        assertEq(pair.ledger0().supplyBalance, 1000e18, "the supply side kept the whole budget");
    }

    function test_lend_revertsWhenBudgetExhausted() public {
        _setLendFactor0(5); // budget == 1000e18
        _lend0(lender, 1000e18);
        token0.mint(lender, 1e18);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.lendAssets(true, 1e18, address(0));
        vm.stopPrank();
    }

    function test_lend_succeedsWhenBorrowPaused() public {
        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_BORROW_GROUP, true);
        uint128 shares = _lend0(lender, 1000e18);
        assertEq(shares, 1000e18, "lend books shares while borrow paused (lending has its own pause bit)");
        assertEq(pair.ledger0().supplyBalance, 1000e18, "supplyBalance grows during wind-down");
        (uint128 raw, uint128 s,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, 1000e18, "position raw");
        assertEq(s, shares, "position shares");
        _assertWedgeBoth();
    }

    function test_unlend_allowedWhenBorrowPaused() public {
        uint128 shares = _lend0(lender, 1000e18);
        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_BORROW_GROUP, true);
        vm.prank(lender);
        (uint256 withdrawn,) = pair.unlendShares(true, shares, address(0));
        assertEq(withdrawn, 1000e18, "unlend is never gated on the borrow pause");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendShares_theMinimalOneShareExitDebitsThatSharesWholePrincipal() public {
        _lend0(lp, 100_000e18);
        _accrueSupplySide();
        assertGt(pair.ledger0().supplyIndex, RAY, "index accrued so a post-accrual deposit books shares < raw");

        _lend0(lender, 100_000e18);
        (uint128 rawBefore, uint128 sharesBefore,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertLt(sharesBefore, rawBefore, "post-accrual deposit: shares strictly below raw (floor could nibble to 0)");
        assertGt(
            _ceilMulDiv(1, rawBefore, sharesBefore), 1, "one share carries strictly more than one wei of principal"
        );

        uint256 totalSharesBefore = pair.ledger0().totalSupplyShares;
        uint256 supplyBalanceBefore = pair.ledger0().supplyBalance;

        vm.prank(lender);
        pair.unlendShares(true, 1, address(0));

        (uint128 rawAfter, uint128 sharesAfter,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        uint256 burned = uint256(sharesBefore) - sharesAfter;
        uint256 debited = uint256(rawBefore) - rawAfter;
        assertEq(burned, 1, "the minimal exit burns EXACTLY the one share it named");
        assertGt(debited, 1, "and it takes that whole share's principal, far above the one-wei atom");
        assertEq(
            debited, _ceilMulDiv(burned, rawBefore, sharesBefore), "raw debited by the burned shares' principal, UP"
        );
        assertEq(
            totalSharesBefore - pair.ledger0().totalSupplyShares, burned, "totalSupplyShares tracks the burn exactly"
        );
        assertEq(
            supplyBalanceBefore - pair.ledger0().supplyBalance, debited, "supplyBalance debited by raw, in lockstep"
        );
        _assertBacked(rawBefore, sharesBefore, rawAfter, sharesAfter);
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendShares_aOneWeiShortPrincipalMapsToEveryShareAndTakesTheWholePrincipal() public {
        _lend0(lp, 100_000e18);
        _accrueSupplySide();
        _lend0(lender, 100_000e18);

        (uint128 raw, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertLt(shares, raw, "post-accrual deposit books shares below raw");
        assertEq(_ceilMulDiv(raw - 1, shares, raw), shares, "a one-wei-short request already burns EVERY share");
        uint256 supplyBalanceBefore = pair.ledger0().supplyBalance;

        vm.prank(lender);
        pair.unlendShares(true, uint128(_ceilMulDiv(raw - 1, shares, raw)), address(0));

        (uint128 rawAfter, uint128 sharesAfter, uint256 valueAfter) =
            IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(sharesAfter, 0, "every share was burned");
        assertEq(rawAfter, 0, "the principal left with the shares");
        assertEq(valueAfter, 0, "nothing redeemable remains");
        assertEq(supplyBalanceBefore - pair.ledger0().supplyBalance, raw, "supplyBalance released the WHOLE principal");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendAssets_roundsTheShareBurnUpAgainstTheWithdrawer() public {
        _lend0(lp, 100_000e18);
        _accrueSupplySide();
        _lend0(lender, 100_000e18);

        (uint128 raw, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        uint128 assets = 33_333e18;

        uint256 balBefore = token0.balanceOf(lender);
        vm.prank(lender);
        (uint128 burnedReported, uint128 debitedReported) = pair.unlendAssets(true, assets, address(0));

        (uint128 rawAfter, uint128 sharesAfter,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        uint256 burned = uint256(shares) - sharesAfter;
        uint256 debited = uint256(raw) - rawAfter;
        {
            uint256 L = pair.ledger0().supplyIndex;
            uint256 coveringFloor = (uint256(assets) * RAY) / L;
            uint256 coveringCeil = coveringFloor + ((uint256(assets) * RAY) % L == 0 ? 0 : 1);
            assertEq(burned, coveringCeil, "share burn rounds UP: pool retires at least what the payout is worth");
            assertGe(burned, coveringFloor, "burn never below the covering floor (not in the withdrawer's favour)");
            assertLe(sharesAfter, uint256(shares) - coveringFloor, "withdrawer keeps no more than the uncovered shares");
            assertLe(uint256(assets), (burned * L) / RAY, "the sub-share overshoot is forfeited, never paid out");
        }
        assertEq(uint256(burnedReported), burned, "the reported burn is the position delta");
        assertEq(uint256(debitedReported), debited, "the reported debit is the position delta");
        assertEq(debited, _ceilMulDiv(burned, raw, shares), "raw debited by the burned shares' principal, UP");
        _assertBacked(raw, shares, rawAfter, sharesAfter);
        assertEq(token0.balanceOf(lender) - balBefore, uint256(assets), "the caller received EXACTLY what it named");
        _assertWedgeBoth();
    }

    function _fund(address who, uint128 amount) internal {
        token0.mint(who, amount);
        vm.prank(who);
        token0.approve(address(pair), type(uint256).max);
    }

    function _lendFunded0(address who, uint128 amount) internal returns (uint128 shares_) {
        _fund(who, amount);
        vm.prank(who);
        (shares_,) = pair.lendAssets(true, amount, address(0));
    }

    function test_lendSubShareDustReverts() public {
        _lendFunded0(seed, 100_000e18);
        pair.forceSupplyIndex(true, 1_000_000 * RAY);

        _fund(lender, 1e5);
        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.lendAssets(true, 1e5, address(0));

        (uint128 raw, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, 0, "no phantom raw booked");
        assertEq(shares, 0, "no phantom position");
    }

    function test_lendMintingAtLeastOneShareStillWorks() public {
        _lendFunded0(seed, 100_000e18);
        pair.forceSupplyIndex(true, 1_000_000 * RAY);

        uint128 amount = 5_000_000;
        uint128 minted = _lendFunded0(lender, amount);
        assertGt(minted, 0, "a deposit that mints >= 1 share is admitted");
        (uint128 raw, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, amount, "raw booked");
        assertEq(shares, minted, "shares booked");
    }

    function test_lendOneWeiAtGenesisMintsOneShare() public {
        uint128 minted = _lendFunded0(lender, 1);
        assertEq(minted, 1, "at L == RAY one wei mints exactly one share (guard is a no-op)");
    }

    function test_lendedDustIsWithdrawableWhenAdmitted() public {
        _lendFunded0(seed, 100_000e18);
        pair.forceSupplyIndex(true, 1_000_000 * RAY);
        uint128 amount = 5_000_000;
        uint128 minted = _lendFunded0(lender, amount);

        vm.prank(lender);
        (uint256 out,) = pair.unlendShares(true, minted, address(0));
        assertGt(out, 0, "an admitted deposit is always withdrawable (grown value)");
    }

    function test_normalLentCollateralBorrowUnaffectedByGuard() public {
        uint256 sharesBefore = pair.ledger0().totalSupplyShares;
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, true);
        assertTrue(IUniPoolPair(address(pair)).getLoan(id).isLent, "lent collateral admitted");
        assertGt(collateral, 0, "collateral posted");
        assertEq(pair.ledger0().lentCollatTotal, collateral, "lent collateral booked");
        assertEq(
            pair.ledger0().totalSupplyShares - sharesBefore, collateral, "backing shares minted (L == RAY at genesis)"
        );
    }

    function test_previewYieldAccumulator_matchesTheIndexTheNextStateUpdateCommits() public {
        _armToken1Debt();
        (, uint256 committed) = IUniPoolPair(address(pair)).getLastYieldAccumulator();
        assertEq(committed, RAY, "no accrual committed yet");

        vm.warp(vm.getBlockTimestamp() + 365 days);
        uint256 previewed = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        pair.updateState();
        (, uint256 grown) = IUniPoolPair(address(pair)).getLastYieldAccumulator();
        assertGt(grown, committed, "the pending accrual grows the index");
        assertEq(previewed, grown, "the preview is the index the state update commits");
    }

    function test_previewYieldAccumulator_valuesSharesLikeGetSupplyPosition() public {
        _lendToken1(1000e18);
        _armToken1Debt();
        vm.warp(vm.getBlockTimestamp() + 365 days);

        uint256 previewed = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        (, uint128 shares, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(lender, false);
        assertGt(value, uint256(shares), "the position value carries the pending accrual");
        assertEq(uint256(shares) * previewed / RAY, value, "shares valued at the preview equal the position value");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendShares_sameBlockPaysTheValueThePreviewAnnounces() public {
        uint128 shares = _lendToken1(1000e18);
        _armToken1Debt();
        vm.warp(vm.getBlockTimestamp() + 365 days);

        uint256 announced = uint256(shares) * IUniPoolPair(address(pair)).previewYieldAccumulator(true) / RAY;
        vm.prank(lender);
        (uint256 withdrawn,) = pair.unlendShares(false, shares, address(0));
        assertGt(withdrawn, 1000e18, "the exit pays the accrued yield");
        assertEq(withdrawn, announced, "the exit pays what the preview announced");
    }

    function _lendToken1(uint128 assets) internal returns (uint128 shares_) {
        token1.mint(lender, assets);
        vm.startPrank(lender);
        token1.approve(address(pair), type(uint256).max);
        (shares_,) = pair.lendAssets(false, assets, address(0));
        vm.stopPrank();
    }

    function _armToken1Debt() internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 10_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
        token0.mint(maker, 1e30);
        _openToken1Loan(maker, 1000e18, 800);
    }

    function _seasonToken1Wedge(uint256 elapsed) internal {
        uint256 remaining = 600_000e18;
        for (int16 offset = 40; remaining > 0; ++offset) {
            int24 tick = _token1BorrowParams(borrower, 1, offset).loanParams.liquidationTick;
            (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(tick, false);
            uint256 amount = FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), remaining);
            if (amount < 1e18) continue;
            _openToken1Loan(borrower, uint128(amount), offset);
            remaining -= amount;
        }
        vm.warp(vm.getBlockTimestamp() + elapsed);
        pair.updateState();
    }

    function _front1() internal view returns (int256 front_) {
        front_ = IUniPoolPair(address(pair)).getFrontedYield(false);
    }

    function _proportional1(uint128 amount0) internal view returns (uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).getMintBasis();
        amount1_ = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
    }

    function _mintAs(address who, uint128 amount0) internal returns (uint256 lpAmount_) {
        uint128 amount1 = _proportional1(amount0);
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        lpAmount_ = pair.mint(amount0, amount1, who, "");
        vm.stopPrank();
    }

    function _roundTrip(uint128 amount0) internal {
        uint256 lpAmount = _mintAs(entrant, amount0);
        vm.prank(entrant);
        pair.burn(lpAmount, entrant);
    }

    function test_mint_booksWedgeShareAsCredit() public {
        _seasonToken1Wedge(180 days);
        pair.updateState();
        (, uint256 reserveBefore) = IUniPoolPair(address(pair)).getReserves();
        int256 frontBefore = _front1();
        uint128 amount1 = _proportional1(1_000_000e18);

        _mintAs(entrant, 1_000_000e18);

        (, uint256 reserveAfter) = IUniPoolPair(address(pair)).getReserves();
        uint256 wedgeShare = amount1 - (reserveAfter - reserveBefore);
        assertGt(wedgeShare, 0);
        assertEq(_front1(), frontBefore - int256(wedgeShare));
    }

    function test_mint_emitsFrontingUnwoundForTheWedgeShare() public {
        _seasonToken1Wedge(180 days);
        pair.updateState();
        (, uint256 reserveBefore) = IUniPoolPair(address(pair)).getReserves();
        int256 frontBefore = _front1();
        uint128 amount1 = _proportional1(1_000_000e18);

        vm.recordLogs();
        _mintAs(entrant, 1_000_000e18);

        (, uint256 reserveAfter) = IUniPoolPair(address(pair)).getReserves();
        uint256 wedgeShare = amount1 - (reserveAfter - reserveBefore);
        bytes32 topic = IUniPoolPairCore.FrontingUnwound.selector;
        uint256 found;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != topic) continue;
            (bool isToken0, uint128 unwound, int128 frontedYieldAfter, bool isLoss) =
                abi.decode(logs[i].data, (bool, uint128, int128, bool));
            if (isToken0) continue;
            ++found;
            assertEq(unwound, wedgeShare);
            assertEq(frontedYieldAfter, frontBefore - int256(wedgeShare));
            assertFalse(isLoss);
        }
        assertEq(found, 1);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_mintBurnRoundTrip_neverRaisesFrontedYield() public {
        _seasonToken1Wedge(180 days);
        int256 frontBefore = _front1();

        _roundTrip(1_000_000e18);
        _roundTrip(1_000_000e18);

        assertLe(_front1(), frontBefore);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_mintBurnRoundTrip_leavesBorrowRateAndHeadroomUnchanged() public {
        _seasonToken1Wedge(180 days);
        pair.updateState();
        uint256 rateBefore = IUniPoolPair(address(pair)).calcVariableInterestRate1();
        uint256 freeBefore = IUniPoolPair(address(pair)).getFreeReserve(false);

        _roundTrip(1_000_000e18);
        _roundTrip(1_000_000e18);

        assertLe(IUniPoolPair(address(pair)).calcVariableInterestRate1(), rateBefore);
        assertGe(IUniPoolPair(address(pair)).getFreeReserve(false), freeBefore);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_mint_reimbursesAnOutstandingFront() public {
        _seasonToken1Wedge(180 days);
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        pair.burn(lpBalance / 4, lp);
        int256 frontBefore = _front1();
        assertGt(frontBefore, 0);
        (, uint256 reserveBefore) = IUniPoolPair(address(pair)).getReserves();
        uint256 freeBefore = IUniPoolPair(address(pair)).getFreeReserve(false);
        uint128 amount1 = _proportional1(100_000e18);

        _mintAs(entrant, 100_000e18);

        (, uint256 reserveAfter) = IUniPoolPair(address(pair)).getReserves();
        uint256 wedgeShare = amount1 - (reserveAfter - reserveBefore);
        assertLt(int256(wedgeShare), frontBefore);
        assertEq(_front1(), frontBefore - int256(wedgeShare));
        assertEq(IUniPoolPair(address(pair)).getFreeReserve(false), freeBefore + amount1);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_mintBurnRoundTrip_neverRaisesFrontedYield(uint128 amount0, uint32 elapsed, uint8 rounds) public {
        amount0 = uint128(bound(amount0, 1e18, 4_000_000e18));
        elapsed = uint32(bound(elapsed, 1 days, 365 days));
        rounds = uint8(bound(rounds, 1, 4));
        _seasonToken1Wedge(elapsed);
        int256 frontBefore = _front1();

        for (uint256 i; i < rounds; ++i) {
            _roundTrip(amount0);
        }

        assertLe(_front1(), frontBefore);
    }

    function _placeToken0Order(address who, uint128 amount, int24 tick, bool wantsLent) internal returns (uint256 id) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(true, tick, amount, wantsLent, address(0));
        vm.stopPrank();
    }

    function test_sharedBudget_orderThenCollateralContendFCFS() public {
        _setLendFactor0(500);
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);

        _placeToken0Order(maker, 90_000e18, _spotTick() - 2, true);
        assertEq(pair.ledger0().lentOrderTotal, 90_000e18);
        assertEq(IUniPoolPair(address(pair)).getSideCap(true) - capBefore, 81_000e18);

        uint256 capAfterOrder = IUniPoolPair(address(pair)).getSideCap(true);
        BorrowParams memory bp = _token1BorrowParams(borrower, 5000e18, 6);
        token0.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        // the BORROW is never contended — it admits pure custody and touches no budget. The FCFS loser is the
        // separate opt-in, and it loses LOUDLY (all-or-nothing) rather than downgrading the loan silently.
        (LoanId lateId,) = pair.borrowTracked(bp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.lendCollateral(lateId);
        vm.stopPrank();
        assertFalse(IUniPoolPair(address(pair)).getLoan(lateId).isLent, "the loan stayed pure custody");
        assertEq(pair.ledger0().lentCollatTotal, 0);
        // `_sideCap` reads pricingReserve + the LENT totals only, so the custody-only loan moved it not at all
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), capAfterOrder);

        (LoanId id2, uint128 collateral2) = _openToken1Loan(taker, 2000e18, 6, true);
        assertLt(collateral2, 10_000e18);
        assertTrue(IUniPoolPair(address(pair)).getLoan(id2).isLent);
        assertEq(pair.ledger0().lentCollatTotal, collateral2);
    }

    function test_budgetFloat_burnShrinksReserveBelowLent_allOpsLiveWedgeHolds() public {
        uint256 oid = _placeToken0Order(maker, 200_000e18, _spotTick() - 2, true);
        assertEq(pair.ledger0().lentOrderTotal, 200_000e18);

        uint256 lpBurn = lpOf(address(pair)).balanceOf(lp) / 4;
        vm.startPrank(lp);
        pair.burn(lpBurn, lp);
        vm.stopPrank();

        assertEq(pair.ledger0().lentOrderTotal, 200_000e18);
        pair.updateState();
        _assertWedgeBoth();

        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(oid, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - balBefore, 200_000e18);
        assertEq(pair.ledger0().lentOrderTotal, 0);
        _assertWedgeBoth();
    }

    function _maxToken0Rates() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 1,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _openToken0Loan(uint128 amount) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 baseTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        token1.mint(borrower, 500_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount,
                    liquidationTick: baseTick + IUniPoolPair(address(pair)).getTickBuffer() + 3,
                    maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _placeLentOrder() internal returns (uint256 orderId_) {
        (uint128 minTokenAmount0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        token0.mint(maker, minTokenAmount0);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (orderId_,) = pair.placeOrderTracked(true, _spotTick() - 5, minTokenAmount0, true, address(0));
        vm.stopPrank();
    }

    function _seasonTheSupplyIndex() internal {
        _maxToken0Rates();
        _openToken0Loan(50_000e18);
        for (uint256 i; i < 60; ++i) {
            vm.warp(vm.getBlockTimestamp() + 100 days);
            pair.updateState();
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_paysALentOrderGrownPastUint128() public {
        uint256 orderId = _placeLentOrder();
        _seasonTheSupplyIndex();

        uint256 grown = uint256(pair.ledger0().lentOrderTotal) * pair.ledger0().supplyIndex / RAY;
        assertGt(grown, type(uint128).max, "the resting lent claim outgrew the uint128 payout domain");
        token0.mint(address(pair), grown * 2);

        uint256 balanceBefore = token0.balanceOf(maker);
        vm.recordLogs();
        vm.prank(maker);
        uint256 paid = pair.cancelOrder(orderId, 0, false, address(0));

        assertGt(paid, type(uint128).max, "the cancel pays the whole grown value");
        assertEq(token0.balanceOf(maker) - balanceBefore, paid, "the maker receives exactly what the cancel reports");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 principalReturned;
        uint256 yieldPaid;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == IUniPoolPairCore.OrderCancelled.selector) {
                OrderCancelledData memory c = abi.decode(logs[i].data, (OrderCancelledData));
                principalReturned = c.principalReturned;
                yieldPaid = c.yieldPaid;
            }
        }
        assertGt(yieldPaid, type(uint128).max, "the yield leg is reported in its grown domain");
        assertEq(principalReturned + yieldPaid, paid, "the event reconstructs the physical payout");
    }
}
