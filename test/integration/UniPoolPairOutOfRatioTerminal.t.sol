// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { OrderFilledData, SwapParams, TickId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSwap as SwapLib } from "../../src/libraries/UniPoolPairSwap.sol";
import { UniPoolPairSweep as SweepLib } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairDrainHarness, deployUniPoolPairDrainHarness } from "../harness/UniPoolPairDrainHarness.t.sol";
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

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairDrainHarness;

contract UniPoolPairOutOfRatioTerminalTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairDrainHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairDrainHarness impl = deployUniPoolPairDrainHarness();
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
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp);
        pair = UniPoolPairDrainHarness(address(p));
        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick) internal returns (uint256 id) {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(inputIsToken0, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function test_cancelOrder_paysEscrowAtToken1OutOfRatioTerminal() public {
        int24 tick = _spotTick() + 5;
        uint256 id = _place(maker, false, 100e18, tick);
        pair.drainPricingReserve(false);

        uint256 balBefore = token1.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, false, address(0));

        assertEq(cancelled, 100e18, "the whole resting escrow paid real");
        assertEq(token1.balanceOf(maker) - balBefore, 100e18, "escrow returned to the maker");
        assertEq(pair.ledger1().orderBalance, 0, "order escrow fully released");
    }

    function test_cancelOrder_otherSideAtToken1OutOfRatioTerminal() public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, true, 100e18, tick);
        pair.drainPricingReserve(false);

        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, false, address(0));
        assertEq(cancelled, 100e18, "cancel pays real immediately, never bricked");
        assertEq(token0.balanceOf(maker) - balBefore, 100e18, "escrow returned to the maker");
    }

    function test_swap_harvestsToken1WallAtToken1OutOfRatioTerminal() public {
        int24 tick = _spotTick() + 5;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _place(maker, false, 100e18, tick);
        pair.drainPricingReserve(false);

        uint128 amountIn = 10e18;
        token0.mint(taker, amountIn);
        uint256 takerBal1 = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 fills;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) {
                continue;
            }
            assertEq(logs[i].topics[1], bytes32(TickId.unwrap(Ticks._calcTickId(tick, 0))), "filled sub-bucket key");
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            assertEq(d.makerOutput, SweepLib._outToIn(false, d.filledInput, b, 1, 1), "fill at B");
            ++fills;
        }
        assertEq(fills, 1, "one OrderFilled for the stale wall");
        assertGt(token1.balanceOf(taker) - takerBal1, 0, "the stale wall filled, output delivered real");
        assertEq(pair.ledger1().pricingReserve, 0, "the dead curve was never drawn");
    }

    function test_quoteAmountOut_matchesSwapAtToken1OutOfRatioTerminal() public {
        int24 tick = _spotTick() + 5;
        _place(maker, false, 100e18, tick);
        pair.drainPricingReserve(false);

        (uint128 quotedOut, uint256 wallOut, uint256 residualNetIn,) =
            IUniPoolPair(address(pair)).quoteAmountOut(false, 10e18);
        assertEq(residualNetIn, 0, "the wall absorbs the whole net budget");
        assertEq(wallOut, quotedOut, "wall-only quote");

        token0.mint(taker, 10e18);
        uint256 takerBal1 = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: 10e18, amountOut: quotedOut, isToken0Out: false, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        assertEq(token1.balanceOf(taker) - takerBal1, quotedOut, "quote == execution on the same state");
    }

    function test_getAmountIn_refusesAtToken1OutOfRatioTerminal() public {
        pair.drainPricingReserve(false);

        SwapLib.SwapInfo memory info = SwapLib.getSwapInfo(address(factory), address(pair), address(token1));
        assertTrue(info.isToken0Out, "token1 in, token0 out");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        FeesLib.getAmountIn(info.curve, info.isToken0Out, 10e18, info.fees);
    }

    function test_getAmountIn_matchesWallFreeSwapRefusalAtToken1OutOfRatioTerminal() public {
        pair.drainPricingReserve(false);

        token1.mint(taker, 10e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: 10e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();

        SwapLib.SwapInfo memory info = SwapLib.getSwapInfo(address(factory), address(pair), address(token1));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        FeesLib.getAmountIn(info.curve, info.isToken0Out, 10e18, info.fees);
    }

    function test_cancelOrder_paysEscrowAtToken0OutOfRatioTerminal() public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, true, 100e18, tick);
        pair.drainPricingReserve(true);

        uint256 balBefore = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, false, address(0));
        assertEq(cancelled, 100e18, "token0-drained mirror: free cancel at the traversed classification");
        assertEq(token0.balanceOf(maker) - balBefore, 100e18, "escrow returned to the maker");
    }
}
