// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import {
    BorrowParams,
    FeeParams,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_X, MIN_RAMP_TIME, MIN_X, MIN_X_RATIO } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans, OwnedLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { amountOutMargin } from "../utils/QuoterMargin.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidationCascadeTest is UniPoolPairAvailabilityFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant CHUNK = 30e18;
    uint256 internal constant LOAN_COUNT = 10;
    uint256 internal constant TARGET_RATIO_WAD = 1.8e14;
    uint128 internal constant BUDGET_CHUNK = 4.6875e18;
    uint256 internal constant BUDGET_LOAN_COUNT = 64;
    uint128 internal constant SMALL_CHUNK = 1e18;
    uint256 internal constant SMALL_LOAN_COUNT = 5;
    uint256 internal constant NEAR_EMPTY_RESERVE0 = 12e18;

    address internal borrower1 = address(0xB1B1);

    function _park() internal returns (LiquidationResult memory res_) {
        _scenarioSetup();
        vm.warp(vm.getBlockTimestamp() + 730 days);
        res_ = pair.liquidate(type(uint256).max);
    }

    function _tryRepayLoan(LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        if (loan.owner == address(0)) return;
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(loan.owner, amountToRepay + 1e18);
        vm.startPrank(loan.owner);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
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

    function _lastLiveLoan() internal view returns (LoanId id_) {
        for (uint256 j = loans.length; j > 0; --j) {
            if (IUniPoolPair(address(pair)).getIsLoanActive(loans[j - 1])) {
                return loans[j - 1];
            }
        }
        revert("no live loan");
    }

    function test_liquidate_spillDefaultParksInsteadOfBookingShortfall() public {
        LiquidationResult memory res = _park();
        assertTrue(res.parked0);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0, 0);
        assertGt(pair.ledger0().pricingReserve, 0);
    }

    function test_liquidate_reparkedPassKeepsBookingNothing() public {
        _park();
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0);
    }

    function test_mint_revertsWhileParked() public {
        _park();
        token0.mint(owner, 100e18);
        token1.mint(owner, 100e18);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.mint(100e18, 50e18, owner, "");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_revertsWhileParked() public {
        _park();
        uint256 bal = lpOf(address(pair)).balanceOf(lp);
        assertGt(bal, 0);
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.burn(bal / 10, lp);
    }

    function test_borrow_revertsWhileParked() public {
        _park();
        LoanParams memory lpar = LoanParams({ amountOut: 1e18, liquidationTick: 0, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.borrow(bp);
    }

    function test_lend_revertsWhileParked() public {
        _park();
        token0.mint(owner, 10e18);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.lendAssets(true, 10e18, address(0));
    }

    function test_lendCollateral_revertsWhileParked() public {
        _park();
        LoanId id = _lastLiveLoan();
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.lendCollateral(id);
    }

    function test_unlendCollateral_notFencedWhileParked() public {
        _park();
        LoanId id = _lastLiveLoan();
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralLendUnchanged.selector);
        pair.unlendCollateral(id);
    }

    function test_placeOrder_lentRevertsWhileParked() public {
        _park();
        int24 tick = _spotTick() - 200;
        token0.mint(maker, 100e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.placeOrderTracked(true, tick, 100e18, true, address(0));
        vm.stopPrank();
    }

    function test_getAvailableLentOrder_whileParkedQuotesTheRestingTickAndZeroesTheCrossedOne() public {
        _park();
        uint256 snap = vm.snapshotState();
        pair.distributeProtocolFees();
        int24 crossedTick = IUniPoolPair(address(pair)).calcTickAtPrice(pair.spotWad(), RAY, RAY, false);
        vm.revertToState(snap);
        int24 restingTick = crossedTick + 1;

        token1.mint(maker, 3e18);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeOrderTracked(false, crossedTick, 1e18, false, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.placeOrderTracked(false, crossedTick, 1e18, true, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.placeOrderTracked(false, restingTick, 1e18, true, address(0));
        vm.stopPrank();

        (uint256 crossedOnTick, uint256 crossedInRange) =
            IUniPoolPair(address(pair)).getAvailableLentOrder(crossedTick, false);
        (uint256 restingOnTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(restingTick, false);
        assertEq(crossedOnTick, 0, "the tick leg quotes capacity on a tick placeOrder refuses as crossed");
        assertGt(crossedInRange, 0, "the range leg stopped pricing the containing range of a crossed tick");
        assertGt(restingOnTick, 0, "the unmodelled parked fence now zeroes the resting tick too");

        vm.prank(maker);
        (uint256 id,) = pair.placeOrderTracked(false, restingTick, 1e18, false, address(0));
        assertGt(id, 0, "the resting tick refuses a non-lent wall at the same spot");
        _assertWedgeBoth();
        _assertIdentity0();
    }

    function test_placeOrder_nonLentStaysOpenWhileParked() public {
        _park();
        int24 tick = _spotTick() - 200;
        token0.mint(maker, 100e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 id,) = pair.placeOrderTracked(true, tick, 100e18, false, address(0));
        vm.stopPrank();
        assertGt(id, 0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_fenceHoldsThroughAnyQuietWindowWhileBacklogPersists() public {
        _park();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint256 bal = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.burn(bal / 10, lp);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_fenceLiftsImmediatelyOnceBacklogRepaid() public {
        _park();
        _repayAll();
        uint256 bal = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        (uint128 a0, uint128 a1) = pair.burn(bal / 10, lp);
        assertGt(uint256(a0) + a1, 0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_depletedSideHasNoHeadroomWhileParked() public {
        _scenarioSetup();
        token0.mint(owner, 10e18);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 10e18, address(0));
        vm.warp(vm.getBlockTimestamp() + 730 days);
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0);
        (uint128 raw, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(owner, true);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.unlendShares(true, uint128((uint256(1e18) * held + raw - 1) / raw), address(0));
    }

    function test_liquidate_reserveInflowSettlesParkedBacklogWithoutShortfall() public {
        LiquidationResult memory res = _park();
        assertTrue(res.parked0);
        uint256 settled;
        for (uint256 j; j < loans.length && res.parked0; ++j) {
            _tryRepayLoan(loans[j]);
            res = pair.liquidate(type(uint256).max);
            settled += res.liquidatedTicks0;
        }
        while (res.liquidatedTicks0 + res.liquidatedTicks1 > 0) {
            res = pair.liquidate(type(uint256).max);
            settled += res.liquidatedTicks0;
        }
        assertGt(settled, 0);
        assertFalse(res.parked0);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
    }

    function _priceable(uint256 r0, uint256 r1) internal view returns (bool) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 precision0, uint64 precision1) =
            IUniPoolPair(address(pair)).getCurveParams();
        uint256 value0 = r0 * precision0;
        uint256 value1 = (r1 * precision1).fullMulDiv(priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return false;
        (, bool ok) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
        return ok;
    }

    function _committedPriceable() internal view returns (bool) {
        return _priceable(pair.ledger0().pricingReserve, pair.ledger1().pricingReserve);
    }

    function _value1() internal view returns (uint256) {
        (,, uint256 priceScale,,,) = IUniPoolPair(address(pair)).getCurveParams();
        return uint256(pair.ledger1().pricingReserve).fullMulDiv(priceScale, WAD);
    }

    function _postWalkRatioWad() internal view returns (uint256) {
        Ledger memory l0 = pair.ledger0();
        return (uint256(l0.pricingReserve) - l0.totalBorrowed).fullMulDiv(WAD, _value1());
    }

    function _trySwapToken1In(uint128 amountIn) internal returns (bool ok_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _swapToken1InExpectParked(uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _drainToken0ToRatio(uint256 targetWad) internal {
        uint128 lo;
        uint128 hi = 1_000_000e18;
        for (uint256 i; i < 64; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _trySwapToken1In(mid);
            uint256 ratio = ok ? _postWalkRatioWad() : 0;
            vm.revertToState(snap);
            if (ok && ratio >= targetWad) lo = mid;
            else hi = mid;
        }
        assertTrue(_trySwapToken1In(lo));
        uint256 landed = _postWalkRatioWad();
        assertGe(landed, targetWad);
        assertLe(landed, targetWad * 102 / 100);
    }

    function _openLoans(uint256 count, uint128 chunk) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < count; ++j) {
            _tryBorrowToken0(chunk, int16(int256(6 + j)));
        }
        assertEq(loans.length, count);
        assertEq(pair.ledger0().totalBorrowed, uint256(chunk) * count);
    }

    function _seedBacklog(uint256 count, uint128 chunk, uint256 targetRatioWad) internal {
        _openLoans(count, chunk);
        _drainToken0ToRatio(targetRatioWad);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        pair.updateState();
        assertTrue(_committedPriceable());
    }

    function _seedDomainCrossingBacklog() internal {
        _seedDomainCrossingBacklog(LOAN_COUNT, CHUNK);
    }

    function _seedDomainCrossingBacklog(uint256 count, uint128 chunk) internal {
        _seedBacklog(count, chunk, TARGET_RATIO_WAD);
        Ledger memory l0 = pair.ledger0();
        uint256 residual = uint256(l0.pricingReserve) - l0.totalBorrowed;
        assertGe(residual.fullMulDiv(WAD, _value1()), MIN_X_RATIO);
        assertFalse(_priceable(residual, pair.ledger1().pricingReserve));
    }

    function _repayLoan(uint256 j) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[j]);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loans[j],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _prepareMint() internal returns (uint128 amount0_, uint128 amount1_) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        amount0_ = 1e18;
        amount1_ = uint128(r1.fullMulDivUp(amount0_, r0));
        token0.mint(owner, amount0_);
        token1.mint(owner, amount1_);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function _drainToken0ToReserve(uint256 targetReserve0) internal {
        uint128 lo;
        uint128 hi = 1_000_000e18;
        for (uint256 i; i < 64; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _trySwapToken1In(mid);
            uint256 reserve0 = ok ? pair.ledger0().pricingReserve : 0;
            vm.revertToState(snap);
            if (ok && reserve0 >= targetReserve0) lo = mid;
            else hi = mid;
        }
        assertTrue(_trySwapToken1In(lo));
        uint256 landed = pair.ledger0().pricingReserve;
        assertGe(landed, targetReserve0);
        assertLe(landed, targetReserve0 * 101 / 100);
    }

    function _seedNearEmptyReserve0() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < SMALL_LOAN_COUNT; ++j) {
            _tryBorrowToken0(SMALL_CHUNK, int16(int256(6 + j)));
        }
        assertEq(loans.length, SMALL_LOAN_COUNT);
        _drainToken0ToReserve(NEAR_EMPTY_RESERVE0);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        pair.updateState();
        assertTrue(_committedPriceable());
        Ledger memory l0 = pair.ledger0();
        uint256 residual = uint256(l0.pricingReserve) - l0.totalBorrowed;
        assertGe(residual.fullMulDiv(WAD, _value1()), MIN_X_RATIO);
        assertFalse(_priceable(residual, pair.ledger1().pricingReserve));
    }

    function _borrowToken0(uint128 amount) internal {
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: 0, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        vm.prank(borrower);
        pair.borrowTracked(bp);
    }

    function _swapToken0In(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _seedProfitableParkedBacklog() internal {
        _swap(200e18, true);
        _swap(200e18, false);
        _seedDomainCrossingBacklog();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
    }

    function _priceScale() internal view returns (uint256 priceScale_) {
        (,, priceScale_,,,) = IUniPoolPair(address(pair)).getCurveParams();
    }

    function _virtualPrice() internal view returns (uint256 virtualPrice_) {
        (,,,, virtualPrice_) = IUniPoolPair(address(pair)).getOracleState();
    }

    function _repegCommitted() internal view returns (bool committed_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IUniPoolPairCore.RepegCommitted.selector) committed_ = true;
        }
    }

    function test_previewReserves_reportsTheParkedWalk() public {
        _seedDomainCrossingBacklog();

        (uint256 r0Proj, uint256 r1Proj) = IUniPoolPair(address(pair)).previewReserves();

        assertEq(r0Proj, pair.ledger0().pricingReserve);
        assertEq(r1Proj, pair.ledger1().pricingReserve);
    }

    function test_liquidate_noLoansRunsNoPlanAndNoWalk() public {
        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertEq(res.liquidatedTicks0 + res.liquidatedTicks1, 0);
        assertFalse(res.parked0);
        assertFalse(res.parked1);
    }

    function test_liquidate_idleBacklogSettlesNothingAndQuotesStayExact() public {
        _openLoans(LOAN_COUNT, CHUNK);

        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertEq(res.liquidatedTicks0, 0);
        assertFalse(res.parked0);
        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, 1e18);
        uint256 before1 = token1.balanceOf(taker);
        _swapToken0In(1e18);
        assertEq(token1.balanceOf(taker) - before1, quoted);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT);
    }

    function test_liquidate_settlesTheWholeBacklogWhenTheProjectionStaysPriceable() public {
        _seedBacklog(LOAN_COUNT, CHUNK, 1e15);
        (uint256 r0Proj, uint256 r1Proj) = IUniPoolPair(address(pair)).previewReserves();

        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertEq(res.liquidatedTicks0, LOAN_COUNT);
        assertFalse(res.parked0);
        assertEq(pair.ledger0().pricingReserve, r0Proj);
        assertEq(pair.ledger1().pricingReserve, r1Proj);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
        assertTrue(_committedPriceable());
    }

    function test_liquidate_softFloorParksTheDeepestTickAndThePlanAdmitsThePriceablePrefix() public {
        _seedBacklog(LOAN_COUNT, CHUNK, 5e13);
        Ledger memory l0 = pair.ledger0();
        assertLt((uint256(l0.pricingReserve) - l0.totalBorrowed).fullMulDiv(WAD, _value1()), MIN_X_RATIO);
        (uint256 r0Proj,) = IUniPoolPair(address(pair)).previewReserves();

        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertGt(res.liquidatedTicks0, 0);
        assertLt(res.liquidatedTicks0, LOAN_COUNT);
        assertTrue(res.parked0);
        assertEq(pair.ledger0().pricingReserve, r0Proj);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT - res.liquidatedTicks0);
        assertTrue(_committedPriceable());
    }

    function test_borrow_preambleBudgetParkIsIndependentOfTheDomainPlan() public {
        _seedBacklog(65, 5e18, 1e16);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        _borrowToken0(1e17);

        _swapToken0In(1e18);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 1);
        uint256 opened = loans.length;
        _tryBorrowToken0(1e17, 6);
        assertEq(loans.length, opened + 1);
        (totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 1);
        assertTrue(_committedPriceable());
    }

    function test_entries_planParkFencesJuniorsAndKeepsSwapOrdersAndRepayOpen() public {
        _seedDomainCrossingBacklog();
        (uint128 amount0, uint128 amount1) = _prepareMint();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.mint(amount0, amount1, owner, "");

        int24 tick = _spotTick() - 200;
        uint256 orderId = _place(maker, true, 1e18, tick, false);
        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));
        _repayLoan(loans.length - 1);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT - 1);
        assertTrue(_committedPriceable());
        Ledger memory l0 = pair.ledger0();
        (uint256 r0Proj,) = IUniPoolPair(address(pair)).previewReserves();
        assertEq(r0Proj, uint256(l0.pricingReserve) - l0.totalBorrowed);
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertEq(res.liquidatedTicks0, LOAN_COUNT - 1);
        (totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
        assertTrue(_committedPriceable());
    }

    function test_liquidate_parksTheWalkWhoseProjectionLeavesTheDomain() public {
        _seedDomainCrossingBacklog();
        uint256 reserve0Before = pair.ledger0().pricingReserve;
        uint256 reserve1Before = pair.ledger1().pricingReserve;

        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertTrue(res.parked0);
        assertFalse(res.parked1);
        assertEq(res.liquidatedTicks0, 0);
        assertEq(pair.ledger0().pricingReserve, reserve0Before);
        assertEq(pair.ledger1().pricingReserve, reserve1Before);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT);
        assertTrue(_committedPriceable());
    }

    function test_swap_preambleParksTheWalkAndTheEntryStillExecutes() public {
        _seedDomainCrossingBacklog();
        uint256 reserve0Before = pair.ledger0().pricingReserve;

        _swapToken0In(1e18);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT);
        assertGt(pair.ledger0().pricingReserve, reserve0Before);
        assertLt(pair.ledger0().pricingReserve, reserve0Before + 1e18 + 1);
        assertTrue(_committedPriceable());
    }

    function test_swap_quoteMatchesTheHealingExecutionAndTheParkedSideOutRevertsWhileTheWalkParks() public {
        _seedDomainCrossingBacklog();
        assertFalse(IUniPoolPair(address(pair)).previewSwapFenced(false));
        (uint128 quotedHealing,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, 1e17);
        uint256 before1 = token1.balanceOf(taker);
        _swapToken0In(1e17);
        assertEq(token1.balanceOf(taker) - before1, quotedHealing);

        assertTrue(IUniPoolPair(address(pair)).previewSwapFenced(true));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(true, 1e18);
        _swapToken1InExpectParked(1e18);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT);
        assertTrue(_committedPriceable());

        _swapToken0In(2e18);
        Ledger memory l0 = pair.ledger0();
        (uint256 r0Admitted,) = IUniPoolPair(address(pair)).previewReserves();
        assertEq(r0Admitted, uint256(l0.pricingReserve) - l0.totalBorrowed);
        pair.liquidate(type(uint256).max);
        (totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
        assertTrue(_committedPriceable());
    }

    function test_quoter_simulatedQuoteMatchesAndThePreviewFloorsExecutionOnceTheBacklogIsSettleable() public {
        _seedDomainCrossingBacklog();
        _swapToken0In(2e18);
        UniPoolQuoter quoter = deployQuoter(address(this), address(factory));
        (uint128 sameState,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, 1e18);
        uint256 snap = vm.snapshotState();
        (uint128 simulated,,,) = quoter.simulateAmountOut(address(pair), address(token0), 1e18);
        vm.revertToState(snap);
        uint128 previewed = quoter.getAmountOut(address(pair), address(token0), 1e18);
        uint256 margin = _floorMargin(quoter, address(token0));
        uint256 before1 = token1.balanceOf(taker);

        _swapToken0In(1e18);

        uint256 executed = token1.balanceOf(taker) - before1;
        assertEq(executed, simulated);
        assertLe(previewed, executed);
        assertLe(executed - previewed, margin);
        assertNotEq(executed, sameState);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
    }

    function test_quoter_previewFloorResolvesTheUtilizationFeeOnTheSettledLedger() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setUtilizationFee(50_000, 10_000, pairs);
        _seedDomainCrossingBacklog();
        _swapToken0In(2e18);
        UniPoolQuoter quoter = deployQuoter(address(this), address(factory));
        uint256 rawUtilizationBps =
            uint256(pair.ledger0().totalBorrowed).fullMulDivUp(1e4, IUniPoolPair(address(pair)).getSideCap(true));
        assertGt(rawUtilizationBps, 0);
        (uint128 previewedReserve0,, FeeParams memory previewedFees) = IUniPoolPair(address(pair)).getReservesAndFees();
        assertEq(previewedFees.freeReserve0, previewedReserve0);
        uint128 previewed = quoter.getAmountOut(address(pair), address(token1), 1e18);
        uint256 margin = _floorMargin(quoter, address(token1));
        uint256 before0 = token0.balanceOf(taker);

        assertTrue(_trySwapToken1In(1e18));

        assertLe(previewed, token0.balanceOf(taker) - before0);
        assertLe(token0.balanceOf(taker) - before0 - previewed, margin);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
    }

    function test_liquidate_parksInsteadOfEmptyingANearEmptyReserve0() public {
        _seedNearEmptyReserve0();
        uint256 reserve0Before = pair.ledger0().pricingReserve;

        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertTrue(res.parked0);
        assertEq(res.liquidatedTicks0, 0);
        assertEq(pair.ledger0().pricingReserve, reserve0Before);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, SMALL_LOAN_COUNT);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        _borrowToken0(1e17);
    }

    function test_swap_reserve0OutRevertsWhileReserve0InHealsANearEmptyReserve0() public {
        _seedNearEmptyReserve0();
        _swapToken1InExpectParked(5000e18);

        _swapToken0In(1e18);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, SMALL_LOAN_COUNT);
        assertTrue(_committedPriceable());
        (uint256 r0Proj,) = IUniPoolPair(address(pair)).previewReserves();
        assertEq(r0Proj, pair.ledger0().pricingReserve);

        _swapToken0In(5e18);

        Ledger memory l0 = pair.ledger0();
        (r0Proj,) = IUniPoolPair(address(pair)).previewReserves();
        assertEq(r0Proj, uint256(l0.pricingReserve) - l0.totalBorrowed);
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertEq(res.liquidatedTicks0, SMALL_LOAN_COUNT);
        (totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
        assertTrue(_committedPriceable());
    }

    function test_liquidate_settlesOnceInflowRestoresTheDomain() public {
        _seedDomainCrossingBacklog();
        _swapToken0In(60e18);
        Ledger memory l0 = pair.ledger0();
        (uint256 r0Proj,) = IUniPoolPair(address(pair)).previewReserves();
        assertEq(r0Proj, uint256(l0.pricingReserve) - l0.totalBorrowed);

        LiquidationResult memory res = pair.liquidate(type(uint256).max);

        assertFalse(res.parked0);
        assertEq(res.liquidatedTicks0, LOAN_COUNT);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
        assertTrue(_committedPriceable());
    }

    function test_liquidate_keeperCranksSettleThePriceablePrefixThenPark() public {
        _seedDomainCrossingBacklog();
        uint256 settled;
        LiquidationResult memory res;
        for (uint256 i; i < LOAN_COUNT; ++i) {
            res = pair.liquidate(1);
            assertTrue(_committedPriceable());
            if (res.liquidatedTicks0 == 0) break;
            settled += res.liquidatedTicks0;
        }
        assertEq(settled, LOAN_COUNT - 1);
        assertTrue(res.parked0);
        assertEq(res.liquidatedTicks0, 0);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 1);
    }

    function test_swap_parkedSideOutRevertsWhileTheHealingDirectionStaysOpen() public {
        _seedDomainCrossingBacklog();
        uint256 reserve0Before = pair.ledger0().pricingReserve;

        _swapToken1InExpectParked(1e18);
        _swapToken0In(1e17);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT);
        assertGt(pair.ledger0().pricingReserve, reserve0Before);
        assertTrue(_committedPriceable());
    }

    function test_swap_refillStaysOpenWhileTheRefusedWalkSpendsTheWholeTickBudget() public {
        _seedDomainCrossingBacklog(BUDGET_LOAN_COUNT, BUDGET_CHUNK);
        uint256 reserve0Before = pair.ledger0().pricingReserve;
        LiquidationResult memory keeper = pair.liquidate(BUDGET_LOAN_COUNT);
        assertEq(keeper.liquidatedTicks0, 0);
        assertTrue(keeper.parked0);
        assertFalse(keeper.parked1);
        (uint128 amount0, uint128 amount1) = _prepareMint();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.mint(amount0, amount1, owner, "");

        _swapToken1InExpectParked(1e18);
        _swapToken0In(1e17);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, BUDGET_LOAN_COUNT);
        assertGt(pair.ledger0().pricingReserve, reserve0Before);
        assertTrue(_committedPriceable());
    }

    function test_swap_parkedSideOutStaysFencedAfterTheKeeperSettlesThePriceablePrefix() public {
        _seedDomainCrossingBacklog();
        for (uint256 i; i < LOAN_COUNT; ++i) {
            if (pair.liquidate(1).liquidatedTicks0 == 0) break;
        }
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 1);

        _swapToken1InExpectParked(1e18);

        (totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 1);
    }

    function test_swap_parkedSideOutReopensOnceInflowSettlesTheBacklog() public {
        _seedDomainCrossingBacklog();
        _swapToken1InExpectParked(1e18);

        _swapToken0In(60e18);
        uint256 before0 = token0.balanceOf(taker);
        assertTrue(_trySwapToken1In(1e18));

        assertGt(token0.balanceOf(taker) - before0, 0);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0);
        assertTrue(_committedPriceable());
    }

    function test_fillTick_staysOpenWhileTheWalkParks() public {
        _seedDomainCrossingBacklog();
        int24 tick = _spotTick() - 200;
        _place(maker, true, 1e18, tick, false);

        token1.mint(taker, 1e18);
        uint256 before0 = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint128 amountOut,) =
            pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 1e18, amountOut: 0, to: taker }));
        vm.stopPrank();

        assertGt(amountOut, 0);
        assertEq(token0.balanceOf(taker) - before0, amountOut);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT);
    }

    function test_swap_parkedWalkFreezesRepeg() public {
        _seedProfitableParkedBacklog();
        uint256 priceScaleBefore = _priceScale();
        uint256 virtualPriceBefore = _virtualPrice();

        vm.recordLogs();
        _swapToken0In(0.05e18);

        assertFalse(_repegCommitted());
        assertEq(_priceScale(), priceScaleBefore);
        assertGt(_virtualPrice(), virtualPriceBefore);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT);
    }

    function test_fillTick_parkedWalkFreezesRepeg() public {
        _seedProfitableParkedBacklog();
        int24 tick = _spotTick() - 200;
        _place(maker, true, 1e18, tick, false);
        uint256 priceScaleBefore = _priceScale();
        token1.mint(taker, 1e18);

        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 1e18, amountOut: 0, to: taker }));
        vm.stopPrank();

        assertFalse(_repegCommitted());
        assertEq(_priceScale(), priceScaleBefore);
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, LOAN_COUNT);
    }

    function _floorMargin(UniPoolQuoter quoter, address tokenIn) internal view returns (uint256 margin_) {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), tokenIn);
        margin_ = amountOutMargin(info.curve, info.isToken0Out, info.fees);
    }

    function _warpToDefaultedSpill() internal returns (uint256 orderId, int24 gapTick, uint256 b) {
        (orderId, gapTick, b) = _scenarioSetup();
        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            5 * RAY,
            "the 730-day step at the capped rate is exactly x5"
        );
    }

    function _assertParkedBacklog() internal {
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0, "the defaulted spill parks the token0 walk");
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0, 0, "parked loans stay alive");
        _assertWedgeBoth();
    }

    function test_swap_healingDirectionStaysLiveWhileBacklogParked() public {
        _warpToDefaultedSpill();
        pair.liquidate(type(uint256).max);
        _assertParkedBacklog();

        token0.mint(taker, 50e18);
        uint256 takerBal1 = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 50e18, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertGt(token1.balanceOf(taker) - takerBal1, 0, "the parked pool still refills through swaps");
        _assertWedgeBoth();
    }

    function test_swap_parkedSideOutRevertsWhileBacklogParked() public {
        _warpToDefaultedSpill();
        pair.liquidate(type(uint256).max);
        _assertParkedBacklog();

        token1.mint(taker, 50e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.swap(SwapParams({ amountIn: 50e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        _assertWedgeBoth();
    }

    function _setToken1BaseRate(uint32 baseBps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _token1DustLoan(int24 tick) internal view returns (BorrowParams memory bp_) {
        bp_ = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: 2e15, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _seedToken1DustLadder(uint256 n) internal {
        IUniPoolPair p = IUniPoolPair(address(pair));
        pair.updateState();
        (uint256 r0, uint256 r1) = p.getReserves();
        int24 tick = p.calcTickAtPrice(
            (r0 * WAD) / r1, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true
        ) + p.getTickBuffer();
        token0.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        bool placed;
        for (uint256 k; k < 400 && !placed; ++k) {
            ++tick;
            try pair.borrow(_token1DustLoan(tick)) returns (LoanId, uint128, bytes memory lbBatch1) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
                placed = true;
            } catch { }
        }
        assertTrue(placed, "no admitted token1 tick");
        for (uint256 i = 1; i < n; ++i) {
            pair.borrowTracked(_token1DustLoan(tick + int16(int256(i))));
        }
        vm.stopPrank();
    }

    function _parkToken0UnderAToken1DustBacklog(uint256 dustLoans) internal {
        _scenarioSetup();
        _setToken1BaseRate(0);
        _seedToken1DustLadder(dustLoans);
        vm.warp(vm.getBlockTimestamp() + 730 days);
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        for (uint256 k; k < 20 && res.liquidatedTicks0 != 0; ++k) {
            res = pair.liquidate(type(uint256).max);
        }
        assertEq(res.liquidatedTicks0, 0, "the token0 walk reached its fixed point");
        assertTrue(res.parked0, "the defaulted spill parks the token0 walk");
        (, uint256 loans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans1, dustLoans, "the token1 dust is not yet due");
        _setToken1BaseRate(100_000);
        vm.warp(vm.getBlockTimestamp() + 365 days);
    }

    function test_swap_parkedSideOutRevertsWhenTheOtherSidesBacklogSpendsTheBudget() public {
        _parkToken0UnderAToken1DustBacklog(72);
        uint256 snap = vm.snapshotState();
        uint256 budget = UniPoolPairConstants.PREAMBLE_LIQUIDATION_ITER;
        LiquidationResult memory budgeted = pair.liquidate(budget);
        assertEq(budgeted.liquidatedTicks1, budget, "the token1 backlog fills the budget");
        assertEq(budgeted.liquidatedTicks0, 0, "the parked token0 side settles nothing");
        vm.revertToState(snap);
        (uint256 loans0Before,) = LiveLoans.count(IUniPoolPair(address(pair)));

        token1.mint(taker, 1e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.swap(SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        (uint256 loans0After,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0After, loans0Before, "the parked token0 backlog is untouched");
    }

    function test_swap_refillOpensAndParkedSideOutStaysFencedOnceTheOtherSideDrains() public {
        _parkToken0UnderAToken1DustBacklog(72);
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertFalse(res.parked1, "the keeper settled every due token1 tick");
        assertTrue(res.parked0, "the token0 walk stays parked");

        token0.mint(taker, 1e18);
        uint256 takerBal1 = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertGt(token1.balanceOf(taker) - takerBal1, 0, "the refill direction stays open");

        token1.mint(taker, 1e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.swap(SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _swapIsFenced(bool isToken0Out, uint128 amountIn) internal returns (bool fenced_) {
        uint256 snap = vm.snapshotState();
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) { }
        catch (bytes memory reason) {
            fenced_ = bytes4(reason) == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        }
        vm.stopPrank();
        vm.revertToStateAndDelete(snap);
        assertEq(IUniPoolPair(address(pair)).previewSwapFenced(isToken0Out), fenced_, "the view is the swap's fence");
    }

    function _assertQuotesRefuseLikeTheSwap(bool isToken0Out) internal {
        IUniPoolPair p = IUniPoolPair(address(pair));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        p.quoteAmountOut(isToken0Out, 1e15);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        p.quoteAmountOut(isToken0Out, 1e15, 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        p.quoteSwapPlan(isToken0Out, 1e15);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        p.quoteAmountIn(isToken0Out, 1e15);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        p.quoteAmountIn(isToken0Out, 1e15, 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        p.quoteAmountOut(isToken0Out, 0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        p.quoteAmountIn(isToken0Out, 0);
    }

    function _assertRefillQuoteIsTheSwap(uint128 amountIn) internal {
        UniPoolQuoter quoter = deployQuoter(address(this), address(factory));
        uint256 snap = vm.snapshotState();
        (uint128 quoted,,,) = quoter.simulateAmountOut(address(pair), address(token0), amountIn);
        vm.revertToStateAndDelete(snap);
        token0.mint(taker, amountIn);
        uint256 takerBal1 = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertEq(token1.balanceOf(taker) - takerBal1, quoted, "the open side's swap delivers its quote");
    }

    function test_quotes_parkedSideOutRevertLikeTheSwap_theRefillSideQuotesItsSwap() public {
        _warpToDefaultedSpill();
        pair.liquidate(type(uint256).max);
        _assertParkedBacklog();

        assertTrue(_swapIsFenced(true, 50e18), "the parked side out is fenced");
        assertFalse(_swapIsFenced(false, 50e18), "the refill side stays open");
        _assertQuotesRefuseLikeTheSwap(true);
        UniPoolQuoter quoter = deployQuoter(address(this), address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        quoter.simulateAmountOut(address(pair), address(token1), 0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        quoter.simulateAmountOut(address(pair), address(token1), 50e18);
        _assertRefillQuoteIsTheSwap(50e18);
        _assertWedgeBoth();
    }

    function test_quotes_budgetStopRefusesEachSideStillDue_theDrainedSideQuotesItsSwap() public {
        _parkToken0UnderAToken1DustBacklog(72);
        assertTrue(_swapIsFenced(true, 1e15), "the parked token0 side is fenced");
        assertTrue(_swapIsFenced(false, 1e15), "the token1 ticks past the budget fence token1");
        _assertQuotesRefuseLikeTheSwap(true);
        _assertQuotesRefuseLikeTheSwap(false);

        pair.liquidate(type(uint256).max);
        assertTrue(_swapIsFenced(true, 1e15), "the parked token0 side stays fenced");
        assertFalse(_swapIsFenced(false, 1e15), "the drained token1 side reopens");
        _assertQuotesRefuseLikeTheSwap(true);
        _assertRefillQuoteIsTheSwap(1e15);
        _assertWedgeBoth();
    }

    function test_repay_liveAfterDefaultedSpillWarp() public {
        _warpToDefaultedSpill();
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        token0.mint(borrower, uint256(loan.amount) * 6);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (, uint256 remaining) = pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertEq(remaining, 0, "nothing left to repay");
        IUniPoolPair(address(pair)).previewReserves();
        _assertWedgeBoth();
    }

    function test_mint_refusedWhileDefaultedSpillParked() public {
        _warpToDefaultedSpill();
        pair.liquidate(type(uint256).max);
        _assertParkedBacklog();

        address lp2 = address(0x11F2);
        token0.mint(lp2, 500e18);
        token1.mint(lp2, 500e18);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.mint(500e18, 500e18, lp2, "");
        vm.stopPrank();

        assertEq(pair.ledger0().orderBalance, 500e18, "makers stay senior via the INTACT orderBalance");
        _assertParkedBacklog();
    }

    function test_previewReserves_matchesTheParkedFixpoint() public {
        _warpToDefaultedSpill();
        IUniPoolPair(address(pair)).previewReserves();
        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(type(uint256).max);
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 40);
        assertLt(guard, 40, "the cascade reaches its fixpoint");
        (uint256 q0, uint256 q1) = IUniPoolPair(address(pair)).previewReserves();
        assertEq(q0, pair.ledger0().pricingReserve, "no pending liquidation left in the preview while parked");
        assertEq(q1, pair.ledger1().pricingReserve, "no pending liquidation left on the collateral side");
        _assertParkedBacklog();
    }

    function test_liquidate_boundedIterLadderParksPreviewLiveThroughout() public {
        _warpToDefaultedSpill();
        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate();
            IUniPoolPair(address(pair)).previewReserves();
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 40);
        assertLt(guard, 40, "the bounded ladder terminates");
        LiquidationResult memory last = pair.liquidate(type(uint256).max);
        assertEq(last.liquidatedTicks0 + last.liquidatedTicks1, 0, "terminal pass no-ops (router loop exits)");
        _assertParkedBacklog();
    }

    function _openHealthyToken1Loan() internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r0 * WAD) / r1,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + 40;
        token0.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: 20e18, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _t1RepayParams(LoanId id, uint128 amount) private view returns (RepayParams memory) {
        return RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }

    function test_liquidate_healthyToken1LoanSurvivesTheParkedToken0Backlog() public {
        _scenarioSetup();
        LoanId t1Loan = _openHealthyToken1Loan();
        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0, "the token0 spill parks");

        IUniPoolPair(address(pair)).previewReserves();
        (, uint256 totalLoans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans1, 1, "the healthy token1 loan SURVIVES the parked cross-side backlog");
        assertEq(IUniPoolPair(address(pair)).getLoan(t1Loan).owner, borrower, "loan intact, not written off");

        LoanInfo memory loan1 = IUniPoolPair(address(pair)).getLoan(t1Loan);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        token1.mint(borrower, Repay._calcAmountToRepay(loan1.scaledDebt, m1) + 1e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (bool success, uint256 remaining) = pair.repay(_t1RepayParams(t1Loan, loan1.amount));
        vm.stopPrank();
        assertTrue(success, "repay of the healthy token1 loan stays live while token0 is parked");
        assertEq(remaining, 0, "fully repaid");
        (, totalLoans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans1, 0, "token1 side clean after the repay");
        _assertWedgeBoth();
    }

    function test_liquidate_twoSidedBoundedLadderParksPreviewLiveThroughout() public {
        _scenarioSetup();
        LoanId t1Loan = _openHealthyToken1Loan();
        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();

        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(1);
            IUniPoolPair(address(pair)).previewReserves();
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 60);
        assertLt(guard, 60, "the two-sided bounded ladder terminates");
        (, uint256 totalLoans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans1, 1, "the healthy token1 loan survives every bounded pass");
        assertEq(IUniPoolPair(address(pair)).getLoan(t1Loan).owner, borrower, "loan intact");
        _assertParkedBacklog();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_lentEscrowBlockedWhileParkedThenHealsOnRepay() public {
        (uint256 orderId,,) = _warpToDefaultedSpill();
        pair.liquidate(type(uint256).max);
        _assertParkedBacklog();

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(orderId, 0, true, address(0));
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, maker, "order stays LIVE on the blocked cancel");

        _repayAll();
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertFalse(res.parked0, "the repaid backlog lifts the park");

        uint256 makerBal = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelledRest = pair.cancelOrder(orderId, 0, false, address(0));
        assertGt(cancelledRest, 0, "the lent order pays in full once the backlog is repaid");
        assertEq(token0.balanceOf(maker) - makerBal, cancelledRest, "paid real");
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "order pruned (full cancel)");
        uint256 deadId = orderId + 1;
        vm.prank(maker);
        pair.cancelOrder(deadId, 0, false, address(0));
        assertEq(pair.ledger0().orderBalance, 0, "escrow custody fully unwound");
        _assertWedgeBoth();
    }

    function test_mint_donationNeverLiftsTheParkedFence() public {
        _warpToDefaultedSpill();
        pair.liquidate(type(uint256).max);
        uint256 ts = lpOf(address(pair)).totalSupply();

        address reseeder = address(0x5EED);
        token0.mint(reseeder, 10_000e18);
        token1.mint(reseeder, 10_000e18);
        vm.startPrank(reseeder);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.mint(800e18, 400e18, reseeder, "");
        vm.stopPrank();

        token0.mint(address(this), 500e18);
        token0.transfer(address(pair), 500e18);
        vm.prank(reseeder);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.mint(800e18, 400e18, reseeder, "");

        assertEq(lpOf(address(pair)).totalSupply(), ts, "no LP was minted through the parked fence");
        assertEq(lpOf(address(pair)).balanceOf(reseeder), 0, "the entrant acquired no share of the incumbents' pot");
        _assertParkedBacklog();
    }

    function test_updateState_quietDecayWindowNeverClearsThePark() public {
        _warpToDefaultedSpill();
        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(type(uint256).max);
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 40);
        (uint256 loansBefore,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(loansBefore, 0);

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
        pair.updateState();
        do {
            iter = pair.liquidate(type(uint256).max);
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 80);
        assertTrue(iter.parked0, "a quiet window never clears the park");
        (uint256 loansAfter,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(loansAfter, 0, "the parked backlog persists through the window");
        _assertWedgeBoth();
    }

    function test_updateState_parkedBacklogStaysOperableUnderActiveRamp() public {
        _warpToDefaultedSpill();
        pair.liquidate(type(uint256).max);
        _assertParkedBacklog();

        (uint256 ann, uint256 gamma,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        vm.prank(address(factory));
        pair.rampAGamma(uint64(ann * 2), uint64(gamma), uint64(vm.getBlockTimestamp() + 2 * MIN_RAMP_TIME));

        vm.warp(vm.getBlockTimestamp() + 3600);
        pair.updateState();
        IUniPoolPair(address(pair)).previewReserves();
        _assertParkedBacklog();
    }

    function test_liquidate_lMonotoneAcrossTheParkedCascade() public {
        _warpToDefaultedSpill();
        uint256 prevL = pair.ledger0().supplyIndex;
        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(1);
            uint256 nowL = pair.ledger0().supplyIndex;
            assertGe(nowL, prevL, "L monotone up-only through the parked cascade");
            prevL = nowL;
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 60);
        assertLt(guard, 60, "the ladder terminates");
        _assertParkedBacklog();
        assertGe(pair.ledger0().supplyIndex, prevL, "L still monotone at the parked endpoint");
    }

    function test_liquidate_lNeverSubRayNoOverflowAcrossTheParkedCascade() public {
        _warpToDefaultedSpill();
        uint256 lPre = pair.ledger0().supplyIndex;
        pair.liquidate(type(uint256).max);
        Ledger memory l0 = pair.ledger0();
        assertGe(l0.supplyIndex, RAY, "L never collapses sub-RAY through the cascade");
        assertGe(l0.supplyIndex, lPre, "L is up-only across the cascade (never haircut)");
        IUniPoolPair(address(pair)).previewReserves();
        _assertParkedBacklog();
    }

    function test_collectOrder_filledProceedsImmuneToTheParkedLentDefault() public {
        _scenarioSetup();

        address seller = address(0xF111);
        int24 wallTick = _spotTick() + 1;
        uint256 sellId = _place(seller, false, 40e18, wallTick, false);
        vm.recordLogs();
        _swap(120e18, false);
        assertGe(_decodeFills().length, 1, "the token1-sell wall filled (token0 owed to the seller)");
        uint256 filledOwed = pair.ledger0().fillClaimsOwed;
        assertGt(filledOwed, 0, "the seller is owed token0 from the SET-ASIDE taker payment");

        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
        pair.liquidate(type(uint256).max);

        assertLt(
            token0.balanceOf(address(pair)), pair.ledger0().orderBalance, "escrow ledger over the physical balance"
        );
        assertGe(pair.ledger0().fillClaimsOwed, filledOwed, "the seller's set-aside token0 is still reserved");

        uint256 before = token0.balanceOf(seller);
        vm.prank(seller);
        (uint256 collected, uint256 claimed) = pair.collectOrder(sellId, address(0));
        assertEq(claimed, 0, "fill-backed payout never deferred");
        assertEq(collected, filledOwed, "the filled proceeds collect IN FULL, immune to the parked lent default");
        assertEq(token0.balanceOf(seller) - before, collected, "paid real");
        _assertWedgeBoth();
    }

    function testFuzz_collectOrder_filledProceedsImmuneToTheParkedLentDefault(uint128 wallRaw) public {
        uint128 wall = uint128(bound(wallRaw, 5e18, 60e18));
        _scenarioSetup();

        address seller = address(0xF111);
        int24 wallTick = _spotTick() + 1;
        uint256 sellId = _place(seller, false, wall, wallTick, false);
        _swap(uint128(uint256(wall) * 5 / 2), false);
        uint256 filledOwed = pair.ledger0().fillClaimsOwed;
        if (filledOwed == 0) return;

        uint256 snap = vm.snapshotState();
        vm.prank(seller);
        (uint256 healthyCollected,) = pair.collectOrder(sellId, address(0));
        vm.revertToState(snap);

        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
        pair.liquidate(type(uint256).max);

        assertLt(
            token0.balanceOf(address(pair)), pair.ledger0().orderBalance, "fence region: escrow ledger over balance"
        );
        assertGe(pair.ledger0().fillClaimsOwed, filledOwed, "the seller's set-aside token0 still reserved");

        uint256 before = token0.balanceOf(seller);
        vm.prank(seller);
        (uint256 collected, uint256 claimed) = pair.collectOrder(sellId, address(0));
        assertEq(claimed, 0, "fill-backed payout never deferred");
        assertEq(collected, healthyCollected, "the parked default never moves what the filled proceeds collect");
        assertLe(filledOwed - collected, 1, "the sole maker is short of the reservation by its fill's floor at most");
        if (IUniPoolPair(address(pair)).getExecTickVersionDead(wallTick, false) != 0) {
            assertEq(pair.ledger0().fillClaimsOwed, 0, "a closed slot releases its floor residue");
        }
        assertEq(token0.balanceOf(seller) - before, collected, "paid real");
        _assertWedgeBoth();
    }

    function _driveOutOfRatioFlipWithDeepSurvivor() internal {
        uint256 opened;
        for (int16 m = 90; m <= 130 && opened == 0; m += 10) {
            (uint256 before,) = LiveLoans.count(IUniPoolPair(address(pair)));
            _tryBorrowToken0(1e18, m);
            (uint256 afterCount,) = LiveLoans.count(IUniPoolPair(address(pair)));
            opened = afterCount - before;
        }
        assertEq(opened, 1, "a deep token0 loan opened above the post-warp threshold (pre-condition)");

        _scenarioSetup();
        vm.warp(vm.getBlockTimestamp() + 220 days);
        pair.updateState();
    }

    function test_liquidate_parkedCascadeSparesTheDeepSurvivor() public {
        _driveOutOfRatioFlipWithDeepSurvivor();

        LiquidationResult memory iter = pair.liquidate(type(uint256).max);
        assertGt(iter.liquidatedTicks0, 0, "the cascade sweeps the absorbable prefix (pre-condition)");
        while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0) {
            iter = pair.liquidate(type(uint256).max);
        }
        assertTrue(iter.parked0, "the defaulted spill parks instead of flooring the reserve");
        assertGt(pair.ledger0().pricingReserve, 0, "the parked walk never drains the reserve to zero");
        assertEq(IUniPoolPair(address(pair)).getLoan(loans[0]).owner, borrower, "the deep survivor stays alive");

        LiquidationResult memory probe = pair.liquidate(type(uint256).max);
        assertEq(probe.liquidatedTicks0 + probe.liquidatedTicks1, 0, "a further pass never finds work");
    }

    function test_previewReserves_matchesTheParkedFixpointWithADeepSurvivor() public {
        _driveOutOfRatioFlipWithDeepSurvivor();

        LiquidationResult memory iter;
        do {
            iter = pair.liquidate(type(uint256).max);
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0);

        (uint256 previewR0, uint256 previewR1) = IUniPoolPair(address(pair)).previewReserves();
        assertEq(previewR0, pair.ledger0().pricingReserve, "previewed reserve0 matches the parked fixpoint");
        assertEq(previewR1, pair.ledger1().pricingReserve, "previewed reserve1 matches the parked fixpoint");
    }

    function test_stabilizePreamble_neverRevertsOnTheParkedBacklog() public {
        _driveOutOfRatioFlipWithDeepSurvivor();

        pair.distributeProtocolFees();

        LiquidationResult memory probe;
        do {
            probe = pair.liquidate(type(uint256).max);
        } while (probe.liquidatedTicks0 + probe.liquidatedTicks1 > 0);
        assertTrue(probe.parked0, "the spill backlog stays parked past the preamble");
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(loans0, 0, "the parked ladder stays alive");
    }

    function _tryBorrowToken1(uint128 amount, int16 margin) internal returns (bool ok_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r0 * WAD) / r1,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: false, loanParams: lpar, owner: borrower1, to: borrower1, callbackData: "" });
        token0.mint(borrower1, 100_000e18);
        vm.startPrank(borrower1);
        token0.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _bothSidesUnderwater() internal {
        _scenarioSetup();
        uint256 placed;
        for (int16 m = 4; m < 60 && placed < 4; m += 2) {
            if (_tryBorrowToken1(20e18, m)) placed++;
        }
        assertGt(pair.ledger1().totalBorrowed, 0, "geometry: the token1 ladder admitted at least one loan");
        vm.prank(address(factory));
        pair.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            false
        );
        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
    }

    function _liquidateDry(uint256 maxIter) internal returns (uint256 ticks0_, uint256 ticks1_) {
        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(maxIter);
            ticks0_ += iter.liquidatedTicks0;
            ticks1_ += iter.liquidatedTicks1;
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 300);
        assertLt(guard, 300, "the liquidation loop terminates");
    }

    function test_cascade_seniorBackedSideParksOnTheDeepDefault() public {
        _bothSidesUnderwater();
        (uint256 ticks0,) = _liquidateDry(type(uint256).max);

        assertGt(ticks0, 0, "the absorbable token0 prefix settled");
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0, "the token0 spill parks instead of writing off");
        assertFalse(res.parked1, "the LP-only token1 book absorbs its write-off, so that side settles");
        (uint256 totalLoans0, uint256 totalLoans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0, 0, "parked token0 loans stay alive");
        assertEq(totalLoans1, 0, "the settled token1 backlog is gone");
        assertGt(pair.ledger0().pricingReserve, 0, "the refused ticks left the reserve standing");
        _assertWedgeBoth();
        _assertIdentity0();
    }

    function test_moveLoanTick_isFencedWhileOnlyItsSideParks() public {
        _bothSidesUnderwater();
        _liquidateDry(type(uint256).max);
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0 && !res.parked1, "precondition: only the token0 side parks");
        (LoanId id, int24 tick) = _aLiveLoanOf(borrower);
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: id, tick: tick + 1, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.moveLoanTick(params);
    }

    function _aLiveLoanOf(address who) internal view returns (LoanId loanId_, int24 tick_) {
        IUniPoolPair v = IUniPoolPair(address(pair));
        LoanId[] memory owned = OwnedLoans.ids(v, who);
        for (uint256 i; i < owned.length; ++i) {
            if (v.getIsLoanActive(owned[i])) return (owned[i], v.getLoan(owned[i]).tick);
        }
        revert("no live loan");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_isFencedWhileBacklogParked() public {
        _bothSidesUnderwater();
        _liquidateDry(type(uint256).max);
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0);

        uint256 burnAmount = lpOf(address(pair)).balanceOf(lp) / 10;
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.burn(burnAmount, lp);
        _assertWedgeBoth();
    }

    function _drain(uint256 iter) internal {
        uint256 passes;
        while (true) {
            LiquidationResult memory r = pair.liquidate(iter);
            if (r.liquidatedTicks0 + r.liquidatedTicks1 == 0) {
                break;
            }
            passes += 1;
            assertLt(passes, 90, "the backlog drains");
        }
        assertGt(passes, 0, "the cascade liquidated something");
    }

    function _warpToCascade(uint256 daysWarp) internal {
        _scenarioSetup();
        vm.warp(vm.getBlockTimestamp() + daysWarp * 1 days);
        pair.updateState();
    }

    function test_liquidate_ladderChargesTheJuniorBookAtLeastTheSingleShot() public {
        _warpToCascade(120);

        uint256 snap = vm.snapshotState();
        _drain(type(uint256).max);
        Ledger memory full = pair.ledger0();
        assertGt(full.reserveShares, 0, "the junior book survives, so an over-charge would be visible");
        assertLt(full.pricingReserve, 813_031_860_288_246_100_800, "the cascade charged the junior book");

        for (uint256 iter = 1; iter <= 3; ++iter) {
            vm.revertToState(snap);
            _drain(iter);
            Ledger memory ladder = pair.ledger0();
            assertLe(ladder.pricingReserve, full.pricingReserve, "a ladder never charges the junior book less");
            assertGt(ladder.reserveShares, 0, "the ladder's charge stays within the junior book");
        }
    }

    function test_liquidate_deepSpillParksAtEveryLadderGranularity() public {
        _warpToCascade(240);

        uint256 snap = vm.snapshotState();
        _drain(type(uint256).max);
        LiquidationResult memory fullRes = pair.liquidate(type(uint256).max);
        assertTrue(fullRes.parked0, "the deep cascade parks its spill");

        vm.revertToState(snap);
        _drain(1);
        LiquidationResult memory ladderRes = pair.liquidate(type(uint256).max);
        assertTrue(ladderRes.parked0, "the ladder parks the same spill");
    }

    function test_liquidate_aLaterBacklogChargesAgainAndItsLadderNeverChargesLess() public {
        _warpToCascade(120);
        _drain(1);
        Ledger memory afterFirst = pair.ledger0();

        vm.warp(vm.getBlockTimestamp() + 60 days);
        pair.updateState();

        uint256 snap = vm.snapshotState();
        _drain(type(uint256).max);
        Ledger memory full = pair.ledger0();
        assertLt(full.reserveShares, afterFirst.reserveShares, "the second cascade charges again");

        vm.revertToState(snap);
        _drain(1);
        Ledger memory ladder = pair.ledger0();
        assertLe(ladder.pricingReserve, full.pricingReserve, "the second ladder never charges the junior book less");
        assertGt(ladder.reserveShares, 0, "the second ladder's charge stays within the junior book");
    }

    /// @dev The cached Curve V2 invariant `D` (resting → `s.invariantD`; the value the next swap prices on).
    function _cachedD() internal view returns (uint256 cachedD_) {
        (,,, cachedD_,,) = IUniPoolPair(address(pair)).getCurveParams();
    }

    /// @dev The invariant re-solved FRESH on the current committed reserves — what a consistent cache must hold.
    function _freshD() internal view returns (uint256 freshD_) {
        (uint256 ann, uint256 gamma, uint256 priceScale,, uint256 prec0, uint256 prec1) =
            IUniPoolPair(address(pair)).getCurveParams();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        freshD_ =
            CryptoSwapMath._getD(ann, gamma, r0 * prec0, FixedPointMathLib.fullMulDiv(r1 * prec1, priceScale, 1e18));
    }

    /// @dev Drive to the post-cascade stale-invariant state: a near-spot token0 ladder, one large token0-OUT gap
    /// swap that puts every ladder loan under water, then the standalone unbounded cascade that liquidates them all.
    /// Asserts the regime it set up (all loans gone, reserves healthy-magnitude and curve-priceable).
    function _driveToStaleInvariant() internal {
        // roomy per-tick caps so a tight consecutive-tick ladder fits (the Availability fixture's geometry).
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < 8; j++) {
            _tryBorrowToken0(30e18, int16(int256(1 + j)));
        }
        (uint256 totalLoans0Before,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0Before, 0, "the ladder opened at least one token0 loan");

        // the largest reserve-admitted token0-OUT gap swap (out < pR0 − tB0), to shift the price far under the
        // ladder.
        Ledger memory l0 = pair.ledger0();
        uint256 headroom = uint256(l0.pricingReserve) - l0.totalBorrowed;
        uint128 gapIn;
        for (uint128 c = 650e18; c >= 100e18; c -= 25e18) {
            if (pair.pureCurveOut(true, c) < headroom - 10e18) {
                gapIn = c;
                break;
            }
        }
        assertGt(gapIn, 0, "a reserve-admitted gap swap size exists (geometry pin)");
        _swap(gapIn, true);

        // let the band anchors decay onto the moved spot, then liquidate the whole under-water ladder standalone.
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
        pair.liquidate(type(uint256).max);

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0, "the gap-driven cascade liquidated every ladder loan");
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        assertGt(r0, 0, "reserves stay healthy-magnitude (NOT the drained-spill terminal)");
        assertGt(r1, 0, "reserves stay healthy-magnitude (NOT the drained-spill terminal)");
    }

    /// @dev Execute a swap from `taker`, minting + approving the input first (the fixture's `_swap`, parametrized on
    /// direction with an explicit output-side `to`).
    function _swapTaker(uint128 amountIn, bool isToken0Out) internal {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
    }

    /* ───────────── the checkpoint the cascade must re-baseline
    ───────────── */

    /// @custom:scenario The invariant this section rests on: after a cascade that moves the reserves, the cached
    /// `invariantD` equals the invariant RE-SOLVED on the committed reserves (left stale it would be ~54% too large:
    /// 2027 vs the fresh 1313 on this fixture). The equality is the single fact that keeps `getDy` and `tweakPrice`
    /// pricing/repegging against reality.
    function test_repegCascade_checkpointRefreshedToCommittedReserves() public {
        _driveToStaleInvariant();
        assertEq(_cachedD(), _freshD(), "the cascade re-baselined invariantD to the committed reserves");
    }

    /* ───────────── manifestation 1: the getDy panic on the stale-high D
    ───────────── */

    /// @custom:scenario The primary brick: at the post-cascade stale-invariant state a swap in EITHER direction, at
    /// any size, must price and settle without reverting. On a stale invariant, every falling (token1-in) swap and
    /// every small/mid rising swap would panic 0x11 in {CryptoSwapMath._getDy} (`xj − y` underflow on the stale-high
    /// cached `D`).
    function test_repegCascade_swapsLiveBothDirectionsAfterCascade() public {
        _driveToStaleInvariant();

        // falling (token1-in): on a stale invariant EVERY size panics, small and large.
        _swapTaker(1e18, true);
        _swapTaker(200e18, true);
        // rising (token0-in): on a stale invariant every size below ~200e18 panics.
        _swapTaker(1e18, false);
        _swapTaker(50e18, false);

        // the cache stays consistent after the trades (the ledger keeps pricing against reality).
        assertEq(_cachedD(), _freshD(), "cache stays consistent across post-cascade swaps");
        _assertWedgeBoth();
    }

    /* ───────────── manifestation 2: VirtualPriceDecreased after a mint
    ───────────── */

    /// @custom:scenario The VirtualPriceDecreased revert a stale checkpoint would cause: a proportional mint at the
    /// stale-invariant state would refresh `invariantD` but NOT `virtualPrice`, so the NEXT swap's `tweakPrice` would
    /// recompute the virtual price on the fresh-low `D` and revert {IUniPoolPairCore.UniPoolPairVirtualPriceDecreased},
    /// permanently. The pre-mint cascade re-baselines the virtual price, so the mint deposits proportionally onto a
    /// consistent checkpoint and the following swap is live.
    function test_repegCascade_mintThenSwapLiveNoVirtualPriceDecreased() public {
        _driveToStaleInvariant();

        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        address lp2 = address(0x11F2);
        token0.mint(lp2, uint128(r0));
        token1.mint(lp2, uint128(r1));
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(uint128(r0 / 10), uint128(r1 / 10), lp2, ""); // proportional, lands on a consistent checkpoint
        vm.stopPrank();
        assertEq(_cachedD(), _freshD(), "mint keeps the (already re-baselined) checkpoint consistent");

        // the swap is live, both directions (no VirtualPriceDecreased).
        _swapTaker(1e18, false);
        _swapTaker(1e18, true);
        _assertWedgeBoth();
    }

    /* ───────────── permanence + entry-point liveness at the stale-invariant state
    ───────────── */

    /// @custom:scenario The stale-invariant state is fully operational and stays so across time. Every entry point
    /// runs `liquidateUntilStable` in its preamble then touches the curve, and on a stale invariant that first
    /// post-cascade curve touch would revert (panic, or VPD after a mint); here a time-warped `updateState`, swaps both
    /// directions, and a burn are all live, and the checkpoint stays consistent throughout.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repegCascade_swapAndBurnLiveAtStaleInvariant() public {
        _driveToStaleInvariant();

        // more time does not change the verdict (the band is converged; only the checkpoint mattered).
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();

        // swaps live (both directions)
        _swapTaker(25e18, false);
        _swapTaker(25e18, true);

        // a small burn is live — its preamble runs the same cascade and then scales the (now refreshed) invariant.
        uint256 lpBurn = lpOf(address(pair)).balanceOf(lp) / 1000;
        vm.startPrank(lp);
        (uint128 b0, uint128 b1) = pair.burn(lpBurn, lp);
        vm.stopPrank();
        assertGt(b0, 0, "burn pays out token0");
        assertGt(b1, 0, "burn pays out token1");
        // burn SCALES the invariant (degree-1) rather than re-solving getD, so the cache tracks the fresh solve to
        // within rounding dust — the point is the ops ran at all (on a stale invariant the swaps before them revert).
        assertApproxEqAbs(_cachedD(), _freshD(), 64, "checkpoint tracks the committed reserves after the op sequence");
        _assertWedgeBoth();
    }
}
