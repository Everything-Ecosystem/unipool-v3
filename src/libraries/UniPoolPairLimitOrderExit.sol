// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolBitmap } from "./UniPoolBitmap.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { RAY, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "./UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./UniPoolPairExecVersions.sol";
import { UniPoolPairFlip as Flip } from "./UniPoolPairFlip.sol";
import { UniPoolPairLimitOrder as LimitOrder } from "./UniPoolPairLimitOrder.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairOrderBatch as OrderBatch } from "./UniPoolPairOrderBatch.sol";
import { UniPoolPairSlot as Slot } from "./UniPoolPairSlot.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupply as Supply } from "./UniPoolPairSupply.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Limit-order cancel and collect for `UniPoolPair` (v3 execution layer).
/// @notice The maker's exits from the book: a resting order leaves through ONE door, {cancelOrder} — whole on
/// `amountOut == 0`, a slice above — and a filled one's output is collected, both settling the order's fills on the
/// way out. A LENT cancel is all-or-nothing: paid cash when the side can deliver its grown value now, else its
/// shares re-homed whole onto the maker's supply position ({UniPoolPairClaim.lentExitPaysCash}). Placement and the
/// external tick fill live in {UniPoolPairLimitOrder}.
library UniPoolPairLimitOrderExit {
    using FixedPointMathLib for uint256;
    using SafeERC20 for IERC20;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;
    using SafeCastLib for uint256;

    /// @dev keccak256("unipool-v3.transient.order-exit-recipient") — who an order exit pays: every cash leg and
    /// filled output of the current door (a re-homed position stays the maker's). Written by the two doors
    /// ({cancelOrder}, {collectOrder}) BEFORE any payout site reads it, so the recipient never rides a frame that sits
    /// at the stack wall; EIP-1153 zeroes it at the next transaction.
    bytes32 private constant EXIT_RECIPIENT_TSLOT = 0x4079911c9a4b3496e5472b0151079883ea6bb4be846867fae026dd0440f7baba;

    /// @notice Names the recipient of the current exit door's payouts: `to`, or the actor when unnamed.
    /// @param to The named recipient (0 = the actor: the caller, or a delegation's signer).
    function _setExitRecipient(address to) private {
        address recipient = to == address(0) ? Utils._actor() : to;
        assembly ("memory-safe") {
            tstore(EXIT_RECIPIENT_TSLOT, recipient)
        }
    }

    /// @notice The recipient the current exit door named ({_setExitRecipient}); read by every payout site.
    /// @return recipient_ The recipient.
    function _exitRecipient() private view returns (address recipient_) {
        assembly ("memory-safe") {
            recipient_ := tload(EXIT_RECIPIENT_TSLOT)
        }
    }

    /// @notice A member's legs on its bucket's pools — what it has resting at ONE anchor, or what ONE exit takes
    /// off (one memory pointer keeps the cancel frames shallow, legacy codegen).
    /// @param normShares The registered norm on `orderNormShares`.
    /// @param normPrincipal The registered norm on the principal pool (`orderFixedNorm` / `orderYieldPrincipalNorm`).
    /// @param shares The yield-leg supply shares `normShares` reads to.
    /// @param principal The raw principal `normPrincipal` reads to (the custody-debit basis).
    /// @param value The owed value (the principal itself when non-lent; the min-clamped share redemption when lent).
    /// @param grown What the anchor's whole share stack redeems for at the current index (0 when non-lent).
    /// @param anchor The raw-principal anchor the order KEEPS after the exit (0 = nothing rests).
    /// @param anchorShares The yield-leg share anchor the order keeps (0 on a whole cancel and non-lent).
    struct RestingLegs {
        uint256 normShares;
        uint256 normPrincipal;
        uint256 shares;
        uint256 principal;
        uint256 value;
        uint256 grown;
        uint256 anchor;
        uint256 anchorShares;
    }

    /// @notice The legs an `(anchorShares, anchorAmount)` anchor has resting: its REGISTERED norm on each pool, in
    /// the bucket's current units, and what that norm reads to at the bucket's factor — the whole cancel's legs.
    /// @param anchorShares The yield-leg share anchor (0 on a non-lent order, 0 once nothing rests).
    /// @param anchorAmount The raw-principal anchor.
    /// @param order The order (memory copy; supplies the FROZEN `entryFactor` and the `isLent` flag).
    /// @param remainingFactor The bucket's current remaining factor.
    /// @param lag The bucket's rescales since the order's entry (`scale − entryScale`).
    /// @param supplyIndex The input side's current supply index.
    /// @return r_ The legs resting at that anchor (its kept anchors zero).
    function _restingAt(
        uint256 anchorShares,
        uint256 anchorAmount,
        Order memory order,
        uint256 remainingFactor,
        uint256 lag,
        uint256 supplyIndex
    ) internal pure returns (RestingLegs memory r_) {
        if (anchorAmount == 0) return r_;
        r_.normPrincipal = ExecMath._translate(ExecMath._normalize(anchorAmount, order.entryFactor), lag);
        r_.principal = ExecMath._bucketResting(r_.normPrincipal, remainingFactor);
        if (!order.isLent) {
            r_.value = r_.principal;
            return r_;
        }
        r_.normShares = ExecMath._translate(ExecMath._normalize(anchorShares, order.entryFactor), lag);
        r_.shares = ExecMath._bucketResting(r_.normShares, remainingFactor);
        r_.grown = SupplyIndex._toUnderlying(anchorShares, supplyIndex);
        r_.value = _lentValue(r_.shares, r_.principal, r_.grown, anchorAmount, supplyIndex);
    }

    /// @notice The legs a whole cancel takes off: the order's whole registered position at the bucket's factor.
    /// @param order The order (memory copy, at its current anchor).
    /// @param bucket The order's (version-matched) bucket.
    /// @param supplyIndex The input side's supply index the exit prices at.
    /// @return r_ The whole position's resting legs (kept anchors zero).
    function _wholeResting(Order memory order, ExecBucket storage bucket, uint256 supplyIndex)
        internal
        view
        returns (RestingLegs memory r_)
    {
        r_ = _restingAt(
            order.inputShares,
            order.inputAmount,
            order,
            bucket.remainingFactor,
            bucket.scale - order.entryScale,
            supplyIndex
        );
    }

    /// @notice A lent leg's owed value: what its shares redeem for, capped at its principal grown at the order's
    /// own rate.
    /// @param shares The leg's supply shares.
    /// @param principal The leg's raw principal.
    /// @param grown What the order's whole share anchor redeems for at the current index (the growth rate's
    /// numerator).
    /// @param anchorAmount The order's raw-principal anchor (the growth rate's denominator; nonzero).
    /// @param supplyIndex The input side's current supply index.
    /// @return value_ The owed value.
    function _lentValue(uint256 shares, uint256 principal, uint256 grown, uint256 anchorAmount, uint256 supplyIndex)
        private
        pure
        returns (uint256 value_)
    {
        // round down; the min caps the share redemption at the principal grown at the order's own rate, so an
        // unmoved index pays no growth the side could not front
        value_ = FixedPointMathLib.min(
            SupplyIndex._toUnderlying(shares, supplyIndex), principal.fullMulDiv(grown, anchorAmount)
        );
    }

    /// @notice Plans a partial cancel from the value the maker wants out: picks the anchor the order keeps, then
    /// takes what each pool's reading loses for the norm that leaves.
    /// @param s The pair's main storage.
    /// @param order The order (memory copy, pre-re-anchor).
    /// @param inputSide The maker INPUT side.
    /// @param bucket The order's (version-matched) bucket.
    /// @param r The legs resting at the CURRENT anchor.
    /// @param amountOut The resting value the maker wants paid out this call.
    /// @return x_ The legs the slice takes off, with the anchors the order keeps (zero when it takes everything).
    function _planSlice(
        IUniPoolPairCore.Storage storage s,
        Order memory order,
        TokenStorage storage inputSide,
        ExecBucket storage bucket,
        RestingLegs memory r,
        uint256 amountOut
    ) private view returns (RestingLegs memory x_) {
        require(amountOut <= r.value, IUniPoolPairCore.UniPoolPairInvalidAmount());
        uint256 rf = bucket.remainingFactor;
        // a slice needs a nonzero resting, so the order's norm still translates to one: `lag < MAX_SCALE_LAG`
        uint256 lag = bucket.scale - order.entryScale;
        if (!order.isLent) {
            // aim at the RESULTANT, round UP twice — the norm the kept resting needs, then that norm back to its
            // entry scale and its anchor: the order keeps at least what it did not ask out, so an ask that leaves
            // the placement minimum is always admitted, and the slice pays its ask or a wei or two under, never above
            x_.anchor = ExecMath._untranslate((r.principal - amountOut).fullMulDivUp(RAY, rf), lag)
                .fullMulDivUp(order.entryFactor, RAY);
        } else {
            // CEIL the amount into shares: placement is share-exact, so `inputShares < inputAmount` strictly for
            // `L > RAY` and a ratio-scaled anchor `ceil(S·a₂/a)` is INERT — it debits principal and pays 0 wei.
            // SAFETY: `amountOut <= r.value <= toUnderlying(r.shares)`, so the shares to burn never exceed them
            uint256 keptShares = r.shares - SupplyIndex._sharesToBurnFor(amountOut, inputSide.supplyIndex);
            // round UP twice, as the non-lent branch: the order keeps at least the shares it did not ask out
            x_.anchorShares =
                ExecMath._untranslate(keptShares.fullMulDivUp(RAY, rf), lag).fullMulDivUp(order.entryFactor, RAY);
            // round UP: the residual principal must never sit under the residual share value at the placement
            // index
            x_.anchor = uint256(order.inputAmount).fullMulDivUp(x_.anchorShares, order.inputShares);
        }
        RestingLegs memory kept = _restingAt(x_.anchorShares, x_.anchor, order, rf, lag, inputSide.supplyIndex);
        // residue floor: a slice leaves the order's resting leg at 0 (pruned by the caller) or at/above the
        // placement minimum — the same floor {UniPoolPairSweep._computeWallFill} clamps a fill's residual to, read
        // as the order's next exit will read it
        require(
            x_.anchor == 0 || kept.value >= LimitOrder._minTokenAmount(s, order.inputIsToken0),
            IUniPoolPairCore.UniPoolPairOrderBelowMinimum()
        );
        // round down, once, on the norm that leaves: custody debited by that floor still covers the wall
        x_.normPrincipal = r.normPrincipal - kept.normPrincipal;
        x_.principal = ExecMath._bucketResting(x_.normPrincipal, rf);
        if (!order.isLent) {
            x_.value = x_.principal;
            return x_;
        }
        x_.normShares = r.normShares - kept.normShares;
        x_.shares = ExecMath._bucketResting(x_.normShares, rf);
        x_.value = _lentValue(x_.shares, x_.principal, r.grown, order.inputAmount, inputSide.supplyIndex);
    }

    /// @notice The actor's own order, or a typed revert — the shared exit-path guard.
    /// @param s The pair's main storage.
    /// @param h The order the actor claims and its batch detail; its entry is set here.
    /// @return order_ The order (memory copy).
    function _loadOwnedOrder(IUniPoolPairCore.Storage storage s, OrderBatch.Held memory h)
        private
        view
        returns (Order memory order_)
    {
        (order_, h.index) = OrderBatch._load(s, h.batch, h.orderId);
        // a pruned or never-placed id reads a zero owner, which no actor is
        require(order_.owner == Utils._actor(), IUniPoolPairCore.UniPoolPairOrderNotFound());
    }

    /// @notice The order's one exit door, whole on `amountOut == 0` and a slice above: settles any FILLED output
    /// first, then pays the still-resting two-leg value real — or, a LENT order the side cannot pay now, re-homes
    /// its shares whole onto the maker's supply position — the resting leg never mints a shortfall claim. Every
    /// leg paid goes to `to` ({_setExitRecipient}).
    /// @param orderId The ID of the order to cancel.
    /// @param amountOut The resting value to take out, or 0 for the whole position.
    /// @param requireCash Whether a LENT exit must pay cash: reverts instead of re-homing the resting shares.
    /// @param to The recipient of every leg paid (cash, filled output; a re-home credits the maker); 0 = the actor.
    /// @param batch The order's batch detail, updated in place.
    /// @return cancelled_ The resting-leg value paid real this call (0 on a re-home; the filled-output settlement
    /// reports via its own {IUniPoolPairCore.OrderCollected} event, not here).
    /// @return batch_ The batch's detail after the cancel.
    function cancelOrder(uint256 orderId, uint256 amountOut, bool requireCash, address to, bytes memory batch)
        external
        returns (uint256 cancelled_, bytes memory batch_)
    {
        Utils._requireNotPaused(Constants.PAUSE_CANCEL_ORDER);
        _setExitRecipient(to);
        // ORDERING: the preamble runs before the body values anything ({exitOrders} says why)
        Liquidate.stabilizeEntry();
        cancelled_ = _cancel(OrderBatch.Held({ orderId: orderId, index: 0, batch: batch }), amountOut, requireCash);
        batch_ = batch;
        State.emitSync();
    }

    /// @notice The ONE cancel path: `amountOut == 0` removes the whole resting position, nonzero removes a slice.
    /// @param h The order to cancel and its batch detail, updated in place.
    /// @param amountOut The resting value to take out, or 0 for the whole position.
    /// @param requireCash Whether a LENT exit must pay cash (revert instead of re-homing its shares).
    /// @return cancelled_ The resting-leg value paid real this call (0 on a re-home).
    function _cancel(OrderBatch.Held memory h, uint256 amountOut, bool requireCash)
        private
        returns (uint256 cancelled_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        Order memory order = _loadOwnedOrder(s, h);
        TokenStorage storage inputSide = order.inputIsToken0 ? s.token0 : s.token1;

        // (1) fully filled (version mismatch): no resting input remains — settle the reserved filled output (same
        // logic as {collectOrder}, nothing dropped) and prune
        if (order.bucketVersion != _orderVersion(inputSide, order)) {
            require(amountOut == 0, IUniPoolPairCore.UniPoolPairOrderFilled());
            _settleClosedSlot(s, h, order, inputSide, true);
            _emitOrderCancelled(inputSide, h.orderId, order, true, 0, 0, 0);
            return 0;
        }

        // (2) partially filled / unfilled: settle the filled portion, then pay the resting legs — its own frame,
        // legacy codegen
        cancelled_ = _cancelRestingLegs(s, h, order, inputSide, amountOut, requireCash);
    }

    /// @notice Settles the filled output, then removes and settles the resting two-leg position, whole or sliced —
    /// paid real, or re-homed whole for a LENT order the side cannot pay now (own frame, legacy codegen).
    /// @param s The pair's main storage.
    /// @param h The order being cancelled and its batch detail.
    /// @param order The order (memory copy, re-anchored in place on a slice).
    /// @param inputSide The maker INPUT side.
    /// @param amountOut The resting value to take out, or 0 for the whole position.
    /// @param requireCash Whether a LENT exit must pay cash (revert instead of re-homing its shares).
    /// @return paid_ The resting-leg value paid real this call (0 on a re-home).
    function _cancelRestingLegs(
        IUniPoolPairCore.Storage storage s,
        OrderBatch.Held memory h,
        Order memory order,
        TokenStorage storage inputSide,
        uint256 amountOut,
        bool requireCash
    ) private returns (uint256 paid_) {
        ExecBucket storage bucket = _orderBucket(inputSide, order);
        // the CURRENT-factor read, taken BEFORE the empty-bucket reset in {_removeResting} can zero it: the whole
        // cancel's legs — the order's whole registered position, kept anchors zero
        RestingLegs memory x = _wholeResting(order, bucket, inputSide.supplyIndex);
        // an ask of exactly what rests is the whole cancel
        if (amountOut != 0 && amountOut != x.value) {
            x = _planSlice(s, order, inputSide, bucket, x, amountOut);
            // a slice that pays nothing would still debit the anchor — the inert shape, refused rather than
            // charged (a paid lent slice burns a share: its value is at most its shares' redemption)
            require(x.value != 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        }

        // settle the filled output (both legs via their reward-debt accumulators) BEFORE the anchor moves — the
        // reconstructions are keyed off it, so a lowered anchor would silently shrink the maker's unsettled claim
        uint256 settledOut = _settleFilledOutput(s, order, inputSide, _ownerFixedOutput(s, inputSide, order), false);

        paid_ = x.value;
        uint256 custodyDebit = x.principal;
        // route by lend status: a NON-LENT order earns no yield (`x.value == x.principal`) and its escrow is never
        // spilled, so {UniPoolPairClaim.orderEscrowPayoutBase} always covers it — it can never block. A LENT order is
        // a grown-value exit, ALL-OR-NOTHING: paid cash with its growth FRONTED from the reserve via `frontedYield`
        // when the side can deliver it now ({UniPoolPairClaim.lentExitPaysCash}), else its shares re-homed whole onto
        // the maker's supply position ({_rehomeResting}) — the order leaves the book either way, and the growth is
        // never smeared into `orderBalance`. A cash-required cancel skips the choice and lets the cash path's own
        // gates refuse it (block-and-retry). ORDERING: the payout base reads POST-debit, so the resting legs are
        // removed before the route is read
        uint256 fronted;
        if (!order.isLent) {
            require(
                Claim.orderEscrowPayoutBase(inputSide) >= paid_, IUniPoolPairCore.UniPoolPairInsufficientLiquidity()
            );
            _removeResting(s, inputSide, bucket, order, x);
        } else {
            _removeResting(s, inputSide, bucket, order, x);
            if (requireCash || Claim.lentExitPaysCash(inputSide, paid_)) {
                // only a cash exit burns; a re-homed stack stays outstanding and moves to the position
                State._burnSupplyShares(inputSide, x.shares);
                State._tagSharesSync(order.inputIsToken0);
                fronted = Claim._admitFrontOrRevert(
                    inputSide,
                    paid_,
                    Claim._escrowExitPayoutBase(inputSide),
                    paid_.zeroFloorSub(custodyDebit),
                    FrontReason.CANCEL
                );
                // two-bucket capacity gate, post-debit AND post-front: the cancelled lent principal leaves the
                // lent bucket while the side's debt stays. Provably redundant when the cash route was CHOSEN (the
                // predicate read it and the front booking is capped inside the envelope) — kept as the fail-closed
                // assert — and the live gate when cash was REQUIRED; the non-lent branch above is NEVER gated
                Claim._requireLentExitCapacity(inputSide);
            } else {
                _rehomeResting(s, inputSide, order, x);
                paid_ = 0;
            }
        }
        if (x.anchor == 0) {
            _deleteOrder(s, h);
        } else {
            _reanchorSlice(s, h, order, bucket, x.anchorShares, x.anchor);
        }
        // the grown-value exit pays in FULL. A lent claim is `shares · supplyIndex`, and the index is uncapped and
        // monotone, so the claim outgrows the uint128 ledgers it was escrowed in — exactly the domain
        // {UniPoolPairSupply.unlendShares} already returns its withdrawal in. Narrowing here reverted the whole cancel
        // (checked cast) AFTER the resting legs were removed and the front admitted, and since `supplyIndex` never goes
        // back down every retry hit the same wall: the order was live and permanently uncancellable
        if (paid_ > 0) {
            inputSide.tokenAddress.safeTransfer(_exitRecipient(), paid_);
        }
        // the collect event carries what the cancel event does not: the settled output and a slice's rewritten
        // anchors. A whole cancel that settled nothing has neither, and {OrderCancelled}'s `pruned` is its marker
        if (settledOut != 0 || x.anchor != 0) _emitOrderCollected(s, h.orderId, order, settledOut, x.anchor == 0);
        // SAFETY: the removed principal is a uint128-born fraction of `inputAmount`; the front is ceiling-bounded
        // by the uint128 reserve ledger it was admitted against
        _emitOrderCancelled(
            inputSide,
            h.orderId,
            order,
            x.anchor == 0,
            // forge-lint: disable-next-line(unsafe-typecast)
            uint128(custodyDebit),
            paid_.zeroFloorSub(custodyDebit),
            // forge-lint: disable-next-line(unsafe-typecast)
            uint128(fronted)
        );
    }

    /// @notice The lent cancel's re-home leg: the removed resting stack moves WHOLE onto the maker's supply
    /// position — the released principal as raw, the released shares unburned — instead of being paid cash. No
    /// front, and cap-neutral up to the rounding dust {UniPoolPairSupply._creditSupplyPosition} keeps out of
    /// `supplyBalance`.
    /// @param s The pair's main storage.
    /// @param inputSide The maker INPUT side.
    /// @param order The order (memory copy).
    /// @param x The legs the exit takes off.
    function _rehomeResting(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        Order memory order,
        RestingLegs memory x
    ) private {
        uint256 custodyDebit = x.principal;
        uint256 shares = x.shares;
        // a position's raw never sits below its shares (`L >= RAY`: a deposit mints at most one share per raw unit)
        // and {UniPoolPairSupply._principalFollowing} relies on it. A whole cancel keeps it by construction — both
        // legs floor the same factor off registered norms of `inputShares <= inputAmount` — but a slice removes a
        // norm DELTA from each pool, which can land the share leg ONE WEI above the principal leg. Burn that wei
        // rather than book it: pool-favoured, and the only direction that keeps the invariant
        if (shares > custodyDebit) {
            State._burnSupplyShares(inputSide, shares - custodyDebit);
            State._tagSharesSync(order.inputIsToken0);
            shares = custodyDebit;
        }
        // the position is the maker's whatever `to` names: `to` takes cash only, so the stack's unrealized growth
        // never lands at its old principal in a third party's position
        Supply._creditSupplyPosition(
            s, order.owner, order.inputIsToken0, custodyDebit.toUint128(), shares.toUint128(), 0
        );
    }

    /// @notice The 100%-filled (version-mismatched) exit shared by {_cancel} and {collectOrder}: settle the closed
    /// slot's reserved output, mark this claimant settled, prune the order.
    /// @param s The pair's main storage.
    /// @param h The order being pruned and its batch detail.
    /// @param order The order (memory copy).
    /// @param inputSide The maker INPUT side.
    /// @param cancelling Whether the caller emits {IUniPoolPairCore.OrderCancelled} next (its `pruned` is then the
    /// removal marker, and a settle of nothing emits no {IUniPoolPairCore.OrderCollected}).
    /// @return collectedOutput_ The real OUTPUT delivered.
    function _settleClosedSlot(
        IUniPoolPairCore.Storage storage s,
        OrderBatch.Held memory h,
        Order memory order,
        TokenStorage storage inputSide,
        bool cancelling
    ) private returns (uint256 collectedOutput_) {
        collectedOutput_ = _settleFilledOutput(s, order, inputSide, _ownerFixedOutput(s, inputSide, order), false);
        _noteClosedSlotSettled(s, inputSide, order);
        _deleteOrder(s, h);
        // on a collect, `pruned == true` here is the removal's only marker, so it goes out even when nothing settled
        if (!cancelling || collectedOutput_ != 0) _emitOrderCollected(s, h.orderId, order, collectedOutput_, true);
    }

    /// @notice Closes an order's entry: its batch's record is rewritten, or deleted once it holds no open order.
    /// @param s The pair's main storage.
    /// @param h The order leaving the book and its batch detail.
    function _deleteOrder(IUniPoolPairCore.Storage storage s, OrderBatch.Held memory h) private {
        OrderBatch._close(h.batch, h.index);
        OrderBatch._store(s, h.batch);
    }

    /// @notice Re-anchors a sliced order: re-snaps the reward-debt basis and lowers the anchor, in one record write.
    /// @param s The pair's main storage.
    /// @param h The sliced order and its batch detail.
    /// @param order The sliced order (memory copy), re-anchored in place.
    /// @param bucket The order's (version-matched) bucket.
    /// @param newShares The order's new yield-leg share anchor.
    /// @param newAmount The order's new raw-principal anchor.
    function _reanchorSlice(
        IUniPoolPairCore.Storage storage s,
        OrderBatch.Held memory h,
        Order memory order,
        ExecBucket storage bucket,
        uint256 newShares,
        uint256 newAmount
    ) private {
        // ORDERING: both filled-output reconstructions are reward-debt forms keyed off the anchor, so the re-snap
        // lands with the lowered anchor — otherwise the next settle re-multiplies THIS period's accumulator delta by
        // a smaller anchor and the maker's unsettled claim is eaten pro rata
        order.yieldAccEntry = Slot._acc(bucket, order.isLent);
        // `entryFactor` is NOT touched: it stays frozen for the order's whole life, which is what makes every
        // aggregate decrement a telescoping difference of REGISTERED norms
        if (order.isLent) order.inputShares = newShares.toUint128();
        order.inputAmount = newAmount.toUint128();
        OrderBatch._set(h.batch, h.index, order);
        OrderBatch._store(s, h.batch);
    }

    /// @notice The {IUniPoolPairCore.ExecBucketUpdated} emit keyed off an order's own live sub-bucket slot: the
    /// resting-leg cancel rewrites most of the slot, so it reports the whole of it — the indexer's absolute point
    /// for the slot between the narrower collect and closed-slot events.
    /// @param order The order whose slot is reported (memory copy).
    /// @param bucket The order's (version-matched) bucket.
    function _emitOrderBucket(Order memory order, ExecBucket storage bucket) private {
        State.emitExecBucket(
            Ticks._calcTickId(order.tick, order.bucketVersion), order.inputIsToken0, order.isLent, bucket
        );
    }

    /// @notice The {IUniPoolPairCore.OutputOwedUpdated} emit in its own frame (the settle frame is at the legacy
    /// pipeline's stack limit): the pot the partial collect drew from, after the draw.
    /// @param order The order that collected (memory copy).
    /// @param bucket Its live sub-bucket.
    function _emitOutputOwed(Order memory order, ExecBucket storage bucket) private {
        emit IUniPoolPairCore.OutputOwedUpdated(
            Ticks._calcTickId(order.tick, order.bucketVersion), order.inputIsToken0, order.isLent, Slot._pot(bucket)
        );
    }

    /// @notice The {IUniPoolPairCore.ClosedSlotSettled} emit in its own frame: the three fields a closed slot's
    /// settle moves, read after it.
    /// @param order The claimant that settled (memory copy).
    /// @param bucket Its closed (version-bumped) sub-bucket slot.
    function _emitClosedSlotSettled(Order memory order, ExecBucket storage bucket) private {
        uint64 count = bucket.count;
        // a slot whose last claimant settled has released its pot and custody ({UniPoolPairSlot._releaseResidue})
        (uint256 pot, uint256 custody) = count == 0 ? (0, 0) : (Slot._pot(bucket), Slot._custody(bucket));
        emit IUniPoolPairCore.ClosedSlotSettled(
            Ticks._calcTickId(order.tick, order.bucketVersion), order.inputIsToken0, order.isLent, count, pot, custody
        );
    }

    /// @notice The {IUniPoolPairCore.OrderCancelled} emit in its own frame (keeps the cancel frames off stack-too-deep,
    /// legacy codegen).
    /// @param inputSide Storage pointer to the maker input side.
    /// @param orderId The cancelled order id.
    /// @param order The order (memory copy).
    /// @param pruned Whether the order record was deleted (a whole cancel, or the settle of a fully filled order).
    /// @param principalReturned This order's still-resting raw principal released from custody (paid, or re-homed as
    /// raw), read before the removal: without the bucket's custody residue an emptying exit also releases, which a
    /// re-home credits with it (see {IUniPoolPairCore.OrderCancelled}).
    /// @param yieldPaid The resting yield paid on top of the principal (0 on a re-home).
    /// @param fronted The unrealized-yield front admitted by the lent cash branch (0 on a re-home).
    function _emitOrderCancelled(
        TokenStorage storage inputSide,
        uint256 orderId,
        Order memory order,
        bool pruned,
        uint128 principalReturned,
        uint256 yieldPaid,
        uint128 fronted
    ) internal {
        OrderCancelledData memory d;
        d.bucketTickId = Ticks._calcTickId(order.tick, order.bucketVersion);
        d.inputIsToken0 = order.inputIsToken0;
        d.isLent = order.isLent;
        d.pruned = pruned;
        d.principalReturned = principalReturned;
        d.yieldPaid = yieldPaid;
        d.fronted = fronted;
        d.orderBalanceAfter = inputSide.orderBalance;
        d.lentOrderTotalAfter = inputSide.lentOrderTotal;
        emit IUniPoolPairCore.OrderCancelled(Utils._actor(), orderId, d);
    }

    /// @notice The {IUniPoolPairCore.OrderCollected} emit in its own frame; carries the order's post-call record
    /// (zeros when pruned). Every collect emits it; a cancel emits it when it settled filled output or re-anchored a
    /// slice, the two things {IUniPoolPairCore.OrderCancelled} does not carry.
    /// @param s The pair's main storage.
    /// @param orderId The collected order id.
    /// @param order The order (memory copy, as its entry holds it after the call).
    /// @param collectedOutput The real output delivered this call — the settled amount too (both legs settle in
    /// OUTPUT units, so `filledValueSettled` carries the same figure).
    /// @param pruned Whether the order was deleted (fully filled / cancelled).
    function _emitOrderCollected(
        IUniPoolPairCore.Storage storage s,
        uint256 orderId,
        Order memory order,
        uint256 collectedOutput,
        bool pruned
    ) internal {
        OrderCollectedData memory d;
        d.bucketTickId = Ticks._calcTickId(order.tick, order.bucketVersion);
        d.inputIsToken0 = order.inputIsToken0;
        d.isLent = order.isLent;
        d.filledValueSettled = collectedOutput;
        d.collectedOutput = collectedOutput;
        d.pruned = pruned;
        if (!pruned) {
            d.newInputAmount = order.inputAmount;
            d.newInputShares = order.inputShares;
            d.newEntryFactor = order.entryFactor;
            d.newYieldAccEntry = order.yieldAccEntry;
        }
        d.fillClaimsOwedAfter = (order.inputIsToken0 ? s.token1 : s.token0).fillClaimsOwed;
        emit IUniPoolPairCore.OrderCollected(Utils._actor(), orderId, d);
    }

    /// @notice Retires an emptied sub-bucket: total factor/norm reset, residue release and the shared bitmap
    /// un-set; a no-op while any member (or the flip cell's pot) still rests.
    /// @param s The pair's main storage.
    /// @param inputSide The maker INPUT side.
    /// @param bucket The order's (version-matched) bucket, `count` already decremented.
    /// @param order The exiting order (memory copy).
    /// @param burned The shares this exit itself takes out of the bucket (excluded from the orphan clamp).
    /// @return orphanShares_ The unowned shares the terminal ledger sweeps out with this exit.
    function _resetIfEmpty(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        ExecBucket storage bucket,
        Order memory order,
        uint256 burned
    ) private returns (uint256 orphanShares_) {
        // composite membership: the flip cell's pot keeps the bucket populated after its last member leaves — the
        // total reset would zero the factor the pot's norm rests at (stranding its escrow) and the bitmap un-set
        // would strand it out of every future sweep
        if (bucket.count != 0 || (!order.isLent && bucket.potNorm != 0)) return 0;
        // empty sub-bucket: TOTAL reset, factor AND its own leg's norm pools (the other leg is zero by
        // construction). The clamped floor removals above leave norm-unit dust worth < 2 wei at the DEPLETED
        // factor; re-opening at RAY would revalue it into up to RAY/factor wei of PHANTOM resting a sweep would
        // "fill" against other makers' real `orderBalance`. Absolute pots persist (owed to past members); the shared
        // bitmap bit is un-set only once the OTHER sub-bucket is empty too (one bitmap, two sub-buckets)
        bucket.remainingFactor = 0;
        if (order.isLent) {
            // the aggregate and the members reconstruct through the same shared factor but floor
            // independently, so shares end up owned by nobody and the reset below retires the only record of them.
            // `restingShares` is not a reconstruction — it is what this bucket still holds in `totalSupplyShares`
            // after this exit's own removal — so sweeping it is EXACT, whatever the floors dropped along the way. The
            // clamp against the non-reserve share pool stays as a structural backstop: an over-burn would walk
            // `totalSupplyShares` into `reserveShares` and panic the liquidation cascade
            orphanShares_ = FixedPointMathLib.min(
                bucket.restingShares,
                uint256(inputSide.totalSupplyShares).zeroFloorSub(inputSide.reserveShares).zeroFloorSub(burned)
            );
            bucket.restingShares = 0;
            bucket.orderYieldPrincipalNorm = 0;
        }
        Slot._clearNorm(bucket, order.isLent);
        // every member exited (each settling first), so the surviving custody/pot residue is unowned draw
        // dust — release it instead of stranding it as a reservation forever
        Slot._releaseResidue(inputSide, order.inputIsToken0 ? s.token1 : s.token0, bucket, order.isLent);
        if (_tickHasNoResting(inputSide, order.tick)) {
            inputSide.execBitmap.unset(Utils._calcBitmapIndex(order.tick));
        }
    }

    /// @notice Removes the legs a cancel takes off its bucket's pools — the order's whole registered position on a
    /// whole cancel, a slice's norm delta otherwise. The exit's OWN shares are settled by the caller (burned on a
    /// cash exit, moved whole to the maker's supply position on a re-home); only the unowned orphans the terminal
    /// sweep finds leave the pool here.
    /// @param s The pair's main storage.
    /// @param inputSide The maker INPUT side.
    /// @param bucket The order's (version-matched) bucket.
    /// @param order The order (memory copy, at its CURRENT anchor).
    /// @param x The legs the exit takes off (kept anchors zero to remove everything). On a LENT exit its
    /// `principal` is rewritten to what `lentOrderTotal` shed, the released custody residue included.
    function _removeResting(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        ExecBucket storage bucket,
        Order memory order,
        RestingLegs memory x
    ) internal {
        // the yield-leg growth is fronted from the collective liquidity by the caller, never smeared into the
        // shared custody aggregate — so the custody debit stays principal-exact
        uint256 custodyDebit = x.principal;
        uint256 lentBefore = inputSide.lentOrderTotal;
        // EVERY exit removes a DIFFERENCE OF REGISTERED NORMS, `_normalize(old, entryFactor) −
        // _normalize(new, entryFactor)` (each translated to the current scale), which telescopes EXACTLY across any
        // number of slices because `entryFactor` is frozen for the order's whole life. `_normalize(Δqty,
        // entryFactor)` does not: floor is subadditive, so it under-removes and leaves phantom norm behind, which
        // under-divides the reward-debt accumulators and re-values into phantom resting at a re-open. The SHARE pool
        // telescopes on the SAME discipline, so it stays at least Σ of the resting members' translated share norms
        // (exactly Σ while no rescale floored it), in lockstep with the principal pool (equal at an unmoved index).
        // BINARY split, the exact mirror of what {UniPoolPairLimitOrder.placeOrder} added: the whole order was
        // booked on ONE leg
        if (order.isLent) {
            // round down: the burn is the floor of what the share pool's reading loses for that norm, so the members
            // together never burn above the pool's reading, itself at or under the EXACT ledger a fill snaps to it
            bucket.restingShares = bucket.restingShares.zeroFloorSub(x.shares);
            bucket.orderYieldPrincipalNorm = bucket.orderYieldPrincipalNorm.zeroFloorSub(x.normPrincipal);
        }
        // the custody mirror follows the debit on BOTH legs, so the last exit can release what no member owns
        Slot._leave(bucket, order.isLent, order.isLent ? x.normShares : x.normPrincipal, custodyDebit);
        uint256 orphanShares;
        // `count` is LEAVE-ALONE on a slice: the order is still a live member, which makes the empty-bucket total
        // reset below structurally unreachable from a partial cancel
        if (x.anchor == 0) {
            // SAFETY: this order is a live member of the sub-bucket (version matched, not yet removed)
            bucket.count -= 1;
            orphanShares = _resetIfEmpty(s, inputSide, bucket, order, x.shares);
        }
        State._burnSupplyShares(inputSide, orphanShares);
        if (orphanShares != 0) {
            State._tagSharesSync(order.inputIsToken0);
        }
        // principal-exact custody debit: the yield-leg growth is fronted by the caller, never smeared
        // into the shared `orderBalance`
        inputSide.orderBalance = uint128(uint256(inputSide.orderBalance).zeroFloorSub(custodyDebit));
        // release the placement-time lent underlying (the resting yield-leg principal `principal − dead`; 0 when
        // non-lent) so `lentOrderTotal` stays the exact occupancy and a later first-come-first-served admission
        // reclaims the budget
        inputSide.lentOrderTotal =
            uint128(uint256(inputSide.lentOrderTotal).zeroFloorSub(order.isLent ? custodyDebit : 0));
        // a re-home must stay cap-neutral: the supply position gains EXACTLY what `lentOrderTotal` shed, the
        // custody residue the bucket's last exit released included ({_rehomeResting} reads `x.principal`)
        if (order.isLent) x.principal = lentBefore - inputSide.lentOrderTotal;

        _emitOrderBucket(order, bucket);
    }

    /**
     * @notice Collects the FILLED output of a (partially or fully) filled limit order (the swap-hook fill), then
     * re-snaps the order's `yieldAccEntry` so a double-collect is impossible.
     * @dev Only the maker may collect. Both legs settle off the reward-debt accumulators in OUTPUT units — the yield
     * leg draws `_normalize(inputShares, entryFactor)·(yieldFillAcc − yieldAccEntry)/ACC_SCALE`, scale by scale
     * ({_memberOutput}; a bucket-version mismatch ⇒ 100% filled): the kept output (the fill at `B` plus the maker
     * fee) of
     * exactly the fills it rested for, each at its own fill's rates, paid REAL from the OUTPUT side via the netted
     * {UniPoolPairClaim._fillPayoutBase} (never deferred by utilization: the backing arrived with the fill and is
     * always physically present). If the order is now fully filled it is pruned; otherwise NO LEG IS
     * RE-ANCHORED — `inputShares`/`entryFactor`/`inputAmount` keep their placement values and only `yieldAccEntry`
     * advances. Reverts if no fill has accrued since the last settle; a sub-unit accrual pays 0 and is not carried.
     * @param orderId The ID of the order to collect.
     * @param to The recipient of the filled output; 0 = the actor.
     * @param batch The order's batch detail, updated in place.
     * @return collectedOutput_ The real OUTPUT amount delivered this call.
     * @return claimedOutput_ Always 0 (the shortfall class is retired).
     * @return batch_ The batch's detail after the collect.
     */
    function collectOrder(uint256 orderId, address to, bytes memory batch)
        external
        returns (uint256 collectedOutput_, uint256 claimedOutput_, bytes memory batch_)
    {
        Utils._requireNotPaused(Constants.PAUSE_COLLECT_ORDER);
        _setExitRecipient(to);
        // ORDERING: the preamble runs before the body values anything ({exitOrders} says why)
        Liquidate.stabilizeEntry();
        collectedOutput_ = _collect(OrderBatch.Held({ orderId: orderId, index: 0, batch: batch }));
        State.emitSync();
        return (collectedOutput_, 0, batch);
    }

    /// @notice Hands the actor's order to `to`: the order's owner moves, nothing else — in place when it is its
    /// record's only order, else out of its batch into a record of its own, keyed by its id with
    /// {UniPoolPairOrderBatch.SPLIT}.
    /// @param orderId The ID of the order to transfer.
    /// @param to The new owner (neither zero nor the actor).
    /// @param data Reserved for a recipient callback; must be empty.
    /// @param batch The order's batch detail, updated in place.
    /// @return batch_ The batch's detail after the transfer.
    /// @return movedBatch_ The detail of the order's own record when it left a batch of several, else empty.
    function transferOrder(uint256 orderId, address to, bytes calldata data, bytes memory batch)
        external
        returns (bytes memory batch_, bytes memory movedBatch_)
    {
        Utils._requireNotPaused(Constants.PAUSE_TRANSFER_ORDER);
        address actor = Utils._actor();
        require(to != address(0) && to != actor, IUniPoolPairCore.UniPoolPairInvalidTo());
        require(data.length == 0, IUniPoolPairCore.UniPoolPairInvalidData());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (Order memory order, uint256 index) = OrderBatch._load(s, batch, orderId);
        require(order.owner == actor, IUniPoolPairCore.UniPoolPairOrderNotFound());
        order.owner = to;
        if (OrderBatch._count(batch) == 1) {
            OrderBatch._setOwner(batch, to);
            OrderBatch._store(s, batch);
        } else {
            OrderBatch._close(batch, index);
            OrderBatch._store(s, batch);
            uint256 key = orderId | OrderBatch.SPLIT | OrderBatch.ORDER;
            // an order leaves a batch of several once: its own record is written here, then only rewritten in place
            require(s.orderBatch[key] == 0, IUniPoolPairCore.UniPoolPairOrderBatchMismatch());
            movedBatch_ = OrderBatch._new(key, to, 1);
            OrderBatch._set(movedBatch_, 0, order);
            s.orderBatch[key] = keccak256(movedBatch_);
        }
        batch_ = batch;
        emit IUniPoolPairCore.OrderOwnershipTransferred(orderId, actor, to);
    }

    /// @notice Runs each exit as its door would, in order, behind one entry preamble, re-run before each later exit
    /// when the first leaves a side parked or a multiplier reset pending.
    /// @param exits The exits to run.
    /// @param to The recipient of every leg paid; 0 = the actor.
    /// @param batches The batch details of the orders exited, each updated in place.
    /// @return batches_ The same details after the exits.
    function exitOrders(OrderExit[] memory exits, address to, bytes[] memory batches)
        public
        returns (bytes[] memory batches_)
    {
        Utils._requireNotPaused(Constants.PAUSE_EXIT_ORDERS);
        require(exits.length != 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        _setExitRecipient(to);
        // accrue interest into the index, THEN settle any pending liquidation, BEFORE any exit values its legs: a
        // LENT cancel FRONTS the maker's grown value against the accrued receivable ({_admitFrontOrRevert}) and a
        // collect pays from the debt-netted {UniPoolPairClaim._fillPayoutBase} — a stale liquidatable loan inflates
        // both. No exit moves what a walk reads to find a due tick, so a same-block re-run is idle unless this one
        // left work behind (a parked side, a pending multiplier reset): only then does each later exit re-run it, so
        // every exit runs on the state its own door would see
        Liquidate.stabilizeEntry();
        bool rerun = !State._preambleSettled(Utils._getMainStorage());
        // a run of liquidity closes pays its legs once per token, after its last close: each close's payout check
        // reads the balance net of the legs still owed, so it sees what it would after their transfers
        uint256 owed0;
        uint256 owed1;
        for (uint256 i; i < exits.length; ++i) {
            OrderExit memory exit = exits[i];
            if (exit.kind == uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY)) {
                if (rerun && i != 0) {
                    _payCloses(owed0, owed1);
                    (owed0, owed1) = (0, 0);
                    Liquidate.stabilizeEntry();
                }
                Utils._requireNotPaused(Constants.PAUSE_CLOSE_LIQUIDITY);
                require(exit.amount != 0 && exit.amount <= WAD, IUniPoolPairCore.UniPoolPairInvalidAmount());
                (uint256 amount0, uint256 amount1) = Flip.closeLegsOwed(exit.tick, exit.amount, owed0, owed1);
                (owed0, owed1) = (owed0 + amount0, owed1 + amount1);
            } else {
                if (owed0 != 0 || owed1 != 0) {
                    _payCloses(owed0, owed1);
                    (owed0, owed1) = (0, 0);
                }
                if (rerun && i != 0) Liquidate.stabilizeEntry();
                _exit(exit, batches);
            }
        }
        if (owed0 != 0 || owed1 != 0) _payCloses(owed0, owed1);
        batches_ = batches;
        State.emitSync();
    }

    /// @notice Pays the exit recipient what a run of liquidity closes owes.
    /// @param owed0 The token0 owed.
    /// @param owed1 The token1 owed.
    function _payCloses(uint256 owed0, uint256 owed1) private {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (owed0 != 0) s.token0.tokenAddress.safeTransfer(_exitRecipient(), owed0);
        if (owed1 != 0) s.token1.tokenAddress.safeTransfer(_exitRecipient(), owed1);
    }

    /// @notice One batch order exit through its own door's pause bit and body.
    /// @param exit The exit to run, not a liquidity close.
    /// @param batches The batch details of the orders exited, the exit's own updated in place.
    function _exit(OrderExit memory exit, bytes[] memory batches) private {
        uint8 kind = exit.kind;
        if (kind == uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER)) {
            Utils._requireNotPaused(Constants.PAUSE_CANCEL_ORDER);
            _cancel(_held(batches, exit.orderId), exit.amount, exit.requireCash);
        } else if (kind == uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER)) {
            Utils._requireNotPaused(Constants.PAUSE_COLLECT_ORDER);
            _collect(_held(batches, exit.orderId));
        } else {
            revert IUniPoolPairCore.UniPoolPairInvalidActionKind();
        }
    }

    /// @param batches The batch details of an exit batch.
    /// @param orderId The order an exit names.
    /// @return h_ The order and the first detail holding it open (empty when none does: an absent order).
    function _held(bytes[] memory batches, uint256 orderId) private pure returns (OrderBatch.Held memory h_) {
        h_.orderId = orderId;
        uint256 found = OrderBatch._find(batches, orderId);
        if (found < batches.length) h_.batch = batches[found];
    }

    /// @notice The collect: the maker's two-leg reward-debt slices paid real, then the `yieldAccEntry` re-snap.
    /// @param h The order to collect and its batch detail, updated in place.
    /// @return collectedOutput_ The real OUTPUT amount delivered this call.
    function _collect(OrderBatch.Held memory h) private returns (uint256 collectedOutput_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        Order memory order = _loadOwnedOrder(s, h);
        TokenStorage storage inputSide = order.inputIsToken0 ? s.token0 : s.token1;
        uint232 currentVersion = _orderVersion(inputSide, order);

        if (order.bucketVersion != currentVersion) {
            // 100% filled (the bucket was mass-consumed after this order joined): settle the whole input's output
            // (both legs), prune.
            return _settleClosedSlot(s, h, order, inputSide, false);
        }

        // partially filled: BOTH legs settle off the reward-debt accumulator, so the "is anything owed" gate reads
        // the accumulator delta too — the anchors no longer move, so a reconstructed `filled` would stay positive
        // forever and let a settled order collect zero again
        ExecBucket storage bucket = _orderBucket(inputSide, order);
        uint256 fixedOwed = _ownerFixedOutput(s, inputSide, order);
        uint256 acc = Slot._acc(bucket, order.isLent);
        require(acc > order.yieldAccEntry || fixedOwed > 0, IUniPoolPairCore.UniPoolPairNothingToCollect());

        collectedOutput_ = _settleFilledOutput(s, order, inputSide, fixedOwed, true);

        // NO LEG IS RE-ANCHORED. The `yieldAccEntry` re-snap alone makes a double-collect impossible on both legs
        // (a settled fill falls behind the snapshot), so a COLLECT leaves `inputShares`/`entryFactor`/`inputAmount`
        // untouched. Only `entryFactor` is frozen for the order's whole life — a partial cancel rewrites the other
        // two ({_reanchorSlice}). That is what lets an exit remove its EXACT registered norm
        // ({_removeResting}) instead of a floored reconstruction that erodes on every collect
        order.yieldAccEntry = acc;
        OrderBatch._set(h.batch, h.index, order);
        OrderBatch._store(s, h.batch);
        _emitOrderCollected(s, h.orderId, order, collectedOutput_, false);
    }

    /**
     * @notice Settle a maker's FILLED output off the bucket's RESERVED output pool: pay it REAL from the OUTPUT side
     * via the NETTED fill base (always covered, even under utilization), decrement the bucket + the OUTPUT side's
     * `fillClaimsOwed`. A no-op returning 0 when no fill has accrued to either leg since the order's
     * `yieldAccEntry` snapshot — a sub-wei attribution floors to zero and takes that branch too. Split out so both
     * {collectOrder} and {cancelOrder} settle filled output the same way (legacy codegen).
     * @dev The maker output is NOT re-valued at the current index. Both legs settle off reward-debt accumulators in
     * OUTPUT units — only the fills the order was resting for, each at its own fill's proceeds and fee, on the norm
     * the order's join registered in the divisor, uniform for the partial and fully-filled (version mismatch) paths
     * (a mass-close bumps the version and parks this slot's pot and accumulator, {UniPoolPairSlot._close}):
     *  - YIELD leg (lent orders): `_normalize(inputShares, entryFactor)·(yieldFillAcc − yieldAccEntry)/ACC_SCALE`
     * — the
     *    order's registered weight times the accumulator advance, per scale ({_memberOutput});
     *  - FIXED leg (non-lent orders): the caller passes {_ownerFixedOutput}'s reconstruction, the same form on the
     *    registered fixed norm.
     * Neither leg divides a pot, so a payout never depends on who settles first; {_drawFilledSlices} only caps each
     * at its live sub-pot, and the sub-unit residue the floors leave is released as ownerless surplus once the slot's
     * last claimant has settled ({_noteClosedSlotSettled}) or its last member has left ({_resetIfEmpty}) — never
     * drawn by anyone. The decrement removes the summed slice from the slot's pot ({UniPoolPairSlot._pot}) and
     * from `fillClaimsOwed` (lockstep keeps
     * `fillClaimsOwed == Σ_bucket pot`); the payout uses {_returnRealOrClaim} with the SENIOR-MOST
     * {UniPoolPairClaim._fillPayoutBase}, which by the accounting identity always covers the slice. The shortfall
     * class is retired: a short base REVERTS block-and-retry, never a deferred claim.
     * @param s The pair's main storage.
     * @param order The order (memory copy; `tick`/`bucketVersion` locate the reserved pool; `inputIsToken0` the side;
     * `inputShares`/`entryFactor`/`yieldAccEntry` reconstruct the yield-leg output — all pre-re-anchor here).
     * @param inputSide The maker INPUT side (holds the exec grid + the bucket with the reserved-output accumulators).
     * @param fixedOutput The maker's fixed-leg OUTPUT owed ({_ownerFixedOutput}).
     * @param reportPot Whether to emit {IUniPoolPairCore.OutputOwedUpdated} for a non-zero draw: the partial collect
     * does (the pot is the one sub-bucket field it changes); a cancel does not (its own events follow), nor the
     * closed-slot settle ({_noteClosedSlotSettled} reports the pot with the fields it moves).
     * @return collectedOutput_ The real OUTPUT delivered — the {IUniPoolPairCore.OrderCollected} settled amount too:
     * a per-call delta, each leg capped at its live sub-pot and never the raw reconstruction.
     */
    function _settleFilledOutput(
        IUniPoolPairCore.Storage storage s,
        Order memory order,
        TokenStorage storage inputSide,
        uint256 fixedOutput,
        bool reportPot
    ) internal returns (uint256 collectedOutput_) {
        // the pool + its accumulators live on the order's `bucketVersion` slot of ITS sub-bucket (lent vs non-lent
        // split), where the fill accrued them (a mass-close bumps the version and parks them on this slot — so the
        // fully-filled read still sees the final acc).
        ExecBucket storage bucket = _orderBucket(inputSide, order);
        uint256 yieldOutput = _ownerYieldOutput(s, order, bucket);
        if (yieldOutput == 0 && fixedOutput == 0) {
            return 0;
        }
        uint256 makerOutput = _drawFilledSlices(bucket, yieldOutput, fixedOutput);
        if (makerOutput == 0) {
            // reserved pool already drained (dust) — nothing to pay, nothing changed
            return 0;
        }
        if (reportPot) _emitOutputOwed(order, bucket);

        bool outputIsToken0 = !order.inputIsToken0;
        TokenStorage storage outputSide = outputIsToken0 ? s.token0 : s.token1;
        // release the fill reservation in lockstep (`fillClaimsOwed == Σ` slot pots; the dead sub-pot is a
        // sub-account of the pot, never an extra identity term), then pay from the NETTED fill base: the
        // backing identity means the base always covers the slice; a fully-defaulted terminal corner reverts
        // block-and-retry inside {_returnRealOrClaim} (the reservation rolls back), never a deferred claim
        outputSide.fillClaimsOwed = outputSide.fillClaimsOwed.zeroFloorSub(makerOutput);
        collectedOutput_ = _returnRealOrClaim(outputSide, makerOutput, IERC20(outputSide.tokenAddress));
    }

    /**
     * @notice Draw a maker's per-leg OUTPUT slices out of a bucket's reserved pot and return their sum. Mutates the
     * bucket only (the caller handles `fillClaimsOwed` + the payout).
     * @dev Both legs are reward-debt reconstructions already in OUTPUT units — no pot division, no denominator — so
     * Σ member draws telescopes under each accrued sub-pot by construction and a payout never depends on the settle
     * order: both advances round DOWN, each member floors its REGISTERED norm times the advance, per scale
     * ({_memberOutput}), and every accumulator's divisor is at least the sum of those norms. The
     * pot cap is a solvency belt that never binds on a live slot; the dust the floors leave is
     * released as ownerless surplus at the slot's last exit ({UniPoolPairSlot._releaseResidue}), never drawn.
     * Split out of {_settleFilledOutput} so its temporaries stay off
     * that frame (legacy codegen).
     * @param bucket The reserved pool's bucket (the order's `bucketVersion` slot).
     * @param yieldOutput The maker's yield-leg OUTPUT owed (the LENT reward-debt reconstruction).
     * @param fixedOutput The maker's fixed-leg OUTPUT owed (the NON-LENT reward-debt reconstruction).
     * @return makerOutput_ The summed OUTPUT slice owed to the maker (0 when the pool is already drained).
     */
    function _drawFilledSlices(ExecBucket storage bucket, uint256 yieldOutput, uint256 fixedOutput)
        internal
        returns (uint256 makerOutput_)
    {
        makerOutput_ = _cappedSlices(bucket, yieldOutput, fixedOutput);
        if (makerOutput_ != 0) Slot._drawPot(bucket, makerOutput_);
    }

    /// @notice A maker's per-leg OUTPUT slices summed and capped at the bucket's reserved pot: what a settle pays.
    /// @param bucket The reserved pool's bucket (the order's `bucketVersion` slot).
    /// @param yieldOutput The maker's yield-leg OUTPUT owed (the LENT reward-debt reconstruction).
    /// @param fixedOutput The maker's fixed-leg OUTPUT owed (the NON-LENT reward-debt reconstruction).
    /// @return makerOutput_ The summed OUTPUT slice owed to the maker (0 when the pool is already drained).
    function _cappedSlices(ExecBucket storage bucket, uint256 yieldOutput, uint256 fixedOutput)
        internal
        view
        returns (uint256 makerOutput_)
    {
        // a sub-bucket holds ONE leg and an order rests on one sub-bucket, so exactly one of the two is nonzero;
        // the pot cap is a solvency belt that never binds, not an allocation rule: the accumulator advances round
        // DOWN over a divisor of at least Σ registered norms, and each claim floors its own norm
        makerOutput_ = FixedPointMathLib.min(yieldOutput + fixedOutput, Slot._pot(bucket));
    }

    /// @notice The maker's accrued fixed-leg OUTPUT: {_memberOutput} on its raw-principal anchor, on the order's own
    /// (possibly closed) sub-bucket slot — the reward-debt reconstruction on the NON-LENT sub-bucket's accumulator
    /// (its accumulator carries OUTPUT per plain fixed norm; the yield leg never fills there). Zero for a
    /// lent order (its output rides the LENT accumulator, drawn in {_settleFilledOutput}).
    /// @param s The pair's main storage.
    /// @param inputSide The order's INPUT token side.
    /// @param order The order (memory copy, pre-re-anchor).
    /// @return output_ The reconstructed fixed-leg output (floor; {_drawFilledSlices} caps at the live pot).
    function _ownerFixedOutput(IUniPoolPairCore.Storage storage s, TokenStorage storage inputSide, Order memory order)
        internal
        view
        returns (uint256 output_)
    {
        if (order.isLent) return 0;
        output_ = _memberOutput(s, order, _orderBucket(inputSide, order), order.inputAmount);
    }

    /// @notice The maker's accrued yield-leg OUTPUT: {_memberOutput} on its share anchor; zero for a non-lent order.
    /// @param s The pair's main storage.
    /// @param order The order (memory copy, pre-re-anchor).
    /// @param bucket The order's (possibly closed) sub-bucket slot.
    /// @return output_ The reconstructed yield-leg output (floor; {_drawFilledSlices} caps at the live pot).
    function _ownerYieldOutput(IUniPoolPairCore.Storage storage s, Order memory order, ExecBucket storage bucket)
        internal
        view
        returns (uint256 output_)
    {
        if (!order.isLent) return 0;
        output_ = _memberOutput(s, order, bucket, order.inputShares);
    }

    /// @notice A member's OUTPUT past its `yieldAccEntry`, scale by scale, on its norm floored to each scale.
    /// @param s The pair's main storage.
    /// @param order The member (memory copy, pre-re-anchor).
    /// @param bucket The member's (possibly closed) sub-bucket slot.
    /// @param qty The member's anchor on the slot's leg: its shares when lent, its raw principal when not.
    /// @return output_ The accrued output (a floor per scale; {_drawFilledSlices} caps at the live pot).
    function _memberOutput(
        IUniPoolPairCore.Storage storage s,
        Order memory order,
        ExecBucket storage bucket,
        uint256 qty
    ) internal view returns (uint256 output_) {
        uint256 registered = ExecMath._normalize(qty, order.entryFactor);
        uint256 lagNow = bucket.scale - order.entryScale;
        uint256 floorAcc = order.yieldAccEntry;
        // bounded: from MAX_SCALE_LAG rescales on, every registered norm translates to zero
        for (uint256 lag; lag <= lagNow && lag < ExecMath.MAX_SCALE_LAG; ++lag) {
            uint256 norm = ExecMath._translate(registered, lag);
            if (norm == 0) break;
            uint256 endAcc =
                lag == lagNow ? Slot._acc(bucket, order.isLent) : _scaleEndAcc(s, order, order.entryScale + lag);
            // the accumulator is monotone across scales: a scale that ended before the entry (or a re-snap) adds
            // nothing, and each scale only counts its advance past the later of the entry and the previous end
            if (endAcc > floorAcc) {
                // round down twice ({UniPoolPairExecMath._memberAccrual}): the norm, then the advance, so Σ member
                // draws never reaches the accrued pot and the caps never bind on a live slot
                output_ += ExecMath._normAccrual(norm, endAcc - floorAcc);
                floorAcc = endAcc;
            }
        }
    }

    /// @param s The pair's main storage.
    /// @param order The member (memory copy; its side, sub-bucket and slot key the snapshot).
    /// @param scale A scale of the member's slot that has ended.
    /// @return acc_ The slot's `yieldFillAcc` when that scale ended.
    function _scaleEndAcc(IUniPoolPairCore.Storage storage s, Order memory order, uint256 scale)
        private
        view
        returns (uint256 acc_)
    {
        TickId slot = Ticks._calcTickId(order.tick, order.bucketVersion);
        acc_ = s.execScaleAcc[order.inputIsToken0][order.isLent][slot][scale];
    }

    /// @notice Marks one closed-slot claimant as settled: decrements the slot's `count` (the members resting at the
    /// mass-close — each prunes exactly once) and, once the last claimant leaves, releases the slot's reserved-output
    /// residue as ownerless surplus.
    /// @param s The pair's main storage.
    /// @param inputSide The order's INPUT token side.
    /// @param order The pruned order (memory copy; its `bucketVersion` keys the closed slot).
    function _noteClosedSlotSettled(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        Order memory order
    ) internal {
        ExecBucket storage bucket = _orderBucket(inputSide, order);
        uint64 count = bucket.count;
        bucket.count = count <= 1 ? 0 : count - 1;
        if (bucket.count == 0) {
            Slot._releaseResidue(inputSide, order.inputIsToken0 ? s.token1 : s.token0, bucket, order.isLent);
        }
        // ORDERING: after the residue release, so the last claimant reports the released pot and custody as 0
        _emitClosedSlotSettled(order, bucket);
    }

    /// @notice `order`'s exec sub-bucket (lent → `execTick`, non-lent → `execTickDead`) at its frozen version.
    /// @param inputSide Storage pointer to the order's INPUT token side (where the exec buckets live).
    /// @param order The resting order whose sub-bucket to load.
    /// @return bucket_ Storage pointer to the order's exec sub-bucket at `order.bucketVersion`.
    function _orderBucket(TokenStorage storage inputSide, Order memory order)
        internal
        view
        returns (ExecBucket storage bucket_)
    {
        bucket_ = order.isLent
            ? inputSide.execTick[Ticks._calcTickId(order.tick, order.bucketVersion)]
            : inputSide.execTickDead[Ticks._calcTickId(order.tick, order.bucketVersion)];
    }

    /// @notice The CURRENT version of `order`'s sub-bucket; a mismatch with `order.bucketVersion` means 100% filled.
    /// @param inputSide Storage pointer to the order's INPUT token side.
    /// @param order The resting order whose sub-bucket version to read.
    /// @return version_ The current version counter of the lent or dead sub-bucket at `order.tick`.
    function _orderVersion(TokenStorage storage inputSide, Order memory order)
        internal
        view
        returns (uint232 version_)
    {
        (version_,) = ExecVersions._read(inputSide, order.tick, order.isLent);
    }

    /// @notice True when BOTH current-version sub-buckets at `tick` are empty — the shared bitmap bit may be un-set.
    /// The flip cell's pot counts as dead-side resting (composite membership).
    /// @param inputSide Storage pointer to the INPUT token side whose exec buckets are checked.
    /// @param tick The exec tick to check.
    /// @return empty_ Whether both current-version sub-buckets at `tick` hold nothing resting.
    function _tickHasNoResting(TokenStorage storage inputSide, int24 tick) internal view returns (bool empty_) {
        uint256 word = ExecVersions._load(inputSide, tick);
        (uint232 deadVersion, uint8 deadTag) = ExecVersions._leg(word, tick, false);
        (uint232 lentVersion,) = ExecVersions._leg(word, tick, true);
        ExecBucket storage dead = inputSide.execTickDead[Ticks._calcTickId(tick, deadVersion)];
        empty_ = (deadTag & ExecMath.SLOT_DRAINED != 0 || (dead.count == 0 && dead.potNorm == 0))
            && inputSide.execTick[Ticks._calcTickId(tick, lentVersion)].count == 0;
    }

    /**
     * @notice Settles an `owed` FILLED-output underlying to the maker on the OUTPUT side, paid in full from the netted
     * fill base. The caller pre-decremented the reserved `fillClaimsOwed` + the slot's pot.
     * @dev Pays from the SENIOR-MOST {Claim._fillPayoutBase}: the base reserves only the un-lent reserve + realized fee
     * ahead of fills, so the taker-payment backing (physically present, never lent) always covers the slice — filled
     * = set aside = 100% claimable, in EVERY state including a lent-escrow write-off deficit (which is borne by the
     * junior escrow, never by the filled maker). The shortfall class is retired: the `require` is a solvency backstop
     * that cannot fire while the fill backing is a physical floor on `balanceOf`; if it ever did it would revert
     * block-and-retry (the reservation debit rolls back with the tx). Split out so its temporaries stay off the
     * caller's stack (legacy codegen).
     * @param side Storage pointer to the OUTPUT token side being paid.
     * @param owed The underlying amount owed to the maker on this side.
     * @param token The token being paid (== `side.tokenAddress`; passed explicitly so the caller controls the side).
     * @return returnedAmount_ The raw amount physically transferred to the exit recipient (always == `owed`).
     */
    function _returnRealOrClaim(TokenStorage storage side, uint256 owed, IERC20 token)
        internal
        returns (uint256 returnedAmount_)
    {
        // the base is read POST the caller's `fillClaimsOwed` debit and is senior-most (only the un-lent reserve +
        // realized fee rank ahead), so `fillPayoutBase >= fillClaimsOwed >=` the slice in ALL states — even a
        // lent-escrow write-off deficit is borne by the junior escrow, never the filled maker. The `require` is a
        // solvency backstop: if it ever fired it reverts block-and-retry (the reservation debit rolls back)
        returnedAmount_ = FixedPointMathLib.min(owed, Claim._fillPayoutBase(side));
        require(returnedAmount_ == owed, IUniPoolPairCore.UniPoolPairInsufficientLiquidity());
        if (returnedAmount_ > 0) {
            token.safeTransfer(_exitRecipient(), returnedAmount_);
        }
    }
}
