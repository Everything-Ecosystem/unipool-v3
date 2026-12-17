// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { ExecBucket, FillTickParams, OrderFilledData, TickId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import {
    FreshPotSlotHandler,
    FreshPotSlotHarness,
    UniPoolPairFreshPotSlotFixture
} from "./UniPoolPairFreshPotSlotFixture.t.sol";
import { stdError } from "forge-std/StdError.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for FreshPotSlotHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairViews;

contract UniPoolPairFreshPotSlotTest is UniPoolPairFreshPotSlotFixture {
    uint8 internal constant OPEN_POT = ExecMath.SLOT_OPEN | ExecMath.SLOT_POT;

    uint128 internal constant WALL = 100_000e18 + 31_337;

    uint256 internal constant SEEDED_STEPS = 24;

    struct Call {
        address who;
        bytes data;
    }

    function _onEveryGrid(uint256 curve) internal {
        for (uint256 t; t < TIERS; t++) {
            uint256 root = vm.snapshotState();
            _open(Combo({ curve: curve, tier: _tierAt(t), feeKind: 0, makerFees: true, decimals0: 18, decimals1: 18 }));
            _everyPath();
            vm.revertToState(root);
        }
    }

    function _everyPath() internal {
        _freshPath(_tickBelowSpot(10));
        _dirtyDrain(_tickBelowSpot(12));
        _rescaleAfterAFreshFill(_tickBelowSpot(14));
    }

    function _freshPath(int24 tick) internal {
        _freshBookings(tick);
        _freshDrainAndReflip(tick);
        _freshRedemptions(tick);
    }

    function _freshBookings(int24 tick) internal {
        _deposit(alice, tick, WALL);
        assertEq(pair.deadTag(true, tick), FRESH_POT, "a one-sided deposit opens its slot FRESH");
        assertEq(_dead(true, tick).potNorm, WALL, "a FRESH booking's norm is its amount");
        _assertLayout(true, tick, "deposit");
        uint256 root = vm.snapshotState();
        vm.recordLogs();
        _fill(true, tick, _inFor(true, tick, WALL) / 3);
        OrderFilledData memory partFill = _fillOf(tick);
        ExecBucket memory read = _dead(true, tick);
        assertEq(partFill.filledYieldValueAfter, read.filledYieldValue, "a FRESH partial fill reports its custody");
        assertEq(partFill.outputOwedAfter, read.outputOwed, "a FRESH partial fill reports its pot");
        assertEq(partFill.yieldFillAccAfter, read.yieldFillAcc, "a FRESH partial fill reports its accumulator");
        assertEq(partFill.remainingFactorAfter, read.remainingFactor, "a FRESH partial fill reports its factor");
        assertEq(pair.deadTag(true, tick), OPEN_POT, "a partial fill writes the words the tag stood for");
        assertLt(_raw(true, tick).remainingFactor, RAY, "the partial fill wrote its factor");
        _assertLayout(true, tick, "partial fill");
        vm.revertToState(root);
        uint256 joined = _place(bob, tick, WALL / 4);
        assertEq(pair.deadTag(true, tick), OPEN_POT, "a join writes the words the tag stood for");
        assertEq(_dead(true, tick).filledYieldValue, WALL + WALL / 4, "the join adds its custody to the pot's");
        assertEq(_views().getOrder(joined).entryFactor, RAY, "the join enters at RAY");
        _assertLayout(true, tick, "join");
        vm.revertToState(root);
    }

    function _freshDrainAndReflip(int24 tick) internal {
        uint232 version = _views().getExecTickVersionDead(tick, true);
        vm.recordLogs();
        _fill(true, tick, 2 * _inFor(true, tick, WALL));
        assertEq(pair.deadTag(true, tick), FRESH_DRAINED, "a whole fill drains a FRESH slot FRESH");
        assertEq(pair.deadTag(false, tick), FRESH_POT, "the flip books FRESH");
        _assertDrainAndFlip(tick, version);
        _assertLayout(true, tick, "drain");
        _assertLayout(false, tick, "flip");
        uint256 root = vm.snapshotState();
        uint256 joined = _place(bob, tick, WALL / 5);
        assertEq(pair.deadTag(true, tick), ExecMath.SLOT_OPEN, "a join reopens a FRESH drain as a plain slot");
        assertEq(_dead(true, tick).filledYieldValue, WALL / 5, "a reopened slot's custody is the join's alone");
        assertEq(_views().getOrder(joined).entryFactor, RAY, "the reopening join enters at RAY");
        _assertLayout(true, tick, "join into a FRESH drain");
        vm.revertToState(root);
        _fill(false, tick, 2 * _inFor(false, tick, _dead(false, tick).potNorm));
        assertEq(pair.deadTag(false, tick), FRESH_DRAINED, "the re-flip drains its source FRESH");
        assertEq(pair.deadTag(true, tick), FRESH_POT, "the re-flip reopens the drained slot FRESH");
        _assertLayout(true, tick, "re-flip");
        _assertLayout(false, tick, "re-flip source");
    }

    function _freshRedemptions(int24 tick) internal {
        _redeemHalf(alice, tick, "FRESH pot");
        assertEq(pair.deadTag(true, tick), FRESH_POT, "a partial redemption keeps the slot FRESH");
        _assertLayout(true, tick, "partial redemption");
        _close(alice, tick, WAD);
        assertEq(_dead(true, tick).potNorm, 0, "the last redemption empties the pot");
        assertEq(_dead(true, tick).remainingFactor, 0, "an emptied FRESH slot reads factor 0");
        _assertLayout(true, tick, "last redemption");
        _deposit(carol, tick, WALL);
        assertEq(pair.deadTag(true, tick), FRESH_POT, "a deposit into an emptied FRESH slot keeps it FRESH");
        assertEq(_dead(true, tick).remainingFactor, RAY, "the emptied FRESH slot reopens at RAY");
        _assertLayout(true, tick, "redeposit");
    }

    function _dirtyDrain(int24 tick) internal {
        _deposit(carol, tick, WALL);
        uint256 member = _place(bob, tick, WALL / 2);
        _fill(true, tick, _inFor(true, tick, WALL) / 4);
        _cancel(bob, member);
        assertEq(pair.deadTag(true, tick), OPEN_POT, "the pot outlives its last member");
        vm.recordLogs();
        _fill(true, tick, 4 * _inFor(true, tick, WALL));
        OrderFilledData memory drain = _fillOf(tick);
        assertFalse(drain.massClosed, "a dirty drain keeps its version");
        assertEq(drain.filledYieldValueAfter, 0, "a dirty drain reports its custody released, not its stale word");
        assertEq(drain.outputOwedAfter, 0, "a dirty drain reports its pot released");
        assertEq(pair.deadTag(true, tick), ExecMath.SLOT_DRAINED, "a written pot-only slot drains without the bit");
        assertGt(_raw(true, tick).yieldFillAcc, 0, "the drained slot keeps its stale accumulator");
        _assertLayout(true, tick, "dirty drain");
        uint256 root = vm.snapshotState();
        _fill(false, tick, 2 * _inFor(false, tick, _dead(false, tick).potNorm));
        assertEq(pair.deadTag(true, tick), FRESH_POT, "the re-flip reopens a dirty drain FRESH");
        assertEq(
            _dead(true, tick).filledYieldValue, _dead(true, tick).potNorm, "the reopened custody is the booking's alone"
        );
        _assertLayout(true, tick, "booking into a dirty drain");
        _redeemHalf(carol, tick, "FRESH pot over a dirty drain");
        _assertLayout(true, tick, "redemption over a dirty drain");
        vm.revertToState(root);
        _place(bob, tick, WALL / 5);
        assertEq(pair.deadTag(true, tick), ExecMath.SLOT_OPEN, "a join reopens a dirty drain as a plain slot");
        assertEq(_raw(true, tick).filledYieldValue, WALL / 5, "the join overwrites the stale custody word");
        assertEq(_raw(true, tick).yieldFillAcc, 0, "the join overwrites the stale accumulator");
        assertEq(_raw(true, tick).scale, 0, "the join reopens at scale 0");
        _assertLayout(true, tick, "join into a dirty drain");
    }

    function _rescaleAfterAFreshFill(int24 tick) internal {
        vm.prank(address(factory));
        _views().setFees(0, 0, 0, 0);
        _deposit(alice, tick, WALL);
        vm.recordLogs();
        _fill(true, tick, _inFor(true, tick, WALL - WALL / 10_000_000));
        assertTrue(_logged(IUniPoolPairCore.ExecBucketRescaled.selector), "the FRESH fill rescaled its slot");
        assertEq(pair.deadTag(true, tick), OPEN_POT, "the rescaled slot dropped the bit");
        assertEq(_dead(true, tick).scale, 1, "the rescale wrote its scale");
        _assertLayout(true, tick, "rescale");
        _fill(true, tick, 2 * _inFor(true, tick, WALL));
        assertEq(pair.deadTag(true, tick), ExecMath.SLOT_DRAINED, "the rescaled pot drains without the bit");
        _fill(false, tick, 2 * _inFor(false, tick, _dead(false, tick).potNorm));
        assertEq(pair.deadTag(true, tick), FRESH_POT, "the re-flip reopens the rescaled drain FRESH");
        assertEq(_dead(true, tick).scale, 0, "a FRESH slot reads scale 0 over its stale word");
        _assertLayout(true, tick, "re-flip into a rescaled drain");
        uint256 joined = _place(bob, tick, WALL / 5);
        assertEq(_dead(true, tick).scale, 0, "the join writes the scale the tag stood for");
        assertEq(_views().getOrder(joined).entryScale, 0, "the join enters at scale 0");
        _assertLayout(true, tick, "join after a rescaled drain");
    }

    function _redeemHalf(address who, int24 tick, string memory where) internal {
        uint256 escrow = pair.ledger0().orderBalance;
        (uint256 previewed,) = _views().previewLiquidityClose(who, tick, WAD / 2);
        (uint256 paid,) = _close(who, tick, WAD / 2);
        assertEq(paid, previewed, string.concat("a redemption pays its preview @", where));
        assertEq(escrow - pair.ledger0().orderBalance, paid, string.concat("a redemption frees what it pays @", where));
    }

    function _assertDrainAndFlip(int24 tick, uint232 version) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool drained;
        bool booked;
        for (uint256 i; i < logs.length; i++) {
            if (_isDrainFill(logs[i], Ticks._calcTickId(tick, version))) drained = true;
            if (_isFreshBooking(logs[i], tick)) booked = true;
        }
        assertTrue(drained, "the drain's fill was reported");
        assertTrue(booked, "the flip's booking was reported");
    }

    function _fillOf(int24 tick) internal returns (OrderFilledData memory d_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            if (int24(uint24(uint256(logs[i].topics[1]) >> 232)) != tick) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0 || d.isLent) continue;
            (found, d_) = (true, d);
        }
        assertTrue(found, "the fill was reported");
    }

    function _isDrainFill(Vm.Log memory entry, TickId id) internal pure returns (bool found_) {
        if (entry.topics.length < 2 || entry.topics[0] != IUniPoolPairCore.OrderFilled.selector) return false;
        if (entry.topics[1] != bytes32(TickId.unwrap(id))) return false;
        OrderFilledData memory d = abi.decode(entry.data, (OrderFilledData));
        if (!d.inputIsToken0 || d.isLent) return false;
        assertFalse(d.massClosed, "a drain keeps its version");
        assertEq(d.remainingFactorAfter, 0, "a drain leaves nothing resting");
        assertEq(d.outputOwedAfter, 0, "a FRESH drain reports no pot");
        assertEq(d.filledYieldValueAfter, 0, "a FRESH drain reports its custody released");
        assertEq(d.yieldFillAccAfter, 0, "a FRESH drain reports no accumulator");
        found_ = true;
    }

    function _isFreshBooking(Vm.Log memory entry, int24 tick) internal view returns (bool found_) {
        if (entry.topics.length < 2 || entry.topics[0] != IUniPoolPairCore.ExecBucketPotUpdated.selector) return false;
        (bool inputIsToken0, uint256 potNorm) = abi.decode(entry.data, (bool, uint256));
        if (inputIsToken0) return false;
        ExecBucket memory b = _dead(false, tick);
        assertEq(potNorm, b.potNorm, "the FRESH booking reports its pot norm");
        assertEq(b.remainingFactor, RAY, "the FRESH booking reads RAY");
        assertEq(b.filledYieldValue, potNorm, "the FRESH booking's custody is its pot norm");
        assertEq(b.orderFixedNorm, potNorm, "the FRESH booking's whole norm is its pot norm");
        assertEq(b.count, 0, "the FRESH booking has no member");
        found_ = true;
    }

    function _logged(bytes32 selector) internal returns (bool found_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == selector) return true;
        }
    }

    function _deposit(address who, int24 tick, uint128 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, amount, 0, 0, address(0));
        vm.stopPrank();
        _check("deposit");
    }

    function _place(address who, int24 tick, uint128 amount) internal returns (uint256 orderId_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (orderId_,) = pair.placeOrderTracked(true, tick, amount, false, address(0));
        vm.stopPrank();
        _check("place");
    }

    function _cancel(address who, uint256 orderId) internal {
        vm.prank(who);
        pair.cancelOrder(orderId, 0, false, address(0));
        _check("cancel");
    }

    function _fill(bool isToken0Out, int24 tick, uint128 amountIn) internal {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        _check("fill");
    }

    function _close(address who, int24 tick, uint256 fractionWad) internal returns (uint256 paid0_, uint256 paid1_) {
        vm.prank(who);
        (paid0_, paid1_) = pair.closeLiquidity(tick, fractionWad, address(0));
        _check("close");
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_flattestCurve() public {
        _onEveryGrid(0);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_maxAMinGammaCurve() public {
        _onEveryGrid(1);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_minAMaxGammaCurve() public {
        _onEveryGrid(2);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_a10Gamma0001Curve() public {
        _onEveryGrid(3);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_defaultCurve() public {
        _onEveryGrid(4);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_a1000AtTheGammaKneeCurve() public {
        _onEveryGrid(5);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_a1000PastTheGammaKneeCurve() public {
        _onEveryGrid(6);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_a1000Gamma01Curve() public {
        _onEveryGrid(7);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_a10000Gamma01Curve() public {
        _onEveryGrid(8);
    }

    function test_freshPotSlot_everyPathReadsThroughItsTag_ceilingCurve() public {
        _onEveryGrid(9);
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_freshPotSlot_anyCellSequenceReadsThroughItsTag(uint256 seed, uint256 matrix) public {
        _open(_comboOf(matrix));
        FreshPotSlotHandler handler = new FreshPotSlotHandler(pair, token0, token1, pair.spotTick());
        for (uint256 i; i < 32; i++) {
            handler.step(uint256(keccak256(abi.encode(seed, i))));
            _assertWindow(handler.center(), handler.window(), "fuzz step");
            _check("fuzz step");
        }
    }

    function _onEverySampledCombo(uint256 curve, function(Combo memory, uint256) internal scenario) internal {
        for (uint256 t; t < TIERS; t++) {
            uint256 root = vm.snapshotState();
            Combo memory c = _sampled(curve, t);
            _open(c);
            scenario(c, uint256(keccak256(abi.encode(curve, t, uint256(0)))));
            vm.revertToState(root);
        }
    }

    function _seededCellSequence(Combo memory, uint256 seed) internal {
        FreshPotSlotHandler handler = new FreshPotSlotHandler(pair, token0, token1, pair.spotTick());
        for (uint256 i; i < SEEDED_STEPS; i++) {
            handler.step(uint256(keccak256(abi.encode(seed, i))));
            _check("seeded step");
            _assertWindow(handler.center(), handler.window(), "seeded step");
            _assertCellBooks(handler, "seeded step");
        }
        handler.exitEverything();
        _check("everyone out");
        _assertCellBooks(handler, "everyone out");
    }

    function _staleWordsLeakNothing(Combo memory c, uint256 garbage) internal {
        _fundEveryone();
        uint128 wall = uint128(100_000 * 10 ** c.decimals0);
        int24 tick = _tickBelowSpot(10);
        _do(alice, abi.encodeCall(IUniPoolPairCore.placeLiquidity, (tick, wall, 0, 0, address(0))));
        _sameAmountsWhateverTheRawWords(tick, _freshPotOps(tick, wall, alice), garbage, "a FRESH pot");
        uint256 root = vm.snapshotState();
        _do(taker, _fillCall(true, tick, _inFor(true, tick, wall) / 3));
        _sameAmountsWhateverTheRawWords(tick, _flipDestinationOps(tick, wall, alice), garbage, "a FRESH destination");
        vm.revertToState(root);
        _do(taker, _fillCall(true, tick, 2 * _inFor(true, tick, wall)));
        _sameAmountsWhateverTheRawWords(tick, _drainedOps(tick, wall, alice), garbage, "a FRESH drain");
        int24 dirty = _tickBelowSpot(12);
        _do(carol, abi.encodeCall(IUniPoolPairCore.placeLiquidity, (dirty, wall, 0, 0, address(0))));
        uint256 member = _orderOf(_do(bob, _placeCall(dirty, wall / 2)));
        _do(taker, _fillCall(true, dirty, _inFor(true, dirty, wall) / 4));
        _do(
            bob,
            abi.encodeCall(
                IUniPoolPairCore.cancelOrder, (member, 0, false, address(0), OrderBook.batchOf(address(pair), member))
            )
        );
        _do(taker, _fillCall(true, dirty, 4 * _inFor(true, dirty, wall)));
        assertEq(pair.deadTag(true, dirty), ExecMath.SLOT_DRAINED, "a written pot-only slot drains without the bit");
        _sameAmountsWhateverTheRawWords(dirty, _drainedOps(dirty, wall, carol), garbage, "a dirty drain");
        int24 emptied = _tickBelowSpot(14);
        _do(alice, abi.encodeCall(IUniPoolPairCore.placeLiquidity, (emptied, wall, 0, 0, address(0))));
        _do(alice, abi.encodeCall(IUniPoolPairCore.closeLiquidity, (emptied, WAD, address(0))));
        assertEq(pair.deadTag(true, emptied), FRESH_POT, "an emptied FRESH pot keeps the bit");
        _sameAmountsWhateverTheRawWords(emptied, _emptiedOps(emptied, wall), garbage, "an emptied FRESH pot");
    }

    function _freshPotOps(int24 tick, uint128 wall, address holder) internal view returns (Call[] memory ops_) {
        ops_ = new Call[](6);
        ops_[0] = Call({ who: bob, data: _placeCall(tick, wall / 4) });
        ops_[1] = Call({ who: taker, data: _fillCall(true, tick, _inFor(true, tick, wall) / 3) });
        ops_[2] = Call({ who: taker, data: _fillCall(true, tick, 2 * _inFor(true, tick, wall)) });
        ops_[3] = Call({ who: holder, data: abi.encodeCall(IUniPoolPairCore.closeLiquidity, (tick, WAD / 2, holder)) });
        ops_[4] = Call({ who: holder, data: abi.encodeCall(IUniPoolPairCore.closeLiquidity, (tick, WAD, holder)) });
        ops_[5] = Call({
            who: carol, data: abi.encodeCall(IUniPoolPairCore.placeLiquidity, (tick, wall / 3, 0, 0, address(0)))
        });
    }

    function _flipDestinationOps(int24 tick, uint128 wall, address holder) internal view returns (Call[] memory ops_) {
        uint256 pot1 = _dead(false, tick).potNorm;
        ops_ = new Call[](5);
        ops_[0] = Call({ who: taker, data: _fillCall(true, tick, _inFor(true, tick, wall) / 5) });
        ops_[1] = Call({ who: taker, data: _fillCall(true, tick, 2 * _inFor(true, tick, wall)) });
        ops_[2] = Call({ who: taker, data: _fillCall(false, tick, _inFor(false, tick, pot1) / 3) });
        ops_[3] = Call({ who: taker, data: _fillCall(false, tick, 2 * _inFor(false, tick, pot1)) });
        ops_[4] = Call({ who: holder, data: abi.encodeCall(IUniPoolPairCore.closeLiquidity, (tick, WAD / 2, holder)) });
    }

    function _drainedOps(int24 tick, uint128 wall, address holder) internal view returns (Call[] memory ops_) {
        uint256 pot1 = _dead(false, tick).potNorm;
        ops_ = new Call[](4);
        ops_[0] = Call({ who: taker, data: _fillCall(false, tick, 2 * _inFor(false, tick, pot1)) });
        ops_[1] = Call({ who: taker, data: _fillCall(false, tick, _inFor(false, tick, pot1) / 3) });
        ops_[2] = Call({ who: bob, data: _placeCall(tick, wall / 4) });
        ops_[3] = Call({ who: holder, data: abi.encodeCall(IUniPoolPairCore.closeLiquidity, (tick, WAD / 2, holder)) });
    }

    function _emptiedOps(int24 tick, uint128 wall) internal view returns (Call[] memory ops_) {
        ops_ = new Call[](2);
        ops_[0] =
            Call({ who: carol, data: abi.encodeCall(IUniPoolPairCore.placeLiquidity, (tick, wall, 0, 0, address(0))) });
        ops_[1] = Call({ who: bob, data: _placeCall(tick, wall / 4) });
    }

    function _sameAmountsWhateverTheRawWords(int24 tick, Call[] memory ops, uint256 garbage, string memory where)
        internal
    {
        uint256 root = vm.snapshotState();
        bytes32 asIs = _outcomes(tick, ops, true, where);
        vm.revertToState(root);
        _poison(true, tick, garbage);
        _poison(false, tick, uint256(keccak256(abi.encode(garbage))));
        bytes32 poisoned = _outcomes(tick, ops, false, where);
        vm.revertToState(root);
        _writeExplicitly(true, tick);
        _writeExplicitly(false, tick);
        bytes32 written = _outcomes(tick, ops, false, where);
        vm.revertToState(root);
        assertEq(poisoned, asIs, string.concat("a stale or unwritten word moved an amount @", where));
        assertEq(written, asIs, string.concat("the tag reads other amounts than the written words @", where));
    }

    function _outcomes(int24 tick, Call[] memory ops, bool mustSucceed, string memory where)
        internal
        returns (bytes32 digest_)
    {
        for (uint256 i; i < ops.length; i++) {
            uint256 root = vm.snapshotState();
            vm.prank(ops[i].who);
            (bool ok, bytes memory ret) = address(pair).call(ops[i].data);
            if (mustSucceed) assertTrue(ok, string.concat("a follow-up call reverted @", where));
            if (ok) OrderBook.keepReturned(address(pair), ops[i].data, ret);
            if (ok) _check(where);
            digest_ = keccak256(abi.encode(digest_, ok, ret, _stateDigest(tick)));
            vm.revertToState(root);
        }
    }

    function _stateDigest(int24 tick) internal view returns (bytes32 digest_) {
        digest_ = keccak256(abi.encode(_dead(true, tick), _dead(false, tick), _views().getFlipCell(tick)));
        digest_ = keccak256(abi.encode(digest_, pair.ledger0(), pair.ledger1()));
        address[4] memory who = [alice, bob, carol, taker];
        for (uint256 i; i < who.length; i++) {
            (uint256 owed0, uint256 owed1) = _views().previewLiquidityClose(who[i], tick, WAD);
            digest_ = keccak256(abi.encode(digest_, owed0, owed1, token0.balanceOf(who[i]), token1.balanceOf(who[i])));
        }
        uint256 last = _views().getNextOrderId() - 1;
        digest_ = keccak256(abi.encode(digest_, _views().getOrder(last), _views().getOrderValue(last)));
    }

    function _assertLiveFires(Combo memory c, uint256 word) internal {
        _fundEveryone();
        uint128 wall = uint128(100_000 * 10 ** c.decimals0);
        int24 tick = _tickBelowSpot(10);
        _do(alice, abi.encodeCall(IUniPoolPairCore.placeLiquidity, (tick, wall, 0, 0, address(0))));
        _assertEveryCustodyPathAsserts(tick, wall, word, "a FRESH pot");
        uint256 member = _orderOf(_do(bob, _placeCall(tick, wall / 4)));
        _assertEveryCustodyPathAsserts(tick, wall, word, "a written pot with a member");
        Call memory exit = Call({
            who: bob,
            data: abi.encodeCall(
                IUniPoolPairCore.cancelOrder, (member, 0, false, address(0), OrderBook.batchOf(address(pair), member))
            )
        });
        _expectAssert(true, tick, 0, exit, "a member's exit over a parked word with no pot");
        _expectRevert(true, tick, word, exit, "a member's exit over any parked word");
        _do(
            bob,
            abi.encodeCall(
                IUniPoolPairCore.cancelOrder, (member, 0, false, address(0), OrderBook.batchOf(address(pair), member))
            )
        );
        _do(taker, _fillCall(true, tick, 4 * _inFor(true, tick, wall)));
        assertEq(pair.deadTag(true, tick), ExecMath.SLOT_DRAINED, "the written pot drains without the bit");
        uint256 pot1 = _dead(false, tick).potNorm;
        _expectAssert(true, tick, word, Call({ who: bob, data: _placeCall(tick, wall / 4) }), "a join into a drain");
        _expectAssert(
            true,
            tick,
            word,
            Call({ who: taker, data: _fillCall(false, tick, 2 * _inFor(false, tick, pot1)) }),
            "a flip into a drain"
        );
        _expectAssert(
            false,
            tick,
            word,
            Call({ who: taker, data: _fillCall(false, tick, _inFor(false, tick, pot1) / 3) }),
            "a FRESH destination's partial fill"
        );
        _expectAssert(
            false,
            tick,
            word,
            Call({ who: taker, data: _fillCall(false, tick, 2 * _inFor(false, tick, pot1)) }),
            "a FRESH destination's drain"
        );
        _expectAssertView(false, tick, word, "a FRESH destination's getter");
    }

    function _assertEveryCustodyPathAsserts(int24 tick, uint128 wall, uint256 word, string memory where) internal {
        _expectAssert(
            true,
            tick,
            word,
            Call({
                who: carol, data: abi.encodeCall(IUniPoolPairCore.placeLiquidity, (tick, wall / 3, 0, 0, address(0)))
            }),
            string.concat("a booking into ", where)
        );
        _expectAssert(
            true,
            tick,
            word,
            Call({ who: taker, data: _fillCall(true, tick, _inFor(true, tick, wall) / 3) }),
            string.concat("a partial fill of ", where)
        );
        _expectAssert(
            true,
            tick,
            word,
            Call({ who: taker, data: _fillCall(true, tick, 4 * _inFor(true, tick, wall)) }),
            string.concat("a whole fill of ", where)
        );
        _expectAssert(
            true, tick, word, Call({ who: bob, data: _placeCall(tick, wall / 5) }), string.concat("a join into ", where)
        );
        _expectAssert(
            true,
            tick,
            word,
            Call({ who: alice, data: abi.encodeCall(IUniPoolPairCore.closeLiquidity, (tick, WAD / 2, address(0))) }),
            string.concat("a redemption from ", where)
        );
        _expectAssertView(true, tick, word, string.concat("the getter of ", where));
    }

    function _expectAssert(bool isToken0, int24 tick, uint256 word, Call memory call, string memory where) internal {
        uint256 root = vm.snapshotState();
        _corruptCustody(isToken0, tick, word);
        vm.prank(call.who);
        (bool ok, bytes memory ret) = address(pair).call(call.data);
        assertFalse(ok, string.concat("a parked custody word was spent @", where));
        assertEq(ret, stdError.assertionError, string.concat("a parked custody word did not assert @", where));
        vm.revertToState(root);
    }

    function _expectRevert(bool isToken0, int24 tick, uint256 word, Call memory call, string memory where) internal {
        uint256 root = vm.snapshotState();
        _corruptCustody(isToken0, tick, word);
        vm.prank(call.who);
        (bool ok,) = address(pair).call(call.data);
        assertFalse(ok, string.concat("a parked custody word was spent @", where));
        vm.revertToState(root);
    }

    function _expectAssertView(bool isToken0, int24 tick, uint256 word, string memory where) internal {
        uint256 root = vm.snapshotState();
        _corruptCustody(isToken0, tick, word);
        (bool ok, bytes memory ret) =
            address(pair).staticcall(abi.encodeCall(IUniPoolPairViews.getExecBucketDead, (tick, isToken0)));
        assertFalse(ok, string.concat("a parked custody word was read @", where));
        assertEq(ret, stdError.assertionError, string.concat("a parked custody word did not assert @", where));
        vm.revertToState(root);
    }

    function _fundEveryone() internal {
        address[4] memory who = [alice, bob, carol, taker];
        for (uint256 i; i < who.length; i++) {
            token0.mint(who[i], 10 ** 40);
            token1.mint(who[i], 10 ** 40);
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _do(address who, bytes memory data) internal returns (bytes memory ret_) {
        vm.prank(who);
        bool ok;
        (ok, ret_) = address(pair).call(data);
        assertTrue(ok, "a scenario call reverted");
        OrderBook.keepReturned(address(pair), data, ret_);
        _check("scenario call");
    }

    function _orderOf(bytes memory ret) internal pure returns (uint256 id_) {
        (id_,) = abi.decode(ret, (uint256, uint128));
    }

    function _placeCall(int24 tick, uint128 amount) internal pure returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.placeOrder, (true, tick, amount, false, address(0)));
    }

    function _fillCall(bool isToken0Out, int24 tick, uint128 amountIn) internal view returns (bytes memory data_) {
        data_ = abi.encodeCall(
            IUniPoolPairCore.fillTick,
            (FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }))
        );
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_flattestCurve() public {
        _onEverySampledCombo(0, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_maxAMinGammaCurve() public {
        _onEverySampledCombo(1, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_minAMaxGammaCurve() public {
        _onEverySampledCombo(2, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_a10Gamma0001Curve() public {
        _onEverySampledCombo(3, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_defaultCurve() public {
        _onEverySampledCombo(4, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_a1000AtTheGammaKneeCurve() public {
        _onEverySampledCombo(5, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_a1000PastTheGammaKneeCurve() public {
        _onEverySampledCombo(6, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_a1000Gamma01Curve() public {
        _onEverySampledCombo(7, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_a10000Gamma01Curve() public {
        _onEverySampledCombo(8, _seededCellSequence);
    }

    function test_cellMoney_seededSequencesNeverShortNorMispayAnyone_ceilingCurve() public {
        _onEverySampledCombo(9, _seededCellSequence);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_flattestCurve() public {
        _onEverySampledCombo(0, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_maxAMinGammaCurve() public {
        _onEverySampledCombo(1, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_minAMaxGammaCurve() public {
        _onEverySampledCombo(2, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_a10Gamma0001Curve() public {
        _onEverySampledCombo(3, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_defaultCurve() public {
        _onEverySampledCombo(4, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_a1000AtTheGammaKneeCurve() public {
        _onEverySampledCombo(5, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_a1000PastTheGammaKneeCurve() public {
        _onEverySampledCombo(6, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_a1000Gamma01Curve() public {
        _onEverySampledCombo(7, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_a10000Gamma01Curve() public {
        _onEverySampledCombo(8, _staleWordsLeakNothing);
    }

    function test_cellMoney_staleAndUnwrittenWordsLeakNothing_ceilingCurve() public {
        _onEverySampledCombo(9, _staleWordsLeakNothing);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_flattestCurve() public {
        _onEverySampledCombo(0, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_maxAMinGammaCurve() public {
        _onEverySampledCombo(1, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_minAMaxGammaCurve() public {
        _onEverySampledCombo(2, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_a10Gamma0001Curve() public {
        _onEverySampledCombo(3, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_defaultCurve() public {
        _onEverySampledCombo(4, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_a1000AtTheGammaKneeCurve() public {
        _onEverySampledCombo(5, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_a1000PastTheGammaKneeCurve() public {
        _onEverySampledCombo(6, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_a1000Gamma01Curve() public {
        _onEverySampledCombo(7, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_a10000Gamma01Curve() public {
        _onEverySampledCombo(8, _assertLiveFires);
    }

    function test_cellMoney_everyCustodyPathAssertsOnAParkedWord_ceilingCurve() public {
        _onEverySampledCombo(9, _assertLiveFires);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_cellMoney_anySequenceNeverShortsNorMispaysAnyone(uint256 seed, uint256 matrix) public {
        Combo memory c = _comboOf(matrix);
        _open(c);
        _seededCellSequence(c, seed);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_cellMoney_anyStaleOrUnwrittenWordLeaksNothing(uint256 garbage, uint256 matrix) public {
        Combo memory c = _comboOf(matrix);
        _open(c);
        _staleWordsLeakNothing(c, garbage);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_cellMoney_anyParkedCustodyWordAsserts(uint256 word, uint256 matrix) public {
        Combo memory c = _comboOf(matrix);
        _open(c);
        _assertLiveFires(c, word);
    }
}
