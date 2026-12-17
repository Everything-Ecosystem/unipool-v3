// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { ExecBucket, FillTickParams, OrderCancelledData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";
import { FillHarnessBook, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;

abstract contract ExitRegisteredNormFixture is RegisteredWeightFixture {
    uint256 internal constant MAKERS = 3;

    struct Exit {
        uint256 got;
        uint256 principalReturned;
        uint256 yieldPaid;
        uint256 fronted;
    }

    function _maker(uint256 i) internal pure returns (address maker_) {
        maker_ = address(uint160(0x7000 + i));
    }

    function _unit() internal view returns (uint256 unit_) {
        unit_ = 10 ** token0.decimals();
    }

    function _min0() internal view returns (uint256 min_) {
        (min_,) = _view().getMinTokenAmounts();
    }

    function _bucket(int24 tick, bool lent) internal view returns (ExecBucket memory bucket_) {
        bucket_ = lent ? _view().getExecBucket(tick, true) : _view().getExecBucketDead(tick, true);
    }

    function _version(int24 tick, bool lent) internal view returns (uint256 version_) {
        version_ = lent ? _view().getExecTickVersion(tick, true) : _view().getExecTickVersionDead(tick, true);
    }

    function _restingPrincipal(uint256 id, int24, bool) internal view returns (uint256 resting_) {
        (resting_,,) = pair.memberResting(id);
    }

    function _restingShares(uint256 id, int24) internal view returns (uint256 resting_) {
        (, resting_,) = pair.memberResting(id);
    }

    function _fillFraction(int24 tick, bool lent, uint256 bps) internal {
        if (lent) _fillLentFraction(tick, bps);
        else _fillDeadFraction(tick, bps);
    }

    function _cancel(address who, uint256 id, uint256 amountOut, bool requireCash) internal returns (Exit memory e_) {
        uint256 before = token0.balanceOf(who);
        vm.recordLogs();
        vm.prank(who);
        pair.cancelOrder(id, amountOut, requireCash, address(0));
        e_.got = token0.balanceOf(who) - before;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.OrderCancelled.selector) continue;
            OrderCancelledData memory c = abi.decode(logs[i].data, (OrderCancelledData));
            e_.principalReturned = c.principalReturned;
            e_.yieldPaid = c.yieldPaid;
            e_.fronted = c.fronted;
            seen = true;
        }
        assertTrue(seen, "the cancel emitted no OrderCancelled");
    }

    struct Scene {
        bool lent;
        int24 tick;
        uint256[MAKERS] ids;
        bool[MAKERS] live;
    }

    function _h(uint256 seed, string memory key, uint256 i) internal pure returns (uint256 hash_) {
        hash_ = uint256(keccak256(abi.encode(seed, key, i)));
    }

    function _joinAtThreeFactors(uint256 seed, bool lent) internal returns (Scene memory scene_) {
        scene_.lent = lent;
        scene_.tick = _spotTick() - 2;
        for (uint256 i; i < MAKERS; ++i) {
            uint256 size = _bound(_h(seed, "a", i), 4 * _unit(), 20_000 * _unit());
            scene_.ids[i] = _place(_maker(i), uint128(size), scene_.tick, lent);
            scene_.live[i] = true;
            _fillFraction(scene_.tick, lent, _bound(_h(seed, "f", i), 300, 6000));
            vm.assume(_version(scene_.tick, lent) == 0);
        }
    }

    function _assertNoGrowth(Exit memory e, string memory when) internal pure {
        assertEq(e.yieldPaid, 0, string.concat(when, ": the exit paid a growth leg on a quiet side"));
        assertEq(e.fronted, 0, string.concat(when, ": the exit booked a front on a quiet side"));
        assertLe(e.got, e.principalReturned, string.concat(when, ": the exit paid above the custody it freed"));
    }

    function _exitReadsNoGrowth(Scene memory scene, uint256 i, uint256 amountOut, string memory when) internal {
        _assertNoGrowth(_cancel(_maker(i), scene.ids[i], amountOut, true), when);
    }

    function _quietSideReadsNoGrowth(uint256 seed) internal {
        assertEq(pair.frontableCeilingOf(true), 0, "something is left to front against");
        uint256 indexBefore = pair.ledger0().supplyIndex;
        Scene memory scene = _joinAtThreeFactors(seed, true);
        for (uint256 i; i < MAKERS; ++i) {
            uint256 room = _restingPrincipal(scene.ids[i], scene.tick, true);
            vm.assume(room > 4 * _min0() + 8);
            _exitReadsNoGrowth(scene, i, _bound(_h(seed, "s", i), 2, room / 2), "a slice");
        }
        uint256 first = seed % MAKERS;
        _exitReadsNoGrowth(scene, first, 0, "the first whole exit");
        _fillFraction(scene.tick, true, _bound(_h(seed, "f", MAKERS), 300, 6000));
        vm.assume(_version(scene.tick, true) == 0);
        first = (first + 1) % MAKERS;
        _exitReadsNoGrowth(scene, first, 0, "the second whole exit");
        first = (first + 1) % MAKERS;
        _exitReadsNoGrowth(scene, first, 0, "the last whole exit");
        assertEq(pair.ledger0().supplyIndex, indexBefore, "the index moved");
        assertEq(pair.ledger0().frontedYield, 0, "a front was booked on a side with no debt");
        assertEq(_bucket(scene.tick, true).restingShares, 0, "the emptied bucket keeps shares");
        _assertPoolNotShort();
    }

    function testFuzz_lentExits_readNoGrowthOnAQuietSide(uint256 seed) public {
        _quietSideReadsNoGrowth(seed);
    }

    function _slicesKeepTheMinimum(uint256 seed, bool lent) internal {
        Scene memory scene = _joinAtThreeFactors(seed, lent);
        uint256 min0 = _min0();
        for (uint256 i; i < MAKERS; ++i) {
            for (uint256 k; k < 3; ++k) {
                uint256 room = _restingPrincipal(scene.ids[i], scene.tick, lent);
                if (room < 3) break;
                uint256 pick = _h(seed, "s", 8 * i + k);
                uint256 want = pick % 3 == 0 && room > min0 + 4
                    ? room - min0 - _bound(pick >> 8, 0, 4) + 2
                    : _bound(pick, 2, room - 1);
                vm.prank(_maker(i));
                try pair.cancelOrder(
                    scene.ids[i], want, lent, address(0), OrderBook.batchOf(address(pair), scene.ids[i])
                ) returns (
                    uint256, bytes memory bookBatch
                ) {
                    OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                } catch {
                    continue;
                }
                if (_order(scene.ids[i]).owner == address(0)) {
                    scene.live[i] = false;
                    break;
                }
                _assertWallWithinCustody(scene.tick, lent);
                uint256 snap = vm.snapshotState();
                Exit memory rest = _cancel(_maker(i), scene.ids[i], 0, lent);
                assertGe(rest.got, min0, "a slice left its order worth less than the placement minimum");
                vm.revertToState(snap);
            }
        }
    }

    function _assertWallWithinCustody(int24 tick, bool lent) internal view {
        ExecBucket memory b = _bucket(tick, lent);
        uint256 wall = ExecMath._bucketResting(lent ? b.orderYieldPrincipalNorm : b.orderFixedNorm, b.remainingFactor);
        assertLe(wall, pair.ledger0().orderBalance, "after a slice: the wall rests on more than the side's custody");
        if (lent) {
            assertLe(
                ExecMath._bucketResting(b.orderNormShares, b.remainingFactor),
                b.restingShares,
                "after a slice: the wall rests on more shares than its ledger holds"
            );
        } else {
            assertLe(wall, b.filledYieldValue, "after a slice: the wall rests on more than its own custody");
        }
    }

    function testFuzz_nonLentSlice_neverLeavesTheOrderUnderTheMinimum(uint256 seed) public {
        _slicesKeepTheMinimum(seed, false);
    }

    function testFuzz_lentSlice_neverLeavesTheOrderUnderTheMinimum(uint256 seed) public {
        _slicesKeepTheMinimum(seed, true);
    }

    function _placeSmallest(address who, int24 tick, bool lent, uint256 extra) internal returns (uint256 id_) {
        uint256 offer = _min0() + (lent ? pair.ledger0().supplyIndex / RAY + 1 : 0) + extra;
        token0.mint(who, type(uint128).max);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        for (uint256 i; i < 96; ++i) {
            try pair.placeOrder(true, tick, uint128(offer), lent, address(0)) returns (
                uint256 id, uint128, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                vm.stopPrank();
                return id;
            } catch {
                offer += offer / 8 + 1;
            }
        }
        revert("no admissible minimum placement");
    }

    function _tryFillFraction(int24 tick, bool lent, uint256 bps) internal {
        ExecBucket memory b = _bucket(tick, lent);
        uint256 resting =
            ExecMath._bucketResting(lent ? b.orderYieldPrincipalNorm : b.orderFixedNorm, b.remainingFactor);
        uint128 amountIn = _costOf(resting * bps / 1e4, tick);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) { }
            catch { }
        vm.stopPrank();
    }

    function _zeroMemberExitsAsFilled(uint256 seed, bool lent) internal {
        int24 tick = _spotTick() - 2;
        _place(makerA, uint128(_bound(_h(seed, "w", 0), 100 * _unit(), 3000 * _unit())), tick, lent);
        _fillFraction(tick, lent, _bound(_h(seed, "f", 0), 300, 9990));
        vm.assume(_version(tick, lent) == 0);
        uint256[2] memory ids;
        ids[0] = _placeSmallest(makerB, tick, lent, 0);
        ids[1] = _placeSmallest(makerC, tick, lent, _bound(_h(seed, "m", 0), 1, 2 * _min0()));
        assertLt(_order(ids[0]).entryFactor, RAY, "the minimum placement joined at the full factor");
        for (uint256 round; round < 3; ++round) {
            _tryFillFraction(tick, lent, _bound(_h(seed, "f", 1 + round), 5000, 10_000));
            if (_version(tick, lent) != 0) return;
            ExecBucket memory b = _bucket(tick, lent);
            if (ExecMath._bucketResting(lent ? b.orderNormShares : b.orderFixedNorm, b.remainingFactor) == 0) return;
            for (uint256 i; i < 2; ++i) {
                address who = i == 0 ? makerB : makerC;
                uint256 resting = lent ? _restingShares(ids[i], tick) : _restingPrincipal(ids[i], tick, false);
                uint256 owed = pair.memberOutput(ids[i]);
                uint256 snap = vm.snapshotState();
                uint256 outBefore = token1.balanceOf(who);
                Exit memory e = _cancel(who, ids[i], 0, lent);
                if (resting == 0) assertEq(e.got, 0, "a member reading zero was paid principal");
                else assertGt(e.got, 0, "a member reading a resting was paid nothing");
                assertEq(token1.balanceOf(who) - outBefore, owed, "the whole cancel paid other than the output");
                vm.revertToState(snap);
            }
        }
    }

    function testFuzz_nonLentFill_aMinimumMemberReadingZeroExitsAsFilled(uint256 seed) public {
        _zeroMemberExitsAsFilled(seed, false);
    }

    function testFuzz_lentFill_aMinimumMemberReadingZeroExitsAsFilled(uint256 seed) public {
        _zeroMemberExitsAsFilled(seed, true);
    }
}

contract UniPoolPairExitRegisteredNorm18Test is ExitRegisteredNormFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
    }
}

contract UniPoolPairExitRegisteredNorm6Test is ExitRegisteredNormFixture {
    function setUp() public {
        _deploy(6, 18, 2_000_000e6, 1000e18);
    }
}

contract UniPoolPairExitRegisteredNormIndex137Test is ExitRegisteredNormFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        pair.forceSupplyIndex(true, 1_370_000_000_000_000_000_000_000_777);
    }
}

contract UniPoolPairExitRegisteredNormIndex5000Test is ExitRegisteredNormFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        pair.forceSupplyIndex(true, 5000e27 + 12_345_678_901_234_567);
    }
}
