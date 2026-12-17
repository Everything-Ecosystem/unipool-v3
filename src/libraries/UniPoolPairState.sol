// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { TickMath } from "./TickMath.sol";
import { BPS, BPS_TO_RAY, PIPS, RAY } from "./UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "./UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairFees as Fees } from "./UniPoolPairFees.sol";
import { UniPoolPairGetters as Getters } from "./UniPoolPairGetters.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "./UniPoolPairLiquidatePreview.sol";
import { UniPoolPairPayments as Payments } from "./UniPoolPairPayments.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairSlot as Slot } from "./UniPoolPairSlot.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweepInverse as SweepInverse } from "./UniPoolPairSweepInverse.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title State Management for `UniPoolPair`
library UniPoolPairState {
    using FixedPointMathLib for uint256;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;
    using SafeCastLib for uint256;

    /// @dev Maximum interest rate with RAY decimals.
    uint256 internal constant MAX_INTEREST_RATE_RAY = FactoryConstants.MAX_INTEREST_RATE_BPS * BPS_TO_RAY;

    /// @dev Domain cap for the interest multiplier: compounding saturates here instead of overflowing
    /// downstream domains from every entry-point preamble (one overflow would brick the pair).
    uint256 internal constant MAX_INTEREST_MULTIPLIER = RAY * RAY;

    /// @notice Resulting state after calling {updateState}.
    /// @param interestMultiplier0 The updated interest multiplier for token0 loans.
    /// @param interestMultiplier1 The updated interest multiplier for token1 loans.
    /// @param yieldAccumulator0 The collateral yield for token0 loans: the token1 side's `supplyIndex`.
    /// @param yieldAccumulator1 The collateral yield for token1 loans: the token0 side's `supplyIndex`.
    struct UpdatedState {
        uint256 interestMultiplier0;
        uint256 interestMultiplier1;
        uint256 yieldAccumulator0;
        uint256 yieldAccumulator1;
    }

    /// @notice Single crediting entrypoint for reserve inflows (swap / mint / seize): the LP basis rises by exactly
    /// the inflow ({UniPoolPairSupplyIndex._foldReserveInflow}).
    /// @param token Storage pointer to the token side receiving the inflow.
    /// @param amount The whole raw units that entered the pricing reserve.
    /// @param addedFraction A sub-unit part of the inflow (RAY, `< RAY`); 0 for a plain inflow.
    function _creditReserveInflow(TokenStorage storage token, uint256 amount, uint256 addedFraction) internal {
        (uint256 shares, uint256 newDust, uint256 newFraction) = SupplyIndex._foldReserveInflow(
            amount, addedFraction, token.reserveDust, token.reserveDustFraction, token.supplyIndex
        );
        uint128 reserveSharesAfter = token.reserveShares + shares.toUint128();
        // SAFETY: the share count is range-checked to uint128 on the line above
        // forge-lint: disable-next-line(unsafe-typecast)
        uint160 totalSupplySharesAfter = token.totalSupplyShares + uint160(shares);
        uint128 reserveDustAfter = newDust.toUint128();
        // every check runs before the writes, so the two writes to each packed slot land back to back and merge
        token.reserveShares = reserveSharesAfter;
        token.reserveDust = reserveDustAfter;
        token.totalSupplyShares = totalSupplySharesAfter;
        // SAFETY: the fold's fraction is `< RAY`, inside uint96
        // forge-lint: disable-next-line(unsafe-typecast)
        token.reserveDustFraction = uint96(newFraction);
    }

    /// @notice Single debiting entrypoint for reserve outflows (swap / burn), {_creditReserveInflow}'s dual: the LP
    /// basis drops by exactly the outflow ({UniPoolPairSupplyIndex._foldReserveOutflow}).
    /// @param token Storage pointer to the token side paying the outflow.
    /// @param amount The underlying that left the pricing reserve (raw token units).
    function _debitReserveOutflow(TokenStorage storage token, uint256 amount) internal {
        uint256 reserveShares = token.reserveShares;
        (uint256 shares, uint256 newDust, uint256 newFraction) = SupplyIndex._foldReserveOutflow(
            amount, reserveShares, token.reserveDust, token.reserveDustFraction, token.supplyIndex
        );
        // SAFETY: the fold clamps `shares <= reserveShares`, and the reserve slice is a subset of
        // `totalSupplyShares` (every reserve-share credit is either mirrored into it or re-labels shares it
        // already counts), so neither subtraction underflows
        uint256 reserveSharesAfter = reserveShares - shares;
        uint256 totalSupplySharesAfter = token.totalSupplyShares - shares;
        // depletion re-bank: a near-total drain can consume EVERY share while the residual-liquidity guard
        // leaves a wei-scale `pricingReserve` remnant (the caller debits pR before this fold) — carry the
        // remnant as dust or the wedge orphans it
        if (reserveSharesAfter == 0) {
            newDust = FixedPointMathLib.max(newDust, token.pricingReserve);
        }
        uint128 reserveDustAfter = newDust.toUint128();
        // every check runs before the writes, so the two writes to each packed slot land back to back and merge
        // SAFETY: both totals only shrink from their uint128- and uint160-born ledgers; the fraction is `< RAY`
        // forge-lint: disable-next-line(unsafe-typecast)
        token.reserveShares = uint128(reserveSharesAfter);
        token.reserveDust = reserveDustAfter;
        // forge-lint: disable-next-line(unsafe-typecast)
        token.totalSupplyShares = uint160(totalSupplySharesAfter);
        // forge-lint: disable-next-line(unsafe-typecast)
        token.reserveDustFraction = uint96(newFraction);
    }

    /// @notice Burns `shares` off the side's total supply shares, saturating at zero.
    /// @param token Storage pointer to the token side.
    /// @param shares The supply shares leaving the pool.
    function _burnSupplyShares(TokenStorage storage token, uint256 shares) internal {
        // SAFETY: the saturated difference never exceeds the uint160-born total
        // forge-lint: disable-next-line(unsafe-typecast)
        token.totalSupplyShares = uint160(uint256(token.totalSupplyShares).zeroFloorSub(shares));
    }

    /// @notice Single cash protocol fee credit: the realized fee reserve rises by exactly `fee`, full pot included.
    /// @param token Storage pointer to the token side the fee is paid in.
    /// @param fee The protocol fee, already in the pair's balance (raw token units).
    function _creditProtocolFee(TokenStorage storage token, uint128 fee) internal {
        uint256 pot = uint256(token.protocolFeesAccumulated) + fee;
        if (pot > type(uint128).max) {
            // a pot saturated by phantom interest ({UniPoolPairSupplyIndex._bookInterestCut}): the fee's cash takes
            // the place of the uncashed cut the pot has no room left for, so the realized reserve still rises by
            // `fee`; the checked subtraction reverts only once that reserve itself would pass uint128
            // SAFETY: `pot - type(uint128).max <= fee`, a uint128
            // forge-lint: disable-next-line(unsafe-typecast)
            token.unrealizedInterestCut -= uint128(pot - type(uint128).max);
            pot = type(uint128).max;
        }
        // SAFETY: `pot` is capped at `type(uint128).max` above
        // forge-lint: disable-next-line(unsafe-typecast)
        token.protocolFeesAccumulated = uint128(pot);
    }

    /// @notice One side's LP mint basis: the reserve's value, shares plus banked dust, rounded UP.
    /// @param token Storage pointer to the token side being priced.
    /// @return basis_ The basis a mint prices its LP against (raw token units).
    function _lpMintBasis(TokenStorage storage token) internal view returns (uint256 basis_) {
        basis_ = SupplyIndex._lpMintBasis(
            token.reserveShares, token.supplyIndex, token.reserveDust, token.reserveDustFraction
        );
    }

    /// @notice Transfers the REALIZED (physically-present) portion of the accumulated protocol fees to the fee
    /// collector and decrements each counter by exactly what was transferred; the cut booked on outstanding unpaid
    /// interest stays accumulated.
    function distributeProtocolFeesExternal() external {
        Payments._distributeProtocolFees(false);
        emitSync();
    }

    /// @notice View twin of {UniPoolPairLimitOrder.fillTick}: predicts the exact `(amountOut, amountInUsed)` of a
    /// same-state fill (self-fetching entry point — the views satellite delegates here).
    /// @param isToken0Out Whether token0 is the filler's OUT token.
    /// @param tick The exec tick to fill.
    /// @param amountIn The maximum GROSS IN-token amount offered.
    /// @return amountOut_ The predicted OUT-token delivery.
    /// @return amountInUsed_ The predicted gross IN-token charge (`<= amountIn`).
    function quoteFillTick(bool isToken0Out, int24 tick, uint128 amountIn)
        public
        view
        returns (uint128 amountOut_, uint128 amountInUsed_)
    {
        // {UniPoolPairSwap.quoteAmountOut}'s quote contract: exact when the execution preambles commit nothing (same
        // block; a walk the plan or the gate refuses only parks, and its verdict is projected); the post-fill spread
        // guard is modeled too ({_requireFillCommitGates}), the commit's virtual-price non-decrease check is not (only
        // a dust fill fails it, its fee of about 1 wei inside the rounding noise of the re-solved `D`)
        require(amountIn > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();

        (uint24 totalSwapFeePips, Fees.FillFeeSnapshot memory feeSnapshot) =
            Fees.fillFeeSnapshot(s, isToken0Out, amountIn);
        uint256 net = uint256(amountIn) * (PIPS - totalSwapFeePips) / PIPS;
        (uint256 takerOut, uint256 netUsed, uint256 makerFeeReserved) = _quoteFillLeg(s, isToken0Out, tick, net);

        amountOut_ = takerOut.toUint128();
        require(amountOut_ > 0, IUniPoolPairCore.UniPoolPairInsufficientOutput());

        amountInUsed_ = netUsed == net
            ? amountIn
            : Fees.fillChargedGross(feeSnapshot, isToken0Out, netUsed, totalSwapFeePips, amountIn);

        _requireFillCommitGates(
            s,
            isToken0Out,
            uint256(amountInUsed_) - netUsed - makerFeeReserved - uint256(amountInUsed_) * s.protocolSwapFeePips / PIPS
        );
    }

    /// @notice {fillTick}'s three commit gates replicated for the quote, in their own frame (stack budget, legacy
    /// codegen).
    /// @dev Mirrors {UniPoolPairLimitOrder._applyFillFee}: the retained LP fee is the fill's only curve move, and it
    /// is withheld on an already-unpriceable curve. The folded domain is asserted FIRST, as the commit does — a
    /// state failing any of them must quote the same typed error the execution raises.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the taker OUT token.
    /// @param lpFeeToReserve The retained LP fee the commit would credit to the IN-side reserve.
    function _requireFillCommitGates(IUniPoolPairCore.Storage storage s, bool isToken0Out, uint256 lpFeeToReserve)
        private
        view
    {
        bool preOk = lpFeeToReserve != 0 && Fees.committedPriceable();
        Utils._requireFoldWithinDomainAfter(s, isToken0Out, preOk ? lpFeeToReserve : 0, 0);
        require(
            !preOk || Fees.residualCommitPriceable(isToken0Out, lpFeeToReserve, 0),
            IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable()
        );
        // {UniPoolPairLimitOrder._applyFillFee} runs the spread guard on the committed spot
        // ({UniPoolPairRepeg.tweakPriceGuarded}): the retained fee is the fill's only curve move, and it is withheld on
        // an already-unpriceable curve
        require(
            PriceEma.spreadWithinTolerance(s, isToken0Out, preOk ? lpFeeToReserve : 0, 0),
            IUniPoolPairCore.UniPoolPairExcessiveSpread()
        );
    }

    /// @notice {quoteFillTick}'s fill leg on the verdict the fill's own preamble records (stack budget, legacy
    /// codegen).
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the filler's OUT token.
    /// @param tick The exec tick to fill.
    /// @param net The filler's NET IN-token budget.
    /// @return takerOut_ The predicted OUT-token amount.
    /// @return netUsed_ The predicted NET IN-token consumption.
    /// @return makerFeeReserved_ The LP-fee share redirected to the filled makers.
    function _quoteFillLeg(IUniPoolPairCore.Storage storage s, bool isToken0Out, int24 tick, uint256 net)
        private
        view
        returns (uint256 takerOut_, uint256 netUsed_, uint256 makerFeeReserved_)
    {
        // the fill's preamble records its own walk's verdict before the sweep reads the receivable, and a view in a
        // fresh call reads none recorded: price the walk the fill runs, on top of any verdict already recorded
        LiquidationResult memory preamble = LiquidatePreview.previewPreamble();
        (takerOut_, netUsed_, makerFeeReserved_) = SweepInverse.quoteFillAtTick(
            s, isToken0Out, tick, net, isToken0Out ? preamble.parked0 : preamble.parked1
        );
    }

    /// @notice Emits one sub-bucket fill's {IUniPoolPairCore.OrderFilled}, the slot read after the fill's writes.
    /// @param bucketTickId The filled sub-bucket's PK (pre-bump).
    /// @param isToken0Out Whether the maker INPUT side is token0 (== the taker OUT side).
    /// @param isLent Which sub-bucket filled.
    /// @param o The fill's per-leg working data.
    /// @param bucket Storage pointer to the filled sub-bucket (the pre-bump slot).
    /// @param factorAfter The slot's factor after the fill (0 when consumed whole).
    /// @param massClosed Whether the fill closed the slot (its version bumped).
    /// @param fresh Whether the slot's tag carried {UniPoolPairExecMath.SLOT_FRESH}: its pot and accumulator are zero.
    function _emitOrderFilled(
        TickId bucketTickId,
        bool isToken0Out,
        bool isLent,
        OrderFill memory o,
        ExecBucket storage bucket,
        uint256 factorAfter,
        bool massClosed,
        bool fresh
    ) internal {
        OrderFilledData memory d;
        d.inputIsToken0 = isToken0Out;
        d.isLent = isLent;
        d.filledInput = o.filledInput;
        d.makerOutput = o.makerOutput;
        d.makerFee = o.makerFee;
        d.remainingFactorAfter = factorAfter;
        d.massClosed = massClosed;
        if (!fresh || massClosed) {
            (d.outputOwedAfter, d.filledYieldValueAfter, d.yieldFillAccAfter) = Slot._words(bucket, isLent);
        } else if (factorAfter != 0) {
            d.filledYieldValueAfter = Slot._custody(bucket);
        }
        // a drained slot's custody word is stale ({UniPoolPairSlot._drain}): its fill released the whole custody
        if (factorAfter == 0 && !massClosed) d.filledYieldValueAfter = 0;
        // a lent slot consumed whole burns its whole `restingShares` ledger ({UniPoolPairSweep._computeLegConsumption})
        d.restingSharesAfter = isLent && factorAfter != 0 ? bucket.restingShares : 0;
        emit IUniPoolPairCore.OrderFilled(bucketTickId, d);
    }

    /// @notice Emits what a swap's or fillTick's fills leave: one `FILL` booking and the order ledgers.
    /// @param s The pair's main storage.
    /// @param inputSide The maker INPUT side.
    /// @param isToken0Out Whether the maker INPUT side is token0.
    /// @param frontBooked The sum of the fills' ledger increases on `inputSide.frontedYield`.
    function _emitFillLedgers(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage inputSide,
        bool isToken0Out,
        uint256 frontBooked
    ) internal {
        if (frontBooked != 0) {
            emit IUniPoolPairCore.YieldFronted(
                isToken0Out,
                FrontReason.FILL,
                // SAFETY: the bookings sum to the ledger's rise over the call, inside the int128 span
                // forge-lint: disable-next-line(unsafe-typecast)
                uint128(frontBooked),
                inputSide.frontedYield
            );
        }
        emit IUniPoolPairCore.FillLedgersUpdated(
            isToken0Out,
            inputSide.orderBalance,
            inputSide.lentOrderTotal,
            (isToken0Out ? s.token1 : s.token0).fillClaimsOwed
        );
    }

    /// @notice Emits the {IUniPoolPairCore.ExecBucketUpdated} snapshot of one exec sub-bucket, after a mutation that
    /// rewrites most of it (a resting-leg cancel, a liquidity cell's booking or redemption); a fill carries its own
    /// post-fill fields on {IUniPoolPairCore.OrderFilled}.
    /// @param bucketTickId The mutated sub-bucket's PK (packed tick + version).
    /// @param inputIsToken0 Whether the sub-bucket's maker input side is token0.
    /// @param isLent Which sub-bucket (lent / non-lent).
    /// @param bucket Storage pointer to the mutated sub-bucket.
    function emitExecBucket(TickId bucketTickId, bool inputIsToken0, bool isLent, ExecBucket storage bucket) public {
        ExecBucketData memory d;
        d.inputIsToken0 = inputIsToken0;
        d.isLent = isLent;
        d.remainingFactor = bucket.remainingFactor;
        d.count = bucket.count;
        Slot._bucketData(bucket, isLent, d);
        // a sub-bucket holds ONE leg: the other leg's fields are zero by construction, so they are not read
        if (isLent) {
            d.restingShares = bucket.restingShares;
            d.orderYieldPrincipalNorm = bucket.orderYieldPrincipalNorm;
        } else {
            d.potNorm = bucket.potNorm;
        }
        emit IUniPoolPairCore.ExecBucketUpdated(bucketTickId, d);
    }

    /// @notice Group-sync dirty bits (see the {IUniPoolPairCore.ReserveSync} doctrine): OR-ed into the transient
    /// bitmap by every mutation site via {_tagSync}/{_tagDebtSync}/{_tagSharesSync}; {emitSync} drains the bitmap and
    /// emits only the dirty group snapshots (dirty means tagged: a superset of the groups that changed).
    uint256 internal constant SYNC_RESERVE = 1;
    uint256 internal constant SYNC_ORACLE = 2;
    uint256 internal constant SYNC_ACCRUAL = 4;
    uint256 internal constant SYNC_FEE = 8;
    uint256 internal constant SYNC_DEBT0 = 16;
    uint256 internal constant SYNC_DEBT1 = 32;
    uint256 internal constant SYNC_SHARES0 = 64;
    uint256 internal constant SYNC_SHARES1 = 128;

    /// @dev keccak256("unipool-v3.transient.sync-dirty-bitmap") — the transient slot holding the dirty bitmap.
    /// Transient (EIP-1153): zero at tx start, reverted with the frame, shared across a router's inner calls until
    /// the next {emitSync} drains it.
    bytes32 private constant SYNC_DIRTY_TSLOT = 0xb07c261ad3cece6ad551087444c5b9ce9fe2bb9c14a5bc966ed76c748d485302;

    /// @dev keccak256("unipool-v3.transient.accrual-band-spot") — the transient slot holding the spot the preamble's
    /// band advance decayed toward, read back by {_emitAccrualSync} for {IUniPoolPairCore.AccrualSync}; drained with
    /// the bitmap.
    bytes32 private constant ACCRUAL_SPOT_TSLOT = 0xc169ef31a6e3182936a42a07f23d4f298d28988bb6ec147b0e20f77b28065e42;

    /// @notice OR `bits` into the transient dirty bitmap (the `SYNC_*` constants).
    /// @param bits The `SYNC_*` group bits to OR into the transient dirty bitmap.
    function _tagSync(uint256 bits) internal {
        // or-accumulate into the transient bitmap; drained by {emitSync}
        assembly ("memory-safe") {
            tstore(SYNC_DIRTY_TSLOT, or(tload(SYNC_DIRTY_TSLOT), bits))
        }
    }

    /// @notice Tag one side's {IUniPoolPairCore.DebtSync} group dirty.
    /// @param isToken0 The side whose {IUniPoolPairCore.DebtSync} group is dirty.
    function _tagDebtSync(bool isToken0) internal {
        _tagSync(isToken0 ? SYNC_DEBT0 : SYNC_DEBT1);
    }

    /// @notice Tag one side's {IUniPoolPairCore.SharesSync} group dirty.
    /// @param isToken0 The side whose {IUniPoolPairCore.SharesSync} group is dirty.
    function _tagSharesSync(bool isToken0) internal {
        _tagSync(isToken0 ? SYNC_SHARES0 : SYNC_SHARES1);
    }

    /// @notice Tag the {IUniPoolPairCore.SharesSync} group of the side `token` points at, by storage-slot identity
    /// (for frames too tight to thread the side flag).
    /// @param token Storage pointer to the side whose shares group is dirty.
    function _tagSharesSyncFor(TokenStorage storage token) internal {
        TokenStorage storage token0 = Utils._getMainStorage().token0;
        bool isToken0;
        // compare the two storage pointers' base slots — no field ever needs to be read
        assembly ("memory-safe") {
            isToken0 := eq(token.slot, token0.slot)
        }
        _tagSharesSync(isToken0);
    }

    /// @notice Emits the dirty group heartbeats (the {IUniPoolPairCore.ReserveSync} family) from live storage and
    /// clears the bitmap — the LAST events of every state-changing entrypoint (indexers apply domain events first,
    /// then the group snapshots). An op that dirtied nothing emits nothing.
    function emitSync() public {
        uint256 bits;
        // drain the transient bitmap: read-then-clear, so a router's next inner call re-tags only what IT touches
        assembly ("memory-safe") {
            bits := tload(SYNC_DIRTY_TSLOT)
            tstore(SYNC_DIRTY_TSLOT, 0)
        }
        if (bits == 0) return;
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (bits & SYNC_RESERVE != 0) {
            emit IUniPoolPairCore.ReserveSync(s.token0.pricingReserve, s.token1.pricingReserve, s.invariantD);
        }
        if (bits & SYNC_ORACLE != 0) {
            _emitOracleSync(s);
        }
        if (bits & SYNC_ACCRUAL != 0) {
            _emitAccrualSync(s);
        }
        if (bits & SYNC_FEE != 0) {
            emit IUniPoolPairCore.FeeSync(
                s.token0.protocolFeesAccumulated,
                s.token0.unrealizedInterestCut,
                s.token1.protocolFeesAccumulated,
                s.token1.unrealizedInterestCut
            );
        }
        if (bits & SYNC_DEBT0 != 0) {
            emit IUniPoolPairCore.DebtSync(true, s.token0.totalBorrowed, s.token0.scaledBorrow);
        }
        if (bits & SYNC_DEBT1 != 0) {
            emit IUniPoolPairCore.DebtSync(false, s.token1.totalBorrowed, s.token1.scaledBorrow);
        }
        if (bits & SYNC_SHARES0 != 0) {
            emit IUniPoolPairCore.SharesSync(
                true, s.token0.reserveShares, s.token0.totalSupplyShares, s.token0.reserveDust
            );
        }
        if (bits & SYNC_SHARES1 != 0) {
            emit IUniPoolPairCore.SharesSync(
                false, s.token1.reserveShares, s.token1.totalSupplyShares, s.token1.reserveDust
            );
        }
    }

    /// @notice The {IUniPoolPairCore.OracleSync} emit in its own frame (keeps {emitSync} off stack-too-deep).
    /// @param s The pair's main storage.
    function _emitOracleSync(IUniPoolPairCore.Storage storage s) private {
        // served from the transaction's spot cache: the repeg commit or checkpoint refresh that tagged this group
        // solved the committed state last
        (bool priced, uint256 bandSpot) = PriceEma._trySpotWad(s, false);
        emit IUniPoolPairCore.OracleSync(
            s.priceScale, s.lastPrices, s.priceOracle, s.virtualPrice, s.xcpProfit, priced ? bandSpot : 0
        );
    }

    /// @notice The {IUniPoolPairCore.AccrualSync} emit in its own frame, with the spot the advance decayed toward.
    /// @param s The pair's main storage.
    function _emitAccrualSync(IUniPoolPairCore.Storage storage s) private {
        uint256 bandSpot;
        // read-then-clear, as the bitmap: a router's next inner call publishes only a spot its own preamble decayed
        // toward
        assembly ("memory-safe") {
            bandSpot := tload(ACCRUAL_SPOT_TSLOT)
            tstore(ACCRUAL_SPOT_TSLOT, 0)
        }
        emit IUniPoolPairCore.AccrualSync(
            s.token0.interestMultiplier,
            s.token1.interestMultiplier,
            s.token0.supplyIndex,
            s.token1.supplyIndex,
            s.priceBuy,
            s.priceSell,
            bandSpot
        );
    }

    /// @notice External wrapper of {updateState}: recalculates interest multipliers and advances the lending price
    /// band.
    /// @return state_ The updated state (interest multipliers).
    function updateStateExternal() external returns (UpdatedState memory state_) {
        state_ = updateState();
        emitSync();
    }

    /// @notice Recalculates the interest multipliers and advances the lending price band before each user action.
    /// @return state_ The updated state (interest multipliers).
    function updateState() public returns (UpdatedState memory state_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 elapsed = block.timestamp - s.lastUpdateTimestamp;
        // same-block fast path: at `elapsed == 0` the pipeline below is an exact no-op UNLESS a multiplier RESET is
        // pending (`totalBorrowed == 0` previews to RAY regardless of elapsed, and {_accrueSupplyIndex}'s reset
        // branch must store it and zero the cut fraction) — guard exactly that and assemble the state from storage
        if (elapsed == 0) {
            uint256 m0 = s.token0.interestMultiplier;
            uint256 m1 = s.token1.interestMultiplier;
            if ((m0 == RAY || s.token0.totalBorrowed != 0) && (m1 == RAY || s.token1.totalBorrowed != 0)) {
                state_.interestMultiplier0 = m0;
                state_.interestMultiplier1 = m1;
                state_.yieldAccumulator0 = s.token1.supplyIndex;
                state_.yieldAccumulator1 = s.token0.supplyIndex;
                return state_;
            }
        }
        // capture `M_old` BEFORE {_accrueSupplyIndex} overwrites it: the supply-index accrual sizes the
        // interest step as `scaledBorrow · (M_new − M_old) / RAY`. Each step is simple interest over its own window
        // and steps COMPOUND (this update's `mNew` is the next update's `mOld`), so `M` depends on accrual cadence:
        // `N` cuts of a window give Π(1 + r·Δt_i) ≥ 1 + r·ΣΔt_i, converging to e^(r·T) from below. The split
        // is cadence-free: credit and cut are sized off the realized ΔM, so credited + cut ≤ owed on any path.
        uint256 mOld0 = s.token0.interestMultiplier;
        uint256 mOld1 = s.token1.interestMultiplier;
        state_.interestMultiplier0 = Getters._previewInterestMultiplierElapsed(true, elapsed);
        state_.interestMultiplier1 = Getters._previewInterestMultiplierElapsed(false, elapsed);
        // single point where borrower interest enters the supply index `L`: accrue both sides, then expose each
        // collateral side's `supplyIndex` as the loan's yield accumulator (token0 loans use token1's `L`, and vice
        // versa) — the rate the loan's collateral SHARES convert at ({UniPoolPairLend}, {UniPoolPairRepay}), NOT a
        // tick-price term: D3 pins the tick price to `A = e^(tick·lnBase) · RAY/M` ({UniPoolPairTicks}); genesis
        // `L = RAY`.
        _accrueSupplyIndex(s.token0, true, mOld0, state_.interestMultiplier0);
        _accrueSupplyIndex(s.token1, false, mOld1, state_.interestMultiplier1);
        state_.yieldAccumulator0 = s.token1.supplyIndex;
        state_.yieldAccumulator1 = s.token0.supplyIndex;

        // reserves are unchanged above, so the band decay reads the pre-op spot — the price that prevailed since the
        // last update; skipped at elapsed == 0 and before the first mint (see {UniPoolPairPriceEma._advanceBand})
        (,, uint256 bandSpot) = PriceEma._advanceBand(s, elapsed);
        // the op below moves the reserves before {emitSync} runs: the pre-op spot survives for the heartbeat only here;
        // a skipped advance stores nothing: a batch entry's same-call re-run keeps the spot its first preamble stored
        assembly ("memory-safe") {
            if bandSpot { tstore(ACCRUAL_SPOT_TSLOT, bandSpot) }
        }

        _tagSync(SYNC_ACCRUAL);
        s.lastUpdateTimestamp = block.timestamp.toUint64();
    }

    /// @notice Whether a same-block re-run of the entry preamble would change nothing.
    /// @param s The pair's main storage.
    /// @return settled_ True when the transaction's last preamble left no work behind.
    function _preambleSettled(IUniPoolPairCore.Storage storage s) internal view returns (bool settled_) {
        // {updateState}'s same-block guard, verbatim: a debt-free side whose multiplier is not RAY still owes its reset
        settled_ = !Utils._parked(true) && !Utils._parked(false)
            && (s.token0.interestMultiplier == RAY || s.token0.totalBorrowed != 0)
            && (s.token1.interestMultiplier == RAY || s.token1.totalBorrowed != 0);
    }

    /// @notice The state {updateState} last returned, read back from the storage it writes every field of.
    /// @param s The pair's main storage.
    /// @return state_ The stored interest multipliers and yield accumulators.
    function _storedState(IUniPoolPairCore.Storage storage s) internal view returns (UpdatedState memory state_) {
        state_.interestMultiplier0 = s.token0.interestMultiplier;
        state_.interestMultiplier1 = s.token1.interestMultiplier;
        state_.yieldAccumulator0 = s.token1.supplyIndex;
        state_.yieldAccumulator1 = s.token0.supplyIndex;
    }

    /// @notice Preview the result of calling {updateState}.
    /// @return state_ The previewed state resulting from calling {updateState}.
    function _previewUpdateState() internal view returns (UpdatedState memory state_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 elapsed = block.timestamp - s.lastUpdateTimestamp;
        state_.interestMultiplier0 = Getters._previewInterestMultiplierElapsed(true, elapsed);
        state_.interestMultiplier1 = Getters._previewInterestMultiplierElapsed(false, elapsed);
        state_.yieldAccumulator0 = _previewSupplyIndex(s.token1, state_.interestMultiplier1);
        state_.yieldAccumulator1 = _previewSupplyIndex(s.token0, state_.interestMultiplier0);
    }

    /// @notice One side's supply index as {_accrueSupplyIndex} would leave it at `mNew`.
    /// @param token Storage pointer to the token side.
    /// @param mNew The side's borrow multiplier previewed to `block.timestamp`.
    /// @return index_ The side's projected supply index.
    function _previewSupplyIndex(TokenStorage storage token, uint256 mNew) internal view returns (uint256 index_) {
        index_ = token.supplyIndex;
        uint256 mOld = token.interestMultiplier;
        // {_previewSupplyAccrual}'s index leg without the pot: the accrual leaves `L` as stored at `deltaM == 0`,
        // and so does the reset at `mNew < mOld`
        if (mNew <= mOld) return index_;
        (uint256 uncappedL,,) = SupplyIndex._accrueSupplyIndex(
            index_,
            mOld,
            mNew,
            token.scaledBorrow,
            token.totalSupplyShares,
            token.protocolInterestFeePips,
            token.interestCutFraction
        );
        (index_,,) = _capLentAccrual(token, index_, uncappedL);
    }

    /// @notice What {_accrueSupplyIndex} would write at `mNew`: the supply index, the tracked, uncashed protocol
    /// cut and its carried fraction, and the credit the reserve takes past the lend budget. They must be projected
    /// TOGETHER — the same accrual step moves them all, and a fresh `L` against a stale cut moves
    /// {UniPoolPairClaim.frontableCeiling}'s receivable arm the WRONG way.
    /// @param token Storage pointer to the token side.
    /// @param mNew The side's borrow multiplier previewed to `block.timestamp`.
    /// @return index_ The side's projected supply index.
    /// @return unrealizedCut_ The side's projected booked-but-uncashed protocol interest cut.
    /// @return cutFraction_ The side's projected carried protocol cut remainder.
    /// @return reserveCredit_ The whole raw units the step credits to the reserve's value ({_capLentAccrual}).
    /// @return reserveCreditFraction_ The sub-unit part of that credit (RAY, `< RAY`).
    function _previewSupplyAccrual(TokenStorage storage token, uint256 mNew)
        internal
        view
        returns (
            uint256 index_,
            uint256 unrealizedCut_,
            uint256 cutFraction_,
            uint256 reserveCredit_,
            uint256 reserveCreditFraction_
        )
    {
        uint256 uncappedL;
        (uncappedL, unrealizedCut_, cutFraction_) = _previewUncappedAccrual(token, mNew);
        (index_, reserveCredit_, reserveCreditFraction_) = _capLentAccrual(token, token.supplyIndex, uncappedL);
    }

    /// @notice One side's projected supply index, resolved from the pair's storage.
    /// @param isToken0 Whether to read the token0 side.
    /// @return index_ The side's projected supply index.
    function _previewSupplyIndexOf(bool isToken0) internal view returns (uint256 index_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 elapsed = block.timestamp - s.lastUpdateTimestamp;
        index_ = _previewSupplyIndex(
            isToken0 ? s.token0 : s.token1, Getters._previewInterestMultiplierElapsed(isToken0, elapsed)
        );
    }

    /// @notice Utilization interest rate in RAY, capped at {MAX_INTEREST_RATE_RAY}; usage > 100% is supported.
    /// @param grossBorrowed The utilization numerator: `totalBorrowed + max(frontedYield, 0)` — the outstanding
    /// front consumes the borrow, burn and lent-exit gates 1:1, so it is priced like debt (the prepaid credit is
    /// not); may exceed `maxBorrowable`.
    /// @param maxBorrowable The side's total borrow capacity ({UniPoolPairAvailability._calcSideCap}: reserve cap +
    /// lendable escrow).
    /// @param params The interest model parameters.
    /// @return rate_ The interest rate in RAY (1e27).
    function _calcInterestRate(uint256 grossBorrowed, uint256 maxBorrowable, InterestParams memory params)
        internal
        pure
        returns (uint256 rate_)
    {
        if (maxBorrowable == 0) {
            // the theoretical rate is infinite: cap
            return MAX_INTEREST_RATE_RAY;
        }
        rate_ = params.interestRateBaseBps * BPS_TO_RAY;
        uint256 variableRateAtOptimum = params.interestRateOptimalBps * BPS_TO_RAY;
        // the exact kink test `usage > optimal`, usage = grossBorrowed·BPS/maxBorrowable expanded (never floored)
        if (BPS * grossBorrowed > maxBorrowable * params.optimalPointBps) {
            uint256 variableRateAdd = params.interestRateAddBps * BPS_TO_RAY;
            rate_ += variableRateAtOptimum;
            // add = variableRateAdd·(usageBps − optimalBps)/(BPS − optimalBps), usageBps expanded; the branch
            // condition is the subtraction's own precondition, so no underflow above 100% usage. round UP: the rate
            // rounds against the borrower
            rate_ += variableRateAdd.mulDivUp(
                BPS * grossBorrowed - maxBorrowable * params.optimalPointBps,
                maxBorrowable * (BPS - params.optimalPointBps)
            );
        } else {
            // add = variableRateAtOptimum·usageBps/optimalBps, usageBps = grossBorrowed·BPS/maxBorrowable expanded;
            // round UP: the rate rounds against the borrower
            rate_ += grossBorrowed.mulDivUp(variableRateAtOptimum * BPS, params.optimalPointBps * maxBorrowable);
        }
        // cap: an unbounded rate would shift the tick scale too far or cause mass liquidation
        rate_ = rate_.min(MAX_INTEREST_RATE_RAY);
    }

    /// @notice Compounds a side's interest multiplier over `elapsed`; resets to RAY when `totalBorrowed == 0`.
    /// @param elapsed The number of elapsed seconds since the multiplier was `interestMultiplier`.
    /// @param totalBorrowed The sum of all borrowed assets (the live-debt gate: no debt resets the multiplier).
    /// @param grossBorrowed The utilization numerator `totalBorrowed + max(frontedYield, 0)`
    /// ({_calcInterestRate}).
    /// @param maxBorrowable The side's total borrow capacity ({UniPoolPairAvailability._sideCap} rounded DOWN), the
    /// utilization denominator.
    /// @param params The interest rate parameters.
    /// @param interestMultiplier The old value of the interest multiplier.
    /// @return multiplier_ The updated interest multiplier.
    function _calcInterestMultiplier(
        uint256 elapsed,
        uint128 totalBorrowed,
        uint256 grossBorrowed,
        uint256 maxBorrowable,
        InterestParams memory params,
        uint256 interestMultiplier
    ) internal pure returns (uint256 multiplier_) {
        if (totalBorrowed == 0) {
            return RAY;
        } else if (elapsed == 0) {
            return interestMultiplier;
        } else if (interestMultiplier >= MAX_INTEREST_MULTIPLIER) {
            // saturate at the domain cap: unbounded compounding overflows the product below; the early
            // return also keeps it provably overflow-free (`M < RAY·RAY` times a rate factor bounded by real time)
            return MAX_INTEREST_MULTIPLIER;
        }
        // round UP: the period's rate accrues against the borrower
        uint256 scaledInterestRate = _calcInterestRate(grossBorrowed, maxBorrowable, params).mulDivUp(elapsed, 365 days);
        // round UP: the borrow multiplier scales debt owed TO the pool, so it accrues AGAINST the borrower (favour the
        // pool). Mirror direction to the supplier L-credit, which rounds DOWN (against the supplier — also favour the
        // pool; see {UniPoolPairSupplyIndex._accrueSupplyIndex}). `.min` still caps at MAX_INTEREST_MULTIPLIER.
        multiplier_ = interestMultiplier.fullMulDivUp(RAY + scaledInterestRate, RAY).min(MAX_INTEREST_MULTIPLIER);
    }

    /// @notice Emits {IUniPoolPairCore.TickDataUpdated} from one read of the loan tick the caller just wrote (shared
    /// by the borrow / repay / lend / unlend sites).
    /// @param tickData Storage pointer to the mutated loan tick.
    /// @param tickId The mutated tick's PK (packed tick + version).
    /// @param isToken0 Whether the tick is on the token0 loan grid.
    function _emitTickDataUpdated(TickData storage tickData, TickId tickId, bool isToken0) internal {
        TickData memory td = tickData;
        emit IUniPoolPairCore.TickDataUpdated(
            tickId, isToken0, td.loans, td.amount, td.collateral, td.lentCollateral, td.collateralShares, td.scaledDebt
        );
    }

    /// @notice Lowest populated tick at or above `searchStart`; `type(int24).max` when none.
    /// @param bitmap The bitmap to search.
    /// @param searchStart A tick number to start searching from (upwards).
    /// @param grid The pair's tick grid, whose `maxTick` bounds the search.
    /// @return tick_ The lowest populated tick at or above `searchStart`.
    function _findLowestTick(UniPoolBitmap.Bitmap storage bitmap, int24 searchStart, TickGrid grid)
        internal
        view
        returns (int24 tick_)
    {
        uint256 floorIndex = Utils._calcBitmapIndex(TickMath._maxTick(grid));
        uint256 index = bitmap.findLastSet(Utils._calcBitmapIndex(searchStart), floorIndex);
        if (index == UniPoolBitmap.NOT_FOUND) {
            tick_ = type(int24).max;
        } else {
            tick_ = Utils._calcTickFromIndex(index);
        }
    }

    /// @param token The borrowed side.
    /// @return hasLoans_ Whether the side holds an open loan.
    function _hasLoans(TokenStorage storage token) internal view returns (bool hasLoans_) {
        // `lowestTick == int24.max` exactly while the loan bitmap is empty (`initialize` seeds the sentinel, every
        // writer keeps the two in lockstep); it shares `pricingReserve`'s slot, so the test is a warm read
        hasLoans_ = token.lowestTick != type(int24).max;
    }

    /**
     * @notice Accrues one O(1) step of borrower interest into a token side's supply index and the protocol fee slice.
     * @dev This is the SINGLE point where interest enters `supplyIndex`. The slice of interest going to suppliers
     * raises `L` (crediting the OWNED shares — reserve liquidity, order yield legs, admitted-lent collateral and
     * single-asset supply; non-lent collateral is raw custody OUTSIDE the share pool — only the opted-in lent
     * fraction earns yield — and fill claims are fixed reservations outside it); the protocol slice is taken off the
     * top into `protocolFeesAccumulated`. See {UniPoolPairSupplyIndex._accrueSupplyIndex}.
     *
     * Reset guard: the borrow multiplier resets to RAY when `totalBorrowed == 0` (see {_calcInterestMultiplier}), so
     * `mNew < mOld` is possible across a full unwind. At that point there are genuinely no outstanding loans, so the
     * scaled debt must be zero — we force it here (a backstop, see RESIDUAL WRITE-OFF below) and skip accrual,
     * which both honours the lib's `mNew ≥ mOld` precondition (its `mNew − mOld` reverts on a decrease) and keeps
     * the `scaledBorrow == 0 ⟺ totalBorrowed == 0` invariant the accrual relies on.
     *
     * No-move guard: at `mNew == mOld` the step is a no-op — the lib returns `L`, no cut and the carried fraction at
     * `deltaM == 0` — so it returns before reading the side's ledger. That is every accrual on a debt-free side (`M`
     * pinned at RAY) or on a side saturated at `MAX_INTEREST_MULTIPLIER`; the reset branch above runs first, so a
     * pending reset is never skipped.
     *
     * RESIDUAL WRITE-OFF (keeps the fill-payout backing identity exact — a filled order's output stays physically
     * backed), a backstop: borrow, repay and liquidation move `scaledBorrow` by exact stored loan and tick slices, so
     * it reaches zero with `totalBorrowed`; a liquidation that empties the side writes the tracked cut off itself, and
     * the last repay cashes all of it while it stays within the unpaid interest
     * ({UniPoolPairSupplyIndex._cashedInterestCut}). A cut still tracked here was booked into
     * `protocolFeesAccumulated` at accrual on interest whose cash never arrives, so the wipe MUST write the
     * tracked unrealized cut off `protocolFeesAccumulated` in the same step, or the very next
     * {UniPoolPairClaim._realizedFeeReserve} read reports it as realized and
     * {UniPoolPairPayments._distributeProtocolFees} can physically pull it out of the balance backing the fill-claim
     * identity (`balanceOf ≥ (pricingReserve − totalBorrowed − max(frontedYield, 0)) + realizedFeeReserve +
     * collateral + orderBalance + fillClaimsOwed`). The write-off is the tracked cut itself — no re-pricing of the
     * dust at any multiplier — so `realizedFeeReserve`, and with it the identity margin, is bit-invariant across
     * the reset and never leaves phantom behind.
     * @param token Storage pointer to the token side being accrued.
     * @param isToken0 Whether `token` is the token0 side (for the {IUniPoolPairCore.DebtSync} tag on the reset wipe).
     * @param mOld The side's stored borrow multiplier, captured before this update overwrites it.
     * @param mNew The side's borrow multiplier projected to `block.timestamp`, written here.
     */
    function _accrueSupplyIndex(TokenStorage storage token, bool isToken0, uint256 mOld, uint256 mNew) private {
        if (mNew < mOld) {
            // multiplier reset (`totalBorrowed == 0`): no live debt — honours the lib's `mNew >= mOld` precondition.
            // any residual `scaledBorrow` is scaled-debt dust whose booked cut never cashes: write the tracked
            // unrealized cut off the protocol fee pot (exactly what was booked and never cashed — no re-pricing of
            // the dust) so {UniPoolPairClaim._realizedFeeReserve} is bit-invariant across the reset; the carried
            // fraction has no unpaid interest left to book against and stays in the pair
            // SAFETY: a reset multiplier is `RAY < 2^184`
            // forge-lint: disable-next-line(unsafe-typecast)
            token.interestMultiplier = uint184(mNew);
            token.interestCutFraction = 0;
            if (token.scaledBorrow != 0 || token.unrealizedInterestCut != 0) {
                token.protocolFeesAccumulated = uint128(
                    SupplyIndex._realizedFeeReserve(token.protocolFeesAccumulated, token.unrealizedInterestCut)
                );
                token.unrealizedInterestCut = 0;
                token.scaledBorrow = 0;
                _tagSync(SYNC_FEE);
                _tagDebtSync(isToken0);
            }
            return;
        }
        // no-move guard: at `deltaM == 0` every write below would store the value already there
        if (mNew == mOld) return;
        // credits the OWNED shares only (non-lent collateral is raw custody outside the share pool;
        // claims are fixed IOUs); see {UniPoolPairSupplyIndex._accrueSupplyIndex}
        (uint256 uncappedL, uint256 protocolCut, uint256 cutFraction) = SupplyIndex._accrueSupplyIndex(
            token.supplyIndex,
            mOld,
            mNew,
            token.scaledBorrow,
            token.totalSupplyShares,
            token.protocolInterestFeePips,
            token.interestCutFraction
        );
        _writeCappedSupplyIndex(token, isToken0, uncappedL);
        // SAFETY: `mNew` is capped at `MAX_INTEREST_MULTIPLIER = RAY·RAY < 2^184`, `cutFraction < CUT_FRACTION_SCALE <
        // 2^72`; the two share one slot, written together
        // forge-lint: disable-next-line(unsafe-typecast)
        token.interestMultiplier = uint184(mNew);
        // forge-lint: disable-next-line(unsafe-typecast)
        token.interestCutFraction = uint72(cutFraction);
        if (protocolCut != 0) {
            // interest fee is taken continuously here, NOT again at repay; the cut is booked before its cash arrives,
            // so it is tracked as unrealized until a repay cashes it or a write-off drops it
            (uint256 pot, uint256 cut) =
                SupplyIndex._bookInterestCut(token.protocolFeesAccumulated, token.unrealizedInterestCut, protocolCut);
            // SAFETY: `cut <= pot <= type(uint128).max` ({UniPoolPairSupplyIndex._bookInterestCut})
            // forge-lint: disable-next-line(unsafe-typecast)
            token.protocolFeesAccumulated = uint128(pot);
            // forge-lint: disable-next-line(unsafe-typecast)
            token.unrealizedInterestCut = uint128(cut);
            _tagSync(SYNC_FEE);
        }
    }

    /// @notice Writes the index one accrual step leaves once the lent shares' part of it is capped at the lend
    /// budget, and credits the reserve what the cap takes from them ({_capLentAccrual}).
    /// @param token Storage pointer to the token side being accrued.
    /// @param isToken0 Whether `token` is the token0 side (for the {IUniPoolPairCore.SharesSync} tag).
    /// @param uncappedL The index the step leaves when every share counts.
    function _writeCappedSupplyIndex(TokenStorage storage token, bool isToken0, uint256 uncappedL) private {
        (uint256 newL, uint256 reserveCredit, uint256 reserveCreditFraction) =
            _capLentAccrual(token, token.supplyIndex, uncappedL);
        token.supplyIndex = newL;
        if (reserveCredit | reserveCreditFraction != 0) {
            // ORDER: after the index write — the fold mints the credit's shares at the index the step leaves
            _creditReserveInflow(token, reserveCredit, reserveCreditFraction);
            _tagSharesSync(isToken0);
        }
    }

    /// @notice {_previewSupplyAccrual} with every share counted: the step before the lend-budget cap.
    /// @param token Storage pointer to the token side.
    /// @param mNew The side's borrow multiplier previewed to `block.timestamp`.
    /// @return uncappedL_ The index the step leaves when every share counts.
    /// @return unrealizedCut_ The side's projected booked-but-uncashed protocol interest cut.
    /// @return cutFraction_ The side's projected carried protocol cut remainder.
    function _previewUncappedAccrual(TokenStorage storage token, uint256 mNew)
        private
        view
        returns (uint256 uncappedL_, uint256 unrealizedCut_, uint256 cutFraction_)
    {
        uncappedL_ = token.supplyIndex;
        uint256 mOld = token.interestMultiplier;
        // reset branch ({_accrueSupplyIndex}): a fully unwound side previews `M = RAY`, so `mNew < mOld` is
        // reachable and the lib's `mNew - mOld` would revert INSIDE a view. The reset writes the tracked cut and its
        // carried fraction off and leaves `L` alone, so every leg is known without accruing
        if (mNew < mOld) {
            return (uncappedL_, 0, 0);
        }
        uint256 cut;
        (uncappedL_, cut, cutFraction_) = SupplyIndex._accrueSupplyIndex(
            uncappedL_,
            mOld,
            mNew,
            token.scaledBorrow,
            token.totalSupplyShares,
            token.protocolInterestFeePips,
            token.interestCutFraction
        );
        (, unrealizedCut_) =
            SupplyIndex._bookInterestCut(token.protocolFeesAccumulated, token.unrealizedInterestCut, cut);
    }

    /// @notice {UniPoolPairSupplyIndex._capLentAccrual} on the side's stored share ledger and lend budget.
    /// @param token Storage pointer to the token side.
    /// @param index The side's supply index before the step.
    /// @param uncappedL The index the step leaves when every share counts.
    /// @return newL_ The index after the step.
    /// @return reserveCredit_ The whole raw units the step credits to the reserve's value.
    /// @return reserveCreditFraction_ The sub-unit part of that credit (RAY, `< RAY`).
    function _capLentAccrual(TokenStorage storage token, uint256 index, uint256 uncappedL)
        private
        view
        returns (uint256 newL_, uint256 reserveCredit_, uint256 reserveCreditFraction_)
    {
        // {UniPoolPairSupplyIndex._capLentAccrual} is the identity on an unmoved index and within the budget: the
        // reads it would take are skipped
        if (uncappedL == index) return (uncappedL, 0, 0);
        uint256 lendBudget = Availability._lendBudget(token, token.pricingReserve);
        uint256 lentTotal = uint256(token.lentOrderTotal) + token.lentCollatTotal + token.supplyBalance;
        if (lentTotal <= lendBudget) return (uncappedL, 0, 0);
        uint256 lentStep;
        (lentStep, reserveCredit_, reserveCreditFraction_) = SupplyIndex._capLentAccrual(
            uncappedL - index, token.reserveShares, token.totalSupplyShares, lendBudget, lentTotal
        );
        newL_ = index + lentStep;
    }
}
