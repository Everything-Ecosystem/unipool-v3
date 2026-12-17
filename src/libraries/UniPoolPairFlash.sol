// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";

import "../UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/**
 * @title UniPool native pair flashloan (own-reserve, zero-fee)
 * @notice Lends the pair's full physical `balanceOf` of one token for one call. Atomicity (repaid-or-revert) protects
 * every senior claim regardless of how much is lent — the standard Aave/Morpho bound.
 * @dev CALLER-IS-BORROWER (Morpho): {flashLoan} has NO `receiver` argument — the loan and the callback both target
 * `msg.sender`, so the callback can never be pointed at a third party and the ERC-3156 confused-deputy is impossible
 * by construction (hence no magic-return handshake; the bespoke {IUniPoolFlashBorrower.onUniPoolFlashLoan} name follows
 * the Morpho/Uniswap opt-in convention). Repayment is a PULL: the pair `transferFrom`s exactly `amount + fee` from the
 * borrower, so no ambient inflow (a re-entered repay's principal, a swap's retained fee) can spoof it, and an
 * exact-delta check around the pull rejects a fee-on-transfer / short-paying token (the same guard every other inbound
 * path carries). The flash makes no solvency assertion of its own (proven by {UniPoolPairFlashSolvencyInvariant}).
 *
 * The callback runs WITHOUT the pair's coarse `nonReentrant` guard, so it MAY re-enter swap/borrow/repay/lend on THIS
 * pair (native composition, not just cross-pair), unless the flash itself was taken inside another of this pair's
 * callbacks, whose held guard it inherits. Same-pair re-entry is safe by construction: (1) the outstanding
 * principal is recorded in {UniPoolPairUtils._setFlashOutstanding} and added back by every state-derived `balanceOf`
 * read in {UniPoolPairClaim}, so a flash moves NO gate across a decision boundary — a lent-out principal that is
 * repaid-or-revert inside this frame is not a deficit and must not read as one; (2) every callback-bearing op keeps
 * its OWN `nonReentrant`, so a nested double-count reverts; (3) the {FLASH_ACTIVE_TSLOT} transient self-lock forbids
 * a NESTED flash — the one same-pair re-entry still blocked. Only standard exact-transfer, non-rebasing ERC-20s are
 * supported (as everywhere in the pair), and that support boundary is load-bearing HERE: the outstanding record is
 * cleared AFTER the closing pull, so for the width of that pull the principal counts twice (returned balance plus
 * still-posted record). Inert for a standard ERC-20 — the window's only executable read is a STATICCALL `balanceOf`
 * — but onboarding a token that yields control inside `transferFrom` requires clearing the record BEFORE the pull.
 *
 * {maxFlashLoan} deliberately keeps the RAW `balanceOf` read: it bounds what can physically leave the pair, which is
 * the present balance, not the flash-adjusted backing.
 */
