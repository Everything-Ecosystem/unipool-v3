// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, Order, OrderFilledData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { ACC_SCALE } from "../../src/libraries/UniPoolConstants.sol";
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
import { UnfilledWallBitmapHarness, deployUnfilledWallBitmapHarness } from "./UniPoolPairUnfilledWallKeepsItsBit.t.sol";

using OrderBook for UnfilledWallBitmapHarness;

contract UniPoolPairValuelessBucketRelistedTest is Test {
    int24 internal constant DUST_TICK = -763;
    uint128 internal constant JOIN = 1000e18;
    uint128 internal constant SELL0 = 25_000e6;
    uint128 internal constant SELL1 = 50_000_000e18;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal joiner = address(0x1A4E);
    address internal dustMaker = address(0xBAD);
    address internal taker = address(0xB0B);

    UniPoolFactory internal factory;
    UnfilledWallBitmapHarness internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public {
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUnfilledWallBitmapHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            address(0xFEE),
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
        token0.mint(owner, 1_000_000e6);
        token1.mint(owner, 2_000_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e6, 2_000_000_000e18, lp);
        pair = UnfilledWallBitmapHarness(address(p));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        vm.prank(address(factory));
        p.setFees(0, 0, 0, 0);
    }

    function test_placeOrder_ontoATickTheSweepDroppedAsValueless_listsItAgainAndFillsBothMembersProRata() public {
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint256 b = TickMath._calcPriceAtTick(DUST_TICK, OnePercentGrid.GRID);
        uint256 dustId = _place(dustMaker, 3 * min1);
        vm.prank(dustMaker);
        pair.cancelOrder(dustId, 2 * min1, false, address(0));
        assertEq(_resting(), min1, "the slice leaves the minimum resting");
        assertEq(Sweep._outToIn(false, min1, b, 1e12, 1), 0, "worth under one raw token0 unit at B");
        assertTrue(pair.execBitmapSet(false, DUST_TICK), "the resting slice lists its tick");

        _sellToken0Above(b);
        assertFalse(pair.execBitmapSet(false, DUST_TICK), "the sweep's visit drops the valueless bucket's bit");
        assertEq(_bucket().count, 1, "its member stays registered");
        assertEq(_resting(), min1, "at its whole resting");
        assertEq(pair.ledger1().orderBalance, min1, "in custody");

        _sellToken1Below(b);
        uint256 joinId = _place(joiner, JOIN);
        assertTrue(pair.execBitmapSet(false, DUST_TICK), "the join lists the tick again");
        assertEq(_bucket().count, 2, "the old member rests beside the joiner");
        assertEq(_order(joinId).entryFactor, _order(dustId).entryFactor, "both registered at the bucket's one factor");
        assertEq(_resting(), uint256(min1) + JOIN, "the bucket rests both");

        vm.recordLogs();
        _sellToken0Above(b);
        (uint256 filledInput, uint256 makerOutput) = _fillAtDustTick();
        assertEq(filledInput, uint256(min1) + JOIN, "the swap fills both members whole");
        assertEq(makerOutput, Sweep._outToIn(false, filledInput, b, 1e12, 1), "at the tick's static B");
        assertEq(pair.ledger0().fillClaimsOwed, makerOutput, "the fill reserves its whole output");

        uint256 acc = makerOutput * ACC_SCALE / filledInput;
        vm.prank(joiner);
        (uint256 joinerPaid,) = pair.collectOrder(joinId, address(0));
        assertEq(joinerPaid, uint256(JOIN) * acc / ACC_SCALE, "the joiner draws its pro-rata output");
        uint256 residue = makerOutput - joinerPaid;
        assertGt(residue, 0, "the floors leave a residue no member draws whole");
        assertEq(pair.ledger0().fillClaimsOwed, residue, "the old member's share stays reserved until it exits");

        uint256 before = token0.balanceOf(dustMaker);
        vm.prank(dustMaker);
        pair.cancelOrder(dustId, 0, false, address(0));
        assertEq(
            token0.balanceOf(dustMaker) - before, uint256(min1) * acc / ACC_SCALE, "the old member's pro-rata share"
        );
        assertEq(pair.ledger0().fillClaimsOwed, 0, "the last exit releases the output residue");
        assertEq(pair.ledger1().orderBalance, 0, "and no custody stays booked at the tick");
    }

    function _place(address who, uint128 amount) internal returns (uint256 id_) {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(false, DUST_TICK, amount, false, address(0));
        vm.stopPrank();
    }

    function _bucket() internal view returns (ExecBucket memory) {
        return IUniPoolPair(address(pair)).getExecBucketDead(DUST_TICK, false);
    }

    function _resting() internal view returns (uint256) {
        ExecBucket memory bucket = _bucket();
        return ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor);
    }

    function _order(uint256 id) internal view returns (Order memory) {
        return OrderBook.getOrder(IUniPoolPairViews(address(pair)), id);
    }

    function _swap(bool isToken0Out, uint128 amountIn) internal {
        DecimalMockERC20 tokenIn = isToken0Out ? token1 : token0;
        tokenIn.mint(taker, amountIn);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
    }

    function _sellToken0Above(uint256 target) internal {
        for (uint256 i; i < 80 && pair.spotWad() <= target; ++i) {
            _swap(false, SELL0);
        }
        assertGt(pair.spotWad(), target, "the spot crossed the tick upward");
    }

    function _sellToken1Below(uint256 target) internal {
        for (uint256 i; i < 80 && pair.spotWad() >= target; ++i) {
            _swap(true, SELL1);
        }
        assertLt(pair.spotWad(), target, "the spot came back under the tick");
    }

    function _fillAtDustTick() internal returns (uint256 filledInput_, uint256 makerOutput_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 fills;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            assertEq(int24(int256(uint256(logs[i].topics[1])) >> 232), DUST_TICK, "the only fill is at the tick");
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            (filledInput_, makerOutput_) = (d.filledInput, d.makerOutput);
            ++fills;
        }
        assertEq(fills, 1, "one fill");
    }
}
