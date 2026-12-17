// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { SafeTransferLib } from "solady-0.1/utils/SafeTransferLib.sol";

import { IUniPoolRouter } from "../interfaces/IUniPoolRouter.sol";
import { RouterImmutables } from "./RouterImmutables.sol";
import { SweepModule } from "./SweepModule.sol";

/**
 * @title Router payments
 * @notice The Router's native-asset, balance-payment and Permit2 primitives — the five of Uniswap's `Payments` /
 * `Permit2Payments` the command set uses — reading WETH9 and Permit2 from the implementation's immutables.
 */
abstract contract RouterPayments is RouterImmutables {
    using SafeTransferLib for address;

    /// @notice Wraps `amount` of the Router's ETH into WETH9 for `recipient` (`CONTRACT_BALANCE` = all of it).
    /// @param recipient The recipient of the WETH9, never zero (the Router itself keeps it in place).
    /// @param amount The ETH to wrap, or {ActionConstants.CONTRACT_BALANCE}.
    function _wrapETH(address recipient, uint256 amount) internal {
        require(recipient != address(0), IUniPoolRouter.RouterZeroAddress());
        if (amount == ActionConstants.CONTRACT_BALANCE) {
            amount = address(this).balance;
        } else {
            require(amount <= address(this).balance, IUniPoolRouter.RouterInsufficientETH());
        }
        if (amount > 0) {
            WETH9.deposit{ value: amount }();
            if (recipient != address(this)) {
                address(WETH9).safeTransfer(recipient, amount);
            }
        }
    }

    /// @notice Unwraps all of the Router's WETH9 into ETH for `recipient`.
    /// @param recipient The recipient of the ETH, never zero (the Router itself keeps it in place).
    /// @param amountMinimum The minimum WETH9 balance, below which the unwrap reverts.
    function _unwrapWETH9(address recipient, uint256 amountMinimum) internal {
        require(recipient != address(0), IUniPoolRouter.RouterZeroAddress());
        uint256 value = WETH9.balanceOf(address(this));
        require(value >= amountMinimum, IUniPoolRouter.RouterInsufficientETH());
        if (value > 0) {
            WETH9.withdraw(value);
            if (recipient != address(this)) {
                recipient.safeTransferETH(value);
            }
        }
    }

    /// @notice Pays `value` of `token` (or ETH) out of the Router's balance to `recipient`, a zero `value` included.
    /// @param token The token to pay ({SweepModule.ETH} for native ETH).
    /// @param recipient The recipient of the payment, never zero, nor the Router for ETH (its `receive` refuses it).
    /// @param value The amount to pay, or {ActionConstants.CONTRACT_BALANCE} for a token's whole balance (not ETH's).
    function _pay(address token, address recipient, uint256 value) internal {
        require(recipient != address(0), IUniPoolRouter.RouterZeroAddress());
        if (token == SweepModule.ETH) {
            recipient.safeTransferETH(value);
        } else {
            if (value == ActionConstants.CONTRACT_BALANCE) {
                value = token.balanceOf(address(this));
            }
            token.safeTransfer(recipient, value);
        }
    }

    /// @notice Pulls `amount` of `token` from `from` to `to` through Permit2's allowance transfer.
    /// @param token The token to transfer.
    /// @param from The address the tokens are pulled from (must have a Permit2 allowance for the Router).
    /// @param to The recipient, never zero.
    /// @param amount The amount to transfer.
    function _permit2TransferFrom(address token, address from, address to, uint160 amount) internal {
        require(to != address(0), IUniPoolRouter.RouterZeroAddress());
        PERMIT2.transferFrom(from, to, amount, token);
    }

    /// @notice Pulls from `from`, through Permit2, the `token` shortfall below `target`, at most `maxAmount`.
    /// @param token The token to top up.
    /// @param from The address the shortfall is pulled from (the batch initiator).
    /// @param target The balance the Router must hold once the pull is done.
    /// @param maxAmount The most the pull may take; a larger shortfall reverts.
    function _permit2TopUp(address token, address from, uint256 target, uint160 maxAmount) internal {
        uint256 balance = token.balanceOf(address(this));
        if (balance >= target) return;
        uint256 shortfall = target - balance;
        require(
            shortfall <= maxAmount, IUniPoolRouter.RouterTopUpExceedsMax({ shortfall: shortfall, maxAmount: maxAmount })
        );
        // shortfall <= maxAmount, a uint160: the cast cannot truncate
        // forge-lint: disable-next-line(unsafe-typecast)
        PERMIT2.transferFrom(from, address(this), uint160(shortfall), token);
    }

    /// @notice Pulls every entry of `batchDetails` through Permit2's batch allowance transfer, all from `owner`.
    /// @param batchDetails The transfers to perform; every `from` must be `owner`, and no `to` may be zero.
    /// @param owner The only address the batch may pull from (the batch initiator).
    function _permit2TransferFrom(IAllowanceTransfer.AllowanceTransferDetails[] calldata batchDetails, address owner)
        internal
    {
        uint256 batchLength = batchDetails.length;
        for (uint256 i = 0; i < batchLength; ++i) {
            require(batchDetails[i].from == owner, IUniPoolRouter.RouterInvalidPermit2From());
            require(batchDetails[i].to != address(0), IUniPoolRouter.RouterZeroAddress());
        }
        PERMIT2.transferFrom(batchDetails);
    }
}
