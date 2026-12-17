// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { CUT_FRACTION_SCALE, PIPS, RAY } from "./UniPoolConstants.sol";

/// @title Pure lending-ledger math for the V3 per-token supply index (interest accrues off the price).
/// @notice Share ↔ underlying conversion, O(1) supply-index accrual, O(1) scaled-debt accumulator, and the LP claim
/// decomposition. `L` is MONOTONE UP-ONLY — losses
/// are written down on `reserveShares` in {UniPoolPairLiquidate}, never as an `L` haircut.
/// @dev ROUNDING DOCTRINE — stated as an INEQUALITY, because an equality invites the wrong repair.
///
/// The rule every share credit must satisfy:
///
///     _toUnderlying(shares_credited, L)  <=  raw the pool physically holds for them
///
/// It is one-sided on purpose. Under-crediting is safe (the pool holds more than it owes); over-crediting is
/// not, at any size, because `L` is monotone up-only and the gap rides it. A share mint is therefore ALWAYS a
/// DOWN conversion — no exception for an amount the protocol derived rather than the caller offered. Debt owed
/// TO the pool rounds UP.
///
/// The trap to avoid: framing the rule as an equality ("book the shares' exact image") and reaching it, on a derived
/// collateral minimum that cannot be lowered, by rounding the MINT up. Both moves reach equality; only one preserves
/// the inequality. There is deliberately no share-MINT helper that rounds up —
/// such a mint has no legitimate caller.
///
/// The two UP conversions that DO exist are named for their direction, because the arithmetic is shared and only
/// the sign against the pool differs: {_priceOfShares} is what a caller PAYS for shares it names (ERC-4626
/// `mint`), and {_sharesToBurnFor} is what a caller BURNS to be paid an amount it names (`withdraw`). Both charge
/// the user. Neither may be used to value a claim — {_toUnderlying} is the only valuation.
///
/// Consequence, and it is the protocol's public trade-off: a depositor whose offer is not a whole multiple of
/// the share price forfeits the remainder, bounded by ONE share (`L/RAY` raw units). It stays in the pair as
/// un-reserved backing that no ledger claims, until the admin skim ({UniPoolPairSurplus}) sends it out. Aave books
/// the identical trade (`TokenMath`: "rounding … in favor of the protocol"; their own `test_supplyShouldRoundDown`
/// asserts the depositor's loss).
///
/// All functions are pure; `L` starts at RAY and only grows (never zero). RAY = 1e27, BPS = 1e4.
library UniPoolPairSupplyIndex {
    using FixedPointMathLib for uint256;

    /* ─────────────────────────── share ↔ underlying
    ─────────────────────────── */

    /// @notice `shares · L / RAY`, rounded DOWN — a credit: the pool never owes more than it can back.
    /// @param shares The supply-share amount to value.
    /// @param L The side's supply index (RAY).
    /// @return underlying_ The underlying the shares redeem for at index `L`.
    function _toUnderlying(uint256 shares, uint256 L) internal pure returns (uint256 underlying_) {
        underlying_ = shares.fullMulDiv(L, RAY);
    }

    /// @notice `amount · RAY / L`, rounded DOWN — a depositor never receives shares worth more than it put in.
    /// @param amount The underlying to convert (raw token units).
    /// @param L The side's supply index (RAY).
    /// @return shares_ The supply shares `amount` is worth at index `L`.
    function _toShares(uint256 amount, uint256 L) internal pure returns (uint256 shares_) {
        shares_ = amount.fullMulDiv(RAY, L);
    }

    /// @notice `shares · L / RAY`, rounded UP — the PRICE of `shares`, charged to a caller who names the shares.
    /// @dev The ERC-4626 `mint` half. NOT a valuation: {_toUnderlying} is what shares REDEEM for, and this is
    /// strictly ≥ it, so using this to value a claim would owe more than the shares can back. The only legitimate
    /// caller is one collecting the amount, never one paying it.
    /// @param shares The supply-share amount being bought.
    /// @param L The side's supply index (RAY).
    /// @return underlying_ The underlying that must be paid for exactly `shares` at index `L`.
    function _priceOfShares(uint256 shares, uint256 L) internal pure returns (uint256 underlying_) {
        underlying_ = shares.fullMulDivUp(L, RAY);
    }

    /// @notice `amount · RAY / L`, rounded UP — the shares a caller must BURN to be paid exactly `amount`.
    /// @dev The ERC-4626 `withdraw` half, and the reason the deliberate absence of a `_toSharesUp` mint helper
    /// above is not an oversight: rounding a BURN up charges the exiting holder, rounding a MINT up would credit
    /// the entering one. Same arithmetic, opposite sign against the pool — so this one is named for its direction
    /// and cannot be reached by a caller looking to mint. {_foldReserveOutflow} applies the identical rule to the
    /// pricing reserve's own burn.
    /// @param amount The underlying to be paid out (raw token units).
    /// @param L The side's supply index (RAY).
    /// @return shares_ The supply shares that must be burned to cover `amount` at index `L`.
    function _sharesToBurnFor(uint256 amount, uint256 L) internal pure returns (uint256 shares_) {
        shares_ = amount.fullMulDivUp(RAY, L);
    }

    /// @notice The reserve's value `(reserveShares·L + fraction)/RAY + dust`, split at the raw unit.
    /// @param reserveShares The side's pricing-reserve balance in supply shares.
    /// @param L The side's supply index (RAY).
    /// @param dust The side's banked whole-unit remainder (raw token units).
    /// @param fraction The side's banked sub-unit remainder (RAY, `< RAY`).
    /// @return basis_ The whole raw units of the value: the LP basis.
    /// @return fraction_ The sub-unit part of the value left under `basis_` (RAY, `< RAY`).
    function _reserveValue(uint256 reserveShares, uint256 L, uint256 dust, uint256 fraction)
        internal
        pure
        returns (uint256 basis_, uint256 fraction_)
    {
        // `L = (L/RAY)·RAY + L%RAY`: a uint128-born share count times either part stays far inside uint256, so the
        // value splits exactly without a 512-bit product
        uint256 subUnit = reserveShares * (L % RAY) + fraction;
        basis_ = reserveShares * (L / RAY) + subUnit / RAY + dust;
        fraction_ = subUnit % RAY;
    }

    /// @notice Folds a pricing-reserve inflow into shares: the reserve's value, so its LP basis, rises by exactly it.
    /// @param amount The whole raw units that entered the pricing reserve.
    /// @param addedFraction A sub-unit part of the inflow (RAY, `< RAY`); 0 for a plain inflow.
    /// @param dust The side's banked whole-unit remainder.
    /// @param fraction The side's banked sub-unit remainder (RAY).
    /// @param L The side's current supply index.
    /// @return shares_ The shares minted.
    /// @return newDust_ The new banked whole-unit remainder (`< L/RAY + 1`).
    /// @return newFraction_ The new banked sub-unit remainder (RAY, `< RAY`).
    function _foldReserveInflow(uint256 amount, uint256 addedFraction, uint256 dust, uint256 fraction, uint256 L)
        internal
        pure
        returns (uint256 shares_, uint256 newDust_, uint256 newFraction_)
    {
        if ((amount | addedFraction | dust | fraction) >> 128 != 0) revert SafeCastLib.Overflow();
        unchecked {
            // SAFETY: four uint128-bounded terms, so `(dust + amount)·RAY + fraction + addedFraction` stays under
            // 2^220 and none of the steps below can wrap
            uint256 remainderRay = (dust + amount) * RAY + fraction + addedFraction;
            // round DOWN: the minted shares never value above the remainder they take, the rest stays banked
            shares_ = remainderRay / L;
            remainderRay %= L;
            newDust_ = remainderRay / RAY;
            newFraction_ = remainderRay % RAY;
        }
    }

    /// @notice {_foldReserveInflow}'s dual: the banked remainder pays first, the rest burns UP, the over-burn banks.
    /// @param amount The underlying that left the pricing reserve.
    /// @param reserveShares The side's pricing-reserve balance in supply shares (the burn clamp).
    /// @param dust The side's banked whole-unit remainder.
    /// @param fraction The side's banked sub-unit remainder (RAY).
    /// @param L The side's current supply index.
    /// @return shares_ The shares to burn (`<= reserveShares`).
    /// @return newDust_ The new banked whole-unit remainder (0 once the outflow takes the whole value).
    /// @return newFraction_ The new banked sub-unit remainder (RAY, `< RAY`).
    function _foldReserveOutflow(uint256 amount, uint256 reserveShares, uint256 dust, uint256 fraction, uint256 L)
        internal
        pure
        returns (uint256 shares_, uint256 newDust_, uint256 newFraction_)
    {
        if (amount <= dust) {
            // the banked remainder covers the outflow: no share burns
            unchecked {
                // SAFETY: `amount <= dust`
                return (0, dust - amount, fraction);
            }
        }
        uint256 deficit;
        uint256 overBurn;
        unchecked {
            // SAFETY: `amount > dust`
            deficit = amount - dust;
        }
        // round UP: burn at least the departed whole units the banked dust does not cover; `overBurn` is the burnt
        // value past them (`ceil·L − deficit·RAY`, `< L`)
        if (deficit >> 128 == 0) {
            unchecked {
                // SAFETY: a uint128 deficit times RAY stays under 2^218, and `rem < L`
                uint256 deficitRay = deficit * RAY;
                shares_ = deficitRay / L;
                uint256 rem = deficitRay % L;
                if (rem != 0) {
                    ++shares_;
                    overBurn = L - rem;
                }
            }
        } else {
            // a write-down's loss is unbounded: the 512-bit product
            shares_ = deficit.fullMulDivUp(RAY, L);
            overBurn = (L - mulmod(deficit, RAY, L)) % L;
        }
        uint256 remainderRay;
        unchecked {
            // SAFETY: `overBurn < L`; when the banked fraction fills the rest of a share, `overBurn > 0` so the
            // burn rounded up to at least one share, and that share is the one the fraction already paid for
            if (fraction >= L - overBurn) {
                --shares_;
                remainderRay = fraction - (L - overBurn);
            } else {
                remainderRay = overBurn + fraction;
            }
        }
        if (shares_ > reserveShares) {
            // depletion: the outflow takes the whole value, every share burns
            return (reserveShares, 0, 0);
        }
        newDust_ = remainderRay / RAY;
        newFraction_ = remainderRay % RAY;
    }

    /// @notice What a lent principal carries above its shares' image at `L`, the RAY fraction included.
    /// @param lentPrincipal The lent principal booked for the shares (raw token units).
    /// @param shares The shares the principal bought.
    /// @param L The side's supply index (RAY).
    /// @return whole_ The whole raw units of `lentPrincipal − shares·L/RAY`, 0 when the image covers it.
    /// @return fraction_ The sub-unit part of that excess (RAY, `< RAY`).
    function _unrepresented(uint256 lentPrincipal, uint256 shares, uint256 L)
        internal
        pure
        returns (uint256 whole_, uint256 fraction_)
    {
        (uint256 image, uint256 imageFraction) = _reserveValue(shares, L, 0, 0);
        if (lentPrincipal <= image) return (0, 0);
        whole_ = lentPrincipal - image;
        if (imageFraction != 0) {
            // the image's sub-unit part comes off the excess: one whole unit borrowed into the fraction
            --whole_;
            fraction_ = RAY - imageFraction;
        }
    }

    /* ─────────────────────────── supply-index accrual
    ─────────────────────────── */

    /// @notice One O(1) step of borrower interest into the supply index and the protocol's exact share.
    /// @param L The current supply index.
    /// @param mOld The borrow multiplier at the previous accrual.
    /// @param mNew The borrow multiplier now.
    /// @param scaledBorrow The current scaled-debt accumulator.
    /// @param totalSupplyShares The total supply shares (reserve + order yield legs + admitted-lent collateral +
    /// single-asset supply; non-lent collateral and fill claims sit outside the share pool).
    /// @param protocolInterestFeePips The protocol fee on collected interest, in pips.
    /// @param cutFraction The protocol's carried sub-unit remainder (`< CUT_FRACTION_SCALE`).
    /// @return newL_ The post-accrual supply index (≥ `L`).
    /// @return protocolCut_ The whole raw units of interest the protocol books this step.
    /// @return cutFraction_ The protocol's carried sub-unit remainder after the step (`< CUT_FRACTION_SCALE`).
    function _accrueSupplyIndex(
        uint256 L,
        uint256 mOld,
        uint256 mNew,
        uint256 scaledBorrow,
        uint256 totalSupplyShares,
        uint256 protocolInterestFeePips,
        uint256 cutFraction
    ) internal pure returns (uint256 newL_, uint256 protocolCut_, uint256 cutFraction_) {
        // totalSupplyShares spans reserve + order-yield + lent collateral + supply; non-lent collateral and fill
        // claims sit OUTSIDE the share pool — they neither dilute nor earn this accrual
        uint256 deltaM = mNew - mOld; // reverts on a (forbidden) decrease — the correct guard
        if (deltaM == 0 || scaledBorrow == 0) {
            return (L, 0, cutFraction);
        }
        uint256 cutMove = deltaM * protocolInterestFeePips;
        // round DOWN at the carry's scale: the protocol books the whole units of its exact share
        // `scaledBorrow·ΔM·f/(RAY·PIPS)` and carries the sub-unit rest to the next step, never floored away
        protocolCut_ = scaledBorrow.fullMulDiv(cutMove, RAY * PIPS);
        cutFraction_ = cutFraction + mulmod(scaledBorrow, cutMove, RAY * PIPS) / (RAY * PIPS / CUT_FRACTION_SCALE);
        protocolCut_ += cutFraction_ / CUT_FRACTION_SCALE;
        cutFraction_ %= CUT_FRACTION_SCALE;
        if (totalSupplyShares == 0) {
            // zero-supply guard: nobody holds shares, so the index cannot move; the suppliers' share stays as buffer
            return (L, protocolCut_, cutFraction_);
        }
        // round DOWN at RAY precision: the suppliers are credited their exact share `owed·(1 − f)`, so credited +
        // booked + carried never tops the owed interest
        newL_ = L + scaledBorrow.fullMulDiv(deltaM * (PIPS - protocolInterestFeePips), PIPS * totalSupplyShares);
    }

    /// @notice Caps the lent shares' part of one index step at the lend budget: past it only `lendBudget /
    /// lentTotal` of them count beside the reserve shares, every counted share takes the same step, the index moves
    /// by the lent shares' part spread over all of them, and the reserve takes the rest of its own as a credit.
    /// @param step The index step when every share counts ({_accrueSupplyIndex}).
    /// @param reserveShares The side's pricing-reserve balance in supply shares.
    /// @param totalSupplyShares The side's total supply shares.
    /// @param lendBudget The side's lend budget (raw token units).
    /// @param lentTotal The side's raw admitted-lent underlying.
    /// @return lentStep_ The index step after the cap: `step` while the lent total fits the budget.
    /// @return reserveCredit_ The whole raw units the reserve's value takes on top of its shares' index step.
    /// @return reserveCreditFraction_ The sub-unit part of that credit (RAY, `< RAY`).
    function _capLentAccrual(
        uint256 step,
        uint256 reserveShares,
        uint256 totalSupplyShares,
        uint256 lendBudget,
        uint256 lentTotal
    ) internal pure returns (uint256 lentStep_, uint256 reserveCredit_, uint256 reserveCreditFraction_) {
        // without a reserve share to credit, the step stays spread over every share
        if (lentTotal <= lendBudget || step == 0 || reserveShares == 0) return (step, 0, 0);
        // round UP: the counted lent shares are never understated, so the two parts below never top the step
        uint256 counted = totalSupplyShares.zeroFloorSub(reserveShares).fullMulDivUp(lendBudget, lentTotal);
        // round DOWN twice: the step of one counted share, then the lent shares' part of it over all of them
        uint256 countedStep = step.fullMulDiv(totalSupplyShares, reserveShares + counted);
        lentStep_ = countedStep.fullMulDiv(lendBudget, lentTotal);
        uint256 reserveStep = countedStep - lentStep_;
        // saturates at the reserve fold's uint128 domain: a credit past it is phantom interest
        reserveCredit_ = reserveShares.fullMulDiv(reserveStep, RAY).min(type(uint128).max);
        reserveCreditFraction_ = mulmod(reserveShares, reserveStep, RAY);
    }

    /* ─────────────────────────── scaled-debt accumulator
    ─────────────────────────── */

    /// @notice A loan's scaled-debt contribution `principal · RAY / mNow`, rounded UP — never understated.
    /// @param principal The borrowed underlying (raw token units).
    /// @param mNow The side's borrow interest multiplier at entry (RAY).
    /// @return scaledDebt_ The exact scaled-debt unit the loan adds to the accumulator (stored per loan and removed
    /// as-is on repay, so borrow's ceil and repay's removal cancel to zero instead of orphaning a residual).
    function _scaledDebt(uint256 principal, uint256 mNow) internal pure returns (uint256 scaledDebt_) {
        // round UP: this slice IS the loan's debt — {UniPoolPairRepay._calcAmountToRepay} charges the repay off it,
        // so the ceil is collected in cash rather than credited as phantom yield
        scaledDebt_ = principal.fullMulDivUp(RAY, mNow); // UP: debt to the pool
    }

    /// @notice Aggregate outstanding debt in underlying: `scaledBorrow · M / RAY`, rounded UP — never understated.
    /// @param scaledBorrow The side's scaled-debt accumulator (multiplier-normalized underlying).
    /// @param M The side's current borrow interest multiplier (RAY).
    /// @return debt_ The side's total outstanding debt in underlying, accrued interest included.
    function _aggregateDebt(uint256 scaledBorrow, uint256 M) internal pure returns (uint256 debt_) {
        // scaledBorrow == 0 in the totalBorrowed == 0 reset state, so resetting M to RAY there is harmless
        debt_ = scaledBorrow.fullMulDivUp(M, RAY); // UP: debt to the pool
    }

    /// @notice Physically-present fee-pool slice: `protocolFeesAccumulated − unrealizedInterestCut`, clamped at
    /// zero — the fee cut on outstanding-but-unpaid interest is booked before it cashes, so the tracked unrealized
    /// slice is netted out.
    /// @param protocolFeesAccumulated The side's accumulated protocol fee pot (raw token units).
    /// @param unrealizedInterestCut The side's booked-but-uncashed interest cut (raw token units).
    /// @return reserved_ The physically-present, distributable fee reserve.
    function _realizedFeeReserve(uint256 protocolFeesAccumulated, uint256 unrealizedInterestCut)
        internal
        pure
        returns (uint256 reserved_)
    {
        reserved_ = protocolFeesAccumulated.zeroFloorSub(unrealizedInterestCut);
    }

    /// @notice One accrual step's protocol cut into the pot, saturating at uint128; the cut tracks what the pot took.
    /// @param protocolFeesAccumulated The side's protocol fee pot before the step (raw token units).
    /// @param unrealizedInterestCut The side's booked-but-uncashed interest cut before the step (raw token units).
    /// @param protocolCut The protocol's whole-unit cut on the step's interest.
    /// @return pot_ The pot after the step (`<= uint128.max`).
    /// @return cut_ The tracked cut after the step (`<= pot_`).
    function _bookInterestCut(uint256 protocolFeesAccumulated, uint256 unrealizedInterestCut, uint256 protocolCut)
        internal
        pure
        returns (uint256 pot_, uint256 cut_)
    {
        // the pot saturates instead of reverting: interest past a uint128 claim on physical cash is phantom, so
        // saturation only under-counts the protocol. The cut moves by the pot's own growth, never by the uncapped
        // cut: {_realizedFeeReserve} is invariant across the step, so phantom never overwrites cash-backed fees
        pot_ = FixedPointMathLib.min(protocolFeesAccumulated + protocolCut, type(uint128).max);
        cut_ = pot_ - _realizedFeeReserve(protocolFeesAccumulated, unrealizedInterestCut);
    }

    /// @notice The slice of the unrealized cut that `interestPaid` of arriving interest cash realizes: pro-rata on
    /// the unpaid interest it clears, rounded UP (the pot's slice is reserved the moment it arrives, so a front is
    /// never over-unwound past the supplier cash), capped at the tracked cut.
    /// @param interestPaid The interest cash this repay delivered.
    /// @param unrealizedInterestCut The side's booked-but-uncashed interest cut before the repay.
    /// @param unpaidBefore The side's aggregate unpaid interest before the repay.
    /// @return cashed_ The unrealized cut this repay realizes (`<= min(interestPaid, unrealizedInterestCut)`).
    function _cashedInterestCut(uint256 interestPaid, uint256 unrealizedInterestCut, uint256 unpaidBefore)
        internal
        pure
        returns (uint256 cashed_)
    {
        if (unpaidBefore == 0 || interestPaid == 0) {
            return 0;
        }
        // `unrealizedInterestCut <= unpaidBefore` by construction (a cut on the unpaid interest), so the pro-rata
        // slice never exceeds the arriving cash; the min() is the never-underflow backstop for aggregate dust
        cashed_ = FixedPointMathLib.min(
            unrealizedInterestCut,
            FixedPointMathLib.min(interestPaid, interestPaid.fullMulDivUp(unrealizedInterestCut, unpaidBefore))
        );
    }

    /// @notice The unrealized cut still backed by the SURVIVING unpaid interest after a write-off shrank it from
    /// `unpaidBefore` to `unpaidAfter`: pro-rata, rounded DOWN, capped at the tracked cut; zero once no unpaid interest
    /// survives.
    /// @param unrealizedInterestCut The side's booked-but-uncashed interest cut before the write-off.
    /// @param unpaidBefore The side's aggregate unpaid interest before the write-off.
    /// @param unpaidAfter The side's aggregate unpaid interest surviving the write-off.
    /// @return surviving_ The unrealized cut carried by the survivors (`<= unrealizedInterestCut`).
    function _survivingInterestCut(uint256 unrealizedInterestCut, uint256 unpaidBefore, uint256 unpaidAfter)
        internal
        pure
        returns (uint256 surviving_)
    {
        if (unpaidAfter == 0 || unpaidBefore == 0) {
            return 0;
        }
        // round DOWN: the protocol keeps no more than its exact share of the surviving unpaid interest; the
        // sub-unit rest stays in the pair, ownerless
        surviving_ =
            FixedPointMathLib.min(unrealizedInterestCut, unrealizedInterestCut.fullMulDiv(unpaidAfter, unpaidBefore));
    }

    /// @notice A write-off's split of the tracked cut into the survivors' slice ({_survivingInterestCut}) and the dead
    /// slice, both rounded DOWN.
    /// @param unrealizedInterestCut The side's booked-but-uncashed interest cut before the write-off.
    /// @param unpaidBefore The side's aggregate unpaid interest before the write-off.
    /// @param unpaidAfter The side's aggregate unpaid interest surviving the write-off.
    /// @return surviving_ The unrealized cut carried by the survivors.
    /// @return dead_ The cut that dies with the written-off interest (`<= unrealizedInterestCut − surviving_`).
    function _splitInterestCut(uint256 unrealizedInterestCut, uint256 unpaidBefore, uint256 unpaidAfter)
        internal
        pure
        returns (uint256 surviving_, uint256 dead_)
    {
        surviving_ = _survivingInterestCut(unrealizedInterestCut, unpaidBefore, unpaidAfter);
        dead_ = unrealizedInterestCut - surviving_;
        // round DOWN the dead slice too: the survivors' slice is the protocol's, the dead one lowers the LPs' loss, so
        // the unit an inexact split leaves between them stays in the pair, ownerless
        if (dead_ != 0 && unpaidBefore != 0 && mulmod(unrealizedInterestCut, unpaidAfter, unpaidBefore) != 0) --dead_;
    }

    /// @notice SUPPLIER share of the outstanding unpaid interest: `unpaid − unrealizedInterestCut`. This — not the
    /// gross receivable — is the sound cap on the outstanding front: the protocol's cut slice of the receivable is
    /// already promised to the protocol fee pot ({_realizedFeeReserve} books it at accrual and realizes it as
    /// `unpaid` falls), so a front admitted or retained inside that slice double-promises the same future cash — the
    /// arriving cut then realizes the fee reserve while the unwind has already returned the wei to the reserve
    /// netting, and the fill-backing reserve-netting identity leaks the cut per repay. The tracked cut is what was
    /// booked, so a later fee change never re-values the receivable behind an already-admitted front.
    /// @param scaledBorrow The side's scaled-debt accumulator (multiplier-normalized underlying).
    /// @param M The side's current borrow interest multiplier (RAY).
    /// @param totalBorrowed The side's total borrowed principal mirror (raw token units).
    /// @param unrealizedInterestCut The side's booked-but-uncashed interest cut (raw token units).
    /// @param cutFraction The protocol's carried sub-unit cut remainder (`< CUT_FRACTION_SCALE`).
    /// @return supplierUnpaid_ The supplier-net outstanding unpaid interest.
    function _supplierUnpaidInterest(
        uint256 scaledBorrow,
        uint256 M,
        uint256 totalBorrowed,
        uint256 unrealizedInterestCut,
        uint256 cutFraction
    ) internal pure returns (uint256 supplierUnpaid_) {
        // aggregate debt DOWN here — not {_aggregateDebt}'s UP: this value CAPS the outstanding front, and the
        // aggregate ceil can transiently drop one wei further than the per-loan ceil'd interest cash a repay
        // delivers ({UniPoolPairRepay._calcAmountToRepay}); an UP-based cap glues `frontedYield` to that
        // overshoot and the fill-backing reserve-netting identity leaks the wei. DOWN under-caps — pool-favoured,
        // cash-anchored.
        uint256 unpaidInterest = scaledBorrow.fullMulDiv(M, RAY);
        // round DOWN past the carried fraction: the protocol's sub-unit share leaves before the floor, so the
        // receivable is `⌊(scaledBorrow·M − carry)/RAY⌋ − totalBorrowed − cut` and no accrual step lowers it
        if (cutFraction * (RAY / CUT_FRACTION_SCALE) > mulmod(scaledBorrow, M, RAY)) {
            unpaidInterest = unpaidInterest.zeroFloorSub(1);
        }
        supplierUnpaid_ = unpaidInterest.zeroFloorSub(totalBorrowed).zeroFloorSub(unrealizedInterestCut);
    }

    /* ─────────────────────────── LP claim decomposition
    ─────────────────────────── */

    /// @notice One side's LP claim basis: the whole raw units of the reserve's value ({_reserveValue}), DOWN.
    /// @param reserveShares The side's pricing-reserve balance in supply shares.
    /// @param L The side's supply index (RAY).
    /// @param reserveDust The side's banked whole-unit remainder (raw token units).
    /// @param dustFraction The side's banked sub-unit remainder (RAY).
    /// @return basis_ The side's redeemable claim plus banked dust (raw token units).
    function _lpPricingBasis(uint256 reserveShares, uint256 L, uint256 reserveDust, uint256 dustFraction)
        internal
        pure
        returns (uint256 basis_)
    {
        (basis_,) = _reserveValue(reserveShares, L, reserveDust, dustFraction);
    }

    /// @notice One side's LP mint basis: the reserve's value ({_reserveValue}) rounded UP to the raw unit.
    /// @param reserveShares The side's pricing-reserve balance in supply shares.
    /// @param L The side's supply index (RAY).
    /// @param reserveDust The side's banked whole-unit remainder (raw token units).
    /// @param dustFraction The side's banked sub-unit remainder (RAY).
    /// @return basis_ The basis a mint prices its LP against (raw token units).
    function _lpMintBasis(uint256 reserveShares, uint256 L, uint256 reserveDust, uint256 dustFraction)
        internal
        pure
        returns (uint256 basis_)
    {
        uint256 fraction;
        (basis_, fraction) = _reserveValue(reserveShares, L, reserveDust, dustFraction);
        // round UP: a minter never prices against less claim than it joins
        if (fraction != 0) ++basis_;
    }

    /// @notice Full redeemable claim for an LP burning `lp`: `lp · reserveShares · L / (totalSupply · RAY)`, DOWN.
    /// @param lp The LP token amount being burned.
    /// @param reserveShares The side's pricing-reserve balance in supply shares.
    /// @param L The side's supply index (RAY).
    /// @param totalSupply The total LP token supply.
    /// @return claim_ The underlying redeemable for `lp`: pro-rata reserve principal plus accrued index interest.
    function _claim(uint256 lp, uint256 reserveShares, uint256 L, uint256 totalSupply)
        internal
        pure
        returns (uint256 claim_)
    {
        uint256 reserveUnderlying = reserveShares.fullMulDiv(L, RAY); // DOWN
        claim_ = reserveUnderlying.fullMulDiv(lp, totalSupply); // DOWN
    }

    /// @notice Principal leg of an LP claim from the pricing reserve: `lp · pricingReserve / totalSupply`, DOWN.
    /// @param lp The LP token amount being burned.
    /// @param pricingReserve The side's pricing reserve in underlying (raw token units).
    /// @param totalSupply The total LP token supply.
    /// @return principal_ The pro-rata pricing-reserve underlying for `lp`.
    function _principal(uint256 lp, uint256 pricingReserve, uint256 totalSupply)
        internal
        pure
        returns (uint256 principal_)
    {
        principal_ = pricingReserve.fullMulDiv(lp, totalSupply); // DOWN
    }

    /// @notice Splits an LP claim into _principal (pricing reserve) and interest (the index wedge), clamped at zero.
    /// @param lp The LP token amount being burned.
    /// @param reserveShares The side's pricing-reserve balance in supply shares.
    /// @param L The side's supply index (RAY).
    /// @param pricingReserve The side's pricing reserve in underlying (raw token units).
    /// @param totalSupply The total LP token supply.
    /// @return claim_ The share claim ({_claim}), without the banked `reserveDust`.
    /// @return principal_ The principal leg (from the pricing reserve).
    /// @return interest_ The interest leg (the accrued index wedge), clamped at zero.
    function _decomposeClaim(uint256 lp, uint256 reserveShares, uint256 L, uint256 pricingReserve, uint256 totalSupply)
        internal
        pure
        returns (uint256 claim_, uint256 principal_, uint256 interest_)
    {
        claim_ = _claim(lp, reserveShares, L, totalSupply);
        principal_ = _principal(lp, pricingReserve, totalSupply);
        // clamp, never revert: the pricing reserve carries the banked dust the share claim leaves out and both legs
        // floor independently, so the paid sum principal_ + interest_ is max(claim_, principal_) — the burn pays the
        // pricing-reserve slice wherever it tops the share claim
        interest_ = claim_.zeroFloorSub(principal_);
    }
}
