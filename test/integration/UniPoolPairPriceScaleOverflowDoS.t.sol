// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, logUniform } from "../utils/PairCreationConfig.sol";
import { MockERC20, UniPoolPairOrderHarness, deployUniPoolPairOrderHarness } from "./UniPoolPairOrders.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairOrderHarness;

/// @dev The poison walls rest at `MAX_TICK - 1`, the top tick of the ONE order/borrow tick domain
/// `[MIN_TICK, MAX_TICK)` ({UniPoolPairLimitOrder.placeOrder} rejects the ceiling itself with
/// `UniPoolPairInvalidTick`); its `B` is still astronomically above any spot the fixture reaches, i.e. beyond the
/// reconstruction bracket these tests exercise.
contract UniPoolPairPriceScaleOverflowDoSTest is Test {
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal attacker = address(0xBAD);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairOrderHarness internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        UniPoolPairOrderHarness pairImpl = deployUniPoolPairOrderHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);
        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        genesis0 = 10_000e18;
        genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairOrderHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    function _priceScale() internal view returns (uint256 ps_) {
        (,, ps_,,,) = IUniPoolPair(address(pair)).getCurveParams();
    }

    function _deployPairWith(uint128 g0, uint128 g1)
        internal
        returns (UniPoolPairOrderHarness p_, MockERC20 t0_, MockERC20 t1_)
    {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (t0_, t1_) = address(a) < address(b) ? (a, b) : (b, a);
        t0_.mint(owner, g0);
        t1_.mint(owner, g1);
        t0_.approve(address(factory), type(uint256).max);
        t1_.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(t0_), address(t1_), 10_000, g0, g1, lp);
        p_ = UniPoolPairOrderHarness(address(p));
        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(p_));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    function _psOf(UniPoolPairOrderHarness p) internal view returns (uint256 ps_) {
        (,, ps_,,,) = IUniPoolPair(address(p)).getCurveParams();
    }

    function _riseSwapDeliversToken1(UniPoolPairOrderHarness p, MockERC20 t0, MockERC20 t1, uint128 amountIn) internal {
        t0.mint(taker, amountIn);
        vm.startPrank(taker);
        t0.approve(address(p), type(uint256).max);
        p.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertGt(t1.balanceOf(taker), 0, "rising swap delivered token1");
    }

    function _placeToken1Sell(UniPoolPairOrderHarness p, MockERC20 t1, int24 tick, uint128 amount)
        internal
        returns (uint256 orderId_)
    {
        t1.mint(attacker, amount);
        vm.startPrank(attacker);
        t1.approve(address(p), type(uint256).max);
        (orderId_,) = p.placeOrderTracked(false, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _placeToken1SellAt(int24 tick, uint128 amount) internal returns (uint256 orderId_) {
        token1.mint(attacker, amount);
        vm.startPrank(attacker);
        token1.approve(address(pair), type(uint256).max);
        (orderId_,) = pair.placeOrderTracked(false, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function test_lowPriceScalePrecondition() public view {
        assertLt(_priceScale(), WAD / 2, "precondition: priceScale < 0.5e18 (overflow regime)");
        assertGt(_priceScale(), 0, "sanity: priceScale nonzero");
    }

    function test_swapSucceeds_withPoisonOrderAtExtremeTick() public {
        int24 poisonTick = OnePercentGrid.MAX_TICK - 1;
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _placeToken1SellAt(poisonTick, min1 == 0 ? uint128(1e18) : min1);

        uint128 amountIn = genesis0 / 10;
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();

        assertGt(token1.balanceOf(taker), 0, "taker received token1 (swap not DoSed by the poison tick)");
    }

    function test_quoteAmountOutSucceeds_withPoisonOrderAtExtremeTick() public {
        int24 poisonTick = OnePercentGrid.MAX_TICK - 1;
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _placeToken1SellAt(poisonTick, min1 == 0 ? uint128(1e18) : min1);

        uint128 amountIn = genesis0 / 10;
        (uint128 amountOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, amountIn);
        assertGt(amountOut, 0, "quoteAmountOut returned a quote (not DoSed by the poison tick)");
    }

    function test_poisonOrderIsAnExactNoOpOnTheQuote() public {
        uint128 amountIn = genesis0 / 10;
        (uint128 outBefore, uint256 wallBefore, uint256 netBefore, uint256 curveBefore) =
            IUniPoolPair(address(pair)).quoteAmountOut(false, amountIn);

        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _placeToken1SellAt(OnePercentGrid.MAX_TICK - 1, min1 == 0 ? uint128(1e18) : min1);

        (uint128 outAfter, uint256 wallAfter, uint256 netAfter, uint256 curveAfter) =
            IUniPoolPair(address(pair)).quoteAmountOut(false, amountIn);

        assertEq(outAfter, outBefore, "out-of-bracket poison tick leaves amountOut unchanged");
        assertEq(wallAfter, wallBefore, "poison tick contributes no wall leg");
        assertEq(netAfter, netBefore, "poison tick does not move the residual net-in");
        assertEq(curveAfter, curveBefore, "poison tick does not move the curve leg");
    }

    function test_poisonOrderStaysRestingAndIsCancellable() public {
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 poison = min1 == 0 ? uint128(1e18) : min1;
        uint256 orderId = _placeToken1SellAt(OnePercentGrid.MAX_TICK - 1, poison);

        uint128 amountIn = genesis0 / 10;
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();

        assertEq(
            IUniPoolPair(address(pair)).getOrder(orderId).owner, attacker, "poison order still rests after the swap"
        );

        uint256 balBefore = token1.balanceOf(attacker);
        vm.prank(attacker);
        pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(token1.balanceOf(attacker) - balBefore, poison, "cancel refunds the poison order's full input");
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "poison order cleared after cancel");
    }

    function test_multipleExtremeOrdersDoNotDoS() public {
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 amount = min1 == 0 ? uint128(1e18) : min1;
        _placeToken1SellAt(OnePercentGrid.MAX_TICK - 1, amount);
        _placeToken1SellAt(OnePercentGrid.MAX_TICK - 2, amount);
        _placeToken1SellAt(OnePercentGrid.MAX_TICK - 500, amount);

        uint128 amountIn = genesis0 / 10;
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertGt(token1.balanceOf(taker), 0, "swap unaffected by a cluster of extreme out-of-bracket orders");
    }

    function testFuzz_swapNeverRevertsForAnyExtremeTick(uint16 tickRaw, uint128 amountRaw) public {
        int24 poisonTick = int16(uint16(bound(tickRaw, 12_500, uint256(uint24(OnePercentGrid.MAX_TICK - 1)))));
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _placeToken1SellAt(poisonTick, min1 == 0 ? uint128(1e18) : min1);

        uint128 amountIn = uint128(bound(amountRaw, genesis0 / 100, genesis0 / 4));
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, amountIn);
        assertGt(quotedOut, 0, "quote survives the extreme tick and returns a nonzero output");

        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertGt(token1.balanceOf(taker), 0, "swap survives the extreme tick and delivers token1");
    }

    struct Probe {
        bool ok;
        uint256 out;
        uint256 wallOut;
        bytes4 err;
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_swapNeverRevertsForAnyBottomOfTheGridTick_anySwapSize(
        uint16 tickRaw,
        uint256 amountSeed,
        bool highPriceScale
    ) public {
        (UniPoolPairOrderHarness p, MockERC20 t0, MockERC20 t1) =
            highPriceScale ? _deployPairWith(1_000_000e18, 10_000e18) : (pair, token0, token1);
        int24 highest = _approxSpotTick(p) - 3;
        int24 tick = OnePercentGrid.MIN_TICK
            + int24(int256(bound(uint256(tickRaw), 0, uint256(int256(highest - OnePercentGrid.MIN_TICK)))));
        (, uint256 reserve1) = IUniPoolPair(address(p)).getReserves();
        _assertPoisonDoesNotDoS(p, t0, t1, tick, uint128(logUniform(amountSeed, 1, reserve1 / 4)));
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_smallSwapNeverRevertsForAnyTopOfTheGridTick(uint16 tickRaw, uint256 amountSeed) public {
        int24 lowest = _approxSpotTick(pair) + 3;
        int24 tick =
            lowest + int24(int256(bound(uint256(tickRaw), 0, uint256(int256(OnePercentGrid.MAX_TICK - 1 - lowest)))));
        _assertPoisonDoesNotDoS(pair, token0, token1, tick, uint128(logUniform(amountSeed, 1, genesis0 / 100 - 1)));
    }

    function test_swapSucceeds_withPoisonOrderAtTheBottomTick_dustToLargeSwaps_bothPriceScales() public {
        (UniPoolPairOrderHarness high, MockERC20 h0, MockERC20 h1) = _deployPairWith(1_000_000e18, 10_000e18);
        assertGt(_psOf(high), 2 * WAD, "the mirrored pair sits at a high price scale");
        uint128[4] memory amounts = [uint128(1), 1e6, 1e18, genesis1 / 4];
        uint128[4] memory highAmounts = [uint128(1), 1e6, 1e16, 2500e18];
        for (uint256 k; k < amounts.length; ++k) {
            _assertPoisonDoesNotDoS(pair, token0, token1, OnePercentGrid.MIN_TICK, amounts[k]);
            _assertPoisonDoesNotDoS(high, h0, h1, OnePercentGrid.MIN_TICK, highAmounts[k]);
        }
    }

    function test_smallSwapSucceeds_withPoisonOrderAtExtremeTick() public {
        uint128[4] memory amounts = [uint128(1), 1e6, 1e15, genesis0 / 100 - 1];
        for (uint256 k; k < amounts.length; ++k) {
            _assertPoisonDoesNotDoS(pair, token0, token1, OnePercentGrid.MAX_TICK - 1, amounts[k]);
        }
    }

    function _approxSpotTick(UniPoolPairOrderHarness p) internal view returns (int24 tick_) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(p)).getReserves();
        tick_ = TickMath._calcTickAtPrice(r0 * WAD / r1, TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _assertPoisonDoesNotDoS(
        UniPoolPairOrderHarness p,
        MockERC20 t0,
        MockERC20 t1,
        int24 tick,
        uint128 amountIn
    ) internal {
        bool isToken0Out = tick < _approxSpotTick(p);
        string memory what = string.concat("tick ", vm.toString(tick), ", amountIn ", vm.toString(amountIn));
        Probe memory clean = _swapProbe(p, t0, t1, isToken0Out, amountIn);
        uint256 snap = vm.snapshotState();
        (uint128 min0, uint128 min1) = IUniPoolPair(address(p)).getMinTokenAmounts();
        if (isToken0Out) _placeToken0Sell(p, t0, tick, min0 == 0 ? uint128(1e18) : min0);
        else _placeToken1Sell(p, t1, tick, min1 == 0 ? uint128(1e18) : min1);
        Probe memory quote = _quoteProbe(p, isToken0Out, amountIn);
        Probe memory exec = _swapProbe(p, t0, t1, isToken0Out, amountIn);
        if (clean.ok) assertTrue(exec.ok, string.concat(what, ": the poison order never blocks a swap that lands"));
        if (quote.ok && exec.ok) {
            assertEq(exec.out, quote.out, string.concat(what, ": the swap delivers the quote"));
            if (quote.wallOut == 0) {
                assertEq(exec.out, clean.out, string.concat(what, ": a poison the swap never reaches changes nothing"));
            }
        } else if (!quote.ok && !exec.ok) {
            assertEq(quote.err, exec.err, string.concat(what, ": the quote refuses with the swap's own error"));
            assertEq(exec.err, clean.err, string.concat(what, ": the swap refuses as it does without the poison"));
        } else {
            assertTrue(quote.ok, string.concat(what, ": the quote never refuses a swap that lands"));
            assertEq(
                exec.err,
                IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector,
                string.concat(what, ": the only quote-then-revert is the virtual-price check")
            );
            (uint24 lpSwapFeePips,,) = IUniPoolPair(address(p)).getFeesPips();
            assertLe(
                uint256(amountIn) * lpSwapFeePips / PIPS, 1, string.concat(what, ": only a trade whose fee is dust")
            );
        }
        vm.revertToState(snap);
    }

    function _placeToken0Sell(UniPoolPairOrderHarness p, MockERC20 t0, int24 tick, uint128 amount) internal {
        t0.mint(attacker, amount);
        vm.startPrank(attacker);
        t0.approve(address(p), type(uint256).max);
        p.placeOrderTracked(true, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _quoteProbe(UniPoolPairOrderHarness p, bool isToken0Out, uint128 amountIn)
        internal
        view
        returns (Probe memory probe_)
    {
        try IUniPoolPair(address(p)).quoteAmountOut(isToken0Out, amountIn) returns (
            uint128 out, uint256 wallOut, uint256, uint256
        ) {
            (probe_.ok, probe_.out, probe_.wallOut) = (true, out, wallOut);
        } catch (bytes memory reason) {
            probe_.err = bytes4(reason);
        }
    }

    function _swapProbe(UniPoolPairOrderHarness p, MockERC20 t0, MockERC20 t1, bool isToken0Out, uint128 amountIn)
        internal
        returns (Probe memory probe_)
    {
        uint256 snap = vm.snapshotState();
        (MockERC20 tokenIn, MockERC20 tokenOut) = isToken0Out ? (t1, t0) : (t0, t1);
        tokenIn.mint(taker, amountIn);
        uint256 before = tokenOut.balanceOf(taker);
        vm.startPrank(taker);
        tokenIn.approve(address(p), type(uint256).max);
        try p.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            (probe_.ok, probe_.out) = (true, tokenOut.balanceOf(taker) - before);
        } catch (bytes memory reason) {
            probe_.err = bytes4(reason);
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function test_legitInBracketOrderStillFillsWhilePoisonRests() public {
        int24 legitTick = -450;
        (, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 legitAmount = min1 == 0 ? uint128(1e18) : min1 * 50;
        uint256 legitId = _placeToken1SellAt(legitTick, legitAmount);

        uint128 amountIn = genesis0 / 4;
        (uint128 outNoPoison, uint256 wallNoPoison,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, amountIn);
        assertGt(wallNoPoison, 0, "precondition: the legit in-bracket order fills (nonzero wall leg)");

        uint256 poisonId = _placeToken1SellAt(OnePercentGrid.MAX_TICK - 1, min1 == 0 ? uint128(1e18) : min1);

        (uint128 outWithPoison, uint256 wallWithPoison,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, amountIn);
        assertEq(outWithPoison, outNoPoison, "poison tick does not perturb the taker output");
        assertEq(wallWithPoison, wallNoPoison, "poison tick does not truncate the legit wall fill");

        _riseSwapDeliversToken1(pair, token0, token1, amountIn);
        assertLt(
            IUniPoolPair(address(pair)).getOrder(legitId).inputShares,
            legitAmount,
            "the legit order actually filled (resting shares shrank)"
        );
        assertEq(
            IUniPoolPair(address(pair)).getOrder(poisonId).owner, attacker, "the poison order stayed resting (unfilled)"
        );
    }

    function test_thresholdBoundary_justBelowHalf_saturatesAndSwaps() public {
        (UniPoolPairOrderHarness p, MockERC20 t0, MockERC20 t1) = _deployPairWith(490_000e18, 1_000_000e18);
        assertLt(_psOf(p), WAD / 2, "priceScale just below the overflow threshold");
        (, uint128 m1) = IUniPoolPair(address(p)).getMinTokenAmounts();
        _placeToken1Sell(p, t1, OnePercentGrid.MAX_TICK - 1, m1 == 0 ? uint128(1e18) : m1);
        _riseSwapDeliversToken1(p, t0, t1, 490_000e18 / 10);
    }

    function test_thresholdBoundary_aboveHalf_immunePathStillSwaps() public {
        (UniPoolPairOrderHarness p, MockERC20 t0, MockERC20 t1) = _deployPairWith(700_000e18, 1_000_000e18);
        assertGt(_psOf(p), WAD / 2, "priceScale above the overflow threshold (immune, non-overflowing bridge)");
        (, uint128 m1) = IUniPoolPair(address(p)).getMinTokenAmounts();
        _placeToken1Sell(p, t1, OnePercentGrid.MAX_TICK - 1, m1 == 0 ? uint128(1e18) : m1);
        _riseSwapDeliversToken1(p, t0, t1, 700_000e18 / 10);
    }
}
