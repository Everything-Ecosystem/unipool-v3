// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { AggregatorLib } from "../../src/UniPoolRouter/libraries/AggregatorLib.sol";
import { UniPoolRouterForkFixture } from "./UniPoolRouterForkFixture.sol";
import { ForkRoutes } from "./fixtures/ForkRoutes.sol";

contract UniPoolRouterAggregatorSwapForkTest is UniPoolRouterForkFixture {
    bytes internal constant NORDSTERN_SHORT_FILL = abi.encodeWithSignature("Error(string)", "Insufficient output");
    bytes internal constant ENSO_SHORT_FILL = abi.encodeWithSignature(
        "ExecutionFailed(uint256,address,string)",
        ForkRoutes.ENSO_SWAP_CHECK_COMMAND,
        ForkRoutes.ENSO_SWAP_CHECK_TARGET,
        "Condition not met"
    );

    function test_ensoSwap_paysTheTraderAndLeavesTheRouterEmpty() public {
        _swapToTrader(ENSO_SWAP, ForkRoutes.ENSO_SWAP, ForkRoutes.ENSO_SWAP_MIN_OUT);
    }

    function test_nordsternSwap_paysTheTraderAndLeavesTheRouterEmpty() public {
        _swapToTrader(NORDSTERN_SWAP, ForkRoutes.NORDSTERN_SWAP, ForkRoutes.NORDSTERN_SWAP_MIN_OUT);
    }

    function test_ensoSwap_revertsWhenTheFillFallsOneWeiShortOfTheRouteMinimum() public {
        _revertsOneWeiShort(
            ENSO_SWAP,
            ForkRoutes.ENSO_SWAP,
            ForkRoutes.ENSO_SWAP_MIN_OUT,
            ForkRoutes.ENSO_SWAP_MIN_OFFSET,
            32,
            ENSO_SHORT_FILL
        );
    }

    function test_nordsternSwap_revertsWhenTheFillFallsOneWeiShortOfTheRouteMinimum() public {
        _revertsOneWeiShort(
            NORDSTERN_SWAP,
            ForkRoutes.NORDSTERN_SWAP,
            ForkRoutes.NORDSTERN_SWAP_MIN_OUT,
            ForkRoutes.NORDSTERN_SWAP_MIN_OFFSET,
            16,
            NORDSTERN_SHORT_FILL
        );
    }

    function _swapToTrader(bytes memory swapCommand, bytes memory route, uint256 routeMinOut) internal {
        (bytes memory commands, bytes[] memory inputs) = _swapBatch(swapCommand, route);
        uint256 traderUsdcBefore = IERC20(USDC).balanceOf(trader);

        vm.prank(trader, trader);
        router.execute(commands, inputs);

        assertEq(
            traderUsdcBefore - IERC20(USDC).balanceOf(trader), ForkRoutes.SWAP_AMOUNT_IN, "the trader paid the input"
        );
        assertGe(IERC20(WETH).balanceOf(trader), routeMinOut, "the trader received at least the route minimum");
        _assertRouterEmpty();
    }

    function _revertsOneWeiShort(
        bytes memory swapCommand,
        bytes memory route,
        uint256 routeMinOut,
        uint256 minOffset,
        uint256 minWidth,
        bytes memory shortFill
    ) internal {
        uint256 snapshot = vm.snapshotState();
        (bytes memory commands, bytes[] memory inputs) = _swapBatch(swapCommand, route);
        vm.prank(trader, trader);
        router.execute(commands, inputs);
        uint256 filled = IERC20(WETH).balanceOf(trader);
        assertGe(filled, routeMinOut, "the untouched route fills at or above its minimum");
        vm.revertToState(snapshot);

        (commands, inputs) =
            _swapBatch(swapCommand, _replaceMinimum(route, minOffset, minWidth, routeMinOut, filled + 1));

        vm.expectRevert(abi.encodeWithSelector(AggregatorLib.AggregatorLibSwapFailed.selector, shortFill));
        vm.prank(trader, trader);
        router.execute(commands, inputs);
        assertEq(IERC20(USDC).balanceOf(trader), ForkRoutes.SWAP_AMOUNT_IN, "the trader keeps the input");
        assertEq(IERC20(WETH).balanceOf(trader), 0, "the trader receives nothing");
    }

    function _swapBatch(bytes memory swapCommand, bytes memory route)
        internal
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        deal(USDC, trader, ForkRoutes.SWAP_AMOUNT_IN);
        inputs_ = new bytes[](3);
        inputs_[0] = _permitInput(USDC, ForkRoutes.SWAP_AMOUNT_IN);
        inputs_[1] = _pullInput(USDC, ForkRoutes.SWAP_AMOUNT_IN);
        inputs_[2] = _aggregatorInput(USDC, WETH, route);
        commands_ = abi.encodePacked(PERMIT, PULL, swapCommand);
    }

    function _replaceMinimum(bytes memory route, uint256 offset, uint256 width, uint256 minimum, uint256 replacement)
        internal
        pure
        returns (bytes memory patched_)
    {
        patched_ = bytes.concat(route);
        uint256 encoded;
        for (uint256 i; i < width; ++i) {
            encoded = (encoded << 8) | uint8(route[offset + i]);
            patched_[offset + i] = bytes1(uint8(replacement >> (8 * (width - 1 - i))));
        }
        assertEq(encoded, minimum, "the route encodes its minimum at the recorded offset");
    }
}
