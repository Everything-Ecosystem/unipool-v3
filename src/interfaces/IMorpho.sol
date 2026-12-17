// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

/**
 * @title IMorpho
 * @notice Minimal interface for Morpho Blue's flashloan API.
 * @dev Morpho Blue charges no fee on flashloans. Repayment is pulled by Morpho via `safeTransferFrom` after the
 * callback returns, so the borrower must leave an allowance of at least `assets` to Morpho before returning.
 */
interface IMorpho {
    /**
     * @notice Flash-loans `assets` of `token` to the caller and invokes `onMorphoFlashLoan` on `msg.sender`.
     * @param token The address of the asset to borrow.
     * @param assets The amount to borrow.
     * @param data Arbitrary data forwarded to the callback.
     */
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}
