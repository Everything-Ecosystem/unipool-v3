// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    ExecBucket,
    ExecBucketData,
    ExecBucketRescaledData,
    FillTickParams,
    Order,
    OrderFilledData,
    OrderPlacedData,
    OrderValue,
    SwapParams,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { LiquidityCellDrainHarness, deployLiquidityCellDrainHarness } from "../harness/LiquidityCellDrainHarness.t.sol";
import { ExecBucketReplay } from "../utils/ExecBucketReplay.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BucketRescaleFixture } from "./UniPoolPairBucketRescale.t.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;

contract UniPoolPairLiquidityCellDrainTest is UniPoolPairLiquidityPositionFixture {
    uint128 internal constant WALL = 100_000e18 + 31_337;

    struct Flip {
        uint128 value;
        uint128 idle;
        uint232 destVersion;
    }

    struct Row {
        uint256 remainingFactor;
        uint256 count;
        uint256 orderFixedNorm;
        uint256 outputOwed;
        uint256 filledYieldValue;
        uint256 yieldFillAcc;
        uint256 potNorm;
        uint256 scale;
    }

    mapping(bool => mapping(TickId => Row)) internal replayed;
    mapping(bool => mapping(TickId => Row)) internal naive;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployLiquidityCellDrainHarness()));
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _listed(bool isToken0, int24 tick) internal view returns (bool listed_) {
        listed_ = LiquidityCellDrainHarness(address(pair)).execBitmapSet(isToken0, tick);
    }

    function _version(bool isToken0, int24 tick) internal view returns (uint232 version_) {
        version_ = _views().getExecTickVersionDead(tick, isToken0);
    }

    function _raw(bool isToken0, int24 tick) internal view returns (ExecBucket memory bucket_) {
        uint232 version = _version(isToken0, tick);
        bucket_ = isToken0
            ? pair.getExecBucketDead0AtVersion(tick, version)
            : pair.getExecBucketDead1AtVersion(tick, version);
    }

    function _isEmpty(ExecBucket memory b) internal pure returns (bool empty_) {
        ExecBucket memory zero;
        empty_ = keccak256(abi.encode(b)) == keccak256(abi.encode(zero));
    }

    function _lastFlip(bool fromToken0) internal returns (Flip memory flip_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length < 3 || logs[i].topics[0] != IUniPoolPairCore.OrderFlipped.selector) continue;
            if ((logs[i].topics[2] != bytes32(0)) != fromToken0) continue;
            (flip_.value, flip_.idle, flip_.destVersion) = abi.decode(logs[i].data, (uint128, uint128, uint232));
        }
    }

    function _consumedFill(TickId id) internal returns (bool found_, OrderFilledData memory d_, uint256 flipped_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                (uint128 value,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
                flipped_ += value;
            }
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            if (logs[i].topics[1] != bytes32(TickId.unwrap(id))) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (d.remainingFactorAfter == 0) (found_, d_) = (true, d);
        }
    }

    function _placePlain(address who, int24 tick, uint128 amount) internal returns (uint256 orderId_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (orderId_,) = pair.placeOrderTracked(true, tick, amount, false, address(0));
        vm.stopPrank();
        _ok("place");
    }

    function _placeLent(address who, int24 tick, uint128 amount) internal returns (uint256 orderId_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (orderId_,) = pair.placeOrderTracked(true, tick, amount, true, address(0));
        vm.stopPrank();
        _ok("placeLent");
    }

    function _cancel(address who, uint256 orderId) internal {
        vm.prank(who);
        pair.cancelOrder(orderId, 0, false, address(0));
        _ok("cancel");
    }

    function _swapOut(bool isToken0Out, uint128 amountIn) internal {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        _ok("swap");
    }

    function _fillOut(int24 tick, uint256 out) internal returns (uint128 filled_) {
        uint256 b = TickMath._calcPriceAtTick(tick, tickGrid);
        filled_ = _fill(true, tick, uint128(Sweep._outToIn(true, out, b, 1, 1)));
    }

    function test_fillTick_aPotOnlyWallConsumedWhole_drainsInPlaceAndReadsEmpty() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint232 version = _version(true, tick);
        assertEq(_dead(true, tick).remainingFactor, RAY, "the pot rests at RAY");
        vm.recordLogs();
        _fill(true, tick, 150_000e18);
        (bool found, OrderFilledData memory closed, uint256 flipped) = _consumedFill(Ticks._calcTickId(tick, version));
        assertTrue(found, "the consume reports the slot consumed whole");
        assertFalse(closed.massClosed, "a drain is reported as no close: the version stays");
        assertGt(flipped, 0, "the fill flipped the pot's tranche");
        assertEq(closed.remainingFactorAfter, 0, "nothing rests on the slot");
        assertEq(closed.outputOwedAfter, 0, "the fill reports the reserved residue released");
        assertEq(closed.filledYieldValueAfter, 0, "the fill reports the custody residue released");
        assertEq(_version(true, tick), version, "the version did not move");
        assertTrue(_isEmpty(_dead(true, tick)), "the getter reads the empty slot");
        ExecBucket memory raw = _raw(true, tick);
        assertGt(raw.potNorm, 0, "the slot kept its pot word");
        assertGt(raw.orderFixedNorm, 0, "the slot kept its norm word");
        assertEq(raw.count, 0, "no member on the drained slot");
        assertEq(raw.outputOwed, 0, "the drain released the reserved residue");
        assertEq(_dead(true, tick).filledYieldValue, 0, "the drain released the custody residue");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0, 0, "the token0 leg was consumed whole");
        assertGt(x1, 0, "the proceeds rest on the token1 leg");
        assertEq(_cell(tick).totalShares, WALL, "a drain never mints or burns");
    }

    function test_fillTick_aDrainedTick_deliversNothingFromTheOtherMakersEscrow() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint256 other = _placePlain(bob, tick - 1, 50_000e18 + 3);
        _fill(true, tick, 150_000e18);
        assertTrue(_isEmpty(_dead(true, tick)), "the pot-only wall drained in place");
        uint256 escrow = pair.ledger0().orderBalance;
        token1.mint(taker, 150_000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 150_000e18, amountOut: 0, to: taker }));
        vm.stopPrank();
        assertEq(pair.ledger0().orderBalance, escrow, "the other maker's escrow is untouched");
        _cancel(bob, other);
    }

    function test_fillTick_oneUnitShortOfTheWholeWall_leavesTheSlotOpen() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint232 version = _version(true, tick);
        _fillOut(tick, WALL - 1);
        ExecBucket memory open = _dead(true, tick);
        assertEq(_version(true, tick), version, "a partial fill never moves the version");
        assertGt(open.potNorm, 0, "the pot still rests");
        assertEq(open.potNorm, open.orderFixedNorm, "the pot is the slot's whole norm");
        assertGt(open.remainingFactor, 0, "the slot still rests");
        (uint256 x0,) = _legs(tick);
        assertGt(x0, 0, "the token0 leg still rests");
        _fill(true, tick, 150_000e18);
        assertEq(_version(true, tick), version, "the rest of the pot drains in place");
        assertTrue(_isEmpty(_dead(true, tick)), "the drained slot reads as an empty slot");
    }

    function test_swap_reflipInTheSameBlock_reopensTheDrainedSlotAsAFreshVersionOpens() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint232 version0 = _version(true, tick);
        uint232 version1 = _version(false, tick);
        _swapOut(true, 400_000e18);
        assertTrue(_isEmpty(_dead(true, tick)), "the token0 slot drained");
        vm.recordLogs();
        _swapOut(false, 800_000e18);
        Flip memory back = _lastFlip(false);
        assertGt(back.value, 0, "the token1 pot flipped back");
        assertEq(back.idle, 0, "the flip booked a pot");
        assertEq(back.destVersion, version0, "the flip rests under the drained slot's version");
        assertEq(_version(true, tick), version0, "the token0 version did not move");
        assertEq(_version(false, tick), version1, "the token1 pot drained in place too");
        assertTrue(_isEmpty(_dead(false, tick)), "the token1 slot drained");
        ExecBucket memory reopened = _dead(true, tick);
        assertEq(reopened.remainingFactor, RAY, "reopened at RAY");
        assertEq(reopened.count, 0, "no member");
        assertEq(reopened.scale, 0, "a fresh scale");
        assertEq(reopened.yieldFillAcc, 0, "a fresh accumulator");
        assertEq(reopened.outputOwed, 0, "nothing reserved");
        assertEq(reopened.potNorm, back.value, "the pot holds the flipped value alone");
        assertEq(reopened.orderFixedNorm, back.value, "the norm holds the flipped value alone");
        assertEq(reopened.filledYieldValue, back.value, "the custody mirror holds the flipped value alone");
        (uint256 paid0, uint256 paid1) = _views().previewLiquidityClose(alice, tick, WAD);
        assertEq(paid0, back.value, "the holder owns the reopened pot whole");
        (uint256 got0, uint256 got1) = _close(alice, tick, WAD);
        assertEq(got0, paid0, "the close pays its preview in token0");
        assertEq(got1, paid1, "the close pays its preview in token1");
        assertTrue(_isEmpty(_dead(true, tick)), "the last redeemer empties the reopened slot");
    }

    function test_placeOrder_intoADrainedSlot_opensAtRayWithAFreshAccumulator() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint256 early = _placePlain(bob, tick, 20_000e18 + 77);
        _fill(true, tick, 10_000e18 + 3);
        _cancel(bob, early);
        uint232 version = _version(true, tick);
        _fill(true, tick, 150_000e18);
        assertEq(_version(true, tick), version, "the pot-only wall drained in place");
        assertGt(_raw(true, tick).yieldFillAcc, 0, "the drained cohort left an accumulator behind");
        uint256 late = _placePlain(carol, tick, 30_000e18 + 1);
        Order memory o = _views().getOrder(late);
        assertEq(o.bucketVersion, version, "the order joins the drained slot's version");
        assertEq(o.entryFactor, RAY, "the order opens the slot at RAY");
        assertEq(o.entryScale, 0, "the order starts at a fresh scale");
        assertEq(o.yieldAccEntry, 0, "the order starts at a fresh accumulator");
        ExecBucket memory b = _dead(true, tick);
        assertEq(b.potNorm, 0, "the drained pot word is cleared");
        assertEq(b.orderFixedNorm, 30_000e18 + 1, "the norm holds the order alone");
        assertEq(b.count, 1, "one member");
        assertEq(b.filledYieldValue, 30_000e18 + 1, "the custody mirror holds the order alone");
        vm.recordLogs();
        _fill(true, tick, 4000e18 + 9);
        uint256 kept = _keptProceeds();
        OrderValue memory v = _views().getOrderValue(late);
        assertGt(kept, 0, "the fill booked proceeds");
        assertLe(v.fixedOutput, kept, "the member draws no fill it did not rest for");
        assertGe(v.fixedOutput + 1, kept, "the sole member draws the whole kept tranche");
        _cancel(carol, late);
        _close(alice, tick, WAD);
    }

    function _keptProceeds() internal returns (uint256 kept_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 flipped;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                (uint128 value,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
                flipped += value;
            }
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            kept_ += d.makerOutput + d.makerFee;
        }
        kept_ -= flipped;
    }

    function test_fillTick_aWallWithAMemberConsumedWhole_stillBumpsItsVersion() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint256 id = _placePlain(bob, tick, 20_000e18 + 77);
        uint232 version = _version(true, tick);
        _fill(true, tick, 200_000e18);
        assertEq(_version(true, tick), version + 1, "a slot with a member to settle moves to a new version");
        assertTrue(_views().getOrderValue(id).closed, "the member reads its slot closed");
        assertGt(_views().getOrderValue(id).fixedOutput, 0, "the member is owed its fills");
        _cancel(bob, id);
        _close(alice, tick, WAD);
    }

    function test_closeLiquidity_theLastCloseOnADrainedSide_keepsTheOtherMakersEscrowReserved() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint256 other = _placePlain(bob, tick - 1, 50_000e18 + 3);
        _fill(true, tick, 150_000e18);
        assertTrue(_isEmpty(_dead(true, tick)), "the pot-only slot drained in place");
        uint256 escrowBefore = pair.ledger0().orderBalance;
        (int256 ownerlessBefore,) = _views().getRoundingSurplus(true);
        _close(alice, tick, WAD);
        assertEq(pair.ledger0().orderBalance, escrowBefore, "a drained side's last close frees no token0 escrow");
        OrderValue memory v = _views().getOrderValue(other);
        assertGe(pair.ledger0().orderBalance, v.principal, "the escrow still reserves the other maker's wall");
        (int256 ownerlessAfter,) = _views().getRoundingSurplus(true);
        assertEq(ownerlessAfter, ownerlessBefore, "the close made no token0 ownerless");
        _cancel(bob, other);
    }

    function test_cancelOrder_theLastLentMemberBesideADrainedSlot_unlistsTheTick() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 150_000e18);
        assertTrue(_isEmpty(_dead(true, tick)), "the pot-only slot drained in place");
        assertGt(_raw(true, tick).potNorm, 0, "the drained slot kept its pot word");
        uint256 lent = _placeLent(bob, tick, 20_000e18 + 5);
        assertTrue(_listed(true, tick), "the lent order lists the tick");
        _cancel(bob, lent);
        assertFalse(_listed(true, tick), "the last lent member out unlists a tick whose dead slot drained");
        _close(alice, tick, WAD);
    }

    function test_closeLiquidity_theLastCloseOfAFreshPot_unlistsATickNothingElseRestsOn() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        assertEq(_raw(true, tick).remainingFactor, 0, "the pot rests FRESH: its factor is the tag's");
        assertEq(_dead(true, tick).remainingFactor, RAY, "the FRESH pot reads RAY");
        assertTrue(_listed(true, tick), "the pot lists the tick");
        _close(alice, tick, WAD);
        assertEq(_dead(true, tick).potNorm, 0, "the last close emptied the pot");
        assertFalse(_listed(true, tick), "an emptied FRESH pot with no lent member unlists the tick");
    }

    function test_closeLiquidity_theLastCloseOfAFreshPot_keepsTheTickItsLentOrderRestsOnListed() public {
        int24 tick = _spotTick();
        uint256 lent = _placeLent(bob, tick, 20_000e18 + 5);
        _deposit(alice, tick, WALL, 0);
        assertEq(_raw(true, tick).remainingFactor, 0, "the pot rests FRESH beside the lent order");
        _close(alice, tick, WAD);
        assertEq(_dead(true, tick).potNorm, 0, "the last close emptied the pot");
        assertTrue(_listed(true, tick), "the lent order still lists the tick");
        _swapOut(true, 300_000e18);
        assertLt(_views().getExecBucket(tick, true).remainingFactor, RAY, "a swap fills the lent order it lists");
        _cancel(bob, lent);
    }

    function test_replay_aDrainResetsItsSlot_soEachReopenReplaysAsAFreshVersion() public {
        _setFeesZero();
        int24 tick = _spotTick();
        vm.recordLogs();
        _deposit(alice, tick, WALL, 0);
        _drainARescaledPot(tick, 20_000e18 + 77);
        _replay();
        _assertReplayed(true, tick, "the first drain");
        _assertReplayed(false, tick, "the flipped pot");
        _fill(false, tick, 300_000e18);
        _replay();
        assertEq(_dead(true, tick).scale, 0, "the flip back reopened the drained slot at scale zero");
        assertFalse(_naiveReplays(true, tick), "without the reset the flip back replays the drained scale");
        _assertReplayed(true, tick, "the flip back's reopen");
        _assertReplayed(false, tick, "the token1 drain");
        _drainARescaledPot(tick, 10_000e18 + 9);
        uint256 member = _placePlain(carol, tick, 30_000e18 + 1);
        _replay();
        assertEq(_dead(true, tick).potNorm, 0, "the order reopened the drained slot without its pot");
        assertFalse(_naiveReplays(true, tick), "without the reset the order replays the drained pot and scale");
        _assertReplayed(true, tick, "the order's reopen");
        _fill(true, tick, 4000e18 + 9);
        _cancel(carol, member);
        _close(alice, tick, WAD);
        _replay();
        _assertReplayed(true, tick, "the wind-down token0");
        _assertReplayed(false, tick, "the wind-down token1");
    }

    function _drainARescaledPot(int24 tick, uint128 memberAmount) internal {
        uint256 early = _placePlain(bob, tick, memberAmount);
        _fill(true, tick, memberAmount / 2);
        _cancel(bob, early);
        ExecBucket memory potOnly = _dead(true, tick);
        _fillOut(tick, ExecMath._bucketResting(potOnly.orderFixedNorm, potOnly.remainingFactor) * 9_999_999 / 1e7);
        assertEq(_dead(true, tick).scale, potOnly.scale + 1, "the pot-only slot rescaled");
        assertGt(_dead(true, tick).yieldFillAcc, 0, "the departed member left an accumulator");
        uint232 version = _version(true, tick);
        _fill(true, tick, 150_000e18);
        assertEq(_version(true, tick), version, "the rescaled pot drained in place");
        assertTrue(_isEmpty(_dead(true, tick)), "the drained slot reads as an empty slot");
    }

    function _replay() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            if (sig == IUniPoolPairCore.OrderPlaced.selector) {
                OrderPlacedData memory d = abi.decode(logs[i].data, (OrderPlacedData));
                if (d.isLent) continue;
                _applyPlacement(replayed[d.inputIsToken0][d.bucketTickId], d);
                _applyPlacement(naive[d.inputIsToken0][d.bucketTickId], d);
            } else if (sig == IUniPoolPairCore.ExecBucketUpdated.selector) {
                ExecBucketData memory d = abi.decode(logs[i].data, (ExecBucketData));
                if (d.isLent) continue;
                TickId id = TickId.wrap(uint256(logs[i].topics[1]));
                _applySnapshot(replayed[d.inputIsToken0][id], d);
                _applySnapshot(naive[d.inputIsToken0][id], d);
            } else if (sig == IUniPoolPairCore.ExecBucketPotUpdated.selector) {
                ExecBucketData memory d = ExecBucketReplay.potSnapshot(logs[i].data);
                TickId id = TickId.wrap(uint256(logs[i].topics[1]));
                _applySnapshot(replayed[d.inputIsToken0][id], d);
                _applySnapshot(naive[d.inputIsToken0][id], d);
            } else if (sig == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
                if (d.isLent) continue;
                TickId id = TickId.wrap(uint256(logs[i].topics[1]));
                _applyFill(replayed[d.inputIsToken0][id], d, true);
                _applyFill(naive[d.inputIsToken0][id], d, false);
            } else if (sig == IUniPoolPairCore.ExecBucketRescaled.selector) {
                ExecBucketRescaledData memory d = abi.decode(logs[i].data, (ExecBucketRescaledData));
                if (d.isLent) continue;
                TickId id = TickId.wrap(uint256(logs[i].topics[1]));
                _applyRescale(replayed[d.inputIsToken0][id], d);
                _applyRescale(naive[d.inputIsToken0][id], d);
            } else if (sig == IUniPoolPairCore.OutputOwedUpdated.selector) {
                (bool inputIsToken0, bool isLent, uint256 outputOwed) = abi.decode(logs[i].data, (bool, bool, uint256));
                if (isLent) continue;
                TickId id = TickId.wrap(uint256(logs[i].topics[1]));
                replayed[inputIsToken0][id].outputOwed = outputOwed;
                naive[inputIsToken0][id].outputOwed = outputOwed;
            }
        }
        vm.recordLogs();
    }

    function _applyPlacement(Row storage row, OrderPlacedData memory d) internal {
        row.remainingFactor = d.remainingFactor;
        row.count = d.count;
        row.orderFixedNorm = d.orderFixedNorm;
        row.filledYieldValue = d.filledYieldValue;
    }

    function _applySnapshot(Row storage row, ExecBucketData memory d) internal {
        row.remainingFactor = d.remainingFactor;
        row.count = d.count;
        row.orderFixedNorm = d.orderFixedNorm;
        row.outputOwed = d.outputOwed;
        row.filledYieldValue = d.filledYieldValue;
        row.yieldFillAcc = d.yieldFillAcc;
        row.potNorm = d.potNorm;
    }

    function _applyFill(Row storage row, OrderFilledData memory d, bool drainResets) internal {
        if (d.massClosed) return;
        if (d.remainingFactorAfter != 0) {
            row.remainingFactor = d.remainingFactorAfter;
            row.outputOwed = d.outputOwedAfter;
            row.filledYieldValue = d.filledYieldValueAfter;
            row.yieldFillAcc = d.yieldFillAccAfter;
        } else if (drainResets) {
            row.remainingFactor = 0;
            row.orderFixedNorm = 0;
            row.outputOwed = 0;
            row.filledYieldValue = 0;
            row.yieldFillAcc = 0;
            row.potNorm = 0;
            row.scale = 0;
        }
    }

    function _applyRescale(Row storage row, ExecBucketRescaledData memory d) internal {
        row.scale = d.scale;
        row.remainingFactor = d.remainingFactor;
        row.orderFixedNorm = d.orderFixedNorm;
        row.potNorm = d.potNorm;
    }

    function _assertReplayed(bool isToken0, int24 tick, string memory label) internal view {
        Row storage row = replayed[isToken0][Ticks._calcTickId(tick, _version(isToken0, tick))];
        ExecBucket memory b = _dead(isToken0, tick);
        assertEq(row.remainingFactor, b.remainingFactor, string.concat(label, ": remainingFactor"));
        assertEq(row.count, b.count, string.concat(label, ": count"));
        assertEq(row.orderFixedNorm, b.orderFixedNorm, string.concat(label, ": orderFixedNorm"));
        assertEq(row.outputOwed, b.outputOwed, string.concat(label, ": outputOwed"));
        assertEq(row.filledYieldValue, b.filledYieldValue, string.concat(label, ": filledYieldValue"));
        assertEq(row.yieldFillAcc, b.yieldFillAcc, string.concat(label, ": yieldFillAcc"));
        assertEq(row.potNorm, b.potNorm, string.concat(label, ": potNorm"));
        assertEq(row.scale, b.scale, string.concat(label, ": scale"));
    }

    function _naiveReplays(bool isToken0, int24 tick) internal view returns (bool same_) {
        Row storage row = naive[isToken0][Ticks._calcTickId(tick, _version(isToken0, tick))];
        ExecBucket memory b = _dead(isToken0, tick);
        same_ = row.remainingFactor == b.remainingFactor && row.count == b.count
            && row.orderFixedNorm == b.orderFixedNorm && row.outputOwed == b.outputOwed
            && row.filledYieldValue == b.filledYieldValue && row.yieldFillAcc == b.yieldFillAcc
            && row.potNorm == b.potNorm && row.scale == b.scale;
    }

    function test_closeLiquidity_afterADrainAndAReflip_paysEachHolderItsPreview() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _deposit(bob, tick, 40_000e18 + 11, 0);
        _swapOut(true, 400_000e18);
        _swapOut(false, 800_000e18);
        (uint256 a0, uint256 a1) = _views().previewLiquidityClose(alice, tick, 5e17);
        (uint256 got0, uint256 got1) = _close(alice, tick, 5e17);
        assertEq(got0, a0, "alice's half close pays its token0 preview");
        assertEq(got1, a1, "alice's half close pays its token1 preview");
        (uint256 b0, uint256 b1) = _views().previewLiquidityClose(bob, tick, WAD);
        (got0, got1) = _close(bob, tick, WAD);
        assertEq(got0, b0, "bob's close pays its token0 preview");
        assertEq(got1, b1, "bob's close pays its token1 preview");
        _close(alice, tick, WAD);
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0 + x1, 0, "the last redeemer empties the cell");
    }
}

