// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity >=0.8.0;

/**
 * @title UniPool flash-borrower callback (Morpho-style: the caller IS the borrower)
 * @notice Receiver of a native UniPool pair flashloan. {IUniPoolPairCore.flashLoan} has NO `receiver` argument — the
 * pair sends `amount` to `msg.sender`, calls {onUniPoolFlashLoan} on it, then PULLS `amount + fee` back, so the
 * callback can never be pointed at a third party (the ERC-3156 confused-deputy is impossible by construction) and no
 * magic-return handshake is needed. The callback may compose freely on the source pair when the flash is entered
 * with the pair's reentrancy guard clear (see {UniPoolPairFlash}).
 */
interface IUniPoolFlashBorrower {
    /**
     * @notice Handle a flashloan from a UniPool pair. Invoked on the address that called `flashLoan`.
     * @dev MUST leave `amount + fee` of `token` allowance-approved to the source pair (`msg.sender`) by the time this
     * returns, so the pair's `transferFrom` pull succeeds — otherwise the whole call reverts.
     * @param token The loaned token (one of the pair's two tokens).
     * @param amount The loaned amount.
     * @param fee The additional amount to repay on top of `amount` (0 on a zero-fee source).
     * @param data Opaque data forwarded from the `flashLoan` call.
     */
    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata data) external;
}
