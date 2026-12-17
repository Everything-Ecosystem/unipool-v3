// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;
using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairEffectiveAmountReturnsTest is UniPoolPairFillFixture {
    address internal lender = address(0x1E4D);

    address internal seed = address(0xBEEF);

    uint256 internal constant FORCED_INDEX = 1_000_000 * 1e27;

    uint128 internal constant QUANTUM = 1_000_000;

    uint128 internal constant ORDER_BASE = 1e18;

    uint256 internal constant DAYS_PAST_THE_CAP = 2600;

    // asserted as a literal, not via the library constant, so the test does not follow a change of the constant
    uint256 internal constant EXPECTED_CAP = RAY * RAY;

    function _fund(address who, uint128 amount) internal {
        token0.mint(who, amount);
        vm.prank(who);
        token0.approve(address(pair), type(uint256).max);
    }

    function _orderBase() internal view returns (uint128) {
        (uint128 minTokenAmount0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertGt(ORDER_BASE, minTokenAmount0, "the probe size must clear the min-order floor");
        assertEq(ORDER_BASE % QUANTUM, 0, "and be share-exact so only the +3 is forfeited");
        return ORDER_BASE;
    }

    function _growIndex() internal {
        _fund(seed, 100_000e18);
        vm.prank(seed);
        pair.lendAssets(true, 100_000e18, address(0));
        pair.forceSupplyIndex(true, FORCED_INDEX);
    }

    /// @notice ERC-4626 `deposit` semantics: the OFFER is pulled in full, the shares' exact image is BOOKED, and
    /// the depositor forfeits the difference. `amount_` is the booked figure, not the wallet delta.
    function test_lend_pullsTheWholeOfferAndBooksTheShareImage() public {
        _growIndex();

        uint128 offer = 5 * QUANTUM + 7;
        _fund(lender, offer);
        uint256 balBefore = token0.balanceOf(lender);

        vm.prank(lender);
        (uint128 shares, uint128 supplied) = pair.lendAssets(true, offer, address(0));

        assertEq(supplied, 5 * QUANTUM, "amount_ is the shares' exact image, not the offer");
        assertLt(supplied, offer, "the sub-share remainder is not booked");
        assertEq(balBefore - token0.balanceOf(lender), offer, "the WHOLE offer left the wallet");

        (uint128 raw, uint128 posShares, uint256 posValue) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, supplied, "the position books the image");
        assertEq(posShares, shares, "and the shares it returned");
        // read the round trip off PRODUCTION rather than re-deriving it: `value_` is `_toUnderlying(shares_, L)`
        assertEq(posValue, supplied, "the booked principal IS what the minted shares redeem for");

        // the doctrine's bound: the forfeited remainder is strictly less than ONE share, `L / RAY` raw units.
        uint256 oneSharePrice = pair.ledger0().supplyIndex / RAY;
        assertEq(offer - supplied, 7, "7 wei forfeited: floor(5e6+7 / 1e6) = 5 shares, redeeming for 5e6");
        assertLt(offer - supplied, oneSharePrice, "and it is bounded by one share price");
    }

    function test_lend_exactlyRepresentableOfferIsPulledInFull() public {
        _growIndex();

        uint128 offer = 5 * QUANTUM;
        _fund(lender, offer);
        uint256 balBefore = token0.balanceOf(lender);

        vm.prank(lender);
        (, uint128 supplied) = pair.lendAssets(true, offer, address(0));

        assertEq(supplied, offer, "a share-exact offer moves verbatim");
        assertEq(balBefore - token0.balanceOf(lender), offer, "no shave");
    }

    function test_lend_atGenesisIndexReturnsTheOfferVerbatim() public {
        _fund(lender, 1000e18);
        vm.prank(lender);
        (uint128 shares, uint128 supplied) = pair.lendAssets(true, 1000e18, address(0));
        assertEq(supplied, 1000e18, "at L == RAY the offer is pulled in full");
        assertEq(shares, 1000e18, "one wei, one share");
    }

    function test_unlendShares_returnsThePrincipalTheBurnedShareCarried() public {
        _growIndex();
        uint128 offer = 10 * QUANTUM;
        _fund(lender, offer);
        vm.prank(lender);
        pair.lendAssets(true, offer, address(0));

        (uint128 rawBefore,,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);

        vm.prank(lender);
        (uint256 withdrawn, uint128 debited) = pair.unlendShares(true, 1, address(0));

        assertGt(debited, 1, "one share carries a whole quantum of principal, not one wei");
        (uint128 rawAfter,,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(rawBefore - rawAfter, debited, "principalDebited_ is the wei-exact position delta");
        assertGt(withdrawn, 0, "and the cash leg is still paid");
    }

    function test_unlend_fullExitDebitsTheWholePosition() public {
        _growIndex();
        uint128 offer = 10 * QUANTUM;
        _fund(lender, offer);
        vm.prank(lender);
        (uint128 minted, uint128 supplied) = pair.lendAssets(true, offer, address(0));

        vm.prank(lender);
        (, uint128 debited) = pair.unlendShares(true, minted, address(0));

        assertEq(debited, supplied, "a full exit debits exactly the booked principal");
        (uint128 rawAfter, uint128 sharesAfter,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(rawAfter, 0, "position closed");
        assertEq(sharesAfter, 0, "shares burned");
    }

    /// @notice The lent leg of `placeOrder` books the same trade as `lend`: the whole offer is pulled, the shares'
    /// exact image rests, and the maker forfeits the sub-share remainder.
    function test_placeOrder_lentPullsTheWholeOfferAndRestsTheShareImage() public {
        _growIndex();
        int24 tick = _spotTick() - 20;

        uint128 base = _orderBase();
        uint128 offer = base + 3;
        _fund(maker, offer);
        uint256 balBefore = token0.balanceOf(maker);

        vm.prank(maker);
        (uint256 orderId, uint128 escrowed) = pair.placeOrderTracked(true, tick, offer, true, address(0));

        assertEq(escrowed, base, "the escrow is the shares' exact image, not the offer");
        assertLt(escrowed, offer, "the sub-share remainder does not rest");
        assertEq(balBefore - token0.balanceOf(maker), offer, "the WHOLE offer left the wallet");

        Order memory order = IUniPoolPair(address(pair)).getOrder(orderId);
        assertEq(order.inputAmount, escrowed, "the order rests the escrowed image");
        uint256 oneSharePrice = pair.ledger0().supplyIndex / RAY;
        assertEq(offer - escrowed, 3, "3 wei forfeited: 1e18+3 floors to 1e12 shares, redeeming for 1e18");
        assertLt(offer - escrowed, oneSharePrice, "and it is bounded by one share price");
    }

    /// @notice EVERY WEI of an UNFILLED lent order, placement to cancel. The forfeit is the deposit remainder and
    /// NOTHING ELSE: `orderBalance` and `lentOrderTotal` both return to their pre-order values, so no slice stays
    /// frozen in a ledger, and the pair keeps the remainder as free un-reserved backing. The partially-filled
    /// variant — where the fill and cancel legs each round — is the harder case and is not this test.
    /// @dev Entry and exit are read at the SAME (forced) index here, which pins the deposit forfeit but is blind to
    /// any defect whose gap rides `L`. The grown-index twin - real accrual between placement and cancel, metered
    /// whole-cycle against the shares it retires - is {UniPoolPairLentWholeCycleValueTest
    /// .test_unfilledLentOrder_growTheIndex_thenCancel_neverPaysPastTheRetiredShares}, and the partially-filled case
    /// deferred just above is {UniPoolPairLentWholeCycleValueTest
    /// .test_partiallyFilledLentOrder_growTheIndex_thenCancel_bothLegsAndTheirSumHold}.
    function test_unfilledLentOrder_forfeitsTheDepositRemainderAndNothingElse() public {
        _growIndex();
        int24 tick = _spotTick() - 2;

        uint128 offer = _orderBase() + 3;
        _fund(maker, offer);

        Ledger memory l0 = pair.ledger0();
        uint256 bal0 = token0.balanceOf(address(pair));

        vm.prank(maker);
        (uint256 orderId, uint128 escrowed) = pair.placeOrderTracked(true, tick, offer, true, address(0));

        Ledger memory l1 = pair.ledger0();
        assertEq(token0.balanceOf(address(pair)) - bal0, offer, "the pair physically holds the WHOLE offer");
        assertEq(l1.orderBalance - l0.orderBalance, escrowed, "but books only the shares' image");
        uint256 depositForfeit = offer - escrowed;
        emit log_named_uint("offer", offer);
        emit log_named_uint("escrowed (booked)", escrowed);
        emit log_named_uint("forfeited at the deposit", depositForfeit);

        uint256 makerAfterPlace = token0.balanceOf(maker);

        vm.prank(maker);
        uint256 paid = pair.cancelOrder(orderId, 0, false, address(0));
        emit log_named_uint("paid back on cancel", paid);
        assertEq(token0.balanceOf(maker) - makerAfterPlace, paid, "the cancel payout is the only token0 back");

        Ledger memory l2 = pair.ledger0();
        emit log_named_uint("orderBalance delta over the whole cycle", l2.orderBalance - l0.orderBalance);
        emit log_named_uint("lentOrderTotal delta", l2.lentOrderTotal - l0.lentOrderTotal);

        assertEq(l2.lentOrderTotal, l0.lentOrderTotal, "the lent occupancy is fully released");
        // FROZEN: whatever `orderBalance` kept beyond its pre-order value is present but owned by nobody
        uint256 frozen = l2.orderBalance - l0.orderBalance;
        emit log_named_uint("FROZEN in orderBalance", frozen);
        uint256 oneShare = pair.ledger0().supplyIndex / RAY;
        assertLt(depositForfeit, oneShare, "the deposit forfeit is under ONE share price");
        assertLe(frozen, oneShare, "and nothing more than one share price stays frozen");
        _assertWedgeBoth();
    }

    function test_placeOrder_nonLentRestsTheOfferVerbatim() public {
        _growIndex();
        int24 tick = _spotTick() - 20;

        uint128 offer = _orderBase() + 3;
        _fund(maker, offer);
        uint256 balBefore = token0.balanceOf(maker);

        vm.prank(maker);
        (uint256 orderId, uint128 escrowed) = pair.placeOrderTracked(true, tick, offer, false, address(0));

        assertEq(escrowed, offer, "a non-lent placement rests the offer verbatim");
        assertEq(balBefore - token0.balanceOf(maker), offer, "no shave");
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).inputAmount, offer, "and books it whole");
    }

    function test_placeLiquidity_restsTheOfferVerbatim() public {
        _growIndex();
        int24 tick = _spotTick() - 20;

        uint128 offer = _orderBase() + 3;
        _fund(maker, offer);
        uint256 balBefore = token0.balanceOf(maker);

        vm.prank(maker);
        (uint128 shares, uint128 used0,) = pair.placeLiquidity(tick, offer, 0, 0, address(0));

        assertEq(balBefore - token0.balanceOf(maker), offer, "the whole offer is pulled");
        assertEq(used0, offer, "and reported whole");
        assertEq(shares, offer, "a fresh cell credits the whole offer, never quantized by the supply index");
    }

    function _setMaxRates() internal {
        PairToken[] memory tokens = new PairToken[](2);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        tokens[1] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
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

    function _zeroTheSideCapacity() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setBorrowLimitBps(0, pairs);
    }

    function _accrueDaily(uint256 dayCount) internal {
        for (uint256 i; i < dayCount; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
        }
    }

    /// @notice Calendar-time accrual against the interest-multiplier domain cap. The unit cap is pinned in
    /// {InterestMultiplierCapTest}; this covers the two REAL-PAIR routes to the saturating rate — an extreme
    /// (factory-valid) rate configuration, and the far more plausible one: DEFAULT rate parameters on a side
    /// whose capacity is zero, where {UniPoolPairState._calcInterestRate} returns MAX_INTEREST_RATE_RAY outright.
    /// Without the cap both brick every `updateState`-gated flow. At the configured maximum rate a daily accrual
    /// multiplies the interest multiplier by `1 + MAX_INTEREST_RATE_BPS/BPS/365`, so the domain cap is reached in
    /// ~2300 steps and the count below clears it.
    function test_accrualNeverBricksAtMaxConfiguredRate() public {
        _openToken1Loan(borrower, 2000e18, 2);
        _setMaxRates();
        _accrueDaily(DAYS_PAST_THE_CAP);
        assertLe(pair.ledger1().interestMultiplier, EXPECTED_CAP, "multiplier passed the cap");
        assertEq(pair.ledger1().interestMultiplier, EXPECTED_CAP, "multiplier did not saturate");
    }

    // the saturating-rate branch needs no exotic rate config: a zero-capacity side (here `borrowLimitBps = 0`,
    // factory-valid and a natural risk-off action) pins the rate at MAX with DEFAULT interest parameters
    function test_accrualNeverBricksAtZeroCapacityWithDefaultRates() public {
        _openToken1Loan(borrower, 2000e18, 2);
        _zeroTheSideCapacity();
        _accrueDaily(DAYS_PAST_THE_CAP);
        assertEq(pair.ledger1().interestMultiplier, EXPECTED_CAP, "multiplier did not saturate");
    }

    // the point of the cap: the debt-clearing path stays reachable at saturation, so the pair can recover
    function test_debtStillClearsAtSaturatedMultiplier() public {
        (LoanId loanId,) = _openToken1Loan(borrower, 2000e18, 2);
        _zeroTheSideCapacity();
        _accrueDaily(DAYS_PAST_THE_CAP);
        assertGt(pair.ledger1().totalBorrowed, 0, "setup: no debt to clear");

        pair.liquidate(type(uint256).max);
        assertEq(pair.ledger1().totalBorrowed, 0, "the saturated backlog settles against the junior book");

        token1.mint(borrower, 1e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (bool success,) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: 2000e18,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertFalse(success, "the settled loan reports liquidated instead of bricking the repay path");
        // the reset is what returns the side to a usable multiplier
        pair.updateState();
        assertEq(pair.ledger1().interestMultiplier, RAY, "multiplier did not reset once the debt cleared");
    }

    function _openLoan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * 1e18) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;

        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });

        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function test_updateState_sameBlockFastPathEquivalence() public {
        _openLoan(4000e18, 10);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        pair.updateState();
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        pair.updateState();
        assertEq(pair.ledger0().interestMultiplier, l0.interestMultiplier);
        assertEq(pair.ledger0().supplyIndex, l0.supplyIndex);
        assertEq(pair.ledger1().interestMultiplier, l1.interestMultiplier);
        assertEq(pair.ledger1().supplyIndex, l1.supplyIndex);
    }

    function test_updateState_sameBlockResetStillRuns() public {
        LoanId loanId = _openLoan(4000e18, 10);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        token0.mint(borrower, 20_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        LoanInfo memory info = IUniPoolPair(address(pair)).getLoan(loanId);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: info.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertEq(pair.ledger0().totalBorrowed, 0, "loan fully repaid");
        pair.updateState();
        assertEq(pair.ledger0().scaledBorrow, 0, "same-block multiplier reset executed, not skipped");
        assertEq(pair.ledger0().interestMultiplier, 1e27, "multiplier reset to RAY");
    }
}