contract UniPoolPairLiquidityCellDrainRescaleTest is BucketRescaleFixture {
    function _cancelOf(address who, uint256 orderId) internal {
        vm.prank(who);
        pair.cancelOrder(orderId, 0, false, address(0));
    }

    function test_placeOrder_intoADrainedRescaledPot_reopensItAtScaleZero() public {
        uint256 first = _place(whale, 1e12);
        _fillToTheClamp(true, TICK);
        token0.mint(minnow, 1e9 + 7);
        vm.startPrank(minnow);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(TICK, 1e9 + 7, 0, 0, address(0));
        vm.stopPrank();
        _fillBooked(true, TICK, 3e8);
        _cancelOf(whale, first);
        uint232 version = _views().getExecTickVersionDead(TICK, true);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the pot-only slot rescaled once");
        _fillBooked(true, TICK, 1e12);
        assertEq(_views().getExecTickVersionDead(TICK, true), version, "the rescaled pot drained in place");
        uint256 bookedBefore = bookedProceeds;
        uint256 second = _place(alice, 1e12 + 3);
        assertEq(_views().getOrder(second).bucketVersion, version, "the order reopens the drained slot");
        assertEq(_views().getOrder(second).entryScale, 0, "the order registers at scale zero");
        ExecBucket memory reopened = _bucketAt(true, TICK, false);
        assertEq(reopened.scale, 0, "the order's reopen restarts the scale");
        assertEq(reopened.remainingFactor, ExecMath._fullFactor(), "the order's reopen opens at RAY");
        _fillToTheClamp(true, TICK);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the new cohort rescales from zero");
        _fillBooked(true, TICK, 2e5);
        uint256 owed = _views().getOrderValue(second).fixedOutput;
        assertGt(bookedProceeds, bookedBefore, "the new cohort's fills booked proceeds");
        assertLe(owed, bookedProceeds - bookedBefore, "the new member draws no fill booked before it");
        assertGe(owed + 8 * _proceedsPerInputUnit(true, TICK), bookedProceeds - bookedBefore, "the sole member got all");
        _cancelOf(alice, second);
        vm.prank(minnow);
        pair.closeLiquidity(TICK, 1e18, address(0));
        _check("rescaledPotDrainsAndAnOrderReopens");
    }

    function test_fillTick_aRescaledPotDrainsAndTheReflipReopensItAtScaleZero() public {
        uint256 first = _place(whale, 1e12);
        _fillToTheClamp(true, TICK);
        token0.mint(minnow, 1e9 + 7);
        vm.startPrank(minnow);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(TICK, 1e9 + 7, 0, 0, address(0));
        vm.stopPrank();
        _fillBooked(true, TICK, 3e8);
        _cancelOf(whale, first);
        uint232 version = _views().getExecTickVersionDead(TICK, true);
        ExecBucket memory potOnly = _bucketAt(true, TICK, false);
        assertEq(potOnly.scale, 1, "the pot-only slot rescaled once");
        assertGt(potOnly.yieldFillAcc, 0, "the departed member left an accumulator");
        _fillBooked(true, TICK, 1e12);
        assertEq(_views().getExecTickVersionDead(TICK, true), version, "the rescaled pot drained in place");
        ExecBucket memory back = _bucketAt(false, TICK, false);
        _fillBooked(false, TICK, back.potNorm * 2 + 1e20);
        ExecBucket memory reopened = _bucketAt(true, TICK, false);
        assertEq(reopened.scale, 0, "the reopened slot starts a fresh scale");
        assertEq(reopened.yieldFillAcc, 0, "the reopened slot starts a fresh accumulator");
        assertEq(reopened.remainingFactor, ExecMath._fullFactor(), "the reopened slot opens at RAY");
        uint256 bookedBefore = bookedProceeds;
        uint256 second = _place(alice, 1e12 + 3);
        assertEq(_views().getOrder(second).entryScale, 0, "the new member registers at scale zero");
        _fillToTheClamp(true, TICK);
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the new cohort rescales from zero");
        _fillBooked(true, TICK, 2e5);
        uint256 owed = _views().getOrderValue(second).fixedOutput;
        assertGt(bookedProceeds, bookedBefore, "the new cohort's fills booked proceeds");
        assertLe(owed, bookedProceeds - bookedBefore, "the new member draws no fill booked before it");
        _cancelOf(alice, second);
        vm.prank(minnow);
        pair.closeLiquidity(TICK, 1e18, address(0));
        _check("rescaledPotDrainsAndReopens");
    }

    function test_fillTick_aReflipIntoADrainedSlotLeavesThePlainDustOfItsRescaledMembersBehind() public {
        uint256 first = _place(whale, 1e12 + 600_000);
        uint256 second = _place(alice, 3e11 + 500_000);
        token0.mint(minnow, 1e11 + 300_000);
        vm.startPrank(minnow);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(TICK, 1e11 + 300_000, 0, 0, address(0));
        vm.stopPrank();
        uint256 resting = _bucketResting(true, TICK, false);
        _fillBooked(
            true, TICK, resting - resting * (ExecMath.RESCALE_FLOOR / 2) / _bucketAt(true, TICK, false).remainingFactor
        );
        assertEq(_bucketAt(true, TICK, false).scale, 1, "the deep fill rescaled the mixed slot");
        _cancelOf(whale, first);
        _cancelOf(alice, second);
        ExecBucket memory potOnly = _bucketAt(true, TICK, false);
        assertEq(potOnly.count, 0, "every member left");
        assertGt(potOnly.orderFixedNorm, potOnly.potNorm, "the members left plain dust beside the pot");
        uint232 version = _views().getExecTickVersionDead(TICK, true);
        _fillBooked(true, TICK, 1e12);
        assertEq(_views().getExecTickVersionDead(TICK, true), version, "the pot drained in place");
        _fillBooked(false, TICK, _bucketAt(false, TICK, false).potNorm * 2 + 1e20);
        ExecBucket memory reopened = _bucketAt(true, TICK, false);
        assertGt(reopened.potNorm, 0, "the reflip reopened the drained slot");
        assertEq(reopened.orderFixedNorm, reopened.potNorm, "the reopened slot holds the pot alone, no plain dust");
        assertEq(reopened.count, 0, "no member on the reopened slot");
        assertEq(reopened.scale, 0, "the reopened slot starts a fresh scale");
        assertEq(reopened.yieldFillAcc, 0, "the reopened slot starts a fresh accumulator");
        assertEq(reopened.remainingFactor, ExecMath._fullFactor(), "the reopened slot opens at RAY");
        uint256 bookedBefore = bookedProceeds;
        uint256 fillsBefore = bookedFills;
        _fillBooked(true, TICK, _bucketResting(true, TICK, false) / 3);
        assertEq(bookedFills, fillsBefore + 1, "the reopened pot filled");
        assertEq(bookedProceeds, bookedBefore, "the pot takes the whole fill, no plain tranche is kept");
        (uint256 preview0, uint256 preview1) = _views().previewLiquidityClose(minnow, TICK, 1e18);
        uint256 before0 = token0.balanceOf(minnow);
        uint256 before1 = token1.balanceOf(minnow);
        vm.prank(minnow);
        pair.closeLiquidity(TICK, 1e18, address(0));
        assertEq(token0.balanceOf(minnow) - before0, preview0, "the pot's close paid other token0 than its preview");
        assertEq(token1.balanceOf(minnow) - before1, preview1, "the pot's close paid other token1 than its preview");
        assertGt(preview0, 0, "the reopened pot paid its token0 leg");
        _check("aReflipIntoADrainedSlotLeavesThePlainDustOfItsRescaledMembersBehind");
    }
}
