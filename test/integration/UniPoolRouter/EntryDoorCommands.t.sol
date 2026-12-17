// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { stdError } from "forge-std/Test.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { FillTickParams, Order } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { MockFlashSource } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPair;

contract UniPoolRouterEntryDoorCommandsTest is UniPoolRouterFixture {
    bytes internal constant LEND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_LEND)));
    bytes internal constant PLACE_ORDER = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_ORDER)));
    bytes internal constant PLACE_LIQUIDITY = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_LIQUIDITY)));
    bytes internal constant FILL_TICK = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FILL_TICK)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint128 internal constant AMOUNT = 10_000e18;
    uint128 internal constant WALL = 50_000e18;
    uint128 internal constant FILL_IN = 1000e18;
    uint128 internal constant SMALL_WALL = 1000e18;
    uint128 internal constant OVERSIZED_FILL_IN = 10_000e18;

    IUniPoolPair internal p;
    address internal user = makeAddr("user");
    address internal maker = makeAddr("maker");
    address internal recipient = makeAddr("recipient");
    address internal filler = makeAddr("filler");

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        p = IUniPoolPair(address(pair));

        _fund(user);
        _fund(maker);
    }

    function test_lend_transfer_creditsTheLockerWithTheDirectDoorsPosition() public {
        _lendAndAssert(IUniPoolModule.PaymentType.Transfer, AMOUNT);
    }

    function test_lend_transferFrom_creditsTheLockerWithTheDirectDoorsPosition() public {
        _lendAndAssert(IUniPoolModule.PaymentType.TransferFrom, AMOUNT);
    }

    function test_lend_permit2_creditsTheLockerWithTheDirectDoorsPosition() public {
        _lendAndAssert(IUniPoolModule.PaymentType.Permit2, AMOUNT);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_lend_anyAmountMatchesTheDirectDoor(uint128 assets, uint8 mode) public {
        assets = uint128(bound(assets, 1, 1_000_000e18));
        _lendAndAssert(IUniPoolModule.PaymentType(bound(mode, 1, 3)), assets);
    }

    function test_lend_namedThirdParty_isCreditedWhileTheLockerPays() public {
        uint256 userBefore = token0.balanceOf(user);

        _execute(LEND, abi.encode(address(pair), true, AMOUNT, recipient, IUniPoolModule.PaymentType.TransferFrom));

        (, uint128 recipientShares,) = p.getSupplyPosition(recipient, true);
        (, uint128 userShares,) = p.getSupplyPosition(user, true);
        assertGt(recipientShares, 0, "the named owner holds the position");
        assertEq(userShares, 0, "the payer holds nothing");
        assertEq(userBefore - token0.balanceOf(user), AMOUNT, "the locker paid");
    }

    function test_lend_ownerResolvingToTheRouterOrZero_revertsInvalidOwner() public {
        address[3] memory owners = [ActionConstants.ADDRESS_THIS, address(router), address(0)];
        for (uint256 i; i < owners.length; ++i) {
            vm.expectRevert(IUniPoolRouter.RouterInvalidOwner.selector);
            _execute(LEND, abi.encode(address(pair), true, AMOUNT, owners[i], IUniPoolModule.PaymentType.TransferFrom));
        }
    }

    function test_lend_zeroAssets_surfacesThePairsInvalidAmount() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        _execute(
            LEND,
            abi.encode(
                address(pair), true, uint128(0), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
            )
        );
    }

    function test_lend_aboveTheBudget_surfacesLendBudgetExhausted() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        _execute(
            LEND,
            abi.encode(
                address(pair),
                true,
                uint128(5_000_000e18),
                ActionConstants.MSG_SENDER,
                IUniPoolModule.PaymentType.TransferFrom
            )
        );
    }

    function test_lend_transferWithoutARouterBalance_reverts() public {
        vm.expectRevert(stdError.arithmeticError);
        _execute(
            LEND,
            abi.encode(address(pair), true, AMOUNT, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.Transfer)
        );
    }

    function test_placeOrder_transfer_restsTheLockersOrder() public {
        _placeOrderAndAssert(IUniPoolModule.PaymentType.Transfer, false);
    }

    function test_placeOrder_transferFrom_restsTheLockersOrder() public {
        _placeOrderAndAssert(IUniPoolModule.PaymentType.TransferFrom, false);
    }

    function test_placeOrder_permit2_restsTheLockersOrder() public {
        _placeOrderAndAssert(IUniPoolModule.PaymentType.Permit2, false);
    }

    function test_placeOrder_lent_restsALentOrderForTheLocker() public {
        _placeOrderAndAssert(IUniPoolModule.PaymentType.TransferFrom, true);
    }

    function test_placeOrder_ownerResolvingToTheRouterOrZero_revertsInvalidOwner() public {
        int24 tick = _spotTick() + 10;
        address[3] memory owners = [ActionConstants.ADDRESS_THIS, address(router), address(0)];
        for (uint256 i; i < owners.length; ++i) {
            vm.expectRevert(IUniPoolRouter.RouterInvalidOwner.selector);
            _execute(PLACE_ORDER, _orderInput(tick, AMOUNT, false, owners[i], IUniPoolModule.PaymentType.TransferFrom));
        }
    }

    function test_placeOrder_crossingTick_surfacesOrderWouldCross() public {
        int24 tick = _spotTick() - 10;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        _execute(
            PLACE_ORDER,
            _orderInput(tick, AMOUNT, false, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom)
        );
    }

    function test_placeOrder_belowTheMinimum_surfacesOrderBelowMinimum() public {
        (, uint128 minToken1) = p.getMinTokenAmounts();
        int24 tick = _spotTick() + 10;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        _execute(
            PLACE_ORDER,
            _orderInput(tick, minToken1 - 1, false, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom)
        );
    }

    function test_placeLiquidity_transfer_creditsTheLockersPosition() public {
        _placeLiquidityAndAssert(IUniPoolModule.PaymentType.Transfer);
    }

    function test_placeLiquidity_transferFrom_creditsTheLockersPosition() public {
        _placeLiquidityAndAssert(IUniPoolModule.PaymentType.TransferFrom);
    }

    function test_placeLiquidity_permit2_creditsTheLockersPosition() public {
        _placeLiquidityAndAssert(IUniPoolModule.PaymentType.Permit2);
    }

    function test_placeLiquidity_ownerResolvingToTheRouterOrZero_revertsInvalidOwner() public {
        int24 tick = _spotTick() + 10;
        address[3] memory owners = [ActionConstants.ADDRESS_THIS, address(router), address(0)];
        for (uint256 i; i < owners.length; ++i) {
            vm.expectRevert(IUniPoolRouter.RouterInvalidOwner.selector);
            _execute(
                PLACE_LIQUIDITY, _liquidityInput(tick, 0, AMOUNT, owners[i], IUniPoolModule.PaymentType.TransferFrom)
            );
        }
    }

    function test_placeLiquidity_paused_surfacesPaused() public {
        vm.prank(address(factory));
        p.setPaused(Constants.PAUSE_PLACE_LIQUIDITY, true);
        int24 tick = _spotTick() + 10;
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_PLACE_LIQUIDITY)
        );
        _execute(
            PLACE_LIQUIDITY,
            _liquidityInput(tick, 0, AMOUNT, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom)
        );
    }

    function test_placeLiquidity_crossingTick_surfacesOrderWouldCross() public {
        int24 tick = _spotTick() - 10;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        _execute(
            PLACE_LIQUIDITY,
            _liquidityInput(tick, 0, AMOUNT, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom)
        );
    }

    function test_placeLiquidity_twoSidedJoin_leavesTheUnusedMaximumToTheSweep() public {
        int24 tick = _spotTick() + 1;
        vm.prank(maker);
        pair.placeLiquidity(tick, 0, WALL, 0, maker);
        token0.mint(filler, FILL_IN);
        vm.startPrank(filler);
        token0.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: false, tick: tick, amountIn: FILL_IN, amountOut: 0, to: filler }));
        vm.stopPrank();
        (uint256 shares, uint256 pull0, uint256 pull1) = p.previewLiquidityDeposit(tick, AMOUNT, AMOUNT);
        assertGt(pull0, 0, "the cell takes token0");
        assertGt(pull1, 0, "the cell takes token1");
        uint256 user0Before = token0.balanceOf(user);
        uint256 user1Before = token1.balanceOf(user);

        bytes[] memory inputs = new bytes[](3);
        inputs[0] =
            _liquidityInput(tick, AMOUNT, AMOUNT, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        inputs[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        inputs[2] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        vm.prank(user);
        OrderBook.routerExecute(router, abi.encodePacked(PLACE_LIQUIDITY, SWEEP, SWEEP), inputs);

        assertEq(p.getLiquidityPosition(user, tick).shares, shares, "the locker's position holds the preview's shares");
        assertEq(user0Before - token0.balanceOf(user), pull0, "the locker nets exactly the token0 pulled");
        assertEq(user1Before - token1.balanceOf(user), pull1, "the locker nets exactly the token1 pulled");
        _assertRouterClean(token0);
        _assertRouterClean(token1);
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_fillTick_transfer_paysTheLockerTheQuotedFill() public {
        _fillAndAssert(IUniPoolModule.PaymentType.Transfer);
    }

    function test_fillTick_transferFrom_paysTheLockerTheQuotedFill() public {
        _fillAndAssert(IUniPoolModule.PaymentType.TransferFrom);
    }

    function test_fillTick_permit2_paysTheLockerTheQuotedFill() public {
        _fillAndAssert(IUniPoolModule.PaymentType.Permit2);
    }

    function test_fillTick_amountInAboveTheWall_theSweepReturnsTheUnusedInput() public {
        int24 tick = _placeToken1Wall(SMALL_WALL);
        (uint128 quotedOut, uint128 quotedUsed) = p.quoteFillTick(false, tick, OVERSIZED_FILL_IN);
        assertLt(quotedUsed, OVERSIZED_FILL_IN, "the wall cannot absorb the whole offer");
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 userToken1Before = token1.balanceOf(user);
        uint256 pairToken0Before = token0.balanceOf(address(pair));

        bytes[] memory inputs = new bytes[](2);
        inputs[0] =
            _fillInput(tick, OVERSIZED_FILL_IN, 0, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        inputs[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        vm.prank(user);
        OrderBook.routerExecute(router, abi.encodePacked(FILL_TICK, SWEEP), inputs);

        assertEq(userToken0Before - token0.balanceOf(user), quotedUsed, "the locker nets exactly the used input");
        assertEq(token1.balanceOf(user) - userToken1Before, quotedOut, "the locker receives the quoted output");
        assertEq(token0.balanceOf(address(pair)) - pairToken0Before, quotedUsed, "the pair pulled the used input");
        _assertRouterClean(token0);
        _assertRouterClean(token1);
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_fillTick_amountInAboveTheWall_withoutASweepTheUnusedInputStaysOnTheRouter() public {
        int24 tick = _placeToken1Wall(SMALL_WALL);
        (, uint128 quotedUsed) = p.quoteFillTick(false, tick, OVERSIZED_FILL_IN);

        _execute(
            FILL_TICK,
            _fillInput(tick, OVERSIZED_FILL_IN, 0, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom)
        );

        assertEq(
            token0.balanceOf(address(router)),
            OVERSIZED_FILL_IN - quotedUsed,
            "the unused input is the batch's to sweep"
        );
        assertEq(token0.allowance(address(router), address(pair)), 0, "no allowance outlives the command");
    }

    function test_fillTick_addressThisRecipient_keepsTheOutputForTheNextCommand() public {
        int24 tick = _placeToken1Wall(WALL);
        (uint128 quotedOut,) = p.quoteFillTick(false, tick, FILL_IN);
        uint256 recipientBefore = token1.balanceOf(recipient);

        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _fillInput(tick, FILL_IN, 0, ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.TransferFrom);
        inputs[1] = abi.encode(address(token1), recipient, uint256(quotedOut), uint256(0));
        vm.prank(user);
        OrderBook.routerExecute(router, abi.encodePacked(FILL_TICK, SWEEP), inputs);

        assertEq(token1.balanceOf(recipient) - recipientBefore, quotedOut, "the next command spends the fill's output");
        _assertRouterClean(token0);
        _assertRouterClean(token1);
    }

    function test_fillTick_floorAboveTheQuote_surfacesInsufficientOutput() public {
        int24 tick = _placeToken1Wall(WALL);
        (uint128 quotedOut,) = p.quoteFillTick(false, tick, FILL_IN);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _execute(
            FILL_TICK,
            _fillInput(
                tick, FILL_IN, quotedOut + 1, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
            )
        );
    }

    function test_fillTick_emptyTick_surfacesInsufficientOutput() public {
        int24 tick = _spotTick() + 10;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        _execute(
            FILL_TICK, _fillInput(tick, FILL_IN, 0, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom)
        );
    }

    function test_fillTick_zeroRecipient_surfacesInvalidTo() public {
        int24 tick = _placeToken1Wall(WALL);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTo.selector);
        _execute(FILL_TICK, _fillInput(tick, FILL_IN, 0, address(0), IUniPoolModule.PaymentType.TransferFrom));
    }

    function test_lend_nonFactoryPair_revertsBeforeAnyTransfer() public {
        address fake = _fakePair();
        _assertRefusedBeforeAnyTransfer(
            fake,
            LEND,
            abi.encode(fake, false, AMOUNT, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom)
        );
    }

    function test_placeOrder_nonFactoryPair_revertsBeforeAnyTransfer() public {
        address fake = _fakePair();
        _assertRefusedBeforeAnyTransfer(
            fake,
            PLACE_ORDER,
            abi.encode(
                fake,
                false,
                _spotTick() + 10,
                AMOUNT,
                false,
                ActionConstants.MSG_SENDER,
                IUniPoolModule.PaymentType.TransferFrom
            )
        );
    }

    function test_placeLiquidity_nonFactoryPair_revertsBeforeAnyTransfer() public {
        address fake = _fakePair();
        _assertRefusedBeforeAnyTransfer(
            fake,
            PLACE_LIQUIDITY,
            abi.encode(
                fake,
                _spotTick() + 10,
                uint256(0),
                uint256(AMOUNT),
                uint128(0),
                ActionConstants.MSG_SENDER,
                IUniPoolModule.PaymentType.TransferFrom
            )
        );
    }

    function test_fillTick_nonFactoryPair_revertsBeforeAnyTransfer() public {
        address fake = _fakePair();
        _assertRefusedBeforeAnyTransfer(
            fake,
            FILL_TICK,
            abi.encode(
                fake,
                FillTickParams({
                    isToken0Out: true,
                    tick: _spotTick() + 10,
                    amountIn: AMOUNT,
                    amountOut: 0,
                    to: ActionConstants.MSG_SENDER
                }),
                IUniPoolModule.PaymentType.TransferFrom
            )
        );
    }

    function test_entryDoors_paymentNone_revertsInvalidPaymentType() public {
        int24 tick = _placeToken1Wall(WALL);
        bytes[4] memory commands = [LEND, PLACE_ORDER, PLACE_LIQUIDITY, FILL_TICK];
        bytes[4] memory doorInputs = [
            abi.encode(address(pair), true, AMOUNT, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.None),
            _orderInput(tick + 1, AMOUNT, false, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.None),
            _liquidityInput(tick + 1, 0, AMOUNT, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.None),
            _fillInput(tick, FILL_IN, 0, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.None)
        ];
        for (uint256 i; i < commands.length; ++i) {
            vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
            _execute(commands[i], doorInputs[i]);
        }
    }

    function _lendAndAssert(IUniPoolModule.PaymentType payment, uint128 assets) internal {
        uint256 snapshot = vm.snapshotState();
        vm.prank(user);
        (uint128 directShares, uint128 directAmount) = pair.lendAssets(true, assets, user);
        vm.revertToState(snapshot);
        uint256 userBefore = token0.balanceOf(user);
        uint256 pairBefore = token0.balanceOf(address(pair));

        _execute(
            LEND, abi.encode(address(pair), true, assets, ActionConstants.MSG_SENDER, payment), token0, assets, payment
        );

        (uint128 raw, uint128 shares,) = p.getSupplyPosition(user, true);
        (, uint128 routerShares,) = p.getSupplyPosition(address(router), true);
        assertEq(shares, directShares, "the locker holds the direct door's shares");
        assertEq(raw, directAmount, "the locker holds the direct door's principal");
        assertEq(routerShares, 0, "the router owns no position");
        assertEq(userBefore - token0.balanceOf(user), assets, "the locker paid the whole input");
        assertEq(token0.balanceOf(address(pair)) - pairBefore, assets, "the pair holds the input");
        _assertRouterClean(token0);
        _assertPairNotShort(p, token0, true, "pair token0");
    }

    function _placeOrderAndAssert(IUniPoolModule.PaymentType payment, bool isLent) internal {
        int24 tick = _spotTick() + 10;
        uint256 snapshot = vm.snapshotState();
        vm.prank(user);
        (, uint128 directRested) = pair.placeOrderTracked(false, tick, AMOUNT, isLent, user);
        vm.revertToState(snapshot);
        uint256 userBefore = token1.balanceOf(user);
        uint256 pairBefore = token1.balanceOf(address(pair));

        _execute(
            PLACE_ORDER, _orderInput(tick, AMOUNT, isLent, ActionConstants.MSG_SENDER, payment), token1, AMOUNT, payment
        );

        Order memory order = p.getOrder(p.getNextOrderId() - 1);
        assertEq(order.owner, user, "the order's owner is the locker");
        assertEq(order.tick, tick, "the order rests at the requested tick");
        assertFalse(order.inputIsToken0, "the order sells token1");
        assertEq(order.isLent, isLent, "the lend flag passes through");
        assertEq(order.inputAmount, directRested, "the order rests what the direct door rests");
        assertEq(userBefore - token1.balanceOf(user), AMOUNT, "the locker paid the whole input");
        assertEq(token1.balanceOf(address(pair)) - pairBefore, AMOUNT, "the pair holds the input");
        _assertRouterClean(token1);
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function _placeLiquidityAndAssert(IUniPoolModule.PaymentType payment) internal {
        int24 tick = _spotTick() + 10;
        uint256 userBefore = token1.balanceOf(user);
        uint256 pairBefore = token1.balanceOf(address(pair));

        _execute(
            PLACE_LIQUIDITY,
            _liquidityInput(tick, 0, AMOUNT, ActionConstants.MSG_SENDER, payment),
            token1,
            AMOUNT,
            payment
        );

        assertEq(p.getLiquidityPosition(user, tick).shares, AMOUNT, "the locker's position holds the whole deposit");
        assertEq(p.getLiquidityPosition(address(router), tick).shares, 0, "the router holds no position");
        assertEq(userBefore - token1.balanceOf(user), AMOUNT, "the locker paid the whole input");
        assertEq(token1.balanceOf(address(pair)) - pairBefore, AMOUNT, "the pair holds the input");
        _assertRouterClean(token1);
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function _fillAndAssert(IUniPoolModule.PaymentType payment) internal {
        int24 tick = _placeToken1Wall(WALL);
        (uint128 quotedOut, uint128 quotedUsed) = p.quoteFillTick(false, tick, FILL_IN);
        assertEq(quotedUsed, FILL_IN, "the wall absorbs the whole offer");
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 userToken1Before = token1.balanceOf(user);
        uint256 pairToken0Before = token0.balanceOf(address(pair));

        _execute(
            FILL_TICK,
            _fillInput(tick, FILL_IN, quotedOut, ActionConstants.MSG_SENDER, payment),
            token0,
            FILL_IN,
            payment
        );

        assertEq(token1.balanceOf(user) - userToken1Before, quotedOut, "the locker receives the quoted output");
        assertEq(userToken0Before - token0.balanceOf(user), quotedUsed, "the locker pays the quoted input");
        assertEq(token0.balanceOf(address(pair)) - pairToken0Before, quotedUsed, "the pair holds the input");
        _assertRouterClean(token0);
        _assertRouterClean(token1);
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function _execute(bytes memory command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        vm.prank(user);
        OrderBook.routerExecute(router, command, inputs);
    }

    function _execute(
        bytes memory command,
        bytes memory input,
        MockERC20 token,
        uint256 amount,
        IUniPoolModule.PaymentType payment
    ) internal {
        if (payment != IUniPoolModule.PaymentType.Transfer) {
            _execute(command, input);
            return;
        }
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(address(token), ActionConstants.ADDRESS_THIS, uint160(amount));
        inputs[1] = input;
        vm.prank(user);
        OrderBook.routerExecute(router, abi.encodePacked(PULL, command), inputs);
    }

    function _orderInput(int24 tick, uint128 amount, bool isLent, address owner, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(address(pair), false, tick, amount, isLent, owner, payment);
    }

    function _liquidityInput(
        int24 tick,
        uint128 amount0,
        uint128 amount1,
        address owner,
        IUniPoolModule.PaymentType payment
    ) internal view returns (bytes memory input_) {
        input_ = abi.encode(address(pair), tick, uint256(amount0), uint256(amount1), uint128(0), owner, payment);
    }

    function _fillInput(int24 tick, uint128 amountIn, uint128 amountOut, address to, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(
            address(pair),
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: amountOut, to: to }),
            payment
        );
    }

    function _placeToken1Wall(uint128 wall) internal returns (int24 tick_) {
        tick_ = _spotTick() + 10;
        vm.prank(maker);
        pair.placeOrderTracked(false, tick_, wall, false, maker);
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
    }

    function _fakePair() internal returns (address fake_) {
        fake_ = address(new MockFlashSource(IERC20(address(token0)), IERC20(address(token1)), 0));
    }

    function _assertRefusedBeforeAnyTransfer(address fake, bytes memory command, bytes memory input) internal {
        uint256 userBefore = token1.balanceOf(user);
        vm.expectCall(fake, abi.encodeWithSelector(MockFlashSource.getTokens.selector), 0);
        vm.expectCall(address(token1), abi.encodeWithSelector(IERC20.transferFrom.selector), 0);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        _execute(command, input);
        assertEq(token1.balanceOf(user), userBefore, "nothing left the locker");
    }

    function _assertRouterClean(MockERC20 token) internal view {
        assertEq(token.balanceOf(address(router)), 0, "the router ends empty");
        assertEq(token.allowance(address(router), address(pair)), 0, "no allowance outlives the command");
    }

    function _fund(address account) internal {
        token0.mint(account, 10_000_000e18);
        token1.mint(account, 10_000_000e18);
        vm.startPrank(account);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }
}
