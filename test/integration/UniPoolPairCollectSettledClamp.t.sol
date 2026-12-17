// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, OrderCollectedData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { ACC_SCALE } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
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

contract UniPoolPairCollectSettledClampTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal makerA = address(0x1A4E);
    address internal makerB = address(0x2A4E);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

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
        token0.mint(owner, 5e28);
        token1.mint(owner, 1e29);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 5e28, 1e29, lp);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        vm.prank(address(factory));
        p.setFees(0, 0, 0, 0);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
    }

    function test_collectOrder_lentDustFillPaysEachMemberItsFloor() public {
        (int24 tick, uint256 idA, uint256 idB) = _dustFilledLentPair();
        vm.prank(makerA);
        (uint256 collectedA,) = pair.collectOrder(idA, address(0));
        assertEq(collectedA, 1, "three quarters of 2 wei, floored");
        vm.prank(makerB);
        (uint256 collectedB,) = pair.collectOrder(idB, address(0));
        assertEq(collectedB, 0, "a quarter of 2 wei floors to nothing: the accrual is settled, nothing is paid");
        assertEq(
            IUniPoolPair(address(pair)).getExecBucket(tick, true).outputOwed, 1, "the pot keeps the floors' residue"
        );
        assertEq(pair.ledger1().fillClaimsOwed, 1, "the residue stays reserved");
    }

    function test_cancelOrder_lentStrandedDustIsReleasedToTheSurplusAtTheLastExit() public {
        (int24 tick, uint256 idA, uint256 idB) = _dustFilledLentPair();
        uint256 balanceA = token1.balanceOf(makerA);
        uint256 balanceB = token1.balanceOf(makerB);

        vm.prank(makerA);
        pair.cancelOrder(idA, 0, false, address(0));
        assertEq(
            IUniPoolPair(address(pair)).getExecBucket(tick, true).outputOwed,
            1,
            "a member still rests: the residue stays"
        );

        vm.prank(makerB);
        pair.cancelOrder(idB, 0, false, address(0));
        assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, true).count, 0, "the slot emptied");
        assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, true).outputOwed, 0, "the last exit released the dust");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation is dropped, the dust is reserve surplus");
        assertEq(token1.balanceOf(makerA), balanceA + 1, "the first member drew its floor with its exit");
        assertEq(token1.balanceOf(makerB), balanceB, "the second member's floor was zero");
    }

    function test_collectOrder_nonLentSoleMakerReportsTheOutputItReceived() public {
        int24 tick = _spotTick() - 1;
        uint256 id = _place(makerA, tick, 10e18, false);
        uint128 out = _fill(taker, tick, 1e30);
        assertEq(out, 10e18, "the fill consumed the whole wall");

        vm.prank(makerA);
        vm.recordLogs();
        (uint256 collected,) = pair.collectOrder(id, address(0));
        OrderCollectedData memory d = _lastCollected(vm.getRecordedLogs());

        assertEq(d.collectedOutput, collected, "the event reports the real output");
        assertEq(d.filledValueSettled, collected, "a non-lent settle reports exactly what it paid");
    }

    function _dustFilledLentPair() internal returns (int24 tick_, uint256 idA_, uint256 idB_) {
        tick_ = _spotTick() - 1;
        idA_ = _place(makerA, tick_, uint128(3e27), true);
        idB_ = _place(makerB, tick_, uint128(1e27), true);
        uint128 out = _fill(taker, tick_, 3);
        assertEq(out, 1, "the 3-wei fill consumed 1 wei of maker input");
        assertEq(
            Sweep._outToIn(true, 1, TickMath._calcPriceAtTick(tick_, OnePercentGrid.GRID), 1, 1),
            2,
            "that wei is worth 2 wei, floored"
        );
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucket(tick_, true);
        assertEq(bucket.outputOwed, 2, "the makers are credited the floor, the third wei stays in the pair");
        assertEq(bucket.yieldFillAcc, 2 * ACC_SCALE / 4e27, "2 wei over 4e27 of weight advances by its floor");
        assertEq(bucket.filledYieldValue, pair.ledger0().orderBalance, "the lent sub-bucket mirrors its custody");
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, int24 tick, uint128 amount, bool lent) internal returns (uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _fill(address who, int24 tick, uint128 amountIn) internal returns (uint128 out_) {
        token1.mint(who, amountIn);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (out_,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: who })
        );
        vm.stopPrank();
    }

    function _lastCollected(Vm.Log[] memory logs) internal view returns (OrderCollectedData memory d_) {
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory l = logs[i - 1];
            if (l.emitter == address(pair) && l.topics[0] == IUniPoolPairCore.OrderCollected.selector) {
                return abi.decode(l.data, (OrderCollectedData));
            }
        }
        revert("no OrderCollected emitted");
    }
}
