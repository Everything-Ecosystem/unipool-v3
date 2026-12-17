// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolBitmap } from "./UniPoolBitmap.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { MathUtils } from "./MathUtils.sol";
import { TickMath } from "./TickMath.sol";
import { BPS, PIPS } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "./UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./UniPoolPairExecVersions.sol";
import { UniPoolPairFees as Fees } from "./UniPoolPairFees.sol";
import { UniPoolPairFlip as Flip } from "./UniPoolPairFlip.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairOrderBatch as OrderBatch } from "./UniPoolPairOrderBatch.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairRepeg as Repeg } from "./UniPoolPairRepeg.sol";
import { UniPoolPairSlot as Slot } from "./UniPoolPairSlot.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairSwap as Swap } from "./UniPoolPairSwap.sol";
import { UniPoolPairSweep as Sweep } from "./UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Limit-order placement and the external tick fill for `UniPoolPair` (v3 execution layer).
/// @notice A limit order rests at a tick's static price `B` and is filled fee-free when the spot reaches it. Booking
/// is strict two-leg and BINARY per order: a LENT order's whole input earns supplier yield as supply shares, a
/// NON-LENT order is pure custody; `orderBalance` carries the ESCROWED principal (the raw deposit when non-lent,
/// the shares' floored image when lent), debited principal-exactly. The maker's exits (cancel — whole or sliced —
/// and collect) live in {UniPoolPairLimitOrderExit}.
/// @dev The lend budget is binary per order; non-lent-first sub-buckets (`execTick` / `execTickDead`) keep a lent
/// maker from ever being filled out of a non-lent maker's always-present escrow.
library UniPoolPairLimitOrder {
    using FixedPointMathLib for uint256;
    using MathUtils for uint128;
    using SafeERC20 for IERC20;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;
    using SafeCastLib for uint256;

    /// @notice One placement's working set (one memory pointer keeps every placement frame shallow, legacy codegen).
    /// @param inputIsToken0 Whether the order sells token0.
    /// @param tick The order's tick.
    /// @param isLent Whether the order opts into lending.
    /// @param offered The input offered, and pulled.
    /// @param rested The input escrowed: the shares' floored image when lent, else `offered`.
    /// @param shares The yield-leg supply shares (0 when not lent).
    /// @param priceB The tick's static price `B`.
    /// @param grid The pair's tick grid, read once per door.
    /// @param firstId The door's first order id.
    /// @param batches The details of the door's records, each booked order written into its entry.
    /// @param batch The detail the order last booked is written in.
    /// @param order The order last booked, as its entry holds it.
    struct Placement {
        bool inputIsToken0;
        int24 tick;
        bool isLent;
        uint128 offered;
        uint128 rested;
        uint256 shares;
        uint256 priceB;
        TickGrid grid;
        uint256 firstId;
        bytes[] batches;
        bytes batch;
        Order order;
    }

    /// @notice Places a limit order resting at `tick`'s static price `B`, pulling `inputAmount` from the caller.
    /// @param inputIsToken0 True to sell token0 (rests below spot); false to sell token1 (rests above spot).
    /// @param tick The tick whose static price `B` is the fixed execution price.
    /// @param inputAmount The input OFFERED (an upper bound on a LENT placement: see `inputAmount_`).
    /// @param isLent Opt into lending; all-or-nothing ({UniPoolPairLendBudgetExhausted} on a shortfall).
    /// @param owner The order's owner (0 = the caller): the pull is always from the caller.
    /// @return orderId_ The unique identifier for the new order.
    /// @return inputAmount_ The input actually RESTED (`<= inputAmount`; equal when not lent). The pull is always
    /// `inputAmount`; the difference is the forfeited sub-share remainder.
    /// @return batch_ The detail of the order's record: a batch of one.
    function placeOrder(bool inputIsToken0, int24 tick, uint128 inputAmount, bool isLent, address owner)
        external
        returns (uint256 orderId_, uint128 inputAmount_, bytes memory batch_)
    {
        Utils._requireNotPaused(Constants.PAUSE_PLACE_ORDER);
        // the unnamed owner is the caller; an order can only be GIVEN to its owner, so naming one needs no consent
        if (owner == address(0)) owner = msg.sender;
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        Placement memory p;
        (p.inputIsToken0, p.tick, p.offered, p.isLent) = (inputIsToken0, tick, inputAmount, isLent);
        p.grid = s.tickGrid;
        _precheck(s, p);
        // accrue interest into the index, THEN settle any pending liquidation (preamble parity): the input buys shares
        // at the CURRENT index (no dilution of resting suppliers, same rule as mint), the anti-crossed gate reads the
        // post-liquidation spot, and the lend-budget admission prices against the post-liquidation reserve / lent
        // aggregates.
        // parked fence, LENT ADMISSION ONLY: the budget and the capacity model's `CurveSnapshot` are both GROSS
        // `pricingReserve` functions, overstated by the pending write-down; a non-lent order consumes neither and
        // stays open. Checked inside the callee so no `LiquidationResult` local lands in this frame
        Liquidate.stabilizeEntryFenced(isLent);
        _gate(s, p, PriceEma._spotPriceWad(s));
        // pull the OFFER, escrow the IMAGE: ERC-4626 `deposit` semantics, the same trade
        // {UniPoolPairSupply.lendAssets} books. On a LENT order the `offered - rested` remainder becomes un-reserved
        // backing surplus: it funds other exits as cash, but no one owns it until the admin skim takes it out; a
        // NON-LENT order escrows its offer
        _pullExact((inputIsToken0 ? s.token0 : s.token1).tokenAddress, p.offered);
        p.firstId = s.nextOrderId;
        p.batches = OrderBatch._newAll(p.firstId, owner, 1);
        orderId_ = _commit(s, p, owner);
        inputAmount_ = p.rested;
        batch_ = p.batch;
        OrderBatch._store(s, batch_);
        State.emitSync();
    }

    /// @notice Places each entry as its single door would, in order, behind one entry preamble, re-run before each
    /// later entry when the first leaves a side parked or a multiplier reset pending.
    /// @param orders The entries: limit orders and liquidity-position deposits.
    /// @param owner The owner of every order and position (0 = the caller): the pulls are always from the caller.
    /// @return firstOrderId_ The id the batch's first order took; the batch's order ids are consecutive. A batch of
    /// deposits only takes no id: it returns the next unused one, and `batches_` is empty.
    /// @return batches_ The details of the orders' records, one per {UniPoolPairOrderBatch.MAX_ORDERS} orders in id
    /// order, each keyed by its first order's id.
    function placeOrders(OrderPlacement[] calldata orders, address owner)
        external
        returns (uint256 firstOrderId_, bytes[] memory batches_)
    {
        Utils._requireNotPaused(Constants.PAUSE_PLACE_ORDERS);
        require(orders.length != 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        if (owner == address(0)) owner = msg.sender;
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        Placement memory p;
        p.grid = s.tickGrid;
        (uint256 total0, uint256 total1) = _precheckAll(s, p, orders, owner);
        // the first entry's own preamble. Neither a placement nor a deposit moves anything a walk reads, so a
        // same-block re-run is idle unless this one left work behind (a parked side, a pending multiplier reset):
        // only then does each later entry re-run it, so every entry is admitted on the state its single door would see
        Liquidate.stabilizeEntryFenced(_fenced(orders[0]));
        bool rerun = !State._preambleSettled(s);
        _pullExact(s.token0.tokenAddress, total0);
        _pullExact(s.token1.tokenAddress, total1);
        firstOrderId_ = s.nextOrderId;
        (uint256 spent0, uint256 spent1) = _placeAll(s, p, orders, owner, rerun);
        unchecked {
            // SAFETY: an entry spends at most what `_precheckAll` summed for it: an order its offer, a deposit at most
            // its maxima
            total0 -= spent0;
            total1 -= spent1;
        }
        batches_ = p.batches;
        for (uint256 i; i < batches_.length; ++i) {
            OrderBatch._store(s, batches_[i]);
        }
        // what is left of the totals is the deposits' unused maxima, owed back to the payer
        if (total0 != 0) s.token0.tokenAddress.safeTransfer(msg.sender, total0);
        if (total1 != 0) s.token1.tokenAddress.safeTransfer(msg.sender, total1);
        State.emitSync();
    }

    /// @notice Books every entry in order, re-running the preamble per entry when the first left work behind.
    /// @param s The pair's main storage.
    /// @param p The working set, reloaded per order entry.
    /// @param orders The batch's entries.
    /// @param owner The owner of every order and position.
    /// @param rerun Whether each later entry re-runs its own preamble.
    /// @return spent0_ The token0 the entries took.
    /// @return spent1_ The token1 the entries took.
    function _placeAll(
        IUniPoolPairCore.Storage storage s,
        Placement memory p,
        OrderPlacement[] calldata orders,
        address owner,
        bool rerun
    ) private returns (uint256 spent0_, uint256 spent1_) {
        // one read serves every entry, deposits included: no booking writes the reserves, the price scale or the `D`
        // checkpoint the spot prices; only a preamble re-run can, and the spot is re-read after it
        uint256 spot = PriceEma._spotPriceWad(s);
        for (uint256 i; i < orders.length; ++i) {
            OrderPlacement calldata order = orders[i];
            if (rerun && i != 0) {
                Liquidate.stabilizeEntryFenced(_fenced(order));
                spot = PriceEma._spotPriceWad(s);
            }
            (uint256 entry0, uint256 entry1) = _placeEntry(s, p, order, owner, spot);
            spent0_ += entry0;
            spent1_ += entry1;
        }
    }

    /// @notice Books one batch entry as its single door would, on the batch's preamble and pull.
    /// @param s The pair's main storage.
    /// @param p The working set, reloaded for an order entry.
    /// @param order The entry.
    /// @param owner The owner of the order or position.
    /// @param spot The raw spot the entry's gates read: an order's anti-crossed gate, a deposit's.
    /// @return spent0_ The token0 the entry took.
    /// @return spent1_ The token1 the entry took.
    function _placeEntry(
        IUniPoolPairCore.Storage storage s,
        Placement memory p,
        OrderPlacement calldata order,
        address owner,
        uint256 spot
    ) private returns (uint256 spent0_, uint256 spent1_) {
        if (order.isLiquidity) {
            return Flip.depositInBatch(order.tick, order.amount0Max, order.amount1Max, order.minShares, owner, spot);
        }
        _load(p, order);
        _gate(s, p, spot);
        _commit(s, p, owner);
        if (p.inputIsToken0) spent0_ = p.offered;
        else spent1_ = p.offered;
    }

    /// @notice Every entry's pre-preamble checks, what the batch pulls per token, and the detail its orders fill.
    /// @param s The pair's main storage.
    /// @param p The working set, reloaded per order entry; its `batches` sized for the batch's orders.
    /// @param orders The batch's entries.
    /// @param owner The owner of every order.
    /// @return total0_ The token0 offers and maxima summed.
    /// @return total1_ The token1 offers and maxima summed.
    function _precheckAll(
        IUniPoolPairCore.Storage storage s,
        Placement memory p,
        OrderPlacement[] calldata orders,
        address owner
    ) private view returns (uint256 total0_, uint256 total1_) {
        uint256 count;
        bool depositChecked;
        for (uint256 i; i < orders.length; ++i) {
            OrderPlacement calldata order = orders[i];
            if (order.isLiquidity) {
                if (!depositChecked) {
                    Utils._requireNotPaused(Constants.PAUSE_PLACE_LIQUIDITY);
                    depositChecked = true;
                }
                total0_ += order.amount0Max;
                total1_ += order.amount1Max;
            } else {
                if (count++ == 0) Utils._requireNotPaused(Constants.PAUSE_PLACE_ORDER);
                _load(p, order);
                _precheck(s, p);
                if (p.inputIsToken0) total0_ += p.offered;
                else total1_ += p.offered;
            }
        }
        p.firstId = s.nextOrderId;
        p.batches = OrderBatch._newAll(p.firstId, owner, count);
    }

    /// @param order A batch entry.
    /// @return fenced_ Whether its preamble refuses a parked side: a LENT order's, as {placeOrder}'s.
    function _fenced(OrderPlacement calldata order) private pure returns (bool fenced_) {
        fenced_ = !order.isLiquidity && order.isLent;
    }

    /// @param p The working set to load.
    /// @param order The batch entry loaded into it.
    function _load(Placement memory p, OrderPlacement calldata order) private pure {
        p.inputIsToken0 = order.inputIsToken0;
        p.tick = order.tick;
        p.offered = order.inputAmount;
        p.isLent = order.isLent;
    }

    /// @notice The checks that need no preamble: amount, tick domain, minimum.
    /// @param s The pair's main storage.
    /// @param p The placement's working set.
    function _precheck(IUniPoolPairCore.Storage storage s, Placement memory p) private view {
        require(p.offered > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        // ONE tick domain for every stored tick, orders and borrow liquidation ticks alike: the grid's
        // `[minTick, maxTick)`, the domain {Ticks._calcTickRangeBounds} enforces. The ceiling is not an order tick: no
        // `[lower, upper)` band contains it, the range depth telescopes to a price `TickMath` cannot produce above it,
        // and {_calcTickAtPrice}'s saturating `maxTick` sentinel ("nothing storable above here") stays exact
        require(TickMath._storable(p.tick, p.grid), IUniPoolPairCore.UniPoolPairInvalidTick());
        // anti dust-grief: per-token RAW native-unit floor (see {IUniPoolPairCore.Storage.minTokenAmount0})
        require(p.offered >= _minTokenAmount(s, p.inputIsToken0), IUniPoolPairCore.UniPoolPairOrderBelowMinimum());
    }

    /// @notice The post-preamble gates: lent quantization, zero proceeds, anti-crossed, per-tick lent capacity.
    /// @param s The pair's main storage.
    /// @param p The placement's working set (`rested`, `shares` and `priceB` resolved here).
    /// @param spot The raw spot the anti-crossed gate reads.
    function _gate(IUniPoolPairCore.Storage storage s, Placement memory p, uint256 spot) private view {
        TokenStorage storage inputSide = p.inputIsToken0 ? s.token0 : s.token1;
        p.rested = p.offered;
        p.shares = 0;
        if (p.isLent) {
            // SHARE-EXACT LENT ADMISSION: `_toShares` floors, so an offer that is not a multiple of the share quantum
            // would credit `orderBalance`/`lentOrderTotal` with raw the shares cannot redeem — the fill path values
            // the lent leg at `toUnderlying(shares, L)`, so that wedge is never fillable and outlives the order when
            // the bucket mass-closes. Quantize the offer DOWN to its exact share image and escrow only that; the PULL
            // still takes the whole offer, so the maker forfeits the sub-quantum remainder (bounded by one share
            // price, exactly as a `lend` of the same amount would) rather than escrowing an unbacked one. The shares
            // resolved here are the ONE canonical basis: nothing downstream re-derives them from the principal
            p.shares = SupplyIndex._toShares(p.offered, inputSide.supplyIndex);
            // a LENT order whose yield leg mints zero shares would rest unfillable (the sweep depth reads shares,
            // not the raw-principal norm) yet debit its full principal on cancel — reject like the output-zero gate
            require(p.shares != 0, IUniPoolPairCore.UniPoolPairOrderSharesZero());
            p.rested = SupplyIndex._toUnderlying(p.shares, inputSide.supplyIndex).toUint128();
            // the floor above can drop a maker who offered EXACTLY the floor below it: re-gate on the escrowed amount
            require(p.rested >= _minTokenAmount(s, p.inputIsToken0), IUniPoolPairCore.UniPoolPairOrderBelowMinimum());
        }
        p.priceB = TickMath._calcPriceAtTick(p.tick, p.grid);
        // zero-proceeds gate: the ESCROWED input must convert to a nonzero raw output at `B` — the SAME
        // precision-aware fee-free floor a fill credits the maker ({UniPoolPairSweep._outToIn}); a sub-output-quantum
        // order would rest unfillable. It runs AFTER the lent quantization above, on the amount actually escrowed:
        // gating the pre-quantization OFFER would admit an order whose share image converts to zero and rests
        // unfillable, which is the exact state this gate exists to reject (the minimum re-gate above is the same rule)
        require(
            Sweep._outToIn(p.inputIsToken0, p.rested, p.priceB, s.precision0, s.precision1) != 0,
            IUniPoolPairCore.UniPoolPairOrderOutputZero()
        );
        // anti-crossed (strict): `B` must be strictly on the RESTING side of the raw spot on the CACHED `D`
        // ({UniPoolPairPriceEma._spotPriceWad}; the sweep's stale test re-solves `D`, so the two can disagree while
        // the checkpoint lags the reserves) — the exact `B == spot` boundary is already stale under the sweep's
        // zero-length-segment rule, so it reverts too
        require(!_isTraversedAt(p.inputIsToken0, p.priceB, spot), IUniPoolPairCore.UniPoolPairOrderWouldCross());
        // the PER-TICK LENT-ORDER CAPACITY gate ({ICapacityModel}, placement-only): a new wall of yield-earning
        // escrow is admitted only within the curve depth backing its tick, net of the resting walls' placement
        // principal; their yield and a later LP burn can carry a resting tick past it. It runs BEFORE the
        // lend-budget envelope in {_commit}; the two bind independently, so only revert precedence differs. No exit
        // path ever consults the model: a resting order is never re-gated, so a tick whose depth shrank under the
        // maker can never block a fill, cancel or collect. Non-lent placement is never gated at all
        if (p.isLent) {
            Availability.requireLentOrderCapacity(p.inputIsToken0, p.tick, p.rested, p.grid);
        }
    }

    /// @notice Pulls exactly `amount` of `token` from the caller (fee-on-transfer guard); 0 pulls nothing.
    /// @param token The token pulled.
    /// @param amount The amount the pair must receive.
    function _pullExact(IERC20 token, uint256 amount) private {
        if (amount == 0) return;
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        require(Utils._receivedExactly(token, before, amount), IUniPoolPairCore.UniPoolPairInsufficientPayment());
    }

    /// @notice Books one gated placement: budget, ledgers, sub-bucket, bitmap, record, events.
    /// @param s The pair's main storage.
    /// @param p The gated placement's working set.
    /// @param owner The order's owner.
    /// @return orderId_ The new order's id.
    function _commit(IUniPoolPairCore.Storage storage s, Placement memory p, address owner)
        private
        returns (uint256 orderId_)
    {
        TokenStorage storage inputSide = p.inputIsToken0 ? s.token0 : s.token1;
        // BINARY LEND-FACTOR ADMISSION (per-token opt-in, ALL-OR-NOTHING against the ONE shared budget
        // `lendFactorBps·pricingReserve/BPS` covering order escrow, loan collateral AND standalone supply): a LENT
        // order books 100% of its input as yield-earning supply shares and occupies the budget by its placement-time
        // underlying; a non-lent order books 0 shares (pure custody). An opt-in the budget cannot admit in FULL
        // REVERTS ({UniPoolPairLendBudgetExhausted}) — no silent non-lent placement. `orderBalance` tracks the
        // ESCROWED amount, so the burn's escrow reservation ({UniPoolPairClaim._escrowExitPayoutBase}) excludes all
        // of it; on a LENT order the forfeited remainder is un-reserved surplus no ledger claims: exits may spend it
        // as cash, and no one owns it until the skim
        if (p.isLent) {
            uint256 lendBudget = uint256(inputSide.lendFactorBps).fullMulDiv(inputSide.pricingReserve, BPS);
            require(
                uint256(inputSide.lentOrderTotal) + inputSide.lentCollatTotal + inputSide.supplyBalance + p.rested
                    <= lendBudget,
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted()
            );
            inputSide.lentOrderTotal += p.rested;
            inputSide.totalSupplyShares += p.shares.toUint160();
            State._tagSharesSync(p.inputIsToken0);
        }
        inputSide.orderBalance += p.rested;

        // non-lent-first: each tick has TWO sub-buckets — lent (`execTick`) and non-lent (`execTickDead`) — so the
        // sweep never fills a lent maker out of a non-lent maker's always-present escrow. The order books ONLY its own
        // leg's norms; `entryFactor` snapshots the sub-bucket factor so fills that predate the order don't dilute it
        (uint232 version, uint8 tag) = ExecVersions._read(inputSide, p.tick, p.isLent);
        uint56 bucketVersion = SafeCastLib.toUint56(version);
        ExecBucket storage bucket = p.isLent
            ? inputSide.execTick[Ticks._calcTickId(p.tick, bucketVersion)]
            : inputSide.execTickDead[Ticks._calcTickId(p.tick, bucketVersion)];
        uint256 entryFactor = bucket.remainingFactor;
        // composite membership: a dead sub-bucket whose members all left can still hold the flip cell's POT resting
        // — re-opening its factor at RAY would revalue the pot's norm into phantom resting, so the pot blocks the
        // fresh-open reset exactly like a live `count`; a tag without the pot bit proves it zero (always on a lent one)
        if (tag & (ExecMath.SLOT_FRESH | ExecMath.SLOT_DRAINED) == ExecMath.SLOT_FRESH) {
            // a FRESH pot slot (never a lent one) holds its factor, scale and custody on its tag: the join writes them
            entryFactor = ExecMath._fullFactor();
            (bucket.remainingFactor, bucket.scale) = (entryFactor.toUint128(), 0);
            Slot._writeFreshCustody(bucket, 0);
        } else if (bucket.count == 0 && (tag & ExecMath.SLOT_POT == 0 || bucket.potNorm == 0)) {
            // fresh sub-bucket: (re)open at RAY — `remainingFactor` may be a stale zero (never opened, or a prior
            // mass-fill's version bump landed this version on a zeroed slot)
            entryFactor = ExecMath._fullFactor();
            bucket.remainingFactor = entryFactor.toUint128();
        }
        // a drained slot reopens as a fresh version opens: every stale word it kept is overwritten, never joined (its
        // outputOwed left the drain at 0, its custody word stale)
        bool drained = tag & ExecMath.SLOT_DRAINED != 0;
        if (drained) {
            entryFactor = ExecMath._fullFactor();
            (bucket.remainingFactor, bucket.scale) = (entryFactor.toUint128(), 0);
            bucket.potNorm = 0;
        }
        // invariant backstop (never fires): {UniPoolPairSweep._computeWallFill}'s factor-domain clamp and the
        // rescale behind it ({UniPoolPairClaim.rescaleBucket}) keep every live factor in [RESCALE_FLOOR, RAY], so a
        // below-floor factor cannot arise from fills; the gate stays as defense-in-depth against a state where
        // {ExecMath._applyFill}'s rounded-zero path could mass-close this order for dust (poisoned-tick attack)
        require(entryFactor >= ExecMath.MIN_ENTRY_FACTOR, IUniPoolPairCore.UniPoolPairOrderTickExhausted());
        // the sub-bucket's `filledYieldValue` slot mirrors its raw custody (the escrowed principal, both legs), so
        // the last exit or a whole consume can release the sub-unit residue no member can claim. BINARY split: the
        // share quantization makes the lent yield principal EXACTLY `rested` (dead leg exactly 0), so the whole order
        // lands on ONE leg — a non-lent order has no shares to book
        Slot._join(
            bucket, p.isLent, drained, p.rested, ExecMath._normalize(p.isLent ? p.shares : p.rested, entryFactor)
        );
        if (p.isLent) {
            // the EXACT ledger tracks the shares themselves, never their normalized image
            bucket.restingShares += p.shares;
            bucket.orderYieldPrincipalNorm += ExecMath._normalize(p.rested, entryFactor);
            if (tag == 0) ExecVersions._setTag(inputSide, p.tick, true, ExecMath.SLOT_OPEN);
        } else if (tag & ExecMath.SLOT_OPEN == 0) {
            ExecVersions._setTag(inputSide, p.tick, false, ExecMath.SLOT_OPEN);
        } else if (tag & ExecMath.SLOT_FRESH != 0) {
            ExecVersions._setTag(inputSide, p.tick, false, tag ^ ExecMath.SLOT_FRESH);
        }
        bucket.count += 1;

        // the token side encodes the fill direction, so one exec bitmap per side suffices (same tick→index mapping
        // as the loan grid)
        inputSide.execBitmap.set(Utils._calcBitmapIndex(p.tick));

        // assign the order id (`nextOrderId` is seeded to 1 at initialization so id 0 is never an order, and
        // advanced AFTER the read like `nextLoanId`) and write it into its entry of the door's detail
        orderId_ = s.nextOrderId;
        s.nextOrderId = orderId_ + 1;
        _writeOrder(p, orderId_, owner, bucketVersion, entryFactor, bucket, tag == 0);

        _emitOrderPlaced(inputSide, bucket, p, orderId_, tag & ExecMath.SLOT_POT != 0);
    }

    /// @notice Writes a new order into its entry of the door's details.
    /// @param p The booked placement's working set: its `order` takes the order, its `batch` the detail written.
    /// @param orderId The order's id.
    /// @param owner The order's owner.
    /// @param bucketVersion The joined sub-bucket's version.
    /// @param entryFactor The factor the order joined at.
    /// @param bucket The joined sub-bucket: its scale is the order's norm units, its accumulator its reward-debt basis.
    /// @param untagged Whether the sub-bucket's tag was 0 before the join.
    function _writeOrder(
        Placement memory p,
        uint256 orderId,
        address owner,
        uint56 bucketVersion,
        uint256 entryFactor,
        ExecBucket storage bucket,
        bool untagged
    ) private view {
        Order memory order = p.order;
        order.owner = owner;
        order.tick = p.tick;
        order.inputIsToken0 = p.inputIsToken0;
        order.isLent = p.isLent;
        order.bucketVersion = bucketVersion;
        // the raw principal that entered `orderBalance` (principal-exact booking basis)
        order.inputAmount = p.rested;
        order.entryFactor = entryFactor.toUint96();
        order.entryScale = uint256(bucket.scale).toUint32();
        // YIELD-LEG shares only (two-leg booking)
        order.inputShares = p.shares.toUint128();
        // an untagged slot registered nothing at its version: no fill advanced its accumulator, so it is zero unread
        order.yieldAccEntry = untagged ? 0 : Slot._acc(bucket, p.isLent);
        uint256 placed = orderId - p.firstId;
        p.batch = p.batches[placed / OrderBatch.MAX_ORDERS];
        OrderBatch._set(p.batch, placed % OrderBatch.MAX_ORDERS, order);
    }

    /// @notice Emits {IUniPoolPairCore.OrderPlaced}: the order's entry and the sub-bucket fields the join wrote.
    /// @param inputSide Storage pointer to the maker input side.
    /// @param bucket The joined sub-bucket.
    /// @param p The booked placement's working set.
    /// @param orderId The placed order id.
    /// @param hasPot Whether the sub-bucket's tag carries the pot bit.
    function _emitOrderPlaced(
        TokenStorage storage inputSide,
        ExecBucket storage bucket,
        Placement memory p,
        uint256 orderId,
        bool hasPot
    ) private {
        Order memory order = p.order;
        OrderPlacedData memory d;
        d.inputIsToken0 = p.inputIsToken0;
        d.isLent = p.isLent;
        d.bucketTickId = Ticks._calcTickId(p.tick, order.bucketVersion);
        d.priceB = p.priceB;
        d.inputAmount = p.rested;
        d.inputShares = p.shares;
        d.entryFactor = order.entryFactor;
        d.entryScale = order.entryScale;
        d.yieldAccEntry = order.yieldAccEntry;
        d.batchKey = OrderBatch._key(p.batch);
        d.orderBalanceAfter = inputSide.orderBalance;
        d.lentOrderTotalAfter = inputSide.lentOrderTotal;
        d.remainingFactor = bucket.remainingFactor;
        d.count = bucket.count;
        // a placement writes ONE leg: the other leg's fields stay 0 and are not read
        Slot._placedData(bucket, p.isLent, hasPot, d);
        if (p.isLent) {
            d.restingShares = bucket.restingShares;
            d.orderYieldPrincipalNorm = bucket.orderYieldPrincipalNorm;
        }
        emit IUniPoolPairCore.OrderPlaced(order.owner, orderId, d);
    }

    /// @notice Fills the order wall at `params.tick` at its static `B` with caller assets, under the spread guard.
    /// @param params The fill parameters ({FillTickParams}).
    /// @return amountOut_ The OUT-token amount delivered to `params.to` (the filled maker input).
    /// @return amountInUsed_ The gross IN-token amount pulled from the caller (`<= params.amountIn`).
    function fillTick(FillTickParams calldata params) external returns (uint128 amountOut_, uint128 amountInUsed_) {
        (amountOut_, amountInUsed_) = _fill(params);
        State.emitSync();
    }

    /// @notice Fills each wall in order as {fillTick} would, each offered what the earlier fills left of `amountIn`.
    /// @param isToken0Out Whether token0 is the OUT token of every fill.
    /// @param amountIn The maximum GROSS input offered to the first fill.
    /// @param fills The walls in fill order, each with its own output floor.
    /// @param to The recipient of every fill's output.
    /// @return amountOut_ The OUT-token amount delivered to `to` by all the fills.
    /// @return amountInUsed_ The gross IN-token amount pulled from the caller by all the fills (`<= amountIn`).
    function fillTicks(bool isToken0Out, uint128 amountIn, TickFill[] calldata fills, address to)
        external
        returns (uint256 amountOut_, uint128 amountInUsed_)
    {
        require(fills.length != 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        FillTickParams memory params;
        (params.isToken0Out, params.to) = (isToken0Out, to);
        for (uint256 i; i < fills.length; ++i) {
            (params.tick, params.amountOut) = (fills[i].tick, fills[i].amountOut);
            params.amountIn = amountIn - amountInUsed_;
            (uint128 out, uint128 used) = _fill(params);
            amountOut_ += out;
            amountInUsed_ += used;
        }
        State.emitSync();
    }

    /// @notice {fillTick}'s body: every gate, the fill, the fee, both transfers and {IUniPoolPairCore.TickFilled}.
    /// @param params The fill parameters ({FillTickParams}).
    /// @return amountOut_ The OUT-token amount delivered to `params.to` (the filled maker input).
    /// @return amountInUsed_ The gross IN-token amount pulled from the caller (`<= params.amountIn`).
    function _fill(FillTickParams memory params) private returns (uint128 amountOut_, uint128 amountInUsed_) {
        Utils._requireNotPaused(Constants.PAUSE_FILL_TICK);
        require(params.amountIn > 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        Liquidate.stabilizeEntry(); // settle the liquidation backlog first

        // same fee as {UniPoolPairSwap.swap}: {UniPoolPairFees.fillFeeSnapshot} on the same pre-state and the OFFERED
        // gross (charged on the whole input — blind to routing); {UniPoolPairSweep.fillAtTick} is the exact
        // swap-sweep per-tick fill, so an external fill is indistinguishable from a swap-driven one; a
        // lent-and-borrowed-out remainder stays resting. The snapshot is taken HERE, before the sweep: the fill
        // moves `lentOrderTotal`/`frontedYield` and therefore the OUT side's utilization surcharge, so re-reading
        // it after would charge a rate {UniPoolPairState.quoteFillTick}'s view twin cannot see
        (uint24 totalSwapFeePips, Fees.FillFeeSnapshot memory feeSnapshot) =
            Fees.fillFeeSnapshot(s, params.isToken0Out, params.amountIn);
        uint256 net = uint256(params.amountIn) * (PIPS - totalSwapFeePips) / PIPS;
        // the STATIC MID rate `s.lpSwapFeePips` drives the maker-fee split, NOT the offered
        // `totalSwapFeePips−protocolSwapFeePips`: on a PARTIAL fill {_applyFillFee} earns `lpFee` at the CHARGED rate
        // ({UniPoolPairFees.fillChargedGross}
        // re-resolves the dynamic fee on the smaller `netUsed`, always >= lpSwapFeePips), so pinning the maker fee to
        // the mid keeps it <= lpFee
        (uint256 takerOut, uint256 netUsed, uint256 makerFeeReserved) =
            Sweep.fillAtTick(s, params.isToken0Out, params.tick, net, s.lpSwapFeePips);

        amountOut_ = takerOut.toUint128();
        // zero-output gate + the caller's slippage/availability floor ({UniPoolPairSwap.swap}'s gate shape)
        require(amountOut_ > 0 && amountOut_ >= params.amountOut, IUniPoolPairCore.UniPoolPairInsufficientOutput());

        // full use pays the offered gross ({UniPoolPairSwap.swap} parity: the offered dx IS the paid dx, rate
        // un-shoppable); a partial re-resolves the dynamic rate on the CHARGED gross — rating the un-paid offer
        // would let a filler rate-shop the imbalance fee by oversizing amountIn; clamped, never charged more
        // than offered
        amountInUsed_ = netUsed == net
            ? params.amountIn
            : Fees.fillChargedGross(feeSnapshot, params.isToken0Out, netUsed, totalSwapFeePips, params.amountIn);

        _settleTickFill(s, params, amountOut_, amountInUsed_, netUsed, makerFeeReserved);
    }

    /// @notice The fee/guard/transfer/event tail of {fillTick}; its own frame keeps the entry off stack-too-deep.
    /// @param s The pair's main storage.
    /// @param params The fill parameters ({FillTickParams}).
    /// @param amountOut The OUT-token amount delivered to `params.to`.
    /// @param amountInUsed The gross IN-token amount pulled from the caller.
    /// @param netUsed The NET IN-token amount the wall consumed (the fills' flow, `>= Σ makerOutput`).
    /// @param makerFeeReserved The LP-fee share the sweep redirected to the filled makers (into `fillClaimsOwed` or
    /// the flip cell; the reserve grows by `lpFee − makerFeeReserved`).
    function _settleTickFill(
        IUniPoolPairCore.Storage storage s,
        FillTickParams memory params,
        uint128 amountOut,
        uint128 amountInUsed,
        uint256 netUsed,
        uint256 makerFeeReserved
    ) private {
        (TokenStorage storage tokenOut, TokenStorage storage tokenIn) =
            params.isToken0Out ? (s.token0, s.token1) : (s.token1, s.token0);
        Swap.SwapData memory data;
        (data.tokenOut, data.tokenIn) = (tokenOut.tokenAddress, tokenIn.tokenAddress);
        require(params.to != address(0), IUniPoolPairCore.UniPoolPairInvalidTo());

        _applyFillFee(s, params.isToken0Out, tokenIn, tokenOut, amountInUsed, netUsed, makerFeeReserved);

        data.tokenOut.safeTransfer(params.to, amountOut);

        uint256 balanceBefore = data.tokenIn.balanceOf(address(this));
        data.tokenIn.safeTransferFrom(msg.sender, address(this), amountInUsed);
        uint256 balanceAfter = data.tokenIn.balanceOf(address(this));
        // inline twin of {UniPoolPairUtils._receivedExactly}: the helper's frame costs this library its last
        // EIP-170 bytes
        unchecked {
            // SAFETY: `balanceAfter >= balanceBefore` guards the subtraction
            require(
                balanceAfter >= balanceBefore && balanceAfter - balanceBefore == amountInUsed,
                IUniPoolPairCore.UniPoolPairInsufficientInput()
            );
        }

        emit IUniPoolPairCore.TickFilled(
            msg.sender, params.isToken0Out, params.tick, amountInUsed, amountOut, params.to
        );
    }

    /// @notice Applies an external tick-fill's fee to the curve: {UniPoolPairSwap._applyFeesAndResidual}'s shape,
    /// zero residual.
    /// @param s The pair's main storage.
    /// @param isToken0Out Whether token0 is the filler's OUT token (the spread guard's lagged anchor).
    /// @param tokenIn The filler's IN token side (the maker OUTPUT side).
    /// @param tokenOut The filler's OUT token side (the maker INPUT side).
    /// @param grossUsed The gross IN-token amount charged to the filler.
    /// @param netUsed The NET IN-token amount the wall consumed (the fills' flow, `>= Σ makerOutput`).
    /// @param makerFeeReserved The LP-fee share the sweep redirected to the filled makers (already booked into
    /// `fillClaimsOwed` or the flip cell); only the complement `lpFee − makerFeeReserved` grows the reserve.
    function _applyFillFee(
        IUniPoolPairCore.Storage storage s,
        bool isToken0Out,
        TokenStorage storage tokenIn,
        TokenStorage storage tokenOut,
        uint128 grossUsed,
        uint256 netUsed,
        uint256 makerFeeReserved
    ) private {
        // protocolFee floored ({UniPoolPairSwap.swap} parity); lpFee absorbs the floor dust — rounds in the pool's
        // favour
        uint128 protocolFee = grossUsed.mulDivUnchecked(s.protocolSwapFeePips, PIPS);
        // no-underflow + safe cast: grossUsed − netUsed >= protocolFee (grossUsed is _grossUp at a rate >=
        // protocolSwapFeePips, or the amountIn clamp with netUsed <= amountIn·(PIPS − offeredRate)/PIPS) and
        // lpFee <= grossUsed, a uint128
        uint128 lpFee = (uint256(grossUsed) - protocolFee - netUsed).toUint128();
        // the sweep booked the makers' share into `fillClaimsOwed` or the flip cell; only the complement grows the
        // reserve.
        // `makerFeeReserved <= lpFee` by construction: the sweep pins the maker fee to the STATIC MID rate
        // `lpSwapFeePips` ({fillTick} passes `s.lpSwapFeePips`), and the retained `lpFee` here is earned at the CHARGED
        // LP rate, which the
        // dynamic fee never drops below `lpSwapFeePips` (mid is the band floor) — so the mid-rate maker fee on
        // `netUsed`
        // is always <= the >= mid-rate lpFee on `netUsed`. The checked subtraction never underflows
        uint128 lpFeeToReserve = (uint256(lpFee) - makerFeeReserved).toUint128();

        // heal-only fee gate ({UniPoolPairSwap._tweakPriceGated}'s wall-harvest twin): a fill is a pure wall
        // harvest, its retained lpFee is the ONLY curve move, and {UniPoolPairRepeg.tweakPrice} below never
        // enforces priceability — so snapshot it BEFORE the fee commit and refuse a fee that would tip a
        // priceable curve out of the solve domain. A fill on an already-unpriceable curve is not fenced (the
        // wall prices independently of the curve). Delegatecalled probe: inlining the Newton solve here blows
        // the lib's EIP-170 budget
        bool preOk = lpFeeToReserve != 0 && Fees.committedPriceable();
        // fee-to-dust, {UniPoolPairSwap._commitInLeg}'s twin: on an already-unpriceable curve the fee skips
        // the reserve (it would credit an impaired side) and lands off-curve via {Swap._mirrorSwapShares}
        if (preOk) {
            tokenIn.pricingReserve = tokenIn.pricingReserve + lpFeeToReserve;
        }
        // standing fold-domain bound on the fee-grown reserve ({UniPoolPairUtils._collateralFoldWithinDomain})
        require(
            Utils._collateralFoldWithinDomain(s, s.priceScale), IUniPoolPairCore.UniPoolPairCollateralReserveOverflow()
        );
        if (protocolFee != 0) {
            State._creditProtocolFee(tokenIn, protocolFee);
            State._tagSync(State.SYNC_FEE);
        }
        // mirror the RETAINED fee inflow into the supply/claim ledger (zero out-side delta — no reserve outflow;
        // the makers' share sits in `fillClaimsOwed` or the flip cell, outside the reserve/wedge)
        Swap._mirrorSwapShares(tokenIn, tokenOut, lpFeeToReserve, 0);
        State._tagSharesSyncFor(tokenIn);
        // spread guard ({UniPoolPairSwap.swap} parity) inside, on the spot the fee inflow and any repeg committed: it
        // refuses only a priceable commit, which the require below admits
        bool priceable = Repeg.tweakPriceGuarded(s, isToken0Out);
        require(!preOk || priceable, IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable());
        // `priceable` is exactly "the curve groups moved": the skip returns before its first write, and a fill
        // that survives it (`!preOk`) withheld its reserve credit
        if (priceable) State._tagSync(State.SYNC_RESERVE | State.SYNC_ORACLE);
    }

    /// @param s The pair's main storage.
    /// @param inputIsToken0 Whether the order sells token0.
    /// @return min_ That side's RAW native-unit minimum position size.
    function _minTokenAmount(IUniPoolPairCore.Storage storage s, bool inputIsToken0)
        internal
        view
        returns (uint128 min_)
    {
        min_ = inputIsToken0 ? s.minTokenAmount0 : s.minTokenAmount1;
    }

    /// @notice Whether a wall's static `B` (WAD, coin0/coin1) is on the traversed (stale) side of the raw spot —
    /// inclusive at `B == spot`, where the curve segment to `B` has zero length (the sweep's stale boundary).
    /// @param inputIsToken0 Whether the wall sells token0 (true) or token1 (false).
    /// @param b The wall's static price `B` (WAD, coin0/coin1).
    /// @param spot The current raw spot (WAD, coin0/coin1).
    /// @return traversed_ True iff the spot is at-or-past `B` in the wall's fill direction.
    function _isTraversedAt(bool inputIsToken0, uint256 b, uint256 spot) internal pure returns (bool traversed_) {
        // the direction model ({UniPoolPairSweep}'s header): a token0-sell wall rests BELOW spot and is traversed
        // iff B >= spot, a token1-sell wall rests ABOVE and is traversed iff B <= spot — exactly
        // {UniPoolPairSweep._runFillLoop}'s stale classification. internal (not private) so
        // {UniPoolPairAvailability.previewAvailableLentOrder} zeroes exactly the ticks this gate refuses, and the
        // boundary unit test can pin the inclusive B == spot semantics
        traversed_ = inputIsToken0 ? b >= spot : b <= spot;
    }
}
