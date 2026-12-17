// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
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

contract UniPoolPairSweepDeliveryBudgetsTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory list = new IUniPoolPair[](1);
        list[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, list);
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, list);
    }

    function test_swap_fallingShortOfARestingWallReadsNoDeliveryBudget() public {
        int24 tick = _spotTick() - 40;
        _place(true, 20_000e18, tick, false);
        uint128 amountIn = 50_000e18;
        uint128 pureOut = pair.pureCurveOut(true, amountIn);

        vm.expectCall(address(token0), abi.encodeCall(IERC20.balanceOf, (address(pair))), 0);
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);
        vm.recordLogs();
        uint256 out = _swap(amountIn, true, PairConstants.HARD_MAX_FILL_TICKS);

        assertEq(_fills(), 0, "no fill");
        assertEq(out, pureOut, "pure curve output");
        assertEq(out, quotedOut, "quote matches");
    }

    function test_swap_risingShortOfARestingWallReadsNoDeliveryBudget() public {
        int24 tick = _spotTick() + 40;
        _place(false, 10_000e18, tick, false);
        uint128 amountIn = 100_000e18;
        uint128 pureOut = pair.pureCurveOut(false, amountIn);

        vm.expectCall(address(token1), abi.encodeCall(IERC20.balanceOf, (address(pair))), 0);
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, amountIn);
        vm.recordLogs();
        uint256 out = _swap(amountIn, false, PairConstants.HARD_MAX_FILL_TICKS);

        assertEq(_fills(), 0, "no fill");
        assertEq(out, pureOut, "pure curve output");
        assertEq(out, quotedOut, "quote matches");
    }

    function test_swap_reachingAnInPathWallReadsTheDeliveryBudgetOnce() public {
        _place(true, 20_000e18, _spotTick() - 5, false);
        uint128 amountIn = 300_000e18;
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);

        vm.expectCall(address(token0), abi.encodeCall(IERC20.balanceOf, (address(pair))), 1);
        vm.recordLogs();
        uint256 out = _swap(amountIn, true, PairConstants.HARD_MAX_FILL_TICKS);

        assertEq(_fills(), 1, "the in-path wall fills");
        assertEq(out, quotedOut, "quote matches");
    }

    function test_swap_harvestingAStaleWallThenAnInPathWallReadsTheDeliveryBudgetOnce() public {
        (int24 staleTick, int24 inPathTick) = _staleAndInPathWalls();
        uint128 amountIn = 300_000e18;
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);

        vm.expectCall(address(token0), abi.encodeCall(IERC20.balanceOf, (address(pair))), 1);
        vm.recordLogs();
        uint256 out = _swap(amountIn, true, PairConstants.HARD_MAX_FILL_TICKS);

        int24[] memory ticks = _filledTicks();
        assertEq(ticks.length, 2, "both walls fill");
        assertEq(ticks[0], staleTick, "the stale wall first");
        assertEq(ticks[1], inPathTick, "then the in-path wall");
        assertEq(out, quotedOut, "quote matches");
    }

    function test_swap_zeroDeliveryBudgetLeavesStaleAndInPathWallsResting() public {
        (int24 staleTick, int24 inPathTick) = _staleAndInPathWalls();
        ExecBucket memory staleBefore = pair.getExecBucketDead0AtVersion(staleTick, 0);
        ExecBucket memory inPathBefore = pair.getExecBucketDead0AtVersion(inPathTick, 0);
        uint128 amountIn = 300_000e18;
        (uint128 curveOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn, 0);
        (uint128 curveIn, uint128 curveDelivered) = IUniPoolPair(address(pair)).quoteAmountIn(true, curveOut, 0);
        vm.mockCall(address(token0), abi.encodeCall(IERC20.balanceOf, (address(pair))), abi.encode(uint256(0)));

        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);
        (uint128 quotedIn, uint128 deliveredOut) = IUniPoolPair(address(pair)).quoteAmountIn(true, curveOut);
        vm.recordLogs();
        uint256 out = _swap(amountIn, true, PairConstants.HARD_MAX_FILL_TICKS);

        assertEq(_fills(), 0, "no fill");
        assertEq(out, curveOut, "the curve-only output");
        assertEq(quotedOut, curveOut, "the exact-in quote prices the curve alone");
        assertEq(quotedIn, curveIn, "the exact-out quote prices the curve alone");
        assertEq(deliveredOut, curveDelivered, "and delivers the curve-only output");
        assertEq(pair.getExecBucketDead0AtVersion(staleTick, 0).remainingFactor, staleBefore.remainingFactor);
        assertEq(pair.getExecBucketDead0AtVersion(inPathTick, 0).remainingFactor, inPathBefore.remainingFactor);
    }

    function testFuzz_swap_matchesQuoteAmountOutWithWallsFiveAndFortyTicksAway(
        uint256 amountSeed,
        bool isToken0Out,
        bool lent
    ) public {
        _placeNearAndFarWalls(isToken0Out, lent);
        uint128 amountIn = uint128(bound(amountSeed, 1e15, isToken0Out ? 600_000e18 : 1_200_000e18));
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, amountIn);

        uint256 out = _swap(amountIn, isToken0Out, PairConstants.HARD_MAX_FILL_TICKS);

        assertEq(out, quotedOut);
    }

    function testFuzz_swap_deliversQuoteAmountInWithWallsFiveAndFortyTicksAway(
        uint256 amountSeed,
        bool isToken0Out,
        bool lent
    ) public {
        _placeNearAndFarWalls(isToken0Out, lent);
        uint128 amountOut = uint128(bound(amountSeed, 1e15, isToken0Out ? 500_000e18 : 250_000e18));
        (uint128 quotedIn, uint128 deliveredOut) = IUniPoolPair(address(pair)).quoteAmountIn(isToken0Out, amountOut);

        uint256 out = _swap(quotedIn, isToken0Out, PairConstants.HARD_MAX_FILL_TICKS);

        assertEq(out, deliveredOut);
        assertGe(out, amountOut);
    }

    function _staleAndInPathWalls() internal returns (int24 staleTick_, int24 inPathTick_) {
        int24 st = _spotTick();
        staleTick_ = st - 3;
        inPathTick_ = st - 20;
        _place(true, 20_000e18, staleTick_, false);
        _place(true, 20_000e18, inPathTick_, false);
        _swap(200_000e18, true, 0);
        assertLt(pair.spotWad(), TickMath._calcPriceAtTick(staleTick_, OnePercentGrid.GRID), "the near wall is stale");
        assertGt(pair.spotWad(), TickMath._calcPriceAtTick(inPathTick_, OnePercentGrid.GRID), "the far one in path");
    }

    function _placeNearAndFarWalls(bool isToken0Out, bool lent) internal {
        int24 st = _spotTick();
        int24 near = isToken0Out ? st - 5 : st + 5;
        int24 far = isToken0Out ? st - 40 : st + 40;
        _place(isToken0Out, isToken0Out ? 40_000e18 : 20_000e18, near, lent);
        _place(isToken0Out, isToken0Out ? 40_000e18 : 20_000e18, far, lent);
    }

    function _place(bool inputIsToken0, uint128 inputAmount, int24 tick, bool wantsLent) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, inputAmount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(inputIsToken0, tick, inputAmount, wantsLent, address(0));
        vm.stopPrank();
    }

    function _swap(uint128 amountIn, bool isToken0Out, uint16 maxFillTicks) internal returns (uint256 out_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        MockERC20 tout = isToken0Out ? token0 : token1;
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" }),
            maxFillTicks
        );
        vm.stopPrank();
        out_ = tout.balanceOf(taker) - before;
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _fills() internal returns (uint256 n_) {
        n_ = _filledTicks().length;
    }

    function _filledTicks() internal returns (int24[] memory ticks_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) ++n;
        }
        ticks_ = new int24[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            ticks_[n++] = int24(uint24(uint256(logs[i].topics[1]) >> 232));
        }
    }
}
