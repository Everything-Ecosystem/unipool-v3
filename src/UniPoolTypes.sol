// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { ICapacityModel } from "./interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "./interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "./interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "./interfaces/IUniPoolPairCore.sol";
import { UniPoolBitmap } from "./libraries/UniPoolBitmap.sol";

/// @notice A uint256 representing a loan ID.
type LoanId is uint256;

/// @notice The combination of a tick's number and its version.
type TickId is uint256;

/// @notice A pair's tick grid, packed by {TickMath}: `lnBase`, `minTick`, `maxTick` (fixed at creation), `rangeSize`.
type TickGrid is uint128;

/**
 * @notice Storage values for one token in a `UniPoolPair` (token0 or token1).
 * @param tokenAddress The token address.
 * @param protocolLoanFeePips Fee taken on new loans, relative to the borrowed amount, taken in collateral denomination.
 * @param protocolInterestFeePips Protocol fee taken on collected interests.
 * @param optimalPointBps The optimal utilization rate for lending.
 * @param lendFactorBps Shared per-token lend budget factor: cap = `lendFactorBps·pricingReserve/BPS`, covering order
 * escrow, loan collateral and standalone supply, admitted binary opt-in first-come-first-served. A MULTIPLE of the
 * reserve — may exceed BPS; zero stops new lending on the side. Lent principal past the cap counts in neither the
 * side cap nor the debt attribution ({UniPoolPairAvailability._calcCountedLent}) and takes no larger part of the
 * interest ({UniPoolPairSupplyIndex._capLentAccrual}).
 * @param interestRateBaseBps The base interest rate for lending.
 * @param interestRateOptimalBps The interest rate at the optimal utilization rate.
 * @param interestRateAddBps The additional interest rate at the maximum utilization rate.
 * @param lowestTick The lowest tick holding a loan for the token; `int24.max` exactly while the token has no loan,
 * which makes it the side's loan-presence test ({UniPoolPairState._hasLoans}).
 * @param pricingReserve The AMM-curve pricing reserve of this token — the liquidity the Curve V2 invariant prices
 * against (the lending pool's holding is tracked separately as `reserveShares`, valued via `supplyIndex`).
 * @param surplusAdvanced Whether the side's surplus advance ({IUniPoolPairCore.Storage}) is nonzero.
 * @param protocolFeesAccumulated The amount of pool fees accumulated for this token — swap/loan fees plus the
 * interest cut booked at accrual; only `protocolFeesAccumulated − unrealizedInterestCut` is cash-backed.
 * @param unrealizedInterestCut The slice of `protocolFeesAccumulated` booked on interest no borrower has paid yet
 * (underlying): grows with each accrual step's cut, shrinks as repays cash it or a liquidation / reset writes it off.
 * A tracked ledger, never re-derived from the CURRENT `protocolInterestFeePips` — the cut is fixed at accrual, so a
 * fee change is prospective for the fee pot, the supplier receivable and the outstanding front alike.
 * @param interestMultiplier The interest rate multiplier for loans of this token (`<= RAY·RAY < 2^184`).
 * @param interestCutFraction The protocol interest cut's carried sub-unit remainder (`< CUT_FRACTION_SCALE`). No
 * event carries it (see {IUniPoolPairCore.ReserveSync}).
 * @param scaledBorrow Sum of principalᵢ·RAY/M(entryᵢ); aggregate debt = scaledBorrow·interestMultiplier/RAY.
 * @param totalBorrowed The total amount that was borrowed.
 * @param frontedYield SIGNED net interest position of the collective liquidity (LP reserve + lent escrow), underlying:
 * every paid-out interest/growth leg adds; every arriving supplier-net interest repayment, every proportional mint's
 * wedge-share cash, and every liquidation's reserve kept in the pair for the senior book, subtracts.
 * Positive = advance awaiting reimbursement from the unpaid-interest receivable; negative = cash held for future claims
 * (borrower-prepaid interest, mint wedge-share cash, the seniors' written-off interest) — every reserve-netting site
 * AND the interest-rate utilization read `totalBorrowed + max(frontedYield, 0)` ({UniPoolPairAvailability._posFront}),
 * so the credit never inflates swap/borrow capacity and an outstanding front carries rate pressure toward the
 * repayments that unwind it.
 * @param supplyIndex L(t) (RAY): the supplier yield index, MONOTONE UP-ONLY (a liquidation loss is a
 * `reserveShares` write-down, never an `L` haircut).
 * @param reserveDustFraction The sub-unit part of the reserve's banked remainder (RAY, `< RAY`), packed with
 * `totalSupplyShares` since every reserve fold writes both: the LP basis is
 * `(reserveShares·supplyIndex + reserveDustFraction)/RAY + reserveDust`, DOWN, so a fold moves it by exactly the
 * flow and the reserve's value only grows by the interest its shares are credited. No event carries it (see
 * {IUniPoolPairCore.ReserveSync}).
 * @param totalSupplyShares Total supply shares on this side (reserve + order yield-leg + admitted-lent collateral +
 * single-asset supply — every share has an owner). Non-lent collateral and fill-backed claims stay OUTSIDE the share
 * pool — no dilution, no interest (see `fillClaimsOwed`). uint160: a sum of uint128-born slices.
 * @param reserveShares The reserve's holding in the supply pool (shares), mirrored in lockstep with `pricingReserve`
 * on mint / burn / swap / liquidation-seize so the solvency wedge
 * `LP basis >= pricingReserve` holds, up to rounding dust.
 * @param reserveDust The whole raw units of the reserve's remainder under one share (underlying), banked here as
 * owned reserve backing rather than left as un-reserved surplus. It counts in the mint basis; a burn's share claim
 * leaves it out, so a burn pays it only where the pricing-reserve slice tops that claim
 * ({UniPoolPairSupplyIndex._decomposeClaim}).
 * @param supplyBalance Raw underlying supplied by standalone single-asset lenders; 100% lent by construction, so this
 * one field is both the custody aggregate and the budget occupancy. The yield claim lives in `totalSupplyShares`
 * (per-user shares in {IUniPoolPairCore.Storage.supply0}/`supply1`).
 * @param supplyPositionShares The supply shares held by the side's positions (`Σ SupplyPosition.shares`, a subset
 * of `totalSupplyShares`) — the side's supply satellite `totalSupply`; packed with `supplyBalance`, its raw twin,
 * so the two aggregates move in one slot write.
 * @param lentOrderTotal Underlying admitted-lent from order escrow (occupies the shared budget).
 * @param lentCollatTotal Σ over live lent loans of the shares' price booked at opt-in (`collateral − wedge`).
 * @param collateralBalance Total of THIS token escrowed as collateral backing the other side's loans (underlying) —
 * NOT free reserve (non-lent collateral sits as raw custody outside the share pool), subtracted by the burn liquidity
 * gate. Every lent loan's `collateralWedge` is non-lent custody inside it.
 * @param orderBalance Aggregate CURRENT escrow backing for THIS token's resting limit orders (underlying) — a
 * subtracted reservation term, NOT the sum of individual order principals: the fill custody debit is principal-exact
 * and no liquidation path debits it (juniors absorb the loss via `reserveShares`), so the aggregate differs from the
 * resting principals only by sub-unit floor dust and the flip reservations. Self-custody, NOT free reserve, never
 * LP-redeemable.
 * @param fillClaimsOwed Aggregate FIXED underlying owed on THIS side as fill-backed reservations — the only claim
 * class; invariant: `fillClaimsOwed == Σ_bucket` pot ({UniPoolPairSlot._pot}). Backed by the taker's same-tx
 * IN payment, booked nowhere else, so it is always physically present; the payout bases and the burn interest leg
 * reserve it so an LP exit can never drain a fill payout.
 * @param tick A mapping of tick ID (tick number and version) to tick data for loans of this token.
 * @param tickVersion A mapping of tick number to current tick version for loans of this token.
 * @param tickBitmap A bitmap used to quickly find ticks which contain loans.
 * @param execTick A mapping of tick ID to the LENT execution sub-bucket (limit orders) at the static price B.
 * @param execVersions Both exec sub-buckets' current versions and occupancy tags, two ticks to a slot
 * ({UniPoolPairExecVersions}).
 * @param execBitmap A bitmap of populated execution ticks — set when EITHER sub-bucket is populated, un-set only once
 * both are empty; separate from the loan bitmap.
 * @param execTickDead The NON-LENT (dead-custody) execution sub-bucket per tick, with its own version (non-lent-first
 * fill: swept BEFORE the lent sub-bucket — its escrow is always physically present, so a lent maker is
 * never filled out of a non-lent maker's escrow).
 */
