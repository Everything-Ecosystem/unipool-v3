// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, OrderCancelledData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { ACC_SCALE, RAY } from "../../src/libraries/UniPoolConstants.sol";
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

contract UniPoolPairFilledCancelZeroSettleTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    struct Bucket {
        int24 tick;
        uint256 b;
        uint256 f0;
        uint128 v;
        uint256 victimId;
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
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
        token0.mint(owner, 2e24);
        token1.mint(owner, 4.4e10);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, uint128(2e24), uint128(4.4e10), lp);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory list = new IUniPoolPair[](1);
        list[0] = IUniPoolPair(address(pair));
        factory.setFees(500, 0, 0, 0, 0, 0, 0, list);
        factory.setMinTokenAmount(true, 1e12, list);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, list);

        token1.mint(taker, 1e13);
        vm.prank(taker);
        token1.approve(address(pair), type(uint256).max);
    }

    function test_cancelOrder_fullyFilledWithZeroSettle_emitsOrderCancelledAloneWithThePrune() public {
        Bucket memory bk = _seedBucket(5e15, 1e22);

        ExecBucket memory bucket = pair.getExecBucketDead0AtVersion(bk.tick, 0);
        uint256 n = bucket.orderFixedNorm;
        uint256 eps = uint256(bk.v) * 1e18 - (uint256(bk.v) * 1e18 / bk.b) * bk.b;
        uint256 lossNeeded = bk.f0 * eps / (uint256(bk.v) * bk.b) + 2;
        assertGt(n, RAY, "plain norm above RAY: the victim's draw on a one-wei fill floors to zero");
        uint256 nTiny = lossNeeded * n / (2 * ACC_SCALE) + 3;
        for (uint256 i; i < nTiny; ++i) {
            _fill(3, bk.tick);
        }
        _fill(1e12, bk.tick);
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(bk.tick, true), 1, "slot mass-closed");

        ExecBucket memory closed = pair.getExecBucketDead0AtVersion(bk.tick, 0);
        uint256 victimEntry = IUniPoolPair(address(pair)).getOrder(bk.victimId).yieldAccEntry;
        assertEq(
            ExecMath._memberAccrual(bk.v, bk.f0, 0, closed.yieldFillAcc - victimEntry),
            0,
            "the reconstruction floors to zero"
        );

        vm.prank(maker);
        vm.recordLogs();
        pair.cancelOrder(bk.victimId, 0, false, address(0));

        (uint256 cancelled, uint256 collected, bool pruned) = _cancelLogs();
        assertEq(cancelled, 1, "one OrderCancelled");
        assertEq(collected, 0, "a settle of nothing emits no OrderCollected");
        assertTrue(pruned, "the cancel event carries the prune");
        assertEq(IUniPoolPair(address(pair)).getOrder(bk.victimId).owner, address(0), "order pruned on-chain");
    }

    function _seedBucket(uint256 residualTarget, uint256 bigMember) internal returns (Bucket memory bk_) {
        bk_.tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) - 1;
        bk_.b = TickMath._calcPriceAtTick(bk_.tick, OnePercentGrid.GRID);
        assertLt(bk_.b, pair.spotWad(), "order tick below spot");

        _place(1e21, bk_.tick);
        for (uint256 i; i < 8; ++i) {
            ExecBucket memory seed = pair.getExecBucketDead0AtVersion(bk_.tick, 0);
            uint256 resting = seed.orderFixedNorm * seed.remainingFactor / RAY;
            if (resting <= residualTarget) break;
            uint256 seedFillIn = (resting - residualTarget) * 1e18 / bk_.b;
            if (seedFillIn <= 1) break;
            _fill(uint128(seedFillIn), bk_.tick);
        }
        bk_.f0 = pair.getExecBucketDead0AtVersion(bk_.tick, 0).remainingFactor;
        assertGt(bk_.f0, ExecMath.RESCALE_FLOOR, "seed factor above the rescale floor");
        assertLt(bk_.f0, 1e22, "seed factor in the target band");

        bk_.v = uint128(bk_.b / 1e18 + 1);
        assertGe(bk_.v, 1e12, "victim at or above the min-order floor");
        bk_.victimId = _place(bk_.v, bk_.tick);
        _place(uint128(bigMember), bk_.tick);
    }

    function _place(uint128 inputAmount, int24 tick) internal returns (uint256 id_) {
        token0.mint(maker, inputAmount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function _fill(uint128 amountIn, int24 tick) internal {
        vm.prank(taker);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
    }

    function _cancelLogs() internal view returns (uint256 cancelled_, uint256 collected_, bool pruned_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderCancelled.selector) {
                cancelled_++;
                pruned_ = abi.decode(logs[i].data, (OrderCancelledData)).pruned;
            }
            if (logs[i].topics[0] == IUniPoolPairCore.OrderCollected.selector) collected_++;
        }
    }
}

