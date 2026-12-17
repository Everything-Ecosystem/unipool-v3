// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, OrderCancelledData, OrderCollectedData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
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
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

struct Seen {
    uint256 cancelled;
    uint256 collected;
    uint256 sharesRedeemed;
    bool prunedSeen;
    uint128 principalReturned;
    uint256 yieldPaid;
    uint128 fronted;
}

library FlipCancelLogs {
    function read(Vm.Log[] memory logs, address emitter) internal pure returns (Seen memory s_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderCancelled.selector) {
                s_.cancelled++;
                OrderCancelledData memory c = abi.decode(logs[i].data, (OrderCancelledData));
                if (c.pruned) s_.prunedSeen = true;
                s_.principalReturned = c.principalReturned;
                s_.yieldPaid = c.yieldPaid;
                s_.fronted = c.fronted;
            }
            if (logs[i].topics[0] == IUniPoolPairCore.OrderCollected.selector) {
                s_.collected++;
                OrderCollectedData memory d = abi.decode(logs[i].data, (OrderCollectedData));
                if (d.pruned) s_.prunedSeen = true;
            }
            if (logs[i].topics[0] == IUniPoolPairCore.LiquidityRedeemed.selector) s_.sharesRedeemed++;
        }
    }
}

contract UniPoolPairFlipCancelGhostTest is Test {
    int24 internal constant TICK = -1;
    uint128 internal constant WALL = 1_000_000e6;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal whale = address(0x1A4E);
    address internal minnow = address(0x1417);
    address internal taker = address(0xB0B);

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public {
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

        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(6);
        token1.setDecimals(18);
        token0.mint(owner, WALL);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, WALL, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));

        factory.setSwapPriceToleranceBps(type(uint16).max, _one());
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(0, 0, 0, 0);
    }

    function _one() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _placePlain(address who, uint128 amount) internal returns (uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, TICK, amount, false, address(0));
        vm.stopPrank();
    }

    function _placeLiquidity(address who, uint128 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(TICK, amount, 0, 0, address(0));
        vm.stopPrank();
    }

    function _potResting() internal view returns (uint256 resting_) {
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucketDead(TICK, true);
        resting_ = ExecMath._bucketResting(bucket.potNorm, bucket.remainingFactor);
    }

    function _fillAllButOneUnit(uint256 resting) internal {
        uint256 b = TickMath._calcPriceAtTick(TICK, OnePercentGrid.GRID);
        uint128 amountIn = uint128(Sweep._outToIn(true, resting - 1, b, 1e12, 1));
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: TICK, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    function _seen() internal returns (Seen memory s_) {
        s_ = FlipCancelLogs.read(vm.getRecordedLogs(), address(pair));
    }

    function test_minimumPot_filledUnderTheRescaleFloor_readsZeroAndClosesOnItsFlippedLeg() public {
        (uint128 minTokenAmount0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertEq(minTokenAmount0, 1e3, "six-decimal grid floor");

        _placePlain(whale, WALL - minTokenAmount0);
        _placeLiquidity(minnow, minTokenAmount0);
        _fillAllButOneUnit(WALL);

        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucketDead(TICK, true);
        assertGt(bucket.remainingFactor, 0, "bucket still rests: a PARTIAL fill");
        assertEq(bucket.scale, 1, "the fill under the rescale floor rescaled the bucket");
        assertGe(bucket.remainingFactor, ExecMath.RESCALE_FLOOR, "the rescaled factor is back over the floor");
        assertEq(bucket.potNorm, 0, "the sub-unit pot floors to a zero norm");
        assertEq(_potResting(), 0, "the minimum pot reads zero");

        uint256 bal0Before = token0.balanceOf(minnow);
        uint256 bal1Before = token1.balanceOf(minnow);
        vm.prank(minnow);
        vm.recordLogs();
        pair.closeLiquidity(TICK, 1e18, address(0));
        Seen memory s = _seen();
        assertEq(s.sharesRedeemed, 1, "LiquidityRedeemed fired");
        assertEq(token0.balanceOf(minnow), bal0Before, "a pot that reads zero pays no token0");
        assertGt(token1.balanceOf(minnow) - bal1Before, 0, "the flipped leg is paid");
        assertEq(IUniPoolPair(address(pair)).getFlipCell(TICK).totalShares, 0, "the cell is empty");
    }

    function test_closeLiquidity_afterAFloorRaise_theRescaledSliverPotStillCloses() public {
        (uint128 minTokenAmount0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _placePlain(whale, WALL - minTokenAmount0);
        _placeLiquidity(minnow, minTokenAmount0);

        factory.setMinTokenAmount(true, minTokenAmount0 + 1, _one());
        _fillAllButOneUnit(WALL);

        ExecBucket memory filled = IUniPoolPair(address(pair)).getExecBucketDead(TICK, true);
        assertGt(ExecMath._bucketResting(filled.orderFixedNorm, filled.remainingFactor), 0, "bucket still rests");
        assertEq(_potResting(), 0, "the raise left a pot norm that reads zero");
        assertEq(filled.scale, 1, "the fill under the rescale floor rescaled the bucket");
        assertEq(filled.potNorm, 0, "the rescale floored the sliver norm");

        uint256 bal1Before = token1.balanceOf(minnow);
        vm.prank(minnow);
        vm.recordLogs();
        pair.closeLiquidity(TICK, 1e18, address(0));

        Seen memory s = _seen();
        assertEq(s.sharesRedeemed, 1, "the close redeems");
        assertGt(token1.balanceOf(minnow) - bal1Before, 0, "the flipped leg is paid");
        ExecBucket memory bucket = IUniPoolPair(address(pair)).getExecBucketDead(TICK, true);
        assertEq(bucket.potNorm, 0, "the last redeemer takes the sliver norm out of the bucket");
        assertEq(IUniPoolPair(address(pair)).getFlipCell(TICK).totalShares, 0, "the cell is empty");
    }
}