struct TokenStorage {
    IERC20 tokenAddress;
    uint24 protocolLoanFeePips;
    uint24 protocolInterestFeePips;
    uint16 optimalPointBps;
    uint32 lendFactorBps;
    uint32 interestRateBaseBps;
    uint32 interestRateOptimalBps;
    uint32 interestRateAddBps;
    int24 lowestTick;
    uint128 pricingReserve;
    bool surplusAdvanced;
    uint128 protocolFeesAccumulated;
    uint128 unrealizedInterestCut;
    uint184 interestMultiplier;
    uint72 interestCutFraction;
    uint256 scaledBorrow;
    uint128 totalBorrowed;
    int128 frontedYield;
    uint256 supplyIndex;
    uint96 reserveDustFraction;
    uint160 totalSupplyShares;
    uint128 reserveShares;
    uint128 reserveDust;
    uint128 supplyBalance;
    uint128 supplyPositionShares;
    uint128 lentCollatTotal;
    uint128 collateralBalance;
    uint128 lentOrderTotal;
    uint128 orderBalance;
    // uint256, not uint128: this is a RESERVATION against `balanceOf`, and `balanceOf` is uint256 — the
    // fill's backing arrives with the fill, so the ledger must be able to hold everything the pair can physically
    // hold. Narrow, it was a cumulative checked `+=` with no fill-time headroom cap ahead of it — one near-max
    // fill saturated it and every later fill on the side panicked (0x11), a revert wall the maker alone could clear
    uint256 fillClaimsOwed;
    mapping(TickId => TickData) tick;
    mapping(int24 => uint232) tickVersion;
    UniPoolBitmap.Bitmap tickBitmap;
    mapping(TickId => ExecBucket) execTick;
    mapping(int24 => ExecVersionsSlot) execVersions;
    UniPoolBitmap.Bitmap execBitmap;
    mapping(TickId => ExecBucket) execTickDead;
}

/**
 * @notice Two neighbouring ticks' exec sub-bucket versions and occupancy tags, under key `tick >> 1`
 * ({UniPoolPairExecVersions}).
 * @param legs Four 64-bit legs, from the low bits: the even tick's lent and non-lent sub-buckets, then the odd tick's,
 * each a 60-bit version over a 4-bit tag.
 */
struct ExecVersionsSlot {
    uint256 legs;
}

/**
 * @notice A user's standalone single-asset lending position on one token side (deposit to earn the supplier yield +
 * add borrow capacity, without an order or a loan). Fungible per user: additional deposits accumulate into the same
 * position; a partial withdraw scales both fields down pro-rata.
 * @param raw The user's RAW underlying still supplied — their contribution to `TokenStorage.supplyBalance` (capacity
 * / budget occupancy). Decremented by the withdrawn principal on unlend.
 * @param shares The user's supply shares — their yield claim, part of `TokenStorage.totalSupplyShares`, worth
 * `toUnderlying(shares, L)` (≥ `raw`, the difference is the earned yield paid as CASH at unlend).
 */
struct SupplyPosition {
    uint128 raw;
    uint128 shares;
}

/**
 * @notice The information about a loan.
 * @param isToken0 Whether token0 was borrowed (true) or token1 (false).
 * @param isLent Whether the collateral is CURRENTLY admitted-lent (earns supplier yield): false at borrow
 * (pure custody), toggled for the life of the loan by {UniPoolPairLend.lendCollateral} /
 * {UniPoolPairLend.unlendCollateral}.
 * @param tick The tick number for the liquidation price.
 * @param tickVersion The version of the loan's tick when the loan joined it (at borrow, or at a tick move); a
 * version only rises when a liquidation closes the populated tick, so 2^56 is out of reach.
 * @param owner The owner of the loan.
 * @param amount The amount that was borrowed.
 * @param collateral The collateral custody (other token); for a lent loan the lent principal plus `collateralWedge`.
 * @param collateralShares The collateral side's supply shares this loan owns when `isLent` (zero when
 * non-lent), paid as cash or re-homed whole at exit.
 * @param scaledDebt The loan's exact scaled-debt contribution `amount·RAY/M` at open (rounded UP), removed
 * as-is on repay — and the basis the repay is CHARGED off — so borrow's ceil and repay's removal cancel to zero;
 * packs with `collateralShares`. The open's multiplier itself is only emitted ({LoanData.entryMultiplier}).
 * @param collateralWedge Opt-in custody past the shares' price, `collateral − ⌈shares·L0/RAY⌉` (under one share
 * price); 0 unless lent.
 */
struct LoanInfo {
    bool isToken0;
    bool isLent;
    int24 tick;
    uint56 tickVersion;
    address owner; // slot 0
    uint128 amount;
    uint128 collateral; // slot 1
    uint128 collateralShares;
    uint128 scaledDebt; // slot 2
    uint256 collateralWedge; // slot 3, last and alone: a plain borrow never writes it
}

/**
 * @notice Aggregate data for the loans inside a given tick.
 * @param loans The number of loans in the tick.
 * @param scaledDebt Σ over the tick's loans of `principalᵢ·RAY/M(entryᵢ)` — the tick's slice of the side's
 * `scaledBorrow`, maintained in lockstep at each loan's ENTRY multiplier so liquidation removes the exact
 * entry-basis contribution instead of a current-multiplier reconstruction that would orphan accrued interest.
 * @param amount The total amount of the borrowed token in this tick.
 * @param collateral The total amount of the collateral token for the loans in this tick.
 * @param lentCollateral Σ over the tick's lent loans of `collateral − collateralWedge` (their shares' prices):
 * lets the O(1) liquidation cascade mint `totalSupplyShares` only for the non-lent portion (lent collateral booked its
 * shares at its {UniPoolPairLend.lendCollateral} opt-in, never at borrow) without iterating loans.
 * @param collateralShares Σ over the tick's lent loans of `LoanInfo.collateralShares` — the collateral-side supply
 * shares those loans OWN. Maintained in lockstep with `lentCollateral` on lend/borrow/repay/unlend.
 * On liquidation the O(1) cascade re-homes this EXACT sum into the collateral side's `reserveShares` (the forfeited
 * grown value returns to the junior LP reserve that fronted it), instead of re-deriving shares from the nominal
 * seized amount and orphaning the borrower's accrued yield in `totalSupplyShares`. Packs into `lentCollateral`'s slot.
 */
struct TickData {
    uint64 loans;
    uint192 scaledDebt; // sum of ceil-slices <= the side's uint128 totalBorrowed; co-slots with loans
    uint128 amount;
    uint128 collateral;
    uint128 lentCollateral;
    uint128 collateralShares;
}

/**
 * @notice Aggregate data for a single execution tick (limit orders at the static price B). All legs fill together,
 * pro-rata, in O(1) via the shared `remainingFactor` (see {UniPoolPairExecMath}); mirrors the loan {TickData} pattern.
 * Every norm below is in the units of the bucket's current `scale`: a member registered at an earlier scale weighs
 * its registered norm floored by {UniPoolPairExecMath.SCALE_STEP} once per rescale since
 * ({UniPoolPairExecMath._translate}). A CLOSED slot (consumed whole, its version bumped) rests nothing; its close
 * parks it ({UniPoolPairSlot._close}): its pot under the {UniPoolPairSlot.PARKED} bit of `filledYieldValue`, its
 * accumulator in its leg's norm word, `outputOwed` and `yieldFillAcc` 0. A closed slot without the bit keeps them
 * live. {UniPoolPairSlot} alone reads and writes these five words.
 * @param orderNormShares Σ over resting orders of `inputShares·RAY/entryFactor` — the YIELD-LEG shares norm only
 * (the dead legs live in `orderFixedNorm`, the cell's pot in `potNorm`). The wall's order-leg depth is
 * `bucketResting(orderFixedNorm + potNorm) + toUnderlying(bucketResting(orderNormShares), L)`.
 * @param remainingFactor The fraction of this bucket still resting (RAY); multiplied down by each fill, and up by
 * {UniPoolPairExecMath.SCALE_STEP} at a rescale ({UniPoolPairClaim.rescaleBucket}), so a live factor stays in
 * `[RESCALE_FLOOR, RAY]`. RAY is a fresh-open (join) value only: a full consume bumps the version (a memberless
 * non-lent one drains in place, {UniPoolPairExecMath.SLOT_DRAINED}) and leaves the stale pre-fill factor on the
 * slot (the emit reports 0), and the only resets ({UniPoolPairLimitOrderExit._resetIfEmpty},
 * {UniPoolPairFlip._redeemPotLeg}) write 0.
 * A FRESH slot's tag stands for the word, left unwritten ({UniPoolPairExecMath.SLOT_FRESH}).
 * @param count The number of member orders: the resting ones on a live slot; on a mass-closed slot, the members that
 * have not settled yet (the slot's residue is released when it reaches 0).
 * @param scale The rescales the slot has taken; kept when an emptied slot reopens, so it never meets an older scale's
 * snapshot, and written 0 when a drained slot reopens, as a fresh version starts: no drained cohort member remains
 * (a FRESH slot's tag stands for that 0 until a fill or a join writes it).
 * @param outputOwed Output-token underlying owed to this bucket's makers as a reserved, no-yield claim, mirrored in
 * the output side's `fillClaimsOwed` (never booked as supply shares); a parked slot's pot is in `filledYieldValue`.
 * @param filledYieldValue The bucket's custody mirror, its residue released at the last exit or a whole consume; on a
 * parked slot, its pot under the {UniPoolPairSlot.PARKED} bit; stale on a drained slot; `potNorm` on a FRESH one.
 * @param orderFixedNorm Σ over resting orders of `deadPrincipal·RAY/entryFactor` — the dead-leg principal norm,
 * pure custody (no shares, no yield). Exact: a non-lent exit removes its WHOLE registered norm, never a floored
 * reconstruction. Stored without the pot; every view and event reports it with `potNorm` added.
 * @param restingShares The bucket's EXACT outstanding contribution to `TokenStorage.totalSupplyShares` — a real
 * ledger, not a reconstruction: `+= inputShares` at placement, decremented by the fill's true consumption, `-=
 * r.shares` at every exit, and swept to zero by the last member out. The aggregate and the members reconstruct
 * their resting through the SAME shared factor but floor independently, so no reconstruction can conserve; this
 * ledger is what makes the burn exact.
 * @param orderYieldPrincipalNorm Σ over resting orders of `yieldPrincipal·RAY/entryFactor` — the raw-principal norm
 * for the `orderBalance` custody debit at fill (principal-exact).
 * @param potNorm The flip-cell pot's norm, apart from `orderFixedNorm`: a non-member that keeps the slot populated.
 * @param yieldFillAcc Reward-debt accumulator (`ACC_SCALE`-scaled), monotone (a drained slot's reopen writes 0, as a
 * fresh version starts): cumulative kept fill OUTPUT (proceeds + maker fee, each fill at its own rates) per unit of
 * the sub-bucket's registered weight —
 * `orderNormShares` on the LENT sub-bucket, `orderFixedNorm` (the pot apart) on
 * the NON-LENT one, both advances rounded DOWN. A member's payout is its REGISTERED norm × Δacc / ACC_SCALE, output
 * directly (`_normalize(inputShares, entryFactor)·Δacc/ACC_SCALE` when lent,
 * `_normalize(inputAmount, entryFactor)·Δacc/ACC_SCALE` when not): fixed the moment it fills, so no later fill, fee
 * change, index move or settle order ever moves it, and Σ member draws never exceeds the accrued output — the
 * sub-unit each fill leaves is released as ownerless surplus with the slot's residue, never to a member.
 */
