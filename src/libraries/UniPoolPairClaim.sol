// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { RAY } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairExecMath as ExecMath } from "./UniPoolPairExecMath.sol";
import { UniPoolPairSlot as Slot } from "./UniPoolPairSlot.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title The fill-backed claim ledger + escrow payout bases for `UniPoolPair`.
/// @notice `fillClaimsOwed` reserves filled-order output — fixed underlying, backed by the taker's same-tx payment,
/// senior to LPs. Each payout base returns the physical balance one side can pay its obligation class without dipping
/// into tokens promised elsewhere (per-side backing identity).
library UniPoolPairClaim {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;

    /// @notice The balance backing this side's claims: the physical balance plus any principal a flash loan has
    /// temporarily sent out. A flash is repaid-or-revert inside the same frame, so every gate below values it as
    /// present — otherwise a flash reads as a deficit and moves a gate across its decision boundary.
    /// @param side Storage pointer to the token side being valued.
    /// @return balance_ The flash-adjusted physical balance.
    function _backingBalance(TokenStorage storage side) private view returns (uint256 balance_) {
        balance_ = side.tokenAddress.balanceOf(address(this)) + Utils._flashOutstanding(address(side.tokenAddress));
    }

    /// @notice Free balance for fill-backed settlements; only the un-lent reserve and realized fee are senior to it.
    /// @param side Storage pointer to the token side being valued.
    /// @return free_ The free physical balance available to pay fill-backed settlements on this side.
    function _fillPayoutBase(TokenStorage storage side) internal view returns (uint256 free_) {
        // no escrow term: fill backing is a physical floor on balanceOf, the escrow bases reserve fillClaimsOwed
        // instead, so fillPayoutBase >= fillClaimsOwed in every state
        uint256 owedElsewhere = Availability._freeReserve(side) + _realizedFeeReserve(side);
        free_ = _backingBalance(side).zeroFloorSub(owedElsewhere);
    }

    /// @notice Base a non-lent cancel or a flip exit may draw from the order escrow right now.
    /// @param side Storage pointer to the token side being valued.
    /// @return base_ The order-escrow value deliverable from this side right now.
    function orderEscrowPayoutBase(TokenStorage storage side) public view returns (uint256 base_) {
        base_ = _orderEscrowPayoutBaseAt(side, _backingBalance(side));
    }

    /// @notice {orderEscrowPayoutBase} once `owed`, already booked out but not yet transferred, has left the pair.
    /// @param side Storage pointer to the token side being valued.
    /// @param owed The amount owed out of this side and still held by the pair.
    /// @return base_ The order-escrow value deliverable from this side after that payment.
    function _orderEscrowPayoutBaseAfter(TokenStorage storage side, uint256 owed)
        internal
        view
        returns (uint256 base_)
    {
        base_ = _orderEscrowPayoutBaseAt(side, _backingBalance(side) - owed);
    }

    /// @notice A sweep pass's delivery budgets off one balance read, each what the matching hand exit may draw.
    /// @param side Storage pointer to the token side being valued.
    /// @return deadBudget_ The non-lent order floor the side can deliver now.
    /// @return lentBudget_ The physical collective lent exits may draw ({_physicalCollective}).
    /// @return surplus_ The backing surplus funding delivered growth: backing plus gross debt less every booked claim.
    /// @return frontable_ The collective fronting ceiling ({frontableCeiling}), or 0 when `lentBudget_` is 0.
    /// @return headroom_ The two-bucket capacity headroom `sideCap − grossBorrowed`, or 0 when `lentBudget_` is 0.
    /// @return receivableRoom_ The supplier-net receivable less the positive front, or 0 when `lentBudget_` is 0.
    function sweepBudgets(TokenStorage storage side)
        public
        view
        returns (
            uint256 deadBudget_,
            uint256 lentBudget_,
            uint256 surplus_,
            uint256 frontable_,
            uint256 headroom_,
            uint256 receivableRoom_
        )
    {
        uint256 backing = _backingBalance(side);
        uint256 nonLentOrder = uint256(side.orderBalance).zeroFloorSub(side.lentOrderTotal);
        uint256 fixedClaims = side.fillClaimsOwed + _realizedFeeReserve(side);
        uint256 seniorFloors = uint256(side.collateralBalance).zeroFloorSub(side.lentCollatTotal) + fixedClaims;
        uint256 deadCover;
        (surplus_, deadCover) = _backingSurplus(side, backing, nonLentOrder, fixedClaims);
        // the non-lent floors and the senior claims are never drawn by a lent exit
        lentBudget_ = backing.zeroFloorSub(nonLentOrder + seniorFloors);
        deadBudget_ =
            FixedPointMathLib.min(nonLentOrder, FixedPointMathLib.min(backing.zeroFloorSub(seniorFloors), deadCover));
        if (lentBudget_ != 0) (frontable_, headroom_, receivableRoom_) = _frontableAndHeadroom(side, lentBudget_);
    }

    /// @param side Storage pointer to the token side being valued.
    /// @param backing The side's flash-adjusted physical balance ({_backingBalance}).
    /// @return base_ The order-escrow value deliverable from this side right now.
    function _orderEscrowPayoutBaseAt(TokenStorage storage side, uint256 backing) private view returns (uint256 base_) {
        (uint256 free, uint256 availOrderEscrow, uint256 availCollatEscrow, uint256 availSupplyEscrow) =
            Availability._physicalPartition(side);
        // reserve the other escrow classes at their pro-rata AVAILABLE floor, not full custody — their lent fraction
        // is already absent from balanceOf; the order class draws its own floor plus any true surplus
        uint256 reservedElsewhere =
            free + _realizedFeeReserve(side) + availCollatEscrow + availSupplyEscrow + side.fillClaimsOwed;
        uint256 physical = backing.zeroFloorSub(reservedElsewhere);
        // ledger cap: spill-masked surplus is not spendable on growth — it stays in the pair as identity backing
        base_ = FixedPointMathLib.min(physical, availOrderEscrow + physical.zeroFloorSub(uint256(side.orderBalance)));
    }

    /// @notice Single base for EVERY grown-value escrow exit (order/collateral/supply unlend, lent cancel, collateral
    /// return) and the LP burn interest leg: reserves ALL three escrow classes at their per-pool available floor, so
    /// no exit flat-nets the borrow spill against a co-resident non-lent maker's set-aside floor. Read AFTER the caller
    /// debits the exiting principal — the debit drops the exiter's own claim from the reservation while its tokens
    /// are still in balanceOf, so a non-lent exit draws its principal freely and a lent/grown exit fronts the remainder
    /// from the LP reserve (block-and-retry when {frontableCeiling} can't advance it).
    /// @param side Storage pointer to the token side being valued (post-debit of the exiting principal).
    /// @return base_ The grown value physically deliverable to the exiting class right now.
    function _escrowExitPayoutBase(TokenStorage storage side) internal view returns (uint256 base_) {
        (uint256 free, uint256 availOrder, uint256 availCollat, uint256 availSupply) =
            Availability._physicalPartition(side);
        uint256 reserved =
            free + _realizedFeeReserve(side) + availOrder + availCollat + availSupply + side.fillClaimsOwed;
        base_ = _backingBalance(side).zeroFloorSub(reserved);
    }

    /// @notice The side's ownerless surplus and the slice of it nobody is owed, the most a skim may take now.
    /// @param side Storage pointer to the token side being valued.
    /// @return ownerless_ Backing plus receivable minus every claim on the side, signed.
    /// @return skimmable_ `min(ownerless_, the escrow exit base − the prepaid credit)`; 0 when `ownerless_ <= 0`.
    function roundingSurplus(TokenStorage storage side) public view returns (int256 ownerless_, uint256 skimmable_) {
        // round DOWN: the receivable is never overstated, and a fully unwound side owes nothing
        uint256 assets = _backingBalance(side)
            + (side.totalBorrowed == 0 ? 0 : side.scaledBorrow.fullMulDiv(side.interestMultiplier, RAY));
        ownerless_ = assets.toInt256() - _ownedClaims(side).toInt256();
        if (ownerless_ > 0) {
            int256 front = side.frontedYield;
            // the prepaid credit is cash the ledger owes the suppliers' growth and the base still counts: an exit's
            // growth leg consumes it with no front, so a skim of it leaves that exit short
            // SAFETY: negated only when negative, inside int128
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 credit = front < 0 ? uint256(-front) : 0;
            // SAFETY: positive in this branch
            // forge-lint: disable-next-line(unsafe-typecast)
            skimmable_ = FixedPointMathLib.min(uint256(ownerless_), _escrowExitPayoutBase(side).zeroFloorSub(credit));
        }
    }

    /// @param side Storage pointer to the token side being valued.
    /// @return owed_ Every claim the side's LPs, share holders, makers, collateral owners and protocol can draw.
    function _ownedClaims(TokenStorage storage side) private view returns (uint256 owed_) {
        uint256 index = side.supplyIndex;
        uint256 reserveShares = side.reserveShares;
        // round UP: a share claim is valued at or above what its holders can ever redeem
        owed_ = FixedPointMathLib.max(
            SupplyIndex._lpMintBasis(reserveShares, index, side.reserveDust, side.reserveDustFraction),
            side.pricingReserve
        )
        + FixedPointMathLib.max(uint256(side.totalSupplyShares).zeroFloorSub(reserveShares), side.supplyPositionShares)
            .fullMulDivUp(index, RAY) + uint256(side.orderBalance).zeroFloorSub(side.lentOrderTotal)
        + uint256(side.collateralBalance).zeroFloorSub(side.lentCollatTotal) + side.fillClaimsOwed
        + side.protocolFeesAccumulated;
        // round UP: the protocol's carried sub-unit cut is a claim on the side while it has debt, valued at a whole
        // unit; once the side has none, the next accrual's multiplier reset drops it, as the receivable above
        if (side.interestCutFraction != 0 && side.totalBorrowed != 0) ++owed_;
    }

    /// @notice Admits an exit's payout — reverts when the physical shortfall `owed − base` exceeds
    /// {frontableCeiling} — and books its full interest `leg` onto the SIGNED net-interest ledger,
    /// funding-independent (a booking from a negative ledger consumes the prepaid credit before building a front);
    /// emits {IUniPoolPairCore.YieldFronted} tagged with `reason` when a leg is booked.
    /// @param side Storage pointer to the token side paying the exit.
    /// @param owed The underlying amount that must be paid out now.
    /// @param base The payout base physically deliverable from this side right now.
    /// @param leg The payout's interest/growth slice (the ledger delta; 0 books nothing).
    /// @param reason The fronting-site tag carried by the emitted event.
    /// @return legBooked_ The interest leg booked into `frontedYield` (saturated to the ledger domain).
    function _admitFrontOrRevert(TokenStorage storage side, uint256 owed, uint256 base, uint256 leg, FrontReason reason)
        internal
        returns (uint128 legBooked_)
    {
        uint256 shortfall = owed.zeroFloorSub(base);
        if (shortfall > 0) {
            require(shortfall <= frontableCeiling(side), IUniPoolPairCore.UniPoolPairInsufficientLiquidity());
        }
        if (leg == 0) {
            return 0;
        }
        (uint128 legBooked, int128 frontedAfter) = _bookInterestLeg(side, leg, leg);
        legBooked_ = legBooked;
        if (legBooked > 0) {
            emit IUniPoolPairCore.YieldFronted(_isToken0Side(side), reason, legBooked, frontedAfter);
        }
    }

    /// @notice Books an interest leg onto the signed ledger: the credit (negative) side absorbs it in full; the
    /// POSITIVE excursion is capped at BOTH the SUPPLIER-NET receivable — a leg the receivable cannot back was funded
    /// by value outside the interest cycle (liquidation re-home, donation surplus) and is not a reimbursable advance,
    /// so booking it would strand a front no repay ever unwinds (`posFront <= receivable` is the ledger invariant
    /// every mutation site maintains) — AND the two-bucket envelope `sideCap − totalBorrowed`: a front is a phantom
    /// addition to `totalBorrowed`, so it may never push the side past its capacity (the capacity gate that follows
    /// every lent exit must never trip on the exit's own booking). Saturates at the int128 domain edge, never reverts
    /// (a payout must not be blocked by its own bookkeeping — a checked cast here once left a lent cancel bricked).
    /// @param side Storage pointer to the token side.
    /// @param leg The payout's interest/growth slice.
    /// @param paid The growth the payout delivers, `>= leg`.
    /// @return legBooked_ The ledger increase actually booked (`<= leg`).
    /// @return frontedAfter_ The ledger value after the booking.
    function _bookInterestLeg(TokenStorage storage side, uint256 leg, uint256 paid)
        internal
        returns (uint128 legBooked_, int128 frontedAfter_)
    {
        int256 current = side.frontedYield;
        int256 booked = current;
        bool advanceStands;
        // a zero leg reads no ceiling: a fill whose pass books none of its growth still settles the advance
        if (leg != 0) (booked, advanceStands) = _frontAfter(side, leg);
        // SAFETY: `current <= booked <= max(int128-born current, the caps above)`, both inside int128
        // forge-lint: disable-next-line(unsafe-typecast)
        frontedAfter_ = int128(booked);
        side.frontedYield = frontedAfter_;
        // SAFETY: `0 <= booked - current <= the min-clamped leg <= uint128.max`
        // forge-lint: disable-next-line(unsafe-typecast)
        legBooked_ = uint128(uint256(booked - current));
        // growth paid past the booking came out of the surplus; a rising front draws on the receivable the advance does
        if (paid > legBooked_ || (advanceStands && booked > current)) {
            settleSurplusAdvance(side, paid - legBooked_, booked);
        }
    }

    /// @notice Grows the side's surplus advance by `unbooked`, then keeps it inside the receivable the front leaves.
    /// @param side Storage pointer to the token side that paid the growth.
    /// @param unbooked The growth paid past the ledger booking.
    /// @param frontedAfter The front ledger after the booking.
    function settleSurplusAdvance(TokenStorage storage side, uint256 unbooked, int256 frontedAfter) public {
        bool isToken0 = _isToken0Side(side);
        uint256 before = _surplusAdvanceOf(side, isToken0);
        // a parked side advances too: the write-down that erases its dead interest drops the part that interest backed
        uint256 advance = before.saturatingAdd(unbooked);
        // SAFETY: `frontedAfter` is converted only when positive
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 room = _advanceRoom(side, side.interestMultiplier, frontedAfter > 0 ? uint256(frontedAfter) : 0);
        _setSurplusAdvance(side, isToken0, before, FixedPointMathLib.min(advance, room));
    }

    /// @notice Refills the side's surplus advance out of a repay's supplier cash past the front.
    /// @param side Storage pointer to the borrowed side, its debt already decremented by the repay.
    /// @param supplierCash The repay's supplier-net interest cash.
    /// @param front The front ledger before the repay's unwind.
    /// @param interestMultiplier The side's current interest multiplier (RAY).
    /// @return refilled_ The supplier cash that refilled the surplus instead of unwinding the ledger.
    function refillSurplusAdvance(
        TokenStorage storage side,
        uint256 supplierCash,
        int256 front,
        uint256 interestMultiplier
    ) public returns (uint256 refilled_) {
        bool isToken0 = _isToken0Side(side);
        uint256 advance = _surplusAdvanceOf(side, isToken0);
        // SAFETY: `front` is converted only when positive
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 posFront = front > 0 ? uint256(front) : 0;
        // the front is reimbursed first, then the surplus; only the rest becomes the suppliers' prepaid credit
        refilled_ = FixedPointMathLib.min(advance, supplierCash.zeroFloorSub(posFront));
        // the unwind caps the retained front at the receivable the repay leaves; the advance keeps what is past it
        uint256 room = _advanceRoom(side, interestMultiplier, posFront.zeroFloorSub(supplierCash));
        _setSurplusAdvance(side, isToken0, advance, FixedPointMathLib.min(advance - refilled_, room));
    }

    /// @notice Lowers the side's surplus advance to `room`, the receivable a write-down leaves past the retained front.
    /// @param side Storage pointer to the token side.
    /// @param room The surviving receivable less the retained positive front.
    /// @return dropped_ The advance the clamp dropped.
    function clampSurplusAdvance(TokenStorage storage side, uint256 room) public returns (uint256 dropped_) {
        bool isToken0 = _isToken0Side(side);
        uint256 advance = _surplusAdvanceOf(side, isToken0);
        if (advance > room) {
            dropped_ = advance - room;
            _setSurplusAdvance(side, isToken0, advance, room);
        }
    }

    /// @param side Storage pointer to the token side.
    /// @param isToken0 Whether `side` is the token0 ledger.
    /// @return advance_ The side's surplus advance.
    function _surplusAdvanceOf(TokenStorage storage side, bool isToken0) private view returns (uint256 advance_) {
        if (!side.surplusAdvanced) return 0;
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        advance_ = isToken0 ? s.surplusAdvance0 : s.surplusAdvance1;
    }

    /// @param side Storage pointer to the token side.
    /// @param isToken0 Whether `side` is the token0 ledger.
    /// @param before The side's surplus advance before the move.
    /// @param advance The side's surplus advance after the move.
    function _setSurplusAdvance(TokenStorage storage side, bool isToken0, uint256 before, uint256 advance) private {
        if (advance == before) return;
        // saturate, never revert: an under-stated advance only leaves credit the suppliers are not owed
        // forge-lint: disable-next-line(unsafe-typecast)
        uint128 stored = uint128(FixedPointMathLib.min(advance, type(uint128).max));
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (isToken0) s.surplusAdvance0 = stored;
        else s.surplusAdvance1 = stored;
        side.surplusAdvanced = stored != 0;
        emit IUniPoolPairCore.SurplusAdvanceUpdated(isToken0, stored);
    }

    /// @notice The supplier-net receivable past `posFront`, parked or not; 0 once no principal is outstanding.
    /// @param side Storage pointer to the token side.
    /// @param interestMultiplier The side's interest multiplier (RAY).
    /// @param posFront The positive front the receivable backs ahead of the advance.
    /// @return room_ The supplier-net unpaid interest past `posFront`.
    function _advanceRoom(TokenStorage storage side, uint256 interestMultiplier, uint256 posFront)
        private
        view
        returns (uint256 room_)
    {
        if (side.totalBorrowed == 0) return 0;
        // round DOWN ({SupplyIndex._supplierUnpaidInterest}): the advance is never kept past the cash a repay brings
        room_ = SupplyIndex._supplierUnpaidInterest(
                side.scaledBorrow,
                interestMultiplier,
                side.totalBorrowed,
                side.unrealizedInterestCut,
                side.interestCutFraction
            ).zeroFloorSub(posFront);
    }

    /// @notice The `frontedYield` ledger value a booking of `leg` would leave — {_bookInterestLeg} without the
    /// write, so the booking and any projection of it are the SAME arithmetic, clamp included.
    /// @param side Storage pointer to the token side.
    /// @param leg The payout's interest/growth slice.
    /// @return booked_ The ledger value the booking would leave (inside the int128 domain).
    function _projectedFrontAfter(TokenStorage storage side, uint256 leg) internal view returns (int256 booked_) {
        (booked_,) = _frontAfter(side, leg);
    }

    /// @param side Storage pointer to the token side.
    /// @param leg The payout's interest/growth slice.
    /// @return booked_ The ledger value the booking would leave (inside the int128 domain).
    /// @return advanceStands_ Whether a surplus advance stands where the booking leaves a positive front.
    function _frontAfter(TokenStorage storage side, uint256 leg)
        private
        view
        returns (int256 booked_, bool advanceStands_)
    {
        int256 current = side.frontedYield;
        booked_ = current + int256(FixedPointMathLib.min(leg, uint256(uint128(type(int128).max))));
        if (booked_ > 0) {
            int256 posCeiling = _positiveFrontCeiling(side, current);
            if (booked_ > posCeiling) {
                booked_ = posCeiling;
            }
            advanceStands_ = side.surplusAdvanced;
        }
        if (booked_ > type(int128).max) {
            booked_ = type(int128).max;
        }
    }

    /// @notice {UniPoolPairAvailability._freeReserve} on the ledger a pending wall-fill pass LEAVES — the basis the
    /// swap's residual guard reads, since the execution runs it after {_applyFillCustody} committed those writes.
    /// @dev Feeding it all-zero legs must reproduce the storage reader to the wei: same attribution inputs, same
    /// zero-floors, and the front projected through {_projectedFrontAfter} rather than a restatement of it.
    /// @param side Storage pointer to the token side paying the residual output.
    /// @param growthBooked The interest leg the fills would book onto `frontedYield`.
    /// @param custodyDebit The maker-input custody the fills would consume.
    /// @param lentPrincipalFilled The admitted-lent order principal the fills would consume.
    /// @return free_ The unattributed pricing reserve the fills would leave behind.
    function freeReserveAfterFills(
        TokenStorage storage side,
        uint256 growthBooked,
        uint256 custodyDebit,
        uint256 lentPrincipalFilled
    ) public view returns (uint256 free_) {
        uint256 debt;
        {
            int256 frontedAfter = _projectedFrontAfter(side, growthBooked);
            // SAFETY: `frontedAfter` is converted only when positive
            // forge-lint: disable-next-line(unsafe-typecast)
            debt = uint256(side.totalBorrowed) + (frontedAfter > 0 ? uint256(frontedAfter) : 0);
        }
        uint256 spill = _fillAdjustedSpill(side, debt, custodyDebit, lentPrincipalFilled);
        // SAFETY: the attribution never exceeds `debt` ({UniPoolPairAvailability._freeReserveFromSpill})
        free_ = uint256(side.pricingReserve).zeroFloorSub(debt - spill);
    }

    /// @notice {UniPoolPairAvailability._escrowAttribution} on the order ledger a pending fill pass leaves — its own
    /// frame (stack budget, legacy codegen).
    /// @param side Storage pointer to the token side.
    /// @param debt The side's gross debt, its projected front included.
    /// @param custodyDebit The maker-input custody the fills would consume.
    /// @param lentPrincipalFilled The admitted-lent order principal the fills would consume.
    /// @return spill_ The side's escrow-attributed debt on that ledger.
    function _fillAdjustedSpill(
        TokenStorage storage side,
        uint256 debt,
        uint256 custodyDebit,
        uint256 lentPrincipalFilled
    ) private view returns (uint256 spill_) {
        uint256 lentOrderTotal = uint256(side.lentOrderTotal).zeroFloorSub(lentPrincipalFilled);
        (uint256 lendableTotal, uint256 lendablePools) =
            _fillAdjustedPools(side, lentOrderTotal, uint256(side.orderBalance).zeroFloorSub(custodyDebit));
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        spill_ = Availability._calcEscrowAttribution(
            debt,
            side.pricingReserve,
            s.borrowLimitBps,
            s.lendBorrowBps,
            Availability._calcCountedLent(side.pricingReserve, side.lendFactorBps, lendableTotal),
            lendablePools
        );
    }

    /// @notice The attribution's two lendable weights on the order ledger a pending fill pass leaves — its own frame
    /// (stack budget, legacy codegen).
    /// @param side Storage pointer to the token side.
    /// @param lentOrderTotal The side's admitted-lent order underlying, net of the pass's fills.
    /// @param orderBalance The side's resting limit-order escrow, net of the pass's custody debit.
    /// @return lendableTotal_ The side's admitted-lent underlying across the three classes.
    /// @return lendablePools_ The same, each class min-clamped to the escrow physically holding it.
    function _fillAdjustedPools(TokenStorage storage side, uint256 lentOrderTotal, uint256 orderBalance)
        private
        view
        returns (uint256 lendableTotal_, uint256 lendablePools_)
    {
        uint256 lentCollatTotal = side.lentCollatTotal;
        uint256 supplyBalance = side.supplyBalance;
        lendableTotal_ = lentOrderTotal + lentCollatTotal + supplyBalance;
        lendablePools_ = FixedPointMathLib.min(lentOrderTotal, orderBalance)
            + FixedPointMathLib.min(lentCollatTotal, uint256(side.collateralBalance)) + supplyBalance;
    }

    /// @notice The ceiling a POSITIVE fronted-yield booking may not cross: the supplier receivable and the borrow
    /// envelope, never below what is already booked (a standing excess is not unwound by a later booking).
    /// @dev Single-sourced on purpose: {_bookInterestLeg} clamps with it and a quote-side projection of the same
    /// booking must read it, or the projection over-states the ledger wherever the clamp bites.
    /// @param side Storage pointer to the token side.
    /// @param current The side's fronted-yield ledger before the booking.
    /// @return ceiling_ The highest value the booking may leave behind.
    function _positiveFrontCeiling(TokenStorage storage side, int256 current) internal view returns (int256 ceiling_) {
        uint256 receivable = _supplierReceivable(side);
        // round the cap DOWN (borrow-gate side): the envelope never overstates the headroom
        uint256 envelope = Availability._sideCap(side, false).zeroFloorSub(side.totalBorrowed);
        ceiling_ = int256(FixedPointMathLib.min(receivable, envelope));
        if (ceiling_ < current) {
            ceiling_ = current;
        }
    }

    /// @notice The supplier-net unpaid interest a front may be booked against: 0 while this transaction's walk left
    /// the side parked ({UniPoolPairLiquidate.liquidateUntilStable}).
    /// @param side Storage pointer to the token side.
    /// @return receivable_ The supplier-net unpaid interest, or 0 on a parked side.
    function _supplierReceivable(TokenStorage storage side) private view returns (uint256 receivable_) {
        // a parked side's receivable still counts the interest of ticks already due: the pending write-down erases
        // it and no repay ever delivers it, so a front booked against it can only land on the junior book as a
        // `frontLoss` ({UniPoolPairLiquidate._writeOffFront}) — the exit defers (re-home, block-and-retry)
        if (Utils._parked(_isToken0Side(side))) return 0;
        receivable_ = SupplyIndex._supplierUnpaidInterest(
            side.scaledBorrow,
            side.interestMultiplier,
            side.totalBorrowed,
            side.unrealizedInterestCut,
            side.interestCutFraction
        );
    }

    /// @notice Whether `side` is the pair's token0 ledger, by storage-slot identity.
    /// @param side Storage pointer to the token side under test.
    /// @return isToken0_ True when `side` is the pair's token0 ledger.
    function _isToken0Side(TokenStorage storage side) internal view returns (bool isToken0_) {
        TokenStorage storage token0 = Utils._getMainStorage().token0;
        // compare the two storage pointers' base slots — no field ever needs to be read
        assembly ("memory-safe") {
            isToken0_ := eq(side.slot, token0.slot)
        }
    }

    /// @notice Max one side can front COLLECTIVELY (LP reserve + lent escrow, Aave-style): min of the two-bucket
    /// envelope, the SUPPLIER-NET receivable, and the physical-collective ceilings.
    /// @dev Reads the COMMITTED ledger. {projectedExitState} is the projected twin: same three ceilings, and the two
    /// must agree to the wei on the committed state — change one, change both.
    /// @param side Storage pointer to the token side being valued.
    /// @return frontable_ The max frontable amount on this side right now.
    function frontableCeiling(TokenStorage storage side) public view returns (uint256 frontable_) {
        frontable_ = _frontableCeilingAt(side, _backingBalance(side));
    }

    /// @param side Storage pointer to the token side being valued.
    /// @param backing The side's flash-adjusted physical balance ({_backingBalance}).
    /// @return frontable_ The max frontable amount on this side right now.
    function _frontableCeilingAt(TokenStorage storage side, uint256 backing) private view returns (uint256 frontable_) {
        (frontable_,,) = _frontableAndHeadroom(side, _physicalCollective(side, backing));
    }

    /// @notice Physical-collective fronting ceiling: the advance may draw the un-borrowed reserve AND the
    /// physically-present LENT escrow (the lenders collectively advance, Aave-style, liquidity-risk only), but NEVER
    /// the non-lent set-aside floors or the senior fixed claims — a non-lent maker/loan can always exit regardless
    /// of any front booked against this ceiling. Own frame: the reservation sum is expression-heavy.
    /// @param side Storage pointer to the token side being valued.
    /// @param backing The side's flash-adjusted physical balance ({_backingBalance}).
    /// @return ceiling_ The physical balance the collective advance may draw right now.
    function _physicalCollective(TokenStorage storage side, uint256 backing) private view returns (uint256 ceiling_) {
        uint256 reservedFloors = uint256(side.orderBalance).zeroFloorSub(side.lentOrderTotal)
            + uint256(side.collateralBalance).zeroFloorSub(side.lentCollatTotal) + side.fillClaimsOwed
            + _realizedFeeReserve(side);
        ceiling_ = backing.zeroFloorSub(reservedFloors);
    }

    /// @notice The three exit-gate inputs a SIZER needs — the payout base's two halves and the fronting ceiling —
    /// evaluated on the PROJECTED ledger the exit preamble ({UniPoolPairState.updateState}, then
    /// {UniPoolPairLiquidate.liquidateUntilStable}) leaves behind, so the quote prices the gate the exit will meet.
    /// @dev The projected TWIN of {frontableCeiling} + the {_escrowExitPayoutBase} split. Storage-reading twin and
    /// projected core are kept apart deliberately: {frontableCeiling} is reached from {_admitFrontOrRevert}, which
    /// inlines into {UniPoolPairLimitOrderExit}, and marshalling storage through
    /// `ProjectedSide` there costs bytecode. Feeding this the COMMITTED ledger must reproduce the storage
    /// readers to the wei — {UniPoolPairGetters.getMaxUnlendShares}'s stabilized suites pin exactly that.
    /// `protocolFeesAccumulated` stays a storage read: the accrual credits the pot and the tracked cut by the same
    /// amount and the cascade nets the pot back to its pre-pass floor ({UniPoolPairLiquidate._splitPassCut}), so
    /// {_realizedFeeReserve} is invariant across the whole preamble.
    /// @param isToken0 Whether the projected side is token0.
    /// @param p The side's projected ledger.
    /// @return backing_ The side's flash-adjusted physical balance.
    /// @return reserved_ The sum reserved for every other claim class.
    /// @return ceiling_ The max the side can front collectively on the projected ledger.
    function projectedExitState(bool isToken0, ProjectedSide memory p)
        public
        view
        returns (uint256 backing_, uint256 reserved_, uint256 ceiling_)
    {
        TokenStorage storage side = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        backing_ = _backingBalance(side);
        reserved_ = _projectedReservation(side, isToken0, p);
        ceiling_ = _projectedCeiling(side, p);
    }

    /// @notice Projected twin of the reservation sum {_escrowExitPayoutBase} subtracts.
    /// @param side Storage pointer to the token side being valued.
    /// @param isToken0 Whether `side` is the token0 ledger.
    /// @param p The side's projected ledger.
    /// @return reserved_ The sum reserved for every other claim class.
    function _projectedReservation(TokenStorage storage side, bool isToken0, ProjectedSide memory p)
        private
        view
        returns (uint256 reserved_)
    {
        (uint256 free, uint256 availOrder, uint256 availCollat, uint256 availSupply) =
            Availability.projectedPartition(isToken0, p);
        reserved_ = free + _realizedFeeReserve(side) + availOrder + availCollat + availSupply + side.fillClaimsOwed;
    }

    /// @notice Projected twin of {frontableCeiling} — same three ceilings, off `p` instead of the committed slots.
    /// @param side Storage pointer to the token side being valued.
    /// @param p The side's projected ledger.
    /// @return frontable_ The max frontable amount on the projected ledger.
    function _projectedCeiling(TokenStorage storage side, ProjectedSide memory p)
        private
        view
        returns (uint256 frontable_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 envelope = Availability._calcSideCap(
                p.pricingReserve,
                s.borrowLimitBps,
                s.lendBorrowBps,
                side.lendFactorBps,
                side.lentOrderTotal,
                p.lentCollatTotal,
                side.supplyBalance,
                false
            ).zeroFloorSub(p.totalBorrowed + p.posFront);
        uint256 receivable = p.parked
            ? 0
            : SupplyIndex._supplierUnpaidInterest(
                    p.scaledBorrow,
                    p.interestMultiplier,
                    p.totalBorrowed,
                    p.unrealizedInterestCut,
                    p.interestCutFraction
                ).zeroFloorSub(p.posFront);
        uint256 reservedFloors = uint256(side.orderBalance).zeroFloorSub(side.lentOrderTotal)
            + p.collateralBalance.zeroFloorSub(p.lentCollatTotal) + side.fillClaimsOwed + _realizedFeeReserve(side);
        frontable_ = FixedPointMathLib.min(
            envelope, FixedPointMathLib.min(receivable, _backingBalance(side).zeroFloorSub(reservedFloors))
        );
    }

    /// @notice Whether one lent exit can be paid in cash right now: no loan of the side's token was booked earlier in
    /// this transaction ({UniPoolPairUtils._lentExitAfterDebt}), the side is within its two-bucket capacity AND
    /// the grown value fits the payout base plus what the collective can front — the exact admission
    /// {_admitFrontOrRevert} applies. Past any, the whole stack re-homes as a supply position instead of
    /// reverting: paying cash sheds lent principal from `sideCap` without shedding any debt, so no partial cash leg
    /// can satisfy the ABSOLUTE capacity predicate, and only a re-home restores the cap it spends.
    /// @dev Read POST-debit of the exiting principal, exactly like {_escrowExitPayoutBase}. `public` rather than
    /// `internal` on purpose: an internal copy would inline into each consumer, {UniPoolPairRepay} and
    /// {UniPoolPairLimitOrderExit}.
    /// @param side Storage pointer to the token side paying the exit.
    /// @param owed The grown value the exit redeems for.
    /// @return cash_ True when `owed` is deliverable now; false when the exit re-homes whole.
    function lentExitPaysCash(TokenStorage storage side, uint256 owed) public view returns (bool cash_) {
        cash_ = !Utils._lentExitAfterDebt(_isToken0Side(side)) && Availability._withinSideCap(side)
            && owed <= _escrowExitPayoutBase(side) + frontableCeiling(side);
    }

    /// @notice Reverts unless no loan of the side's token was booked earlier in this transaction and the side still
    /// satisfies the two-bucket capacity invariant — the shared gate every VOLUNTARY lent-shrinking exit (unlend,
    /// unlend-collateral, a cash-route lent cancel) calls AFTER its principal debit and front admission; involuntary
    /// paths (liquidation) bypass it, and a lent-collateral repay or a lent cancel past the cap re-homes instead of
    /// blocking (both route through {lentExitPaysCash} unless cash is required).
    /// @param side Storage pointer to the token side being gated (post-debit, post-front).
    function _requireLentExitCapacity(TokenStorage storage side) internal view {
        // a loan of this token booked earlier in this transaction was sized on capacity this lent capital adds: a
        // cash-required exit waits for the next transaction
        require(!Utils._lentExitAfterDebt(_isToken0Side(side)), IUniPoolPairCore.UniPoolPairLentExitAfterDebt());
        require(Availability._withinSideCap(side), IUniPoolPairCore.UniPoolPairLentCapacityExceeded());
    }

    /// @notice Pays `owed` collateral in full or reverts (no IOU); the caller must debit `collateralBalance` first.
    /// @param collateralSide Storage pointer to the collateral token side being paid.
    /// @param owner The repay's or the move's recipient (`to`, the owner when unnamed; never `msg.sender` by default).
    /// @param owed The collateral underlying owed to the recipient.
    /// @param yieldLeg The lent-collateral yield slice of `owed` (the net-interest ledger delta; 0 when non-lent).
    /// @return fronted_ The yield leg booked for this return (0 on the common non-lent path).
    function _returnCollateralOrRevert(
        TokenStorage storage collateralSide,
        address owner,
        uint256 owed,
        uint256 yieldLeg
    ) internal returns (uint128 fronted_) {
        fronted_ = _admitFrontOrRevert(
            collateralSide, owed, _escrowExitPayoutBase(collateralSide), yieldLeg, FrontReason.REPAY_COLLATERAL
        );

        if (owed > 0) {
            collateralSide.tokenAddress.safeTransfer(owner, owed);
        }
    }

    /// @notice Physically-present slice of the protocol fee pot: nets out the tracked unrealized cut on outstanding
    /// unpaid interest.
    /// @param side Storage pointer to the token side being valued.
    /// @return reserved_ The fee-pool amount that is physically present and must stay reserved.
    function _realizedFeeReserve(TokenStorage storage side) internal view returns (uint256 reserved_) {
        reserved_ = SupplyIndex._realizedFeeReserve(side.protocolFeesAccumulated, side.unrealizedInterestCut);
    }

    /// @notice Rescales a partially filled sub-bucket whose factor fell under {UniPoolPairExecMath.RESCALE_FLOOR}.
    /// @param bucket The filled sub-bucket, its post-fill factor and accrual committed.
    /// @param inputIsToken0 Whether the sub-bucket's maker INPUT side is token0.
    /// @param isLent Whether it is the LENT sub-bucket.
    /// @param bucketTickId The sub-bucket's PK (packed tick number + version).
    function rescaleBucket(ExecBucket storage bucket, bool inputIsToken0, bool isLent, TickId bucketTickId) public {
        uint256 factor = uint256(bucket.remainingFactor) * ExecMath.SCALE_STEP;
        // a partial fill leaves at least MIN_ENTRY_FACTOR ({UniPoolPairExecMath._residualKeep}) and rescales only
        // under RESCALE_FLOOR, so one step always lands the factor in [MIN_ENTRY_FACTOR·SCALE_STEP, RAY)
        assert(factor >= ExecMath.MIN_ENTRY_FACTOR * ExecMath.SCALE_STEP && factor < RAY);
        uint64 ended = bucket.scale;
        ExecBucketRescaledData memory d;
        d.inputIsToken0 = inputIsToken0;
        d.isLent = isLent;
        d.scale = ended + 1;
        d.scaleEndAcc = Slot._acc(bucket, isLent);
        d.remainingFactor = factor;
        Utils._getMainStorage().execScaleAcc[inputIsToken0][isLent][bucketTickId][ended] = d.scaleEndAcc;
        bucket.remainingFactor = factor.toUint128();
        bucket.scale = ended + 1;
        // the exact `restingShares` ledger is not a norm and keeps its value; the event carries the floored norms,
        // since no snapshot follows a fill; the other leg's are 0 by construction
        Slot._rescaleNorms(bucket, isLent, d);
        emit IUniPoolPairCore.ExecBucketRescaled(bucketTickId, d);
    }

    /// @notice One fill's custody legs: the delivered-growth booking, the custody and lent-principal debits.
    /// @param side Storage pointer to the maker INPUT side.
    /// @param growthPaid The fill's full delivered yield growth.
    /// @param growth The part of it the pass books (surplus-funded + fronted — the net-interest ledger delta).
    /// @param custodyDebit The `orderBalance` debit.
    /// @param yieldPrincipalFilled The yield leg's consumed principal (the `lentOrderTotal` debit).
    /// @return legBooked_ The ledger increase booked, which the call's one `FILL` {IUniPoolPairCore.YieldFronted} sums.
    function _applyFillCustody(
        TokenStorage storage side,
        uint256 growthPaid,
        uint256 growth,
        uint256 custodyDebit,
        uint256 yieldPrincipalFilled
    ) internal returns (uint128 legBooked_) {
        if (growthPaid > 0) (legBooked_,) = _bookInterestLeg(side, growth, growthPaid);
        side.orderBalance = uint128(uint256(side.orderBalance).zeroFloorSub(custodyDebit));
        side.lentOrderTotal = uint128(uint256(side.lentOrderTotal).zeroFloorSub(yieldPrincipalFilled));
    }

    /// @param side Storage pointer to the token side being valued.
    /// @param backing The side's flash-adjusted physical balance ({_backingBalance}).
    /// @param nonLentOrder The side's non-lent order floor `orderBalance − lentOrderTotal`.
    /// @param fixedClaims The side's fill claims plus its realized fee reserve.
    /// @return surplus_ `backing + grossDebt − (reserve + Σescrow + fixedClaims)`, zero-floored.
    /// @return deadCover_ `surplus_ + nonLentOrder` on the signed surplus, zero-floored.
    function _backingSurplus(TokenStorage storage side, uint256 backing, uint256 nonLentOrder, uint256 fixedClaims)
        private
        view
        returns (uint256 surplus_, uint256 deadCover_)
    {
        uint256 assets = backing + side.totalBorrowed + Availability._posFront(side);
        uint256 claims = uint256(side.pricingReserve) + side.orderBalance + side.collateralBalance + side.supplyBalance
            + fixedClaims;
        surplus_ = assets.zeroFloorSub(claims);
        deadCover_ = (assets + nonLentOrder).zeroFloorSub(claims);
    }

    /// @param side Storage pointer to the token side being valued.
    /// @param physical The side's physical collective ({_physicalCollective}).
    /// @return frontable_ The max frontable amount on this side right now.
    /// @return envelope_ The two-bucket capacity headroom `sideCap − grossBorrowed`, zero-floored.
    /// @return receivable_ The supplier-net receivable less the positive front, zero-floored.
    function _frontableAndHeadroom(TokenStorage storage side, uint256 physical)
        private
        view
        returns (uint256 frontable_, uint256 envelope_, uint256 receivable_)
    {
        (frontable_, envelope_, receivable_) = _frontableAndHeadroomAt(side, physical, false);
    }

    /// @notice {_frontableAndHeadroom} with the receivable also zeroed on `parked`: the verdict the fill's own preamble
    /// records, which a quote outside that preamble projects ({UniPoolPairState.quoteFillTick}).
    /// @param side Storage pointer to the token side being valued.
    /// @param physical The side's physical collective ({_physicalCollective}).
    /// @param parked Whether the receivable reads zero on top of this transaction's recorded verdict.
    /// @return frontable_ The max frontable amount on this side.
    /// @return envelope_ The two-bucket capacity headroom `sideCap − grossBorrowed`, zero-floored.
    /// @return receivable_ The supplier-net receivable less the positive front, zero-floored.
    function _frontableAndHeadroomAt(TokenStorage storage side, uint256 physical, bool parked)
        internal
        view
        returns (uint256 frontable_, uint256 envelope_, uint256 receivable_)
    {
        uint256 posFront = Availability._posFront(side);
        uint256 grossBorrowed = uint256(side.totalBorrowed) + posFront;
        // fronting shares the two-bucket borrow cap: the swap floors are never eaten by an advance
        envelope_ = Availability._sideCap(side, false).zeroFloorSub(grossBorrowed);
        // supplier-net: the protocol's cut slice of the unpaid interest is already promised to the protocol fee pot
        // ({SupplyIndex._realizedFeeReserve} books it at accrual) — a front admitted against that slice
        // double-promises the same future cash (the backing identity loses exactly the cut per repay while the cap
        // binds)
        receivable_ = (parked ? 0 : _supplierReceivable(side)).zeroFloorSub(posFront);
        frontable_ = FixedPointMathLib.min(envelope_, FixedPointMathLib.min(receivable_, physical));
    }
}
