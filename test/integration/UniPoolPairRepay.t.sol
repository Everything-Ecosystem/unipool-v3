// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

/// @dev Local mirror of OpenZeppelin's transient-guard error, for selector matching in expectRevert.
error ReentrancyGuardReentrantCall();

/// @dev Double-count attack via the BORROW callback: during a flash, open a borrow whose collateral-pull callback
/// (uniPoolPairBorrowCallback) re-enters `lend` to spoof one inflow into two claims. MUST revert — borrow keeps its
/// own nonReentrant, so it holds the shared guard across its callback. Proves the swap+mint result extends to borrow.
contract BorrowCallbackDoubleCount is IUniPoolFlashBorrower, IUniPoolPairBorrowCallback {
    IUniPoolPair internal immutable PAIR;
    uint128 internal borrowAmt;
    int24 internal liqTick;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function setBorrow(uint128 amt, int24 tick) external {
        borrowAmt = amt;
        liqTick = tick;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata) external {
        PAIR.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: borrowAmt, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: address(this),
                to: address(this),
                callbackData: ""
            })
        );
    }

    function uniPoolPairBorrowCallback(IERC20, uint256, address, uint256, address, bytes calldata) external {
        PAIR.lendAssets(true, 1e18, address(0)); // ATTACK: reverts ReentrancyGuardReentrantCall (borrow holds the
        // guard)
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolPairBorrowCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @dev Double-count attack via the REPAY callback: during a flash, repay the attacker's own loan whose repayment
/// callback (uniPoolPairRepayCallback) re-enters `lend`. MUST revert — repay keeps its own nonReentrant.
contract RepayCallbackDoubleCount is IUniPoolFlashBorrower, IUniPoolPairRepayCallback {
    IUniPoolPair internal immutable PAIR;
    LoanId internal loanId;
    uint128 internal repayAmount;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function setLoan(LoanId id, uint128 amt) external {
        loanId = id;
        repayAmount = amt;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata) external {
        PAIR.repay(
            RepayParams({
                loanId: loanId,
                amount: repayAmount,
                to: address(0),
                deadline: type(uint40).max,
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function uniPoolPairRepayCallback(IERC20, uint256, address, bytes calldata) external {
        PAIR.lendAssets(true, 1e18, address(0)); // ATTACK: reverts ReentrancyGuardReentrantCall (repay holds the guard)
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolPairRepayCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @title cash-at-exit: a LENT loan's collateral EARNS the collateral side's supplier yield and returns it as CASH
/// at every exit (repay, partial repay, unlend-then-repay) — `toUnderlying(collateralShares, L_c)`, not the raw
/// principal. The yield is captured by the BORROWER (not leaked to LPs). token1 loans post token0 collateral, so the
/// collateral side under test is token0; `previewYieldAccumulator(false)` reads its supply index L_c.
contract UniPoolPairRepayTest is UniPoolPairFillFixture {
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

    function _token0BorrowParams(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (BorrowParams memory bp)
    {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
    }

    /// @dev token0 loan whose token1 collateral is opted into lending — two calls, since `borrow` admits pure
    /// custody and {IUniPoolPairCore.lendCollateral} is the only asset->share conversion site.
    function _openToken0LoanLentFor(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (LoanId loanId, uint128 collateral)
    {
        BorrowParams memory bp = _token0BorrowParams(who, borrowAmount, tickOffset);
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (loanId, collateral) = pair.borrowTracked(bp);
        pair.lendCollateral(loanId);
        vm.stopPrank();
    }

    function _repayToken0(LoanId id, address who, uint128 amount) internal returns (uint128 collatBack) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 owed = Repay._calcAmountToRepay(FixedPointMathLib.fullMulDiv(loan.scaledDebt, amount, loan.amount), m0);
        token0.mint(who, owed + 1e18);
        uint256 balBefore = token1.balanceOf(who);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        collatBack = uint128(token1.balanceOf(who) - balBefore);
    }

    function _repayToken0Full(LoanId id, address who) internal {
        _repayToken0(id, who, IUniPoolPair(address(pair)).getLoan(id).amount);
    }

    function _accrueCollateralSide() internal {
        // a token0 borrower drives interest into token0's supply index L_c (the yield the token1 loans' token0
        // collateral earns), then FULLY repays so the accrued interest physically arrives in the pool — only then is
        // the lent collateral's yield real liquidity the borrower can withdraw (else the collateral refund correctly
        // block-and-retry reverts: accrual grows the index but the cash lands at the counterparty's repay).
        LoanId mkId = _openToken0LoanFor(maker, 15_000e18, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayToken0Full(mkId, maker);
        pair.updateState();
    }

    function _accrueToken1SideDeep() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        token0.mint(maker, 1e30);
        (LoanId mkId,) = _openToken1Loan(maker, 1000e18, 800);
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 100_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
        vm.warp(vm.getBlockTimestamp() + 20_250 days);
        pair.updateState();
        _repayToken1(mkId, IUniPoolPair(address(pair)).getLoan(mkId).amount);
        pair.updateState();
    }

    function _lc() internal view returns (uint256) {
        return IUniPoolPair(address(pair)).previewYieldAccumulator(false);
    }

    function _grown(uint128 shares) internal view returns (uint256) {
        return (uint256(shares) * _lc()) / RAY;
    }

    function _repayAmountToken1(LoanId id, uint128 amount) internal view returns (uint256) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        return Repay._calcAmountToRepay(FixedPointMathLib.fullMulDiv(loan.scaledDebt, amount, loan.amount), m1);
    }

    function _repayToken1(LoanId id, uint128 amount) internal returns (uint128 collatBack) {
        uint256 owed = _repayAmountToken1(id, amount);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        token1.mint(loan.owner, owed + 1e18);
        uint256 balBefore = token0.balanceOf(loan.owner);
        vm.startPrank(loan.owner);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        collatBack = uint128(token0.balanceOf(loan.owner) - balBefore);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentCollateral_earnsYieldAtRepay() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, true);
        uint128 shares = IUniPoolPair(address(pair)).getLoan(id).collateralShares;
        assertEq(shares, collateral, "genesis L_c == RAY: collateralShares == collateral");

        _accrueCollateralSide();
        assertGt(_lc(), RAY, "collateral-side supply index accrued above RAY");

        uint256 expected = _grown(shares);
        assertGt(expected, collateral, "grown value strictly exceeds the raw deposit");

        uint128 back = _repayToken1(id, 5000e18);
        assertGt(back, collateral, "lent collateral returns MORE than the deposit (yield captured by the borrower)");
        assertApproxEqAbs(back, expected, 2, "returns toUnderlying(collateralShares, L_c_now) exactly (no LP leak)");
        _assertWedgeBoth();
    }

    function test_nonLentCollateral_earnsNothingEvenWithAccrual() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, false);
        assertEq(IUniPoolPair(address(pair)).getLoan(id).collateralShares, 0, "non-lent books zero collateral shares");

        _accrueCollateralSide();
        assertGt(_lc(), RAY, "collateral-side index accrued (so the contrast is meaningful)");

        uint128 back = _repayToken1(id, 5000e18);
        assertEq(back, collateral, "non-lent collateral returns EXACTLY the deposit despite accrual (no yield)");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentCollateral_partialRepayEarnsProportionalYield() public {
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, true);
        uint128 sharesBefore = IUniPoolPair(address(pair)).getLoan(id).collateralShares;

        _accrueCollateralSide();

        uint128 half = 2500e18;
        uint128 sharesWithdrawn = uint128((uint256(half) * sharesBefore) / 5000e18);
        uint256 expected = _grown(sharesWithdrawn);

        uint128 back = _repayToken1(id, half);
        assertApproxEqAbs(back, expected, 2, "partial repay returns the proportional grown value");

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        assertApproxEqAbs(loan.collateralShares, sharesBefore - sharesWithdrawn, 1, "owned shares decremented pro-rata");
        assertEq(loan.amount, half, "half the debt remains");
        assertTrue(loan.isLent, "still lent after partial repay");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_lentPartialRepayNeverPaysPastTheCustodyItReleases() public {
        _accrueCollateralSide();
        uint256 lOpt = _lc();
        assertGt(lOpt, RAY, "collateral-side index above RAY at borrow");

        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, true);

        for (uint256 i = 1; i <= 12; ++i) {
            uint128 collateralBefore = IUniPoolPair(address(pair)).getLoan(id).collateral;
            uint128 back = _repayToken1(id, uint128(i * 1e15 + i));
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
            uint128 debited = collateralBefore - loan.collateral;
            assertLe(back, debited, "at the opt-in index a slice never pays past the custody it releases");
            assertGe(
                uint256(loan.collateral - loan.collateralWedge) * RAY,
                uint256(loan.collateralShares) * lOpt,
                "the surviving lent principal covers the price its shares cost"
            );
        }
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_lentPartialRepayZeroShareSliceDebitsNothing() public {
        _accrueToken1SideDeep();
        assertGe(IUniPoolPair(address(pair)).previewYieldAccumulator(true), (RAY * 14) / 10, "setup: L_1 >= 1.4 RAY");

        (LoanId id,) = _openToken0LoanLentFor(borrower, 10e18, 8);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint128 slice = uint128((uint256(loan.amount) + loan.collateral - 1) / loan.collateral);
        assertGt((uint256(slice) * loan.collateral) / loan.amount, 0, "setup: the raw pro-rata debit floors to >= 1");
        assertEq((uint256(slice) * loan.collateralShares) / loan.amount, 0, "setup: the share slice floors to zero");

        uint128 lentBefore = pair.ledger1().lentCollatTotal;
        uint128 escrowBefore = pair.ledger1().collateralBalance;
        uint128 back = _repayToken0(id, borrower, slice);
        LoanInfo memory after_ = IUniPoolPair(address(pair)).getLoan(id);
        assertEq(back, 0, "zero shares burned => zero payout");
        assertEq(after_.collateralShares, loan.collateralShares, "no shares burned");
        assertEq(after_.collateral, loan.collateral, "a zero-payout slice must not debit the raw escrow");
        assertEq(after_.amount, loan.amount - slice, "the debt slice is still removed");
        assertEq(pair.ledger1().lentCollatTotal, lentBefore, "lent aggregate untouched");
        assertEq(pair.ledger1().collateralBalance, escrowBefore, "escrow aggregate untouched");
        _assertWedgeBoth();

        uint256 expectedGrown = SupplyIndex._toUnderlying(
            after_.collateralShares, IUniPoolPair(address(pair)).previewYieldAccumulator(true)
        );
        uint128 closeBack = _repayToken0(id, borrower, after_.amount);
        assertEq(
            closeBack, expectedGrown + after_.collateralWedge, "full close pays the share image plus the stored wedge"
        );
        assertEq(
            pair.ledger1().lentCollatTotal,
            lentBefore - (loan.collateral - loan.collateralWedge),
            "full close releases the whole lent principal"
        );
        assertEq(
            pair.ledger1().collateralBalance, escrowBefore - loan.collateral, "full close releases the whole escrow"
        );
        _assertWedgeBoth();
    }

    function test_repay_lentPartialRepayZeroShareSliceEmitsNoCollateralSharesSync() public {
        _accrueToken1SideDeep();
        (LoanId id,) = _openToken0LoanLentFor(borrower, 10e18, 8);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint128 slice = uint128((uint256(loan.amount) + loan.collateral - 1) / loan.collateral);
        assertEq((uint256(slice) * loan.collateralShares) / loan.amount, 0, "setup: the share slice floors to zero");

        token0.mint(borrower, 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        vm.expectEmit(true, false, false, false, address(pair), 0);
        emit IUniPoolPairCore.SharesSync(false, 0, 0, 0);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: slice,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        assertEq(IUniPoolPair(address(pair)).getLoan(id).amount, loan.amount - slice, "the debt slice is removed");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_crystallizesYieldThenRepayPays() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 6, true);
        uint128 shares = IUniPoolPair(address(pair)).getLoan(id).collateralShares;

        _accrueCollateralSide();
        uint256 expectedGrown = _grown(shares);

        vm.prank(borrower);
        pair.unlendCollateral(id);

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        assertFalse(loan.isLent, "opted out to non-lent custody");
        assertEq(loan.collateralShares, 0, "owned shares cleared on unlend");
        assertApproxEqAbs(loan.collateral, expectedGrown, 2, "yield crystallized into the loan's collateral");
        assertGt(loan.collateral, collateral, "crystallized collateral strictly exceeds the raw deposit");
        assertEq(pair.ledger0().lentCollatTotal, 0, "budget occupancy released");

        // "paid at the end": the now non-lent loan returns the crystallized principal + yield at repay
        uint128 back = _repayToken1(id, 5000e18);
        assertApproxEqAbs(back, expectedGrown, 2, "repay of the crystallized non-lent loan pays principal + yield once");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_frontsUnrealizedYield() public {
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, true);
        // the counterparty borrows token0 (the index accrues) but does NOT repay: the earned yield is an unrealized
        // index gain, not yet cash in the pool. The collateral side now FRONTS it from the reserve.
        _openToken0LoanFor(maker, 15_000e18, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertGt(_lc(), RAY, "index accrued (unrealized yield exists)");

        // unlendCollateral crystallizes the grown collateral NOW (fronted), no longer block-and-retry.
        vm.prank(borrower);
        pair.unlendCollateral(id);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_frontsUnrealizedCollateralYield() public {
        (LoanId id,) = _openToken1Loan(borrower, 5000e18, 6, true);
        _openToken0LoanFor(maker, 15_000e18, 30);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertGt(_lc(), RAY, "index accrued (unrealized yield exists)");

        // repay now FRONTS the grown collateral return from the reserve (no longer block-and-retry on unrealized
        // yield).
        uint256 owed = _repayAmountToken1(id, 5000e18);
        token1.mint(borrower, owed + 1e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: 5000e18,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _enableLending() internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
    }

    /// @notice Extends the double-count proof to the remaining callback-bearing ops named in the safety argument
    /// (borrow, repay). Each re-enters `lend` inside the op's own callback during a flash and must revert on the shared
    /// guard —
    /// the guard is load-bearing identically for all of swap/borrow/mint/repay (swap+mint are covered elsewhere).
    /// @notice Re-entering lend inside the BORROW collateral-pull callback during a flash reverts on the guard.
    function test_doubleCount_lendNestedInBorrowCallback_reverts() public {
        _enableLending();
        BorrowCallbackDoubleCount attacker = new BorrowCallbackDoubleCount(IUniPoolPair(address(pair)));
        // derive a valid liquidation tick for a token1 borrow owned by the attacker
        BorrowParams memory bp = _token1BorrowParams(address(attacker), 5000e18, 6);
        attacker.setBorrow(5000e18, bp.loanParams.liquidationTick);
        // fund + approve so ONLY the guard stops the nested lend (not a shortfall)
        token0.mint(address(attacker), 5_000_000e18);
        vm.prank(address(attacker));
        token0.approve(address(pair), type(uint256).max);

        vm.expectRevert(ReentrancyGuardReentrantCall.selector);
        attacker.flash(IUniPoolPair(address(pair)), address(token0), 5000e18);
    }

    /// @notice Re-entering lend inside the REPAY repayment callback during a flash reverts on the guard.
    function test_doubleCount_lendNestedInRepayCallback_reverts() public {
        _enableLending();
        RepayCallbackDoubleCount attacker = new RepayCallbackDoubleCount(IUniPoolPair(address(pair)));
        // the attacker owns a token1 loan (collateral token0); _openToken1Loan funds + approves it
        (LoanId id,) = _openToken1Loan(address(attacker), 5000e18, 6);
        uint128 amt = IUniPoolPair(address(pair)).getLoan(id).amount;
        attacker.setLoan(id, amt);

        vm.expectRevert(ReentrancyGuardReentrantCall.selector);
        attacker.flash(IUniPoolPair(address(pair)), address(token0), 5000e18);
    }
}
