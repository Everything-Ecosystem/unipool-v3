// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { Action, Delegation, Order } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolRouterEntryDoorRecipesTest is UniPoolRouterFixture {
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_OUT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant LEND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_LEND)));
    bytes internal constant PLACE_ORDER = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_ORDER)));
    bytes internal constant PLACE_LIQUIDITY = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_LIQUIDITY)));

    uint128 internal constant SUPPLY = 25_000e18;
    uint128 internal constant FLASHED = 10_000e18;
    uint128 internal constant LIQUIDITY_IN = 4000e18;

    IUniPoolPair internal p;
    IUniPoolPair internal pairAC;

    address internal user;
    uint256 internal userKey;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        p = IUniPoolPair(address(pair));
        (user, userKey) = makeAddrAndKey("user");

        token0.mint(owner, 2_000_000e18);
        tokenC.mint(owner, 1_000_000e18);
        (pairAC,) = createOpenPair(factory, address(token0), address(tokenC), 10_000, 2_000_000e18, 1_000_000e18, lp);

        token0.mint(user, 1_000_000e18);
        token1.mint(user, 1_000_000e18);
        vm.startPrank(user);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        token0.approve(address(router), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_flash_supplyMigrationLendsTheDestinationThenUnlendsTheOriginOnASignedDelegation() public {
        vm.prank(user);
        pair.lendAssets(true, SUPPLY, user);
        bool token0IsToken0OnAC = _isToken0Of(pairAC, address(token0));
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 pairToken0Before = token0.balanceOf(address(pair));
        uint256 pairACToken0Before = token0.balanceOf(address(pairAC));

        Delegation memory delegation = _unlendDelegation(SUPPLY, address(router));
        bytes[] memory sub = new bytes[](2);
        sub[0] = abi.encode(
            address(pairAC), token0IsToken0OnAC, SUPPLY, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.Transfer
        );
        sub[1] =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));

        bytes[] memory outer = new bytes[](2);
        outer[0] =
            abi.encode(address(pairAC), address(token0), uint256(SUPPLY), abi.encodePacked(LEND, EXECUTE_FOR), sub);
        outer[1] = _sweepInput(address(token0));

        vm.prank(user);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP), outer);

        (uint128 originRaw, uint128 originShares,) = p.getSupplyPosition(user, true);
        (uint128 destinationRaw, uint128 destinationShares,) = pairAC.getSupplyPosition(user, token0IsToken0OnAC);
        (, uint128 routerShares,) = pairAC.getSupplyPosition(address(router), token0IsToken0OnAC);
        assertEq(originShares, 0, "the origin position is closed");
        assertEq(originRaw, 0, "no principal strands on the origin");
        assertEq(destinationShares, SUPPLY, "the destination position carries the whole supply");
        assertEq(destinationRaw, SUPPLY, "the destination books the whole principal");
        assertEq(routerShares, 0, "the router owns no position");
        assertEq(token0.balanceOf(user), userToken0Before, "the migration moves no wallet funds");
        assertEq(pairToken0Before - token0.balanceOf(address(pair)), SUPPLY, "the origin paid the supply out");
        assertEq(token0.balanceOf(address(pairAC)) - pairACToken0Before, SUPPLY, "the destination holds the supply");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(pairAC, token0, token0IsToken0OnAC, "pairAC token0");
    }

    function test_flash_orderFundedByASwapIsRepaidFromTheLockersPulledFunds() public {
        (uint128 orderInput,,,) = quoter.quoteAmountOut(address(pair), address(token0), FLASHED);
        int24 tick = _spotTickAfterBuyingToken1(FLASHED) + 5;
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 userToken1Before = token1.balanceOf(user);

        vm.prank(user);
        LoanBook.routerExecute(
            router, abi.encodePacked(FLASH, SWEEP, SWEEP), _orderFundedBySwapInputs(orderInput, tick)
        );

        _assertLockersOrder(orderInput, tick);
        assertEq(userToken0Before - token0.balanceOf(user), FLASHED, "the locker's pull repaid the flash");
        assertGe(token1.balanceOf(user), userToken1Before, "any swap surplus returns to the locker");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
        _assertPairNotShort(pairAC, token0, _isToken0Of(pairAC, address(token0)), "pairAC token0");
    }

    function test_flash_liquidityDepositAfterAnExactOutputSwapLeavesNothingToSweep() public {
        (uint128 swapIn,) = quoter.simulateAmountIn(address(pair), address(token0), LIQUIDITY_IN);
        uint128 flashed = swapIn + swapIn / 100;
        int24 tick = _spotTickAfterBuyingToken1(flashed) + 5;
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 userToken1Before = token1.balanceOf(user);

        bytes[] memory sub = new bytes[](3);
        sub[0] = abi.encode(
            flashed,
            LIQUIDITY_IN,
            _path(address(token0), address(token1)),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
        sub[1] = abi.encode(
            address(pair),
            tick,
            uint256(0),
            uint256(LIQUIDITY_IN),
            uint128(0),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.Transfer
        );
        sub[2] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(flashed));

        bytes[] memory outer = new bytes[](1);
        outer[0] = abi.encode(
            address(pairAC), address(token0), uint256(flashed), abi.encodePacked(SWAP_OUT, PLACE_LIQUIDITY, PULL), sub
        );

        vm.prank(user);
        LoanBook.routerExecute(router, FLASH, outer);

        assertEq(
            p.getLiquidityPosition(user, tick).shares, LIQUIDITY_IN, "the locker's position holds the swap's output"
        );
        assertEq(userToken0Before - token0.balanceOf(user), flashed, "the locker's pull repaid the flash");
        assertGt(token1.balanceOf(user), userToken1Before, "the buffer's surplus is refunded to the locker");
        _assertRouterEmpty();
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
        _assertPairNotShort(pairAC, token0, _isToken0Of(pairAC, address(token0)), "pairAC token0");
    }

    function _unlendDelegation(uint128 assets, address to) internal view returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_ASSETS), data: abi.encode(true, assets, to) });
        delegation_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, p.hashDelegation(user, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _orderFundedBySwapInputs(uint128 orderInput, int24 tick) internal view returns (bytes[] memory outer_) {
        bytes[] memory sub = new bytes[](3);
        sub[0] = abi.encode(
            FLASHED,
            orderInput,
            _path(address(token0), address(token1)),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
        sub[1] = abi.encode(
            address(pair),
            false,
            tick,
            orderInput,
            false,
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.Transfer
        );
        sub[2] = abi.encode(address(token0), ActionConstants.ADDRESS_THIS, uint160(FLASHED));

        outer_ = new bytes[](3);
        outer_[0] = abi.encode(
            address(pairAC), address(token0), uint256(FLASHED), abi.encodePacked(SWAP_IN, PLACE_ORDER, PULL), sub
        );
        outer_[1] = _sweepInput(address(token0));
        outer_[2] = _sweepInput(address(token1));
    }

    function _assertLockersOrder(uint128 orderInput, int24 tick) internal view {
        Order memory order = p.getOrder(p.getNextOrderId() - 1);
        assertEq(order.owner, user, "the order's owner is the locker");
        assertEq(order.inputAmount, orderInput, "the order rests the whole swap output");
        assertEq(order.tick, tick, "the order rests at the requested tick");
    }

    function _spotTickAfterBuyingToken1(uint128 amountIn) internal returns (int24 tick_) {
        uint256 snapshot = vm.snapshotState();
        _swapOnPair(amountIn, false, trader);
        tick_ = _spotTick();
        vm.revertToState(snapshot);
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            SpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
    }

    function _assertRouterEmpty() internal view {
        MockERC20[3] memory tokens = [token0, token1, tokenC];
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(tokens[i].balanceOf(address(router)), 0, "the router ends empty");
            assertEq(tokens[i].allowance(address(router), address(pair)), 0, "no allowance to pair outlives the batch");
            assertEq(
                tokens[i].allowance(address(router), address(pairAC)), 0, "no allowance to pairAC outlives the batch"
            );
        }
    }

    function _sweepInput(address token) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, ActionConstants.MSG_SENDER, uint256(0), uint256(0));
    }
}