library UniPoolPairFlash {
    using SafeERC20 for IERC20;

    /// @dev keccak256("unipool-v3.transient.flash-active") — transient self-lock forbidding a NESTED flash on this
    /// pair. EIP-1153: zero at tx start, rolled back with the frame, so a reverted flash re-opens it and a later
    /// SEQUENTIAL (non-nested) flash in the same tx still runs. The only same-pair re-entry the flash blocks.
    bytes32 private constant FLASH_ACTIVE_TSLOT = 0x1e631b97f1013bf7214b3052894f3ce8d24778f7eed5c01e03b53977d745b2e9;

    /// @notice Resolves the token side, reverting {UniPoolPairFlashInvalidToken} if `token` is neither pair token.
    /// @param s The pair's main storage.
    /// @param token The token to look up.
    /// @return side_ Storage pointer to the matching token side.
    function _sideOf(IUniPoolPairCore.Storage storage s, address token)
        private
        view
        returns (TokenStorage storage side_)
    {
        if (token == address(s.token0.tokenAddress)) return s.token0;
        if (token == address(s.token1.tokenAddress)) return s.token1;
        revert IUniPoolPairCore.UniPoolPairFlashInvalidToken();
    }

    /// @notice `maxFlashLoan(token)` — the pair's full physical `balanceOf` of `token` (0 for an unknown token, and
    /// while `PAUSE_FLASH_LOAN` is set), NOT netted against senior floors and never `pricingReserve`: atomicity
    /// (repaid-or-revert) lets it safely lend all of it — the standard EIP-3156 / Aave / Morpho bound.
    /// @param token The token to flash.
    /// @return max_ The full physical balance, or 0.
    function maxFlashLoan(address token) external view returns (uint256 max_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (token != address(s.token0.tokenAddress) && token != address(s.token1.tokenAddress)) return 0;
        if (s.pausedMask & Constants.PAUSE_FLASH_LOAN != 0) return 0;
        max_ = IERC20(token).balanceOf(address(this));
    }

    /// @notice `flashFee(token, amount)` — always 0 for a known token (own-reserve, Morpho parity); reverts on an
    /// unknown token.
    /// @param token The token to flash.
    /// @param amount The amount to flash; the fee does not depend on it.
    /// @return fee_ The flash fee (0).
    function flashFee(address token, uint256 amount) external view returns (uint256 fee_) {
        // reads the unused `amount` without adding bytecode, as OpenZeppelin's ERC20FlashMint does
        amount;
        _sideOf(Utils._getMainStorage(), token); // reverts {UniPoolPairFlashInvalidToken} on an unknown token
        return 0;
    }

    /// @notice The flash body: out to `msg.sender`, callback, PULL `amount + fee` back. No coarse guard (the callback
    /// may compose on this pair); the transient self-lock forbids a nested flash. See the contract @dev for the model.
    /// @param token The token to flash.
    /// @param amount The amount to flash.
    /// @param data Opaque data forwarded to the callback.
    function flashLoan(address token, uint256 amount, bytes calldata data) external {
        Utils._requireNotPaused(Constants.PAUSE_FLASH_LOAN);
        IERC20 tok = _sideOf(Utils._getMainStorage(), token).tokenAddress; // reverts {UniPoolPairFlashInvalidToken}

        // forbid a NESTED flash on this pair (reverts {UniPoolPairFlashNested}); released on the success path below.
        _acquireFlashLock();

        // 0 today; threaded through the callback/pull/event so a future fee is a value change, not an ABI break.
        uint256 fee = 0;

        // out to `msg.sender`, callback, then PULL `amount + fee` back. `safeTransfer` reverts if `amount` exceeds
        // the balance; the closing pull is `transferFrom` from the borrower, so no ambient inflow can spoof it.
        // the outstanding principal is repaid-or-revert within THIS frame, so the pair's balanceOf-derived gates
        // must value it as present — a flash is not a deficit and must not read as one
        Utils._setFlashOutstanding(token, amount);
        tok.safeTransfer(msg.sender, amount);
        IUniPoolFlashBorrower(msg.sender).onUniPoolFlashLoan(token, amount, fee, data);
        // exact-delta on the PULL leg only (fee-on-transfer / short-pay guard, same as every other inbound path); the
        // callback may legitimately move this token's balance on this pair, so the frame-level balance is no invariant
        uint256 balanceBeforePull = tok.balanceOf(address(this));
        tok.safeTransferFrom(msg.sender, address(this), amount + fee);
        require(
            Utils._receivedExactly(tok, balanceBeforePull, amount + fee),
            IUniPoolPairCore.UniPoolPairInsufficientPayment()
        );
        Utils._setFlashOutstanding(address(0), 0);

        _releaseFlashLock();

        emit IUniPoolPairCore.FlashLoan(msg.sender, token, amount, fee);
    }

    /// @notice Acquires the transient flash self-lock; reverts {UniPoolPairFlashNested} if a flash is already active
    /// on this pair. In its own frame so {flashLoan} stays off stack-too-deep.
    function _acquireFlashLock() private {
        uint256 active;
        assembly ("memory-safe") {
            active := tload(FLASH_ACTIVE_TSLOT)
        }
        require(active == 0, IUniPoolPairCore.UniPoolPairFlashNested());
        assembly ("memory-safe") {
            tstore(FLASH_ACTIVE_TSLOT, 1)
        }
    }

    /// @notice Releases the transient flash self-lock on the success path (a revert rolls the slot back with the
    /// frame, so a reverted flash also re-opens it).
    function _releaseFlashLock() private {
        assembly ("memory-safe") {
            tstore(FLASH_ACTIVE_TSLOT, 0)
        }
    }
}
