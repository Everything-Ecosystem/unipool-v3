// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

/**
 * @title Repayment Callback
 * @notice Interface implemented by users of the `UniPoolPair` contract to transfer the repayment (the borrowed
 * token, principal plus interest) during a `repay`.
 * @dev The contract must report this interface through ERC-165; otherwise the pair never calls it and pulls the
 * repayment from the caller with `transferFrom` instead.
 */
interface IUniPoolPairRepayCallback is IERC165 {
    /**
     * @notice Triggered by the `UniPoolPair` to retrieve the amount to repay for a loan during the `repay` action.
     * @dev Implementations must ensure that the `msg.sender` is the `UniPoolPair` contract for security purposes.
     * Runs after the debt write-off: views show the loan repaid and its collateral released; balances show neither the
     * repayment nor the collateral payout, and a lent re-home or front advance is booked after it.
     * @param token The address of the ERC20 token to be transferred.
     * @param amount The amount of tokens to transfer.
     * @param to The recipient's address.
     * @param data Arbitrary data forwarded from the original caller of `repay`.
     */
    function uniPoolPairRepayCallback(IERC20 token, uint256 amount, address to, bytes calldata data) external;
}
