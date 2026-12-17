// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, OrderPlacement } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    UniPoolPairExitBackstopHarness,
    deployUniPoolPairExitBackstopHarness
} from "../harness/UniPoolPairExitBackstopHarness.t.sol";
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
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairExitBackstopHarness;

contract UniPoolPairExitBackstopsTest is Test {
    uint128 internal constant SIZE = 100e18;
    uint128 internal constant FILL_IN = 10e18;
    uint256 internal constant ORPHANS = 7e18;

    address internal maker = address(0x3A4E);
    address internal taker = address(0x7A4E);
    address internal heir = address(0x4E1A);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolPairExitBackstopHarness internal pair;
    IUniPoolPair internal views;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPairExitBackstopHarness()), address(this));
        UniPoolFactory factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(address(this), 2_000_000e18);
        token1.mint(address(this), 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(
            factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, address(0x11)
        );
        pair = UniPoolPairExitBackstopHarness(address(p));
        views = p;
        _fund(maker);
        _fund(taker);
    }

    function test_collectOrder_aFillPayoutTheBaseCannotCoverRevertsAndKeepsTheClaim() public {
        int24 tick = _spotTick() - 4;
        uint256 id = _place(tick, false);
        _fillAtTick(tick);
        uint256 owed = _collectableOutput(id);
        assertGt(owed, 0, "arrangement: the fill left output to collect");

        uint256 base = pair.fillPayoutBase(false);
        uint256 balance = token1.balanceOf(address(pair));
        deal(address(token1), address(pair), balance - (base - owed) - 1);
        assertEq(pair.fillPayoutBase(false), owed - 1, "arrangement: the fill base is one wei short");
        uint256 claimsBefore = pair.ledger1().fillClaimsOwed;
        bytes memory batch = OrderBook.batchOf(address(pair), id);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.collectOrder(id, maker, batch);
        assertEq(pair.ledger1().fillClaimsOwed, claimsBefore, "the reserved claim rolls back with the revert");
        assertEq(views.getOrder(id).owner, maker, "the order stays on the book");

        deal(address(token1), address(pair), balance - (base - owed));
        assertEq(pair.fillPayoutBase(false), owed, "arrangement: the fill base covers the payout to the wei");
        uint256 makerBefore = token1.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected,) = pair.collectOrder(id, maker);
        assertEq(collected, owed, "the collect pays the whole settled output");
        assertEq(token1.balanceOf(maker) - makerBefore, owed, "the maker receives it in full");
    }

    function test_cancelOrder_aNonLentCancelTheOrderEscrowBaseCannotCoverRevertsAndKeepsTheOrder() public {
        int24 tick = _spotTick() - 4;
        uint256 id = _place(tick, false);

        uint256 base = pair.flipOrderEscrowBase(true);
        assertGe(base, SIZE, "arrangement: the order escrow base covers the order");
        uint256 balance = token0.balanceOf(address(pair));
        deal(address(token0), address(pair), balance - (base - SIZE) - 1);
        assertEq(pair.flipOrderEscrowBase(true), SIZE - 1, "arrangement: the order escrow base is one wei short");
        Ledger memory before = pair.ledger0();
        bytes memory batch = OrderBook.batchOf(address(pair), id);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(id, 0, false, maker, batch);
        assertEq(pair.ledger0().orderBalance, before.orderBalance, "the escrow stays booked");
        assertEq(views.getOrder(id).owner, maker, "the order stays on the book");

        deal(address(token0), address(pair), balance - (base - SIZE));
        uint256 makerBefore = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, false, maker);
        assertEq(cancelled, SIZE, "the cancel pays the whole escrow once the base covers it");
        assertEq(token0.balanceOf(maker) - makerBefore, SIZE, "the maker receives it");
        assertEq(pair.ledger0().orderBalance, before.orderBalance - SIZE, "the escrow leaves the book");
    }

    function test_transferOrder_aBatchMemberWhoseSplitRecordIsAlreadyWrittenRevertsBatchMismatch() public {
        int24 tick = _spotTick() - 4;
        OrderPlacement[] memory orders = new OrderPlacement[](2);
        orders[0] = _placement(tick);
        orders[1] = _placement(tick - 1);
        vm.prank(maker);
        uint256 first = pair.placeOrdersTracked(orders, address(0));
        uint256 key = first | OrderBook.SPLIT | OrderBook.ORDER;

        pair.pokeOrderBatchRecord(key, bytes32(uint256(1)));
        bytes memory batch = OrderBook.batchOf(address(pair), first);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBatchMismatch.selector);
        pair.transferOrder(first, heir, "", batch);
        assertEq(views.getOrder(first).owner, maker, "the order keeps its owner");

        pair.pokeOrderBatchRecord(key, bytes32(0));
        vm.prank(maker);
        pair.transferOrder(first, heir, "");
        assertEq(views.getOrder(first).owner, heir, "a clear split record takes the order");
        assertEq(views.getOrder(first + 1).owner, maker, "the batch keeps the other member");
    }

    function test_cancelOrder_theLastLentExitSweepsNoOrphanSharesPastTheNonReservePool() public {
        int24 tick = _spotTick() - 4;
        uint256 id = _place(tick, true);
        Ledger memory before = pair.ledger0();
        uint256 shares = pair.lentBucket(tick, true).restingShares;
        assertGt(shares, 0, "arrangement: the lent order rests as shares");
        assertEq(before.totalSupplyShares - before.reserveShares, shares, "arrangement: no other supply shares");

        pair.pokeRestingShares(tick, true, shares + ORPHANS);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, true, maker);

        Ledger memory afterExit = pair.ledger0();
        assertGt(cancelled, 0, "the cash cancel pays the maker");
        assertEq(afterExit.totalSupplyShares, afterExit.reserveShares, "the orphan sweep stops at the reserve's shares");
        assertEq(afterExit.reserveShares, before.reserveShares, "the reserve keeps every share");
        assertEq(pair.lentBucket(tick, true).restingShares, 0, "the emptied bucket keeps no resting shares");
    }

    function _collectableOutput(uint256 id) internal returns (uint256 owed_) {
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        (owed_,) = pair.collectOrder(id, maker);
        vm.revertToState(snap);
    }

    function _placement(int24 tick) internal pure returns (OrderPlacement memory placement_) {
        placement_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: true,
            isLent: false,
            tick: tick,
            inputAmount: SIZE,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }

    function _place(int24 tick, bool isLent) internal returns (uint256 id_) {
        vm.prank(maker);
        (id_,) = pair.placeOrderTracked(true, tick, SIZE, isLent, address(0));
    }

    function _fillAtTick(int24 tick) internal {
        vm.prank(taker);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: FILL_IN, amountOut: 0, to: taker }));
    }

    function _fund(address who) internal {
        token0.mint(who, 1_000_000e18);
        token1.mint(who, 1_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }
}