struct ExecBucket {
    uint256 orderNormShares;
    uint128 remainingFactor; // <= RAY
    uint64 count; // co-slots with remainingFactor
    uint64 scale; // co-slots with remainingFactor and count
    uint256 outputOwed; // uint256 like `fillClaimsOwed`, whose sum over pots it must equal
    uint256 filledYieldValue; // uint256 like the pot it pairs with
    uint256 orderFixedNorm;
    uint256 restingShares;
    uint256 orderYieldPrincipalNorm;
    uint256 potNorm;
    uint256 yieldFillAcc;
}

/**
 * @notice A tick's two-sided liquidity cell: its pot rests in each side's current `execTickDead` bucket.
 * @param totalShares The cell's outstanding shares, Σ of its current-generation positions' shares.
 * @param generation Bumped by a deposit into a valueless cell that has shares: older positions hold nothing.
 * @param idle0 The token0 the cell holds outside the pot.
 * @param idle1 The token1 the cell holds outside the pot.
 */
struct FlipCell {
    uint128 totalShares;
    uint64 generation; // co-slots with totalShares
    uint128 idle0;
    uint128 idle1;
}

/**
 * @notice An owner's liquidity position at one tick: an exact number of the tick's cell shares, minted at deposit.
 * @param shares The position's cell shares.
 * @param generation The cell's `FlipCell.generation` the shares belong to; a mismatch means they hold nothing.
 */
struct LiquidityPosition {
    uint128 shares;
    uint64 generation;
}

/**
 * @notice A standalone limit order resting at a tick's static price B (swap one token into the other at B).
 * @param owner The order's owner: its maker, until transferred ({IUniPoolPairCore.transferOrder}).
 * @param tick The tick whose static price B = `TickMath._calcPriceAtTick(tick, grid)` is the fixed execution price.
 * @param inputIsToken0 Whether the deposited input is token0 (sell token0, fills on a FALLING spot) or token1.
 * @param isLent The order's lend flag FROZEN at placement (all-or-nothing: the whole input is the yield leg or
 * the dead leg) — its immutable two-leg split. `deadPrincipal = isLent ? 0 : inputAmount`,
 * recomputed from the re-anchored
 * `inputAmount` at each settle (≤ 1 wei drift; the aggregate keeps the dust).
 * @param bucketVersion The sub-bucket version at placement; a mismatch means the bucket was fully consumed (order 100%
 * filled).
 * @param inputAmount The order's still-attributed raw input principal (both legs, underlying), scaled down pro-rata
 * on a PARTIAL CANCEL ({UniPoolPairLimitOrderExit._reanchorSlice}, the only post-placement writer) — both lend
 * states erode, amount and registered norm alike; a collect re-snaps `yieldAccEntry` only and never re-anchors.
 * @param entryFactor The bucket's `remainingFactor` at placement (so prior fills don't dilute this order).
 * @param entryScale The bucket's `ExecBucket.scale` at placement: the units of the norms the order registered.
 * @param inputShares The order's yield-leg supply shares (`toShares(inputAmount, L)` at placement when lent, else
 * 0) — the
 * only leg that joins `totalSupplyShares` and earns yield while resting.
 * @param yieldAccEntry The bucket's `ExecBucket.yieldFillAcc` snapshot at placement, re-snapped at each collect —
 * the reward-debt basis on BOTH legs: a settle draws, per scale `k` from `entryScale` on, the order's registered
 * norm (`_normalize(inputShares, entryFactor)` when lent, `_normalize(inputAmount, entryFactor)` when not) floored
 * to scale `k`, times that scale's accumulator advance past `yieldAccEntry`, over ACC_SCALE — only the fills the
 * order was resting for, each at its own fill's proceeds and fee, on the norm its join registered.
 */
struct Order {
    address owner;
    int24 tick;
    bool inputIsToken0;
    bool isLent;
    uint56 bucketVersion; // checked-cast snapshot of the uint232 bucket version
    uint128 inputAmount;
    uint96 entryFactor; // <= RAY < 2^96
    uint32 entryScale;
    uint128 inputShares; // sub-uint128: value/L with L >= RAY; zero on a non-lent order
    uint256 yieldAccEntry;
}

/**
 * @notice The payload of {IUniPoolPairCore.OrderCancelled}: the cancel's payout and its removal marker.
 * @param bucketTickId The order's sub-bucket PK (packed tick number + the order's recorded version).
 * @param inputIsToken0 Whether the order's INPUT side is token0 — the side `orderBalanceAfter` /
 * `lentOrderTotalAfter` key on (neither `bucketTickId` nor `orderId` encodes it).
 * @param isLent Whether the order was admitted lent.
 * @param pruned Whether the order record was deleted (a whole cancel, or the settle of a fully filled order);
 * false on a slice, whose rewritten anchors the same call's {IUniPoolPairCore.OrderCollected} carries.
 * @param principalReturned This order's still-resting raw principal released from custody. The physical transfer is
 * `principalReturned + yieldPaid` up to ≤ 2 wei of double-floor dust — or nothing when a lent exit re-homed: a
 * {IUniPoolPairCore.Supplied} event in the same call then carries the raw and the shares. A cancel that empties
 * its sub-bucket also releases the bucket's custody residue in the same call (the sub-unit dust earlier fills and
 * exits left in `orderBalance`, and in `lentOrderTotal` on a lent bucket). That residue is not in
 * `principalReturned`; the `orderBalanceAfter` / `lentOrderTotalAfter` aggregates are net of it, a re-home's
 * {IUniPoolPairCore.Supplied} raw includes it, and a cash exit leaves it in the pair as un-reserved surplus.
 * @param yieldPaid The resting yield paid on top of the principal (0 for a non-lent order and on a re-home).
 * @param fronted The unrealized-yield front admitted by the lent cash branch (0 for a non-lent order and on a
 * re-home).
 * @param orderBalanceAfter Post-op input-side order escrow aggregate.
 * @param lentOrderTotalAfter Post-op input-side admitted-lent order occupancy.
 */
struct OrderCancelledData {
    TickId bucketTickId;
    bool inputIsToken0;
    bool isLent;
    bool pruned;
    uint128 principalReturned;
    uint256 yieldPaid;
    uint128 fronted;
    uint128 orderBalanceAfter;
    uint128 lentOrderTotalAfter;
}

/**
 * @notice What a whole cancel (resting legs + output) and a collect (output) pay in this block; zero when unknown.
 * @param closed Whether the order's slot was consumed whole (100% filled): nothing rests, the output alone is owed.
 * @param principal The raw principal still resting: the custody a whole cancel releases.
 * @param shares The yield-leg supply shares still resting (0 when non-lent): burned by a cash cancel, else re-homed.
 * @param value The resting value a whole cancel pays in cash, at the supply index projected to this block.
 * @param fixedOutput The filled OUTPUT owed on the fixed leg (a non-lent order).
 * @param yieldOutput The filled OUTPUT owed on the yield leg (a lent order).
 */
struct OrderValue {
    bool closed;
    uint256 principal;
    uint256 shares;
    uint256 value;
    uint256 fixedOutput;
    uint256 yieldOutput;
}

