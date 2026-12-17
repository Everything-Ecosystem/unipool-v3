// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ACC_SCALE, RAY } from "./UniPoolConstants.sol";

/// @title Pure math for the execution-tick fill accumulator (limit orders).
/// @notice A per-tick exec bucket fills all resting objects pro-rata in O(1) via one multiplicative
/// `remainingFactor` (RAY), mirroring the loan interest-multiplier pattern; a member registers the norm
/// `quantity · RAY / entryFactor` on its bucket's pool and rests on `norm · remainingFactor / RAY`, so its
/// `entryFactor` cancels depletion that predates its join. A factor under {RESCALE_FLOOR} is multiplied back up by
/// {SCALE_STEP} and every norm floored by it (Liquity's product-sum scale), so a depleted bucket stays fillable.
/// @dev All rounding favors pool solvency (down on credit). `Σ memberResting <= bucketResting` (the members floor
/// one by one what the pool floors once) is what makes partial fills + sub-linear settlement hold; it is the
/// invariant fuzzed in `ExecMath.t.sol`.
library UniPoolPairExecMath {
    using FixedPointMathLib for uint256;

    /// @notice The full-resting factor a fresh bucket starts at.
    /// @return factor_ The 100%-resting factor value (RAY).
    function _fullFactor() internal pure returns (uint256 factor_) {
        factor_ = RAY;
    }

    /// @notice The minimum `entryFactor` a NEW object may adopt when joining a live bucket (`RAY / 1e9 == 1e18`).
    /// @dev safety gate for {_applyFill}'s rounded-zero mass-close: enforced at every join
    /// ({UniPoolPairLimitOrder.placeOrder}), it caps a member's discarded remainder at 1e-18 relative to placement —
    /// without it a large object in a near-consumed bucket could be mass-closed by a 1-wei fill (poisoned tick).
    /// It is also the fill clamp's factor floor ({_residualKeep}): a partial fill never leaves a factor under it.
    uint256 internal constant MIN_ENTRY_FACTOR = RAY / 1e9;

    /// @notice The factor under which a partial fill rescales its bucket ({UniPoolPairClaim.rescaleBucket}).
    uint256 internal constant RESCALE_FLOOR = RAY / SCALE_STEP;

    /// @notice A rescale's step: the factor's multiplier and every norm's divisor.
    uint256 internal constant SCALE_STEP = 1e6;

    /// @notice The scale lag from which every registered norm (`< 2^128 · 1e9 < SCALE_STEP ** 8`) translates to zero.
    uint256 internal constant MAX_SCALE_LAG = 8;

    /// @notice The occupancy tag of a current sub-bucket that registered norm ({UniPoolPairExecVersions}).
    uint8 internal constant SLOT_OPEN = 1;

    /// @notice The occupancy tag of a memberless non-lent sub-bucket a flipping fill consumed whole: an empty slot.
    uint8 internal constant SLOT_DRAINED = 2;

    /// @notice The bit an open non-lent sub-bucket's tag carries once a pot booked: without it `potNorm` is zero.
    uint8 internal constant SLOT_POT = 4;

    /// @notice A pot-only slot's bit: factor RAY, scale 0, custody `potNorm`, unwritten; drained, a zero acc and norm.
    uint8 internal constant SLOT_FRESH = 8;

    /// @notice Normalized contribution of an object joining a bucket whose `remainingFactor` is `entryFactor`.
    /// @param shares The object's placed quantity (yield shares or raw underlying, per bucket leg).
    /// @param entryFactor The bucket's remaining factor (RAY) at the moment the object joins.
    /// @return normShares_ The object's quantity rescaled to the bucket's full-factor (RAY) accumulator space.
    function _normalize(uint256 shares, uint256 entryFactor) internal pure returns (uint256 normShares_) {
        normShares_ = shares.fullMulDiv(RAY, entryFactor);
    }

    /// @notice A member's share of an accumulator advance accrued `lag` rescales after its registration.
    /// @param qty The member's quantity at its current anchor (the one its registered norm is keyed off).
    /// @param entryFactor The bucket's remaining factor (RAY) captured when the member joined.
    /// @param lag The rescales between the member's registration and the advance's scale.
    /// @param accDelta The accumulator advance within that one scale (`ACC_SCALE`-scaled, per unit of norm).
    /// @return accrued_ The member's accrued amount, in the accumulator's own units.
    function _memberAccrual(uint256 qty, uint256 entryFactor, uint256 lag, uint256 accDelta)
        internal
        pure
        returns (uint256 accrued_)
    {
        // round down twice: the divisor sums floored norms, so the unfloored `qty·RAY/entryFactor` would pay every
        // member its norm's fractional residue on top of the advance and the members would outdraw the accrual
        accrued_ = _normAccrual(_translate(_normalize(qty, entryFactor), lag), accDelta);
    }

    /// @notice A registered norm's share of a reward-debt accumulator advance.
    /// @param norm The norm, in the units of the scale the advance accrued at.
    /// @param accDelta The accumulator advance (`ACC_SCALE`-scaled, per unit of norm).
    /// @return accrued_ The norm's accrued amount, in the accumulator's own units.
    function _normAccrual(uint256 norm, uint256 accDelta) internal pure returns (uint256 accrued_) {
        // round down: each accumulator advance floors over a divisor of at least the members' norms
        accrued_ = norm.fullMulDiv(accDelta, ACC_SCALE);
    }

    /// @notice A norm registered `lag` rescales ago, in the bucket's current norm units.
    /// @param norm The norm as registered.
    /// @param lag The rescales since the registration.
    /// @return translated_ The norm floored by {SCALE_STEP} once per rescale; 0 from {MAX_SCALE_LAG} on.
    function _translate(uint256 norm, uint256 lag) internal pure returns (uint256 translated_) {
        if (lag >= MAX_SCALE_LAG) return 0;
        translated_ = norm;
        for (uint256 i; i < lag && translated_ != 0; ++i) {
            // round down: each rescale floors the bucket's aggregate norms by the same step, and
            // `Σ ⌊n/step⌋ <= ⌊Σ n/step⌋` keeps every aggregate at or above its members' translated norms
            translated_ /= SCALE_STEP;
        }
    }

    /// @notice A current-scale norm in the units of a registration `lag` rescales ago, {_translate}'s inverse.
    /// @param norm The norm in the bucket's current units.
    /// @param lag The rescales since the registration.
    /// @return untranslated_ The norm times {SCALE_STEP} once per rescale.
    function _untranslate(uint256 norm, uint256 lag) internal pure returns (uint256 untranslated_) {
        untranslated_ = norm;
        // bounded whatever `lag`: a zero norm stops the loop, a nonzero one overflows (reverts) by the 13th step
        for (uint256 i; i < lag && untranslated_ != 0; ++i) {
            untranslated_ *= SCALE_STEP;
        }
    }

    /// @notice The bucket's current resting shares.
    /// @param normShares The bucket's accumulated normalized quantity (full-factor RAY space).
    /// @param remainingFactor The bucket's current remaining factor (RAY; RAY = untouched, 0 = fully consumed).
    /// @return resting_ The bucket's still-unfilled quantity, in the accumulator's placed units.
    function _bucketResting(uint256 normShares, uint256 remainingFactor) internal pure returns (uint256 resting_) {
        resting_ = normShares.fullMulDiv(remainingFactor, RAY);
    }

    /// @notice One member's current resting on a pool, on the norm its join registered there.
    /// @param qty The member's quantity at its current anchor (yield shares or raw underlying, per bucket leg).
    /// @param entryFactor The bucket's remaining factor (RAY) captured when the member joined.
    /// @param lag The bucket's rescales since the member's registration.
    /// @param remainingFactor The bucket's current remaining factor (RAY).
    /// @return resting_ The member's still-unfilled quantity, in its placed units.
    function _memberResting(uint256 qty, uint256 entryFactor, uint256 lag, uint256 remainingFactor)
        internal
        pure
        returns (uint256 resting_)
    {
        // round down twice: the pool reads `Σ norm · factor`, so a member reading its own floored norm never
        // claims what the pool's reading does not hold
        resting_ = _bucketResting(_translate(_normalize(qty, entryFactor), lag), remainingFactor);
    }

    /// @notice Applies a fill consuming `consume` of the bucket's `resting`; true return = bucket fully consumed.
    /// @param remainingFactor The bucket's current factor.
    /// @param resting The bucket's current resting shares (`_bucketResting(normShares, remainingFactor)`).
    /// @param consume The shares to consume (`≤ resting`).
    /// @return newRemainingFactor_ The post-fill factor (zero if fully consumed).
    /// @return fullyConsumed_ Whether the bucket was fully consumed.
    function _applyFill(uint256 remainingFactor, uint256 resting, uint256 consume)
        internal
        pure
        returns (uint256 newRemainingFactor_, bool fullyConsumed_)
    {
        if (consume >= resting) {
            // fully consumed: the caller bumps the tick version (O(1) mass-close); a fresh bucket reopens at RAY
            return (0, true);
        }
        // round down: the pool never credits more than it received
        newRemainingFactor_ = remainingFactor.fullMulDiv(resting - consume, resting);
        if (newRemainingFactor_ == 0) {
            // a remainder that rounds to a zero factor would be un-claimable: mass-close instead — dust-safe only
            // because every join is gated to {MIN_ENTRY_FACTOR}
            fullyConsumed_ = true;
        }
    }

    /// @notice Smallest residual whose floored post-fill factor stays at or above `floorFactor`; >= resting means
    /// the bucket is all-or-nothing.
    /// @dev Monotone in the floor: one ceiling on the max floor is the max keep.
    /// @param floorFactor The factor floor the post-fill factor must not go under.
    /// @param remainingFactor The bucket's current remaining factor (RAY).
    /// @param resting The bucket's current resting shares.
    /// @return keep_ The residual floor (resting units).
    function _residualKeep(uint256 floorFactor, uint256 remainingFactor, uint256 resting)
        internal
        pure
        returns (uint256 keep_)
    {
        // round up: a floored keep can land the post-fill factor under the floor (poison re-opened, or a factor
        // one rescale step cannot lift back to {RESCALE_FLOOR})
        keep_ = resting.fullMulDivUp(floorFactor, remainingFactor);
    }
}
