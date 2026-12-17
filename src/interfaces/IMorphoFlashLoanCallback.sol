// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

/**
 * @title IMorphoFlashLoanCallback
 * @notice Callback invoked by Morpho Blue during a flashloan after sending the borrowed assets.
 * @dev The implementer must approve `msg.sender` (the Morpho contract) for at least `assets` of the borrowed token
 * before this function returns. Morpho will pull repayment via `safeTransferFrom` immediately after. Unlike
 * {IUniPoolFlashBorrower}, the callback carries neither the token nor a fee: Morpho Blue charges none, so the
 * repayment is `assets`, and an implementer that must bind the callback to the loan it asked for carries the token
 * and the amount in `data`.
 */
interface IMorphoFlashLoanCallback {
    /**
     * @notice Called by Morpho during a flashloan after transferring `assets` of the borrowed token to the borrower.
     * @param assets The amount of the asset borrowed.
     * @param data Arbitrary data forwarded from the originating `flashLoan` call.
     */
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external;
}
