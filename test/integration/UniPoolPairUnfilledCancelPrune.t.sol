// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    ExecBucket,
    FillTickParams,
    Order,
    OrderCancelledData,
    OrderCollectedData,
    OrderFilledData,
    SwapFlowData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { FlipCancelLogs, Seen } from "./UniPoolPairFlipCancelPruneGap.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, UniPoolPairSwapFillFixture } from "./UniPoolPairSwapFill.t.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairUnfilledCancelPruneTest is UniPoolPairSwapFillFixture {
    struct CancelLogs {
        uint256 cancelled;
        bool cancelPruned;
        uint256 collected;
        uint256 prunedCollected;
        OrderCollectedData collect;
    }

    struct CloseLogs {
        uint256 redeemed;
        uint256 orderEvents;
        uint128 burned;
        uint128 left;
        uint128 paid0;
        uint128 paid1;
    }

    struct FillCapture {
        OrderFilledData fill;
        uint256 fills;
        uint128 flippedValue;
        uint256 flips;
        uint256 fillClaimsOwedAfter;
        uint256 ledgerEvents;
        SwapFlowData flow;
    }

    using FixedPointMathLib for uint256;

    function test_cancelOrder_unfilledWholeCancelEmitsOrderCancelledAloneWithThePrune() public {
        _setFeesZero();
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, 100_000e18, tick, false);
        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, maker, "the order rests");
        assertEq(pair.ledger0().orderBalance, 100_000e18, "escrow holds the whole placement");

        vm.recordLogs();
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        CancelLogs memory got = _cancelLogs();

        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, address(0), "the order is gone on-chain");
        assertEq(pair.ledger0().orderBalance, 0, "escrow released");
        assertEq(got.cancelled, 1, "one OrderCancelled");
        assertTrue(got.cancelPruned, "the cancel event carries the removal");
        assertEq(got.collected, 0, "nothing settled and nothing re-anchored: no OrderCollected");
    }

    function test_cancelOrder_unfilledSliceNeverClaimsAPrune() public {
        _setFeesZero();
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, 200_000e18, tick, false);

        vm.recordLogs();
        vm.prank(maker);
        pair.cancelOrder(id, 100_000e18, false, address(0));
        CancelLogs memory got = _cancelLogs();

        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, maker, "the order survives the slice");
        assertEq(got.cancelled, 1, "one OrderCancelled");
        assertFalse(got.cancelPruned, "a survivor never claims a prune");
        assertEq(got.collected, 1, "the slice's rewritten anchors ride on OrderCollected");
        assertEq(got.prunedCollected, 0, "a survivor never claims a prune");
    }

    function test_cancelOrder_removalPayloadDiffersFromTheSliceOnlyByThePrune() public {
        _setFeesZero();
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, 200_000e18, tick, false);

        vm.recordLogs();
        vm.prank(maker);
        pair.cancelOrder(id, 100_000e18, false, address(0));
        (bytes32[] memory reduceTopics, bytes memory reduceData) = _soleOrderCancelled();
        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, maker, "REDUCED: the order is still live");
        assertEq(pair.ledger0().orderBalance, 100_000e18, "escrow after the reduction");

        _place(maker2, true, 100_000e18, tick, false);
        assertEq(pair.ledger0().orderBalance, 200_000e18, "escrow put back to the pre-reduction level");

        vm.recordLogs();
        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));
        (bytes32[] memory removeTopics, bytes memory removeData) = _soleOrderCancelled();
        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, address(0), "REMOVED: the order is gone");

        assertEq(removeTopics.length, 3, "signature + indexed owner + indexed order id");
        assertEq(removeTopics.length, reduceTopics.length, "same topic count");
        for (uint256 i; i < removeTopics.length; ++i) {
            assertEq(removeTopics[i], reduceTopics[i], "same topics (signature, owner, order id)");
        }
        assertEq(removeData.length, 9 * 32, "the nine non-indexed OrderCancelled words");
        assertFalse(_assertPayloadIsNotVacuous(reduceData), "the reduction leaves the order resting");
        assertTrue(_assertPayloadIsNotVacuous(removeData), "the removal prunes");
    }

    function _assertPayloadIsNotVacuous(bytes memory data) internal pure returns (bool pruned_) {
        OrderCancelledData memory c = abi.decode(data, (OrderCancelledData));
        assertEq(c.principalReturned, 100_000e18, "the same principal left custody either way");
        assertEq(c.orderBalanceAfter, 100_000e18, "the same escrow aggregate remains either way");
        assertEq(c.yieldPaid, 0, "non-lent");
        assertEq(c.fronted, 0, "non-lent");
        pruned_ = c.pruned;
    }

    function _cancelLogs() internal view returns (CancelLogs memory got_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderCancelled.selector) {
                got_.cancelled++;
                got_.cancelPruned = abi.decode(logs[i].data, (OrderCancelledData)).pruned;
            }
            if (logs[i].topics[0] == IUniPoolPairCore.OrderCollected.selector) {
                got_.collected++;
                OrderCollectedData memory d = abi.decode(logs[i].data, (OrderCollectedData));
                if (d.pruned) {
                    got_.prunedCollected++;
                    got_.collect = d;
                }
            }
        }
    }

    function _soleOrderCancelled() internal view returns (bytes32[] memory topics_, bytes memory data_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderCancelled.selector) continue;
            seen++;
            topics_ = logs[i].topics;
            data_ = logs[i].data;
        }
        assertEq(seen, 1, "exactly one OrderCancelled per cancel call");
    }

    function _fillAtTick(int24 tick, uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _seen() internal returns (Seen memory s_) {
        s_ = FlipCancelLogs.read(vm.getRecordedLogs(), address(pair));
    }

    function test_cancelOrder_partiallyFilledPlainOrder_emitsPruneMarker() public {
        _setFeesZero();
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, 100_000e18, tick, false);

        _fillAtTick(tick, 1000e18);

        Order memory o = IUniPoolPair(address(pair)).getOrder(id);
        assertEq(
            uint256(o.bucketVersion),
            uint256(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true)),
            "slot NOT mass-closed: a PARTIAL fill"
        );

        vm.prank(maker);
        vm.recordLogs();
        pair.cancelOrder(id, 0, false, address(0));

        Seen memory s = _seen();
        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, address(0), "order DELETED on-chain");
        assertEq(s.cancelled, 1, "OrderCancelled fired");
        assertEq(s.collected, 1, "OrderCollected fired");
        assertTrue(s.prunedSeen, "the SAME user action on a plain order DOES carry the prune marker");
    }

    function test_closeLiquidity_afterTheSourceSlotMassClosed_emitsOneRedemptionAndNoOrderEvent() public {
        _setFeesZero();
        int24 tick = _spotTick();
        token0.mint(maker, 100_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint128 shares,,) = pair.placeLiquidity(tick, 100_000e18, 0, 0, address(0));
        vm.stopPrank();
        _swap(150_000e18, true);
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true), 0, "the memberless slot kept its version"
        );
        assertEq(IUniPoolPair(address(pair)).getExecBucketDead(tick, true).remainingFactor, 0, "slot mass-closed");
        assertEq(
            IUniPoolPair(address(pair)).getExecBucketDead(tick, true).potNorm, 0, "the closed slot's pot reads zero"
        );

        vm.prank(maker);
        vm.recordLogs();
        (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, 1e18, address(0));
        CloseLogs memory got = _closeLogs();

        assertEq(got.redeemed, 1, "one LiquidityRedeemed");
        assertEq(got.orderEvents, 0, "a position emits no order event");
        assertEq(got.burned, shares, "the whole position burned");
        assertEq(got.left, 0, "nothing left");
        assertEq(paid0, 0, "the token0 leg was consumed whole");
        assertGt(paid1, 0, "the flipped token1 leg is paid");
        assertEq(got.paid0, paid0, "event token0 == paid");
        assertEq(got.paid1, paid1, "event token1 == paid");
    }

    function _closeLogs() internal returns (CloseLogs memory got_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            if (sig == IUniPoolPairCore.OrderCancelled.selector || sig == IUniPoolPairCore.OrderCollected.selector) {
                got_.orderEvents++;
            }
            if (sig == IUniPoolPairCore.LiquidityRedeemed.selector) {
                got_.redeemed++;
                (got_.burned, got_.left, got_.paid0, got_.paid1) =
                    abi.decode(logs[i].data, (uint128, uint128, uint128, uint128));
            }
        }
    }

    function test_orderFlipped_flippedValueReplaysTheClaimPot_onFullWallFlip() public {
        factory.setMakerFees(100_000, 900_000, _pairList());
        int24 tick = _spotTick();
        _placeLiquidity(maker, true, 100_000e18, tick);

        uint256 claimsBefore = pair.ledger1().fillClaimsOwed;
        vm.recordLogs();
        _swap(150_000e18, true);
        FillCapture memory cap = _capture(true, false);
        uint256 claimsDelta = pair.ledger1().fillClaimsOwed - claimsBefore;

        assertEq(cap.fills, 1, "one non-lent token0-grid fill");
        assertEq(cap.flips, 1, "one flip");
        assertGt(cap.fill.makerFee, 0, "nonzero maker fee");
        assertEq(cap.flippedValue, cap.fill.makerOutput + cap.fill.makerFee, "the whole wall flipped");
        assertEq(claimsDelta, _reserved(cap), "pot delta == makerOutput + makerFee - flippedValue");
        assertEq(cap.ledgerEvents, 1, "one FillLedgersUpdated");
        assertEq(cap.fillClaimsOwedAfter - claimsBefore, _reserved(cap), "post-op absolute agrees");
        assertEq(cap.flow.makerFee, cap.fill.makerFee, "makerFee stays the gross swap-level fee");
    }

    function test_orderFlipped_flippedValueReplaysTheClaimPot_onMixedTrancheFill() public {
        factory.setMakerFees(100_000, 900_000, _pairList());
        int24 tick = _spotTick();
        _placeLiquidity(maker, true, 100_000e18, tick);
        _swap(150_000e18, true);
        token0.mint(maker2, 30_000e18);
        token1.mint(maker2, 30_000e18);
        vm.startPrank(maker2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        (uint128 joined,,) = pair.placeLiquidity(tick, 30_000e18, 30_000e18, 0, address(0));
        vm.stopPrank();
        assertGt(joined, 0, "the two-sided cell takes a join in both tokens");
        _place(maker, false, 20_000e18, tick, false);

        uint256 claimsBefore = pair.ledger0().fillClaimsOwed;
        vm.recordLogs();
        _swap(150_000e18, false);
        FillCapture memory cap = _capture(false, false);
        uint256 claimsDelta = pair.ledger0().fillClaimsOwed - claimsBefore;

        assertEq(cap.fills, 1, "one non-lent token1-grid fill");
        assertEq(cap.flips, 1, "one flip");
        assertGt(cap.flippedValue, 0, "the pot's tranche flipped");
        assertLt(cap.flippedValue, cap.fill.makerOutput + cap.fill.makerFee, "the plain member kept its slice");
        assertLe(claimsDelta, _reserved(cap), "pot delta <= makerOutput + makerFee - flippedValue");
        assertGe(claimsDelta + 1, _reserved(cap), "the two floors leave at most one unit unreserved");
        assertEq(cap.ledgerEvents, 1, "one FillLedgersUpdated");
        assertEq(cap.fillClaimsOwedAfter - claimsBefore, claimsDelta, "post-op absolute agrees");
        assertEq(cap.flow.makerFee, cap.fill.makerFee, "makerFee stays the gross swap-level fee");
    }

    function test_orderFlipped_isAbsent_onPlainFill() public {
        factory.setMakerFees(100_000, 900_000, _pairList());
        int24 tick = _spotTick();
        _place(maker, true, 100_000e18, tick, false);

        uint256 claimsBefore = pair.ledger1().fillClaimsOwed;
        vm.recordLogs();
        _swap(150_000e18, true);
        FillCapture memory cap = _capture(true, false);
        uint256 claimsDelta = pair.ledger1().fillClaimsOwed - claimsBefore;

        assertEq(cap.fills, 1, "one non-lent token0-grid fill");
        assertEq(cap.flips, 0, "no flip");
        assertEq(cap.flippedValue, 0, "nothing flipped");
        assertEq(claimsDelta, cap.fill.makerOutput + cap.fill.makerFee, "pot delta == makerOutput + makerFee");
        assertEq(claimsDelta, _reserved(cap), "the replay term reduces to the gross sum");
        assertEq(cap.fillClaimsOwedAfter - claimsBefore, claimsDelta, "post-op absolute agrees");
    }

    function _placeLiquidity(address who, bool inputIsToken0, uint128 inputAmount, int24 tick)
        internal
        returns (uint256 shares)
    {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (shares,,) =
            pair.placeLiquidity(tick, inputIsToken0 ? inputAmount : 0, inputIsToken0 ? 0 : inputAmount, 0, address(0));
        vm.stopPrank();
    }

    function _capture(bool inputIsToken0, bool isLent) internal returns (FillCapture memory cap) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            if (sig == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
                if (d.inputIsToken0 == inputIsToken0 && d.isLent == isLent) {
                    cap.fill = d;
                    cap.fills++;
                }
            } else if (sig == IUniPoolPairCore.OrderFlipped.selector) {
                (uint128 flippedValue,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
                cap.flippedValue += flippedValue;
                cap.flips++;
            } else if (sig == IUniPoolPairCore.FillLedgersUpdated.selector) {
                (,,, cap.fillClaimsOwedAfter) = abi.decode(logs[i].data, (bool, uint128, uint128, uint256));
                cap.ledgerEvents++;
            } else if (sig == IUniPoolPairCore.Swap.selector) {
                cap.flow = abi.decode(logs[i].data, (SwapFlowData));
            }
        }
    }

    function _reserved(FillCapture memory cap) internal pure returns (uint256 reserved_) {
        reserved_ = cap.fill.makerOutput + cap.fill.makerFee - cap.flippedValue;
    }

    function test_sweep_fillsDeadSubBucketBeforeLent() public {
        int24 tick = _spotTick();
        _place(maker, true, 100_000e18, tick, true);
        _place(maker2, true, 100_000e18, tick, false);

        vm.recordLogs();
        _swap(150_000e18, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "partial flow fills exactly one sub-bucket");
        assertGt(fills[0].filledInput, 0, "dead sub-bucket absorbed the flow");
        assertLt(fills[0].filledInput, 100_000e18, "partial fill of the dead escrow");

        ExecBucket memory dead = pair.getExecBucketDead0AtVersion(tick, 0);
        ExecBucket memory lent = pair.getExecBucket0AtVersion(tick, 0);
        assertLt(dead.remainingFactor, uint128(RAY), "dead sub-bucket consumed first");
        assertGt(dead.outputOwed, 0, "dead maker output reserved");
        assertEq(lent.remainingFactor, uint128(RAY), "lent sub-bucket untouched while dead rests");
        assertEq(lent.outputOwed, 0, "no lent output reserved while dead rests");
        assertEq(pair.ledger0().lentOrderTotal, 100_000e18, "lent escrow untouched");

        vm.recordLogs();
        _swap(300_000e18, true);
        Fill[] memory fills2 = _decodeFills();
        assertEq(fills2.length, 2, "dead remainder then lent");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true), 1, "dead exhausted before lent");
        lent = pair.getExecBucket0AtVersion(tick, 0);
        assertGt(lent.outputOwed, 0, "lent filled only after dead exhausted");
        assertLt(pair.ledger0().lentOrderTotal, 100_000e18, "lent escrow consumed second");
    }

    function test_sweep_proRataWithinDeadBucket() public {
        int24 tick = _spotTick();
        uint256 idA = _place(maker, true, 100_000e18, tick, false);
        uint256 idB = _place(maker2, true, 300_000e18, tick, false);

        vm.recordLogs();
        _swap(200_000e18, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "one shared dead fill");
        assertGt(fills[0].filledInput, 0, "some of the shared wall filled");
        assertLt(fills[0].filledInput, 400_000e18, "partial fill");

        uint256 reserved = pair.getExecBucketDead0AtVersion(tick, 0).outputOwed;
        vm.prank(maker);
        (uint256 collA,) = pair.collectOrder(idA, address(0));
        vm.prank(maker2);
        (uint256 collB,) = pair.collectOrder(idB, address(0));
        assertApproxEqRel(collB, uint256(collA) * 3, 1e14, "filled output split at the identical fraction");
        assertApproxEqAbs(uint256(collA) + collB, reserved, 4, "sum collected == reserved pool");

        vm.prank(maker);
        uint256 cancA = pair.cancelOrder(idA, 0, false, address(0));
        vm.prank(maker2);
        uint256 cancB = pair.cancelOrder(idB, 0, false, address(0));
        assertApproxEqRel(cancB, uint256(cancA) * 3, 1e14, "resting escrow consumed at the identical fraction");
        assertApproxEqAbs(uint256(cancA) + cancB + fills[0].filledInput, 400_000e18, 4, "resting + filled == deposits");
    }

    function test_placeOrder_revertsAtBEqualsSpotInclusive() public {
        _setFeesZero();
        _swap(560_000e18, false);
        int24 tick = _spotTick() + 1;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _place(maker, false, 50_000e18, tick, false);

        vm.recordLogs();
        _swap(40_000e18, false);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "taker-limited fill happened");
        assertLt(fills[0].filledInput, 50_000e18, "wall only partially filled (taker-limited)");
        uint256 spot = pair.spotWad();
        assertGe(spot, b, "credit-clamp positioning lands at-or-past B");
        assertApproxEqAbs(spot, b, 100, "spot pinned at B within positioning dust");

        token0.mint(maker, 10_000e18);
        token1.mint(maker, 10_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeOrderTracked(false, tick, 1000e18, false, address(0));
        if (spot == b) {
            vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
            pair.placeOrderTracked(true, tick, 1000e18, false, address(0));
        } else {
            (uint256 flipSideId,) = pair.placeOrderTracked(true, tick, 1000e18, false, address(0));
            assertGt(flipSideId, 0, "DIVERGENCE: spot a dust past B, opposite-grid placement NOT rejected");
        }
        vm.stopPrank();

        assertTrue(pair.isTraversedAt(true, b, b), "token0 grid inclusive at B == spot");
        assertTrue(pair.isTraversedAt(false, b, b), "token1 grid inclusive at B == spot");
    }

    function test_swap_zeroFees_wallFillExactAtB() public {
        _setFeesZero();
        int24 tick = _spotTick();
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint256 orderId = _place(maker, true, 200_000e18, tick, false);

        vm.recordLogs();
        _swap(400_000e18, true);
        Fill[] memory fills = _decodeFills();
        assertEq(fills.length, 1, "one wall filled");
        assertEq(fills[0].filledInput, 200_000e18, "wall fully filled");
        assertEq(fills[0].priceB, b, "filled at exactly B");
        assertEq(fills[0].filledOutput, uint256(200_000e18).fullMulDiv(WAD, b), "maker output == input at B exactly");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true), 1, "full consume");
        assertEq(
            pair.getExecBucketDead0AtVersion(tick, 0).outputOwed,
            fills[0].filledOutput,
            "reserved == fill proceeds (no maker fee)"
        );

        uint256 balBefore = token1.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));
        assertEq(claimed, 0, "no deferral");
        assertApproxEqAbs(collected, fills[0].filledOutput, 2, "maker collects the exact-B proceeds");
        assertEq(token1.balanceOf(maker) - balBefore, collected, "paid real");
    }

    function test_liquidate_neverFillsOrders_orderBlind() public {
        int24 liqTick = _borrowToken0Tight(15_000e18, 2);
        for (uint256 i = 0; i < 64 && _marginalLiqTick0() < liqTick; i++) {
            _swap(120_000e18, true);
        }

        uint256 spotBefore = pair.spotWad();
        uint256 spotAfterProbe;
        {
            uint256 snap = vm.snapshotState();
            vm.warp(vm.getBlockTimestamp() + 7 days);
            pair.updateState();
            pair.liquidate();
            assertEq(pair.ledger0().totalBorrowed, 0, "probe: loan liquidated");
            spotAfterProbe = pair.spotWad();
            vm.revertToState(snap);
        }
        assertLt(spotAfterProbe, spotBefore, "liquidation jump moves spot down");
        int24 wallTick = TickMath._calcTickAtPrice(spotBefore, TickMath.Rounding.Down, OnePercentGrid.GRID);
        if (TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID) >= spotBefore) wallTick -= 1;
        assertGt(
            TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID),
            spotAfterProbe,
            "a tick B lies inside the liquidation jump"
        );

        _place(maker, true, 50_000e18, wallTick, false);
        assertGt(pair.ledger0().totalBorrowed, 0, "loan still open after placement");
        ExecBucket memory before = pair.getExecBucketDead0AtVersion(wallTick, 0);
        uint128 obBefore = pair.ledger0().orderBalance;

        vm.warp(vm.getBlockTimestamp() + 7 days);
        pair.updateState();
        vm.recordLogs();
        pair.liquidate();
        assertEq(pair.ledger0().totalBorrowed, 0, "loan liquidated");
        assertEq(_decodeFills().length, 0, "liquidation emitted no order fill");
        assertLt(
            pair.spotWad(),
            TickMath._calcPriceAtTick(wallTick, OnePercentGrid.GRID),
            "liquidation price path crossed the wall's B"
        );

        ExecBucket memory bucket = pair.getExecBucketDead0AtVersion(wallTick, 0);
        assertEq(bucket.outputOwed, 0, "no output reserved by the liquidation");
        assertEq(bucket.remainingFactor, before.remainingFactor, "resting untouched");
        assertEq(bucket.orderFixedNorm, before.orderFixedNorm, "principal norm untouched");
        assertEq(bucket.count, before.count, "membership untouched");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(wallTick, true), 0, "no mass-close");
        assertEq(pair.ledger0().orderBalance, obBefore, "orderBalance untouched by the liquidation");
    }

    function test_oppositeGrid_invisibleToSweepDirection() public {
        _swap(560_000e18, false);
        int24 tick = _spotTick() + 1;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _place(maker, false, 50_000e18, tick, false);

        vm.recordLogs();
        _swap(40_000e18, false);
        Fill[] memory pin = _decodeFills();
        assertEq(pin.length, 1, "taker-limited partial fill");
        assertLt(pin[0].filledInput, 50_000e18, "wall still resting");
        assertGe(pair.spotWad(), b, "spot pushed at-or-past B (wall crossed)");

        ExecBucket memory before = pair.getExecBucketDead1AtVersion(tick, 0);
        uint128 obBefore = pair.ledger1().orderBalance;
        vm.recordLogs();
        _swap(120_000e18, true);
        assertEq(_decodeFills().length, 0, "token0-out swap never fills the token1-sell wall");
        assertLt(pair.spotWad(), b, "the falling move crossed the wall's B");
        ExecBucket memory bucket = pair.getExecBucketDead1AtVersion(tick, 0);
        assertEq(bucket.outputOwed, before.outputOwed, "no output reserved by the opposite-direction swap");
        assertEq(bucket.remainingFactor, before.remainingFactor, "resting unchanged");
        assertEq(pair.ledger1().orderBalance, obBefore, "orderBalance unchanged");

        vm.recordLogs();
        _swap(500_000e18, false);
        Fill[] memory harvest = _decodeFills();
        assertEq(harvest.length, 1, "opposing swap harvests the wall");
        assertEq(harvest[0].tick, tick, "harvested at its own tick");
        assertFalse(harvest[0].inputIsToken0, "token1 grid");
        assertEq(harvest[0].priceB, b, "harvested at exactly B");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, false), 1, "wall fully consumed");
    }
}
