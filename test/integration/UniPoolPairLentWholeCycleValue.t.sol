// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket, FillTickParams, LoanId, LoanInfo, Order, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { RatioBasisModel } from "../utils/RatioBasisModel.sol";
import { UniPoolPairLentValueMeter } from "./UniPoolPairLentValueMeter.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @title Every LENT exit, metered whole-cycle with the supply index GROWN BETWEEN ENTRY AND EXIT.
/// @notice One test per exit path, all on the same instrument ({UniPoolPairLentValueMeter}): admit at one index,
/// grow the index by REAL accrual (borrow / warp / repay, so the growth arrives as cash the exit can actually be
/// paid from), then exit and compare what physically LEFT the pair against what the retired shares were worth.
/// At `L == RAY` the conversions are the identity and none of this can fail; at a static seasoned `L` a defect
/// whose gap rides `L` cancels between admission and exit. Only the grown-index whole cycle sees them.
contract UniPoolPairLentWholeCycleValueTest is UniPoolPairLentValueMeter {
    address internal lender = address(0x1E4D);
    address internal filler = address(0xF177);

    /* ─────────────────────────────── (a) lend → grow
    → unlend ─────────────────────────────── */

    /// @notice FULL exit. The whole cycle — pull, a real accrual year, payout — never leaves the pool behind: the
    /// deposit pulls at least what its floored share credit is worth, and the withdrawal pays at most what the
    /// burned shares redeem for.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lend_growTheIndex_thenUnlendInFull_neverPaysPastTheRetiredShares() public {
        _growToken0Index(100_000e18, 365 days, 20_000); // season: L > RAY, so the admission floor actually bites
        uint256 lAtLend = pair.ledger0().supplyIndex;
        assertGt(lAtLend, RAY, "setup: the token0 supply index is strictly above RAY at admission");

        ValueMeter memory m = _meterOpen(true);

        uint128 offer = 40_000e18 + 7; // deliberately not a whole multiple of the share price
        token0.mint(lender, offer);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        (uint128 shares, uint128 booked) = pair.lendAssets(true, offer, address(0));
        vm.stopPrank();

        Window memory wIn = _meterClose(m, "lend");
        assertEq(wIn.rawOut, -int256(uint256(offer)), "the WHOLE offer entered the pair");
        assertEq(wIn.sharesBurned, -int256(uint256(shares)), "and exactly the returned shares were minted");
        assertGe(wIn.delta, 0, "ENTRY: the pool received at least what the credited shares are worth");

        _growToken0Index(120_000e18, 365 days, 20_000); // the growth phase, deliberately NOT metered
        _meterMark(m);
        uint256 lAtUnlend = pair.ledger0().supplyIndex;
        assertGt(lAtUnlend, lAtLend, "the index grew BETWEEN entry and exit: the axis all three false claims missed");

        vm.prank(lender);
        (uint256 withdrawn, uint128 debited) = pair.unlendShares(true, shares, address(0));
        Window memory wOut = _meterClose(m, "unlend (full)");

        assertEq(debited, booked, "a full exit debits exactly the booked principal");
        assertEq(wOut.rawOut, int256(withdrawn), "the payout is the only token0 that left");
        assertEq(wOut.sharesBurned, int256(uint256(shares)), "and it retired the position's whole share claim");
        assertGt(withdrawn, booked, "the exit paid REAL yield: the grown value strictly exceeds the principal");
        assertEq(
            withdrawn, SupplyIndex._toUnderlying(shares, lAtUnlend), "it paid exactly what the shares redeem for now"
        );
        assertGe(wOut.delta, 0, "EXIT: the payout never exceeds the retired shares' worth");

        (uint128 rawAfter, uint128 sharesAfter,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(rawAfter, 0, "position closed");
        assertEq(sharesAfter, 0, "shares burned");
        _assertMeterSound(m, 2, "lend/unlend full");
        _assertWedgeBoth();
    }

    /// @notice PARTIAL exit. The ceil-rounded share burn is what makes the partial safe: it retires at least the
    /// proportional claim, so the cash leg is covered at the grown index too.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lend_growTheIndex_thenUnlendPartially_neverPaysPastTheRetiredShares() public {
        _growToken0Index(100_000e18, 365 days, 20_000);

        ValueMeter memory m = _meterOpen(true);
        uint128 offer = 40_000e18 + 7;
        token0.mint(lender, offer);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        (uint128 shares, uint128 booked) = pair.lendAssets(true, offer, address(0));
        vm.stopPrank();
        _meterClose(m, "lend");

        _growToken0Index(120_000e18, 365 days, 20_000);
        _meterMark(m);
        uint256 lAtUnlend = pair.ledger0().supplyIndex;

        uint128 thirdShares = uint128((uint256(booked / 3) * shares + booked - 1) / booked);
        vm.prank(lender);
        (uint256 withdrawn, uint128 debited) = pair.unlendShares(true, thirdShares, address(0));
        Window memory w1 = _meterClose(m, "unlend (first third)");
        assertGe(debited, booked / 3, "the principal debit follows the ceil-rounded share burn");
        assertGe(w1.delta, 0, "EXIT 1: the payout never exceeds the retired shares' worth");
        assertEq(w1.rawOut, int256(withdrawn), "the payout is the only token0 that left");

        // the remainder, same index, same rule — the second exit cannot be funded by the first one's rounding
        (uint128 rawMid, uint128 sharesMid,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertGt(rawMid, 0, "the position survives the partial exit");
        vm.prank(lender);
        (uint256 withdrawn2,) = pair.unlendShares(true, sharesMid, address(0));
        Window memory w2 = _meterClose(m, "unlend (remainder)");
        assertGe(w2.delta, 0, "EXIT 2: the payout never exceeds the retired shares' worth");

        assertEq(uint256(w1.sharesBurned) + uint256(w2.sharesBurned), shares, "the two exits retired the whole claim");
        assertLe(
            withdrawn + withdrawn2,
            SupplyIndex._toUnderlying(shares, lAtUnlend),
            "and paid at most what the whole claim redeems for; splitting the exit buys the owner nothing"
        );
        assertEq(sharesMid, shares - uint128(uint256(w1.sharesBurned)), "the position's shares track the burns");
        _assertMeterSound(m, 3, "lend/unlend partial");
        _assertWedgeBoth();
    }

    /* ──────────────────── (b) placeOrder lent → grow → cancelOrder
    (UNFILLED) ──────────────────── */

    /// @notice The grown-index twin of {UniPoolPairEffectiveAmountReturnsTest
    /// .test_unfilledLentOrder_forfeitsTheDepositRemainderAndNothingElse}: that one pins the deposit forfeit at a
    /// FORCED index with entry and exit at the same `L`; this one grows `L` by real accrual between them, so the
    /// cancel pays the grown value and the meter has something to catch.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unfilledLentOrder_growTheIndex_thenCancel_neverPaysPastTheRetiredShares() public {
        _growToken0Index(100_000e18, 365 days, 20_000);
        uint256 lAtPlace = pair.ledger0().supplyIndex;
        assertGt(lAtPlace, RAY, "setup: the index is above RAY at placement");

        ValueMeter memory m = _meterOpen(true);
        int24 tick = _spotTick() - 2;
        uint128 offer = 40_000e18 + 3;
        token0.mint(maker, offer);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId, uint128 escrowed) = pair.placeOrderTracked(true, tick, offer, true, address(0));
        vm.stopPrank();

        Window memory wIn = _meterClose(m, "placeOrder (lent)");
        assertEq(wIn.rawOut, -int256(uint256(offer)), "the WHOLE offer entered the pair");
        assertGe(wIn.delta, 0, "ENTRY: the pool received at least what the minted shares are worth");
        uint128 placedShares = IUniPoolPair(address(pair)).getOrder(orderId).inputShares;
        assertEq(wIn.sharesBurned, -int256(uint256(placedShares)), "the mint is the order's own share claim");

        _growToken0Index(120_000e18, 365 days, 20_000);
        _meterMark(m);
        uint256 lAtCancel = pair.ledger0().supplyIndex;
        assertGt(lAtCancel, lAtPlace, "the index grew BETWEEN placement and cancel");

        vm.prank(maker);
        uint256 paid = pair.cancelOrder(orderId, 0, false, address(0));
        Window memory wOut = _meterClose(m, "cancelOrder (unfilled)");

        assertEq(wOut.rawOut, int256(paid), "the cancel payout is the only token0 that left");
        assertGt(paid, escrowed, "an UNFILLED lent order still earned real yield over the accrual");
        assertEq(paid, SupplyIndex._toUnderlying(placedShares, lAtCancel), "it paid exactly deposit*L, the full claim");
        assertGe(wOut.delta, 0, "EXIT: the payout never exceeds the retired shares' worth");
        _assertMeterSound(m, 2, "unfilled lent order");
        _assertWedgeBoth();
    }

    /* ─── (c) placeOrder lent -> PARTIAL FILL -> grow -> cancelOrder: the two legs, apart and together ───
    */

    /// @dev Fills the tick directly ({IUniPoolPairCore.fillTick} is the exact per-tick fill a swap-driven sweep
    /// runs), so the wall is reached deterministically instead of hoping a curve swap walks to it.
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _fillTick0Out(address who, int24 tick, uint128 amountIn) internal returns (uint128 out_, uint128 used_) {
        token1.mint(who, amountIn);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (out_, used_) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: who })
        );
        vm.stopPrank();
    }

    /// @dev The lent sub-bucket's still-resting wall depth in raw token0, read through production's own reconstruction
    /// and conversion (never re-derived): `toUnderlying(bucketResting(orderNormShares, remainingFactor), L)`.
    function _lentWallDepth(int24 tick) internal view returns (uint256 depth_) {
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        depth_ = SupplyIndex._toUnderlying(
            ExecMath._bucketResting(b.orderNormShares, b.remainingFactor), pair.ledger0().supplyIndex
        );
    }

    /// @notice THE PATH A ONE-LEG MEASUREMENT CANNOT REACH. A lent order is partially
    /// filled, the index then grows again, and the order is cancelled. Both legs are metered SEPARATELY and
    /// together: the fill hands the filler the consumed wall depth and retires the shares behind it; the cancel pays
    /// the still-resting claim and retires the rest. Neither leg, and not their sum, ever pays past what was retired.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_partiallyFilledLentOrder_growTheIndex_thenCancel_bothLegsAndTheirSumHold() public {
        _growToken0Index(100_000e18, 365 days, 20_000);
        uint256 lAtPlace = pair.ledger0().supplyIndex;

        ValueMeter memory m = _meterOpen(true);
        int24 tick = _spotTick();
        uint128 offer = 200_000e18 + 3;
        token0.mint(maker, offer);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId, uint128 escrowed) = pair.placeOrderTracked(true, tick, offer, true, address(0));
        vm.stopPrank();
        Window memory wIn = _meterClose(m, "placeOrder (lent)");
        assertGe(wIn.delta, 0, "ENTRY: the pool received at least what the minted shares are worth");
        uint128 placedShares = IUniPoolPair(address(pair)).getOrder(orderId).inputShares;

        // grow the index BETWEEN placement and the fill, then fill only PART of the wall
        _growToken0Index(120_000e18, 365 days, 20_000);
        _meterMark(m);
        uint256 lAtFill = pair.ledger0().supplyIndex;
        assertGt(lAtFill, lAtPlace, "the index grew BETWEEN placement and the fill");
        uint256 depthBeforeFill = _lentWallDepth(tick);
        assertGt(depthBeforeFill, escrowed, "the resting wall grew past its raw escrow");

        (uint128 filledOut,) = _fillTick0Out(filler, tick, 20_000e18);
        Window memory wFill = _meterClose(m, "fillTick (partial)");
        assertGt(filledOut, 0, "COVERAGE: the wall was actually reached");
        assertLt(uint256(filledOut), depthBeforeFill, "COVERAGE: and only PARTIALLY consumed");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 0, "the sub-bucket is still live");
        assertEq(wFill.rawOut, int256(uint256(filledOut)), "the filler's token0 is the only token0 that left");
        assertGt(wFill.sharesBurned, 0, "the fill retired the shares behind the depth it delivered");
        assertGe(wFill.delta, 0, "FILL LEG: the delivered depth never exceeds the retired shares' worth");

        // grow AGAIN between the fill and the cancel: the resting leg must be paid at the LATER index
        _growToken0Index(120_000e18, 365 days, 20_000);
        _meterMark(m);
        uint256 lAtCancel = pair.ledger0().supplyIndex;
        assertGt(lAtCancel, lAtFill, "the index grew BETWEEN the fill and the cancel");

        vm.prank(maker);
        uint256 paid = pair.cancelOrder(orderId, 0, false, address(0));
        Window memory wCancel = _meterClose(m, "cancelOrder (partially filled)");
        assertGt(paid, 0, "the resting leg was paid");
        assertEq(wCancel.rawOut, int256(paid), "the cancel payout is the only token0 that left");
        assertGe(wCancel.delta, 0, "CANCEL LEG: the payout never exceeds the retired shares' worth");

        // the whole cycle: every share the order ever minted is retired, and the two payouts together stay inside
        // what those shares were worth at the moment each was retired
        assertEq(
            uint256(wFill.sharesBurned) + uint256(wCancel.sharesBurned),
            uint256(placedShares),
            "the fill and the cancel between them retired the order's WHOLE share claim"
        );
        _assertMeterSound(m, 3, "lent order partial fill + cancel");
        _assertWedgeBoth();
    }

    /// @dev The three readings of the SAME resting lent leg, all through production's own math, at ONE index:
    ///  - `share_` : what the maker's still-resting SHARES redeem for, `toUnderlying(objectResting(S, ef, rf), L)`
    ///    - the basis every other lent exit uses;
    ///  - `value_` : what the reconstruction of the order's GROWN VALUE says is left,
    ///    `objectResting(toUnderlying(S, L), ef, rf)`;
    ///  - `depth_` : the sub-bucket's whole grown claim before any fill, `toUnderlying(S, L)`.
    /// The shipped `cancelOrder` pays `min(share_, value_)`.
    function _restingBases(uint256 orderId, int24 tick)
        internal
        view
        returns (uint256 share_, uint256 value_, uint256 depth_)
    {
        Order memory o = IUniPoolPair(address(pair)).getOrder(orderId);
        uint256 rf = IUniPoolPair(address(pair)).getExecBucket(tick, true).remainingFactor;
        uint256 l = pair.ledger0().supplyIndex;
        share_ = SupplyIndex._toUnderlying(RatioBasisModel._objectResting(o.inputShares, o.entryFactor, rf), l);
        value_ = RatioBasisModel._objectResting(SupplyIndex._toUnderlying(o.inputShares, l), o.entryFactor, rf);
        depth_ = SupplyIndex._toUnderlying(o.inputShares, l);
    }

    /// @notice THE CLAIM THAT FOOLED THREE PASSES, pinned ON CHAIN. Fill and cancel run at ONE index, so the two
    /// legs are directly comparable, and the fill size is SEARCHED until the shape where the share basis reads ONE
    /// WEI ABOVE the value basis is actually reached - that reading, taken on the cancel leg alone, is what looked
    /// like an overpayment. It is not one: the fill leg under-delivered by at least the same wei (
    /// {test_theFillLegUnderDeliversByAtLeastWhatTheShareBasisOverReads} proves that half over 3000 shapes), so the
    /// value basis closes strictly, and the SHIPPED rule - share basis clamped by `min` - pays the LOWER of the two
    /// and leaves the pool ahead.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_partialFillThenCancel_theTwoBasesOffsetAndTheClampLeavesThePoolAhead() public {
        _growToken0Index(100_000e18, 365 days, 20_000);

        int24 tick = _spotTick();
        uint128 offer = 137_777e18 + 13; // deliberately not share-aligned, so the floors have something to drop
        token0.mint(maker, offer);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, offer, true, address(0));
        vm.stopPrank();

        // grow BETWEEN placement and the fill/cancel pair; the pair itself then runs at ONE index
        _growToken0Index(120_000e18, 365 days, 20_000);
        pair.updateState();
        uint256 lPair = pair.ledger0().supplyIndex;
        (,, uint256 depth) = _restingBases(orderId, tick);

        // SEARCH for a fill size that lands on the divergent shape, reverting between candidates. Without this the
        // test would silently sit on a shape where the two bases agree and prove nothing about the clamp.
        uint256 snap = vm.snapshotState();
        uint128 fillIn;
        {
            uint256 found = type(uint256).max;
            for (uint256 k = 0; k < 24; k++) {
                uint128 candidate = uint128(5000e18 + k * 137e18 + k * k * 7e17);
                _fillTick0Out(filler, tick, candidate);
                (uint256 sh, uint256 va,) = _restingBases(orderId, tick);
                vm.revertToState(snap);
                if (sh > va) {
                    found = k;
                    fillIn = candidate;
                    break;
                }
            }
            assertLt(found, 24, "COVERAGE: no reachable fill landed on the divergent shape - nothing was proved");
            console2.log("divergent shape found at candidate", found);
        }

        ValueMeter memory m = _meterOpen(true);
        (uint128 filledOut,) = _fillTick0Out(filler, tick, fillIn);
        Window memory wFill = _meterClose(m, "fillTick (partial)");
        assertGt(filledOut, 0, "COVERAGE: the wall was reached");
        assertLt(uint256(filledOut), depth, "COVERAGE: and only PARTIALLY consumed");

        (uint256 shareBasis, uint256 valueBasis,) = _restingBases(orderId, tick);
        assertEq(pair.ledger0().supplyIndex, lPair, "the fill and the cancel are read at ONE index");

        vm.prank(maker);
        uint256 paid = pair.cancelOrder(orderId, 0, false, address(0));
        Window memory wCancel = _meterClose(m, "cancelOrder (partially filled, same index)");
        assertEq(pair.ledger0().supplyIndex, lPair, "still one index across both legs");

        console2.log("depth (whole grown claim) ", depth);
        console2.log("fill leg delivered        ", uint256(filledOut));
        console2.log("resting, SHARE basis      ", shareBasis);
        console2.log("resting, VALUE basis      ", valueBasis);
        console2.log("shipped cancel payout     ", paid);
        console2.log("share basis - value basis ", int256(shareBasis) - int256(valueBasis));
        console2.log("depth - fill - cancel     ", int256(depth) - int256(uint256(filledOut)) - int256(paid));
        console2.log("depth - fill - SHARE basis", int256(depth) - int256(uint256(filledOut)) - int256(shareBasis));

        // (1) THE ONE-LEG READING, reproduced: on the value basis the share-basis cancel reads ONE WEI too high.
        assertEq(shareBasis, valueBasis + 1, "the searched shape is the divergent one: share basis one wei above");

        // (2) THE SHIPPED RULE, read off production: the share basis, clamped by the value basis. On this shape the
        // clamp BITES - the maker is paid the value basis, one wei under what its own shares nominally redeem for.
        assertEq(paid, valueBasis, "the clamp bites: the cancel pays min(share basis, value basis)");
        assertEq(
            paid,
            shareBasis < valueBasis ? shareBasis : valueBasis,
            "which is exactly min(share basis, value basis) - the rule the pair ships"
        );

        // (3) THE OTHER LEG. The fill under-delivered against the value basis by at least that wei, so the two legs
        // together stay inside the maker's whole claim on EITHER basis, and the shipped payout leaves the pool
        // strictly ahead.
        assertLe(uint256(filledOut) + valueBasis, depth, "VALUE BASIS: fill + resting closes inside the claim");
        assertLe(uint256(filledOut) + shareBasis, depth, "SHARE BASIS: even unclamped, the two legs stay inside it");
        assertLt(uint256(filledOut) + paid, depth, "SHIPPED: the pool is left STRICTLY ahead over the two legs");

        // and the same statement in the meter's own basis - the share ledger rather than the value ledger
        assertGe(wFill.delta, 0, "FILL LEG: metered non-negative on its own");
        assertGe(wCancel.delta, 0, "CANCEL LEG: metered non-negative on its own");
        _assertMeterSound(m, 2, "one-index fill + cancel");
        _assertWedgeBoth();
    }

    /// @dev Attempts the maker's cancel with cash REQUIRED (the meter reads the cash-only regime: a re-home leaves
    /// shares outstanding that it correctly does not count as retired), treating ONLY the two documented
    /// block-and-retry refusals as "not yet"; any other revert is a real failure and is re-surfaced.
    function _cancelOnRealizedInflow(uint256 orderId, ValueMeter memory m) internal returns (bool paid_) {
        uint256 retries;
        paid_ = _tryCancel(orderId);
        while (!paid_ && retries < 4) {
            retries++;
            _growToken0Index(100_000e18, 180 days, 8000);
            _meterMark(m);
            paid_ = _tryCancel(orderId);
        }
    }

    function _tryCancel(uint256 orderId) internal returns (bool paid_) {
        vm.prank(maker);
        try pair.cancelOrder(orderId, 0, true, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            paid_ = true;
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                "the cancel reverted for a reason that is NOT the documented block-and-retry"
            );
        }
    }

    /// @notice The same lifecycle over a range of order sizes, fill sizes and accrual lengths: place a lent order,
    /// grow the index, partially fill, grow again, cancel. The meter must never go negative on any of them - and the
    /// run must actually reach the fill, so a shape that quietly fills nothing fails instead of passing.
    struct LentLegs {
        uint256 orderId;
        uint128 placedShares;
        Window fill;
        Window cancel;
    }

    function _placeLentOrder(int24 tick, uint128 offer) internal returns (uint256 orderId_) {
        token0.mint(maker, offer);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (orderId_,) = pair.placeOrderTracked(true, tick, offer, true, address(0));
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lentOrder_partialFillAcrossAGrowingIndex_meterNeverGoesNegative(
        uint128 offerSeed,
        uint128 fillSeed,
        uint32 warpSeed
    ) public {
        uint128 offer = uint128(bound(offerSeed, 20_000e18, 120_000e18));
        uint128 fillIn = uint128(bound(fillSeed, 2000e18, 20_000e18));
        uint256 warpSecs = bound(warpSeed, 30 days, 365 days);

        _growToken0Index(100_000e18, 365 days, 20_000);
        ValueMeter memory m = _meterOpen(true);
        LentLegs memory legs;

        int24 tick = _spotTick();
        legs.orderId = _placeLentOrder(tick, offer);
        _meterClose(m, "placeOrder (lent)");
        legs.placedShares = IUniPoolPair(address(pair)).getOrder(legs.orderId).inputShares;

        _growToken0Index(100_000e18, warpSecs, 8000);
        _meterMark(m);
        (uint128 filledOut,) = _fillTick0Out(filler, tick, fillIn);
        legs.fill = _meterClose(m, "fillTick");
        assertGt(filledOut, 0, "COVERAGE: the fuzz run never reached the wall");
        assertGe(legs.fill.delta, 0, "FILL LEG: the delivered depth never exceeds the retired shares' worth");

        // BLOCK-AND-RETRY, exercised rather than tuned around. A lent cancel is a GROWN-VALUE exit: when the
        // realized surplus the fill already spent cannot fund the resting leg's growth and the side has no
        // receivable left to front against, a cash-REQUIRED cancel REVERTS with the order untouched and becomes
        // payable again on the next inflow (the default route would re-home the shares instead). That is the
        // shipped contract, so the fuzz retries on real inflow instead of narrowing its bounds until the regime
        // disappears.
        _growToken0Index(100_000e18, warpSecs, 8000);
        _meterMark(m);
        assertTrue(
            _cancelOnRealizedInflow(legs.orderId, m),
            "the lent cancel never became payable, even after four rounds of realized inflow"
        );
        legs.cancel = _meterClose(m, "cancelOrder");
        assertGe(legs.cancel.delta, 0, "CANCEL LEG: the payout never exceeds the retired shares' worth");

        assertEq(
            uint256(legs.fill.sharesBurned) + uint256(legs.cancel.sharesBurned),
            uint256(legs.placedShares),
            "the two legs between them retired the order's WHOLE share claim"
        );
        _assertMeterSound(m, 3, "fuzzed lent order lifecycle");
        _assertWedgeBoth();
    }

    /* ────────────────── (d) lendCollateral -> grow -> repay (full and partial)
    ────────────────── */

    /// @dev Repays `amount` of a token1 loan and reports the token0 collateral that came back.
    function _repayToken1(LoanId id, uint128 amount) internal returns (uint256 collatBack_) {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 owed = Repay._calcAmountToRepay(FixedPointMathLib.fullMulDiv(loan.scaledDebt, amount, loan.amount), m1);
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
        collatBack_ = token0.balanceOf(loan.owner) - balBefore;
    }

    /// @dev Asserts the exit was paid ENTIRELY IN CASH - no slice re-homed into a supply position. A re-home leaves
    /// shares outstanding that the meter (correctly) does not count as retired, so the cash-only regime is the one
    /// where the share ledger and the payout are directly comparable. The re-home regime has its own suite
    /// ({UniPoolPairLentExitDeadBandTest}); this asserts we are not silently in it.
    function _assertNoRehome(address who) internal view {
        (uint128 raw, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(who, true);
        assertEq(raw, 0, "the exit re-homed principal into a supply position: not the cash-only regime");
        assertEq(shares, 0, "the exit re-homed shares into a supply position: not the cash-only regime");
    }

    /// @notice FULL repay. The collateral is admitted as shares at one index and released at a later one: the
    /// borrower is paid what the shares redeem for NOW, and that payout never exceeds what the burned shares were
    /// worth.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentCollateral_growTheIndex_thenRepayInFull_neverPaysPastTheRetiredShares() public {
        _growToken0Index(100_000e18, 365 days, 20_000);
        uint256 lAtLend = pair.ledger0().supplyIndex;

        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 40, true);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        assertTrue(loan.isLent, "COVERAGE: the collateral is lent");
        assertGt(loan.collateralShares, 0, "COVERAGE: and it minted shares");

        _growToken0Index(120_000e18, 365 days, 20_000);
        ValueMeter memory m = _meterOpen(true);
        uint256 lAtRepay = pair.ledger0().supplyIndex;
        assertGt(lAtRepay, lAtLend, "the collateral index grew BETWEEN the opt-in and the repay");

        uint256 back = _repayToken1(id, 5000e18);
        Window memory w = _meterClose(m, "repay (full, lent collateral)");

        _assertNoRehome(borrower);
        assertEq(w.rawOut, int256(back), "the returned collateral is the only token0 that left");
        assertEq(w.sharesBurned, int256(uint256(loan.collateralShares)), "and it retired the loan's whole claim");
        assertGt(back, collateral, "the borrower was paid REAL yield on top of the posted collateral");
        assertEq(
            back,
            SupplyIndex._toUnderlying(loan.collateralShares, lAtRepay) + loan.collateralWedge,
            "exactly what the loan's shares redeem for at the repay index plus its stored wedge"
        );
        assertGe(w.delta, 0, "EXIT: the payout never exceeds the retired shares' worth");
        assertEq(IUniPoolPair(address(pair)).getLoan(id).collateralShares, 0, "the loan's share claim is closed");
        _assertMeterSound(m, 1, "lent collateral full repay");
        _assertWedgeBoth();
    }

    /// @notice PARTIAL repay. The share burn and the raw escrow debit floor INDEPENDENTLY over the same fraction, so
    /// the partial is where a two-basis defect would surface. It does not: the payout still never exceeds the burn.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentCollateral_growTheIndex_thenRepayPartially_neverPaysPastTheRetiredShares() public {
        _growToken0Index(100_000e18, 365 days, 20_000);

        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 40, true);
        uint128 sharesAtLend = IUniPoolPair(address(pair)).getLoan(id).collateralShares;
        uint256 wedgeAtLend = IUniPoolPair(address(pair)).getLoan(id).collateralWedge;
        assertGt(sharesAtLend, 0, "COVERAGE: the opt-in minted shares");

        _growToken0Index(120_000e18, 365 days, 20_000);
        ValueMeter memory m = _meterOpen(true);
        uint256 lAtRepay = pair.ledger0().supplyIndex;

        uint256 back1 = _repayToken1(id, 1777e18); // a slice that is not a round fraction of the principal
        Window memory w1 = _meterClose(m, "repay (partial, lent collateral)");
        _assertNoRehome(borrower);
        assertGt(back1, 0, "COVERAGE: the partial released collateral");
        assertEq(w1.rawOut, int256(back1), "the returned slice is the only token0 that left");
        assertGt(w1.sharesBurned, 0, "COVERAGE: and it retired part of the share claim");
        assertGe(w1.delta, 0, "EXIT 1: the payout never exceeds the retired shares' worth");

        LoanInfo memory mid = IUniPoolPair(address(pair)).getLoan(id);
        assertGt(mid.collateralShares, 0, "the loan keeps the un-repaid share claim");
        assertEq(
            uint256(sharesAtLend) - uint256(w1.sharesBurned),
            uint256(mid.collateralShares),
            "the burn and the loan's remaining claim are the SAME number: no drift between the two ledgers"
        );

        uint256 back2 = _repayToken1(id, mid.amount); // close it
        Window memory w2 = _meterClose(m, "repay (remainder, lent collateral)");
        _assertNoRehome(borrower);
        assertGe(w2.delta, 0, "EXIT 2: the payout never exceeds the retired shares' worth");
        assertEq(
            uint256(w1.sharesBurned) + uint256(w2.sharesBurned),
            uint256(sharesAtLend),
            "the two repays between them retired the loan's WHOLE share claim"
        );
        assertLe(
            back1 + back2,
            SupplyIndex._toUnderlying(sharesAtLend, lAtRepay) + wedgeAtLend,
            "and paid at most what the whole claim plus the wedge is worth: splitting the repay buys nothing"
        );
        assertGt(back1 + back2, collateral, "the borrower still captured the real yield");
        _assertMeterSound(m, 2, "lent collateral partial repay");
        _assertWedgeBoth();
    }

    /* ─────────────────── (e) lendCollateral -> grow -> liquidation (the LP fold)
    ─────────────────── */

    /// @notice THE INVOLUNTARY EXIT. A liquidation seizes lent collateral: nothing is paid to anyone, the loan's
    /// OWNED shares are re-homed integrally into `reserveShares`, and at a GROWN index those shares are worth MORE
    /// than the raw custody they were minted against - so the LP claim ledger recovers the grown value, not the
    /// floored image. {UniPoolPairLentCollateralAdmissionRoundingTest
    /// .test_liquidation_foldsTheUnrepresentedWedgeIntoTheLPClaim} pins the same fold at a STATIC index, where the
    /// `unrepresented` remainder is the whole story; this is the other side of it.
    function test_lentCollateral_growTheIndex_thenLiquidate_foldsTheGrownValueToTheLPs() public {
        _growToken0Index(100_000e18, 365 days, 20_000);
        uint256 lAtLend = pair.ledger0().supplyIndex;

        (LoanId id, uint128 collateral) = _openToken1Loan(borrower, 5000e18, 20, true);
        uint128 loanShares = IUniPoolPair(address(pair)).getLoan(id).collateralShares;
        uint256 wedge = IUniPoolPair(address(pair)).getLoan(id).collateralWedge;
        assertGt(loanShares, 0, "COVERAGE: the collateral is lent and minted shares");

        _growToken0Index(120_000e18, 365 days, 20_000);
        uint256 lAtSeizure = pair.ledger0().supplyIndex;
        assertGt(lAtSeizure, lAtLend, "the collateral index grew BETWEEN the opt-in and the seizure");
        uint256 grownValue = SupplyIndex._toUnderlying(loanShares, lAtSeizure);
        assertGt(grownValue, collateral, "the seized shares are worth MORE than the raw custody they were minted on");

        // the crash is NOT part of the measurement: it pours token0 into the pair on its own
        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        ValueMeter memory m = _meterOpen(true);
        uint256 claimBefore = _lpClaim0();
        Ledger memory before = pair.ledger0();
        assertEq(before.lentCollatTotal, collateral - wedge, "COVERAGE: the seizure has not happened yet");

        pair.liquidate(100);
        Window memory w = _meterClose(m, "liquidate (lent collateral seized)");

        assertEq(pair.ledger1().totalBorrowed, 0, "COVERAGE: the token1 debt was unwound - the loan liquidated");
        assertEq(pair.ledger0().lentCollatTotal, 0, "the lent budget occupancy was released by the seizure");
        uint256 wedgeShares = _wedgeFoldShares(before, collateral - wedge, wedge, loanShares);
        assertEq(w.rawOut, 0, "an involuntary exit pays NOBODY: no token0 left the pair");
        assertEq(w.sharesBurned, -int256(wedgeShares), "the seizure burns no share and mints only the wedge's own");
        assertEq(
            w.delta,
            int256(uint256(wedge)) * int256(RAY) - int256(wedgeShares * before.supplyIndex),
            "SEIZURE: the window's only movement is the wedge custody folded into the LPs' shares"
        );
        assertEq(
            uint256(pair.ledger0().reserveShares) - before.reserveShares,
            uint256(loanShares) + wedgeShares,
            "the loan's OWNED shares were re-homed INTEGRALLY into the LP reserve, its wedge folded beside them"
        );
        assertGe(
            _lpClaim0() - claimBefore,
            grownValue + wedge,
            "so the LP claim ledger recovered the GROWN value the pool fronted plus the wedge custody"
        );
        assertEq(m.windows, 1, "meter: the seizure window was measured");
        _assertWedgeBoth();
    }

    function _wedgeFoldShares(Ledger memory before, uint256 lent, uint256 wedge, uint128 loanShares)
        internal
        pure
        returns (uint256 wedgeShares_)
    {
        (uint256 unrepresented, uint256 unrepresentedFraction) =
            SupplyIndex._unrepresented(lent, loanShares, before.supplyIndex);
        (wedgeShares_,,) = SupplyIndex._foldReserveInflow(
            wedge + unrepresented,
            unrepresentedFraction,
            before.reserveDust,
            before.reserveDustFraction,
            before.supplyIndex
        );
    }

    /* ───────── (3) the two bases of a resting lent leg, and why one leg alone reads wrong
    ───────── */

    /// @dev One pseudo-random draw, deterministic in `i` so the whole search is reproducible.
    function _draw(uint256 i, uint256 salt, uint256 lo, uint256 hi) internal pure returns (uint256 v_) {
        v_ = lo + (uint256(keccak256(abi.encode(i, salt))) % (hi - lo + 1));
    }

    /// @notice THE CLAMP'S PREMISE, measured. `cancelOrder` values a lent order's resting leg on the SHARE basis
    /// (`toUnderlying(objectResting(S, ef, rf), L)`) and clamps it with the VALUE basis
    /// (`objectResting(toUnderlying(S, L), ef, rf)`). Both floor, in different orders, so they disagree - and the
    /// disagreement is what a one-leg reading calls an overpayment. It is bounded at ONE WEI, and it is real: this
    /// search finds it, so the clamp is load-bearing rather than defensive.
    function test_theShareBasisReadsAtMostOneWeiAboveTheValueBasis() public pure {
        uint256 divergences;
        uint256 maxDivergence;
        for (uint256 i = 0; i < 3000; i++) {
            uint256 s = _draw(i, 1, 1e15, 1e25);
            uint256 l = _draw(i, 2, RAY, 5 * RAY);
            uint256 ef = _draw(i, 3, ExecMath.MIN_ENTRY_FACTOR, RAY);
            uint256 rf = _draw(i, 4, ExecMath.MIN_ENTRY_FACTOR, ef);

            uint256 shareBasis = SupplyIndex._toUnderlying(RatioBasisModel._objectResting(s, ef, rf), l);
            uint256 valueBasis = RatioBasisModel._objectResting(SupplyIndex._toUnderlying(s, l), ef, rf);
            assertLe(shareBasis, valueBasis + 1, "the share basis is NEVER more than one wei above the value basis");
            if (shareBasis > valueBasis) {
                divergences++;
                if (shareBasis - valueBasis > maxDivergence) maxDivergence = shareBasis - valueBasis;
            }
        }
        console2.log("shapes where the share basis reads above the value basis", divergences);
        console2.log("largest divergence found                               ", maxDivergence);
        assertGt(divergences, 0, "COVERAGE: the search never reached a divergent shape - it proved nothing");
        assertEq(maxDivergence, 1, "and the divergence is exactly one wei when it happens");
    }

    /// @notice THE OTHER HALF OF THE SAME ROUNDING - the half a one-leg reading never sees. Build the resting factor
    /// the way a real fill builds it ({UniPoolPairExecMath._applyFill} on the VALUE domain, which is what
    /// {UniPoolPairSweep._computeLegConsumption} calls), and the picture closes:
    ///
    ///  - the value-basis reconstruction of the resting leg UNDER-reads what the fill actually left behind, by
    ///    `underRead = depth - consumed - valueBasis >= 0`. That under-read IS the fill leg's under-delivery;
    ///  - on every shape where the share basis reads one wei ABOVE the value basis, the fill leg under-delivered by
    ///    at least that same wei;
    ///  - so the two legs together never exceed the wall the maker owned, on EITHER basis - and the shipped
    ///    `min(share, value)` leaves the pool strictly ahead by the under-read.
    function test_theFillLegUnderDeliversByAtLeastWhatTheShareBasisOverReads() public pure {
        uint256 divergences;
        uint256 minUnderReadOnDivergent = type(uint256).max;
        uint256 shapes;
        for (uint256 i = 0; i < 3000; i++) {
            uint256 s = _draw(i, 11, 1e15, 1e25);
            uint256 l = _draw(i, 12, RAY, 5 * RAY);
            uint256 depth = SupplyIndex._toUnderlying(s, l);
            if (depth < 4) continue;
            uint256 consumed = _draw(i, 13, 1, depth - 1);
            (uint256 rf, bool fullyConsumed) = ExecMath._applyFill(RAY, depth, consumed);
            if (fullyConsumed || rf < ExecMath.MIN_ENTRY_FACTOR) continue;
            shapes++;

            uint256 shareBasis = SupplyIndex._toUnderlying(RatioBasisModel._objectResting(s, RAY, rf), l);
            uint256 valueBasis = RatioBasisModel._objectResting(depth, RAY, rf);

            assertLe(consumed + valueBasis, depth, "VALUE BASIS: the fill and the resting leg close inside the wall");
            assertLe(
                consumed + shareBasis, depth, "SHARE BASIS: even unclamped, the two legs together never exceed the wall"
            );
            uint256 underRead = depth - consumed - valueBasis;
            if (shareBasis > valueBasis) {
                divergences++;
                if (underRead < minUnderReadOnDivergent) minUnderReadOnDivergent = underRead;
            }
        }
        console2.log("fill shapes examined                     ", shapes);
        console2.log("of which the share basis reads one wei up", divergences);
        console2.log("smallest fill-leg under-read on those    ", minUnderReadOnDivergent);
        assertGt(divergences, 0, "COVERAGE: the search never reached a divergent shape - it proved nothing");
        assertGe(
            minUnderReadOnDivergent,
            1,
            "the fill leg ALWAYS under-delivers by at least the wei the share basis over-reads: the legs offset"
        );
    }
}