/**
 * @notice Locals of one fill's ORDER-LEG portion, threaded as ONE memory pointer (shallow frames, legacy codegen);
 * shared by {UniPoolPairSweep}'s fill/quote paths and {UniPoolPairState._emitOrderFilled}.
 * @param yieldShares The bucket's pre-fill resting YIELD-LEG shares.
 * @param yieldValue `toUnderlying(yieldShares, L)` — the yield leg's deliverable value (floats with L).
 * @param fixedResting The bucket's pre-fill resting DEAD-LEG principal (static — pure custody, no yield).
 * @param combined `yieldValue + fixedResting` — the TRUE order-leg resting (the pro-rata denominator).
 * @param filledInput The ORDER-LEG maker input consumed this fill (both legs' value, the taker's OUT share).
 * @param makerOutput The ORDER-LEG reserved output (taker IN at `B`, fee-free — the fill proceeds only).
 * @param makerFee The LP-fee share redirected to this sub-bucket's makers (nominal-rate: a fraction of the mid LP
 * rate applied to `makerOutput`), folded into the reserved-output pool alongside it.
 * @param fixedFilled The dead leg's consumed principal (`filledInput` on a NON-LENT sub-bucket, else 0).
 * @param yieldFilled The yield leg's consumed value (`filledInput` on a LENT sub-bucket, else 0).
 * @param sharesConsumed The yield leg's consumed SUPPLY SHARES, derived from the SAME factor movement that
 * depletes the bucket — the `totalSupplyShares` release, in lockstep with the makers' resting reads.
 * @param custodyDebit The `orderBalance` decrement (principal-exact: `filledInput` minus the delivered growth).
 * @param flippedProceeds The reserved-output share the flip re-routed to the flip cell (0 on a lent fill or a
 * flip-free bucket) — suppressed from the claim pots.
 * @param keptProceeds The reserved output the claim pot keeps; on a flip, what neither tranche takes is unreserved.
 */
struct OrderFill {
    uint256 yieldShares;
    uint256 yieldValue;
    uint256 fixedResting;
    uint256 combined;
    uint256 filledInput;
    uint256 makerOutput;
    uint256 makerFee;
    uint256 fixedFilled;
    uint256 yieldFilled;
    uint256 sharesConsumed;
    uint256 custodyDebit;
    uint256 flippedProceeds;
    uint256 keptProceeds;
}

/**
 * @notice A pair's swap-fee parameters (the Curve V2 dynamic-fee model; the fee is charged on the input side).
 * @param lpSwapFeePips The LP fee at perfect pool balance (Curve's `mid_fee`), retained in the in-side reserve.
 * @param lpSwapOutFeePips The LP fee bound at deep pool imbalance (Curve's `out_fee`); unused while
 * `swapFeeGamma` is 0.
 * @param swapFeeGamma The dynamic-fee `fee_gamma` (WAD); 0 is the static sentinel (LP fee == `lpSwapFeePips`).
 * @param protocolSwapFeePips The static protocol fee, accrued to the fee collector.
 * @param utilizationFeeMaxPips The utilization surcharge at full depletion of the OUT side's pricing reserve; 0
 * disables it (and zeroes the three fields below).
 * @param utilizationStartBps The OUT-side depletion `(pricingReserve − freeReserve) / pricingReserve` (bps) where the
 * surcharge ramp starts: `utilizationKinkBps · borrowLimitBps / BPS`, the borrow cap at a kink of `BPS`.
 * @param freeReserve0 token0's pricing reserve not attributed to debt, the depth a curve residual may draw.
 * @param freeReserve1 As `freeReserve0`, for token1.
 * @param priceBuy The band's upper anchor (WAD, the curve's `get_p · priceScale` orientation), the token1-out
 * execution-basis target.
 * @param priceSell The band's lower anchor (WAD, same axis), the token0-out execution-basis target.
 */
struct FeeParams {
    uint24 lpSwapFeePips;
    uint24 lpSwapOutFeePips;
    uint64 swapFeeGamma;
    uint24 protocolSwapFeePips;
    uint24 utilizationFeeMaxPips;
    uint16 utilizationStartBps;
    uint256 freeReserve0;
    uint256 freeReserve1;
    uint256 priceBuy;
    uint256 priceSell;
}

/**
 * @notice The initialization parameters for a new pair: the identity and infrastructure wiring plus the per-market
 * economic configuration.
 * @param token0 The token0 address.
 * @param token1 The token1 address.
 * @param factory The factory contract address.
 * @param capacityModel The capacity model pricing the per-tick / per-tick-range borrow and lent-order capacity.
 * @param feeCollector The address that will receive the protocol fees.
 * @param config The economic configuration ({PairCreationConfig}), validated by the factory before deployment.
 * @param tier The tick tier, in hundredths of a basis point: tick `t` prices at `(1 + tier · 1e-6)^t` ({TickMath}).
 */
struct InitPairParams {
    IERC20 token0;
    IERC20 token1;
    IUniPoolFactory factory;
    ICapacityModel capacityModel;
    address feeCollector;
    PairCreationConfig config;
    uint24 tier;
}

/**
 * @notice The per-market economic configuration for a new pair ({IUniPoolFactory.createPairWithConfig}), validated
 * against the factory caps; infrastructure (factory, capacity model, fee collector) is read from factory state.
 * @param fees The swap, burn, maker and loan fees, and the protocol fee thresholds.
 * @param interest The interest-rate model and the lend budget.
 * @param borrowRisk The borrow caps, the liquidation penalty, the tick buffer and the tick range size.
 * @param curve The swap spread guard, the Curve V2 pricing-curve and repeg parameters, and the band decay.
 * @param orders The limit-order input floor and the sweep fill cap.
 */
struct PairCreationConfig {
    PairFeeConfig fees;
    PairInterestConfig interest;
    PairBorrowRiskConfig borrowRisk;
    PairCurveConfig curve;
    PairOrderConfig orders;
}

/**
 * @notice The fee group of a {PairCreationConfig}.
 * @param lpSwapFeePips The fee going to liquidity providers.
 * @param protocolSwapFeePips The fee going to the protocol.
 * @param burnFeePips The fee applied when burning liquidity.
 * @param lpSwapOutFeePips The LP fee bound at deep pool imbalance (Curve's `out_fee`); unused while
 * `swapFeeGamma` is 0.
 * @param swapFeeGamma The dynamic-fee `fee_gamma` (WAD); 0 is the static sentinel (LP fee == `lpSwapFeePips`).
 * @param makerFeeLentPips The share of a filled lent (yield-earning) order's mid-rate LP fee (`lpSwapFeePips` on its
 * net maker output) redirected to the maker (<= PIPS); the LP reserve keeps the rest.
 * @param makerFeeNonLentPips The share of a filled non-lent order's mid-rate LP fee redirected to the maker
 * (<= PIPS); the LP reserve keeps the rest.
 * @param utilizationFeeMaxPips The LP utilization surcharge at full depletion of the out-side pricing reserve
 * (0 = disabled); the worst-case total swap fee including it must stay below `liquidationPenaltyBps`.
 * @param utilizationKinkBps The out-side borrow utilization where the surcharge ramp starts (`>= BPS`: only once
 * the borrow cap is full, where every capacity exit is closed).
 * @param protocolLoanFeePips Fee taken on new loans, relative to the borrowed amount, taken in collateral denomination.
 * @param protocolFeeThresholdDigit0 Digit of the realized token0 protocol fee mint and burn pay out at (<= 127).
 * @param protocolFeeThresholdExponent0 Power of ten of the token0 threshold, in raw token units (<= 31).
 * @param protocolFeeThresholdDigit1 Digit of the realized token1 protocol fee mint and burn pay out at (<= 127).
 * @param protocolFeeThresholdExponent1 Power of ten of the token1 threshold, in raw token units (<= 31).
 */
struct PairFeeConfig {
    uint24 lpSwapFeePips;
    uint24 protocolSwapFeePips;
    uint24 burnFeePips;
    uint24 lpSwapOutFeePips;
    uint64 swapFeeGamma;
    uint24 makerFeeLentPips;
    uint24 makerFeeNonLentPips;
    uint24 utilizationFeeMaxPips;
    uint16 utilizationKinkBps;
    uint24 protocolLoanFeePips;
    uint8 protocolFeeThresholdDigit0;
    uint8 protocolFeeThresholdExponent0;
    uint8 protocolFeeThresholdDigit1;
    uint8 protocolFeeThresholdExponent1;
}

/**
 * @notice The interest group of a {PairCreationConfig}, applied to both tokens.
 * @param protocolInterestFeePips The protocol fee taken on collected interests.
 * @param optimalPointBps The optimal utilization rate for lending.
 * @param interestRateBaseBps The base interest rate for lending.
 * @param interestRateOptimalBps The interest rate at the optimal utilization rate.
 * @param interestRateAddBps The additional interest rate at the maximum utilization rate.
 * @param lendFactorBps The per-token lend budget factor in basis points, shared by both tokens.
 */
struct PairInterestConfig {
    uint24 protocolInterestFeePips;
    uint16 optimalPointBps;
    uint32 interestRateBaseBps;
    uint32 interestRateOptimalBps;
    uint32 interestRateAddBps;
    uint32 lendFactorBps;
}

