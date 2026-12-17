// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { logsHash, netStorageWrites } from "../../utils/StateDiff.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;

contract UniPoolRouterSwapWithHintCommandTest is UniPoolRouterFixture {
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_OUT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT)));
    bytes internal constant SWAP_IN_HINTED = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED)));
    bytes internal constant SWAP_OUT_HINTED = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED)));
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint128 internal constant WALL = 20_000e18;
    uint128 internal constant AMOUNT = 1_500_000e18;
    uint128 internal constant MID = 181_898e18;
    uint128 internal constant FLASH_AMOUNT = 200_000e18;

    address internal user = makeAddr("user");
    address internal maker = makeAddr("maker");

    struct Shot {
        bool ok;
        bytes ret;
        uint256 out;
        bytes32 state;
        uint256 writes;
        bytes32 events;
    }

    function setUp() public override {
        super.setUp();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setFillTicks(0, 64, _pairs());
        token1.mint(user, 20_000_000e18);
        tokenC.mint(user, 20_000_000e18);
        vm.startPrank(user);
        token1.approve(address(router), type(uint256).max);
        tokenC.approve(address(router), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
        _swapOnPair(30_000e18, true, trader);
        _swapOnPair(70_000e18, false, trader);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);
        _swapOnPair(5000e18, true, trader);
        vm.warp(vm.getBlockTimestamp() + 90);
        pair.updateState();
    }

    function _placeWalls(uint256 n) internal {
        (, uint256 last,,,) = IUniPoolPair(address(pair)).getOracleState();
        int24 st = TickMath._calcTickAtPrice(last, TickMath.Rounding.Down, OnePercentGrid.GRID);
        token0.mint(maker, WALL * uint128(n == 0 ? 1 : n));
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        for (uint256 i; i < n; ++i) {
            pair.placeOrderTracked(true, st - int24(int256(i)), WALL, false, address(0));
        }
        vm.stopPrank();
    }

    function _plan(address p, address tokenIn, uint128 amountIn) internal returns (uint256 plan_) {
        uint256 snap = vm.snapshotState();
        plan_ = quoter.previewSwapPlan(p, tokenIn, amountIn);
        vm.revertToState(snap);
    }

    function _input(
        uint128 amountIn,
        uint128 amountOut,
        address[] memory path,
        address to,
        IUniPoolModule.PaymentType pay
    ) internal pure returns (bytes memory input_) {
        input_ = abi.encode(uint256(amountIn), amountOut, path, to, pay);
    }

    function _one(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _shot(bytes memory commands, bytes[] memory inputs, IERC20 tokenOut) internal returns (Shot memory s_) {
        uint256 before = tokenOut.balanceOf(user);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(user);
        try router.execute(commands, inputs) {
            s_.ok = true;
        } catch (bytes memory reason) {
            s_.ret = reason;
        }
        (s_.state, s_.writes) = netStorageWrites(vm.stopAndReturnStateDiff());
        s_.events = logsHash(vm.getRecordedLogs());
        s_.out = tokenOut.balanceOf(user) - before;
        _assertPairNotShort(IUniPoolPair(address(pair)), IERC20(address(token0)), true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), IERC20(address(token1)), false, "pair token1");
        _assertPairNotShort(pairBC, IERC20(address(token1)), _isToken0Of(pairBC, address(token1)), "pairBC token1");
        _assertPairNotShort(pairBC, IERC20(address(tokenC)), _isToken0Of(pairBC, address(tokenC)), "pairBC tokenC");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        assertEq(tokenC.balanceOf(address(router)), 0, "the router ends empty on tokenC");
    }

    function _assertSame(Shot memory a, Shot memory b, string memory what) internal pure {
        assertEq(b.ok, a.ok, string.concat(what, ": lands exactly when the plain command does"));
        assertEq(b.ret, a.ret, string.concat(what, ": the same revert"));
        assertEq(b.out, a.out, string.concat(what, ": the same output"));
        assertEq(b.writes, a.writes, string.concat(what, ": the same storage writes"));
        assertEq(b.state, a.state, string.concat(what, ": the same storage"));
        assertEq(b.events, a.events, string.concat(what, ": the same logs"));
    }

    function _assertHintedIsPlain(
        bytes memory plain,
        bytes memory hinted,
        bytes memory input,
        uint256 hints,
        IERC20 tokenOut,
        string memory what
    ) internal {
        uint256 snap = vm.snapshotState();
        Shot memory a = _shot(plain, _one(input), tokenOut);
        vm.revertToState(snap);
        Shot memory b = _shot(hinted, _one(abi.encodePacked(input, hints)), tokenOut);
        vm.revertToState(snap);
        assertTrue(a.ok, string.concat(what, ": the plain command lands"));
        _assertSame(a, b, what);
    }

    function _exactIn(uint256 nWalls, uint128 amountIn, int256 hintDelta) internal {
        _placeWalls(nWalls);
        uint256 plan = _plan(address(pair), address(token1), amountIn);
        int256 hint = int256(plan) + hintDelta;
        uint256 word = hint < 0 ? 1 : uint256(hint) + 1;
        bytes memory input = _input(
            amountIn,
            0,
            _path(address(token1), address(token0)),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        _assertHintedIsPlain(SWAP_IN, SWAP_IN_HINTED, input, word, IERC20(address(token0)), "exact in");
    }

    function test_hintedExactIn_isThePlainCommand_noWall() public {
        _exactIn(0, AMOUNT, 0);
    }

    function test_hintedExactIn_isThePlainCommand_oneWall() public {
        _exactIn(1, MID, 0);
    }

    function test_hintedExactIn_isThePlainCommand_eightWalls() public {
        _exactIn(8, MID, 0);
        _exactIn(0, AMOUNT, 0);
    }

    function test_hintedExactIn_isThePlainCommand_twentyWalls() public {
        _exactIn(20, 400_000e18, 0);
    }

    function test_hintedExactIn_aWrongHintIsThePlainCommand() public {
        uint256 snap = vm.snapshotState();
        _exactIn(8, MID, 1);
        vm.revertToState(snap);
        _exactIn(8, MID, -2);
        vm.revertToState(snap);
        _exactIn(8, MID, 50);
    }

    function test_hintedExactOut_isThePlainCommand() public {
        _placeWalls(8);
        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, MID);
        uint128 amountOut = quoted - quoted / 50;
        (uint128 amountIn,) = IUniPoolPair(address(pair)).quoteAmountIn(true, amountOut);
        uint256 plan = _plan(address(pair), address(token1), amountIn);
        bytes memory input = _input(
            amountIn,
            amountOut,
            _path(address(token1), address(token0)),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        _assertHintedIsPlain(SWAP_OUT, SWAP_OUT_HINTED, input, plan + 1, IERC20(address(token0)), "exact out");
        _assertHintedIsPlain(SWAP_OUT, SWAP_OUT_HINTED, input, plan + 3, IERC20(address(token0)), "exact out, wrong");
    }

    function test_hintedMultiHop_readsOneFieldPerHop() public {
        _placeWalls(8);
        uint128 amountIn = 220_000e18;
        (uint128 hop0Out,,,) = pairBC.quoteAmountOut(_isToken0Of(pairBC, address(token1)), amountIn);
        uint256 plan0 = _plan(address(pairBC), address(tokenC), amountIn);
        uint256 plan1 = _plan(address(pair), address(token1), hop0Out);
        bytes memory input = _input(
            amountIn,
            0,
            _path(address(tokenC), address(token1), address(token0)),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        uint256[5] memory words = [
            (plan1 + 1) << 16 | (plan0 + 1), (plan1 + 1) << 16, plan0 + 1, (plan1 + 4) << 16 | 0xffff, type(uint256).max
        ];
        for (uint256 w; w < words.length; ++w) {
            _assertHintedIsPlain(
                SWAP_IN,
                SWAP_IN_HINTED,
                input,
                words[w],
                IERC20(address(token0)),
                string.concat("two hops ", vm.toString(w))
            );
        }
    }

    function test_hintedExactIn_aStaleHintIsThePlainCommand() public {
        _placeWalls(8);
        uint256 stale = _plan(address(pair), address(token1), MID);
        _swapOnPair(5000e18, false, trader);
        bytes memory input = _input(
            MID,
            0,
            _path(address(token1), address(token0)),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        _assertHintedIsPlain(SWAP_IN, SWAP_IN_HINTED, input, stale + 1, IERC20(address(token0)), "stale hint");
    }

    function test_hintedExactIn_withoutATrailingWordIsThePlainCommand() public {
        _placeWalls(8);
        bytes memory input = _input(
            MID,
            0,
            _path(address(token1), address(token0)),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        uint256 snap = vm.snapshotState();
        Shot memory a = _shot(SWAP_IN, _one(input), IERC20(address(token0)));
        vm.revertToState(snap);
        Shot memory b = _shot(SWAP_IN_HINTED, _one(input), IERC20(address(token0)));
        assertTrue(a.ok, "the plain command lands");
        _assertSame(a, b, "the head's last word read as hints");
    }

    function test_hintedExactIn_insideAFlashSubBatch_isThePlainCommand() public {
        _placeWalls(1);
        uint256 plan = _plan(address(pair), address(token1), FLASH_AMOUNT);
        uint256 snap = vm.snapshotState();
        (bytes memory commands, bytes[] memory outer) = _flashSwap(false, plan);
        Shot memory a = _shot(commands, outer, IERC20(address(token0)));
        vm.revertToState(snap);
        (commands, outer) = _flashSwap(true, plan);
        Shot memory b = _shot(commands, outer, IERC20(address(token0)));
        assertTrue(a.ok, "the plain flash lands");
        _assertSame(a, b, "inside a flash");
    }

    function test_hintedExactIn_revertWhen_thePairIsNotTheFactorys() public {
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(token1), address(0xBEEF), address(token0));
        bytes memory input = _input(MID, 0, path, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(user);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.execute(SWAP_IN_HINTED, _one(abi.encodePacked(input, uint256(1))));
    }

    function _flashSwap(bool hinted, uint256 plan)
        internal
        view
        returns (bytes memory commands_, bytes[] memory outer_)
    {
        bytes memory swap = _input(
            FLASH_AMOUNT,
            0,
            _path(address(token1), address(token0)),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
        bytes memory topUp = abi.encode(address(token1), uint256(FLASH_AMOUNT), uint160(FLASH_AMOUNT));
        bytes[] memory sub = new bytes[](2);
        (sub[0], sub[1]) = (hinted ? abi.encodePacked(swap, plan + 1) : swap, topUp);
        bytes memory subCommands = abi.encodePacked(hinted ? SWAP_IN_HINTED : SWAP_IN, TOP_UP);
        outer_ = new bytes[](2);
        outer_[0] = abi.encode(address(pair), address(token1), uint256(FLASH_AMOUNT), subCommands, sub);
        outer_[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        commands_ = abi.encodePacked(FLASH, SWEEP);
    }
}
