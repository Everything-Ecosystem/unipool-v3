// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { stdError } from "forge-std/StdError.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanParams,
    Order,
    OrderCollectedData,
    OrderPlacedData,
    PairToken,
    RepayParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { RatioBasisModel } from "../utils/RatioBasisModel.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { FillHarnessBook, Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { Vm } from "forge-std/Vm.sol";
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract SpanCapacityModel is ICapacityModel {
    uint256 internal constant PER_TICK = 1e18;

    function grossBorrowCapacity(BorrowCapacityContext calldata ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        (tickCap_, rangeCap_) = (type(uint128).max, _span(ctx.rangeLower, ctx.rangeUpper));
    }

    function grossBorrowCapacityFor(BorrowCapacityContext calldata ctx, uint256, uint256)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        (tickCap_, rangeCap_) = (type(uint128).max, _span(ctx.rangeLower, ctx.rangeUpper));
    }

    function grossOrderCapacity(OrderCapacityContext calldata ctx)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        (tickCap_, rangeCap_) = (type(uint128).max, _span(ctx.rangeLower, ctx.rangeUpper));
    }

    function grossOrderCapacityFor(OrderCapacityContext calldata ctx, uint256, uint256)
        external
        pure
        returns (uint256 tickCap_, uint256 rangeCap_)
    {
        (tickCap_, rangeCap_) = (type(uint128).max, _span(ctx.rangeLower, ctx.rangeUpper));
    }

    function _span(int24 lower, int24 upper) internal pure returns (uint256 span_) {
        span_ = upper > lower ? uint256(int256(upper) - int256(lower)) * PER_TICK : 0;
    }
}

