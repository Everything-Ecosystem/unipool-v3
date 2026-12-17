// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { FeeOnTransferToken } from "../UniPoolPairFlash.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract UniPoolRouterSwapExactOutShortDeliveryTest is UniPoolRouterFixture {
    uint128 internal constant STAGE_IN = 50_000e18;
    uint128 internal constant SWAP_IN = 100_000e18;
    uint256 internal constant FEE_BPS = 100;

    FeeOnTransferToken internal fot;
    IUniPoolPair internal fotPair;
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        fot = new FeeOnTransferToken();
        fot.mint(owner, 1_000_000e18);
        fot.approve(address(factory), type(uint256).max);
        token0.mint(owner, 1_000_000e18);
        (fotPair,) = createOpenPair(factory, address(token0), address(fot), 10_000, 1_000_000e18, 1_000_000e18, lp);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = fotPair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        token0.mint(trader, 10_000_000e18);
        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);
        fot.setParams(FEE_BPS, type(uint256).max);
    }

    function test_swapExactOut_shortDeliveryRevertsInsteadOfSpendingTheRoutersBalance() public {
        (, uint128 booked) = _stageThenQuote();

        vm.expectRevert(IUniPoolModule.UniPoolModuleInsufficientOutputAmount.selector);
        _stageAndSwapExactOut(booked);
    }

    function test_swapExactOut_shortDeliveryOnAnEmptyRouterRevertsAtTheRouter() public {
        (uint128 booked,,,) = quoter.quoteAmountOut(address(fotPair), address(token0), SWAP_IN);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _swapExactOutInput(booked);

        vm.expectRevert(IUniPoolModule.UniPoolModuleInsufficientOutputAmount.selector);
        vm.prank(trader);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT))), inputs);
    }

    function test_swapExactOut_deliveryAboveTheRequestLeavesTheStagedBalanceWhole() public {
        (uint256 staged, uint128 booked) = _stageThenQuote();
        uint128 request = booked - booked / 50;
        uint256 delivered = booked - booked * FEE_BPS / 10_000;

        _stageAndSwapExactOut(request);

        assertEq(fot.balanceOf(address(router)), staged, "the staged balance is untouched");
        assertEq(fot.balanceOf(recipient), request - request * FEE_BPS / 10_000, "to is paid the request");
        uint256 refund = delivered - request;
        assertEq(fot.balanceOf(trader), refund - refund * FEE_BPS / 10_000, "the locker takes the rest");
    }

    function _stageThenQuote() internal returns (uint256 staged_, uint128 booked_) {
        uint256 snapshot = vm.snapshotState();
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _stageInput();
        vm.prank(trader);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN))), inputs);
        staged_ = fot.balanceOf(address(router));
        (booked_,,,) = quoter.quoteAmountOut(address(fotPair), address(token0), SWAP_IN);
        vm.revertToState(snapshot);
    }

    function _stageAndSwapExactOut(uint128 request) internal {
        bytes memory commands = abi.encodePacked(
            bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)), bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_OUT))
        );
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _stageInput();
        inputs[1] = _swapExactOutInput(request);
        vm.prank(trader);
        router.execute(commands, inputs);
    }

    function _stageInput() internal view returns (bytes memory input_) {
        input_ = abi.encode(
            STAGE_IN, uint128(0), _fotPath(), ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _swapExactOutInput(uint128 request) internal view returns (bytes memory input_) {
        input_ = abi.encode(SWAP_IN, request, _fotPath(), recipient, IUniPoolModule.PaymentType.TransferFrom);
    }

    function _fotPath() internal view returns (address[] memory path_) {
        path_ = new address[](3);
        (path_[0], path_[1], path_[2]) = (address(token0), address(fotPair), address(fot));
    }
}
