// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { Locker } from "@uniswap-universal-router-2/contracts/libraries/Locker.sol";

import { IUniPoolRouter } from "../../interfaces/IUniPoolRouter.sol";

/// @title Aggregator Library
/// @notice Forwards opaque route calldata to one of the Router's wired aggregators, approving its input for the call,
/// and measures the swap on the Router's own balances.
library AggregatorLib {
    using SafeERC20 for IERC20;

    /// @notice Pseudo-address the aggregators use for the chain's native token in `tokenIn` and `tokenOut`.
    address internal constant NATIVE_ASSET = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// @notice Thrown when the aggregator call reverted.
    /// @param returnData The aggregator's raw revert payload.
    error AggregatorLibSwapFailed(bytes returnData);

    /// @notice Thrown when `tokenIn` and `tokenOut` are one token, whose single balance cannot measure a swap.
    error AggregatorLibSameToken();

    /// @notice Approves `aggregator` for `tokenIn`, forwards `data` with `ethValue`, resets the approval to 0, then
    /// emits the swap measured on the Router's own balances.
    /// @param tokenIn The token the aggregator pulls, or {NATIVE_ASSET} for a native-in route.
    /// @param tokenOut The token the route delivers to the Router, or {NATIVE_ASSET} (also for a leg with no output).
    /// @param ethValue The native amount forwarded as `msg.value`, netted out of a native `tokenOut`'s measure.
    /// @param aggregator The Router's wired aggregator, never a per-call input.
    /// @param data The route calldata from the aggregator's API.
    function swap(address tokenIn, address tokenOut, uint256 ethValue, address aggregator, bytes memory data) internal {
        require(tokenIn != tokenOut, AggregatorLibSameToken());
        uint256 inBefore = _balance(tokenIn);
        uint256 outBefore = _balance(tokenOut);

        bool isNative = tokenIn == NATIVE_ASSET;
        if (!isNative) {
            IERC20(tokenIn).forceApprove(aggregator, type(uint256).max);
        }

        (bool success, bytes memory returnData) = aggregator.call{ value: ethValue }(data);
        require(success, AggregatorLibSwapFailed(returnData));

        if (!isNative) {
            IERC20(tokenIn).forceApprove(aggregator, 0);
        }

        uint256 amountIn = inBefore - _balance(tokenIn);
        uint256 outAfter = tokenOut == NATIVE_ASSET ? _balance(tokenOut) + ethValue : _balance(tokenOut);
        emit IUniPoolRouter.AggregatorSwap(Locker.get(), tokenIn, tokenOut, aggregator, amountIn, outAfter - outBefore);
    }

    /// @notice Decodes `(tokenIn, tokenOut, ethValue, data)` and runs {swap}.
    /// @param inputs The ABI-encoded `(address tokenIn, address tokenOut, uint256 ethValue, bytes data)`.
    /// @param aggregator The Router's wired aggregator, never a per-call input.
    function swapFromInputs(bytes calldata inputs, address aggregator) external {
        (address tokenIn, address tokenOut, uint256 ethValue, bytes memory data) =
            abi.decode(inputs, (address, address, uint256, bytes));
        swap(tokenIn, tokenOut, ethValue, aggregator, data);
    }

    /// @param token An ERC20, or {NATIVE_ASSET}.
    /// @return balance_ The Router's balance of `token`.
    function _balance(address token) private view returns (uint256 balance_) {
        balance_ = token == NATIVE_ASSET ? address(this).balance : IERC20(token).balanceOf(address(this));
    }
}