/// @title PARTIAL-CANCEL REVERT SURFACE — a read-only probe (no production file is touched).
/// @notice Enumerates, by execution, every gate a `cancelOrder(orderId, amount)` would still have to
/// pass, and pins for each whether it is SIZE-MONOTONE (⇒ a clamp is available) or SIZE-BLIND (⇒ it survives a
/// partial cancel at full magnitude).
contract UniPoolPairPartialCancelProbeTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    address internal maker2 = address(0x2A4E);

    address internal makerA = address(0xA1);

    address internal makerB = address(0xB1);

    struct PartialPlan {
        uint256 anchorNew;
        uint256 keptResting;
        uint256 sacrificed;
        uint256 normDiff;
        uint256 ceilOnBooked;
        uint256 ceilOnReconstructionDrop;
    }

    /// @notice The widest `entryFactor/remainingFactor` ratio the grid can ever present to a member: a member that
    /// joined a FRESH bucket (`entryFactor == RAY`, LimitOrder.sol:187) sitting at the factor floor every fill is
    /// clamped to keep (`MIN_ENTRY_FACTOR`, via {UniPoolPairExecMath._residualKeep}).
    uint256 internal constant WIDEST_RATIO = RAY / ExecMath.MIN_ENTRY_FACTOR;

    /// @notice One grid point's two candidate principal anchors, evaluated. Kept in a struct so the loop below
    /// stays off stack-too-deep (the tests compile with legacy codegen).
    struct Point {
        uint256 index;
        uint256 s;
        uint256 a;
        uint256 e;
        uint256 f;
        uint256 sNew;
        uint256 vNew;
        uint256 pCeil;
        uint256 pIndep;
        bool live;
    }

    uint128 internal constant SIZE = 50_000e18 + 123_456_789;

    uint128 internal constant PARTIAL_FILL = 5000e18 + 7_777_777;

    uint128 internal constant WHOLE_FILL = 3 * SIZE;

    uint256 internal constant SLICE = 1000e18 + 3_333_333;

    address internal stranger = address(0x57A6);

    uint256 internal constant PER_TICK = 1e18;

    uint24 internal constant TENTH_PERCENT = 1000;

    uint24 internal constant BASIS_POINT = 100;

    address internal outsider = address(0x5712);

    // --------------------------------------------------------------------------------------------------------
    // helpers
    // --------------------------------------------------------------------------------------------------------

    /// @dev A token1-SELL order (maker input = token1, output = token0), resting ABOVE spot.
    function _place1(address who, uint128 amount, int24 tick, bool lent) internal returns (uint256 id_) {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(false, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    /// @dev RFQ-fill the token1 wall at `tick` with `amountIn` token0 — a fill that never moves the spot.
    function _fill1(int24 tick, uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    /// @dev The token0 cost of buying `escrow1` token1 at the tick's static `B` (WAD coin0/coin1).
    function _wallCost(uint128 escrow1, int24 tick) internal pure returns (uint128 cost_) {
        cost_ = uint128(uint256(escrow1) * TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID) / 1e18);
    }

    /// @dev The order's still-resting three quantities, read with the PRODUCTION formulas.
    function _resting(uint256 orderId)
        internal
        view
        returns (uint256 shares_, uint256 principal_, uint256 growFirstValue_)
    {
        Order memory o = IUniPoolPairViews(address(pair)).getOrder(orderId);
        ExecBucket memory b = o.isLent
            ? IUniPoolPairViews(address(pair)).getExecBucket(o.tick, o.inputIsToken0)
            : IUniPoolPairViews(address(pair)).getExecBucketDead(o.tick, o.inputIsToken0);
        uint256 index = o.inputIsToken0 ? pair.ledger0().supplyIndex : pair.ledger1().supplyIndex;
        uint256 lag = b.scale - o.entryScale;
        shares_ = ExecMath._memberResting(o.inputShares, o.entryFactor, lag, b.remainingFactor);
        principal_ = ExecMath._memberResting(o.inputAmount, o.entryFactor, lag, b.remainingFactor);
        growFirstValue_ = !o.isLent
            ? principal_
            : ExecMath._memberResting(
                SupplyIndex._toUnderlying(o.inputShares, index), o.entryFactor, lag, b.remainingFactor
            );
    }

    function _lendBorrowFloorConfig(uint16 borrowLimitBps) internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setBorrowLimitBps(borrowLimitBps, ps);
    }

    // --------------------------------------------------------------------------------------------------------
    // A. the FILLED-LEG settlement backstop (UniPoolPairLimitOrder.sol:1067) — SIZE-BLIND
    // --------------------------------------------------------------------------------------------------------

    /// @notice A cancel force-settles the WHOLE accrued filled leg; its magnitude is the reward-debt delta, which no
    /// cancel size can shrink. So `require(returnedAmount_ == owed)` (LimitOrder.sol:1067) is reached at FULL size by
    /// a partial cancel of any fraction.
    function test_A1_cancelSettlesTheSameFilledLegAsAFullCollect() public {
        int24 tick = _spotTick() + 5;
        uint256 id = _place1(maker, 100e18, tick, false);
        _fill1(tick, _wallCost(100e18, tick) / 3);

        (, uint256 restingPrincipal,) = _resting(id);
        assertGt(restingPrincipal, 0, "the wall must be only PARTIALLY filled");
        assertLt(restingPrincipal, 100e18, "the wall must be partially FILLED");

        uint256 snap = vm.snapshotState();
        uint256 t0Before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.collectOrder(id, address(0));
        uint256 collectOnly = token0.balanceOf(maker) - t0Before;
        vm.revertToState(snap);

        t0Before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        uint256 cancelSettled = token0.balanceOf(maker) - t0Before;

        assertGt(collectOnly, 0, "the partial fill owes real output");
        assertEq(cancelSettled, collectOnly, "the cancel's OUTPUT leg is the whole filled leg, not a fraction of it");
    }

    /// @notice The one escape hatch: with nothing newly filled the settle short-circuits before the backstop
    /// (`makerFilledValue == 0 && fixedOutput == 0`, LimitOrder.sol:770-772), so the backstop is reachable on a
    /// partial cancel EXACTLY when the order carries un-collected fills.
    function test_A2_aFreshlyCollectedOrderSettlesZeroOnTheNextExit() public {
        int24 tick = _spotTick() + 5;
        uint256 id = _place1(maker, 100e18, tick, false);
        _fill1(tick, _wallCost(100e18, tick) / 3);

        vm.prank(maker);
        pair.collectOrder(id, address(0));

        uint256 t0Before = token0.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        assertEq(token0.balanceOf(maker) - t0Before, 0, "an already-settled order draws nothing from the fill pot");
    }

    // --------------------------------------------------------------------------------------------------------
    // B. the NON-LENT escrow gate (LimitOrder.sol:375-377) — SIZE-MONOTONE
    // --------------------------------------------------------------------------------------------------------

    /// @notice `require(orderEscrowPayoutBase(side) >= r.value)` takes no size argument: the base is a pure function
    /// of storage, read PRE-debit. It covers the FULL resting value, so it covers every fraction of it.
    function test_B1_nonLentGateCoversTheWholeSoItCoversAnySlice() public {
        int24 tick = _spotTick() + 5;
        uint256 idSmall = _place1(maker, 1e18, tick, false);
        uint256 idBig = _place1(maker2, 100e18, tick, false);

        uint256 baseBefore = pair.flipOrderEscrowBase(false);
        (, uint256 bigPrincipal,) = _resting(idBig);
        assertGe(baseBefore, bigPrincipal, "the non-lent base covers the WHOLE resting value");

        vm.prank(maker);
        pair.cancelOrder(idSmall, 0, false, address(0));
        assertGe(pair.flipOrderEscrowBase(false), bigPrincipal, "and still covers it after a co-resident member leaves");
    }

    // --------------------------------------------------------------------------------------------------------
    // C. the LENT CAPACITY gate (Claim.sol:228-230, LimitOrder.sol:386) — SIZE-MONOTONE
    // --------------------------------------------------------------------------------------------------------

    /// @notice At the two-bucket edge the SAME state blocks the big lent cancel and admits the small one: the gate is
    /// a SIZE gate, so a partial cancel clamped at {getLentExitCapacity} always passes.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_C1_capacityGateBlocksTheWholeButAdmitsTheSlice() public {
        _lendBorrowFloorConfig(100); // cap1 = 1% of reserve1 + 90% of the lent escrow

        int24 tick = _spotTick() + 5;
        uint256 idSmall = _place1(maker, 1e18, tick, true);
        uint256 idBig = _place1(maker2, 100e18, tick, true);

        uint256 cap = IUniPoolPairViews(address(pair)).getSideCap(false);
        uint256 target = cap - 50e18; // headroom h = 50e18 ∈ [0.9·1e18, 0.9·100e18)
        _borrowToken1(target);

        uint256 exitable = IUniPoolPairViews(address(pair)).getLentExitCapacity(false);
        emit log_named_uint("getLentExitCapacity(token1)", exitable);
        assertGe(exitable, 1e18, "the small order's principal is exitable");
        assertLt(exitable, 100e18, "the big order's principal is NOT");

        uint256 snap = vm.snapshotState();
        vm.prank(maker2);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.cancelOrder(idBig, 0, true, address(0));
        vm.revertToState(snap);

        vm.prank(maker);
        uint256 paid = pair.cancelOrder(idSmall, 0, false, address(0));
        assertGt(paid, 0, "the SAME state pays the small lent exit in full");
    }

    function _borrowToken1(uint256 amount) internal {
        uint256 remaining = amount;
        int16 offset = 3;
        while (remaining > 0) {
            uint128 chunk = uint128(FixedPointMathLib.min(remaining, 5000e18));
            _openToken1Loan(borrower, chunk, offset);
            remaining -= chunk;
            offset += 2;
        }
    }

    // --------------------------------------------------------------------------------------------------------
    // D. the FRONT gate (Claim.sol:92, via LimitOrder.sol:381-384) - SIZE-MONOTONE, but zero-ceiling is absolute
    // --------------------------------------------------------------------------------------------------------

    function _maxToken1Rates() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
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

    /// @dev Two lent token1 orders 1:100 in size, then a token1 borrow + a long accrual so the index grows.
    function _seasonedLentPair() internal returns (int24 tick, uint256 idSmall, uint256 idBig) {
        tick = _spotTick() + 5;
        idSmall = _place1(maker, 1e18, tick, true);
        idBig = _place1(maker2, 100e18, tick, true);
        _maxToken1Rates();
        _openToken1Loan(borrower, 50_000e18, 40);
        vm.warp(vm.getBlockTimestamp() + 10 days);
        pair.updateState();
        pair.stabilize();
        assertGt(pair.ledger1().supplyIndex, RAY, "the token1 index must have grown");
        (, uint256 loans1) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans1, 1, "the loan stays live: its interest is a receivable the front may draw on");
    }

    /// @notice The advance a lent cancel books is the GROWTH the exiting principal carries, so it scales with the
    /// slice: `require(fronted_ <= frontableCeiling(side))` is a SIZE gate and a clamp is available.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_D1_theFrontScalesWithTheExitingSlice() public {
        (, uint256 idSmall, uint256 idBig) = _seasonedLentPair();
        int256 frontBefore = IUniPoolPairViews(address(pair)).getFrontedYield(false);

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        pair.cancelOrder(idSmall, 0, false, address(0));
        int256 smallFront = int256(IUniPoolPairViews(address(pair)).getFrontedYield(false)) - frontBefore;
        vm.revertToState(snap);

        vm.prank(maker2);
        pair.cancelOrder(idBig, 0, false, address(0));
        int256 bigFront = int256(IUniPoolPairViews(address(pair)).getFrontedYield(false)) - frontBefore;

        emit log_named_int("front booked by the 1e18 lent cancel", smallFront);
        emit log_named_int("front booked by the 100e18 lent cancel", bigFront);
        assertGt(smallFront, int256(0), "the small lent exit books a leg at all");
        assertGt(bigFront, smallFront, "a bigger lent exit fronts strictly more");
        assertApproxEqRel(bigFront, smallFront * 100, 0.01e18, "the front is ~linear in the exiting principal");
    }

    /// @notice ...but when the envelope collapses the ceiling is ZERO, and then EVERY slice carrying nonzero growth
    /// reverts. Only a re-home (or a slice whose growth floors to 0) survives that regime.
    function test_D2_aZeroCeilingBlocksEverySlice() public {
        (, uint256 idSmall, uint256 idBig) = _seasonedLentPair();
        _lendBorrowFloorConfig(0); // cap1 collapses to the lent bucket alone; the envelope goes to zero

        vm.prank(maker2);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(idBig, 0, true, address(0));

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(idSmall, 0, true, address(0));
    }

    // --------------------------------------------------------------------------------------------------------
    // E. a share-basis cash leg vs the order's GROW-FIRST value
    // --------------------------------------------------------------------------------------------------------

    /// @notice A lent exit that prices a cash leg as `owed - _toUnderlying(shares, L)` assumes
    /// `owed == _toUnderlying(sharesOut, L)`. A cancel's `owed` is the GROW-FIRST reconstruction
    /// (LimitOrder.sol:355-361), which is NOT that quantity: it can sit BELOW it, and the subtraction then
    /// underflow-panics.
    function test_E1_growFirstValueCanSitBelowTheShareBasis() public {
        // a live triple: `inputShares` anchor, entryFactor, remainingFactor <= entryFactor, index L > RAY
        uint256 anchorShares = 367_803_142_701;
        uint256 entryFactor = 490_024_322_956_980_642_872_723_505;
        uint256 remainingFactor = 460_113_032_210_888_772_447_219_823;
        uint256 index = 1_210_454_331_274_798_954_330_220_482;

        assertGe(entryFactor, ExecMath.MIN_ENTRY_FACTOR, "entryFactor is in the admissible domain");
        assertLe(entryFactor, RAY, "entryFactor is in the admissible domain");
        assertLe(remainingFactor, entryFactor, "the factor only decays");
        assertGe(index, RAY, "the supply index is monotone up-only");

        // exactly what LimitOrder.sol:340-361 computes on a lent cancel
        uint256 restingShares = RatioBasisModel._objectResting(anchorShares, entryFactor, remainingFactor);
        uint256 growFirstValue = RatioBasisModel._objectResting(
            SupplyIndex._toUnderlying(anchorShares, index), entryFactor, remainingFactor
        );
        // exactly what Claim.sol:155 says `owed` is, and what Claim.sol:204/214 subtract
        uint256 shareBasis = SupplyIndex._toUnderlying(restingShares, index);

        emit log_named_uint("r.shares", restingShares);
        emit log_named_uint("r.value (grow-first, LimitOrder.sol:355)", growFirstValue);
        emit log_named_uint("toUnderlying(r.shares, L) (the share basis)", shareBasis);
        assertEq(shareBasis - growFirstValue, 1, "the share basis sits ONE WEI above the grow-first value");

        // a whole-stack-home cash leg is `owed - toUnderlying(sharesHome == sharesOut, L)`
        vm.expectRevert(stdError.arithmeticError);
        this.planCashLeg(growFirstValue, shareBasis);
    }

    /// @dev The share-basis cash leg in isolation (external so the panic is catchable).
    function planCashLeg(uint256 owed, uint256 homeValue) external pure returns (uint256 cash_) {
        cash_ = owed - homeValue;
    }

    /// @notice The same inversion, fuzzed over the live domain (`entryFactor >= MIN_ENTRY_FACTOR`, `rf <= ef`,
    /// `L >= RAY`): pins that NEITHER basis dominates, so `owed - _toUnderlying(sharesOut, L)` is not sign-safe.
    function testFuzz_E2_neitherBasisDominates(uint128 anchor, uint128 efSeed, uint128 rfSeed, uint128 lSeed)
        public
        pure
    {
        uint256 anchorQ = bound(uint256(anchor), 1e12, type(uint96).max);
        uint256 ef = bound(uint256(efSeed), ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 rf = bound(uint256(rfSeed), ExecMath.MIN_ENTRY_FACTOR, ef);
        uint256 l = bound(uint256(lSeed), RAY, 1000 * RAY);

        uint256 rShares = RatioBasisModel._objectResting(anchorQ, ef, rf);
        uint256 grow = RatioBasisModel._objectResting(SupplyIndex._toUnderlying(anchorQ, l), ef, rf);
        uint256 shareBasis = SupplyIndex._toUnderlying(rShares, l);

        // both are reconstructions of the same real number; they may differ, and the ORDER of the difference is
        // exactly what decides whether Claim.sol:214 underflows
        uint256 gap = shareBasis > grow ? shareBasis - grow : grow - shareBasis;
        assertLe(gap, l / RAY + 2, "the two bases stay within reconstruction dust of each other");
    }

    // --------------------------------------------------------------------------------------------------------
    // F. the MASS-CLOSED (version-mismatch) branch — nothing rests, so nothing can be partialled
    // --------------------------------------------------------------------------------------------------------

    function test_F1_massClosedOrderHasZeroResting() public {
        int24 tick = _spotTick() + 5;
        uint256 id = _place1(maker, 100e18, tick, false);
        _fill1(tick, _wallCost(100e18, tick) * 2);

        Order memory o = IUniPoolPairViews(address(pair)).getOrder(id);
        assertTrue(
            o.bucketVersion != IUniPoolPairViews(address(pair)).getExecTickVersionDead(tick, false),
            "the wall must have mass-closed"
        );

        uint256 t1Before = token1.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, false, address(0));
        assertEq(cancelled, 0, "a mass-closed order has NO resting leg for a partial to bite");
        assertEq(token1.balanceOf(maker) - t1Before, 0, "and returns no input principal");
    }

    // --------------------------------------------------------------------------------------------------------
    // G. bucket.count and the empty-bucket TOTAL RESET (LimitOrder.sol:524-545)
    // --------------------------------------------------------------------------------------------------------

    /// @notice The reset is gated on `count == 0`. A partial cancel must not decrement `count` (the maker stays a
    /// member), which makes the reset — and its `remainingFactor = 0` — structurally unreachable on that path.
    function test_G1_resetFiresOnlyWhenTheLastMemberLeaves() public {
        int24 tick = _spotTick() + 5;
        uint256 idA = _place1(maker, 10e18, tick, false);
        uint256 idB = _place1(maker2, 10e18, tick, false);
        _fill1(tick, _wallCost(20e18, tick) / 4);

        assertEq(IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false).count, 2, "two members");

        vm.prank(maker);
        pair.cancelOrder(idA, 0, false, address(0));
        ExecBucket memory mid = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertEq(mid.count, 1, "one member left");
        assertGt(mid.remainingFactor, 0, "a surviving member keeps the factor alive - NO total reset");

        vm.prank(maker2);
        pair.cancelOrder(idB, 0, false, address(0));
        ExecBucket memory end = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertEq(end.count, 0, "no member left");
        assertEq(end.remainingFactor, 0, "the total reset fired only at count == 0");
    }

    // --------------------------------------------------------------------------------------------------------
    // H. the MIN-ORDER floor: a gate placement has and cancel does not
    // --------------------------------------------------------------------------------------------------------

    function test_H1_theFloorGatesEntryButNeverExit() public {
        (, uint128 minTokenAmount1) = IUniPoolPairViews(address(pair)).getMinTokenAmounts();
        assertGt(minTokenAmount1, 0, "the floor is live");

        int24 tick = _spotTick() + 5;
        token1.mint(maker, minTokenAmount1);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrderTracked(false, tick, minTokenAmount1 - 1, false, address(0));
        (uint256 id,) = pair.placeOrderTracked(false, tick, minTokenAmount1, false, address(0));
        vm.stopPrank();

        // and the exit consults NO floor: the whole floor-sized order leaves in one call
        vm.prank(maker);
        assertEq(
            pair.cancelOrder(id, 0, false, address(0)), minTokenAmount1, "cancel has no minimum-remainder gate today"
        );
    }

    /// @notice The fill path ALREADY leaves resting principal below the placement floor, so "remainder >=
    /// minTokenAmount" is not an invariant of a resting order - imposing it on a partial cancel is a NEW revert class,
    /// not the
    /// restoration of an existing one.
    function test_H2_fillsAlreadyLeaveSubFloorResting() public {
        (, uint128 minTokenAmount1) = IUniPoolPairViews(address(pair)).getMinTokenAmounts();
        int24 tick = _spotTick() + 5;
        uint256 idFloor = _place1(maker, minTokenAmount1, tick, false); // a member sitting exactly ON the floor
        _place1(maker2, 100e18, tick, false); // and a big co-resident so the wall keeps a fat residual

        _fill1(tick, _wallCost(50e18, tick)); // ~half the wall, pro-rata across both members

        (, uint256 restingPrincipal,) = _resting(idFloor);
        assertGt(restingPrincipal, 0, "the floor-sized order is still alive");
        assertLt(restingPrincipal, minTokenAmount1, "and rests BELOW the placement floor already");

        vm.prank(maker);
        assertEq(
            pair.cancelOrder(idFloor, 0, false, address(0)),
            restingPrincipal,
            "the sub-floor remainder still exits in one call"
        );
    }

    // --------------------------------------------------------------------------------------------------------
    // I. liquidity positions - DISJOINT from the lent branch
    // --------------------------------------------------------------------------------------------------------

    function test_I1_liquidityPositionNeverJoinsTheLentBucket() public {
        int24 tick = _spotTick() + 5;
        _place1(maker, 10e18, tick, true);
        ExecBucket memory lentBefore = IUniPoolPairViews(address(pair)).getExecBucket(tick, false);

        token1.mint(maker2, 10e18);
        vm.startPrank(maker2);
        token1.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, 0, 10e18, 0, address(0));
        vm.stopPrank();

        ExecBucket memory lentAfter = IUniPoolPairViews(address(pair)).getExecBucket(tick, false);
        assertEq(lentAfter.orderNormShares, lentBefore.orderNormShares, "the lent bucket's shares are untouched");
        assertEq(lentAfter.count, lentBefore.count, "the lent bucket's members are untouched");
        assertEq(lentAfter.potNorm, 0, "no pot in the lent bucket");
        assertGt(IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false).potNorm, 0, "the pot is dead escrow");
    }

    // --------------------------------------------------------------------------------------------------------
    // J. the anchor rewrite itself - no NEW checked-cast revert
    // --------------------------------------------------------------------------------------------------------

    /// @notice Re-anchoring to the RESULTANT (`newAnchor = newResting * entryFactor / remainingFactor`) can never
    /// exceed the frozen anchor it replaces, so the uint128 `Order.inputShares` / `Order.inputAmount` fields cannot
    /// overflow on a partial cancel - the rewrite adds no checked-cast revert of its own.
    function testFuzz_J1_theReanchoredAnchorNeverExceedsTheOldOne(
        uint128 anchor,
        uint128 efSeed,
        uint128 rfSeed,
        uint256 keepBps
    ) public pure {
        uint256 a = bound(uint256(anchor), 1, type(uint128).max);
        uint256 ef = bound(uint256(efSeed), ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 rf = bound(uint256(rfSeed), ExecMath.MIN_ENTRY_FACTOR, ef);
        uint256 keep = bound(keepBps, 0, 10_000);

        uint256 resting = RatioBasisModel._objectResting(a, ef, rf);
        uint256 newResting = resting * keep / 10_000; // whatever slice the maker keeps
        uint256 newAnchor = FixedPointMathLib.fullMulDivUp(newResting, ef, rf); // the resultant-first inverse, UP

        assertLe(newAnchor, a, "the re-anchored quantity fits where the frozen anchor already fit");
        assertLe(
            RatioBasisModel._objectResting(newAnchor, ef, rf), resting, "and never re-values above the old resting"
        );
    }

    function _placeT1(address who, uint128 amount, int24 tick, bool lent)
        internal
        returns (uint256 id, uint128 rested)
    {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (id, rested) = pair.placeOrderTracked(false, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _fillT1(uint128 amountIn, int24 tick) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _lentOn1() internal {
        vm.prank(address(factory));
        pair.setLendFactor(false, 10_000);
    }

    function _plan(uint256 anchor, uint256 e, uint256 f, uint256 booked) internal pure returns (PartialPlan memory p) {
        uint256 resting = RatioBasisModel._objectResting(anchor, e, f);
        p.anchorNew = (resting - booked).fullMulDiv(e, f);
        p.keptResting = RatioBasisModel._objectResting(p.anchorNew, e, f);
        p.sacrificed = (resting - booked) - p.keptResting;
        p.normDiff = ExecMath._normalize(anchor, e) - ExecMath._normalize(p.anchorNew, e);
        p.ceilOnBooked = booked.fullMulDivUp(RAY, f);
        p.ceilOnReconstructionDrop = (resting - p.keptResting).fullMulDivUp(RAY, f);
    }

    function test_wholeCancel_deadBucket_perFieldBasis() public {
        int24 tick = _spotTick() + 5;
        (uint256 idA,) = _placeT1(makerA, 40e18, tick, false);
        _placeT1(makerB, 60e18, tick, false);
        _fillT1(20e18, tick);

        ExecBucket memory pre = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertGt(pre.remainingFactor, 0, "fill must be partial");
        assertLt(pre.remainingFactor, RAY, "fill must have consumed something");
        Order memory o = IUniPoolPairViews(address(pair)).getOrder(idA);
        assertGe(o.entryFactor, pre.remainingFactor, "entryFactor >= remainingFactor");

        uint256 rPrincipal =
            ExecMath._memberResting(o.inputAmount, o.entryFactor, pre.scale - o.entryScale, pre.remainingFactor);
        Ledger memory l1pre = pair.ledger1();

        vm.prank(makerA);
        pair.cancelOrder(idA, 0, false, address(0));

        ExecBucket memory post = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        Ledger memory l1post = pair.ledger1();

        assertEq(
            pre.orderFixedNorm - post.orderFixedNorm,
            ExecMath._normalize(o.inputAmount, o.entryFactor),
            "orderFixedNorm sheds the WHOLE registered norm at the FROZEN entry factor"
        );
        assertEq(pre.filledYieldValue - post.filledYieldValue, rPrincipal, "filledYieldValue is the custody mirror");
        assertEq(l1pre.orderBalance - l1post.orderBalance, rPrincipal, "orderBalance debit is principal-exact");
        assertEq(post.remainingFactor, pre.remainingFactor, "a cancel must NOT move the shared factor");
        assertEq(post.orderNormShares, 0, "the dead sub-bucket never carries shares");
        assertEq(post.restingShares, 0, "the dead sub-bucket never carries shares");
        assertEq(pre.count - post.count, 1, "count sheds exactly the exiting member");
        assertEq(post.count, 1, "co-resident still resting");
        assertGt(post.orderFixedNorm, 0, "the total reset did NOT fire: its gate is count == 0");
        assertLt(post.outputOwed, pre.outputOwed, "the exiting maker's reserved slice settled before the removal");
        assertGt(post.outputOwed, 0, "the co-resident's reserved slice survives the removal");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_wholeCancel_lentBucket_shareAggregateShedsTheRegisteredNorm() public {
        _lentOn1();
        _openToken1Loan(borrower, 20_000e18, 6);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertGt(pair.ledger1().supplyIndex, RAY, "token1 index must have grown");

        int24 tick = _spotTick() + 5;
        (uint256 idA,) = _placeT1(makerA, 40e18, tick, true);
        _placeT1(makerB, 60e18, tick, true);
        _fillT1(20e18, tick);

        ExecBucket memory pre = IUniPoolPairViews(address(pair)).getExecBucket(tick, false);
        assertGt(pre.remainingFactor, 0, "lent fill must be partial");
        assertLt(pre.remainingFactor, RAY, "lent fill must have consumed something");
        Order memory o = IUniPoolPairViews(address(pair)).getOrder(idA);
        assertGe(o.entryFactor, pre.remainingFactor, "entryFactor >= remainingFactor");
        assertLt(o.inputShares, o.inputAmount, "L > RAY: the share anchor sits BELOW the raw anchor");

        uint256 rShares =
            ExecMath._memberResting(o.inputShares, o.entryFactor, pre.scale - o.entryScale, pre.remainingFactor);
        uint256 rPrincipal =
            ExecMath._memberResting(o.inputAmount, o.entryFactor, pre.scale - o.entryScale, pre.remainingFactor);
        Ledger memory l1pre = pair.ledger1();

        vm.prank(makerA);
        pair.cancelOrder(idA, 0, false, address(0));

        ExecBucket memory post = IUniPoolPairViews(address(pair)).getExecBucket(tick, false);
        Ledger memory l1post = pair.ledger1();

        assertEq(
            pre.orderNormShares - post.orderNormShares,
            ExecMath._normalize(o.inputShares, o.entryFactor),
            "orderNormShares sheds the WHOLE registered share norm: the principal pool's discipline, not a reconstruction"
        );
        assertEq(pre.restingShares - post.restingShares, rShares, "restingShares is the exact share ledger");
        assertEq(l1pre.totalSupplyShares - l1post.totalSupplyShares, rShares, "totalSupplyShares in lockstep");
        assertEq(
            pre.orderYieldPrincipalNorm - post.orderYieldPrincipalNorm,
            ExecMath._normalize(o.inputAmount, o.entryFactor),
            "orderYieldPrincipalNorm sheds the WHOLE registered norm"
        );
        assertEq(l1pre.lentOrderTotal - l1post.lentOrderTotal, rPrincipal, "lentOrderTotal sheds the resting principal");
        assertEq(post.remainingFactor, pre.remainingFactor, "a cancel must NOT move the shared factor");
        assertEq(pre.count - post.count, 1, "count sheds exactly the exiting member");
        assertGt(post.orderNormShares, 0, "the total reset did NOT fire: its gate is count == 0");
    }

    function testFuzz_registeredNormDifference_telescopes(uint128 anchor0, uint128 factorSeed, uint256 walk) public {
        uint256 e = bound(uint256(factorSeed), ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 a = bound(uint256(anchor0), 1, type(uint96).max);
        uint256 placed = ExecMath._normalize(a, e);

        uint256 removed;
        for (uint256 i = 0; i < 6; ++i) {
            uint256 next = bound(uint256(keccak256(abi.encode(walk, i))), 0, a);
            removed += ExecMath._normalize(a, e) - ExecMath._normalize(next, e);
            a = next;
        }
        removed += ExecMath._normalize(a, e);

        assertEq(removed, placed, "partials + whole exit == placement, exactly");
    }

    function test_normalizeOfDelta_leavesPhantomNorm() public {
        uint256 e = 3e26;
        uint256 a = 3;
        uint256 placed = ExecMath._normalize(a, e);

        uint256 removedDelta;
        for (uint256 i = 0; i < 3; ++i) {
            removedDelta += ExecMath._normalize(1, e);
        }
        assertLt(removedDelta, placed, "norm-of-delta under-removes: phantom norm survives the last exit");
        assertEq(placed - removedDelta, 1, "one wei of phantom per floored step");

        uint256 k = 40;
        uint256 phantom = ExecMath._normalize(k, e) - k * ExecMath._normalize(1, e);
        emit log_named_uint("phantom norm after 40 one-unit partials (norm wei)", phantom);
        assertGe(phantom, 13, "phantom accumulates with the partial count");
    }

    function testFuzz_anchorRounding(uint128 keptSeed, uint128 eSeed, uint128 fSeed) public pure {
        uint256 e = bound(uint256(eSeed), ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 f = bound(uint256(fSeed), 1, e);
        uint256 kept = bound(uint256(keptSeed), 1, type(uint64).max);

        uint256 up = kept.fullMulDivUp(e, f);
        uint256 down = kept.fullMulDiv(e, f);
        assertEq(RatioBasisModel._objectResting(up, e, f), kept, "UP re-anchor reconstructs the kept resting exactly");
        uint256 got = RatioBasisModel._objectResting(down, e, f);
        assertLe(got, kept, "DOWN re-anchor never over-credits");
        assertGe(got + 1, kept, "DOWN re-anchor gives up at most one unit");
    }

    function testFuzz_atFullFactor_partialIsWeiExact(uint128 anchorSeed, uint128 eSeed, uint256 wantSeed) public pure {
        uint256 e = bound(uint256(eSeed), ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 a = bound(uint256(anchorSeed), 2, type(uint96).max);
        uint256 booked = bound(wantSeed, 1, a - 1);

        PartialPlan memory p = _plan(a, e, e, booked);
        assertEq(p.anchorNew, a - booked, "the anchor moves by exactly the booked amount");
        assertEq(p.sacrificed, 0, "no re-anchor sacrifice at the full factor");
        assertApproxEqAbs(p.normDiff, p.ceilOnBooked, 1, "the two candidate decrements agree to one norm wei");
    }

    function testFuzz_normDifference_coversTheBookedLedgerMove(
        uint128 anchorSeed,
        uint128 eSeed,
        uint128 fSeed,
        uint256 wantSeed
    ) public pure {
        uint256 e = bound(uint256(eSeed), ExecMath.MIN_ENTRY_FACTOR, RAY);
        uint256 f = bound(uint256(fSeed), 1, e);
        uint256 a = bound(uint256(anchorSeed), 1, type(uint96).max);
        uint256 resting = RatioBasisModel._objectResting(a, e, f);
        vm.assume(resting > 1);
        uint256 booked = bound(wantSeed, 1, resting - 1);

        PartialPlan memory p = _plan(a, e, f, booked);
        assertGe(p.normDiff + 1, p.ceilOnBooked, "the registered difference is at most 1 wei short of the bound");
        assertLe(p.keptResting, resting - booked, "the re-anchor never hands back more than the maker kept");
        assertLe(p.sacrificed, 1, "the DOWN re-anchor sacrifices at most one resting unit");
    }

    function test_ceilExcess_isOneWeiOnTheBookedMoveAndOneUnitOnTheReconstructionDrop() public {
        uint256 checked;
        uint256 bindsBooked;
        uint256 maxExcessBooked;
        uint256 bindsDrop;
        uint256 maxExcessDrop;
        for (uint256 ei = 0; ei < 12; ++ei) {
            uint256 e = RAY / (3 + ei * 7);
            for (uint256 fi = 1; fi < 12; ++fi) {
                uint256 f = e / (1 + fi) + fi;
                if (f == 0 || f > e) continue;
                for (uint256 ai = 1; ai < 24; ++ai) {
                    uint256 a = 1e18 * ai + ai * 7 + 1;
                    uint256 resting = RatioBasisModel._objectResting(a, e, f);
                    if (resting < 4) continue;
                    for (uint256 wi = 1; wi < 4; ++wi) {
                        uint256 booked = resting / (1 + wi) + wi;
                        if (booked == 0 || booked >= resting) continue;
                        ++checked;
                        PartialPlan memory p = _plan(a, e, f, booked);
                        if (p.ceilOnBooked > p.normDiff) {
                            ++bindsBooked;
                            uint256 x = p.ceilOnBooked - p.normDiff;
                            if (x > maxExcessBooked) maxExcessBooked = x;
                        }
                        if (p.ceilOnReconstructionDrop > p.normDiff) {
                            ++bindsDrop;
                            uint256 y = p.ceilOnReconstructionDrop - p.normDiff;
                            if (y > maxExcessDrop) maxExcessDrop = y;
                        }
                    }
                }
            }
        }
        emit log_named_uint("grid points checked", checked);
        emit log_named_uint("belt binds when the BOOKED move is the basis", bindsBooked);
        emit log_named_uint("largest excess on the BOOKED basis (norm wei)", maxExcessBooked);
        emit log_named_uint("belt binds when the RECONSTRUCTION DROP is the basis", bindsDrop);
        emit log_named_uint("largest excess on the DROP basis (norm wei)", maxExcessDrop);
        assertGt(checked, 100, "the grid must actually cover something");
        assertLe(maxExcessBooked, 1, "booked basis: the max() belt costs at most one norm wei");
        assertGt(maxExcessDrop, 1, "drop basis: the belt costs a whole resting unit, which is why it is wrong");
    }

    function test_rawRatioScaling_isInertOnlyBelowOneShareQuantum() public {
        uint256 l = 11e26;
        uint256 a = 1000e18;
        uint256 s = SupplyIndex._toShares(a, l);
        assertLt(s, a, "L > RAY: fewer shares than raw");
        assertLe(SupplyIndex._toUnderlying(s, l), a, "share-exact placement never over-credits");

        uint256 s1 = s.fullMulDivUp(a - 1, a);
        assertEq(s1, s, "1 wei: the raw-ratio scaling is INERT");
        assertEq(SupplyIndex._toUnderlying(s, l) - SupplyIndex._toUnderlying(s1, l), 0, "and pays exactly zero");

        uint256 s2 = s.fullMulDivUp(a - 2, a);
        assertLt(s2, s, "2 wei: the anchor DOES move");

        uint256 s10 = s.fullMulDivUp(a - 100e18, a);
        assertApproxEqAbs(s10, s * 9 / 10, 2, "the anchor tracks the requested fraction");
        uint256 paid = SupplyIndex._toUnderlying(s, l) - SupplyIndex._toUnderlying(s10, l);
        assertApproxEqAbs(paid, 100e18, 4, "and the maker is paid ~10% of the position");
        emit log_named_uint("paid on a 10% raw-ratio partial (wei)", paid);

        uint256 threshold;
        while (s.fullMulDivUp(a - threshold - 1, a) == s) {
            ++threshold;
        }
        emit log_named_uint("largest INERT withdrawal at L = 1.1 RAY (wei)", threshold);
        assertEq(threshold, 1, "inertness is confined to sub-quantum requests");
    }

    function test_resultantDrivenConstruction_movesTheAnchorAndExposesTheDustGate() public {
        uint256 l = 11e26;
        uint256 e = RAY;
        uint256 f = RAY / 2;
        uint256 a = 1000e18;
        uint256 s = SupplyIndex._toShares(a, l);

        uint256 restingShares = RatioBasisModel._objectResting(s, e, f);
        uint256 restingValue = RatioBasisModel._objectResting(SupplyIndex._toUnderlying(s, l), e, f);
        emit log_named_uint("resting shares", restingShares);
        emit log_named_uint("resting value (grow-first)", restingValue);

        assertEq(SupplyIndex._toShares(1, l), 0, "a 1-wei request resolves to ZERO shares: the gate must reject it");

        PartialPlan memory p = _plan(s, e, f, restingShares / 2);
        assertLt(p.anchorNew, s, "the share anchor actually moves");
        assertApproxEqAbs(p.anchorNew, s / 2, 4, "and moves by the requested fraction");
        uint256 valueOut =
            restingValue - RatioBasisModel._objectResting(SupplyIndex._toUnderlying(p.anchorNew, l), e, f);
        emit log_named_uint("value paid on a half partial (wei)", valueOut);
        assertApproxEqAbs(valueOut, restingValue / 2, 8, "grow-first at BOTH anchors telescopes to half the value");
        assertGt(valueOut, restingShares / 2, "the grown value dominates the share count it redeems");
    }

    /* ─────────────────────── B2. the floor the remainder must clear
    ─────────────────────── */

    /// @notice B2 — the min-order floor on the REMAINDER keeps a partial cancel's survivor at least a minimum
    /// placement, which still reads a whole unit at the factor floor on an 18-decimal grid; a remainder gated on the
    /// booked amount alone (`booked >= 1`) would rest zero at any depleted factor and settle as filled.
    function test_B2_theRemainderFloorIsWhatKeepsMemberKeepSound() public {
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 index = pair.ledger1().supplyIndex;
        // the weakest LENT member the grid admits, exactly as Sweep.sol:295-296 sizes it
        uint256 qmin = FixedPointMathLib.max(1, SupplyIndex._toShares(min1, index));

        // it survives the widest ratio the grid can ever present
        assertGe(
            ExecMath._memberResting(qmin, RAY, 0, ExecMath.MIN_ENTRY_FACTOR),
            1,
            "the weakest ADMISSIBLE member must never floor to zero"
        );
        // a `booked >= 1` gate leaves an anchor of one quantum. It floors to zero at any live factor pair.
        assertEq(
            ExecMath._memberResting(1, RAY, 0, ExecMath.MIN_ENTRY_FACTOR),
            0,
            "a one-quantum remainder rests ZERO at the factor floor"
        );

        emit log_named_uint("minTokenAmount1 (raw)", min1);
        emit log_named_uint("weakest admissible member (shares)", qmin);
        emit log_named_uint("widest ef/rf ratio the grid can present", WIDEST_RATIO);
        emit log_named_uint("headroom the placement gate buys (x)", qmin / WIDEST_RATIO);
    }

    /// @notice B2b — the same premise, LIVE: on an 18-decimal grid a member placed at exactly the floor keeps
    /// resting >= 1 through the hardest fills the sweep will take, the factor floor alone holding it.
    function test_B2b_liveFloorMemberNeverRestsZeroWhileTheBucketRests() public {
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        int24 tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + 5;

        // a floor-sized member co-resident with a deep wall: the member the aggregate keep would happily floor
        _placeToken1(maker, min1, tick);
        _placeToken1(taker, 60e18, tick);

        Order memory o = IUniPoolPairViews(address(pair)).getOrder(1);
        assertEq(o.inputAmount, min1, "the floor-sized member is order 1");

        uint256 rounds;
        for (uint256 i; i < 6; ++i) {
            ExecBucket memory b = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
            if (b.remainingFactor == 0) break;
            _fillToken1Wall(tick, uint128(20e18 / (1 << i)));
            b = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
            if (b.remainingFactor == 0) break;
            ++rounds;
            (uint256 resting,,) = pair.memberResting(1);
            assertGe(resting, 1, "a floor-sized member floored to ZERO while its bucket still rests");
        }
        assertGt(rounds, 2, "no partial fill landed - the walk proved nothing");
        emit log_named_uint("partial fills survived with the floor member still resting", rounds);
    }

    function _placeToken1(address who, uint128 amount, int24 tick) internal {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _fillToken1Wall(int24 tick, uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    /* ─────────────────────── B3. the two anchors must move as ONE ratio
    ─────────────────────── */

    /// @notice B3 — the residual anchor pairing. The SHARE anchor is forced (ceil re-values the kept resting
    /// exactly); the PRINCIPAL anchor is the open question, and it decides whether a partial mints a front with no
    /// escrow behind it.
    /// @dev LimitOrder.sol:345-353 states the rule the pairing has to keep: an exit's `r.value` may exceed
    /// `r.principal` only by REAL index growth. Any excess beyond that is "a reconstruction artifact with no escrow
    /// behind it, and the lent branch routes it into `frontedYield` — which reverts outright on a pair with no
    /// borrows, where `frontableCeiling` is 0". Measured at a STATIC index, where real growth is zero by
    /// construction (`inputAmount == toUnderlying(inputShares, L)`, LimitOrder.sol:90-94), the artifact is the whole
    /// of `value - principal`.
    function testFuzz_B3_onlyTheCeilRatioPairingNeverMintsAnArtifact(
        uint256 sSeed,
        uint256 eSeed,
        uint256 fSeed,
        uint256 cutSeed,
        uint256 lSeed
    ) public {
        Point memory pt;
        pt.index = bound(lSeed, RAY, 5 * RAY);
        pt.s = bound(sSeed, 1e15, 1e26);
        pt.a = SupplyIndex._toUnderlying(pt.s, pt.index); // share-exact placement, LimitOrder.sol:90-94
        vm.assume(pt.a > 0 && pt.a <= type(uint128).max);
        pt.e = bound(eSeed, ExecMath.MIN_ENTRY_FACTOR, RAY);
        pt.f = bound(fSeed, ExecMath.MIN_ENTRY_FACTOR, pt.e);

        uint256 rs = RatioBasisModel._objectResting(pt.s, pt.e, pt.f);
        uint256 rp = RatioBasisModel._objectResting(pt.a, pt.e, pt.f);
        vm.assume(rs >= 4 && rp >= 4);
        uint256 cut = bound(cutSeed, 1, rs - 1);
        uint256 kept = rs - cut;
        vm.assume(kept > 0);

        // the SHARE anchor: ceil is the exact inverse of `_objectResting`, always
        pt.sNew = FixedPointMathLib.min(pt.s, kept.fullMulDivUp(pt.e, pt.f));
        assertEq(
            RatioBasisModel._objectResting(pt.sNew, pt.e, pt.f),
            kept,
            "ceil re-anchor must re-value the kept resting EXACTLY"
        );

        pt.vNew = RatioBasisModel._objectResting(SupplyIndex._toUnderlying(pt.sNew, pt.index), pt.e, pt.f);
        pt.pCeil =
            RatioBasisModel._objectResting(FixedPointMathLib.min(pt.a, pt.a.fullMulDivUp(pt.sNew, pt.s)), pt.e, pt.f);
        uint256 keptP = rp - rp.fullMulDiv(cut, rs); // the principal leg cut PRO-RATA, its OWN inverse
        pt.pIndep =
            RatioBasisModel._objectResting(FixedPointMathLib.min(pt.a, keptP.fullMulDivUp(pt.e, pt.f)), pt.e, pt.f);

        // UP on the same ratio can never leave the value above the principal: the artifact is never minted
        assertLe(pt.vNew, pt.pCeil, "ceil-ratio pairing minted an un-escrowed front");
        // DOWN on the same ratio is the mirror image: it ALWAYS mints one, bounded but never zero-safe
        assertGe(
            pt.vNew,
            RatioBasisModel._objectResting(pt.a.fullMulDiv(pt.sNew, pt.s), pt.e, pt.f),
            "floor-ratio pairing is the artifact direction"
        );
        // two independent inverses are unanchored: they drift in BOTH directions
        emit log_named_int("artifact under the independent-ceil pairing (wei)", int256(pt.vNew) - int256(pt.pIndep));
    }

    function _point(uint256 i) internal pure returns (Point memory pt) {
        pt.index = RAY + (uint256(keccak256(abi.encode("L", i))) % (4 * RAY));
        pt.s = 1e18 + (uint256(keccak256(abi.encode("S", i))) % 1e24);
        pt.a = SupplyIndex._toUnderlying(pt.s, pt.index);
        pt.e = ExecMath.MIN_ENTRY_FACTOR + (uint256(keccak256(abi.encode("E", i))) % (RAY - ExecMath.MIN_ENTRY_FACTOR));
        pt.f = ExecMath.MIN_ENTRY_FACTOR
            + (uint256(keccak256(abi.encode("F", i))) % (pt.e - ExecMath.MIN_ENTRY_FACTOR + 1));
        uint256 rs = RatioBasisModel._objectResting(pt.s, pt.e, pt.f);
        uint256 rp = RatioBasisModel._objectResting(pt.a, pt.e, pt.f);
        if (rs < 8 || rp < 8) return pt;
        uint256 cut = 1 + (uint256(keccak256(abi.encode("C", i))) % (rs - 1));
        uint256 kept = rs - cut;
        if (kept == 0) return pt;
        pt.live = true;
        pt.sNew = FixedPointMathLib.min(pt.s, kept.fullMulDivUp(pt.e, pt.f));
        pt.vNew = RatioBasisModel._objectResting(SupplyIndex._toUnderlying(pt.sNew, pt.index), pt.e, pt.f);
        pt.pCeil =
            RatioBasisModel._objectResting(FixedPointMathLib.min(pt.a, pt.a.fullMulDivUp(pt.sNew, pt.s)), pt.e, pt.f);
        uint256 keptP = rp - rp.fullMulDiv(cut, rs); // the principal leg cut PRO-RATA, its OWN inverse
        pt.pIndep =
            RatioBasisModel._objectResting(FixedPointMathLib.min(pt.a, keptP.fullMulDivUp(pt.e, pt.f)), pt.e, pt.f);
    }

    /// @notice B3b - the independent-inverse pairing really does cross into the artifact direction (what B3 can
    /// only log), pinned as a count over a deterministic grid; the single-ratio UP pairing never crosses on the
    /// SAME points.
    function test_B3b_independentInversesMintArtifactsTheSingleRatioNeverDoes() public {
        uint256 artifacts;
        uint256 samples;
        for (uint256 i = 1; i < 400; ++i) {
            Point memory pt = _point(i);
            if (!pt.live) continue;
            ++samples;
            assertLe(pt.vNew, pt.pCeil, "ceil-ratio pairing minted an un-escrowed front");
            if (pt.vNew > pt.pIndep) ++artifacts;
        }
        assertGt(samples, 100, "grid too thin to conclude");
        assertGt(artifacts, 0, "independent-inverse pairing never crossed - re-check the grid");
        emit log_named_uint("independent-ceil points that mint an un-escrowed front", artifacts);
        emit log_named_uint("of grid points", samples);
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _place(address who, int24 tick, bool isLent) internal returns (uint256 id_) {
        token0.mint(who, SIZE);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, tick, SIZE, isLent, address(0));
        vm.stopPrank();
    }

    function _fill(int24 tick, uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _collect(uint256 id) internal {
        vm.prank(maker);
        pair.collectOrder(id, address(0));
    }

    function _cancel(uint256 id, uint256 amountOut) internal {
        vm.prank(maker);
        pair.cancelOrder(id, amountOut, true, address(0));
    }

    function _record(uint256 id) internal view returns (bytes32 record_) {
        record_ = _views().getOrderBatch(id | OrderBook.ORDER);
    }

    function _log(bytes32 selector) internal returns (Vm.Log memory log_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) {
                log_ = logs[i];
                ++found;
            }
        }
        assertEq(found, 1, "one event of the kind");
    }

    function _seasoned(int24 tick, bool isLent) internal returns (uint256 id_) {
        _place(stranger, tick, isLent);
        _fill(tick, PARTIAL_FILL);
        id_ = _place(maker, tick, isLent);
        assertEq(_record(id_), keccak256(OrderBook.batchOf(address(pair), id_)), "the record hashes the detail");
        Order memory order = _views().getOrder(id_);
        assertEq(order.owner, maker, "the entry holds the owner");
        assertTrue(order.inputAmount != 0, "the entry holds the principal");
        assertTrue(order.yieldAccEntry != 0, "the entry holds the accumulator");
        assertEq(order.inputShares != 0, isLent, "the entry holds shares exactly when lent");
    }

    function _assertCleared(uint256 id) internal view {
        assertEq(_record(id), bytes32(0), "the record of a batch with no open order is zero");
        Order memory empty;
        assertEq(
            keccak256(abi.encode(_views().getOrder(id))), keccak256(abi.encode(empty)), "the view reads an empty record"
        );
    }

    function _placedAcc(int24 tick, bool isLent) internal returns (uint256 acc_) {
        vm.recordLogs();
        uint256 id = _place(maker, tick, isLent);
        OrderPlacedData memory d = abi.decode(_log(IUniPoolPairCore.OrderPlaced.selector).data, (OrderPlacedData));
        ExecBucket memory bucket = isLent ? _views().getExecBucket(tick, true) : _views().getExecBucketDead(tick, true);
        acc_ = d.yieldAccEntry;
        assertEq(acc_, bucket.yieldFillAcc, "the joined sub-bucket's accumulator");
        assertEq(acc_, _views().getOrder(id).yieldAccEntry, "the stored snapshot");
    }

    function _assertSliceEmitsTheStoredAnchors(uint256 id) internal {
        vm.recordLogs();
        _cancel(id, SLICE);
        OrderCollectedData memory d =
            abi.decode(_log(IUniPoolPairCore.OrderCollected.selector).data, (OrderCollectedData));
        Order memory stored = _views().getOrder(id);
        assertFalse(d.pruned, "the slice keeps the order");
        assertEq(d.newInputAmount, stored.inputAmount, "the stored principal");
        assertEq(d.newInputShares, stored.inputShares, "the stored shares");
        assertEq(d.newEntryFactor, stored.entryFactor, "the stored factor");
        assertEq(d.newYieldAccEntry, stored.yieldAccEntry, "the stored accumulator");
    }

    function test_placeOrder_emitsTheBucketYieldAccumulator() public {
        int24 plainTick = _spotTick() - 3;
        int24 lentTick = plainTick - 1;
        assertEq(_placedAcc(plainTick, false), 0, "an unfilled plain sub-bucket");
        assertEq(_placedAcc(lentTick, true), 0, "an unfilled lent sub-bucket");
        _fill(plainTick, PARTIAL_FILL);
        _fill(lentTick, PARTIAL_FILL);
        assertGt(_placedAcc(plainTick, false), 0, "a filled plain sub-bucket");
        assertGt(_placedAcc(lentTick, true), 0, "a filled lent sub-bucket");
    }

    function test_collectOrder_deletesTheRecord() public {
        int24 plainTick = _spotTick() - 3;
        int24 lentTick = plainTick - 1;
        uint256 plain = _seasoned(plainTick, false);
        uint256 lent = _seasoned(lentTick, true);
        _fill(plainTick, WHOLE_FILL);
        _fill(lentTick, WHOLE_FILL);
        assertTrue(
            _views().getOrder(plain).bucketVersion != _views().getExecTickVersionDead(plainTick, true),
            "the plain sub-bucket was consumed whole"
        );
        assertTrue(
            _views().getOrder(lent).bucketVersion != _views().getExecTickVersion(lentTick, true),
            "the lent sub-bucket was consumed whole"
        );

        _collect(plain);
        _collect(lent);

        _assertCleared(plain);
        _assertCleared(lent);
    }

    function test_cancelOrder_deletesTheRecord() public {
        int24 plainTick = _spotTick() - 3;
        uint256 plain = _seasoned(plainTick, false);
        uint256 lent = _seasoned(plainTick - 1, true);

        _cancel(plain, 0);
        _cancel(lent, 0);

        _assertCleared(plain);
        _assertCleared(lent);
    }

    function test_cancelOrder_sliceRewritesTheAnchorsOfItsOwnLeg() public {
        int24 plainTick = _spotTick() - 3;
        uint256 plain = _seasoned(plainTick, false);
        uint256 lent = _seasoned(plainTick - 1, true);
        uint128 lentShares = _views().getOrder(lent).inputShares;

        _assertSliceEmitsTheStoredAnchors(plain);
        _assertSliceEmitsTheStoredAnchors(lent);

        assertEq(_views().getOrder(plain).inputShares, 0, "a plain slice keeps no shares");
        uint128 keptShares = _views().getOrder(lent).inputShares;
        assertGt(keptShares, 0, "a lent slice keeps shares");
        assertLt(keptShares, lentShares, "a lent slice lowers its shares");
    }

    function test_setTickRangeSize_revertsWhenNotConfigurator() public {
        bytes32 role = factory.CONFIGURATOR_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, outsider, role)
        );
        vm.prank(outsider);
        factory.setTickRangeSize(25, _pairs());
        assertEq(_rangeSize(_views()), DefaultPairConfig.TICK_RANGE_SIZE, "a refused call leaves the range size");
    }

    function test_setTickRangeSize_revertsWhenTheCallerIsNotTheFactory() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setTickRangeSize(25);
        vm.prank(outsider);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setTickRangeSize(25);
    }

    function test_setTickRangeSize_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setTickRangeSize(25, new IUniPoolPair[](0));
    }

    function test_setTickRangeSize_revertsOnAZeroSize() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.setTickRangeSize(0, _pairs());
        assertEq(_rangeSize(_views()), DefaultPairConfig.TICK_RANGE_SIZE, "a refused call leaves the range size");
    }

    function test_setTickRangeSize_revertsAboveTheLargestSize() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.setTickRangeSize(TickMath.MAX_RANGE_SIZE + 1, _pairs());
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.setTickRangeSize(type(uint16).max, _pairs());
        assertEq(_rangeSize(_views()), DefaultPairConfig.TICK_RANGE_SIZE, "a refused call leaves the range size");
    }

    function test_setTickRangeSize_takesBothBounds() public {
        factory.setTickRangeSize(1, _pairs());
        assertEq(_rangeSize(_views()), 1, "smallest");
        factory.setTickRangeSize(TickMath.MAX_RANGE_SIZE, _pairs());
        assertEq(_rangeSize(_views()), TickMath.MAX_RANGE_SIZE, "largest");
    }

    function test_setTickRangeSize_emitsTickRangeSizeUpdated() public {
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.TickRangeSizeUpdated(25);
        factory.setTickRangeSize(25, _pairs());
        assertEq(
            IUniPoolPairCore.TickRangeSizeUpdated.selector, keccak256("TickRangeSizeUpdated(uint16)"), "event signature"
        );
    }

    function test_setTickRangeSize_keepsTheRestOfTheGrid() public {
        (uint64 lnBase, int24 minTick, int24 maxTick,) = _views().getTickGrid();
        uint256 priceBefore = _views().calcPriceAtTick(1234, RAY, RAY, false);

        factory.setTickRangeSize(77, _pairs());

        (uint64 lnBaseAfter, int24 minTickAfter, int24 maxTickAfter, uint16 rangeSizeAfter) = _views().getTickGrid();
        assertEq(lnBaseAfter, lnBase, "lnBase");
        assertEq(lnBaseAfter, OnePercentGrid.LN_BASE, "lnBase is the 1% grid's");
        assertEq(minTickAfter, minTick, "minTick");
        assertEq(maxTickAfter, maxTick, "maxTick");
        assertEq(rangeSizeAfter, 77, "rangeSize");
        assertEq(_views().calcPriceAtTick(1234, RAY, RAY, false), priceBefore, "a tick keeps its price");
        assertEq(factory.getPairTier(address(pair)), _tier(), "the pair keeps its tier");
    }

    function testFuzz_setTickRangeSize_writesOnlyTheRangeSize(uint16 size, uint32 elapsed) public {
        size = uint16(bound(size, 1, TickMath.MAX_RANGE_SIZE));
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 0, 30 days));
        pair.updateState();
        factory.pause(PairConstants.PAUSE_SWAP, _pairs());
        uint256 clock = _views().getLastUpdateTimestamp();

        factory.setTickRangeSize(size, _pairs());

        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = _views().getTickGrid();
        assertEq(lnBase, OnePercentGrid.LN_BASE, "lnBase");
        assertEq(minTick, OnePercentGrid.MIN_TICK, "minTick");
        assertEq(maxTick, OnePercentGrid.MAX_TICK, "maxTick");
        assertEq(rangeSize, size, "rangeSize");
        _assertGrid(_views(), TickMath._withRangeSize(OnePercentGrid.GRID, size));
        assertEq(_views().getLastUpdateTimestamp(), clock, "the accrual clock shares the slot and is kept");
        assertEq(_views().getPausedMask(), PairConstants.PAUSE_SWAP, "the pause mask shares the slot and is kept");
    }

    function test_setTickRangeSize_setsABatchOfPairsOfDifferentTiers() public {
        token0.mint(owner, 4_000_000e18);
        token1.mint(owner, 2_000_000e18);
        (IUniPoolPair tenth,) =
            createOpenPair(factory, address(token0), address(token1), TENTH_PERCENT, 2_000_000e18, 1_000_000e18, lp);
        (IUniPoolPair basisPoint,) =
            createOpenPair(factory, address(token0), address(token1), BASIS_POINT, 2_000_000e18, 1_000_000e18, lp);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](3);
        (pairs[0], pairs[1], pairs[2]) = (_views(), tenth, basisPoint);

        factory.setTickRangeSize(50, pairs);

        _assertGrid(_views(), TickMath._buildGrid(OnePercentGrid.LN_BASE, 50));
        _assertGrid(tenth, TickMath._buildGrid(999_500_333_083_533, 50));
        _assertGrid(basisPoint, TickMath._buildGrid(99_995_000_333_308, 50));
        assertEq(factory.getPairTier(address(tenth)), TENTH_PERCENT, "0.1% tier");
        assertEq(factory.getPairTier(address(basisPoint)), BASIS_POINT, "0.01% tier");

        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.setTickRangeSize(0, pairs);
        _assertGrid(tenth, TickMath._buildGrid(999_500_333_083_533, 50));
    }

    function test_setTickRangeSize_movesTheRangeABorrowIsCountedIn() public {
        _useSpanModel();
        (LoanId above,) = _borrowToken1At(1012, 2e18);
        (LoanId below,) = _borrowToken1At(997, 3e18);
        assertTrue(_views().getIsLoanActive(above) && _views().getIsLoanActive(below), "both loans rest");

        assertEq(_borrowRangeLeg(1000), 10 * PER_TICK, "size 10: [1000, 1010) holds neither loan");
        factory.setTickRangeSize(25, _pairs());
        assertEq(_borrowRangeLeg(1000), 25 * PER_TICK - 2e18, "size 25: [1000, 1025) holds the loan at 1012");
        factory.setTickRangeSize(7, _pairs());
        assertEq(_borrowRangeLeg(1000), 7 * PER_TICK - 3e18, "size 7: [994, 1001) holds the loan at 997");
        factory.setTickRangeSize(1, _pairs());
        assertEq(_borrowRangeLeg(1000), PER_TICK, "size 1: [1000, 1001) holds neither loan");
        assertEq(_borrowRangeLeg(1012), 0, "size 1: the tick of the 2-token loan is over its one-tick cap");
        factory.setTickRangeSize(TickMath.MAX_RANGE_SIZE, _pairs());
        assertEq(_borrowRangeLeg(1000), 255 * PER_TICK - 5e18, "size 255: [765, 1020) holds both loans");
    }

    function test_setTickRangeSize_movesTheRangeABorrowIsCountedInBelowTickZero() public {
        _useSpanModel();
        _borrowToken0At(-37, 2e18);

        assertEq(_token0RangeLeg(-40), 10 * PER_TICK - 2e18, "size 10: [-40, -30) holds the loan at -37");
        factory.setTickRangeSize(7, _pairs());
        assertEq(_token0RangeLeg(-40), 7 * PER_TICK - 2e18, "size 7: [-42, -35) holds the loan at -37");
        factory.setTickRangeSize(3, _pairs());
        assertEq(_token0RangeLeg(-40), 3 * PER_TICK, "size 3: [-42, -39) does not hold the loan at -37");
        factory.setTickRangeSize(1, _pairs());
        assertEq(_token0RangeLeg(-40), PER_TICK, "size 1: [-40, -39)");
    }

    function test_setTickRangeSize_movesTheRangeALentOrderIsCountedIn() public {
        _useSpanModel();
        uint128 near = _placeLentBid(42, 2e18);
        uint128 far = _placeLentBid(27, 3e18);

        assertEq(_lentRangeLeg(30), 10 * PER_TICK, "size 10: [30, 40) holds neither order");
        factory.setTickRangeSize(25, _pairs());
        assertEq(_lentRangeLeg(30), 25 * PER_TICK - near - far, "size 25: [25, 50) holds both orders");
        factory.setTickRangeSize(7, _pairs());
        assertEq(_lentRangeLeg(30), 7 * PER_TICK, "size 7: [28, 35) holds neither order");
        factory.setTickRangeSize(4, _pairs());
        assertEq(_lentRangeLeg(27), 4 * PER_TICK - far, "size 4: [24, 28) holds the order at 27");
        factory.setTickRangeSize(1, _pairs());
        assertEq(_lentRangeLeg(42), 0, "size 1: the tick of the 2-token order is over its one-tick cap");
    }

    function test_setTickRangeSize_aRangeOverItsCapRefusesNewBorrowsAndLeavesItsLoansOpen() public {
        factory.setTickRangeSize(TickMath.MAX_RANGE_SIZE, _pairs());
        BorrowParams memory params = _token1BorrowParams(borrower, 0, 30);
        int24 tick = params.loanParams.liquidationTick;
        (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(tick, false);
        assertLt(onTick, inRange, "precondition: the wide range admits more than its one tick");
        uint128 amount = uint128(onTick * 3 / 4);
        (LoanId id,) = _borrowToken1At(tick, amount);

        factory.setTickRangeSize(1, _pairs());

        (onTick, inRange) = _views().getAvailableBorrow(tick, false);
        assertGt(onTick, 0, "the tick itself still has room");
        assertEq(inRange, 0, "the one-tick range already holds more than its cap");
        uint128 more = uint128(onTick / 2);
        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, false, tick, more, 0)
        );
        pair.borrow(_borrowParams(false, tick, more));
        assertTrue(_views().getIsLoanActive(id), "the loan over the cap stays open");

        factory.setTickRangeSize(TickMath.MAX_RANGE_SIZE, _pairs());
        (, inRange) = _views().getAvailableBorrow(tick, false);
        assertGt(inRange, more, "the wide range has room again");
        vm.prank(borrower);
        pair.borrowTracked(_borrowParams(false, tick, more));

        factory.setTickRangeSize(1, _pairs());
        vm.startPrank(borrower);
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
        assertFalse(_views().getIsLoanActive(id), "a loan of a range over its cap repays");
    }

    function _useSpanModel() internal {
        factory.setCapacityModel(address(new SpanCapacityModel()), _pairs());
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _rangeSize(IUniPoolPair target) internal view returns (uint16 rangeSize_) {
        (,,, rangeSize_) = target.getTickGrid();
    }

    function _assertGrid(IUniPoolPair target, TickGrid grid) internal view {
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = target.getTickGrid();
        assertEq(lnBase, TickMath._lnBase(grid), "lnBase");
        assertEq(minTick, TickMath._minTick(grid), "minTick");
        assertEq(maxTick, TickMath._maxTick(grid), "maxTick");
        assertEq(rangeSize, TickMath._rangeSize(grid), "rangeSize");
    }

    function _borrowRangeLeg(int24 tick) internal view returns (uint256 inRange_) {
        (, inRange_) = _views().getAvailableBorrow(tick, false);
    }

    function _token0RangeLeg(int24 tick) internal view returns (uint256 inRange_) {
        (, inRange_) = _views().getAvailableBorrow(tick, true);
    }

    function _lentRangeLeg(int24 tick) internal view returns (uint256 inRange_) {
        (, inRange_) = _views().getAvailableLentOrder(tick, true);
    }

    function _borrowParams(bool isToken0, int24 tick, uint128 amount)
        internal
        view
        returns (BorrowParams memory params_)
    {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _borrowToken1At(int24 tick, uint128 amount) internal returns (LoanId id_, uint128 collateral_) {
        token0.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (id_, collateral_) = pair.borrowTracked(_borrowParams(false, tick, amount));
        vm.stopPrank();
    }

    function _borrowToken0At(int24 tick, uint128 amount) internal {
        token1.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(_borrowParams(true, tick, amount));
        vm.stopPrank();
    }

    function _placeLentBid(int24 tick, uint128 amount) internal returns (uint128 rested_) {
        token0.mint(maker, amount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (, rested_) = pair.placeOrderTracked(true, tick, amount, true, address(0));
        vm.stopPrank();
    }
}
