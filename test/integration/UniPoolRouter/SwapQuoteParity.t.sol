// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPair;

contract UniPoolRouterSwapQuoteParityTest is UniPoolRouterFixture {
    bytes internal constant SWAP_EXACT_IN_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_EXACT_OUT_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));

    uint128 internal constant WALL = 150_000e18;
    uint128 internal constant LENT_WALL = 5000e18;
    uint128 internal constant FUZZ_MIN_OUT = 1;
    uint128 internal constant FUZZ_MAX_OUT = 150_000e18;
    uint16 internal constant MAX_BUFFER_BPS = 500;
    uint16 internal constant MID_BUFFER_BPS = 10;

    address internal maker = makeAddr("maker");
    address internal maker2 = makeAddr("maker2");
    address internal recipient = makeAddr("recipient");

    struct HopChain {
        uint128 sent;
        uint128 delivered;
    }

    struct Snapshot {
        uint256 payer;
        uint256 recipient;
        uint256 mid;
        uint256 initiator;
    }

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](2);
        pairs[0] = IUniPoolPair(address(pair));
        pairs[1] = pairBC;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);

        token0.mint(trader, 20_000_000e18);
        token1.mint(trader, 20_000_000e18);
        tokenC.mint(trader, 20_000_000e18);
        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        tokenC.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_swapExactOut_flatBook_settlesEveryTarget() public {
        _sweepGrid(address(token0), address(token1), 0);
        _sweepGrid(address(token1), address(token0), 0);
    }

    function test_swapExactOut_twoSidedWalls_settlesEveryTarget() public {
        _bookTwoSidedWalls();
        _sweepGrid(address(token0), address(token1), 0);
        _sweepGrid(address(token1), address(token0), 0);
    }

    function test_swapExactOut_lentLadder_settlesEveryTarget() public {
        _bookLentLadder();
        _sweepGrid(address(token0), address(token1), 0);
        _sweepGrid(address(token1), address(token0), 0);
    }

    function test_swapExactOut_bufferedInput_settlesEveryTarget() public {
        _bookTwoSidedWalls();
        _sweepGrid(address(token0), address(token1), 100);
        _sweepGrid(address(token1), address(token0), 100);
    }

    function test_swapExactOut_twoHop_settlesEveryTarget() public {
        _bookTwoSidedWalls();
        uint128[] memory targets = _targets();
        for (uint256 i; i < targets.length; ++i) {
            uint256 snap = vm.snapshotState();
            _assertExactOutTwoHop(address(token0), address(token1), address(tokenC), targets[i]);
            vm.revertToState(snap);
            snap = vm.snapshotState();
            _assertExactOutTwoHop(address(tokenC), address(token1), address(token0), targets[i]);
            vm.revertToState(snap);
        }
    }

    function test_swapExactOut_twoHop_aRazorEdgeChainFailsClosedAndTheBufferFixesIt() public {
        _bookTwoSidedWalls();
        uint128[] memory targets = _targets();
        uint256 razorEdgeFailures;
        for (uint256 i; i < targets.length; ++i) {
            uint256 snap = vm.snapshotState();
            razorEdgeFailures += _razorEdgeTwoHopFailsClosed(
                address(token0), address(token1), address(tokenC), targets[i]
            );
            vm.revertToState(snap);
            snap = vm.snapshotState();
            _assertExactOutTwoHop(address(token0), address(token1), address(tokenC), targets[i]);
            vm.revertToState(snap);
        }
        assertGt(razorEdgeFailures, 0, "the unbuffered chain is genuinely unsafe on this grid");
    }

    function test_swapExactOut_oneWeiBelowTheQuote_revertsOnThePairFloorWithNothingMoved() public {
        _bookTwoSidedWalls();
        (uint128 exactIn,) = quoter.simulateAmountIn(address(pair), address(token0), 50_000e18);
        uint256 balanceBefore = token0.balanceOf(trader);
        uint256 allowanceBefore = token0.allowance(trader, address(router));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _executeExactOut(exactIn - 1, 50_000e18, _path(address(token0), address(token1)), recipient);

        assertEq(token0.balanceOf(trader), balanceBefore, "no input left the payer");
        assertEq(token0.allowance(trader, address(router)), allowanceBefore, "no allowance was consumed");
        assertEq(token1.balanceOf(recipient), 0, "the recipient was paid nothing");
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_swapExactOut_settlesAnyTarget(uint128 amountOut) public {
        _bookTwoSidedWalls();
        amountOut = uint128(bound(amountOut, FUZZ_MIN_OUT, FUZZ_MAX_OUT));
        _assertExactOutSingleHop(address(token0), address(token1), amountOut, 0);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_swapExactOut_anyBufferLandsOnTheInitiator(uint128 amountOut, uint16 bufferBps) public {
        _bookLentLadder();
        amountOut = uint128(bound(amountOut, 1e12, FUZZ_MAX_OUT));
        bufferBps = uint16(bound(bufferBps, 0, MAX_BUFFER_BPS));
        _assertExactOutSingleHop(address(token0), address(token1), amountOut, bufferBps);
    }

    function test_swapExactIn_singleHop_deliversExactlyTheWallAwareQuote() public {
        _bookTwoSidedWalls();
        uint128 amountIn = 250_000e18;
        (uint128 predicted,,,) = quoter.quoteAmountOut(address(pair), address(token0), amountIn);
        uint256 balanceBefore = token1.balanceOf(recipient);

        _executeExactIn(amountIn, 0, _path(address(token0), address(token1)), recipient);

        assertEq(token1.balanceOf(recipient) - balanceBefore, predicted, "the recipient receives exactly the quote");
        assertEq(token1.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_swapExactIn_twoHop_deliversExactlyTheChainedQuote() public {
        _bookTwoSidedWalls();
        uint128 amountIn = 250_000e18;
        (uint128 hopA,,,) = quoter.quoteAmountOut(address(pair), address(token0), amountIn);
        (uint128 hopB,,,) = quoter.quoteAmountOut(address(pairBC), address(token1), hopA);
        uint256 balanceBefore = tokenC.balanceOf(recipient);

        _executeExactIn(amountIn, 0, _path(address(token0), address(token1), address(tokenC)), recipient);

        assertEq(tokenC.balanceOf(recipient) - balanceBefore, hopB, "the recipient receives the chained quote");
        assertEq(token1.balanceOf(address(router)), 0, "no intermediate token strands on the router");
        assertEq(tokenC.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_swapExactIn_pendingPreamble_deliversExactlySimulateAmountOut() public {
        _seedLiquidationBacklog();
        uint128 amountIn = 100_000e18;
        (uint128 stale,,,) = quoter.quoteAmountOut(address(pair), address(token0), amountIn);
        (uint128 fresh,,,) = quoter.simulateAmountOut(address(pair), address(token0), amountIn);
        assertTrue(stale != fresh, "the pending preamble moves the quote");
        uint256 balanceBefore = token1.balanceOf(recipient);

        _executeExactIn(amountIn, 0, _path(address(token0), address(token1)), recipient);

        assertEq(token1.balanceOf(recipient) - balanceBefore, fresh, "the settled quote is what the router delivers");
    }

    function test_swapExactOut_pendingPreamble_theStaleQuoteUnderSizesAndTheSettledOneSettles() public {
        _seedLiquidationBacklog();
        uint128 amountOut = 50_000e18;
        (uint128 stale,) = quoter.quoteAmountIn(address(pair), address(token0), amountOut);
        (uint128 fresh,) = quoter.simulateAmountIn(address(pair), address(token0), amountOut);
        assertLt(stale, fresh, "the unsettled quote under-sizes the input");

        uint256 snap = vm.snapshotState();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _executeExactOut(stale, amountOut, _path(address(token0), address(token1)), recipient);
        vm.revertToState(snap);

        (uint128 delivered,,,) = quoter.simulateAmountOut(address(pair), address(token0), fresh);
        uint256 payerBefore = token0.balanceOf(trader);
        uint256 initiatorBefore = token1.balanceOf(trader);

        _executeExactOut(fresh, amountOut, _path(address(token0), address(token1)), recipient);

        assertEq(payerBefore - token0.balanceOf(trader), fresh, "the settled sizing is what the router pulls");
        assertEq(token1.balanceOf(recipient), amountOut, "the recipient receives the request");
        assertEq(token1.balanceOf(trader) - initiatorBefore, delivered - amountOut, "the initiator gets the surplus");
    }

    function _sweepGrid(address tokenIn, address tokenOut, uint16 bufferBps) internal {
        uint128[] memory targets = _targets();
        for (uint256 i; i < targets.length; ++i) {
            uint256 snap = vm.snapshotState();
            _assertExactOutSingleHop(tokenIn, tokenOut, targets[i], bufferBps);
            vm.revertToState(snap);
        }
    }

    function _assertExactOutSingleHop(address tokenIn, address tokenOut, uint128 amountOut, uint16 bufferBps) internal {
        (uint128 exactIn,) = quoter.simulateAmountIn(_pairOf(tokenIn, tokenOut), tokenIn, amountOut);
        uint128 sent = exactIn + uint128((uint256(exactIn) * bufferBps) / 10_000);
        (uint128 delivered,,,) = quoter.quoteAmountOut(_pairOf(tokenIn, tokenOut), tokenIn, sent);
        uint256 payerBefore = MockERC20(tokenIn).balanceOf(trader);
        uint256 recipientBefore = MockERC20(tokenOut).balanceOf(recipient);
        uint256 initiatorBefore = MockERC20(tokenOut).balanceOf(trader);

        _executeExactOut(sent, amountOut, _path(tokenIn, tokenOut), recipient);

        assertEq(payerBefore - MockERC20(tokenIn).balanceOf(trader), sent, "the payer pays exactly what was sent");
        assertEq(
            MockERC20(tokenOut).balanceOf(recipient) - recipientBefore, amountOut, "the recipient gets the request"
        );
        assertEq(
            MockERC20(tokenOut).balanceOf(trader) - initiatorBefore,
            delivered - amountOut,
            "the initiator gets the whole surplus"
        );
        assertEq(MockERC20(tokenIn).balanceOf(address(router)), 0, "no input strands on the router");
        assertEq(MockERC20(tokenOut).balanceOf(address(router)), 0, "no output strands on the router");
    }

    function _razorEdgeTwoHopFailsClosed(address tokenIn, address mid, address tokenOut, uint128 amountOut)
        internal
        returns (uint256 failed_)
    {
        (uint128 hopBIn,) = quoter.simulateAmountIn(_pairOf(mid, tokenOut), mid, amountOut);
        (uint128 sent,) = quoter.simulateAmountIn(_pairOf(tokenIn, mid), tokenIn, hopBIn);
        uint256 payerBefore = MockERC20(tokenIn).balanceOf(trader);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            sent, amountOut, _path(tokenIn, mid, tokenOut), recipient, IUniPoolModule.PaymentType.TransferFrom
        );

        vm.prank(trader);
        try router.execute(SWAP_EXACT_OUT_COMMAND, inputs) { }
        catch (bytes memory err) {
            assertEq(
                bytes4(err), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "it fails on the pair's floor"
            );
            assertEq(MockERC20(tokenIn).balanceOf(trader), payerBefore, "a failed chain costs the payer nothing");
            failed_ = 1;
        }
    }

    function _assertExactOutTwoHop(address tokenIn, address mid, address tokenOut, uint128 amountOut) internal {
        HopChain memory c = _chainTwoHop(tokenIn, mid, tokenOut, amountOut);
        Snapshot memory b = _snapshot(tokenIn, mid, tokenOut);

        _executeExactOut(c.sent, amountOut, _path(tokenIn, mid, tokenOut), recipient);

        assertEq(b.payer - MockERC20(tokenIn).balanceOf(trader), c.sent, "the payer pays exactly what was sent");
        assertEq(MockERC20(tokenOut).balanceOf(recipient) - b.recipient, amountOut, "the recipient gets the request");
        assertEq(MockERC20(mid).balanceOf(trader) - b.mid, 0, "no intermediate token is refunded");
        assertEq(
            MockERC20(tokenOut).balanceOf(trader) - b.initiator,
            c.delivered - amountOut,
            "the initiator gets the whole surplus"
        );
        assertEq(MockERC20(mid).balanceOf(address(router)), 0, "no intermediate token strands on the router");
        assertEq(MockERC20(tokenOut).balanceOf(address(router)), 0, "no output strands on the router");
    }

    function _chainTwoHop(address tokenIn, address mid, address tokenOut, uint128 amountOut)
        internal
        returns (HopChain memory c_)
    {
        (uint128 hopBIn,) = quoter.simulateAmountIn(_pairOf(mid, tokenOut), mid, amountOut);
        hopBIn += uint128((uint256(hopBIn) * MID_BUFFER_BPS) / 10_000);
        (c_.sent,) = quoter.simulateAmountIn(_pairOf(tokenIn, mid), tokenIn, hopBIn);
        (uint128 hopAOut,,,) = quoter.quoteAmountOut(_pairOf(tokenIn, mid), tokenIn, c_.sent);
        (c_.delivered,,,) = quoter.quoteAmountOut(_pairOf(mid, tokenOut), mid, hopAOut);
    }

    function _snapshot(address tokenIn, address mid, address tokenOut) internal view returns (Snapshot memory s_) {
        s_.payer = MockERC20(tokenIn).balanceOf(trader);
        s_.recipient = MockERC20(tokenOut).balanceOf(recipient);
        s_.mid = MockERC20(mid).balanceOf(trader);
        s_.initiator = MockERC20(tokenOut).balanceOf(trader);
    }

    function _targets() internal pure returns (uint128[] memory targets_) {
        targets_ = new uint128[](9);
        targets_[0] = 1_000_003;
        targets_[1] = 7_919_000_017;
        targets_[2] = 3_141_592_653_589;
        targets_[3] = 1_234_567_890_123_457;
        targets_[4] = 999_999_999_999_999_989;
        targets_[5] = 27_182_818_284_590_452_353;
        targets_[6] = 1_729_000_000_000_000_000_001;
        targets_[7] = 41_999_999_999_999_999_999_999;
        targets_[8] = 149_999_999_999_999_999_999_997;
    }

    function _bookTwoSidedWalls() internal {
        int24 spotTick = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
        token1.mint(maker, WALL);
        token0.mint(maker, WALL);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, spotTick + 1, WALL, false, address(0));
        pair.placeOrderTracked(true, spotTick, WALL, false, address(0));
        vm.stopPrank();
    }

    function _bookLentLadder() internal {
        int24 spotTick = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
        token1.mint(maker, 3 * WALL);
        token0.mint(maker2, 3 * WALL);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, spotTick + 1, LENT_WALL, true, address(0));
        pair.placeOrderTracked(false, spotTick + 2, WALL, false, address(0));
        pair.placeOrderTracked(false, spotTick + 3, WALL, false, address(0));
        vm.stopPrank();
        vm.startPrank(maker2);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, spotTick, LENT_WALL, true, address(0));
        pair.placeOrderTracked(true, spotTick - 1, WALL, false, address(0));
        pair.placeOrderTracked(true, spotTick - 2, WALL, false, address(0));
        vm.stopPrank();
    }

    function _seedLiquidationBacklog() internal {
        _openToken0Loan(borrower, 15_000e18, 1);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        _swapOnPair(600_000e18, true, maker2);
        vm.warp(vm.getBlockTimestamp() + 365 days);
    }

    function _executeExactOut(uint128 amountIn, uint128 amountOut, address[] memory path, address to) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(amountIn, amountOut, path, to, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(trader);
        router.execute(SWAP_EXACT_OUT_COMMAND, inputs);
    }

    function _executeExactIn(uint128 amountIn, uint128 amountOutMin, address[] memory path, address to) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(amountIn, amountOutMin, path, to, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(trader);
        router.execute(SWAP_EXACT_IN_COMMAND, inputs);
    }
}
