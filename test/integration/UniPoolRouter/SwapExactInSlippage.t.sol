// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSwap } from "../../../src/libraries/UniPoolPairSwap.sol";
import { amountOutMargin } from "../../utils/QuoterMargin.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

/// @title The exact-in router path's slippage floor ({UniPoolLib.swapExactTokensForTokens}).
/// @notice `amountOutMin` is the ONLY slippage bound on this path: {UniPoolLib._swapExactIn} deliberately sends the
/// pair `amountOut: 0` per hop, because a per-hop curve quote is a hard precondition that re-solves `D` and refuses
/// the stale-wall harvests the pair settles with zero curve residual — and, where it does price, floors below what
/// the fills deliver. That leaves ONE guard, after the hop loop, on the measured end-to-end output. These tests pin
/// it: the multi-hop case is the one that proves the bound is enforced on the FINAL output rather than per hop.
contract UniPoolRouterSwapExactInSlippageTest is UniPoolRouterFixture {
    bytes internal constant SWAP_EXACT_IN_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));

    uint128 internal constant AMOUNT_IN = 1000e18; // ~0.05% of the 2M reserve: far inside the spread tolerance

    address internal recipient;

    function setUp() public override {
        super.setUp();
        recipient = makeAddr("slippageRecipient");
        token0.mint(trader, 10_000_000e18);
        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);
    }

    function test_swapExactIn_zeroInputSurfacesThePairsOwnInvalidAmount() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        _execute(0, 0, _path(address(token0), address(token1)));
    }

    function _execute(uint128 amountIn, uint128 amountOutMin, address[] memory path) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(amountIn, amountOutMin, path, recipient, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(trader);
        router.execute(SWAP_EXACT_IN_COMMAND, inputs);
    }

    /// @custom:scenario A floor one wei above what the path delivers reverts — the guard is live, not vestigial.
    function test_swapExactIn_revertsWhenTheFloorExceedsTheDeliveredOutput() public {
        uint128 delivered = _deliveredWithinTheMargin(address(pair), address(token0), AMOUNT_IN);
        assertGt(delivered, 0, "the wall-free path delivers the curve amount");

        vm.expectRevert(IUniPoolModule.UniPoolModuleInsufficientOutputAmount.selector);
        _execute(AMOUNT_IN, delivered + 1, _path(address(token0), address(token1)));
    }

    /// @custom:scenario A floor exactly at the delivered amount passes, and the recipient is paid at least it — the
    /// guard is not off-by-one strict.
    function test_swapExactIn_deliversAtExactlyTheFloor() public {
        uint128 delivered = quoter.getAmountOut(address(pair), address(token0), AMOUNT_IN);

        _execute(AMOUNT_IN, delivered, _path(address(token0), address(token1)));

        assertGe(token1.balanceOf(recipient), delivered, "recipient is paid at least the floor it demanded");
    }

    /// @custom:scenario The floor is checked on the FINAL output of the whole path, not per hop: a two-hop route
    /// whose end-to-end output misses the floor reverts even though each hop individually succeeded.
    function test_swapExactIn_multihopFloorBindsOnTheFinalOutput() public {
        address[] memory path = _path(address(token0), address(token1), address(tokenC));
        uint128[] memory amounts = quoter.getAmountsOut(AMOUNT_IN, path);
        uint128 hopOut = _deliveredWithinTheMargin(address(pair), address(token0), AMOUNT_IN);
        assertLe(amounts[1], hopOut, "the first hop's floor stays under its swap");
        uint128 finalOut = _deliveredWithinTheMargin(address(pairBC), address(token1), hopOut);
        assertLe(amounts[amounts.length - 1], finalOut, "the route's floor stays under its swaps");
        assertGt(finalOut, 0, "the two-hop route delivers");

        vm.expectRevert(IUniPoolModule.UniPoolModuleInsufficientOutputAmount.selector);
        _execute(AMOUNT_IN, finalOut + 1, path);
    }

    /// @custom:scenario The same two-hop route at its real floor settles, so the revert above is the floor binding
    /// and not the route failing.
    function test_swapExactIn_multihopSettlesAtItsFloor() public {
        address[] memory path = _path(address(token0), address(token1), address(tokenC));
        uint128[] memory amounts = quoter.getAmountsOut(AMOUNT_IN, path);
        uint128 finalOut = amounts[amounts.length - 1];

        _execute(AMOUNT_IN, finalOut, path);

        assertGe(tokenC.balanceOf(recipient), finalOut, "recipient is paid at least the two-hop floor");
    }

    function _deliveredWithinTheMargin(address pairAddress, address tokenIn, uint128 amountIn)
        internal
        view
        returns (uint128 delivered_)
    {
        (delivered_,,,) = quoter.quoteAmountOut(pairAddress, tokenIn, amountIn);
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(pairAddress, tokenIn);
        uint128 floor = quoter.getAmountOut(pairAddress, tokenIn, amountIn);
        assertLe(floor, delivered_, "the curve-only floor stays under the swap");
        assertLe(
            delivered_ - floor,
            amountOutMargin(info.curve, info.isToken0Out, info.fees),
            "the wall-free swap delivers at most the margin above the floor"
        );
    }
}