/**
 * @notice The borrow-risk group of a {PairCreationConfig}.
 * @param borrowLimitBps The maximum ratio of all liquidity that can be borrowed.
 * @param lendBorrowBps The borrowable fraction of the lent escrow: side capacity =
 * `borrowLimitBps·pricingReserve + lendBorrowBps·lentTotal`.
 * @param liquidationPenaltyBps The penalty for liquidating a loan (additional collateral required).
 * @param maxBorrowPerTickBps The maximum ratio that can be borrowed on a single tick, compared to the available
 * liquidity.
 * @param maxBorrowPerTickRangeBps The maximum ratio that can be borrowed on a tick range, compared to the
 * available liquidity.
 * @param tickBuffer The minimum tick buffer between the current tick and the liquidation tick.
 * @param tickRangeSize The size of a tick range, in ticks: the span `maxBorrowPerTickRangeBps` applies to.
 */
struct PairBorrowRiskConfig {
    uint16 borrowLimitBps;
    uint16 lendBorrowBps;
    uint16 liquidationPenaltyBps;
    uint32 maxBorrowPerTickBps;
    uint32 maxBorrowPerTickRangeBps;
    int16 tickBuffer;
    uint16 tickRangeSize;
}

/**
 * @notice The swap and curve group of a {PairCreationConfig}.
 * @param swapPriceToleranceBps The maximum allowed spread between the real price and buy/sell prices in basis
 * points; `type(uint16).max` disables the check.
 * @param ann The Curve V2 pre-scaled amplification `A·N^N·A_MULTIPLIER` for the pricing curve.
 * @param gamma The Curve V2 gamma (WAD) for the pricing curve.
 * @param allowedExtraProfit The Curve V2 repeg buffer `allowed_extra_profit` (WAD).
 * @param adjustmentStep The Curve V2 minimum fractional repeg step `adjustment_step` (WAD).
 * @param maTime The Curve V2 price-oracle EMA time constant (seconds); `MIN_MA_TIME..MAX_MA_TIME`.
 * @param priceDecay The lending price-band linear decay window (seconds); must be > 0.
 */
struct PairCurveConfig {
    uint16 swapPriceToleranceBps;
    uint64 ann;
    uint64 gamma;
    uint64 allowedExtraProfit;
    uint64 adjustmentStep;
    uint64 maTime;
    uint64 priceDecay;
}

/**
 * @notice The order group of a {PairCreationConfig}.
 * @param minTokenAmountValue The minimum limit-order input in the 18-decimal value unit, divided by each side's
 * `precision` into that side's raw floor; both the value and the raw floor are enforced on the results, so a
 * low-decimals token needs a proportionally LARGER value here or creation reverts.
 * @param maxFillTicks The per-swap cap on order-bearing ticks a sweep may fill (`1..HARD_MAX_FILL_TICKS`).
 */
struct PairOrderConfig {
    uint128 minTokenAmountValue;
    uint16 maxFillTicks;
}

/**
 * @notice One token side's ledger as the exit preamble ({UniPoolPairState.updateState}, then
 * {UniPoolPairLiquidate.liquidateUntilStable}) leaves it: the state every exit gate prices against. The fields the
 * preamble cannot move (`orderBalance`, `lentOrderTotal`, `supplyBalance`, `fillClaimsOwed`, the fee legs) are read
 * from storage by the consumer and are deliberately absent.
 * @param pricingReserve The side's pricing reserve after the cascade.
 * @param totalBorrowed The side's borrowed-principal mirror after the cascade.
 * @param posFront The debt-like slice of the signed front ledger, `max(frontedYield, 0)`, after the cascade.
 * @param scaledBorrow The side's scaled-debt accumulator after the accrual reset and the cascade.
 * @param interestMultiplier The side's borrow multiplier previewed to `block.timestamp`.
 * @param unrealizedInterestCut The side's tracked, uncashed protocol interest cut after the cascade.
 * @param interestCutFraction The side's carried protocol cut remainder after the accrual (`CUT_FRACTION_SCALE`).
 * @param lentCollatTotal The side's admitted-lent collateral underlying after the seizures.
 * @param collateralBalance The side's collateral escrow after the seizures.
 * @param parked Whether the projected walk left the side parked (the front ceilings then read a zero receivable).
 */
struct ProjectedSide {
    uint256 pricingReserve;
    uint256 totalBorrowed;
    uint256 posFront;
    uint256 scaledBorrow;
    uint256 interestMultiplier;
    uint256 unrealizedInterestCut;
    uint256 interestCutFraction;
    uint256 lentCollatTotal;
    uint256 collateralBalance;
    bool parked;
}

/**
 * @notice The result of a liquidation call.
 * @param liquidatedTicks0 Number of ticks that contained liquidated positions for token0.
 * @param liquidatedTicks1 Number of ticks that contained liquidated positions for token1.
 * @param totalPositions0 Total number of token0 positions that were liquidated.
 * @param totalPositions1 Total number of token1 positions that were liquidated.
 * @param totalAmount0 Total borrowed amount of token0 that was liquidated across all positions.
 * @param totalAmount1 Total borrowed amount of token1 that was liquidated across all positions.
 * @param totalCollateral0 Total collateral amount of token0 that was seized across all positions.
 * @param totalCollateral1 Total collateral amount of token1 that was seized across all positions.
 * @param totalLentCollateral0 The LENT subset of the seized token0 collateral, so the apply site mints
 * `totalSupplyShares` only for the non-lent portion — lent collateral already booked its shares.
 * @param totalLentCollateral1 The LENT subset of the seized token1 collateral (see `totalLentCollateral0`).
 * @param collateralShares0 Summed collateral supply shares the liquidated token1 loans OWNED (posted token0
 * collateral); re-homed exactly into the collateral side's `reserveShares` at the apply site, so the forfeited
 * grown yield returns to the junior LP reserve instead of orphaning in `totalSupplyShares`.
 * @param collateralShares1 Summed collateral supply shares the liquidated token0 loans OWNED (posted token1
 * collateral).
 * @param reserve0 The resulting reserve of token0.
 * @param reserve1 The resulting reserve of token1.
 * @param debtBefore0 The token0 pre-pass aggregate debt — the dead-interest charge basis. A LEVEL, not a flow:
 * where every other leg accumulates across folded passes, this one keeps the FIRST pass's value — the debt at the
 * call's entry ({UniPoolPairLiquidate._foldPass}). Summing the per-pass bases would count debt that survived a pass
 * once per pass it survived, which is not a debt any ledger holds. The commit's own scratch: the one leg the view twin
 * ({UniPoolPairLiquidatePreview.previewPreamble}) leaves zero.
 * @param debtBefore1 The token1 twin of `debtBefore0`.
 * @param frontLoss0 Fronted token0 interest the junior write-downs wrote off (`frontedYield` and `pricingReserve`
 * both drop by it); the reserve the pass keeps in the pair for the senior book is then booked as a prepaid credit,
 * so the settled positive front is at most `max(frontedYield, 0) − frontLoss0`.
 * @param frontLoss1 The token1 twin of `frontLoss0`.
 * @param parked0 Whether the token0 walk stopped with a due tick still in hand at its entry threshold (domain-gate
 * refusal, or the tick budget spent before that tick), the walk plan refused the whole projection
 * ({UniPoolPairLiquidatePreview.planLiquidation} parks each side the projection walked or that holds a tick due at
 * entry, before any tick settles), or a tick is due at the COMMITTED threshold after a keeper pass that settled one
 * ({UniPoolPairLiquidate.liquidateExternal}) or after a bound stopped the preamble's passes — a prefix stop that
 * never reverts; the junior fences key on either side for this transaction, the swap's OUT-side fence on this side
 * alone ({UniPoolPairLiquidate.stabilizeEntryFencedOut}). A pass's commit can RAISE the next threshold (a spot outside
 * the frozen band, an OutOfRatio flip); a later pass also gains a reservation rebuilt against the committed reserves,
 * which can admit ticks this one refused ({UniPoolPairLiquidate._gateAdmitsTick}).
 * @param parked1 The token1 twin of `parked0`.
 */
struct LiquidationResult {
    uint256 liquidatedTicks0;
    uint256 liquidatedTicks1;
    uint256 totalPositions0;
    uint256 totalPositions1;
    uint128 totalAmount0;
    uint128 totalAmount1;
    uint128 totalCollateral0;
    uint128 totalCollateral1;
    uint128 totalLentCollateral0;
    uint128 totalLentCollateral1;
    uint128 collateralShares0;
    uint128 collateralShares1;
    uint128 reserve0;
    uint128 reserve1;
    uint256 debtBefore0;
    uint256 debtBefore1;
    uint128 frontLoss0;
    uint128 frontLoss1;
    bool parked0;
    bool parked1;
}

/**
 * @notice The parameters of the piecewise-linear interest rate model (rate as a function of utilization).
 * @param protocolInterestFeePips The percentage of interests which is taken by the fee collector.
 * @param optimalPointBps The optimal utilization rate for lending.
 * @param interestRateBaseBps The base interest rate for lending.
 * @param interestRateOptimalBps The interest rate at the optimal utilization rate.
 * @param interestRateAddBps The additional rate on top of `interestRateOptimalBps` at maximum utilization.
 */
