// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

/// @title The commit phase of a liquidation pass
/// @notice Writes a finished walk's totals into the pair: borrowed-side settlement, seized collateral credited to the
/// other side, the junior write-down, and the two commit events. Split out of {UniPoolPairLiquidate} along the one
/// seam a pass crosses once, so that library fits EIP-170 at the configured optimizer run count; the walk's
/// per-tick loop stays where it was.
library UniPoolPairLiquidateCommit {
    using SafeCastLib for uint256;
    using FixedPointMathLib for uint256;

    /// @notice Both sides' junior write-down outcomes, held between the write-downs and the two emits.
    /// @dev One stack slot instead of four. {_updateLiquidationStorage} is `internal`, so its body is inlined
    /// into every caller — including unit harnesses whose own ABI decode shares the frame — and under via-IR
    /// four live locals here put that frame one slot past the stack limit. Do not expand back to locals.
    /// @param absorbed0 Token0 loss absorbed by the junior book.
    /// @param frontLoss0 Token0 loss written down against the front.
    /// @param absorbed1 Token1 loss absorbed by the junior book.
    /// @param frontLoss1 Token1 loss written down against the front.
    struct WriteDownLegs {
        uint128 absorbed0;
        uint128 frontLoss0;
        uint128 absorbed1;
        uint128 frontLoss1;
    }

    /// @notice Commits a finished liquidation walk to storage: settles the borrowed sides, credits the seized
    /// collateral, writes the junior loss down and emits the commit events.
    /// @param lastLiqTick0 The last token0 tick the walk liquidated, `type(int24).max` when the side was idle.
    /// @param lastLiqTick1 The last token1 tick the walk liquidated, `type(int24).max` when the side was idle.
    /// @param result The walk's accumulated totals.
    /// @return result_ The same totals with each side's front loss folded in.
    function commit(int24 lastLiqTick0, int24 lastLiqTick1, LiquidationResult memory result)
        external
        returns (LiquidationResult memory result_)
    {
        _updateLiquidationStorage(Utils._getMainStorage(), lastLiqTick0, lastLiqTick1, result);
        result_ = result;
    }

    /// @notice Commits a pass's liquidation to storage in phases: both sides' reserves and settled debt, then both
    /// seizure credits, then both junior write-downs.
    /// @param s The pair's main storage.
    /// @param lastLiqTick0 The last (highest) liquidated token0 tick (`int24.max` if that side liquidated nothing).
    /// @param lastLiqTick1 The last (highest) liquidated token1 tick (`int24.max` if that side liquidated nothing).
    /// @param result The accumulated liquidation results.
    function _updateLiquidationStorage(
        IUniPoolPairCore.Storage storage s,
        int24 lastLiqTick0,
        int24 lastLiqTick1,
        LiquidationResult memory result
    ) internal {
        bool liq0 = lastLiqTick0 != type(int24).max;
        bool liq1 = lastLiqTick1 != type(int24).max;
        // phased commit: BOTH sides' reserves first, seizure share credits second, junior write-downs LAST — a
        // per-side interleaving sizes a write-down off a `pricingReserve` already holding the other side's seized
        // inflow then credits the same seizure again as shares, and re-assigns a `pricingReserve` the other side's
        // write-down had just cut
        // both reserve legs clamp (see {_updateStateAndResult}) — a DEFAULTED spill floors `pricingReserve` at 0
        // while `totalBorrowed` keeps falling, so the escrow spill shrinks and heals to 0; makers stay senior via
        // the intact `orderBalance`, the loss lands on the junior LP slice (`L` up-only)
        s.token0.pricingReserve = result.reserve0;
        s.token1.pricingReserve = result.reserve1;
        if (liq0) {
            _settleBorrowedSide(s.token0, result.totalAmount0, lastLiqTick0);
            _creditSeizedCollateral(
                s.token1, result.totalCollateral1, result.totalLentCollateral1, result.collateralShares1
            );
        }
        if (liq1) {
            _settleBorrowedSide(s.token1, result.totalAmount1, lastLiqTick1);
            _creditSeizedCollateral(
                s.token0, result.totalCollateral0, result.totalLentCollateral0, result.collateralShares0
            );
        }
        // STEP 3: junior write-downs off the SETTLED ledger — after STEP 1's scaled-debt removal, the pR/tB commits
        // and BOTH sides' seizure credits above; nothing re-writes `pricingReserve` past this point
        WriteDownLegs memory legs;
        if (liq0) {
            (legs.absorbed0, legs.frontLoss0) = _commitJuniorWriteDown(s.token0, true, result);
            result.frontLoss0 += legs.frontLoss0;
        }
        if (liq1) {
            (legs.absorbed1, legs.frontLoss1) = _commitJuniorWriteDown(s.token1, false, result);
            result.frontLoss1 += legs.frontLoss1;
        }
        State._tagSync(State.SYNC_RESERVE | State.SYNC_FEE | State.SYNC_SHARES0 | State.SYNC_SHARES1);
        // the *After event fields are the FINAL post-pass ledgers: both write-downs land before either emit
        if (liq0) {
            State._tagDebtSync(true);
            _emitLiquidationCommitted(true, s.token0, s.token1, result, legs.absorbed0, legs.frontLoss0);
        }
        if (liq1) {
            State._tagDebtSync(false);
            _emitLiquidationCommitted(false, s.token1, s.token0, result, legs.absorbed1, legs.frontLoss1);
        }
    }

    /// @notice Settles one borrowed side's loan ledger for a pass (its junior write-down runs later, in phase 3).
    /// @param token Storage pointer to the borrowed token data.
    /// @param totalAmount The defaulted borrowed principal removed from the side.
    /// @param lastLiquidatedTick The last (highest) liquidated tick used as the new-lowest-tick search start.
    function _settleBorrowedSide(TokenStorage storage token, uint128 totalAmount, int24 lastLiquidatedTick) private {
        // zeroFloorSub: post-settle tick amounts can over-claim the DOWN-rounded `totalBorrowed` mirror by
        // object-count-bounded wei dust; liquidation must never revert, wei-low is conservative
        token.totalBorrowed = uint128(uint256(token.totalBorrowed).zeroFloorSub(totalAmount));
        token.lowestTick = State._findLowestTick(token.tickBitmap, lastLiquidatedTick, Utils._getMainStorage().tickGrid);
    }

    /// @notice STEP 2: credits one side's seized collateral into its reserve share ledger.
    /// @param collateralToken Storage pointer to the collateral token data.
    /// @param seizedCollateral The seized collateral already committed into the side's `pricingReserve`.
    /// @param lentSeized The LENT subset of `seizedCollateral` (already had shares from its lend opt-in).
    /// @param seizedShares Σ owned collateral shares of the liquidated LENT loans, re-homed into `reserveShares`.
    function _creditSeizedCollateral(
        TokenStorage storage collateralToken,
        uint128 seizedCollateral,
        uint128 lentSeized,
        uint128 seizedShares
    ) private {
        // STEP 2 (seized value flows to LPs): the seized collateral entered `pricingReserve` in phase 1 and must
        // stay wedge-backed (LP basis_c >= pR_c); split it by the binary lend factor, zeroFloorSub guards seizure
        // dust — liquidation must never revert
        collateralToken.lentCollatTotal = uint128(uint256(collateralToken.lentCollatTotal).zeroFloorSub(lentSeized));
        uint128 nonLentSeized = uint128(uint256(seizedCollateral).zeroFloorSub(lentSeized));
        // the non-lent subset (non-lent collateral plus every lent loan's opt-in wedge) owns no shares: credit it
        // like a mint deposit, rs + tss in lockstep. The lent subset's shares (Σ TickData.collateralShares) re-home
        // INTEGRALLY into `reserveShares`, so the forfeited grown value returns to the LP reserve that fronted the
        // yield. Each lent principal is the price its shares cost, so their image can sit under the lent subset by
        // the sub-unit roundings the pool kept: fold that unrepresented remainder like a non-lent deposit, to the
        // RAY fraction, else the backing wedge (LP basis_c >= pR_c) loses it at the seizure
        (uint256 unrepresented, uint256 unrepresentedFraction) =
            SupplyIndex._unrepresented(lentSeized, seizedShares, collateralToken.supplyIndex);
        State._creditReserveInflow(collateralToken, uint256(nonLentSeized) + unrepresented, unrepresentedFraction);
        collateralToken.reserveShares += seizedShares;
    }

    /// @notice One side's phase-3 commit: the front write-off, the dead-interest charge, then the junior write-down
    /// (own frame — keeps {_updateLiquidationStorage} off stack-too-deep).
    /// @param token Storage pointer to the borrowed side.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param result The pass accumulator.
    /// @return absorbed_ The junior slice consumed by the loss (shares).
    /// @return frontLoss_ The fronted interest written off as a junior loss.
    function _commitJuniorWriteDown(TokenStorage storage token, bool isToken0, LiquidationResult memory result)
        private
        returns (uint128 absorbed_, uint128 frontLoss_)
    {
        uint256 debtBefore = isToken0 ? result.debtBefore0 : result.debtBefore1;
        uint128 principalRemoved = isToken0 ? result.totalAmount0 : result.totalAmount1;
        // one post-settle aggregate for every leg: the cut settle, the charge and the write-down price the SAME
        // settled ledger
        uint256 debtAfter = SupplyIndex._aggregateDebt(token.scaledBorrow, token.interestMultiplier);
        // settle the tracked cut FIRST: the pass's dead cut sizes the supplier-net dead interest below, and the
        // surviving cut is what the write-down nets out of the surviving receivable
        uint256 deadCut = _settleUnrealizedCut(token, debtAfter, debtBefore, principalRemoved);
        (absorbed_, frontLoss_) = _chargeAndWriteDown(token, isToken0, debtAfter, debtBefore, principalRemoved, deadCut);
    }

    /// @notice The front write-off, the dead-interest charge and the junior write-down, then the prepaid credit for the
    /// reserve they moved off the curve without moving its cash (own frame — keeps {_commitJuniorWriteDown} off
    /// stack-too-deep).
    /// @param token Storage pointer to the borrowed side.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param debtAfter The side's post-settle aggregate debt.
    /// @param debtBefore The side's pre-pass aggregate debt ({LiquidationResult}.debtBefore).
    /// @param principalRemoved The pass's removed principal.
    /// @param deadCut The tracked protocol cut written off with the pass's dead interest ({_settleUnrealizedCut}).
    /// @return absorbed_ The junior slice consumed by the loss (shares).
    /// @return frontLoss_ The fronted interest written off as a junior loss.
    function _chargeAndWriteDown(
        TokenStorage storage token,
        bool isToken0,
        uint256 debtAfter,
        uint256 debtBefore,
        uint128 principalRemoved,
        uint256 deadCut
    ) private returns (uint128 absorbed_, uint128 frontLoss_) {
        uint256 reserveBefore = token.pricingReserve;
        // front first: the charge is capped at the dead interest the front write-off leaves
        frontLoss_ = _writeOffFront(token, isToken0, debtAfter);
        // the charge only moves reserve between the junior claim's legs; the loss burn below sizes the claim
        _chargeDeadSupplierInterest(token, debtAfter, debtBefore, principalRemoved, deadCut, frontLoss_);
        // the curve lost the un-backed advance for good: `pricingReserve` and `frontedYield` drop together, so the
        // reserve-netting reads (`pricingReserve − frontedYield`) are unchanged
        absorbed_ = _absorbJuniorLoss(
            token,
            uint256(token.pricingReserve).zeroFloorSub(frontLoss_),
            Liquidate._passLoss(debtBefore, debtAfter, token.totalBorrowed, principalRemoved, deadCut)
        );
        // the senior charge and the claim cap keep their cash in the pair: unbooked, an exit books it as an advance
        // and a later default writes it off the reserve a second time
        _bookHeldReserve(token, isToken0, (reserveBefore - token.pricingReserve).zeroFloorSub(frontLoss_));
    }

    /// @notice Commits {_juniorLoss} to one side's reserve, share and dust ledgers (own frame — keeps
    /// {_commitJuniorWriteDown} off stack-too-deep, legacy codegen).
    /// @param token Storage pointer to the borrowed side.
    /// @param pricingReserve The side's reserve after the principal, charge and front legs.
    /// @param loss The value the pass took out of the side's claims.
    /// @return absorbed_ The reserve shares burned.
    function _absorbJuniorLoss(TokenStorage storage token, uint256 pricingReserve, uint256 loss)
        private
        returns (uint128 absorbed_)
    {
        (uint256 absorbed, uint256 reserveDust, uint256 reserveDustFraction, uint256 cappedReserve) = Liquidate._juniorLoss(
            token.reserveShares,
            token.totalSupplyShares,
            token.reserveDust,
            token.reserveDustFraction,
            pricingReserve,
            loss,
            token.supplyIndex
        );
        // SAFETY: the reserve and the shares only shrink from their uint128-born ledgers, the re-banked dust stays
        // under one share price plus a unit and the fraction under RAY
        // forge-lint: disable-next-line(unsafe-typecast)
        token.pricingReserve = uint128(cappedReserve);
        // forge-lint: disable-next-line(unsafe-typecast)
        absorbed_ = uint128(absorbed);
        token.reserveShares -= absorbed_;
        token.totalSupplyShares -= absorbed_;
        // forge-lint: disable-next-line(unsafe-typecast)
        token.reserveDust = uint128(reserveDust);
        // forge-lint: disable-next-line(unsafe-typecast)
        token.reserveDustFraction = uint96(reserveDustFraction);
    }

    /// @notice Books reserve a write-down moved off the curve while its cash stayed in the pair: past the front, it
    /// first returns the advance the write-down abandons to the surplus (with the credit earlier passes booked), then
    /// becomes a prepaid credit, the way {UniPoolPairMint} books wedge-share cash; emits
    /// {IUniPoolPairCore.FrontingUnwound}.
    /// @param token Storage pointer to the borrowed side.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param heldReserve The reserve the pass moved off the curve beyond its front write-off (underlying).
    function _bookHeldReserve(TokenStorage storage token, bool isToken0, uint256 heldReserve) private {
        bool creditReturned;
        if (token.surplusAdvanced) {
            uint256 released;
            (released, creditReturned) = _releaseAbandonedAdvance(token, heldReserve);
            heldReserve -= released;
        }
        if (heldReserve == 0 && !creditReturned) return;
        int256 frontedAfter = int256(token.frontedYield) - heldReserve.toInt256();
        // saturate, never revert, as {UniPoolPairMint._bookWedgeCash}; unlike it, the event carries the requested
        // `heldReserve`, above the booked decrease on saturation
        if (frontedAfter < type(int128).min) frontedAfter = type(int128).min;
        token.frontedYield = SafeCastLib.toInt128(frontedAfter);
        emit IUniPoolPairCore.FrontingUnwound(isToken0, heldReserve.toUint128(), token.frontedYield, false);
    }

    /// @notice Moves the senior slice of the pass's written-off SUPPLIER-NET interest out of the curve reserve,
    /// floored at zero: the seniors' now-unbacked interest is backed by reserve the curve no longer trades. The
    /// junior claim itself is cut by the loss burn ({_juniorLoss}), so this charge only re-labels value between
    /// that claim's principal and interest legs; the cash stays in the pair as a prepaid credit ({_bookHeldReserve}).
    /// @param token Storage pointer to the borrowed side (post-settle).
    /// @param debtAfter The side's post-settle aggregate debt.
    /// @param debtBefore The side's pre-pass aggregate debt ({LiquidationResult}.debtBefore).
    /// @param principalRemoved The pass's removed principal.
    /// @param deadCut The tracked protocol cut written off with the pass's dead interest ({_settleUnrealizedCut}).
    /// @param frontLoss The pass's front write-off ({_writeOffFront}).
    function _chargeDeadSupplierInterest(
        TokenStorage storage token,
        uint256 debtAfter,
        uint256 debtBefore,
        uint128 principalRemoved,
        uint256 deadCut,
        uint256 frontLoss
    ) private {
        // a senior book is charged at most the growth it still holds: one that entered after the interest accrued
        // holds none of it
        uint256 seniorNet = FixedPointMathLib.min(
            Liquidate._deadSupplierCharge(
                debtBefore,
                debtAfter,
                principalRemoved,
                token.reserveShares,
                token.totalSupplyShares,
                deadCut,
                frontLoss
            ),
            Liquidate._seniorGrowth(
                token.reserveShares,
                token.totalSupplyShares,
                token.supplyIndex,
                uint256(token.supplyBalance) + token.lentOrderTotal + token.lentCollatTotal
            )
        );
        if (seniorNet == 0) {
            return;
        }
        // clamp chain, the same shape as the principal clamp — one depleting reserve across every charge
        token.pricingReserve = uint128(uint256(token.pricingReserve).zeroFloorSub(seniorNet));
    }

    /// @notice Writes off the front the surviving receivable no longer backs.
    /// @param token Storage pointer to the BORROWED side.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param debtAfter The side's post-settle aggregate debt (`ceil(sb·M/RAY)`).
    /// @return frontLoss_ The fronted interest written off as a realized junior loss.
    function _writeOffFront(TokenStorage storage token, bool isToken0, uint256 debtAfter)
        private
        returns (uint128 frontLoss_)
    {
        // front unwind at liquidation (no cash arrives): fronted interest the surviving SUPPLIER-NET receivable can
        // no longer back is written off — at the terminal (tb == 0) the whole front, no phantom carried. NET, not
        // gross: a front retained inside the fee pot's cut slice double-promises the arriving repay cash.
        // POSITIVE part only: the prepaid credit (negative ledger) is cash-backed and survives the write-off
        int128 frontSigned = token.frontedYield;
        // SAFETY: the ternary guards the positive branch, so the int128 -> uint128 reinterpretation is exact
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 front = frontSigned > 0 ? uint256(uint128(frontSigned)) : 0;
        // the surviving cut is the TRACKED one, already settled for this pass by {_settleUnrealizedCut}
        uint256 retainable = Liquidate._retainableFront(
            Liquidate._survivingSupplierInterest(debtAfter, token.totalBorrowed, token.unrealizedInterestCut),
            token.scaledBorrow,
            token.interestMultiplier,
            token.totalBorrowed,
            token.unrealizedInterestCut,
            token.interestCutFraction
        );
        // SAFETY: bounded by the int128-born positive slice it is clamped from
        frontLoss_ = uint128(front.zeroFloorSub(retainable));
        // SAFETY: min() of an int128-born positive slice
        uint128 frontedAfter = uint128(FixedPointMathLib.min(front, retainable));
        if (frontSigned > 0) {
            // SAFETY: `frontedAfter <= front <= int128.max`
            // forge-lint: disable-next-line(unsafe-typecast)
            token.frontedYield = int128(frontedAfter);
        }
        if (frontLoss_ > 0) {
            emit IUniPoolPairCore.FrontingUnwound(isToken0, frontLoss_, token.frontedYield, true);
        }
    }

    /// @notice Releases the surplus advance the surviving receivable no longer backs past the front the held cash
    /// leaves: its interest died, and the junior claim bore it with the whole pass loss.
    /// @param token Storage pointer to the BORROWED side, its front written off.
    /// @param heldReserve The reserve the pass moved off the curve beyond its front write-off (underlying).
    /// @return released_ The held cash past the front that returns the released advance to the surplus.
    /// @return creditReturned_ Whether the standing credit returned the rest of it.
    function _releaseAbandonedAdvance(TokenStorage storage token, uint256 heldReserve)
        private
        returns (uint256 released_, bool creditReturned_)
    {
        int128 front = token.frontedYield;
        // SAFETY: the ternary guards the positive branch, so the int128 -> uint128 reinterpretation is exact
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 posFront = front > 0 ? uint256(uint128(front)) : 0;
        // the held cash reimburses the front first, as a repay's would: the advance keeps the receivable past the rest
        uint256 abandoned = Claim.clampSurplusAdvance(token, _advanceRoom(token, posFront.zeroFloorSub(heldReserve)));
        released_ = FixedPointMathLib.min(abandoned, heldReserve.zeroFloorSub(posFront));
        // an earlier pass booked its held cash as credit while the advance still stood: that cash returns the rest
        if (front < 0 && abandoned > released_) {
            // SAFETY: `0 < -front <= 2^127`; the sum stays in `[front, 0]`, inside int128
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 fromCredit = FixedPointMathLib.min(abandoned - released_, uint256(-int256(front)));
            // forge-lint: disable-next-line(unsafe-typecast)
            token.frontedYield = int128(int256(front) + int256(fromCredit));
            creditReturned_ = true;
        }
    }

    /// @param token Storage pointer to the BORROWED side, its front written off.
    /// @param posFront The positive front the surviving receivable backs ahead of the advance.
    /// @return room_ The surviving supplier-net receivable a surplus advance may keep past `posFront`.
    function _advanceRoom(TokenStorage storage token, uint256 posFront) private view returns (uint256 room_) {
        uint256 retainable = Liquidate._retainableFront(
            Liquidate._survivingSupplierInterest(
                SupplyIndex._aggregateDebt(token.scaledBorrow, token.interestMultiplier),
                token.totalBorrowed,
                token.unrealizedInterestCut
            ),
            token.scaledBorrow,
            token.interestMultiplier,
            token.totalBorrowed,
            token.unrealizedInterestCut,
            token.interestCutFraction
        );
        room_ = retainable.zeroFloorSub(posFront);
    }

    /// @notice Settles one side's tracked unrealized cut for the pass ({_splitPassCut}), writing the survivors'
    /// slice back to storage.
    /// @param token Storage pointer to the borrowed side (post-settle).
    /// @param debtAfter The side's post-settle aggregate debt.
    /// @param debtBefore The side's pre-pass aggregate debt ({LiquidationResult}.debtBefore).
    /// @param principalRemoved The pass's removed principal.
    /// @return deadCut_ The tracked cut the pass loss nets out ({UniPoolPairLiquidate._splitPassCut}).
    function _settleUnrealizedCut(
        TokenStorage storage token,
        uint256 debtAfter,
        uint256 debtBefore,
        uint128 principalRemoved
    ) private returns (uint256 deadCut_) {
        uint256 cutBefore = token.unrealizedInterestCut;
        if (cutBefore == 0) {
            return 0;
        }
        uint256 cutAfter;
        (cutAfter, deadCut_) =
            Liquidate._splitPassCut(cutBefore, debtAfter, debtBefore, token.totalBorrowed, principalRemoved);
        // SAFETY: `cutAfter <= cutBefore` (a uint128), or the split's checked subtraction reverts
        // forge-lint: disable-next-line(unsafe-typecast)
        token.unrealizedInterestCut = uint128(cutAfter);
    }

    /// @notice Emits {IUniPoolPairCore.LiquidationCommitted} in its own frame (keeps {_updateLiquidationStorage} off
    /// stack-too-deep, legacy codegen).
    /// @param isToken0 Whether the borrowed side is token0.
    /// @param token Storage pointer to the borrowed side.
    /// @param collateralToken Storage pointer to the collateral side.
    /// @param result The accumulated liquidation result for this pass.
    /// @param absorbed The junior slice consumed by the loss (shares).
    /// @param frontLoss The fronted interest written off as a junior loss.
    function _emitLiquidationCommitted(
        bool isToken0,
        TokenStorage storage token,
        TokenStorage storage collateralToken,
        LiquidationResult memory result,
        uint128 absorbed,
        uint128 frontLoss
    ) private {
        LiquidationCommittedData memory d;
        d.isToken0 = isToken0;
        if (isToken0) {
            d.ticksLiquidated = result.liquidatedTicks0;
            d.positionsLiquidated = result.totalPositions0;
            d.principalWrittenOff = result.totalAmount0;
            d.collateralSeized = result.totalCollateral1;
            d.lentCollateralSeized = result.totalLentCollateral1;
        } else {
            d.ticksLiquidated = result.liquidatedTicks1;
            d.positionsLiquidated = result.totalPositions1;
            d.principalWrittenOff = result.totalAmount1;
            d.collateralSeized = result.totalCollateral0;
            d.lentCollateralSeized = result.totalLentCollateral0;
        }
        d.frontLossWrittenOff = frontLoss;
        d.reserveSharesAbsorbed = absorbed;
        d.reserveSharesAfter = token.reserveShares;
        d.totalSupplySharesAfter = token.totalSupplyShares;
        d.collatReserveSharesAfter = collateralToken.reserveShares;
        d.collatTotalSupplySharesAfter = collateralToken.totalSupplyShares;
        d.collateralBalanceAfter = collateralToken.collateralBalance;
        d.lentCollatTotalAfter = collateralToken.lentCollatTotal;
        emit IUniPoolPairCore.LiquidationCommitted(
            isToken0, d, isToken0 ? result.collateralShares1 : result.collateralShares0
        );
    }
}
