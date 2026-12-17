// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { LibBit } from "solady-0.1/utils/LibBit.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { TickMath } from "./TickMath.sol";
import { UniPoolBitmap } from "./UniPoolBitmap.sol";
import { BPS } from "./UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "./UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./UniPoolPairExecVersions.sol";
import { UniPoolPairLimitOrder as LimitOrder } from "./UniPoolPairLimitOrder.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "./UniPoolPairRamp.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Availability & Capacity Gates for `UniPoolPair`
/// @notice The single home for "how much can leave or be borrowed against a side": the two-bucket side cap, the
/// per-tick/range borrow availability (capacity model + netting), the pro-rata escrow availability, the post-burn
/// capacity gate, the free residual reserve, and the utilization surcharge ramp read off its depletion.
library UniPoolPairAvailability {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    /// @dev The amount a preview passes in place of a gate's request: the model's exact caps, never a hinted bound.
    uint256 internal constant PREVIEW_AMOUNT = type(uint256).max;

    /// @notice Reserve-only borrow cap `reserve·borrowLimitBps/BPS`; {_calcSideCap} adds the HAIRCUT lent escrow
    /// (`lendBorrowBps·lentTotal/BPS`) on top.
    /// @param reserve The current token reserve.
    /// @param borrowLimitBps The borrow limit in basis points.
    /// @param roundUp Whether to round up the division.
    /// @return max_ The maximum borrowable amount.
    function _calcMaxBorrowable(uint256 reserve, uint256 borrowLimitBps, bool roundUp)
        internal
        pure
        returns (uint256 max_)
    {
        if (roundUp) {
            max_ = reserve.fullMulDivUp(borrowLimitBps, BPS);
        } else {
            max_ = reserve.fullMulDiv(borrowLimitBps, BPS);
        }
    }

    /// @notice The lent underlying the side cap and the debt attribution count: the raw total up to the lend budget
    /// `lendFactorBps·reserve/BPS`. Lent principal past the budget adds no capacity and carries no debt.
    /// @param reserve The side's pricing reserve.
    /// @param lendFactorBps The side's lend-budget factor in basis points.
    /// @param lentTotal The side's raw admitted-lent underlying (order + collateral + supply).
    /// @return counted_ The lent underlying that counts.
    function _calcCountedLent(uint256 reserve, uint256 lendFactorBps, uint256 lentTotal)
        internal
        pure
        returns (uint256 counted_)
    {
        // round down, as {_lendBudget} and the admission gates do: the budget, and so the cap, never overstates
        counted_ = FixedPointMathLib.min(lentTotal, lendFactorBps.fullMulDiv(reserve, BPS));
    }

    /// @notice One side's TOTAL borrow capacity: the two-bucket cap `borrowLimitBps·reserve + lendBorrowBps·lent`,
    /// the lent total counted up to the lend budget ({_calcCountedLent}).
    /// @param reserve The side's pricing reserve.
    /// @param borrowLimitBps The borrow limit in basis points (applies to the reserve term only).
    /// @param lendBorrowBps The borrowable fraction of the lent escrow in basis points (applies to the lent term).
    /// @param lendFactorBps The side's lend-budget factor in basis points.
    /// @param lentOrderTotal The side's admitted-lent order underlying (raw principal).
    /// @param lentCollatTotal The side's admitted-lent collateral underlying (raw principal).
    /// @param supplyBalance The side's standalone single-asset supply (100% lent, so it IS the lendable weight).
    /// @param roundUp Whether to round both terms up; no caller does (the gates and the rate denominator round down).
    /// @return cap_ The side's total borrow capacity.
    function _calcSideCap(
        uint256 reserve,
        uint256 borrowLimitBps,
        uint256 lendBorrowBps,
        uint256 lendFactorBps,
        uint256 lentOrderTotal,
        uint256 lentCollatTotal,
        uint256 supplyBalance,
        bool roundUp
    ) internal pure returns (uint256 cap_) {
        cap_ = _calcMaxBorrowable(reserve, borrowLimitBps, roundUp);
        // both buckets round with one flag, DOWN at every caller: a smaller cap tightens the gates and, as the rate
        // denominator, raises the rate against the borrower (favour the pool)
        uint256 lentTotal = _calcCountedLent(reserve, lendFactorBps, lentOrderTotal + lentCollatTotal + supplyBalance);
        if (roundUp) {
            cap_ += lentTotal.fullMulDivUp(lendBorrowBps, BPS);
        } else {
            cap_ += lentTotal.fullMulDiv(lendBorrowBps, BPS);
        }
    }

    /// @notice The debt-like slice of the signed front ledger: `max(frontedYield, 0)`, widened. The prepaid
    /// credit (negative ledger) never enters a capacity or availability term — it is supplier-promised cash, not
    /// spendable headroom.
    /// @param token Storage pointer to the token side.
    /// @return posFront_ The outstanding collective advance (0 while the ledger holds a prepaid credit).
    function _posFront(TokenStorage storage token) internal view returns (uint256 posFront_) {
        int128 fronted = token.frontedYield;
        if (fronted > 0) {
            // SAFETY: guarded positive, so the int128 -> uint128 reinterpretation is value-preserving
            // forge-lint: disable-next-line(unsafe-typecast)
            posFront_ = uint256(uint128(fronted));
        }
    }

    /// @notice Storage-reading wrapper of {_calcSideCap}; reads both bucket knobs from the pair's main storage.
    /// @param token Storage pointer to the token side.
    /// @param roundUp Whether to round the capacity up; no caller does (the gates and the rate denominator round down).
    /// @return cap_ The side's total borrow capacity.
    function _sideCap(TokenStorage storage token, bool roundUp) internal view returns (uint256 cap_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        cap_ = _calcSideCap(
            token.pricingReserve,
            s.borrowLimitBps,
            s.lendBorrowBps,
            token.lendFactorBps,
            token.lentOrderTotal,
            token.lentCollatTotal,
            token.supplyBalance,
            roundUp
        );
    }

    /// @notice Whether the side's gross debt fits its two-bucket cap (utilization <= 100%), read on the live ledger.
    /// @param token Storage pointer to the token side.
    /// @return within_ True when `totalBorrowed + max(frontedYield, 0) <= sideCap`, the cap rounded down.
    function _withinSideCap(TokenStorage storage token) internal view returns (bool within_) {
        within_ = uint256(token.totalBorrowed) + _posFront(token) <= _sideCap(token, false);
    }

    /// @notice The out-side reserve depletion where the surcharge ramp starts: the utilization kink through the
    /// pro-rata attribution, under which depletion is `utilization · borrowLimitBps` until the lent bucket is drawn.
    /// @param utilizationKinkBps The out-side borrow utilization where the ramp starts (`>= BPS`, factory-validated).
    /// @param borrowLimitBps The reserve bucket's borrow limit in basis points.
    /// @return startBps_ The depletion (bps) where the ramp starts; at or above `BPS` the ramp is never reached.
    function _utilizationStartBps(uint256 utilizationKinkBps, uint256 borrowLimitBps)
        internal
        pure
        returns (uint16 startBps_)
    {
        // round down: the ramp starts no later than the kink
        startBps_ = (utilizationKinkBps * borrowLimitBps / BPS).toUint16();
    }

    /// @notice The surcharge ramp at one out-side state: zero while the depletion `attributed / reserve` is at or
    /// below `startBps`, linear to `maxPips` at full depletion (no free reserve left).
    /// @param attributed The out side's pricing reserve attributed to debt (`reserve − freeReserve`).
    /// @param reserve The out side's pricing reserve.
    /// @param startBps The depletion (bps) where the ramp starts ({_utilizationStartBps}).
    /// @param maxPips The surcharge at full depletion (pips).
    /// @return feePips_ The surcharge rate (pips), `<= maxPips`.
    function _utilizationFeePipsAt(uint256 attributed, uint256 reserve, uint256 startBps, uint256 maxPips)
        internal
        pure
        returns (uint256 feePips_)
    {
        if (attributed * BPS <= startBps * reserve) return 0;
        if (attributed >= reserve) return maxPips;
        // `startBps·reserve < attributed·BPS < reserve·BPS` keeps the denominator nonzero and the ceil within the
        // max. Round up: favour the pool
        feePips_ = maxPips.fullMulDivUp(attributed * BPS - startBps * reserve, reserve * (BPS - startBps));
    }

    /// @notice The ledger slice the borrow gate prices a tick against: the committed one for
    /// {UniPoolPairBorrowSingle._validateBorrow}, the previewed post-preamble one for {previewAvailableBorrow}.
    /// @param reserve0 The token0 pricing reserve.
    /// @param reserve1 The token1 pricing reserve.
    /// @param priceBuy The band's upper anchor (WAD).
    /// @param priceSell The band's lower anchor (WAD).
    /// @param totalBorrowed The borrowed side's principal ledger.
    /// @param posFront The borrowed side's outstanding collective advance.
    /// @param collateralBalance The borrowed side's collateral escrow.
    /// @param lentCollatTotal The borrowed side's admitted-lent collateral underlying.
    /// @param solvedD The invariant `D` freshly solved from these reserves, which the capacity model prices on as-is.
    /// @param amount The principal the gate tests, or {PREVIEW_AMOUNT} for a preview.
    struct BorrowLedger {
        uint128 reserve0;
        uint128 reserve1;
        uint256 priceBuy;
        uint256 priceSell;
        uint128 totalBorrowed;
        uint256 posFront;
        uint128 collateralBalance;
        uint128 lentCollatTotal;
        uint256 solvedD;
        uint256 amount;
    }

    /// @notice The ledger slice the LENT-order gates price against: the committed one for
    /// {requireLentOrderCapacity}, the previewed post-preamble one for {previewAvailableLentOrder}.
    /// @param reserve0 The token0 pricing reserve.
    /// @param reserve1 The token1 pricing reserve.
    /// @param lentCollatTotal The maker input side's admitted-lent collateral underlying.
    /// @param invariantD The cached invariant `D` the capacity model warm-starts from.
    struct OrderLedger {
        uint128 reserve0;
        uint128 reserve1;
        uint128 lentCollatTotal;
        uint256 invariantD;
    }

    /// @notice As {getAvailableBorrow} with the live spot and its `D` supplied (the borrow and loan-move doors solve
    /// both once, {UniPoolPairPriceEma.spotWadAndD}).
    /// @param amount The principal the gate admits or refuses on both legs.
    /// @param tick The tick number for the liquidation price.
    /// @param isToken0 Whether token0 is being borrowed.
    /// @param state The updated state.
    /// @param liveSpot The live marginal spot in the band's orientation (WAD, rounded toward the higher loan price).
    /// @param solvedD The invariant `D` the same solve produced from the committed reserves.
    /// @param grid The pair's tick grid, as the caller read it.
    /// @return availableOnTick_ The max amount borrowable on the tick, or a lower bound of it that admits `amount`.
    /// @return availableInRange_ The max amount borrowable on the range, or a lower bound of it that admits `amount`.
    function getAvailableBorrow(
        uint256 amount,
        int24 tick,
        bool isToken0,
        State.UpdatedState memory state,
        uint256 liveSpot,
        uint256 solvedD,
        TickGrid grid
    ) public view returns (uint256 availableOnTick_, uint256 availableInRange_) {
        BorrowLedger memory led = _committedBorrowLedger(isToken0, solvedD);
        led.amount = amount;
        return _availableBorrow(tick, isToken0, state, liveSpot, led, grid);
    }

    /// @notice {getAvailableBorrow}'s query but its tick and range, built once for every loan of a batch.
    /// @param isToken0 Whether token0 is being borrowed.
    /// @param state The updated state.
    /// @param liveSpot The live marginal spot in the band's orientation (WAD, rounded toward the higher loan price).
    /// @param solvedD The invariant `D` the same solve produced from the committed reserves.
    /// @param grid The pair's tick grid, as the caller read it.
    /// @return ctx_ The query on the committed ledger, its tick and range left to {_borrowCapsAt}.
    /// @return model_ The pair's capacity model.
    function getBorrowBatchContext(
        bool isToken0,
        State.UpdatedState memory state,
        uint256 liveSpot,
        uint256 solvedD,
        TickGrid grid
    ) public view returns (ICapacityModel.BorrowCapacityContext memory ctx_, ICapacityModel model_) {
        ctx_ = _borrowContext(isToken0, state, liveSpot, _committedBorrowLedger(isToken0, solvedD), grid);
        model_ = Utils._getMainStorage().capacityModel;
    }

    /// @notice The committed ledger slice a gate prices against (own frame — legacy codegen).
    /// @param isToken0 Whether token0 is being borrowed.
    /// @param solvedD The invariant `D` the door solved from the committed reserves.
    /// @return led_ The ledger, its `amount` left to the caller.
    function _committedBorrowLedger(bool isToken0, uint256 solvedD) private view returns (BorrowLedger memory led_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        led_ = BorrowLedger({
            reserve0: s.token0.pricingReserve,
            reserve1: s.token1.pricingReserve,
            priceBuy: s.priceBuy,
            priceSell: s.priceSell,
            totalBorrowed: token.totalBorrowed,
            posFront: _posFront(token),
            collateralBalance: token.collateralBalance,
            lentCollatTotal: token.lentCollatTotal,
            solvedD: solvedD,
            amount: 0
        });
    }

    /// @notice {getAvailableBorrow} on the ledger the borrow preamble leaves behind, clamped by the SIDE gate and
    /// zeroed by the TICK-VALIDITY gate the same `borrow` call applies — so each leg is a size `borrow`'s capacity
    /// gates accept, not only a shape the model allows (the cost floor and the fold-domain guard are not modelled).
    /// @dev The tick gate prices on the STRICT lending price (`favorBorrower = false`, price→tick rounded UP) plus
    /// `tickBuffer`, while the capacity model's own range truncation prices on the LENIENT liquidation frontier.
    /// That split is deliberate ({UniPoolPairBorrowSingle._validateBorrow}: borrow rounds toward a harder gate,
    /// liquidation toward leniency), so the door's frontier is modelled HERE rather than by moving the shared body's
    /// truncation: below it `borrow` reverts {UniPoolPairInvalidTick} before any capacity is consulted, and both
    /// legs must read zero. A tick at or below the frontier therefore answers zero instead of reverting on the
    /// range-bounds domain check.
    /// @param tick The tick number for the liquidation price.
    /// @param isToken0 Whether token0 is being borrowed.
    /// @param state The projected interest multipliers / yield accumulators.
    /// @param led The previewed post-preamble ledger; its `solvedD` is solved here, from its reserves.
    /// @return availableOnTick_ The max borrowable on the tick that `borrow` admits.
    /// @return availableInRange_ The max borrowable across the containing range that `borrow` admits.
    function previewAvailableBorrow(int24 tick, bool isToken0, State.UpdatedState memory state, BorrowLedger memory led)
        public
        view
        returns (uint256 availableOnTick_, uint256 availableInRange_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        TickGrid grid = s.tickGrid;
        uint256 liveSpot;
        // round toward the higher loan price: down for a token0 loan, which prices on the spot's reciprocal. The
        // door solves its reserves the same way, so the preview and the door hand the model the same `D`
        (liveSpot, led.solvedD) = PriceEma.spotWadAndDAt(s, led.reserve0, led.reserve1, !isToken0);
        {
            int24 strictTick = Ticks._calcTickAtPrice(
                PriceEma._lendingPriceCore(liveSpot, led.priceBuy, led.priceSell, isToken0, false),
                isToken0 ? state.interestMultiplier0 : state.interestMultiplier1,
                isToken0 ? state.yieldAccumulator0 : state.yieldAccumulator1,
                true,
                grid
            );
            int24 frontier;
            unchecked {
                // SAFETY: `_calcTickAtPrice` saturates at the grid's `maxTick` (at most {TickMath.TICK_CAP}) and
                // `tickBuffer` is an int16, so the sum stays below `int24.max`
                frontier = strictTick + s.tickBuffer;
            }
            if (tick <= frontier) {
                return (0, 0);
            }
        }
        led.amount = PREVIEW_AMOUNT;
        (availableOnTick_, availableInRange_) = _availableBorrow(tick, isToken0, state, liveSpot, led, grid);
        // the side gate `_validateBorrow` runs alongside the two tick gates: fold it in, so `min` of the two legs
        // is the size the door's capacity gates take rather than an upper bound three checks still stand between
        uint256 headroom = _calcSideCap(
                isToken0 ? led.reserve0 : led.reserve1,
                s.borrowLimitBps,
                s.lendBorrowBps,
                token.lendFactorBps,
                token.lentOrderTotal,
                led.lentCollatTotal,
                token.supplyBalance,
                false
            ).saturatingSub(uint256(led.totalBorrowed) + led.posFront);
        availableOnTick_ = FixedPointMathLib.min(availableOnTick_, headroom);
        availableInRange_ = FixedPointMathLib.min(availableInRange_, headroom);
    }

    /// @notice The borrow tick gates' shared body: one capacity-model quote, netted of the outstanding principal.
    /// @param tick The tick number for the liquidation price.
    /// @param isToken0 Whether token0 is being borrowed.
    /// @param state The updated state.
    /// @param liveSpot The marginal spot at `led`'s reserves (WAD, rounded toward the higher loan price).
    /// @param led The ledger the quote is priced against.
    /// @param grid The pair's tick grid.
    /// @return availableOnTick_ The max amount that can be borrowed on the tick, per the model and existing loans.
    /// @return availableInRange_ The max amount that can be borrowed on the containing tick range, per the model and
    /// existing loans.
    function _availableBorrow(
        int24 tick,
        bool isToken0,
        State.UpdatedState memory state,
        uint256 liveSpot,
        BorrowLedger memory led,
        TickGrid grid
    ) private view returns (uint256 availableOnTick_, uint256 availableInRange_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (availableOnTick_, availableInRange_) = _borrowCapsAt(
            s.capacityModel,
            isToken0 ? s.token0 : s.token1,
            _borrowContext(isToken0, state, liveSpot, led, grid),
            tick,
            led.amount
        );
    }

    /// @notice {_availableBorrow}'s query but its tick and range.
    /// @param isToken0 Whether token0 is being borrowed.
    /// @param state The updated state.
    /// @param liveSpot The marginal spot at `led`'s reserves (WAD, rounded toward the higher loan price).
    /// @param led The ledger the query is priced against.
    /// @param grid The pair's tick grid.
    /// @return ctx_ The query, its tick and range left to {_borrowCapsAt}.
    function _borrowContext(
        bool isToken0,
        State.UpdatedState memory state,
        uint256 liveSpot,
        BorrowLedger memory led,
        TickGrid grid
    ) private view returns (ICapacityModel.BorrowCapacityContext memory ctx_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        ctx_.grid = grid;
        ctx_.curve = _curveSnapshot(s);
        (ctx_.curve.reserve0, ctx_.curve.reserve1, ctx_.curve.invariantD) = (led.reserve0, led.reserve1, led.solvedD);
        TokenStorage storage token;
        uint256 yieldAccumulator;
        if (isToken0) {
            token = s.token0;
            ctx_.interestMultiplier = state.interestMultiplier0;
            yieldAccumulator = state.yieldAccumulator0;
        } else {
            token = s.token1;
            ctx_.interestMultiplier = state.interestMultiplier1;
            yieldAccumulator = state.yieldAccumulator1;
        }
        {
            // SPOT-SPACE BAND: favour borrowers by minimizing this loan side's own price — the same basis as
            // liquidation's {UniPoolPairPriceEma.lendingTicks} — off the `priceBuy`/`priceSell` anchors or the
            // live marginal spot, whichever favours the borrower more
            uint256 virtualPrice = PriceEma._lendingPriceCore(liveSpot, led.priceBuy, led.priceSell, isToken0, true);
            // round down price→tick: a current price of 995 must not classify a 1000-liquidation-price position
            // as liquidatable
            ctx_.currentTick =
                Ticks._calcTickAtPrice(virtualPrice, ctx_.interestMultiplier, yieldAccumulator, false, ctx_.grid);
        }
        ctx_.isToken0 = isToken0;
        ctx_.maxBorrowPerTickBps = s.maxBorrowPerTickBps;
        ctx_.maxBorrowPerTickRangeBps = s.maxBorrowPerTickRangeBps;
        ctx_.borrowLimitBps = s.borrowLimitBps;
        ctx_.sideCap = _calcSideCap(
            isToken0 ? led.reserve0 : led.reserve1,
            ctx_.borrowLimitBps,
            s.lendBorrowBps,
            token.lendFactorBps,
            token.lentOrderTotal,
            led.lentCollatTotal,
            token.supplyBalance,
            false
        );
    }

    /// @notice {_borrowCapsNetted} at `tick`, its range truncated at the query's current tick.
    /// @param model The pair's capacity model.
    /// @param token Storage pointer to the borrowed token side.
    /// @param ctx The query ({_borrowContext}); its tick and range are set here.
    /// @param tick The tick number for the liquidation price.
    /// @param amount The principal a gate tests, or {PREVIEW_AMOUNT}.
    /// @return availableOnTick_ Borrowable remainder on the tick after netting its outstanding principal.
    /// @return availableInRange_ Borrowable remainder across the range after netting outstanding principal.
    function _borrowCapsAt(
        ICapacityModel model,
        TokenStorage storage token,
        ICapacityModel.BorrowCapacityContext memory ctx,
        int24 tick,
        uint256 amount
    ) internal view returns (uint256 availableOnTick_, uint256 availableInRange_) {
        {
            // ticks at or below the current tick are liquidatable — excluded from the borrowable range
            int24 firstValidTick;
            unchecked {
                // SAFETY: `calcTickAtPrice` returns at most the grid's `maxTick`, within {TickMath.TICK_CAP}
                firstValidTick = ctx.currentTick + 1;
            }
            (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(tick, ctx.grid);
            if (firstValidTick > lower) {
                lower = firstValidTick;
            }
            // a truncated-empty range (`lower >= upper`) passes through: the model returns zero capacity for it
            ctx.rangeLower = lower;
            ctx.rangeUpper = upper;
        }
        ctx.tick = tick;
        // the model prices GROSS capacity only and can only shape distribution; the global `sideCap` gate in
        // {UniPoolPairBorrowSingle._validateBorrow} binds regardless of its output
        (availableOnTick_, availableInRange_) = _borrowCapsNetted(model, token, ctx, amount);
    }

    /// @notice The pair's live Curve V2 state in CANONICAL 0/1 orientation, shared by every capacity domain.
    /// @dev `ann`/`gamma` are ramp-interpolated at call time (never the resting `futureAnn`/`futureGamma`), so a
    /// model tracks an in-flight ramp continuously; `invariantD` is left to the caller's ledger: the borrow ledger's
    /// own solve, or the order ledger's checkpoint (for a preview, the one its preamble would leave).
    /// @param s The pair's main storage.
    /// @return curve_ The canonical curve snapshot.
    function _curveSnapshot(IUniPoolPairCore.Storage storage s)
        internal
        view
        returns (ICapacityModel.CurveSnapshot memory curve_)
    {
        curve_.reserve0 = s.token0.pricingReserve;
        curve_.reserve1 = s.token1.pricingReserve;
        (curve_.ann, curve_.gamma) = Ramp._currentAGamma(s);
        curve_.priceScale = s.priceScale;
        curve_.precision0 = s.precision0;
        curve_.precision1 = s.precision1;
    }

    /// @notice The model's gross capacities netted of the outstanding principal (own frame — legacy codegen).
    /// @param model The pair's capacity model.
    /// @param token Storage pointer to the borrowed token side.
    /// @param ctx The query.
    /// @param amount The principal a gate tests, or {PREVIEW_AMOUNT}.
    /// @return availableOnTick_ Borrowable remainder on the tick after netting its outstanding principal.
    /// @return availableInRange_ Borrowable remainder across the range after netting outstanding principal.
    function _borrowCapsNetted(
        ICapacityModel model,
        TokenStorage storage token,
        ICapacityModel.BorrowCapacityContext memory ctx,
        uint256 amount
    ) private view returns (uint256 availableOnTick_, uint256 availableInRange_) {
        uint256 onTick = token.tick[Ticks._calcTickId(ctx.tick, token.tickVersion[ctx.tick])].amount;
        uint256 inRange = _borrowedInRange(token, ctx.rangeLower, ctx.rangeUpper);
        if (amount == PREVIEW_AMOUNT) {
            (availableOnTick_, availableInRange_) = model.grossBorrowCapacity(ctx);
        } else {
            (availableOnTick_, availableInRange_) = model.grossBorrowCapacityFor(ctx, amount + onTick, amount + inRange);
        }
        availableOnTick_ = availableOnTick_.saturatingSub(onTick);
        availableInRange_ = availableInRange_.saturatingSub(inRange);
    }

    /// @notice {_borrowCapsNetted}' range leg: the outstanding principal summed over `[lower, upper)`.
    /// @dev An unset bitmap bit is a tick with no open loan, hence a zero `amount` — {UniPoolPairRepay} un-sets only
    /// as the last loan closes, {UniPoolPairMoveLoan} only as the last loan leaves, and {UniPoolPairLiquidate} only
    /// alongside the version bump that orphans the slot — so the skipped ticks contribute nothing and their two cold
    /// reads are not paid.
    /// @param token Storage pointer to the borrowed token side.
    /// @param lower The lower bound of the tick range, inclusive.
    /// @param upper The upper bound of the tick range, exclusive.
    /// @return borrowed_ The outstanding principal across the range, in raw token units.
    function _borrowedInRange(TokenStorage storage token, int24 lower, int24 upper)
        internal
        view
        returns (uint256 borrowed_)
    {
        if (lower >= upper) {
            return 0;
        }
        // ticks ascend as indices descend ({UniPoolPairUtils._calcBitmapIndex} inverts): the range is the index span
        // `[index(upper - 1), index(lower)]`
        uint256 last = Utils._calcBitmapIndex(lower);
        for (uint256 index = Utils._calcBitmapIndex(upper - 1); index <= last; index = (index | 0xff) + 1) {
            uint256 bits = token.tickBitmap.wordOf(index) & (type(uint256).max << (index & 0xff));
            if (index >> 8 == last >> 8) {
                bits &= type(uint256).max >> (255 - (last & 0xff));
            }
            while (bits != 0) {
                int24 tick = Utils._calcTickFromIndex((index & ~uint256(0xff)) | LibBit.ffs(bits));
                borrowed_ += token.tick[Ticks._calcTickId(tick, token.tickVersion[tick])].amount;
                unchecked {
                    // SAFETY: bits != 0; drops the lowest set bit, the tick just summed
                    bits &= bits - 1;
                }
            }
        }
    }

    /// @notice Reverts unless a NEW lent order of `inputAmount` fits the capacity model's shape at `tick` and across
    /// its containing tick range, after netting the lent principal already resting there.
    /// @dev PLACEMENT ONLY — the {ICapacityModel} envelope: fills, cancels and collects never reach here, so a
    /// tick whose depth shrank under a resting maker can never block that maker's exit. Consulted only for a LENT
    /// (yield-earning) placement, and BEFORE `placeOrder`'s global lend-budget gate — the two bind
    /// independently, only revert precedence differs: the model shapes the
    /// distribution of that budget across ticks, never its size.
    /// @param inputIsToken0 Whether the maker's input (sold) token is token0.
    /// @param tick The requested execution tick.
    /// @param inputAmount The lent principal being placed (the whole input — the lend flag is binary).
    /// @param grid The pair's tick grid, as the caller read it.
    // public (not internal): inlining the gate pushed {UniPoolPairLimitOrder} past EIP-170 — the delegatecall seam
    // keeps the gate's body (ctx build, tick math, netting loops) in THIS library's deployed code
    function requireLentOrderCapacity(bool inputIsToken0, int24 tick, uint128 inputAmount, TickGrid grid) public view {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = inputIsToken0 ? s.token0 : s.token1;
        (uint256 availableOnTick, uint256 availableInRange) = _getAvailableLentOrder(
            inputIsToken0,
            tick,
            OrderLedger({
                reserve0: s.token0.pricingReserve,
                reserve1: s.token1.pricingReserve,
                lentCollatTotal: side.lentCollatTotal,
                invariantD: s.invariantD
            }),
            grid,
            inputAmount
        );
        if (inputAmount > availableOnTick) {
            revert IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder(inputIsToken0, tick, inputAmount, availableOnTick);
        }
        if (inputAmount > availableInRange) {
            revert IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder(inputIsToken0, tick, inputAmount, availableInRange);
        }
    }

    /// @notice Available LENT-order capacity at an execution tick and over its containing tick range, netted of the
    /// lent principal already resting there — the order-domain twin of {getAvailableBorrow}.
    /// @param inputIsToken0 Whether the maker's input (sold) token is token0.
    /// @param tick The execution tick.
    /// @param led The ledger the quote is priced against.
    /// @param grid The pair's tick grid.
    /// @param amount The lent principal a gate tests, or {PREVIEW_AMOUNT} for a preview.
    /// @return availableOnTick_ The lent principal still admissible at `tick`; zero when the gate admits nothing.
    /// @return availableInRange_ The lent principal still admissible across the containing range; likewise zero when
    /// the gate admits nothing.
    function _getAvailableLentOrder(
        bool inputIsToken0,
        int24 tick,
        OrderLedger memory led,
        TickGrid grid,
        uint256 amount
    ) internal view returns (uint256 availableOnTick_, uint256 availableInRange_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 factor = s.lentOrderFactorBps;
        // ZERO admits nothing — the per-pair kill switch for LENT placement, which the arithmetic below would also
        // yield but only if the model honours a zero ratio. {ICapacityModel} is pluggable and may misprice
        // upward within the global budget, so the switch short-circuits it rather than depending on it.
        if (factor == 0) {
            return (0, 0);
        }
        ICapacityModel.OrderCapacityContext memory ctx;
        (ctx.maxLentOrderPerTickBps, ctx.maxLentOrderPerTickRangeBps) =
            _effectiveLentOrderRatios(factor, s.maxBorrowPerTickBps, s.maxBorrowPerTickRangeBps);

        TokenStorage storage side = inputIsToken0 ? s.token0 : s.token1;
        ctx.curve = _curveSnapshot(s);
        (ctx.curve.reserve0, ctx.curve.reserve1, ctx.curve.invariantD) = (led.reserve0, led.reserve1, led.invariantD);
        ctx.inputIsToken0 = inputIsToken0;
        ctx.grid = grid;
        ctx.tick = tick;
        // NOT truncated at the spot frontier (unlike the borrow gate's liquidation truncation): `placeOrder`'s
        // anti-crossed gate already rejects a traversed tick, and leaving the range whole keeps the priced depth on
        // exactly the ticks the netting below sums — a truncated range would net orders the depth never covered.
        // the SAME tick domain and band geometry as the borrow gate: order ticks live in the grid's
        // `[minTick, maxTick)` ({UniPoolPairLimitOrder.placeOrder} enforces it), so the ceiling — which no
        // `[lower, upper)` band could contain — is never asked about here; an out-of-domain tick reverts
        // `UniPoolPairInvalidTick` from the shared helper, the same verdict placement gives
        (ctx.rangeLower, ctx.rangeUpper) = Ticks._calcTickRangeBounds(tick, grid);

        // the model prices GROSS capacity only and can only shape distribution; the global lend budget in
        // {UniPoolPairLimitOrder.placeOrder} binds regardless of its output
        (availableOnTick_, availableInRange_) = _orderCapsNetted(s.capacityModel, side, ctx, amount);
    }

    /// @notice The model's gross lent capacities netted of the resting lent principal (own frame — legacy codegen).
    /// @param model The pair's capacity model.
    /// @param side Storage pointer to the maker INPUT token side.
    /// @param ctx The query.
    /// @param amount The lent principal a gate tests, or {PREVIEW_AMOUNT}.
    /// @return availableOnTick_ The lent principal still admissible at the tick.
    /// @return availableInRange_ The lent principal still admissible across the range.
    function _orderCapsNetted(
        ICapacityModel model,
        TokenStorage storage side,
        ICapacityModel.OrderCapacityContext memory ctx,
        uint256 amount
    ) private view returns (uint256 availableOnTick_, uint256 availableInRange_) {
        uint256 onTick = _restingLentOnTick(side, ctx.tick);
        uint256 inRange = _restingLentInRange(side, ctx.rangeLower, ctx.rangeUpper);
        if (amount == PREVIEW_AMOUNT) {
            (availableOnTick_, availableInRange_) = model.grossOrderCapacity(ctx);
        } else {
            (availableOnTick_, availableInRange_) = model.grossOrderCapacityFor(ctx, amount + onTick, amount + inRange);
        }
        availableOnTick_ = availableOnTick_.saturatingSub(onTick);
        availableInRange_ = availableInRange_.saturatingSub(inRange);
    }

    /// @notice The ONE shared lend budget `lendFactorBps·pricingReserve/BPS` covering order escrow, loan collateral
    /// and standalone supply ({UniPoolPairLimitOrder.placeOrder}'s all-or-nothing admission).
    /// @param side Storage pointer to the maker INPUT token side.
    /// @param pricingReserve The side's pricing reserve the budget is sized on.
    /// @return budget_ The side's total lend budget.
    function _lendBudget(TokenStorage storage side, uint256 pricingReserve) internal view returns (uint256 budget_) {
        budget_ = uint256(side.lendFactorBps).fullMulDiv(pricingReserve, BPS);
    }

    /// @notice {_getAvailableLentOrder} on the ledger `placeOrder`'s preamble leaves behind, clamped by the GLOBAL
    /// lend-budget admission the same call applies — the gate the tick model never sees — and with the tick leg
    /// zeroed by its anti-crossed gate.
    /// @dev The anti-crossed gate is modelled HERE, not in the shared body: `placeOrder` reverts
    /// {UniPoolPairOrderWouldCross} on a traversed tick before {requireLentOrderCapacity} runs, so the gate path
    /// never reads a traversed tick. The range leg keeps pricing the whole containing range.
    /// @param inputIsToken0 Whether the maker's input (sold) token is token0.
    /// @param tick The execution tick.
    /// @param led The previewed post-preamble ledger.
    /// @param refreshed Whether the previewed cascade liquidated a tick (and so re-baselined the cached `D`).
    /// @return availableOnTick_ The lent principal `placeOrder` admits at `tick`; zero on a traversed tick.
    /// @return availableInRange_ The lent principal `placeOrder` admits across the containing range.
    function previewAvailableLentOrder(bool inputIsToken0, int24 tick, OrderLedger memory led, bool refreshed)
        public
        view
        returns (uint256 availableOnTick_, uint256 availableInRange_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = inputIsToken0 ? s.token0 : s.token1;
        TickGrid grid = s.tickGrid;
        uint256 spot = PriceEma.previewSpotPriceWad(s, led.reserve0, led.reserve1, refreshed);
        (availableOnTick_, availableInRange_) = _getAvailableLentOrder(inputIsToken0, tick, led, grid, PREVIEW_AMOUNT);
        if (LimitOrder._isTraversedAt(inputIsToken0, TickMath._calcPriceAtTick(tick, grid), spot)) {
            availableOnTick_ = 0;
        }
        uint256 reserve = inputIsToken0 ? led.reserve0 : led.reserve1;
        uint256 headroom = _lendBudget(side, reserve)
            .zeroFloorSub(uint256(side.lentOrderTotal) + led.lentCollatTotal + side.supplyBalance);
        availableOnTick_ = FixedPointMathLib.min(availableOnTick_, headroom);
        availableInRange_ = FixedPointMathLib.min(availableInRange_, headroom);
    }

    /// @notice The order gate's effective per-tick / per-range ratios: the borrow tick-shape ratios scaled by the
    /// lent-order factor — one knob, the tick:range asymmetry (anti-banding) inherited rather than duplicated.
    /// @param factor The pair's `lentOrderFactorBps` (nonzero — the caller short-circuits the blocked case).
    /// @param maxBorrowPerTickBps The pair's per-tick borrow ratio (the base tick shape).
    /// @param maxBorrowPerTickRangeBps The pair's per-range borrow ratio.
    /// @return tickBps_ The effective lent-order ratio per execution tick, in basis points.
    /// @return rangeBps_ The effective lent-order ratio per tick range, in basis points.
    function _effectiveLentOrderRatios(uint256 factor, uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps)
        internal
        pure
        returns (uint32 tickBps_, uint32 rangeBps_)
    {
        // round down: capacity is never overstated. SAFETY: factor <= MAX_LENT_ORDER_FACTOR_BPS (100_000) and the
        // borrow ratios <= MAX_BORROW_PER_TICK_BPS (200_000), so the scaled ratios cap at 2_000_000 — inside uint32
        // forge-lint: disable-next-line(unsafe-typecast)
        tickBps_ = uint32(factor * maxBorrowPerTickBps / BPS);
        // forge-lint: disable-next-line(unsafe-typecast)
        rangeBps_ = uint32(factor * maxBorrowPerTickRangeBps / BPS);
    }

    /// @notice The lent principal still resting at `tick` — the order gate's netting quantity, the twin of
    /// {_borrowCapsNetted}' `TickData.amount` read.
    /// @dev Reads the LENT sub-bucket only: `isLent` is a flag, so a non-lent order books
    /// `orderYieldPrincipalNorm += normalize(0)` and `execTickDead` contributes nothing by construction.
    /// @param side Storage pointer to the maker INPUT token side.
    /// @param tick The execution tick to read.
    /// @return resting_ The still-unfilled lent principal at `tick`, in raw input-token units.
    function _restingLentOnTick(TokenStorage storage side, int24 tick) internal view returns (uint256 resting_) {
        (uint232 version,) = ExecVersions._read(side, tick, true);
        ExecBucket storage bucket = side.execTick[Ticks._calcTickId(tick, version)];
        resting_ = ExecMath._bucketResting(bucket.orderYieldPrincipalNorm, bucket.remainingFactor);
    }

    /// @notice {_restingLentOnTick} summed over `[lower, upper)`.
    /// @dev An unset bitmap bit is a tick resting nothing in EITHER sub-bucket: every un-set site zeroes the norm
    /// pools first ({UniPoolPairLimitOrderExit._removeResting}, {UniPoolPairFlip}) or reaches it by fill
    /// ({UniPoolPairSweep._fillTick}, which leaves `remainingFactor == 0`), so the skipped ticks rest zero lent
    /// principal by construction.
    /// @param side Storage pointer to the maker INPUT token side.
    /// @param lower The lower bound of the tick range, inclusive.
    /// @param upper The upper bound of the tick range, exclusive.
    /// @return resting_ The still-unfilled lent principal across the range, in raw input-token units.
    function _restingLentInRange(TokenStorage storage side, int24 lower, int24 upper)
        internal
        view
        returns (uint256 resting_)
    {
        if (lower >= upper) {
            return 0;
        }
        uint256 last = Utils._calcBitmapIndex(lower);
        for (uint256 index = Utils._calcBitmapIndex(upper - 1); index <= last; index = (index | 0xff) + 1) {
            uint256 bits = side.execBitmap.wordOf(index) & (type(uint256).max << (index & 0xff));
            if (index >> 8 == last >> 8) {
                bits &= type(uint256).max >> (255 - (last & 0xff));
            }
            while (bits != 0) {
                resting_ += _restingLentOnTick(
                    side, Utils._calcTickFromIndex((index & ~uint256(0xff)) | LibBit.ffs(bits))
                );
                unchecked {
                    // SAFETY: bits != 0; drops the lowest set bit, the tick just summed
                    bits &= bits - 1;
                }
            }
        }
    }

    /// @notice The debt slice attributed to the LENT escrows under the two-bucket cap: the pro-rata share
    /// `debt·capLent/capTotal` (both buckets at the interest model's uniform utilization), floored at the reserve
    /// overflow `debt − reserve` and capped at the absorbable lendable total. {_freeReserve} and
    /// {_escrowAvailability} consume the SAME attribution — that pairing is the per-side backing partition
    /// `free = max(reserve − (debt − spill), 0)`, `Σavail = Σescrow − spill` the {UniPoolPairClaim}
    /// payout bases rest on; it sums to `reserve + Σescrow − debt` only while `debt ≤ reserve + lendableTotal`.
    /// Above 100% utilization `free` shrinks as the debt grows, but the zero floor binds only past
    /// `debt = reserve + lendableTotal`, where the sum becomes `Σescrow − spill`.
    /// @param debt The side's gross debt (`totalBorrowed + frontedYield`).
    /// @param pricingReserve The side's pricing reserve.
    /// @param borrowLimitBps The reserve bucket's haircut in basis points.
    /// @param lendBorrowBps The lent bucket's haircut in basis points.
    /// @param lentTotal The side's admitted-lent underlying the side cap counts ({_calcCountedLent}).
    /// @param lendableTotal The side's absorbable lent underlying (each pool balance-clamped, supply exact).
    /// @return spill_ The escrow-attributed debt; the remainder `debt − spill_` is reserve-attributed.
    function _calcEscrowAttribution(
        uint256 debt,
        uint256 pricingReserve,
        uint256 borrowLimitBps,
        uint256 lendBorrowBps,
        uint256 lentTotal,
        uint256 lendableTotal
    ) internal pure returns (uint256 spill_) {
        // round both cap terms and the share DOWN so the reserve-attributed remainder rounds UP: favour the pool
        uint256 capLent = lentTotal.fullMulDiv(lendBorrowBps, BPS);
        uint256 capTotal = _calcMaxBorrowable(pricingReserve, borrowLimitBps, false) + capLent;
        // a zero cap under live debt fails closed to reserve-first attribution (the share is undefined at 0/0)
        uint256 share = capTotal == 0 ? 0 : debt.fullMulDiv(capLent, capTotal);
        // conservation clamps: the `debt − reserve` floor keeps the reserve from retaining debt the escrow must
        // carry (free would over-reserve while the escrow over-pays), and the lendable cap keeps the escrow from
        // absorbing more than it physically holds — without it `free` overstates the unattributed reserve by
        // exactly the unabsorbable excess and iterated residual draws overdraw the pool
        spill_ = FixedPointMathLib.min(lendableTotal, FixedPointMathLib.max(share, debt.zeroFloorSub(pricingReserve)));
    }

    /// @notice Storage-reading wrapper of {_calcEscrowAttribution}; attributes `totalBorrowed + frontedYield`.
    /// @param token Storage pointer to the token side.
    /// @return spill_ The side's escrow-attributed debt.
    function _escrowAttribution(TokenStorage storage token) internal view returns (uint256 spill_) {
        uint256 debt = uint256(token.totalBorrowed) + _posFront(token);
        // {_calcEscrowAttribution} is 0 at zero debt: the share and the `debt − reserve` floor both vanish
        if (debt == 0) return 0;
        uint256 lentOrderTotal = token.lentOrderTotal;
        uint256 lentCollatTotal = token.lentCollatTotal;
        uint256 supplyBalance = token.supplyBalance;
        spill_ = _calcEscrowAttribution(
            debt,
            token.pricingReserve,
            Utils._getMainStorage().borrowLimitBps,
            Utils._getMainStorage().lendBorrowBps,
            _calcCountedLent(
                token.pricingReserve, token.lendFactorBps, lentOrderTotal + lentCollatTotal + supplyBalance
            ),
            FixedPointMathLib.min(lentOrderTotal, token.orderBalance)
            + FixedPointMathLib.min(lentCollatTotal, token.collateralBalance) + supplyBalance
        );
    }

    /// @notice Pro-rata escrow availability: the attributed spill split by lendable weight.
    /// @param orderBalance The side's resting limit-order escrow.
    /// @param lentOrderTotal The side's admitted-lent order underlying (the order weight, min-clamped to
    /// `orderBalance`).
    /// @param collateralBalance The side's collateral escrow.
    /// @param lentCollatTotal The side's admitted-lent collateral underlying (the collateral weight, min-clamped to
    /// `collateralBalance`).
    /// @param supplyBalance The side's standalone single-asset supply escrow (fully lendable, no clamp).
    /// @param escrowSpill The escrow-attributed debt ({_calcEscrowAttribution} — never exceeds the lendable total).
    /// @return availOrderEscrow_ The order escrow physically attributable to fills/cancels right now.
    /// @return availCollatEscrow_ The collateral escrow currently available for collateral refunds (repay collateral
    /// returns).
    /// @return availSupplyEscrow_ The supply escrow currently available for supply withdrawals.
    function _calcEscrowAvailability(
        uint256 orderBalance,
        uint256 lentOrderTotal,
        uint256 collateralBalance,
        uint256 lentCollatTotal,
        uint256 supplyBalance,
        uint256 escrowSpill
    ) internal pure returns (uint256 availOrderEscrow_, uint256 availCollatEscrow_, uint256 availSupplyEscrow_) {
        // weights are the LENDABLE pools: order/collateral lent totals are exact admitted underlying, min-clamped
        // to their balances (keeps the split's underflow safety local); supply is 100%-lent, so no clamp
        uint256 lendableOrder = FixedPointMathLib.min(lentOrderTotal, orderBalance);
        uint256 lendableCollat = FixedPointMathLib.min(lentCollatTotal, collateralBalance);
        uint256 lendableTotal = lendableOrder + lendableCollat + supplyBalance;
        if (lendableTotal == 0) {
            // nothing lendable ⇒ nothing attributed to escrow: all pools fully available
            return (orderBalance, collateralBalance, supplyBalance);
        }
        // sequential pro-rata split of the spill: order takes the CEIL of its slice (round up: anti-maker, the
        // adversarial class), collateral the CEIL of the re-proportioned remainder, supply the exact complement —
        // each min-clamped to its OWN lendable pool, so the legs conserve `min(escrowSpill, lendableTotal)` to the
        // wei and each availability keeps its non-lent floor `balance − lent*Total`. locals are reused
        // (`escrowSpill` → remaining spill, `lendableTotal` → collat+supply weight) to stay within the stack
        uint256 spillOrder =
            FixedPointMathLib.min(lendableOrder, escrowSpill.fullMulDivUp(lendableOrder, lendableTotal));
        availOrderEscrow_ = orderBalance - spillOrder;
        // SAFETY: `spillOrder <= escrowSpill` (`lendableOrder <= lendableTotal`, min-clamped), so no underflow
        escrowSpill -= spillOrder;
        lendableTotal = lendableCollat + supplyBalance;
        uint256 spillCollat = lendableTotal == 0
            ? 0
            : FixedPointMathLib.min(lendableCollat, escrowSpill.fullMulDivUp(lendableCollat, lendableTotal));
        // SAFETY: `spillCollat <= escrowSpill`, and each spill leg is min-clamped to its lendable pool <= its
        // balance, so the remaining subtractions hold
        availCollatEscrow_ = collateralBalance - spillCollat;
        availSupplyEscrow_ = supplyBalance - FixedPointMathLib.min(supplyBalance, escrowSpill - spillCollat);
    }

    /// @notice Storage-reading wrapper of {_calcEscrowAvailability}; splits the side's attributed debt
    /// ({_escrowAttribution}).
    /// @param token Storage pointer to the token side.
    /// @return availOrderEscrow_ The side's currently-available order escrow.
    /// @return availCollatEscrow_ The side's currently-available collateral escrow.
    /// @return availSupplyEscrow_ The side's currently-available standalone supply escrow.
    function _escrowAvailability(TokenStorage storage token)
        internal
        view
        returns (uint256 availOrderEscrow_, uint256 availCollatEscrow_, uint256 availSupplyEscrow_)
    {
        (availOrderEscrow_, availCollatEscrow_, availSupplyEscrow_) = _calcEscrowAvailability(
            token.orderBalance,
            token.lentOrderTotal,
            token.collateralBalance,
            token.lentCollatTotal,
            token.supplyBalance,
            _escrowAttribution(token)
        );
    }

    /// @notice Both halves of the side's physical partition off ONE attribution: the free reserve and the three
    /// escrow availabilities. Callers needing both MUST read them here — two separate {_freeReserve} /
    /// {_escrowAvailability} calls recompute {_escrowAttribution} twice for the same state.
    /// @param token Storage pointer to the token side.
    /// @return free_ The side's unattributed pricing reserve.
    /// @return availOrderEscrow_ The side's currently-available order escrow.
    /// @return availCollatEscrow_ The side's currently-available collateral escrow.
    /// @return availSupplyEscrow_ The side's currently-available standalone supply escrow.
    function _physicalPartition(TokenStorage storage token)
        internal
        view
        returns (uint256 free_, uint256 availOrderEscrow_, uint256 availCollatEscrow_, uint256 availSupplyEscrow_)
    {
        // the SHARED attribution is what makes the halves sum to `reserve + Σescrow − debt`; splitting it into two
        // reads is only a gas waste today, but it is also the seam a future edit could desynchronise
        uint256 escrowSpill = _escrowAttribution(token);
        free_ = _freeReserveFromSpill(token, escrowSpill);
        (availOrderEscrow_, availCollatEscrow_, availSupplyEscrow_) = _calcEscrowAvailability(
            token.orderBalance,
            token.lentOrderTotal,
            token.collateralBalance,
            token.lentCollatTotal,
            token.supplyBalance,
            escrowSpill
        );
    }

    /// @notice {_physicalPartition} on the ledger an entry-point preamble ({UniPoolPairState.updateState}, then
    /// {UniPoolPairLiquidate.liquidateUntilStable}) leaves behind — the partition every gate reached through that
    /// preamble prices against. Feeding it the COMMITTED ledger must reproduce {_physicalPartition} to the wei.
    /// @param isToken0 Whether the projected side is token0.
    /// @param p The side's projected ledger.
    /// @return free_ The side's projected unattributed pricing reserve.
    /// @return availOrderEscrow_ The side's projected available order escrow.
    /// @return availCollatEscrow_ The side's projected available collateral escrow.
    /// @return availSupplyEscrow_ The side's projected available standalone supply escrow.
    function projectedPartition(bool isToken0, ProjectedSide memory p)
        public
        view
        returns (uint256 free_, uint256 availOrderEscrow_, uint256 availCollatEscrow_, uint256 availSupplyEscrow_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        uint256 escrowSpill = _projectedAttribution(side, p);
        free_ = p.pricingReserve.zeroFloorSub(p.totalBorrowed + p.posFront - escrowSpill);
        (availOrderEscrow_, availCollatEscrow_, availSupplyEscrow_) = _calcEscrowAvailability(
            side.orderBalance,
            side.lentOrderTotal,
            p.collateralBalance,
            p.lentCollatTotal,
            side.supplyBalance,
            escrowSpill
        );
    }

    /// @notice Projected twin of {_escrowAttribution} (own frame — the argument list is stack-heavy, legacy codegen).
    /// @param side Storage pointer to the token side.
    /// @param p The side's projected ledger.
    /// @return spill_ The side's projected escrow-attributed debt.
    function _projectedAttribution(TokenStorage storage side, ProjectedSide memory p)
        private
        view
        returns (uint256 spill_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        spill_ = _calcEscrowAttribution(
            p.totalBorrowed + p.posFront,
            p.pricingReserve,
            s.borrowLimitBps,
            s.lendBorrowBps,
            _calcCountedLent(
                p.pricingReserve,
                side.lendFactorBps,
                uint256(side.lentOrderTotal) + p.lentCollatTotal + side.supplyBalance
            ),
            FixedPointMathLib.min(uint256(side.lentOrderTotal), side.orderBalance)
                + FixedPointMathLib.min(p.lentCollatTotal, p.collateralBalance) + side.supplyBalance
        );
    }

    /// @notice The pricing-reserve slice not attributed to debt (`totalBorrowed + frontedYield`, net of the
    /// escrow-attributed slice — {_calcEscrowAttribution}): the depth a curve residual may draw
    /// ({UniPoolPairSwap}'s residual-liquidity guard reads it at every commit site).
    /// @param token Storage pointer to the token side paying the residual output.
    /// @return free_ The unattributed pricing reserve (zero-floored — debt past the reserve plus the lendable escrow
    /// is legitimate).
    function _freeReserve(TokenStorage storage token) internal view returns (uint256 free_) {
        free_ = _freeReserveFromSpill(token, _escrowAttribution(token));
    }

    /// @notice {_freeReserve} off an attribution the caller already holds ({_physicalPartition}'s shared read).
    /// @param token Storage pointer to the token side paying the residual output.
    /// @param escrowSpill The side's escrow-attributed debt ({_calcEscrowAttribution}).
    /// @return free_ The unattributed pricing reserve (zero-floored — debt past the reserve plus the lendable escrow
    /// is legitimate).
    function _freeReserveFromSpill(TokenStorage storage token, uint256 escrowSpill)
        internal
        view
        returns (uint256 free_)
    {
        // SAFETY: the attribution never exceeds `debt` (`capLent <= capTotal` bounds the share, the floor
        // zero-floors, the lendable cap only shrinks), so the inner subtraction holds
        free_ =
            uint256(token.pricingReserve).zeroFloorSub(uint256(token.totalBorrowed) + _posFront(token) - escrowSpill);
    }
}