struct InterestParams {
    uint24 protocolInterestFeePips;
    uint16 optimalPointBps;
    uint32 interestRateBaseBps;
    uint32 interestRateOptimalBps;
    uint32 interestRateAddBps;
}

/**
 * @notice The parameters to create a new loan.
 * @notice Collateral is admitted as PURE CUSTODY. Opting it into the shared lend budget is a SEPARATE call
 * ({IUniPoolPairCore.lendCollateral}) so the asset→share conversion has exactly one site in the pair.
 * @param isToken0 Whether token0 is being borrowed (else token1 is borrowed).
 * @param loanParams The amount borrowed and the liquidation tick for the loan.
 * @param owner The owner of the loan which will be responsible for paying it back and will retrieve the collateral.
 * @param to The address which receives the borrowed tokens.
 * @param callbackData Optional data that gets forwarded to the caller in the payment callback.
 */
struct BorrowParams {
    bool isToken0;
    LoanParams loanParams;
    address owner;
    address to;
    bytes callbackData;
}

/**
 * @notice The parameters to create multiple new loans.
 * @notice Every loan's collateral is admitted as PURE CUSTODY; see {BorrowParams}.
 * @param isToken0 Whether token0 is being borrowed (else token1 is borrowed).
 * @param loanParams The amount borrowed and the liquidation tick for each loans.
 * @param owner The owner of the loan which will be responsible for paying it back and will retrieve the collateral.
 * @param to The address which receives the borrowed tokens.
 * @param callbackData Optional data that gets forwarded to the caller in the payment callback.
 */
struct BorrowMultipleParams {
    bool isToken0;
    LoanParams[] loanParams;
    address owner;
    address to;
    bytes callbackData;
}

/**
 * @notice The amount to borrow on a tick for a loan.
 * @param amountOut Borrowed amount.
 * @param liquidationTick The tick number corresponding to the liquidation price.
 * @param maxCollateralIn The maximum amount of collateral, including the loan fee, that can be used for this loan.
 */
struct LoanParams {
    uint128 amountOut;
    int24 liquidationTick;
    uint128 maxCollateralIn;
}

/**
 * @notice The parameters to (partially) repay a loan; the actor — the caller, or a delegation's signer — must be
 * its owner.
 * @param loanId The unique identifier of the loan to repay.
 * @param amount The amount of initially borrowed tokens that is being paid back, not accounting for interests.
 * @param to The recipient of the released collateral's cash (a re-home credits the loan owner); `address(0)` names
 * the loan owner.
 * @param deadline The deadline timestamp after which the transaction is invalid.
 * @param requireCash Whether released LENT collateral must be paid in cash: reverts instead of re-homing it.
 * @param callbackData Optional data that gets forwarded to the caller in the payment callback.
 */
struct RepayParams {
    LoanId loanId;
    uint128 amount;
    address to;
    uint40 deadline;
    bool requireCash;
    bytes callbackData;
}

/**
 * @notice One entry of a {IUniPoolPairCore.placeOrders} batch: a limit order or a liquidity-position deposit.
 * @param isLiquidity Whether the entry deposits into `tick`'s liquidity cell instead of placing an order.
 * @param inputIsToken0 An order's sold side; unread on a deposit.
 * @param isLent Whether an order opts into lending; unread on a deposit.
 * @param tick The order's tick, or the cell's.
 * @param inputAmount An order's offer; unread on a deposit.
 * @param amount0Max A deposit's most token0; unread on an order.
 * @param amount1Max A deposit's most token1; unread on an order.
 * @param minShares A deposit's fewest shares accepted; unread on an order.
 */
struct OrderPlacement {
    bool isLiquidity;
    bool inputIsToken0;
    bool isLent;
    int24 tick;
    uint128 inputAmount;
    uint128 amount0Max;
    uint128 amount1Max;
    uint128 minShares;
}

/**
 * @notice One exit of a {IUniPoolPairCore.exitOrders} batch, run as its own door would.
 * @param kind The exit's door as its {IUniPoolPairCore.ActionKind}: `CANCEL_ORDER`, `COLLECT_ORDER`, `CLOSE_LIQUIDITY`.
 * @param orderId The order exited; unread on a close.
 * @param amount A cancel's `amountOut` (0 = whole) or a close's `fractionWad`; unread on a collect.
 * @param requireCash A cancel's `requireCash`; unread otherwise.
 * @param tick The closed cell's tick; unread on an order exit.
 */
struct OrderExit {
    uint8 kind;
    uint256 orderId;
    uint256 amount;
    bool requireCash;
    int24 tick;
}

/**
 * @notice The parameters to move a loan to another liquidation tick; the actor must be the loan's owner.
 * @param loanId The unique identifier of the loan to move.
 * @param tick The destination liquidation tick.
 * @param maxCollateralIn The most collateral the move may pull from the caller.
 * @param to The recipient of the released collateral; `address(0)` names the loan owner.
 * @param callbackData Optional data that gets forwarded to the caller in the collateral callback.
 */
struct MoveLoanTickParams {
    LoanId loanId;
    int24 tick;
    uint128 maxCollateralIn;
    address to;
    bytes callbackData;
}

/**
 * @notice One action of a {Delegation}: an owner-gated door and its parameters.
 * @param kind The door, an {IUniPoolPairCore.ActionKind} value.
 * @param data `abi.encode` of the door's parameters, in the door's order and types.
 */
struct Action {
    uint8 kind;
    bytes data;
}

/**
 * @notice The EIP712 delegation an owner signs so that one executor, or anyone, runs `actions` as them. The typed
 * data it signs opens with its own account, `address signer`, the argument of {IUniPoolPairCore.executeFor}.
 * @param actions The actions, run in order and atomically.
 * @param executor The only address allowed to submit it, or `address(0)` for anyone (one-shot, paying only its signer).
 * @param nonce An unordered nonce: consumed on use when one-shot, required unused when reusable.
 * @param deadline The timestamp after which the delegation is invalid.
 * @param reusable Whether the delegation stands until its nonce is invalidated; requires an executor.
 */
struct Delegation {
    Action[] actions;
    address executor;
    uint256 nonce;
    uint40 deadline;
    bool reusable;
}

/**
 * @notice The struct containing the swap parameters.
 * @param amountIn The amount of input tokens being provided for the swap.
 * @param amountOut The amount of output tokens to be received from the swap.
 * @param isToken0Out True if token0 is the output token, false if token1 is the output token.
 * @param to The address that will receive the output tokens.
 * @param callBackData The callback data passed to the swap callback (empty bytes for direct transfers).
 */
struct SwapParams {
    uint128 amountIn;
    uint128 amountOut;
    bool isToken0Out;
    address to;
    bytes callBackData;
}

/**
 * @notice The struct containing the external tick-fill parameters (see {IUniPoolPair.fillTick}).
 * @param isToken0Out True if token0 is the output token (the maker INPUT grid being filled), same direction
 * convention as {SwapParams}.
 * @param tick The exec tick to fill (its static price `B` is the fill price).
 * @param amountIn The maximum GROSS amount of input tokens offered (the fee is charged at the swap rate on the
 * portion actually used).
 * @param amountOut The minimum acceptable output amount (slippage/availability floor).
 * @param to The address that will receive the output tokens.
 */
struct FillTickParams {
    bool isToken0Out;
    int24 tick;
    uint128 amountIn;
    uint128 amountOut;
    address to;
}

/**
 * @notice One wall of a {IUniPoolPairCore.fillTicks} batch.
 * @param tick The exec tick to fill (its static price `B` is the fill price).
 * @param amountOut The minimum acceptable output of this fill (slippage/availability floor).
 */
struct TickFill {
    int24 tick;
    uint128 amountOut;
}

/**
 * @notice The loan-defining data carried by {IUniPoolPairCore.Loan} (one ABI tuple — the flat form does not fit the
 * legacy codegen's stack).
 * @param isToken0 Whether token0 was borrowed.
 * @param tickId The loan's liquidation tick PK (packed tick number + version).
 * @param amount The borrowed principal.
 * @param collateral The posted collateral (other token).
 * @param isLent Whether the collateral was admitted-lent at open.
 * @param collateralShares The collateral-side supply shares the loan owns (0 when non-lent).
 * @param loanFeeAsCollat The fee actually charged (collateral denomination); 0 on the multi-loan path, where the
 * aggregate fee is carried by {IUniPoolPairCore.MultiLoans}.
 * @param entryMultiplier The borrowed side's interest multiplier at open (RAY).
 * @param scaledDebt The loan's scaled-debt slice at open, as its batch record holds it.
 */
struct LoanData {
    bool isToken0;
    TickId tickId;
    uint128 amount;
    uint128 collateral;
    bool isLent;
    uint128 collateralShares;
    uint128 loanFeeAsCollat;
    uint256 entryMultiplier;
    uint128 scaledDebt;
}

