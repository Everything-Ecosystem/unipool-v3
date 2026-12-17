// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC165Checker } from "@openzeppelin-contracts-5/utils/introspection/ERC165Checker.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLoanTransferCallback } from "../interfaces/IUniPoolPairLoanTransferCallback.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "./UniPoolPairLoanBatch.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Loan ownership transfer and the delegation nonce cancel.
library UniPoolPairTransferLoan {
    /// @notice Transfers loan ownership to `to`, invoking {IUniPoolPairLoanTransferCallback} when `to` supports it;
    /// the actor — the caller, or a delegation's signer — must be the owner.
    /// @dev `to` receives the loan WITHOUT consenting — any address can unexpectedly become a loan owner (e.g. a
    /// bot auto-repaying all loans it owns could be forced to repay a loan it did not open).
    /// @param loanId The loan to transfer.
    /// @param to The new owner.
    /// @param batch The loan's batch detail, updated in place.
    /// @param settled Whether a same-block re-run of the entry preamble would change nothing (skips it).
    /// @return batch_ The batch's detail after the transfer.
    /// @return movedBatch_ The detail of the loan's own record when it left a batch of several, else empty.
    function transferLoan(LoanId loanId, address to, bytes memory batch, bool settled)
        external
        returns (bytes memory batch_, bytes memory movedBatch_)
    {
        Utils._requireNotPaused(Constants.PAUSE_TRANSFER_LOAN);
        // a zero owner strands the loan — owner-gated actions become unreachable and no delegation can recover to
        // address(0); {UniPoolPairBorrow._borrowGate} guards this at borrow time
        require(to != address(0), IUniPoolPairCore.UniPoolPairZeroAddress());

        // settle FIRST, fenced: the active-loan check below reads `tickVersion`, and a parked walk leaves the due ticks
        // above its stop unbumped — without the fence a due loan could be handed to a new owner; a settled preamble
        // parked nothing
        if (!settled) Liquidate.stabilizeEntryFenced(true);

        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (LoanInfo memory loan, uint256 index) = LoanBatch._load(s, batch, loanId);
        address prevOwner = loan.owner;
        // an absent record (never opened, or repaid in full and deleted) is all-zero: its stamp compares against
        // tick 0 of the token1 grid and no actor is zero, so neither check below can name the condition — guard it
        // first, as {UniPoolPairRepay.repay} does
        require(prevOwner != address(0), IUniPoolPairCore.UniPoolPairLoanNotFound());

        require(
            loan.tickVersion == (loan.isToken0 ? s.token0 : s.token1).tickVersion[loan.tick],
            IUniPoolPairCore.UniPoolPairLoanLiquidated()
        );

        require(prevOwner == Utils._actor(), IUniPoolPairCore.UniPoolPairUnauthorized());

        loan.owner = to;
        movedBatch_ = _rehome(s, batch, index, loan, loanId);
        batch_ = batch;
        emit IUniPoolPairCore.LoanOwnershipTransferred(loanId, prevOwner, to);
        State.emitSync();

        if (ERC165Checker.supportsInterface(to, type(IUniPoolPairLoanTransferCallback).interfaceId)) {
            IUniPoolPairLoanTransferCallback(to).uniPoolPairLoanTransferCallback(loanId, prevOwner);
        }
    }

    /// @notice Writes the loan under its new owner: in place when it is its record's only loan, else moved out of
    /// the batch into a record of its own, keyed by its id with {UniPoolPairLoanBatch.SPLIT}.
    /// @param s The pair's main storage.
    /// @param batch The source detail, updated in place.
    /// @param index The loan's entry in the source detail.
    /// @param loan The loan, its new owner set.
    /// @param loanId The loan.
    /// @return moved_ The detail of the loan's own record when it left a batch of several, else empty.
    function _rehome(
        IUniPoolPairCore.Storage storage s,
        bytes memory batch,
        uint256 index,
        LoanInfo memory loan,
        LoanId loanId
    ) private returns (bytes memory moved_) {
        if (LoanBatch._count(batch) == 1) {
            LoanBatch._setOwner(batch, loan.owner, loan.isToken0);
            LoanBatch._store(s, batch);
            return moved_;
        }
        LoanBatch._close(batch, index);
        LoanBatch._store(s, batch);
        uint256 key = LoanId.unwrap(loanId) | LoanBatch.SPLIT;
        // a loan leaves a batch of several once: its own record is written here, then only rewritten in place
        require(s.loanBatch[key] == 0, IUniPoolPairCore.UniPoolPairLoanBatchMismatch());
        moved_ = LoanBatch._new(key, loan.owner, loan.isToken0, 1);
        LoanBatch._set(moved_, 0, loan);
        s.loanBatch[key] = keccak256(moved_);
    }

    /// @notice Retires delegation nonces of the caller: every bit of `mask` in word `wordPos` — the cancel
    /// primitive for an outstanding {Delegation}, one-shot or reusable.
    /// @param wordPos The 256-nonce word (`nonce >> 8`).
    /// @param mask The bits to set (`1 << (nonce & 0xff)` per nonce).
    function invalidateNonces(uint256 wordPos, uint256 mask) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.nonceBitmap[msg.sender][wordPos] |= mask;
        emit IUniPoolPairCore.NoncesInvalidated(msg.sender, wordPos, mask);
    }
}
