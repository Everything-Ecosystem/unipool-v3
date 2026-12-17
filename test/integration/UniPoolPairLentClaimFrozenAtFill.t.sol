// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, Order, OrderCollectedData, OrderFilledData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLentClaimFrozenAtFillTest is Test {
    uint24 constant HIGH_FEE = 900_000;
    uint128 constant ALICE_SIZE = 30_000e18;
    uint128 constant BOB_SIZE = 10_000e18;
    uint128 constant CAROL_SIZE = 10_000e18;
    uint128 constant PARTIAL_IN = 5000e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal alice = address(0xA11);
    address internal bob = address(0xB0B);
    address internal carol = address(0xCA201);
    address internal filler = address(0xF111);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    struct Reserved {
        uint256 output;
        uint256 fee;
        uint256 fills;
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, one);
    }

    function test_lentCollect_feeRaisedBetweenFillsPaysEachFillAtItsOwnRate() public {
        _setMakerFee(0);
        int24 tick = _tick();
        uint256 idA = _place(alice, ALICE_SIZE, tick);
        uint256 idB = _place(bob, BOB_SIZE, tick);

        Reserved memory r1 = _fill(tick, PARTIAL_IN);
        assertEq(r1.fee, 0, "fill 1 carries no maker fee");
        uint256 a1 = _collect(alice, idA);
        assertApproxEqAbs(a1, _total(r1) * 3 / 4, 4, "alice draws three quarters of fill 1");

        _setMakerFee(HIGH_FEE);
        Reserved memory r2 = _fill(tick, PARTIAL_IN);
        assertGt(r2.fee, 0, "fill 2 carries the raised maker fee");
        uint256 a2 = _collect(alice, idA);
        uint256 b = _collect(bob, idB);

        assertApproxEqAbs(a2, _total(r2) * 3 / 4, 4, "alice draws three quarters of fill 2 at the raised fee");
        assertApproxEqAbs(b, (_total(r1) + _total(r2)) / 4, 4, "bob draws a quarter of each fill at that fill's fee");
        assertLe(a1 + a2 + b, _total(r1) + _total(r2), "the makers never draw more than was reserved");
    }

    function test_lentCollect_feeCutAfterFillKeepsTheFilledClaim() public {
        _setMakerFee(HIGH_FEE);
        int24 tick = _tick();
        uint256 idA = _place(alice, ALICE_SIZE, tick);
        uint256 idB = _place(bob, BOB_SIZE, tick);

        Reserved memory r1 = _fill(tick, PARTIAL_IN);
        assertGt(r1.fee, 0, "fill 1 carries the high maker fee");
        uint256 frozen = _previewCollect(alice, idA);
        uint256 b1 = _collect(bob, idB);

        _setMakerFee(0);
        Reserved memory r2 = _fill(tick, PARTIAL_IN);
        assertEq(r2.fee, 0, "fill 2 carries no maker fee");
        uint256 a = _collect(alice, idA);
        uint256 b2 = _collect(bob, idB);

        assertApproxEqAbs(a, frozen + _total(r2) * 3 / 4, 4, "the cut moved nothing of alice's fill-1 claim");
        assertApproxEqAbs(b1 + b2, (_total(r1) + _total(r2)) / 4, 4, "bob draws a quarter of each fill at its fee");
        assertLe(a + b1 + b2, _total(r1) + _total(r2), "the makers never draw more than was reserved");
    }

    function test_lentCollect_lateJoinerNeverSharesEarlierFills() public {
        _setMakerFee(0);
        int24 tick = _tick();
        uint256 idA = _place(alice, ALICE_SIZE, tick);
        Reserved memory r1 = _fill(tick, PARTIAL_IN);

        _setMakerFee(HIGH_FEE);
        uint256 idC = _place(carol, CAROL_SIZE, tick);
        (uint256 restingA, uint256 restingC) = _resting(idA, idC, tick);
        Reserved memory r2 = _fill(tick, PARTIAL_IN);
        assertGt(r2.fee, 0, "fill 2 carries the raised maker fee");

        uint256 c = _collect(carol, idC);
        uint256 a = _collect(alice, idA);

        uint256 carolShare = _total(r2) * restingC / (restingA + restingC);
        assertApproxEqAbs(c, carolShare, 4, "carol draws her share of fill 2 and nothing of fill 1");
        assertApproxEqAbs(
            a, _total(r1) + _total(r2) - carolShare, 4, "alice draws the whole of fill 1 and her share of fill 2"
        );
        assertLe(a + c, _total(r1) + _total(r2), "the makers never draw more than was reserved");
    }

    function test_lentCollect_claimIsFrozenAgainstEveryLaterEvent() public {
        _setMakerFee(100_000);
        int24 tick = _tick();
        uint256 idA = _place(alice, ALICE_SIZE, tick);
        uint256 idB = _place(bob, BOB_SIZE, tick);
        _fill(tick, PARTIAL_IN);
        uint256 frozen = _previewCollect(alice, idA);
        assertGt(frozen, 0, "alice has a filled claim");

        uint256 snap = vm.snapshotState();

        _setMakerFee(HIGH_FEE);
        assertEq(_previewCollect(alice, idA), frozen, "a fee raise");
        vm.revertToState(snap);

        _setMakerFee(0);
        assertEq(_previewCollect(alice, idA), frozen, "a fee cut");
        vm.revertToState(snap);

        pair.forceSupplyIndex(true, 3 * RAY);
        assertEq(_previewCollect(alice, idA), frozen, "an input-index move");
        vm.revertToState(snap);

        _collect(bob, idB);
        assertEq(_previewCollect(alice, idA), frozen, "bob settling first");
        vm.revertToState(snap);

        vm.prank(bob);
        pair.cancelOrder(idB, 0, false, address(0));
        assertEq(_previewCollect(alice, idA), frozen, "bob leaving");
        vm.revertToState(snap);

        _place(carol, CAROL_SIZE, tick);
        assertEq(_previewCollect(alice, idA), frozen, "carol joining");
        vm.revertToState(snap);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertEq(_previewCollect(alice, idA), frozen, "a year passing");
    }

    function test_lentCollect_eventSettledAmountIsTheOutputDrawn() public {
        _setMakerFee(HIGH_FEE);
        int24 tick = _tick();
        uint256 idA = _place(alice, ALICE_SIZE, tick);
        uint256 idB = _place(bob, BOB_SIZE, tick);
        _fill(tick, PARTIAL_IN);

        (uint256 outA1, OrderCollectedData memory dA1) = _collectLogged(alice, idA);
        assertGt(outA1, 0, "alice drew fill 1");
        assertTrue(dA1.isLent, "a lent order");
        assertFalse(dA1.pruned, "still resting");
        assertEq(dA1.collectedOutput, outA1, "the event reports the real output");
        assertEq(dA1.filledValueSettled, outA1, "the settled amount is that output");

        _fill(tick, type(uint128).max / 2);
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "the slot closed");

        (uint256 outA2, OrderCollectedData memory dA2) = _collectLogged(alice, idA);
        assertTrue(dA2.pruned, "alice pruned");
        assertEq(dA2.filledValueSettled, outA2, "alice's closed-slot settle reports its output");
        assertEq(dA2.collectedOutput, outA2, "alice's closed-slot settle pays its output");

        (uint256 outB, OrderCollectedData memory dB) = _collectLogged(bob, idB);
        assertTrue(dB.pruned, "bob pruned");
        assertEq(dB.filledValueSettled, outB, "the last claimant's residue rides both fields");
        assertEq(dB.collectedOutput, outB, "the last claimant's residue is paid");
        assertEq(pair.getExecBucket0AtVersion(tick, 0).outputOwed, 0, "the closed pot is spent");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation is fully released");
    }

    /// forge-config: default.fuzz.runs = 48
    function testFuzz_lentCollect_collectsBetweenFillsAtDifferentFeesAttributeEachFillToItsMakers(uint256 seed) public {
        uint128 sizeA = uint128(bound(seed, 20_000e18, 50_000e18));
        seed = _next(seed);
        uint128 sizeB = uint128(bound(seed, 20_000e18, 50_000e18));
        int24 tick = _tick();
        uint256 idA = _place(alice, sizeA, tick);
        uint256 idB = _place(bob, sizeB, tick);
        uint256[2] memory size = [uint256(sizeA), uint256(sizeB)];
        uint256[2] memory ids = [idA, idB];

        uint256[2] memory expected;
        uint256[2] memory got;
        uint256 reserved;
        for (uint256 k; k < 4; ++k) {
            uint256 round;
            (seed, round) = _roundOfFills(seed, tick, size, ids, expected, got);
            reserved += round;
        }
        got[0] += _collectIfAny(alice, ids[0]);
        got[1] += _collectIfAny(bob, ids[1]);

        assertApproxEqAbs(got[0], expected[0], 8, "alice's draws sum to her share of every fill at its own fee");
        assertApproxEqAbs(got[1], expected[1], 8, "bob's draws sum to his share of every fill at its own fee");
        assertLe(got[0] + got[1], reserved, "the makers never draw more than was reserved");
        assertLe(_bucket(tick).outputOwed, 8, "the pot keeps dust at most");
        assertEq(_bucket(tick).filledYieldValue, pair.ledger0().orderBalance, "the lent sub-bucket mirrors its custody");
    }

    function _roundOfFills(
        uint256 seed,
        int24 tick,
        uint256[2] memory size,
        uint256[2] memory ids,
        uint256[2] memory expected,
        uint256[2] memory got
    ) internal returns (uint256 seed_, uint256 reserved_) {
        seed_ = _next(seed);
        _setMakerFee(uint24(bound(seed_, 0, PIPS)));
        seed_ = _next(seed_);
        Reserved memory r = _fill(tick, uint128(bound(seed_, 500e18, 2500e18)));
        assertEq(r.fills, 1, "one fill per round");
        reserved_ = _total(r);
        expected[0] += reserved_ * size[0] / (size[0] + size[1]);
        expected[1] += reserved_ * size[1] / (size[0] + size[1]);
        seed_ = _next(seed_);
        if (seed_ % 3 == 0) got[0] += _collect(alice, ids[0]);
        if (seed_ % 5 == 0) got[1] += _collect(bob, ids[1]);
    }

    function test_lentCollect_dustFillsAcrossThreeMakersNeverOverDrawAndReleaseTheResidue() public {
        _setMakerFee(424_200);
        int24 tick = _tick();
        uint256 idA = _place(alice, ALICE_SIZE + 1, tick);
        uint256 idB = _place(bob, BOB_SIZE + 3, tick);
        uint256 idC = _place(carol, CAROL_SIZE - 7, tick);

        uint128[6] memory ins = [uint128(3), 7, 13, 101, 1003, 10_007];
        uint256 reserved;
        uint256 fills;
        for (uint256 i; i < ins.length; ++i) {
            Reserved memory r = _fill(tick, ins[i]);
            reserved += _total(r);
            fills += r.fills;
        }
        assertGt(fills, 0, "the dust fills reserved something");
        assertEq(_bucket(tick).filledYieldValue, pair.ledger0().orderBalance, "the lent sub-bucket mirrors its custody");

        uint256 got = _collectIfAny(alice, idA) + _collectIfAny(bob, idB) + _collectIfAny(carol, idC);
        assertLe(got, reserved, "the makers never draw more than was reserved");
        assertGe(got + fills + 3, reserved, "the pot keeps at most a wei per fill and per maker");

        vm.prank(alice);
        pair.cancelOrder(idA, 0, false, address(0));
        vm.prank(bob);
        pair.cancelOrder(idB, 0, false, address(0));
        vm.prank(carol);
        pair.cancelOrder(idC, 0, false, address(0));

        assertEq(_bucket(tick).count, 0, "the slot emptied");
        assertEq(_bucket(tick).outputOwed, 0, "the last exit released the residue");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation is fully released");
    }

    function _setMakerFee(uint24 lentPips) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMakerFees(lentPips, lentPips, pairs);
    }

    function _tick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) - 1;
    }

    function _place(address who, uint128 amount, int24 tick) internal returns (uint256 id) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(true, tick, amount, true, address(0));
        vm.stopPrank();
    }

    function _fill(int24 tick, uint128 amountIn) internal returns (Reserved memory r) {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler }));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) {
                continue;
            }
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            r.output += d.makerOutput;
            r.fee += d.makerFee;
            r.fills++;
        }
    }

    function _total(Reserved memory r) internal pure returns (uint256) {
        return r.output + r.fee;
    }

    function _collect(address who, uint256 id) internal returns (uint256 out) {
        vm.prank(who);
        (out,) = pair.collectOrder(id, address(0));
    }

    function _collectIfAny(address who, uint256 id) internal returns (uint256 out) {
        vm.prank(who);
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256 collected, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            out = collected;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "only an empty claim");
        }
    }

    function _collectLogged(address who, uint256 id) internal returns (uint256 out, OrderCollectedData memory d) {
        vm.recordLogs();
        out = _collect(who, id);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            if (
                logs[i - 1].emitter == address(pair)
                    && logs[i - 1].topics[0] == IUniPoolPairCore.OrderCollected.selector
            ) {
                return (out, abi.decode(logs[i - 1].data, (OrderCollectedData)));
            }
        }
        revert("no OrderCollected emitted");
    }

    function _previewCollect(address who, uint256 id) internal returns (uint256 out) {
        uint256 snap = vm.snapshotState();
        out = _collect(who, id);
        vm.revertToState(snap);
    }

    function _bucket(int24 tick) internal view returns (ExecBucket memory) {
        return IUniPoolPair(address(pair)).getExecBucket(tick, true);
    }

    function _resting(uint256 idA, uint256 idC, int24 tick) internal view returns (uint256 a, uint256 c) {
        ExecBucket memory b = _bucket(tick);
        Order memory oA = IUniPoolPair(address(pair)).getOrder(idA);
        Order memory oC = IUniPoolPair(address(pair)).getOrder(idC);
        a = ExecMath._memberResting(oA.inputShares, oA.entryFactor, b.scale - oA.entryScale, b.remainingFactor);
        c = ExecMath._memberResting(oC.inputShares, oC.entryFactor, b.scale - oC.entryScale, b.remainingFactor);
    }

    function _next(uint256 seed) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed)));
    }
}