/**
 * @notice The settlement breakdown carried by {IUniPoolPairCore.LoanRepaid} (one ABI tuple — the flat form does not
 * fit legacy codegen's stack).
 * @param amount The principal repaid (entry basis, no interest).
 * @param amountWithInterest The debt-token amount settled (the removed scaled-debt slice x M_now/RAY, rounded up).
 * @param remainingAmount The loan principal left open (0 on a full repay).
 * @param remainingCollateral The collateral left escrowed for the remainder.
 * @param collateralWithdrawn The raw collateral principal released from escrow.
 * @param collateralSharesWithdrawn The collateral-side supply shares released (lent loans only, else 0): burned on
 * a cash payout, moved whole to the owner's supply position on a re-home.
 * @param collateralPayout The cash paid: the released shares' image plus the wedge; 0 on a re-home.
 * @param fronted The collateral side's yield leg booked into `frontedYield` by the collateral return.
 * @param collateralWedgeWithdrawn The opt-in wedge released with the slice (lent loans only, else 0).
 * @param remainingScaledDebt The scaled-debt slice left open (0 on a full repay).
 */
struct LoanRepaidData {
    uint128 amount;
    uint256 amountWithInterest;
    uint128 remainingAmount;
    uint128 remainingCollateral;
    uint128 collateralWithdrawn;
    uint128 collateralSharesWithdrawn;
    uint256 collateralPayout;
    uint128 fronted;
    uint256 collateralWedgeWithdrawn;
    uint128 remainingScaledDebt;
}

/**
 * @notice The move carried by {IUniPoolPairCore.LoanTickMoved} (one ABI tuple, as {LoanData}).
 * @param isToken0 Whether token0 was borrowed.
 * @param fromTickId The liquidation tick PK the loan left (packed tick number + version).
 * @param toTickId The liquidation tick PK the loan joined — the new {IUniPoolPairCore.LiquidatedTick} fan-out key.
 * @param collateralBefore The loan's collateral before the move.
 * @param collateralAfter The loan's collateral after the move (pulled above `collateralBefore`, released below).
 */
struct LoanTickMovedData {
    bool isToken0;
    TickId fromTickId;
    TickId toTickId;
    uint128 collateralBefore;
    uint128 collateralAfter;
}

/**
 * @notice The per-side liquidation-pass summary carried by {IUniPoolPairCore.LiquidationCommitted} (one ABI tuple —
 * the flat form does not fit legacy codegen's stack).
 * @param isToken0 Whether token0 was the borrowed side.
 * @param ticksLiquidated Ticks closed by this pass.
 * @param positionsLiquidated Positions closed by this pass.
 * @param principalWrittenOff Borrowed principal written off by this pass (the REQUESTED decrement; the ledger commit
 * clamps its `totalBorrowed` twin at 0 — design-accepted wei dust, see
 * {UniPoolPairLiquidate._updateLiquidationStorage}). It is not the borrowed side's reserve drop: on a defaulted spill
 * whose principal exceeds the pricing reserve, the reserve stops at 0; {IUniPoolPairCore.ReserveSync} carries it.
 * @param collateralSeized Collateral seized into the collateral side's reserve by this pass.
 * @param lentCollateralSeized The LENT subset of `collateralSeized`.
 * @param frontLossWrittenOff Fronted interest written off `frontedYield` (and `pricingReserve`) as a junior loss.
 * @param reserveSharesAbsorbed The borrowed side's `reserveShares` burned by this pass: the LP claim drops by the
 * pass's loss (the removed principal plus the supplier-net interest that died with it) on every pass that has one.
 * With no senior shares outstanding, only the part of the loss above the curve reserve is burned.
 * @param reserveSharesAfter Post-commit borrowed-side `reserveShares`.
 * @param totalSupplySharesAfter Post-commit borrowed-side `totalSupplyShares`.
 * @param collatReserveSharesAfter Post-commit collateral-side `reserveShares` (carries the seize credit).
 * @param collatTotalSupplySharesAfter Post-commit collateral-side `totalSupplyShares`.
 * @param collateralBalanceAfter Post-commit collateral-side escrow aggregate.
 * @param lentCollatTotalAfter Post-commit collateral-side lent-budget occupancy.
 */
struct LiquidationCommittedData {
    bool isToken0;
    uint256 ticksLiquidated;
    uint256 positionsLiquidated;
    uint128 principalWrittenOff;
    uint128 collateralSeized;
    uint128 lentCollateralSeized;
    uint128 frontLossWrittenOff;
    uint128 reserveSharesAbsorbed;
    uint128 reserveSharesAfter;
    uint256 totalSupplySharesAfter;
    uint128 collatReserveSharesAfter;
    uint256 collatTotalSupplySharesAfter;
    uint128 collateralBalanceAfter;
    uint128 lentCollatTotalAfter;
}

/**
 * @notice The flow breakdown carried by {IUniPoolPairCore.Swap} (one ABI tuple — the flat form does not fit the
 * legacy codegen's stack).
 * @param isToken0Out Whether token0 was the taker's OUT token (one direction convention series-wide).
 * @param amountIn The gross IN-token amount charged (fee included).
 * @param amountOut The total OUT-token amount delivered (wall fills + curve residual).
 * @param totalSwapFeePips The swap fee rate, resolved once for the whole swap.
 * @param lpFee The LP fee retained in the in-side reserve (net of `makerFee`) — except on the fee-to-dust path (a
 * zero-residual harvest over an already-unpriceable curve), where it is credited as supply shares + `reserveDust`
 * instead of `pricingReserve`.
 * @param makerFee The LP-fee share redirected to filled order makers (reserved into `fillClaimsOwed`, or carried with
 * a flipped tranche's proceeds into the flip cell; never the reserve; 0 on a wall-free swap).
 * @param protocolFee The protocol fee accrued to the in-side pot.
 * @param wallOut The wall-delivered output (`amountOut − residualOut`).
 * @param residualNetIn The net input routed to the curve.
 * @param residualOut The curve-delivered output.
 */
struct SwapFlowData {
    bool isToken0Out;
    uint128 amountIn;
    uint128 amountOut;
    uint24 totalSwapFeePips;
    uint128 lpFee;
    uint128 makerFee;
    uint128 protocolFee;
    uint256 wallOut;
    uint256 residualNetIn;
    uint256 residualOut;
}

/// @notice The site that admitted an LP-reserve yield advance, carried by {IUniPoolPairCore.YieldFronted}.
/// @param FILL A swap's or fillTick's wall fills advanced their makers' unrealized yield (one booking per call).
/// @param CANCEL A lent limit-order cancel advanced its resting yield.
/// @param UNLEND_SUPPLY A supply unlend advanced its accrued yield.
/// @param REPAY_COLLATERAL A loan repay advanced the grown collateral return.
/// @param UNLEND_COLLATERAL A collateral unlend advanced its crystallized yield.
/// @param BURN An LP burn advanced the interest leg of its payout.
enum FrontReason {
    FILL,
    CANCEL,
    UNLEND_SUPPLY,
    REPAY_COLLATERAL,
    UNLEND_COLLATERAL,
    BURN
}

/**
 * @notice The order-defining data carried by {IUniPoolPairCore.OrderPlaced} (one ABI tuple — the flat form does not
 * fit legacy codegen's stack).
 * @param inputIsToken0 Whether the deposited input is token0.
 * @param isLent Whether the order was admitted LENT (yield leg; selects the `execTick` sub-bucket over `execTickDead`).
 * @param bucketTickId The joined sub-bucket's PK (packed tick number + that sub-bucket's current version).
 * @param priceB The tick's static execution price `B` (WAD, coin0/coin1).
 * @param inputAmount The raw deposited principal.
 * @param inputShares The yield-leg supply shares booked (0 for a non-lent order).
 * @param entryFactor The sub-bucket factor recorded at entry (immunizes the order from prior fills).
 * @param entryScale The sub-bucket's scale at entry: the units of the norms the order registered.
 * @param yieldAccEntry The sub-bucket's `yieldFillAcc` at entry (the reward-debt basis).
 * @param orderBalanceAfter Post-op input-side order escrow aggregate.
 * @param lentOrderTotalAfter Post-op input-side admitted-lent order occupancy.
 * @param remainingFactor The joined sub-bucket's post-op factor.
 * @param count The joined sub-bucket's post-op member count.
 * @param orderNormShares The joined sub-bucket's post-op share norm (lent placement; 0 and unchanged otherwise).
 * @param restingShares The joined sub-bucket's post-op resting shares (lent placement; 0 and unchanged otherwise).
 * @param orderYieldPrincipalNorm The post-op yield principal norm (lent placement; 0 and unchanged otherwise).
 * @param orderFixedNorm The post-op dead principal norm (non-lent placement; 0 and unchanged otherwise).
 * @param filledYieldValue The joined sub-bucket's post-op custody mirror.
 * @param batchKey The key of the record the order is written in: its placement's first order id, tagged.
 */
struct OrderPlacedData {
    bool inputIsToken0;
    bool isLent;
    TickId bucketTickId;
    uint256 priceB;
    uint128 inputAmount;
    uint256 inputShares;
    uint256 entryFactor;
    uint256 entryScale;
    uint256 yieldAccEntry;
    uint128 orderBalanceAfter;
    uint128 lentOrderTotalAfter;
    uint256 remainingFactor;
    uint256 count;
    uint256 orderNormShares;
    uint256 restingShares;
    uint256 orderYieldPrincipalNorm;
    uint256 orderFixedNorm;
    uint256 filledYieldValue;
    uint256 batchKey;
}

