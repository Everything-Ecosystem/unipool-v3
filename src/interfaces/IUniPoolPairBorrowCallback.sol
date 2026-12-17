// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

/**
 * @title Borrow Payment Callback
 * @notice Implemented by `UniPoolPair` users to transfer collateral during a `borrow` or a `moveLoanTick` top-up.
 * @dev The contract must report this interface through ERC-165; otherwise the pair never calls it and pulls the
 * collateral plus the loan fee from the caller with `transferFrom` instead.
 */
interface IUniPoolPairBorrowCallback is IERC165 {
    /**
     * @notice Triggered by the `UniPoolPair` to pull a loan's collateral: a `borrow`, or a `moveLoanTick` top-up.
     * @dev Implementations must ensure that the `msg.sender` is the `UniPoolPair` contract for security purposes.
     * Runs after every loan write: views show the debt, the collateral escrow and the loan fee booked; balances do not
     * show the collateral yet, and the borrowed tokens have not left.
     * @param token The address of the ERC20 token to be transferred.
     * @param amount The amount of tokens to transfer to the `to` address.
     * @param to The recipient's address for the `amount`.
     * @param loanFee The amount of the fee, to be transferred to the `feeTo` address (zero for a move's top-up).
     * @param feeTo The recipient's address for the `loanFee`.
     * @param data Arbitrary data forwarded from the original caller of `borrow` or `moveLoanTick`.
     */
    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata data
    ) external;
}
