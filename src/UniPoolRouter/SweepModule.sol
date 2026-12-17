// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { SafeTransferLib } from "solady-0.1/utils/SafeTransferLib.sol";

/// @title Sweep Module
library SweepModule {
    using SafeTransferLib for address;
    using SafeERC20 for IERC20;

    /// @dev Used as a flag for identifying the transfer of ETH instead of a token.
    address internal constant ETH = address(0);

    /// @dev The token balance to sweep is below the minimum.
    error SweepModuleInsufficientToken();

    /// @dev The ETH balance to sweep is below the minimum.
    error SweepModuleInsufficientETH();

    /// @dev The given address is zero.
    error SweepModuleZeroAddress();

    /**
     * @notice Sweeps all of the contract's balance of an ERC20 token or ETH to an address.
     * @param token The token to sweep ({ETH} for native ETH).
     * @param recipient The address that will receive the payment.
     * @param amountOutMin The minimum balance, below which the sweep reverts.
     * @param amountOutThreshold The minimum balance to trigger the sweep; below it, or at a zero balance, the sweep
     * is a no-op.
     */
    function sweep(address token, address recipient, uint256 amountOutMin, uint256 amountOutThreshold) external {
        if (recipient == address(0)) {
            revert SweepModuleZeroAddress();
        }

        if (token == ETH) {
            uint256 balance = address(this).balance;
            if (balance < amountOutMin) {
                revert SweepModuleInsufficientETH();
            }
            // no zero-value CALL: a recipient without a payable `receive` would abort the whole batch over nothing
            if (balance != 0 && balance >= amountOutThreshold) {
                recipient.safeTransferETH(balance);
            }
        } else {
            uint256 balance = IERC20(token).balanceOf(address(this));
            if (balance < amountOutMin) {
                revert SweepModuleInsufficientToken();
            }
            // no zero-value transfer: a token that rejects a zero amount would abort the whole batch over nothing
            if (balance != 0 && balance >= amountOutThreshold) {
                IERC20(token).safeTransfer(recipient, balance);
            }
        }
    }
}
