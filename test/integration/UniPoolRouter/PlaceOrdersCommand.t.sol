// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { Action, Delegation, Order, OrderExit, OrderPlacement } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { MockFlashSource } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPair;

contract UniPoolRouterPlaceOrdersCommandTest is UniPoolRouterFixture {
    bytes internal constant PLACE_ORDERS = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_ORDERS)));
    bytes1 internal constant PLACE_ORDERS_TOLERANT =
        bytes1(uint8(Commands.UNIPOOL_PLACE_ORDERS)) | Commands.FLAG_ALLOW_REVERT;
    bytes1 internal constant PULL = bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM));
    bytes1 internal constant SWEEP = bytes1(uint8(Commands.SWEEP));
    bytes1 internal constant EXECUTE_FOR = bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR));

    uint128 internal constant JOIN0 = 2000e18;
    uint128 internal constant JOIN1 = 900e18;

    IUniPoolPair internal p;
    address internal user;
    uint256 internal userKey;
    address internal namedOwner = makeAddr("namedOwner");

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        p = IUniPoolPair(address(pair));
        (user, userKey) = makeAddrAndKey("user");
        token0.mint(user, 100_000_000e18);
        token1.mint(user, 100_000_000e18);
        vm.startPrank(user);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
    }

    function _order(bool isToken0, int24 tick, uint128 amount, bool isLent)
        internal
        pure
        returns (OrderPlacement memory p_)
    {
        p_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: isToken0,
            isLent: isLent,
            tick: tick,
            inputAmount: amount,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }

    function _deposit(bool isToken0, int24 tick, uint128 amount) internal pure returns (OrderPlacement memory p_) {
        p_ = _join(tick, isToken0 ? amount : 0, isToken0 ? 0 : amount);
    }

    function _join(int24 tick, uint128 amount0Max, uint128 amount1Max)
        internal
        pure
        returns (OrderPlacement memory p_)
    {
        p_ = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: amount0Max,
            amount1Max: amount1Max,
            minShares: 0
        });
    }

    function _range(bool withLent) internal view returns (OrderPlacement[] memory orders_) {
        int24 st = _spotTick();
        orders_ = new OrderPlacement[](withLent ? 5 : 4);
        orders_[0] = _deposit(true, st - 1, 20_000e18);
        orders_[1] = _order(true, st - 2, 15_000e18, false);
        orders_[2] = _deposit(false, st + 2, 8000e18);
        orders_[3] = _order(false, st + 3, 6000e18, false);
        if (withLent) orders_[4] = _order(false, st + 4, 5000e18 + 3, true);
    }

    function _withJoin(OrderPlacement[] memory orders) internal pure returns (OrderPlacement[] memory joined_) {
        joined_ = new OrderPlacement[](orders.length + 1);
        for (uint256 i; i < orders.length; ++i) {
            joined_[i] = orders[i];
        }
        joined_[orders.length] = _join(orders[0].tick, JOIN0, JOIN1);
    }

    function _totals(OrderPlacement[] memory orders) internal pure returns (uint256 total0_, uint256 total1_) {
        for (uint256 i; i < orders.length; ++i) {
            OrderPlacement memory e = orders[i];
            if (e.isLiquidity) {
                total0_ += e.amount0Max;
                total1_ += e.amount1Max;
            } else if (e.inputIsToken0) {
                total0_ += e.inputAmount;
            } else {
                total1_ += e.inputAmount;
            }
        }
    }

    function _input(OrderPlacement[] memory orders, address owner_, IUniPoolModule.PaymentType payment)
        internal
        view
        returns (bytes memory input_)
    {
        input_ = abi.encode(address(pair), orders, owner_, payment);
    }

    function _sweep(MockERC20 token) internal pure returns (bytes memory input_) {
        input_ = abi.encode(address(token), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
    }

    function _execute(bytes memory commands, bytes[] memory inputs) internal {
        vm.prank(user);
        LoanBook.routerExecute(router, commands, inputs);
    }

    function _one(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _ordersOf(address owner_) internal view returns (uint256 count_) {
        for (uint256 id = 1; id < p.getNextOrderId(); ++id) {
            if (p.getOrder(id).owner == owner_) ++count_;
        }
    }

    function _booked(address owner_, OrderPlacement[] memory orders) internal view returns (bytes32 h_) {
        for (uint256 id = 1; id < p.getNextOrderId(); ++id) {
            Order memory o = p.getOrder(id);
            if (o.owner == owner_) h_ = keccak256(abi.encode(h_, o, id));
        }
        for (uint256 i; i < orders.length; ++i) {
            int24 tick = orders[i].tick;
            h_ = keccak256(abi.encode(h_, p.getLiquidityPosition(owner_, tick), p.getFlipCell(tick)));
        }
    }

    function _assertRouterClean() internal view {
        assertEq(token0.balanceOf(address(router)), 0, "no token0 stays on the router");
        assertEq(token1.balanceOf(address(router)), 0, "no token1 stays on the router");
        assertEq(token0.allowance(address(router), address(pair)), 0, "no token0 allowance outlives the command");
        assertEq(token1.allowance(address(router), address(pair)), 0, "no token1 allowance outlives the command");
    }

    function _assertPairNotShortBothSides() internal view {
        _assertPairNotShort(p, IERC20(address(token0)), true, "pair token0");
        _assertPairNotShort(p, IERC20(address(token1)), false, "pair token1");
    }

    function _assertMatchesTheDirectDoor(IUniPoolModule.PaymentType payment, bool withLent) internal {
        OrderPlacement[] memory orders = _withJoin(_range(withLent));
        uint256 user0 = token0.balanceOf(user);
        uint256 user1 = token1.balanceOf(user);
        uint256 snapshot = vm.snapshotState();
        vm.prank(user);
        pair.placeOrdersTracked(orders, user);
        bytes32 direct = _booked(user, orders);
        uint256 spent0 = user0 - token0.balanceOf(user);
        uint256 spent1 = user1 - token1.balanceOf(user);
        vm.revertToState(snapshot);

        (uint256 total0, uint256 total1) = _totals(orders);
        assertLt(spent1, total1, "the join leaves a token1 maximum unused");
        bytes[] memory inputs;
        if (payment == IUniPoolModule.PaymentType.Transfer) {
            inputs = new bytes[](5);
            inputs[0] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(total0));
            inputs[1] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(total1));
            inputs[2] = _input(orders, ActionConstants.MSG_SENDER, payment);
            inputs[3] = _sweep(token0);
            inputs[4] = _sweep(token1);
            _execute(abi.encodePacked(PULL, PULL, PLACE_ORDERS, SWEEP, SWEEP), inputs);
        } else {
            inputs = new bytes[](3);
            inputs[0] = _input(orders, ActionConstants.MSG_SENDER, payment);
            inputs[1] = _sweep(token0);
            inputs[2] = _sweep(token1);
            _execute(abi.encodePacked(PLACE_ORDERS, SWEEP, SWEEP), inputs);
        }

        assertEq(_booked(user, orders), direct, "the locker holds exactly what the direct door books");
        assertEq(_ordersOf(address(router)), 0, "the router owns no order");
        for (uint256 i; i < orders.length; ++i) {
            assertEq(p.getLiquidityPosition(address(router), orders[i].tick).shares, 0, "the router holds no position");
        }
        assertEq(user0 - token0.balanceOf(user), spent0, "the locker nets what the direct door nets in token0");
        assertEq(user1 - token1.balanceOf(user), spent1, "the sweep hands the unused token1 maximum back");
        _assertRouterClean();
        _assertPairNotShortBothSides();
    }

    function test_placeOrders_transferFrom_booksWhatTheDirectDoorBooks() public {
        _assertMatchesTheDirectDoor(IUniPoolModule.PaymentType.TransferFrom, true);
    }

    function test_placeOrders_permit2_booksWhatTheDirectDoorBooks() public {
        _assertMatchesTheDirectDoor(IUniPoolModule.PaymentType.Permit2, true);
    }

    function test_placeOrders_transfer_spendsTheRoutersOwnBalance() public {
        _assertMatchesTheDirectDoor(IUniPoolModule.PaymentType.Transfer, false);
    }

    function test_placeOrders_withoutASweep_theUnusedMaximaStayOnTheRouter() public {
        OrderPlacement[] memory orders = _withJoin(_range(false));
        uint256 user1 = token1.balanceOf(user);
        uint256 snapshot = vm.snapshotState();
        vm.prank(user);
        pair.placeOrdersTracked(orders, user);
        uint256 spent1 = user1 - token1.balanceOf(user);
        vm.revertToState(snapshot);
        (, uint256 total1) = _totals(orders);
        assertLt(spent1, total1, "the join leaves a token1 maximum unused");

        bytes memory input = _input(orders, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        _execute(PLACE_ORDERS, _one(input));

        assertEq(user1 - token1.balanceOf(user), total1, "the locker funded every token1 maximum");
        assertEq(token1.balanceOf(address(router)), total1 - spent1, "the unused maximum is the batch's to sweep");
        assertEq(token0.allowance(address(router), address(pair)), 0, "no token0 allowance outlives the command");
        assertEq(token1.allowance(address(router), address(pair)), 0, "no token1 allowance outlives the command");
        _assertPairNotShortBothSides();
    }

    function test_placeOrders_aSideSummingPastUint128_booksWhatTheDirectDoorBooks() public {
        OrderPlacement[] memory orders = _withJoin(_range(false));
        orders[orders.length - 1].amount1Max = type(uint128).max;
        (, uint256 total1) = _totals(orders);
        assertGt(total1, type(uint128).max, "the token1 maxima sum past uint128");
        token1.mint(user, total1);
        uint256 user1 = token1.balanceOf(user);
        uint256 snapshot = vm.snapshotState();
        vm.prank(user);
        pair.placeOrdersTracked(orders, user);
        bytes32 direct = _booked(user, orders);
        uint256 spent1 = user1 - token1.balanceOf(user);
        vm.revertToState(snapshot);

        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _input(orders, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        inputs[1] = _sweep(token0);
        inputs[2] = _sweep(token1);
        _execute(abi.encodePacked(PLACE_ORDERS, SWEEP, SWEEP), inputs);

        assertEq(_booked(user, orders), direct, "the locker holds exactly what the direct door books");
        assertEq(user1 - token1.balanceOf(user), spent1, "the sweep hands the unused token1 maximum back");
        _assertRouterClean();
        _assertPairNotShortBothSides();
    }

    function test_placeOrders_oneSidedBatch_neverTouchesTheOtherToken() public {
        int24 st = _spotTick();
        OrderPlacement[] memory orders = new OrderPlacement[](2);
        orders[0] = _deposit(false, st + 2, 1000e18);
        orders[1] = _order(false, st + 3, 1000e18, false);
        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.transferFrom.selector), uint64(0));
        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.approve.selector), uint64(0));
        _execute(PLACE_ORDERS, _one(_input(orders, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.Permit2)));
        assertEq(_ordersOf(user), 1, "the ask rests");
        assertGt(p.getLiquidityPosition(user, st + 2).shares, 0, "the token1 position rests");
        _assertRouterClean();
    }

    function test_placeOrders_namedOwner_receivesTheOrdersAndPositionsWhileTheLockerPays() public {
        OrderPlacement[] memory orders = _range(false);
        (uint256 total0, uint256 total1) = _totals(orders);
        uint256 user0 = token0.balanceOf(user);
        uint256 user1 = token1.balanceOf(user);
        _execute(PLACE_ORDERS, _one(_input(orders, namedOwner, IUniPoolModule.PaymentType.TransferFrom)));
        assertEq(_ordersOf(namedOwner), 2, "the named owner holds every order");
        assertGt(p.getLiquidityPosition(namedOwner, orders[0].tick).shares, 0, "the named owner holds the bid cell");
        assertGt(p.getLiquidityPosition(namedOwner, orders[2].tick).shares, 0, "the named owner holds the ask cell");
        assertEq(_ordersOf(user), 0, "the payer holds no order");
        for (uint256 i; i < orders.length; ++i) {
            assertEq(p.getLiquidityPosition(user, orders[i].tick).shares, 0, "the payer holds no position");
        }
        assertEq(user0 - token0.balanceOf(user), total0, "the locker paid in token0");
        assertEq(user1 - token1.balanceOf(user), total1, "the locker paid in token1");
        _assertRouterClean();
    }

    function test_placeOrders_ownerResolvingToTheRouterOrZero_revertsInvalidOwner() public {
        OrderPlacement[] memory orders = _range(false);
        address[3] memory owners = [ActionConstants.ADDRESS_THIS, address(router), address(0)];
        for (uint256 i; i < owners.length; ++i) {
            bytes[] memory inputs = _one(_input(orders, owners[i], IUniPoolModule.PaymentType.TransferFrom));
            vm.expectRevert(IUniPoolRouter.RouterInvalidOwner.selector);
            _execute(PLACE_ORDERS, inputs);
        }
    }

    function test_placeOrders_unknownPair_isRefusedBeforeAnyTransfer() public {
        address fake = address(new MockFlashSource(IERC20(address(token0)), IERC20(address(token1)), 0));
        bytes memory input =
            abi.encode(fake, _range(false), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        uint256 user0 = token0.balanceOf(user);
        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.transferFrom.selector), uint64(0));
        vm.expectCall(address(token1), abi.encodeWithSelector(IERC20.transferFrom.selector), uint64(0));
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        _execute(PLACE_ORDERS, _one(input));
        assertEq(token0.balanceOf(user), user0, "nothing left the locker");
    }

    function test_placeOrders_paymentNone_reverts() public {
        OrderPlacement[] memory orders = _range(false);
        bytes[] memory inputs = _one(_input(orders, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.None));
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPaymentType.selector);
        _execute(PLACE_ORDERS, inputs);
    }

    function _rawInput(bool isLiquidity, int24 tick, uint256 amount) internal view returns (bytes memory input_) {
        uint256 offer = isLiquidity ? 0 : amount;
        uint256 amount0Max = isLiquidity ? amount : 0;
        input_ = abi.encodePacked(
            abi.encode(
                address(pair), uint256(0x80), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
            ),
            abi.encode(uint256(1)),
            abi.encode(isLiquidity, true, false, tick, offer, amount0Max, uint256(0), uint256(0))
        );
    }

    function test_placeOrders_contractBalanceAmount_failsTheDecode() public {
        int24 tick = _spotTick() - 1;
        uint256 user0 = token0.balanceOf(user);
        bool[2] memory isLiquidity = [false, true];
        for (uint256 i; i < isLiquidity.length; ++i) {
            bytes[] memory refused = _one(_rawInput(isLiquidity[i], tick, ActionConstants.CONTRACT_BALANCE));
            vm.expectRevert(bytes(""));
            _execute(PLACE_ORDERS, refused);
            assertEq(token0.balanceOf(user), user0, "nothing moved");
        }
        _execute(PLACE_ORDERS, _one(_rawInput(false, tick, 1000e18)));
        _execute(PLACE_ORDERS, _one(_rawInput(true, tick, 1000e18)));
        assertEq(_ordersOf(user), 1, "the same order encoding with a uint128 amount lands");
        assertGt(p.getLiquidityPosition(user, tick).shares, 0, "the same deposit encoding with a uint128 max lands");
    }

    function test_placeOrders_crossedDepositUnderTheAllowRevertFlag_rollsBackItsPulls() public {
        OrderPlacement[] memory orders = _range(false);
        orders[2].tick = _spotTick() - 5;
        uint256 user0 = token0.balanceOf(user);
        uint256 user1 = token1.balanceOf(user);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _input(orders, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        inputs[1] = _input(_range(false), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        _execute(abi.encodePacked(PLACE_ORDERS_TOLERANT, PLACE_ORDERS), inputs);

        (uint256 total0, uint256 total1) = _totals(_range(false));
        assertEq(user0 - token0.balanceOf(user), total0, "only the valid batch was paid in token0");
        assertEq(user1 - token1.balanceOf(user), total1, "only the valid batch was paid in token1");
        assertEq(_ordersOf(user), 2, "the refused batch booked no order, the next one landed whole");
        assertEq(p.getLiquidityPosition(user, orders[2].tick).shares, 0, "the refused batch opened no position");
        _assertRouterClean();
    }

    function _closeExit(int24 tick) internal pure returns (OrderExit memory e_) {
        e_ = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY),
            orderId: 0,
            amount: 1e18,
            requireCash: false,
            tick: tick
        });
    }

    function _cancelExit(uint256 id) internal pure returns (OrderExit memory e_) {
        e_ = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), orderId: id, amount: 0, requireCash: true, tick: 0
        });
    }

    function _signedExitsToTheRouter(OrderExit[] memory exits)
        internal
        view
        returns (Delegation memory d_, bytes memory sig_)
    {
        d_ = Delegation({
            actions: new Action[](1),
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
        d_.actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS), data: abi.encode(exits, address(router)) });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, p.hashDelegation(user, d_));
        sig_ = abi.encodePacked(r, s, v);
    }

    function test_placeOrders_reRange_exitThroughExecuteForThenDepositTheProceeds() public {
        OrderPlacement[] memory first = _range(false);
        uint256 firstId = p.getNextOrderId();
        _execute(PLACE_ORDERS, _one(_input(first, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.Permit2)));
        _swapOnPair(10_000e18, true, trader);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 1 hours);

        OrderExit[] memory exits = new OrderExit[](4);
        exits[0] = _cancelExit(firstId + 1);
        exits[1] = _cancelExit(firstId);
        exits[2] = _closeExit(first[0].tick);
        exits[3] = _closeExit(first[2].tick);
        (Delegation memory d, bytes memory sig) = _signedExitsToTheRouter(exits);

        int24 st = _spotTick();
        OrderPlacement[] memory next = new OrderPlacement[](2);
        next[0] = _deposit(true, st - 3, 1000e18);
        next[1] = _deposit(false, st + 8, 500e18);
        bytes[] memory inputs = new bytes[](4);
        inputs[0] = abi.encode(address(pair), d, sig, LoanBook.batchesFor(address(pair), d));
        inputs[1] = _input(next, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.Transfer);
        inputs[2] = _sweep(token0);
        inputs[3] = _sweep(token1);
        _execute(abi.encodePacked(EXECUTE_FOR, PLACE_ORDERS, SWEEP, SWEEP), inputs);

        assertEq(_ordersOf(user), 0, "the old orders left whole");
        assertEq(p.getLiquidityPosition(user, first[0].tick).shares, 0, "the old bid cell was closed whole");
        assertEq(p.getLiquidityPosition(user, first[2].tick).shares, 0, "the old ask cell was closed whole");
        for (uint256 i; i < next.length; ++i) {
            uint256 shares = p.getLiquidityPosition(user, next[i].tick).shares;
            assertGt(shares, 0, "the new range is the user's");
            assertEq(shares, p.getFlipCell(next[i].tick).totalShares, "the user holds the whole new cell");
        }
        _assertRouterClean();
        _assertPairNotShortBothSides();
    }
}
