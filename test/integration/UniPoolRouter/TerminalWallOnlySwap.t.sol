// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { TerminalDrainHarness, deployTerminalDrainHarness } from "../../harness/TerminalDrainHarness.t.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolRouterTerminalWallOnlySwapTest is UniPoolRouterFixture {
    bytes internal constant SWAP_EXACT_IN_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_EXACT_OUT_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));

    uint128 internal constant WALL = 100_000e18;
    uint128 internal constant AMOUNT_IN = 10_000e18;
    uint128 internal constant AMOUNT_OUT = 5000e18;

    address internal maker = makeAddr("maker");
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployTerminalDrainHarness()));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](2);
        pairs[0] = IUniPoolPair(address(pair));
        pairs[1] = pairBC;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);

        token1.mint(trader, 1_000_000e18);
        vm.prank(trader);
        token1.approve(address(router), type(uint256).max);

        int24 tick = TickMath._calcTickAtPrice(
            TerminalDrainHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
        token0.mint(maker, WALL);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick - 5, WALL, false, address(0));
        vm.stopPrank();

        TerminalDrainHarness(address(pair)).drainPricingReserve(true);
    }

    function test_terminal_curveOnlyQuotesRefuseBothDirectionsOfTheWallOnlySwap() public {
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        assertEq(reserve0, 0, "token0 pricing reserve is terminal");
        assertGt(reserve1, 0, "token1 pricing reserve survives");

        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
        quoter.getAmountOut(address(pair), address(token1), AMOUNT_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        quoter.getAmountIn(address(pair), address(token1), AMOUNT_OUT);
    }

    function test_terminal_wallAwareQuotesPriceTheWallOnlySwap() public {
        (uint128 amountOut, uint256 wallOut, uint256 residualNetIn,) =
            quoter.quoteAmountOut(address(pair), address(token1), AMOUNT_IN);
        assertEq(residualNetIn, 0, "the wall absorbs the whole net budget");
        assertEq(wallOut, amountOut, "the output is wall-only");

        (uint128 amountIn, uint128 delivered) = quoter.quoteAmountIn(address(pair), address(token1), AMOUNT_OUT);
        assertGt(amountIn, 0, "the exact-out quote prices the terminal state");
        assertGe(delivered, AMOUNT_OUT, "the quoted input covers the request");
    }

    function test_terminal_routerExactInHarvestsTheStaleWall() public {
        (uint128 predicted,,,) = quoter.quoteAmountOut(address(pair), address(token1), AMOUNT_IN);
        uint256 traderToken1Before = token1.balanceOf(trader);

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            AMOUNT_IN,
            predicted,
            _path(address(token1), address(token0)),
            recipient,
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.prank(trader);
        router.execute(SWAP_EXACT_IN_COMMAND, inputs);

        assertEq(token0.balanceOf(recipient), predicted, "the recipient receives exactly the wall-aware quote");
        assertEq(traderToken1Before - token1.balanceOf(trader), AMOUNT_IN, "the exact input is pulled");
        (uint256 reserve0,) = IUniPoolPair(address(pair)).getReserves();
        assertEq(reserve0, 0, "the dead curve was never drawn");
        assertEq(token0.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_terminal_routerExactOutHarvestsTheStaleWallWithoutQuotingAnything() public {
        (uint128 sized,) = quoter.simulateAmountIn(address(pair), address(token1), AMOUNT_OUT);
        (uint128 delivered,,,) = quoter.quoteAmountOut(address(pair), address(token1), sized);
        uint256 traderToken1Before = token1.balanceOf(trader);

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            sized,
            AMOUNT_OUT,
            _path(address(token1), address(token0)),
            recipient,
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.prank(trader);
        router.execute(SWAP_EXACT_OUT_COMMAND, inputs);

        assertEq(traderToken1Before - token1.balanceOf(trader), sized, "exactly the sent input is pulled");
        assertEq(token0.balanceOf(recipient), AMOUNT_OUT, "the recipient receives exactly the requested output");
        assertEq(token0.balanceOf(trader), delivered - AMOUNT_OUT, "the initiator receives the surplus");
        (uint256 reserve0,) = IUniPoolPair(address(pair)).getReserves();
        assertEq(reserve0, 0, "the dead curve was never drawn");
        assertEq(token0.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_terminal_routerExactOutNeedsNoQuoteAtAll() public {
        uint128 sized = AMOUNT_IN;
        (uint128 delivered,,,) = quoter.quoteAmountOut(address(pair), address(token1), sized);
        assertGt(delivered, AMOUNT_OUT, "the raw input clears the request on the wall alone");

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            sized,
            AMOUNT_OUT,
            _path(address(token1), address(token0)),
            recipient,
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.prank(trader);
        router.execute(SWAP_EXACT_OUT_COMMAND, inputs);

        assertEq(token0.balanceOf(recipient), AMOUNT_OUT, "a raw over-sized input still pays exactly the request");
        assertEq(token0.balanceOf(trader), delivered - AMOUNT_OUT, "the whole overshoot returns to the initiator");
        assertEq(token0.balanceOf(address(router)), 0, "no output strands on the router");
    }
}
