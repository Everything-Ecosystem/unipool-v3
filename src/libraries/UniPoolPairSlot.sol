// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import "../UniPoolTypes.sol";
import { ACC_SCALE, RAY } from "./UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "./UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./UniPoolPairExecVersions.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";

/// @title The words of an exec sub-bucket slot that a close repurposes.
/// @notice The only reader and writer of `outputOwed`, `yieldFillAcc`, `filledYieldValue` and the two norm words.
library UniPoolPairSlot {
    using FixedPointMathLib for uint256;

    /// @notice The `filledYieldValue` bit a parked close sets: the pot sits under it, the accumulator in the norm word.
    uint256 internal constant PARKED = 1 << 255;

    /// @notice Whether a custody word carries the tag: the layout every read of the five words follows.
    /// @param word A slot's `filledYieldValue`.
    /// @return parked_ Whether the slot is parked.
    function _parked(uint256 word) private pure returns (bool parked_) {
        parked_ = word & PARKED != 0;
    }

    /// @notice Asserts a custody word is untagged: the slot is at its tick's current version, which no close parked.
    /// @param word A slot's `filledYieldValue`.
    function _assertLive(uint256 word) private pure {
        // a close bumps its slot's version before it parks it, so the current version's slot is never parked
        assert(!_parked(word));
    }

    /// @notice A slot's reserved output pot, on either layout.
    /// @param bucket The sub-bucket slot.
    /// @return pot_ The reserved output the slot's members draw from.
    function _pot(ExecBucket storage bucket) internal view returns (uint256 pot_) {
        uint256 word = bucket.filledYieldValue;
        pot_ = _parked(word) ? word ^ PARKED : bucket.outputOwed;
    }

    /// @notice A slot's reward-debt accumulator, on either layout.
    /// @param bucket The sub-bucket slot.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @return acc_ The accumulator the slot's members settle against.
    function _acc(ExecBucket storage bucket, bool isLent) internal view returns (uint256 acc_) {
        if (!_parked(bucket.filledYieldValue)) return bucket.yieldFillAcc;
        acc_ = isLent ? bucket.orderNormShares : bucket.orderFixedNorm;
    }

    /// @notice A slot's custody mirror, on either layout (0 once parked).
    /// @param bucket The sub-bucket slot.
    /// @return custody_ The custody the slot still mirrors.
    function _custody(ExecBucket storage bucket) internal view returns (uint256 custody_) {
        uint256 word = bucket.filledYieldValue;
        if (!_parked(word)) custody_ = word;
    }

    /// @notice A slot's pot, custody and accumulator, on either layout.
    /// @param bucket The sub-bucket slot.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @return pot_ The reserved output pot.
    /// @return custody_ The custody mirror.
    /// @return acc_ The reward-debt accumulator.
    function _words(ExecBucket storage bucket, bool isLent)
        internal
        view
        returns (uint256 pot_, uint256 custody_, uint256 acc_)
    {
        uint256 word = bucket.filledYieldValue;
        if (!_parked(word)) return (bucket.outputOwed, word, bucket.yieldFillAcc);
        (pot_, acc_) = (word ^ PARKED, isLent ? bucket.orderNormShares : bucket.orderFixedNorm);
    }

    /// @notice TEST SEAM: a slot at any version as its readers see it; no production path reads a closed slot whole.
    /// @param bucket The sub-bucket slot.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @return view_ The slot's words, a parked one resting nothing.
    function _viewForTest(ExecBucket storage bucket, bool isLent) internal view returns (ExecBucket memory view_) {
        view_ = bucket;
        uint256 word = bucket.filledYieldValue;
        if (!_parked(word)) {
            if (!isLent) view_.orderFixedNorm += view_.potNorm;
            return view_;
        }
        (view_.outputOwed, view_.filledYieldValue) = (word ^ PARKED, 0);
        if (isLent) (view_.yieldFillAcc, view_.orderNormShares) = (view_.orderNormShares, 0);
        else (view_.yieldFillAcc, view_.orderFixedNorm) = (view_.orderFixedNorm, 0);
    }

    /// @notice Draws a member's slice out of a slot's pot, on either layout.
    /// @param bucket The sub-bucket slot.
    /// @param amount The slice, at most the pot.
    function _drawPot(ExecBucket storage bucket, uint256 amount) internal {
        uint256 word = bucket.filledYieldValue;
        // SAFETY: the slice is capped at the pot, the bits under the tag
        if (_parked(word)) bucket.filledYieldValue = word - amount;
        else bucket.outputOwed -= amount;
    }

    /// @notice Releases a slot's unowned custody residue and, with no claimant left, its pot residue and tag.
    /// @param inputSide The maker INPUT side (its `orderBalance` carries the custody residue).
    /// @param outputSide The maker OUTPUT side (its `fillClaimsOwed` carries the reserved-output residue).
    /// @param bucket The sub-bucket slot, on either layout.
    /// @param isLent Whether the sub-bucket is the LENT one (its custody also occupies `lentOrderTotal`).
    /// @dev "Release" is a RESERVATION DROP, deliberately, not a {UniPoolPairState._creditReserveInflow} fold. The
    /// tokens never move: dropping the reservation is what makes them free. Folding them into `pricingReserve`
    /// instead would move the curve reserves — and therefore the spot — inside a cancel, which the repeg
    /// non-decrease gate prices against; that is a far larger blast radius than the bounded floor dust this
    /// releases. The dust is left as un-reserved surplus, not as identity backing: on a non-lent sub-bucket the
    /// dropped reservation raises {UniPoolPairClaim._escrowExitPayoutBase}, {UniPoolPairClaim.orderEscrowPayoutBase}
    /// and {UniPoolPairClaim.frontableCeiling} on that side, so the next escrow exit or lent fill there may spend
    /// it as cash toward what it is already owed, and what stays is the admin skim's
    /// ({UniPoolPairClaim.roundingSurplus}); on a LENT sub-bucket the `lentOrderTotal` debit also lowers `sideCap`
    /// (by about `lendBorrowBps·dust/BPS`), so the lent-exit headroom and {UniPoolPairClaim.frontableCeiling} can
    /// fall instead.
    function _releaseResidue(
        TokenStorage storage inputSide,
        TokenStorage storage outputSide,
        ExecBucket storage bucket,
        bool isLent
    ) internal {
        uint256 word = bucket.filledYieldValue;
        bool parked = _parked(word);
        if (!parked && word != 0) {
            bucket.filledYieldValue = 0;
            inputSide.orderBalance = uint128(uint256(inputSide.orderBalance).zeroFloorSub(word));
            if (isLent) inputSide.lentOrderTotal = uint128(uint256(inputSide.lentOrderTotal).zeroFloorSub(word));
        }
        if (bucket.count == 0) {
            uint256 potResidue = parked ? word ^ PARKED : bucket.outputOwed;
            // a parked slot's last claimant leaves no reader of its words: the tagged word is released whole
            if (parked) bucket.filledYieldValue = 0;
            else if (potResidue != 0) bucket.outputOwed = 0;
            if (potResidue != 0) outputSide.fillClaimsOwed = outputSide.fillClaimsOwed.zeroFloorSub(potResidue);
        }
    }

    /// @notice The accumulator advance one fill books on a slot: its kept proceeds per norm the members hold.
    /// @param bucket The filled sub-bucket, at its current version.
    /// @param keptProceeds The fill's proceeds the members keep.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @return advance_ The accumulator advance.
    function _advance(ExecBucket storage bucket, uint256 keptProceeds, bool isLent)
        private
        view
        returns (uint256 advance_)
    {
        // the lent accumulator carries the kept OUTPUT per unit of `orderNormShares` (unchanged by a fill — only the
        // factor moves), never the fill's input value: a pot divided by value at collect paid every fill at the pot's
        // AVERAGE proceeds-per-value, so a fee change between two fills moved the claims of the makers filled before
        // it. A landed lent fill has resting shares, so the norm is nonzero. round DOWN, like the dead leg: a ceil is
        // worth up to `orderNormShares / RAY` OUTPUT units per fill to the members, and a member registered at a
        // depleted factor carries a norm up to `RAY / MIN_ENTRY_FACTOR` times its shares — on a coarse-decimal output
        // token that ceil was a claim on the co-members' unsettled output, drawn at every dust fill. Floored, Σ member
        // draws never exceeds the accrued output; the sub-unit each fill leaves stays in the pot until its release as
        // ownerless surplus ({_releaseResidue})
        if (isLent) return keptProceeds.fullMulDiv(ACC_SCALE, bucket.orderNormShares);
        // the pot's norm leaves the plain divisor exactly as its tranche left the numerator
        // ({UniPoolPairFlip.flipOnFill}); round down: Σ member draws telescopes under the accrued pot
        uint256 plainNorm = bucket.orderFixedNorm;
        if (plainNorm != 0 && keptProceeds != 0) advance_ = keptProceeds.fullMulDiv(ACC_SCALE, plainNorm);
    }

    /// @notice Books a fill that leaves its slot at its version: custody, pot and accumulator move in place.
    /// @param bucket The filled sub-bucket, at its current version.
    /// @param keptProceeds The fill's proceeds the members keep.
    /// @param custodyDebit The fill's `orderBalance` debit.
    /// @param isLent Whether it is the LENT sub-bucket.
    function _bookFill(ExecBucket storage bucket, uint256 keptProceeds, uint256 custodyDebit, bool isLent) internal {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        bucket.filledYieldValue = word.zeroFloorSub(custodyDebit);
        bucket.outputOwed += keptProceeds;
        uint256 advance = _advance(bucket, keptProceeds, isLent);
        if (isLent || advance != 0) bucket.yieldFillAcc += advance;
    }

    /// @notice Writes a FRESH slot's custody, its pot norm less `custodyDebit`, over its unwritten word.
    /// @param bucket The FRESH non-lent sub-bucket at its tick's current version, never parked.
    /// @param custodyDebit The `orderBalance` debit of the fill that writes it (0 ahead of a join).
    function _writeFreshCustody(ExecBucket storage bucket, uint256 custodyDebit) internal {
        _assertLive(bucket.filledYieldValue);
        bucket.filledYieldValue = bucket.potNorm.zeroFloorSub(custodyDebit);
    }

    /// @notice Closes a slot a fill consumes whole: books the fill as {_bookFill}, then parks its pot and accumulator.
    /// @param inputSide The maker INPUT side (its `orderBalance` carries a non-lent slot's custody residue).
    /// @param outputSide The maker OUTPUT side (its `fillClaimsOwed` carries a memberless slot's pot).
    /// @param bucket The sub-bucket consumed whole, its version bumped by the caller.
    /// @param keptProceeds The closing fill's proceeds the members keep.
    /// @param custodyDebit The closing fill's `orderBalance` debit.
    /// @param isLent Whether it is the LENT sub-bucket.
    function _close(
        TokenStorage storage inputSide,
        TokenStorage storage outputSide,
        ExecBucket storage bucket,
        uint256 keptProceeds,
        uint256 custodyDebit,
        bool isLent
    ) internal {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        uint256 potBefore = bucket.outputOwed;
        uint256 accBefore = bucket.yieldFillAcc;
        uint256 pot = potBefore + keptProceeds;
        uint256 acc = accBefore + _advance(bucket, keptProceeds, isLent);
        bool claimants = true;
        if (!isLent) {
            uint256 custodyResidue = word.zeroFloorSub(custodyDebit);
            if (custodyResidue != 0) {
                inputSide.orderBalance = uint128(uint256(inputSide.orderBalance).zeroFloorSub(custodyResidue));
            }
            if (bucket.count == 0) {
                claimants = false;
                if (pot != 0) outputSide.fillClaimsOwed = outputSide.fillClaimsOwed.zeroFloorSub(pot);
                pot = 0;
            }
        }
        if (!claimants || pot >= PARKED) {
            // no claimant to park for, or a pot the tag cannot sit above: the slot keeps the live layout
            bucket.filledYieldValue = 0;
            if (pot != potBefore) bucket.outputOwed = pot;
            if (acc != accBefore) bucket.yieldFillAcc = acc;
            return;
        }
        // ORDERING: the live words are cleared after they were read, so no reader finds the pot or the accumulator
        // in two places
        bucket.filledYieldValue = pot | PARKED;
        if (isLent) bucket.orderNormShares = acc;
        else bucket.orderFixedNorm = acc;
        if (potBefore != 0) bucket.outputOwed = 0;
        if (accBefore != 0) bucket.yieldFillAcc = 0;
    }

    /// @notice Books a drain as {_bookFill} then {_releaseResidue} would, its custody word left stale for the reopen.
    /// @param inputSide The maker INPUT side (its `orderBalance` carries the custody residue).
    /// @param outputSide The maker OUTPUT side (its `fillClaimsOwed` carries the pot residue).
    /// @param bucket The memberless non-lent sub-bucket consumed whole, at its current version.
    /// @param keptProceeds The draining fill's proceeds the plain norm keeps.
    /// @param custodyDebit The draining fill's `orderBalance` debit.
    /// @param fresh Whether its tag carries {UniPoolPairExecMath.SLOT_FRESH}: its custody is its pot norm.
    function _drain(
        TokenStorage storage inputSide,
        TokenStorage storage outputSide,
        ExecBucket storage bucket,
        uint256 keptProceeds,
        uint256 custodyDebit,
        bool fresh
    ) internal {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        // a FRESH slot's custody is its pot norm, and it holds no plain norm, pot or accumulator to book or release
        if (fresh) word = bucket.potNorm;
        uint256 residue = word.zeroFloorSub(custodyDebit);
        if (residue != 0) inputSide.orderBalance = uint128(uint256(inputSide.orderBalance).zeroFloorSub(residue));
        if (fresh) return;
        uint256 advance = _advance(bucket, keptProceeds, false);
        if (advance != 0) bucket.yieldFillAcc += advance;
        uint256 owed = bucket.outputOwed;
        if (owed != 0) bucket.outputOwed = 0;
        uint256 potResidue = owed + keptProceeds;
        if (potResidue != 0) outputSide.fillClaimsOwed = outputSide.fillClaimsOwed.zeroFloorSub(potResidue);
    }

    /// @notice A slot's norm on its leg, read by the fill and quote math on the slot its tick's version points at.
    /// @param bucket The sub-bucket at its tick's current version (never parked: no tag check on the quote path).
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @param hasPot Whether its tag carries the pot bit (a non-lent one without it has a zero `potNorm`).
    /// @return norm_ The registered norm (`orderNormShares` lent, `orderFixedNorm + potNorm` non-lent).
    function _liveNorm(ExecBucket storage bucket, bool isLent, bool hasPot) internal view returns (uint256 norm_) {
        if (isLent) return bucket.orderNormShares;
        norm_ = hasPot ? bucket.orderFixedNorm + bucket.potNorm : bucket.orderFixedNorm;
    }

    /// @notice Registers a join or a pot booking on a slot at its current version: its custody and its norm.
    /// @param bucket The sub-bucket at its tick's current version, never parked.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @param drained Whether the slot reopens from a drain in place (its stale norm, accumulator, custody replaced).
    /// @param custody The raw custody joining.
    /// @param norm The norm joining.
    function _join(ExecBucket storage bucket, bool isLent, bool drained, uint256 custody, uint256 norm) internal {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        if (drained && bucket.yieldFillAcc != 0) bucket.yieldFillAcc = 0;
        // a drained slot's custody word is stale ({_drain}): overwritten, never added to
        bucket.filledYieldValue = drained ? custody : word + custody;
        if (isLent) bucket.orderNormShares += norm;
        else bucket.orderFixedNorm = drained ? norm : bucket.orderFixedNorm + norm;
    }

    /// @notice Registers a pot booking on a slot at its current version: its custody; `potNorm` holds its norm.
    /// @param bucket The non-lent sub-bucket at its tick's current version, never parked.
    /// @param custody The raw custody joining.
    function _joinPot(ExecBucket storage bucket, uint256 custody) internal {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        bucket.filledYieldValue = word + custody;
    }

    /// @notice Zeroes a drained slot's stale accumulator and plain norm as a FRESH pot booking reopens it.
    /// @param bucket The drained non-lent sub-bucket at its tick's current version.
    function _clearDrained(ExecBucket storage bucket) internal {
        if (bucket.yieldFillAcc != 0) bucket.yieldFillAcc = 0;
        if (bucket.orderFixedNorm != 0) bucket.orderFixedNorm = 0;
    }

    /// @notice Removes an exit's norm and custody from a slot at its current version.
    /// @param bucket The sub-bucket at its tick's current version, never parked.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @param norm The registered norm leaving.
    /// @param custody The raw custody leaving.
    function _leave(ExecBucket storage bucket, bool isLent, uint256 norm, uint256 custody) internal {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        if (isLent) bucket.orderNormShares = bucket.orderNormShares.zeroFloorSub(norm);
        else bucket.orderFixedNorm = bucket.orderFixedNorm.zeroFloorSub(norm);
        bucket.filledYieldValue = word.zeroFloorSub(custody);
    }

    /// @notice Removes a pot redemption's custody from a slot at its current version; `potNorm` holds its norm.
    /// @param bucket The non-lent sub-bucket at its tick's current version, never parked.
    /// @param custody The raw custody leaving.
    function _leavePot(ExecBucket storage bucket, uint256 custody) internal {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        bucket.filledYieldValue = word.zeroFloorSub(custody);
    }

    /// @notice Zeroes the norm of an emptied slot's leg (its total reset).
    /// @param bucket The emptied sub-bucket at its tick's current version, never parked.
    /// @param isLent Whether it is the LENT sub-bucket.
    function _clearNorm(ExecBucket storage bucket, bool isLent) internal {
        _assertLive(bucket.filledYieldValue);
        if (isLent) bucket.orderNormShares = 0;
        else bucket.orderFixedNorm = 0;
    }

    /// @notice Asserts a slot's custody word is untagged, as every write of a live slot's words does.
    /// @param bucket The sub-bucket at its tick's current version, never parked.
    function _assertLiveSlot(ExecBucket storage bucket) internal view {
        _assertLive(bucket.filledYieldValue);
    }

    /// @notice Floors a rescaled slot's norms by {UniPoolPairExecMath.SCALE_STEP} and reports them on the event.
    /// @param bucket The rescaled sub-bucket at its tick's current version, never parked.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @param d The rescale event's data, its norm fields written.
    function _rescaleNorms(ExecBucket storage bucket, bool isLent, ExecBucketRescaledData memory d) internal {
        _assertLive(bucket.filledYieldValue);
        // round down: an aggregate floored by the step stays at or above the sum of its members' floored norms
        if (isLent) {
            d.orderNormShares = bucket.orderNormShares / ExecMath.SCALE_STEP;
            d.orderYieldPrincipalNorm = bucket.orderYieldPrincipalNorm / ExecMath.SCALE_STEP;
            bucket.orderNormShares = d.orderNormShares;
            bucket.orderYieldPrincipalNorm = d.orderYieldPrincipalNorm;
        } else {
            uint256 potNorm = bucket.potNorm;
            // the total floors whole, so the plain part keeps the unit the two floors of its parts would drop
            d.orderFixedNorm = (bucket.orderFixedNorm + potNorm) / ExecMath.SCALE_STEP;
            d.potNorm = potNorm / ExecMath.SCALE_STEP;
            bucket.orderFixedNorm = d.orderFixedNorm - d.potNorm;
            bucket.potNorm = d.potNorm;
        }
    }

    /// @notice Writes a slot's pot, custody, accumulator and norm into its {ExecBucketData} snapshot.
    /// @param bucket The sub-bucket at its tick's current version, never parked.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @param d The snapshot, its word fields written.
    function _bucketData(ExecBucket storage bucket, bool isLent, ExecBucketData memory d) internal view {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        (d.outputOwed, d.filledYieldValue, d.yieldFillAcc) = (bucket.outputOwed, word, bucket.yieldFillAcc);
        if (isLent) {
            d.orderNormShares = bucket.orderNormShares;
        } else {
            d.orderFixedNorm = bucket.orderFixedNorm + bucket.potNorm;
            d.fixedOutputOwed = d.outputOwed;
        }
    }

    /// @notice Writes a joined slot's custody and norm into its {OrderPlacedData}.
    /// @param bucket The joined sub-bucket at its tick's current version, never parked.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @param hasPot Whether its tag carries the pot bit.
    /// @param d The placement event's data, its word fields written.
    function _placedData(ExecBucket storage bucket, bool isLent, bool hasPot, OrderPlacedData memory d) internal view {
        uint256 word = bucket.filledYieldValue;
        _assertLive(word);
        if (isLent) d.orderNormShares = bucket.orderNormShares;
        else d.orderFixedNorm = _liveNorm(bucket, false, hasPot);
        d.filledYieldValue = word;
    }

    /// @notice A tick's current-version sub-bucket as the getters report it (drained it reads empty, FRESH by its tag).
    /// @param side The sub-bucket's token side.
    /// @param tick The exec tick.
    /// @param isLent Whether to read the LENT sub-bucket.
    /// @return view_ The sub-bucket's words.
    function _currentView(TokenStorage storage side, int24 tick, bool isLent)
        internal
        view
        returns (ExecBucket memory view_)
    {
        (uint232 version, uint8 tag) = ExecVersions._read(side, tick, isLent);
        if (isLent) {
            view_ = side.execTick[Ticks._calcTickId(tick, version)];
        } else if (tag & ExecMath.SLOT_DRAINED == 0) {
            view_ = side.execTickDead[Ticks._calcTickId(tick, version)];
            if (tag & ExecMath.SLOT_FRESH != 0) {
                _assertLive(view_.filledYieldValue);
                // SAFETY: RAY < 2^128
                // forge-lint: disable-next-line(unsafe-typecast)
                (view_.remainingFactor, view_.scale) = (view_.potNorm != 0 ? uint128(RAY) : 0, 0);
                view_.filledYieldValue = view_.potNorm;
            }
            view_.orderFixedNorm += view_.potNorm;
        }
        _assertLive(view_.filledYieldValue);
    }
}
