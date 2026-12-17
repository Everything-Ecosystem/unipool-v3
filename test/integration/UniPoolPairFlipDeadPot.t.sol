// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { FlipDeadPotHarness, deployFlipDeadPotHarness } from "../harness/FlipDeadPotHarness.t.sol";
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

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for FlipDeadPotHarness;

contract UniPoolPairFlipDeadPotTest is Test {
    using FixedPointMathLib for uint256;

    uint128 internal constant POT = 1_000_000;
    uint128 internal constant WALL = 1_000_000e6;
    uint128 internal constant FILL_IN = 500_000;
    uint128 internal constant CELL1 = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal alice = address(0xA1);
    address internal bob = address(0xB2);
    address internal carol = address(0xC3);
    address internal taker = address(0xB0B);

    UniPoolFactory internal factory;
    FlipDeadPotHarness internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public {
        FlipDeadPotHarness impl = deployFlipDeadPotHarness();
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
        token0 = new DecimalMockERC20();
        token1 = new DecimalMockERC20();
        token0.setDecimals(6);
        token1.setDecimals(18);
        token0.mint(owner, 1e14);
        token1.mint(owner, 1e30);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 1e14, 1e30, lp);
        pair = FlipDeadPotHarness(address(p));
        factory.setSwapPriceToleranceBps(type(uint16).max, _one());
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(0, 0, 0, 0);
        factory.setDynamicFee(0, 1e16, _one());
    }

    function test_swap_dropsAPotAFlipBooksUnderOneOutputUnit() public {
        int24 tick = _spotTick() - 20;
        _placeCell0(tick, POT);
        _placeWall0(tick);
        (uint128 flipped, uint128 idle) = _fillToken0AndReadFlip(tick, FILL_IN);
        assertEq(idle, 0, "the tranche rests as a pot");
        assertLt(uint256(flipped), _threshold1(tick), "worth under one raw token0 unit at B");
        assertTrue(pair.execBitmapSet(false, tick), "the booking lists the tick");
        _placeLiveToken1Wall(_spotTick() + 1);
        _oneFillTick();

        assertEq(_swapToken0InCountingFills(2e13), 0, "the one slot visits the dead pot");
        assertFalse(pair.execBitmapSet(false, tick), "the visit drops the dead pot's tick");
        assertEq(_deadBucket(false, tick).potNorm, _potNormOf(flipped, tick), "the pot itself stays in the cell");
        assertGt(_swapToken0InCountingFills(2e13), 0, "the next swap's slot reaches the live wall");
    }

    function test_swap_dropsAPotAPartialFillLeavesUnderOneOutputUnit() public {
        int24 tick = _spotTick() + 2;
        _placeCell1(tick, CELL1);
        uint256 residual = _partialFillLeavingUnderOneUnit(tick, CELL1);
        assertTrue(pair.execBitmapSet(false, tick), "the residual pot still lists the tick");
        _placeLiveToken1Wall(tick + 1);
        _oneFillTick();

        assertEq(_swapToken0InCountingFills(2e13), 0, "the one slot visits the dead pot");
        assertFalse(pair.execBitmapSet(false, tick), "the visit drops the dead pot's tick");
        assertEq(_restingDead(false, tick), residual, "the residual stays in the cell");
        assertGt(_swapToken0InCountingFills(2e13), 0, "the next swap's slot reaches the live wall");
    }

    function test_flipOnFill_reListsADroppedPotWhenItRegrows() public {
        int24 tick = _spotTick() + 2;
        _placeCell1(tick, 100 * CELL1);
        uint256 residual = _partialFillLeavingUnderOneUnit(tick, 100 * CELL1);
        assertGt(_deadBucket(true, tick).potNorm, 0, "the fill's proceeds rest as a token0 pot");
        _swapToken0InCountingFills(2e13);
        assertFalse(pair.execBitmapSet(false, tick), "the dead pot was dropped");

        _swapToken1In(3e29);

        assertTrue(pair.execBitmapSet(false, tick), "the flip back into the pot re-lists the tick");
        uint256 resting = _restingDead(false, tick);
        assertGt(resting, residual, "the pot regrew");
        assertGt(
            Sweep._outToIn(false, resting, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e12, 1),
            0,
            "and can fill again"
        );
    }

    function test_closeLiquidity_returnsADroppedPotWhole() public {
        int24 tick = _spotTick() + 2;
        _placeCell1(tick, CELL1);
        _partialFillLeavingUnderOneUnit(tick, CELL1);
        _swapToken0InCountingFills(2e13);
        assertFalse(pair.execBitmapSet(false, tick), "the dead pot was dropped");
        (uint256 preview0, uint256 preview1) = IUniPoolPair(address(pair)).previewLiquidityClose(alice, tick, WAD);

        uint256 before0 = token0.balanceOf(alice);
        uint256 before1 = token1.balanceOf(alice);
        vm.prank(alice);
        pair.closeLiquidity(tick, WAD, address(0));

        assertEq(token0.balanceOf(alice) - before0, preview0, "token0 paid as previewed");
        assertEq(token1.balanceOf(alice) - before1, preview1, "token1 paid as previewed");
        assertGt(preview1, 0, "the dropped pot's residual is paid back");
    }

    function test_placeLiquidity_joinATickAway_overADroppedCrossedPot_booksThatLegIdle() public {
        int24 tick = _spotTick() + 2;
        _placeCell1(tick, 100 * CELL1);
        _partialFillLeavingUnderOneUnit(tick, 100 * CELL1);
        _swapToken0InCountingFills(2e13);
        assertFalse(pair.execBitmapSet(false, tick), "the crossed pot was dropped");
        assertGt(
            pair.spotWad(), TickMath._calcPriceAtTick(tick + 1, OnePercentGrid.GRID), "the spot is a tick past the cell"
        );
        uint256 potNormBefore = _deadBucket(false, tick).potNorm;
        uint128 idleBefore = IUniPoolPair(address(pair)).getFlipCell(tick).idle1;
        token0.mint(bob, 1e6);
        token1.mint(bob, 1e18);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        (uint128 shares,, uint128 used1) = pair.placeLiquidity(tick, 1e6, 1e18, 0, address(0));
        vm.stopPrank();
        assertGt(shares, 0, "the cell takes a join");
        assertGt(used1, 0, "the join pays its part of the crossed leg");
        assertEq(_deadBucket(false, tick).potNorm, potNormBefore, "the dropped pot does not regrow");
        assertEq(
            IUniPoolPair(address(pair)).getFlipCell(tick).idle1, idleBefore + used1, "the crossed part parks in idle"
        );
    }

    function testFuzz_sweep_neverListsAPotItCannotFill(uint128 cellAmount, uint64 shortBy, uint64 swapIn) public {
        cellAmount = uint128(bound(cellAmount, 1e16, 100e18));
        int24 tick = _spotTick() + 2;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _placeCell1(tick, cellAmount);
        uint256 capCost = Sweep._outToInUp(false, cellAmount, b, 1e12, 1);
        vm.assume(capCost > 1);
        uint256 paid = capCost - bound(shortBy, 1, capCost - 1);
        vm.assume(_tryFillToken1(tick, uint128(paid)));

        _swapToken0InCountingFills(uint128(bound(swapIn, 2e13, 4e13)));
        assertGt(pair.spotWad(), b, "the swap crosses the cell's tick");

        if (pair.execBitmapSet(false, tick)) {
            assertGt(Sweep._outToIn(false, _restingDead(false, tick), b, 1e12, 1), 0, "a listed pot can fill");
        }
    }

    function testFuzz_flipOnFill_reListsThePotItBooksInto(uint128 cellAmount, uint64 shortBy, uint96 swapIn) public {
        cellAmount = uint128(bound(cellAmount, 1e20, 1e22));
        int24 tick = _spotTick() + 2;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _placeCell1(tick, cellAmount);
        uint256 capCost = Sweep._outToInUp(false, cellAmount, b, 1e12, 1);
        uint256 paid = capCost - bound(shortBy, 1, capCost - 1);
        vm.assume(_tryFillToken1(tick, uint128(paid)));
        vm.assume(_deadBucket(true, tick).potNorm != 0);
        _swapToken0InCountingFills(2e13);
        uint256 potBefore = _deadBucket(false, tick).potNorm;

        vm.recordLogs();
        _swapToken1In(uint128(bound(swapIn, 3e29, 6e29)));

        assertTrue(_sawFlipFrom(tick, true), "the token0 pot fills and flips back");
        assertGt(_deadBucket(false, tick).potNorm, potBefore, "into the token1 pot");
        assertTrue(pair.execBitmapSet(false, tick), "a booking into the pot lists its tick");
    }

    function _one() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _oneFillTick() internal {
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFillTicks(0, 1);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _threshold1(int24 tick) internal pure returns (uint256) {
        return uint256(WAD).fullMulDiv(1e12, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID));
    }

    function _deadBucket(bool isToken0, int24 tick) internal view returns (ExecBucket memory) {
        return IUniPoolPair(address(pair)).getExecBucketDead(tick, isToken0);
    }

    function _restingDead(bool isToken0, int24 tick) internal view returns (uint256) {
        ExecBucket memory bucket = _deadBucket(isToken0, tick);
        return ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor);
    }

    function _potNormOf(uint256 amount, int24 tick) internal view returns (uint256) {
        return ExecMath._normalize(amount, _deadBucket(false, tick).remainingFactor);
    }

    function _placeCell0(int24 tick, uint128 amount) internal {
        token0.mint(alice, amount);
        vm.startPrank(alice);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, amount, 0, 0, address(0));
        vm.stopPrank();
    }

    function _placeCell1(int24 tick, uint128 amount) internal {
        token1.mint(alice, amount);
        vm.startPrank(alice);
        token1.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, 0, amount, 0, address(0));
        vm.stopPrank();
    }

    function _placeWall0(int24 tick) internal {
        token0.mint(bob, WALL);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, WALL, false, address(0));
        vm.stopPrank();
    }

    function _placeLiveToken1Wall(int24 tick) internal {
        token1.mint(carol, 1e18);
        vm.startPrank(carol);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick, 1e18, false, address(0));
        vm.stopPrank();
    }

    function _fillToken0AndReadFlip(int24 tick, uint128 filledInput)
        internal
        returns (uint128 flipped_, uint128 idle_)
    {
        uint128 net = uint128(
            Sweep._outToInUp(true, filledInput, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e12, 1)
        );
        token1.mint(taker, net);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: net, amountOut: 0, to: taker }));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 flips;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFlipped.selector) continue;
            ++flips;
            (flipped_, idle_,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
        }
        assertEq(flips, 1, "one flip");
    }

    function _partialFillLeavingUnderOneUnit(int24 tick, uint128 cell) internal returns (uint256 residual_) {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        assertTrue(_tryFillToken1(tick, uint128(Sweep._outToInUp(false, cell, b, 1e12, 1) - 1)), "the fill lands");
        residual_ = _restingDead(false, tick);
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertGe(residual_, min1, "the residual clears the minimum");
        assertEq(Sweep._outToIn(false, residual_, b, 1e12, 1), 0, "yet is worth under one raw token0 unit");
    }

    function _tryFillToken1(int24 tick, uint128 amountIn) internal returns (bool ok_) {
        if (amountIn == 0) return false;
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _swapToken0InCountingFills(uint128 amountIn) internal returns (uint256 fills_) {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(pair) && logs[i].topics.length > 0
                    && logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector
            ) ++fills_;
        }
    }

    function _swapToken1In(uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _sawFlipFrom(int24 tick, bool fromToken0) internal returns (bool seen_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length != 3) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFlipped.selector) continue;
            if (int24(int256(uint256(logs[i].topics[1]))) != tick) continue;
            if ((uint256(logs[i].topics[2]) != 0) == fromToken0) seen_ = true;
        }
    }
}
