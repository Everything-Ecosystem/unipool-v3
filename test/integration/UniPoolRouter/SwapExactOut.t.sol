// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { SpotHarness, deploySpotHarness } from "../../harness/SpotHarness.t.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolRouterSwapExactOutTest is UniPoolRouterFixture {
    bytes internal constant SWAP_EXACT_IN_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_EXACT_OUT_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));

    uint128 internal constant WALL = 400_000e18;
    uint128 internal constant AMOUNT_OUT = 100_000e18;
    uint128 internal constant MULTIHOP_AMOUNT_OUT = 50_000e18;

    address internal maker = makeAddr("maker");
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](2);
        pairs[0] = IUniPoolPair(address(pair));
        pairs[1] = pairBC;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        token0.mint(trader, 10_000_000e18);
        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);
    }

    function test_swapExactOut_atTheOffChainQuote_paysTheRequestAndRefundsTheDust() public {
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), AMOUNT_OUT);
        (uint128 delivered,,,) = quoter.quoteAmountOut(address(pair), address(token0), amountIn);
        uint256 traderToken0Before = token0.balanceOf(trader);

        _execute(amountIn, AMOUNT_OUT, _path(address(token0), address(token1)), recipient, _transferFrom());

        assertEq(traderToken0Before - token0.balanceOf(trader), amountIn, "exactly the sent input is pulled");
        assertEq(token1.balanceOf(recipient), AMOUNT_OUT, "the recipient receives exactly the requested output");
        assertEq(token1.balanceOf(trader), delivered - AMOUNT_OUT, "the initiator receives the whole surplus");
        assertEq(token1.balanceOf(address(router)), 0, "no output strands on the router");
        assertEq(token0.balanceOf(address(router)), 0, "no input strands on the router");
    }

    function test_swapExactOut_withABuffer_theSurplusGrowsByExactlyWhatTheBufferBuys() public {
        (uint128 exactIn,) = quoter.simulateAmountIn(address(pair), address(token0), AMOUNT_OUT);
        (uint128 tightOut,,,) = quoter.quoteAmountOut(address(pair), address(token0), exactIn);
        uint128 buffered = exactIn + exactIn / 100;
        (uint128 bufferedOut,,,) = quoter.quoteAmountOut(address(pair), address(token0), buffered);
        uint256 traderToken0Before = token0.balanceOf(trader);

        _execute(buffered, AMOUNT_OUT, _path(address(token0), address(token1)), recipient, _transferFrom());

        assertEq(traderToken0Before - token0.balanceOf(trader), buffered, "the buffered input is pulled in full");
        assertEq(token1.balanceOf(recipient), AMOUNT_OUT, "the recipient still receives exactly the request");
        assertEq(token1.balanceOf(trader), bufferedOut - AMOUNT_OUT, "the initiator takes the buffered surplus");
        assertGt(bufferedOut, tightOut, "the buffer buys strictly more output");
        assertEq(token1.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_swapExactOut_wall_recipientStillGetsExactlyTheRequest() public {
        _placeToken1Wall(WALL);
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), AMOUNT_OUT);
        (uint128 delivered,,,) = quoter.quoteAmountOut(address(pair), address(token0), amountIn);
        assertLt(
            amountIn,
            quoter.getAmountIn(address(pair), address(token0), AMOUNT_OUT),
            "the wall makes the request cheaper than the curve-only bound"
        );

        _execute(amountIn, AMOUNT_OUT, _path(address(token0), address(token1)), recipient, _transferFrom());

        assertEq(token1.balanceOf(recipient), AMOUNT_OUT, "the recipient receives exactly the requested output");
        assertEq(token1.balanceOf(trader), delivered - AMOUNT_OUT, "the initiator receives the whole surplus");
        assertEq(token1.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_swapExactOut_oneWeiBelowTheQuote_revertsOnThePairFloorWithNoFundsMoved() public {
        (uint128 exactIn,) = quoter.simulateAmountIn(address(pair), address(token0), AMOUNT_OUT);
        uint256 traderToken0Before = token0.balanceOf(trader);
        uint256 pairToken1Before = token1.balanceOf(address(pair));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _execute(exactIn - 1, AMOUNT_OUT, _path(address(token0), address(token1)), recipient, _transferFrom());

        assertEq(token0.balanceOf(trader), traderToken0Before, "no input left the payer");
        assertEq(token1.balanceOf(address(pair)), pairToken1Before, "no output left the pair");
        assertEq(token1.balanceOf(recipient), 0, "the recipient was paid nothing");
    }

    function test_swapExactOut_multihop_onlyTheFinalHopCarriesTheFloor() public {
        address[] memory path = _path(address(token0), address(token1), address(tokenC));
        (uint128 hopBIn,) = quoter.simulateAmountIn(address(pairBC), address(token1), MULTIHOP_AMOUNT_OUT);
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), hopBIn);
        (uint128 hopAOut,,,) = quoter.quoteAmountOut(address(pair), address(token0), amountIn);
        (uint128 delivered,,,) = quoter.quoteAmountOut(address(pairBC), address(token1), hopAOut);
        uint256 traderToken0Before = token0.balanceOf(trader);
        uint256 pairBCToken1Before = token1.balanceOf(address(pairBC));

        _execute(amountIn, MULTIHOP_AMOUNT_OUT, path, recipient, _transferFrom());

        assertEq(traderToken0Before - token0.balanceOf(trader), amountIn, "the first hop pulls the sent input");
        assertEq(
            token1.balanceOf(address(pairBC)) - pairBCToken1Before,
            hopAOut,
            "the intermediate hop forwards its WHOLE output, unquoted"
        );
        assertEq(tokenC.balanceOf(recipient), MULTIHOP_AMOUNT_OUT, "the recipient receives exactly the output");
        assertEq(tokenC.balanceOf(trader), delivered - MULTIHOP_AMOUNT_OUT, "the surplus goes to the locker");
        assertEq(token1.balanceOf(trader), 0, "no intermediate token is refunded");
        assertEq(token1.balanceOf(address(router)), 0, "no intermediate token strands on the router");
        assertEq(tokenC.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_swapExactOut_addressThisRecipient_keepsExactlyTheRequestOnTheRouter() public {
        _placeToken1Wall(WALL);
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), AMOUNT_OUT);
        (uint128 delivered,,,) = quoter.quoteAmountOut(address(pair), address(token0), amountIn);

        _execute(
            amountIn, AMOUNT_OUT, _path(address(token0), address(token1)), ActionConstants.ADDRESS_THIS, _transferFrom()
        );

        assertEq(token1.balanceOf(address(router)), AMOUNT_OUT, "exactly the requested output stays on the router");
        assertEq(token1.balanceOf(trader), delivered - AMOUNT_OUT, "the surplus still goes to the locker");
    }

    function test_swapExactOut_permit2Payment_pullsTheSentInputThroughPermit2() public {
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), AMOUNT_OUT);
        vm.startPrank(trader);
        token0.approve(address(router), 0);
        token0.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
        uint256 traderToken0Before = token0.balanceOf(trader);

        _execute(
            amountIn, AMOUNT_OUT, _path(address(token0), address(token1)), recipient, IUniPoolModule.PaymentType.Permit2
        );

        assertEq(traderToken0Before - token0.balanceOf(trader), amountIn, "the input is pulled through Permit2");
        assertEq(token1.balanceOf(recipient), AMOUNT_OUT, "the recipient receives exactly the requested output");
    }

    function test_swapExactOut_transferPayment_spendsTheRoutersOwnBalance() public {
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), AMOUNT_OUT);
        token0.mint(address(router), amountIn);
        uint256 traderToken0Before = token0.balanceOf(trader);

        _execute(
            amountIn,
            AMOUNT_OUT,
            _path(address(token0), address(token1)),
            recipient,
            IUniPoolModule.PaymentType.Transfer
        );

        assertEq(token0.balanceOf(address(router)), 0, "the router's own balance funds the swap");
        assertEq(token0.balanceOf(trader), traderToken0Before, "the locker is not charged");
        assertEq(token1.balanceOf(recipient), AMOUNT_OUT, "the recipient receives exactly the requested output");
    }

    function test_swapExactOut_twoInOneBatch_eachPaysItsOwnRequest() public {
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), MULTIHOP_AMOUNT_OUT);
        address[] memory path = _path(address(token0), address(token1));
        bytes memory commands = bytes.concat(SWAP_EXACT_OUT_COMMAND, SWAP_EXACT_OUT_COMMAND);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(amountIn, MULTIHOP_AMOUNT_OUT, path, recipient, _transferFrom());
        inputs[1] = abi.encode(amountIn * 2, MULTIHOP_AMOUNT_OUT, path, recipient, _transferFrom());

        vm.prank(trader);
        router.execute(commands, inputs);

        assertEq(token1.balanceOf(recipient), 2 * MULTIHOP_AMOUNT_OUT, "each command pays its own exact output");
        assertEq(token1.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_swapExactOut_theSecondCommandFloorStillBindsAfterTheFirstMovedThePrice() public {
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), MULTIHOP_AMOUNT_OUT);
        address[] memory path = _path(address(token0), address(token1));
        bytes memory commands = bytes.concat(SWAP_EXACT_OUT_COMMAND, SWAP_EXACT_OUT_COMMAND);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(amountIn, MULTIHOP_AMOUNT_OUT, path, recipient, _transferFrom());
        inputs[1] = abi.encode(amountIn, MULTIHOP_AMOUNT_OUT, path, recipient, _transferFrom());

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        vm.prank(trader);
        router.execute(commands, inputs);
    }

    function test_swapExactOut_thenExactInFromTheRoutersBalance_composesAndLeavesNothingBehind() public {
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), MULTIHOP_AMOUNT_OUT);
        bytes memory commands = bytes.concat(SWAP_EXACT_OUT_COMMAND, SWAP_EXACT_IN_COMMAND);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(
            amountIn,
            MULTIHOP_AMOUNT_OUT,
            _path(address(token0), address(token1)),
            ActionConstants.ADDRESS_THIS,
            _transferFrom()
        );
        inputs[1] = abi.encode(
            MULTIHOP_AMOUNT_OUT,
            uint128(0),
            _path(address(token1), address(tokenC)),
            recipient,
            IUniPoolModule.PaymentType.Transfer
        );

        vm.prank(trader);
        router.execute(commands, inputs);

        assertGt(tokenC.balanceOf(recipient), 0, "the exact-in hop spends the exact-out's output");
        assertEq(token1.balanceOf(address(router)), 0, "the exact output was consumed in full");
        assertEq(tokenC.balanceOf(address(router)), 0, "no output strands on the router");
    }

    function test_swapExactOut_attackerSweepAfterTheRefundGetsNothing() public {
        _placeToken1Wall(WALL);
        (uint128 amountIn,) = quoter.simulateAmountIn(address(pair), address(token0), AMOUNT_OUT);

        _execute(
            amountIn + amountIn / 50, AMOUNT_OUT, _path(address(token0), address(token1)), recipient, _transferFrom()
        );

        assertGt(token1.balanceOf(trader), 0, "the initiator got the refund");

        address attacker = address(0xBAD);
        bytes[] memory sweepInputs = new bytes[](2);
        sweepInputs[0] = abi.encode(address(token0), attacker, uint256(0), uint256(0));
        sweepInputs[1] = abi.encode(address(token1), attacker, uint256(0), uint256(0));
        bytes memory sweep = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

        vm.prank(attacker);
        router.execute(abi.encodePacked(sweep, sweep), sweepInputs);

        assertEq(token0.balanceOf(attacker), 0, "attacker swept no input token");
        assertEq(token1.balanceOf(attacker), 0, "attacker swept no output token");
    }

    function test_swapExactOut_zeroInputSurfacesThePairsOwnInvalidAmount() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        _execute(0, AMOUNT_OUT, _path(address(token0), address(token1)), recipient, _transferFrom());
    }

    function test_swapExactOut_rejectsAZeroOutputAZeroRecipientAndAShortPath() public {
        address[] memory path = _path(address(token0), address(token1));

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidAmount.selector);
        _execute(1e18, 0, path, recipient, _transferFrom());

        vm.expectRevert(IUniPoolModule.UniPoolModuleZeroAddress.selector);
        _execute(1e18, AMOUNT_OUT, path, address(0), _transferFrom());

        address[] memory single = new address[](1);
        single[0] = address(token0);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPath.selector);
        _execute(1e18, AMOUNT_OUT, single, recipient, _transferFrom());
    }

    function _execute(
        uint128 amountIn,
        uint128 amountOut,
        address[] memory path,
        address to,
        IUniPoolModule.PaymentType payment
    ) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(amountIn, amountOut, path, to, payment);
        vm.prank(trader);
        router.execute(SWAP_EXACT_OUT_COMMAND, inputs);
    }

    function _transferFrom() internal pure returns (IUniPoolModule.PaymentType payment_) {
        payment_ = IUniPoolModule.PaymentType.TransferFrom;
    }

    function _placeToken1Wall(uint128 wall) internal {
        int24 tick = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        ) + 1;
        token1.mint(maker, wall);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick, wall, false, address(0));
        vm.stopPrank();
    }
}
