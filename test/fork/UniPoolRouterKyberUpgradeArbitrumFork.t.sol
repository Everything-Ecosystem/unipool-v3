// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { OwnableUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Test } from "forge-std/Test.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { PermitHash } from "permit2/src/libraries/PermitHash.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../src/UniPoolRouter/SweepModule.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { AggregatorLib } from "../../src/UniPoolRouter/libraries/AggregatorLib.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { deployUniPoolRouter } from "../utils/RouterProxy.sol";
import { KyberRoutes } from "./fixtures/KyberRoutes.sol";

contract UniPoolRouterKyberUpgradeArbitrumForkTest is Test {
    uint256 internal constant ARBITRUM_CHAIN_ID = 42_161;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant NATIVE = AggregatorLib.NATIVE_ASSET;
    uint256 internal constant ROUTER_MAIN = 0x12a500ffb6a88b173ec6c9ce21b7299b21cbc3eadb0686cbc78e19c245d17400;
    bytes32 internal constant KYBER_SLOT = bytes32(ROUTER_MAIN + 3);
    uint256 internal constant KYBER_QUOTE_SHORTFALL = 1;

    bytes internal constant PERMIT = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_PERMIT)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant KYBER_SWAP = abi.encodePacked(bytes1(uint8(Commands.KYBER_SWAP)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant SHORT_FILL = abi.encodeWithSignature("Error(string)", "Return amount is not enough");

    UniPoolRouter internal router = UniPoolRouter(payable(KyberRoutes.ROUTER));
    address internal trader;
    uint256 internal traderKey;

    struct Held {
        uint256 usdc;
        uint256 weth;
        uint256 eth;
    }

    function setUp() public {
        if (bytes(vm.envOr("URL_ARBITRUM_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum", KyberRoutes.FORK_BLOCK);
        assertEq(block.chainid, ARBITRUM_CHAIN_ID, "URL_ARBITRUM_MAINNET is not an Arbitrum One RPC");

        (trader, traderKey) = makeAddrAndKey("unipool-v3-fork-trader");
        assertEq(trader, KyberRoutes.TRADER, "the routes were quoted for another trader");
        address permit2 = address(router.getPermit2());
        vm.prank(trader);
        IERC20(USDC).approve(permit2, type(uint256).max);

        vm.label(USDC, "USDC");
        vm.label(WETH, "WETH");
        vm.label(permit2, "Permit2");
        vm.label(KyberRoutes.KYBER, "MetaAggregationRouterV2");
        vm.label(address(router), "UniPoolRouter");
    }

    function test_upgradeToAndCall_fromTheLiveImplementation_keepsTheOwnerAndEveryVenue_andWiresKyberInTheSameCall()
        public
    {
        address owner = router.owner();
        address liveImplementation = _implementation();
        bytes memory wiring = _wiring();
        assertEq(vm.load(address(router), KYBER_SLOT), bytes32(0), "the slot kyber takes is empty on the live proxy");
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(USDC, WETH, uint256(0), KyberRoutes.KYBER_SWAP);
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, Commands.KYBER_SWAP));
        router.execute(KYBER_SWAP, inputs);
        address next = _nextImplementation();
        bytes memory wireKyber = abi.encodeCall(IUniPoolRouter.setKyber, (KyberRoutes.KYBER));

        vm.prank(trader);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, trader));
        UUPSUpgradeable(address(router)).upgradeToAndCall(next, wireKyber);
        assertEq(_implementation(), liveImplementation, "a refused switch leaves the live implementation");

        vm.expectEmit(address(router));
        emit IUniPoolRouter.KyberUpdated(KyberRoutes.KYBER);
        vm.prank(owner);
        UUPSUpgradeable(address(router)).upgradeToAndCall(next, wireKyber);

        assertTrue(next != liveImplementation, "the proxy left the live implementation");
        assertEq(_implementation(), next, "the proxy runs the new implementation");
        assertEq(router.owner(), owner, "owner");
        assertEq(_wiring(), wiring, "pending owner, factory, permit2, weth9, enso, morpho and nordstern");
        assertEq(router.getKyber(), KyberRoutes.KYBER, "kyber is wired by the switch");
        assertEq(vm.load(address(router), KYBER_SLOT), bytes32(uint256(uint160(KyberRoutes.KYBER))), "kyber's slot");
    }

    function test_upgradeToAndCall_afterTheSwitch_refusesAnImplementationThatDropsOrReplacesTheFactory() public {
        _upgradeAndWireKyber();
        address owner = router.owner();
        address live = _implementation();
        address factory = address(router.getFactory());
        address dropping =
            address(deployUniPoolRouter(IUniPoolFactory(address(0)), router.getPermit2(), router.getWeth9()));
        address replacing =
            address(deployUniPoolRouter(IUniPoolFactory(address(0xFAC7)), router.getPermit2(), router.getWeth9()));

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolRouter.RouterUpgradeRepointsFactory.selector, factory, address(0))
        );
        UUPSUpgradeable(address(router)).upgradeToAndCall(dropping, "");

        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolRouter.RouterUpgradeRepointsFactory.selector, factory, address(0xFAC7))
        );
        UUPSUpgradeable(address(router)).upgradeToAndCall(replacing, "");

        assertEq(_implementation(), live, "the proxy keeps the switched implementation");
        assertEq(address(router.getFactory()), factory, "factory");
        assertEq(router.getKyber(), KyberRoutes.KYBER, "kyber");
    }

    function test_kyberSwap_afterTheUpgrade_paysTheTraderTheRoutesFill_andTheRouterKeepsNothing() public {
        uint256 fill = _directFill(KyberRoutes.KYBER_SWAP, USDC, KyberRoutes.SWAP_AMOUNT_IN, WETH, trader);
        _upgradeAndWireKyber();
        Held memory held = _held();
        (bytes memory commands, bytes[] memory inputs) = _pulledSwap(WETH, KyberRoutes.KYBER_SWAP);

        vm.prank(trader, trader);
        router.execute(commands, inputs);

        assertEq(IERC20(WETH).balanceOf(trader), fill, "the trader received the route's fill, to the wei");
        _assertFillMatchesTheQuote(fill, KyberRoutes.KYBER_SWAP_OUT);
        assertEq(IERC20(USDC).balanceOf(trader), 0, "the trader paid the whole input");
        _assertRouterKeepsNothing(held);
    }

    function test_kyberSwap_afterTheUpgrade_nativeIn_forwardsTheValueAndPaysTheTraderTheRoutesFill() public {
        uint256 fill = _directFill(KyberRoutes.KYBER_SWAP_NATIVE_IN, NATIVE, KyberRoutes.NATIVE_AMOUNT_IN, USDC, trader);
        _upgradeAndWireKyber();
        Held memory held = _held();
        vm.deal(trader, KyberRoutes.NATIVE_AMOUNT_IN);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(NATIVE, USDC, KyberRoutes.NATIVE_AMOUNT_IN, KyberRoutes.KYBER_SWAP_NATIVE_IN);

        vm.prank(trader, trader);
        router.execute{ value: KyberRoutes.NATIVE_AMOUNT_IN }(KYBER_SWAP, inputs);

        assertEq(IERC20(USDC).balanceOf(trader), fill, "the trader received the route's fill, to the wei");
        _assertFillMatchesTheQuote(fill, KyberRoutes.KYBER_SWAP_NATIVE_IN_OUT);
        assertEq(trader.balance, 0, "the trader paid the whole native input");
        _assertRouterKeepsNothing(held);
    }

    function test_kyberSwap_afterTheUpgrade_nativeOut_paysTheTraderTheRoutesFillInEth() public {
        uint256 fill = _directFill(KyberRoutes.KYBER_SWAP_NATIVE_OUT, USDC, KyberRoutes.SWAP_AMOUNT_IN, NATIVE, trader);
        _upgradeAndWireKyber();
        Held memory held = _held();
        (bytes memory commands, bytes[] memory inputs) = _pulledSwap(NATIVE, KyberRoutes.KYBER_SWAP_NATIVE_OUT);
        uint256 ethBefore = trader.balance;

        vm.prank(trader, trader);
        router.execute(commands, inputs);

        assertEq(trader.balance - ethBefore, fill, "the trader received the route's fill in ETH, to the wei");
        _assertFillMatchesTheQuote(fill, KyberRoutes.KYBER_SWAP_NATIVE_OUT_OUT);
        assertEq(IERC20(USDC).balanceOf(trader), 0, "the trader paid the whole input");
        _assertRouterKeepsNothing(held);
    }

    function test_kyberSwap_afterTheUpgrade_builtForTheRouter_aSweepAtTheExactFillDeliversIt() public {
        uint256 fill =
            _directFill(KyberRoutes.KYBER_SWAP_TO_ROUTER, USDC, KyberRoutes.SWAP_AMOUNT_IN, WETH, address(router));
        _upgradeAndWireKyber();
        Held memory held = _held();
        (bytes memory commands, bytes[] memory inputs) = _pulledSwapThenSweep(fill);

        vm.prank(trader, trader);
        router.execute(commands, inputs);

        assertEq(IERC20(WETH).balanceOf(trader), fill, "the sweep delivered the route's fill, to the wei");
        _assertFillMatchesTheQuote(fill, KyberRoutes.KYBER_SWAP_TO_ROUTER_OUT);
        _assertRouterKeepsNothing(held);
    }

    function test_kyberSwap_afterTheUpgrade_builtForTheRouter_revertsWhenTheSweepMinimumIsOneWeiOverTheFill() public {
        uint256 fill =
            _directFill(KyberRoutes.KYBER_SWAP_TO_ROUTER, USDC, KyberRoutes.SWAP_AMOUNT_IN, WETH, address(router));
        _upgradeAndWireKyber();
        (bytes memory commands, bytes[] memory inputs) = _pulledSwapThenSweep(fill + 1);

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        vm.prank(trader, trader);
        router.execute(commands, inputs);
    }

    function test_kyberSwap_afterTheUpgrade_revertsWhenTheFillFallsOneWeiShortOfTheRouteMinimum() public {
        uint256 fill = _directFill(KyberRoutes.KYBER_SWAP, USDC, KyberRoutes.SWAP_AMOUNT_IN, WETH, trader);
        _upgradeAndWireKyber();
        bytes memory route = _replaceMinimum(
            KyberRoutes.KYBER_SWAP, KyberRoutes.KYBER_SWAP_MIN_OFFSET, KyberRoutes.KYBER_SWAP_MIN_OUT, fill + 1
        );
        (bytes memory commands, bytes[] memory inputs) = _pulledSwap(WETH, route);

        vm.expectRevert(abi.encodeWithSelector(AggregatorLib.AggregatorLibSwapFailed.selector, SHORT_FILL));
        vm.prank(trader, trader);
        router.execute(commands, inputs);

        assertEq(IERC20(USDC).balanceOf(trader), KyberRoutes.SWAP_AMOUNT_IN, "the trader keeps the input");
        assertEq(IERC20(WETH).balanceOf(trader), 0, "the trader receives nothing");
    }

    function _upgradeAndWireKyber() internal {
        address next = _nextImplementation();
        address owner = router.owner();
        vm.prank(owner);
        UUPSUpgradeable(address(router))
            .upgradeToAndCall(next, abi.encodeCall(IUniPoolRouter.setKyber, (KyberRoutes.KYBER)));
    }

    function _nextImplementation() internal returns (address next_) {
        next_ = address(deployUniPoolRouter(router.getFactory(), router.getPermit2(), router.getWeth9()));
    }

    function _directFill(bytes memory route, address tokenIn, uint256 amountIn, address tokenOut, address recipient)
        internal
        returns (uint256 fill_)
    {
        uint256 snapshot = vm.snapshotState();
        uint256 value = tokenIn == NATIVE ? amountIn : 0;
        if (tokenIn == NATIVE) {
            vm.deal(trader, amountIn);
        } else {
            deal(tokenIn, trader, amountIn);
            vm.prank(trader);
            IERC20(tokenIn).approve(KyberRoutes.KYBER, amountIn);
        }
        uint256 before = _balanceOf(tokenOut, recipient);

        vm.prank(trader, trader);
        (bool ok,) = KyberRoutes.KYBER.call{ value: value }(route);
        assertTrue(ok, "the route runs when the trader sends it to kyber directly");

        fill_ = _balanceOf(tokenOut, recipient) - before;
        vm.revertToState(snapshot);
    }

    function _pulledSwap(address tokenOut, bytes memory route)
        internal
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        deal(USDC, trader, KyberRoutes.SWAP_AMOUNT_IN);
        inputs_ = new bytes[](3);
        inputs_[0] = _permitInput(KyberRoutes.SWAP_AMOUNT_IN);
        inputs_[1] = abi.encode(USDC, ActionConstants.ADDRESS_THIS, uint160(KyberRoutes.SWAP_AMOUNT_IN));
        inputs_[2] = abi.encode(USDC, tokenOut, uint256(0), route);
        commands_ = abi.encodePacked(PERMIT, PULL, KYBER_SWAP);
    }

    function _pulledSwapThenSweep(uint256 sweepMinimum)
        internal
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        deal(USDC, trader, KyberRoutes.SWAP_AMOUNT_IN);
        inputs_ = new bytes[](4);
        inputs_[0] = _permitInput(KyberRoutes.SWAP_AMOUNT_IN);
        inputs_[1] = abi.encode(USDC, ActionConstants.ADDRESS_THIS, uint160(KyberRoutes.SWAP_AMOUNT_IN));
        inputs_[2] = abi.encode(USDC, WETH, uint256(0), KyberRoutes.KYBER_SWAP_TO_ROUTER);
        inputs_[3] = abi.encode(WETH, ActionConstants.MSG_SENDER, sweepMinimum, uint256(0));
        commands_ = abi.encodePacked(PERMIT, PULL, KYBER_SWAP, SWEEP);
    }

    function _permitInput(uint256 amount) internal view returns (bytes memory input_) {
        IAllowanceTransfer permit2 = router.getPermit2();
        (,, uint48 nonce) = permit2.allowance(trader, USDC, address(router));
        IAllowanceTransfer.PermitSingle memory permit = IAllowanceTransfer.PermitSingle({
            details: IAllowanceTransfer.PermitDetails({
                token: USDC, amount: uint160(amount), expiration: uint48(vm.getBlockTimestamp() + 1 hours), nonce: nonce
            }),
            spender: address(router),
            sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), PermitHash.hash(permit)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(traderKey, digest);
        input_ = abi.encode(permit, abi.encodePacked(r, s, v));
    }

    function _replaceMinimum(bytes memory route, uint256 offset, uint256 minimum, uint256 replacement)
        internal
        pure
        returns (bytes memory patched_)
    {
        patched_ = bytes.concat(route);
        uint256 encoded;
        for (uint256 i; i < 32; ++i) {
            encoded = (encoded << 8) | uint8(route[offset + i]);
            patched_[offset + i] = bytes1(uint8(replacement >> (8 * (31 - i))));
        }
        assertEq(encoded, minimum, "the route encodes its minimum at the recorded offset");
    }

    function _assertFillMatchesTheQuote(uint256 fill, uint256 quoted) internal pure {
        assertEq(fill, quoted + KYBER_QUOTE_SHORTFALL, "kyber quotes its uniswap v3 fill one wei under what it pays");
    }

    function _assertRouterKeepsNothing(Held memory held) internal view {
        Held memory current = _held();
        assertEq(current.usdc, held.usdc, "the router keeps no USDC");
        assertEq(current.weth, held.weth, "the router keeps no WETH");
        assertEq(current.eth, held.eth, "the router keeps no ETH");
        assertEq(IERC20(USDC).allowance(address(router), KyberRoutes.KYBER), 0, "the router leaves no allowance");
    }

    function _held() internal view returns (Held memory held_) {
        held_ = Held({
            usdc: IERC20(USDC).balanceOf(address(router)),
            weth: IERC20(WETH).balanceOf(address(router)),
            eth: address(router).balance
        });
    }

    function _wiring() internal view returns (bytes memory wiring_) {
        wiring_ = abi.encode(
            router.pendingOwner(),
            router.getFactory(),
            router.getPermit2(),
            router.getWeth9(),
            router.getEnso(),
            router.getMorpho(),
            router.getNordstern()
        );
    }

    function _implementation() internal view returns (address implementation_) {
        implementation_ = address(uint160(uint256(vm.load(address(router), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _balanceOf(address token, address account) internal view returns (uint256 balance_) {
        balance_ = token == NATIVE ? account.balance : IERC20(token).balanceOf(account);
    }
}