/**
 * @notice The data of {IUniPoolPairCore.OrderFilled}: one sub-bucket fill's amounts and the slot's fields after it.
 * @param inputIsToken0 Whether the maker INPUT side is token0 (== the taker OUT side).
 * @param isLent Which sub-bucket filled (the `(tick, version)` pair alone is ambiguous across the two sub-buckets).
 * @param filledInput The maker input consumed by this fill.
 * @param makerOutput The fill's gross maker proceeds (taker IN at `B`, fee-free).
 * @param makerFee The LP-fee share redirected to this sub-bucket's makers on this fill.
 * @param remainingFactorAfter The slot's factor after the fill, before a rescale lifts it; 0 when consumed whole.
 * @param massClosed Whether the fill closed the slot (its version bumped); false with a 0 factor: drained in place.
 * @param outputOwedAfter The slot's reserved OUTPUT pot after the fill (a closed slot's parked pot).
 * @param filledYieldValueAfter The slot's custody mirror after the fill.
 * @param yieldFillAccAfter The slot's reward-debt accumulator after the fill (a closed slot's parked accumulator).
 * @param restingSharesAfter The slot's exact outstanding supply shares after the fill (0 on a non-lent slot).
 */
struct OrderFilledData {
    bool inputIsToken0;
    bool isLent;
    uint256 filledInput;
    uint256 makerOutput;
    uint256 makerFee;
    uint256 remainingFactorAfter;
    bool massClosed;
    uint256 outputOwedAfter;
    uint256 filledYieldValueAfter;
    uint256 yieldFillAccAfter;
    uint256 restingSharesAfter;
}

/**
 * @notice The settle data carried by {IUniPoolPairCore.OrderCollected} (one ABI tuple — the flat form does not fit
 * legacy codegen's stack). Carries the order's rewritable fields as the call leaves them in storage (`new*`), so an
 * indexer mirrors the record without reading storage: a partial cancel rewrites the anchors (`newInputAmount`,
 * `newInputShares`), a collect re-snaps `newYieldAccEntry` only and repeats the anchors, and `newEntryFactor` never
 * changes. The anchors are not the order's resting part, which is derived from the bucket's `remainingFactor`
 * ({UniPoolPairLimitOrderExit._restingAt}).
 * @param bucketTickId The settled sub-bucket's PK (the order's recorded `bucketVersion` — possibly a closed slot).
 * @param inputIsToken0 Whether the order's INPUT side is token0; the OUTPUT-side `fillClaimsOwedAfter` is the
 * opposite side. Self-contained: neither `bucketTickId` nor `orderId` encodes the side.
 * @param isLent Which sub-bucket the order rests in.
 * @param filledValueSettled The OUTPUT settled by THIS call — a per-call delta, never a running total: what the
 * settle actually drew (each leg capped at its live sub-pot; a claimant that finds the pot drained reads zero),
 * never the raw reward-debt reconstruction. Always equal to `collectedOutput` — both legs settle in OUTPUT units on
 * every order, lent or not — and kept as its own field so the event's ABI is unchanged; an indexer scales it by the
 * OUTPUT decimals.
 * @param collectedOutput The real OUTPUT delivered from the claim pots.
 * @param pruned Whether the order was deleted (fully filled or cancelled); a whole cancel that settled nothing
 * emits no {IUniPoolPairCore.OrderCollected} at all, and its {IUniPoolPairCore.OrderCancelled} carries the marker.
 * @param newInputAmount The raw-principal anchor after the call (0 when pruned).
 * @param newInputShares The yield-leg share anchor after the call (0 when pruned).
 * @param newEntryFactor The entry factor, frozen at placement (0 when pruned).
 * @param newYieldAccEntry The reward-debt basis after the call (0 when pruned).
 * @param fillClaimsOwedAfter Post-settle OUTPUT-side reserved fill claims aggregate.
 */
struct OrderCollectedData {
    TickId bucketTickId;
    bool inputIsToken0;
    bool isLent;
    uint256 filledValueSettled;
    uint256 collectedOutput;
    bool pruned;
    uint128 newInputAmount;
    uint256 newInputShares;
    uint256 newEntryFactor;
    uint256 newYieldAccEntry;
    uint256 fillClaimsOwedAfter;
}

/**
 * @notice The sub-bucket snapshot carried by {IUniPoolPairCore.ExecBucketUpdated} after a resting-leg cancel or a
 * liquidity cell's booking or redemption, a FRESH slot's on {IUniPoolPairCore.ExecBucketPotUpdated} (one ABI tuple —
 * the flat form does not fit legacy codegen's stack). Replaying these with the fields {OrderPlacedData},
 * {OrderFilledData}
 * and {ExecBucketRescaledData} carry and the two settle events reproduces the current slot's ExecMath factor/pot state
 * exactly — no off-chain replica needed. No snapshot is of a closed (version-bumped) slot: a whole consume reports it
 * on {OrderFilledData} (`massClosed`), and its claimants' settles on {IUniPoolPairCore.ClosedSlotSettled}.
 * @param inputIsToken0 Whether the sub-bucket's maker INPUT side is token0.
 * @param isLent Which sub-bucket (lent `execTick` / non-lent `execTickDead`).
 * @param remainingFactor The sub-bucket's shared depletion factor (0 after a total reset).
 * @param count Member orders resting on the slot.
 * @param orderNormShares Σ normalized yield-leg shares.
 * @param orderFixedNorm Σ normalized dead-leg static principal.
 * @param restingShares The bucket's exact outstanding supply shares (ledger, not a reconstruction).
 * @param orderYieldPrincipalNorm Σ normalized yield-leg raw principal.
 * @param outputOwed Reserved OUTPUT-token underlying owed to this slot's makers.
 * @param fixedOutputOwed The dead-leg sub-account of `outputOwed`.
 * @param filledYieldValue The slot's raw CUSTODY mirror (escrowed principal in, fill and exit custody debits out),
 * LENT and NON-LENT alike.
 * @param yieldFillAcc The reward-debt accumulator (monotone): kept fill OUTPUT per unit of registered weight —
 * `orderNormShares` on a LENT slot, the PLAIN fixed norm on a NON-LENT one.
 * @param potNorm The flip-cell pot's share of `orderFixedNorm` (0 on a lent slot).
 */
struct ExecBucketData {
    bool inputIsToken0;
    bool isLent;
    uint256 remainingFactor;
    uint256 count;
    uint256 orderNormShares;
    uint256 orderFixedNorm;
    uint256 restingShares;
    uint256 orderYieldPrincipalNorm;
    uint256 outputOwed;
    uint256 fixedOutputOwed;
    uint256 filledYieldValue;
    uint256 yieldFillAcc;
    uint256 potNorm;
}

/**
 * @notice The rescale data carried by {IUniPoolPairCore.ExecBucketRescaled} (one ABI tuple): the slot's new scale,
 * the accumulator the ended scale closed at, and the fields the rescale rewrote — the lifted factor and the leg's two
 * floored norms (the other leg's two are 0 by construction; the exact `restingShares` ledger is not a norm and does
 * not move). No snapshot follows a fill, so these are the slot's post-rescale values.
 * @param inputIsToken0 Whether the sub-bucket's maker INPUT side is token0.
 * @param isLent Which sub-bucket (lent `execTick` / non-lent `execTickDead`).
 * @param scale The sub-bucket's new scale: a member registered at scale `s` floors its norm `scale − s` times.
 * @param scaleEndAcc The `yieldFillAcc` scale `scale − 1` ended at, the triggering fill included.
 * @param remainingFactor The factor after the lift (`SCALE_STEP` times the post-fill one).
 * @param orderNormShares Σ normalized yield-leg shares after the floor (lent slot).
 * @param orderYieldPrincipalNorm Σ normalized yield-leg raw principal after the floor (lent slot).
 * @param orderFixedNorm Σ normalized dead-leg static principal after the floor (non-lent slot).
 * @param potNorm The flip-cell pot's share of `orderFixedNorm` after the floor (non-lent slot).
 */
struct ExecBucketRescaledData {
    bool inputIsToken0;
    bool isLent;
    uint64 scale;
    uint256 scaleEndAcc;
    uint256 remainingFactor;
    uint256 orderNormShares;
    uint256 orderYieldPrincipalNorm;
    uint256 orderFixedNorm;
    uint256 potNorm;
}

/**
 * @notice A token within a pair.
 * @param pair The address of the pair.
 * @param isToken0 True to target token0, false to target token1.
 */
struct PairToken {
    IUniPoolPair pair;
    bool isToken0;
}

/**
 * @notice Calculates the next loan ID.
 * @param loanId The current loan ID.
 * @return next_ The next loan ID.
 */
function next(LoanId loanId) pure returns (LoanId next_) {
    next_ = LoanId.wrap(LoanId.unwrap(loanId) + 1);
}

/**
 * @notice Checks if two loan IDs are equal.
 * @param a The first loan ID.
 * @param b The second loan ID.
 * @return isEqual_ Whether `a` and `b` are equal.
 */
function isEqual(LoanId a, LoanId b) pure returns (bool isEqual_) {
    isEqual_ = LoanId.unwrap(a) == LoanId.unwrap(b);
}

using { next, isEqual as == } for LoanId global;
