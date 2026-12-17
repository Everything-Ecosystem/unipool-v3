// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { ExecBucket, Order, TickId, TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as AvailabilityLib } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairClaim as ClaimLib } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairEffectiveState as EffState } from "../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairExecVersions as ExecVersions } from "../../src/libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairLimitOrder as LimitOrderLib } from "../../src/libraries/UniPoolPairLimitOrder.sol";
import { UniPoolPairLimitOrderExit as LimitOrderExitLib } from "../../src/libraries/UniPoolPairLimitOrderExit.sol";
import { UniPoolPairOrderBatch as OrderBatch } from "../../src/libraries/UniPoolPairOrderBatch.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairSlot as Slot } from "../../src/libraries/UniPoolPairSlot.sol";
import { UniPoolPairState as StateLib } from "../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndexLib } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

/// @notice A snapshot of one token side's supply/order ledger, read straight out of the pair's namespaced storage.
struct Ledger {
    uint128 pricingReserve;
    uint128 reserveShares;
    uint128 reserveDust;
    uint128 collateralBalance;
    uint128 orderBalance;
    uint128 protocolFeesAccumulated;
    uint256 fillClaimsOwed;
    uint256 supplyIndex;
    uint256 totalSupplyShares;
    uint256 totalBorrowed;
    uint256 scaledBorrow;
    uint256 interestMultiplier;
    uint24 protocolInterestFeePips;
    uint128 lentOrderTotal;
    uint128 lentCollatTotal;
    uint128 supplyBalance;
    uint128 frontedYield;
    uint128 unrealizedInterestCut;
    uint96 reserveDustFraction;
    uint72 interestCutFraction;
}

/// @title Fill harness: `UniPoolPair` + raw two-ledger/order/spot windows + a pure `getAmountOut` preview on the live
/// reserves (the pure-curve control for the fee-free-fill assertions). View getters only ⇒ deploy-compatible.
contract UniPoolPairFillHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function extSetBand(uint256 priceBuy, uint256 priceSell) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.priceBuy, s.priceSell) = (priceBuy, priceSell);
    }

    function ledger0() external view returns (Ledger memory l) {
        l = _read(Utils._getMainStorage().token0);
    }

    function ledger1() external view returns (Ledger memory l) {
        l = _read(Utils._getMainStorage().token1);
    }

    function loanPresence(bool isToken0) external view returns (int24 lowestTick_, int24 lowestSetTick_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        lowestTick_ = t.lowestTick;
        lowestSetTick_ = StateLib._findLowestTick(t.tickBitmap, TickMath._minTick(s.tickGrid), s.tickGrid);
    }

    function _read(TokenStorage storage t) private view returns (Ledger memory l) {
        l = Ledger({
            pricingReserve: t.pricingReserve,
            reserveShares: t.reserveShares,
            reserveDust: t.reserveDust,
            collateralBalance: t.collateralBalance,
            orderBalance: t.orderBalance,
            protocolFeesAccumulated: t.protocolFeesAccumulated,
            fillClaimsOwed: t.fillClaimsOwed,
            supplyIndex: t.supplyIndex,
            totalSupplyShares: t.totalSupplyShares,
            totalBorrowed: t.totalBorrowed,
            scaledBorrow: t.scaledBorrow,
            interestMultiplier: t.interestMultiplier,
            protocolInterestFeePips: t.protocolInterestFeePips,
            lentOrderTotal: t.lentOrderTotal,
            lentCollatTotal: t.lentCollatTotal,
            supplyBalance: t.supplyBalance,
            frontedYield: t.frontedYield > 0 ? uint128(t.frontedYield) : 0,
            unrealizedInterestCut: t.unrealizedInterestCut,
            reserveDustFraction: t.reserveDustFraction,
            interestCutFraction: t.interestCutFraction
        });
    }

    /// @dev Live spot (WAD, coin0/coin1).
    function spotWad() external view returns (uint256) {
        return PriceEma._spotPriceWad(Utils._getMainStorage());
    }

    /// @dev Live marginal spot in the band's `get_p · priceScale` orientation (WAD, rounded up, `D` re-solved) — the
    /// quantity the lending band tracks and prices borrows/liquidations against ({UniPoolPairPriceEma.spotWad}),
    /// NOT the raw reserve ratio (they diverge off-peg). Lets a test drive the loan to the exact liquidation basis.
    function spotWadUp() external view returns (uint256) {
        return PriceEma.spotWad(Utils._getMainStorage(), true);
    }

    /// @dev The repeg engine's oracle state (WAD, coin0/coin1): the EMA the repeg chases, the last recorded post-op
    /// spot (its zero-order-hold target), and the EMA's last-update timestamp. No production getter exposes these
    /// ({UniPoolPairRepeg} is the only consumer); the repeg re-anchor tests read `lastPrices` straight from storage.
    function repegOracle() external view returns (uint256 priceOracle_, uint256 lastPrices_, uint256 priceTimestamp_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (priceOracle_, lastPrices_, priceTimestamp_) = (s.priceOracle, s.lastPrices, s.priceTimestamp);
    }

    function lastStepTimestamp() external view returns (uint256 lastStepTimestamp_) {
        lastStepTimestamp_ = Utils._getMainStorage().lastStepTimestamp;
    }

    /// @dev The CONTRACT's order-escrow payout base ({UniPoolPairClaim.orderEscrowPayoutBase}), exposed so the
    /// flip-exit gate tests can compare the exact base the redemption gates read.
    function flipOrderEscrowBase(bool isToken0) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return ClaimLib.orderEscrowPayoutBase(isToken0 ? s.token0 : s.token1);
    }

    /// @dev The CONTRACT's netted fill-payout base ({UniPoolPairClaim._fillPayoutBase}), exposed so the identity
    /// fuzzes can assert the flagship `fillPayoutBase >= fillClaimsOwed` invariant on the REAL formula — a test-side
    /// mirror of the formula would not catch a regression in the base itself.
    function fillPayoutBase(bool isToken0) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return ClaimLib._fillPayoutBase(isToken0 ? s.token0 : s.token1);
    }

    /// @dev The CONTRACT's collective fronting ceiling ({UniPoolPairClaim.frontableCeiling}), exposed so a lent-exit
    /// test can pin the regime it is measuring instead of mirroring the formula.
    function frontableCeilingOf(bool isToken0) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return ClaimLib.frontableCeiling(isToken0 ? s.token0 : s.token1);
    }

    /// @dev The CONTRACT's supplier-net receivable on the COMMITTED ledger
    /// ({UniPoolPairSupplyIndex._supplierUnpaidInterest}), the bound a positive front is booked under.
    function supplierReceivableOf(bool isToken0) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        return SupplyIndexLib._supplierUnpaidInterest(
            t.scaledBorrow, t.interestMultiplier, t.totalBorrowed, t.unrealizedInterestCut, t.interestCutFraction
        );
    }

    /// @dev The CONTRACT's two-bucket cap on the COMMITTED ledger ({UniPoolPairAvailability._sideCap}). The
    /// production `getSideCap` quotes the ledger the borrow preamble leaves behind instead, so an invariant about
    /// the ledger AS STORED — one that must not move when a warp merely makes a cascade due — reads this.
    function committedSideCap(bool isToken0) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return AvailabilityLib._sideCap(isToken0 ? s.token0 : s.token1, false);
    }

    /// @dev The CONTRACT's unattributed pricing reserve on the COMMITTED ledger
    /// ({UniPoolPairAvailability._freeReserve}); the production `getFreeReserve` projects. See
    /// {committedSideCap} for why the identity meters read the committed form.
    function committedFreeReserve(bool isToken0) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return AvailabilityLib._freeReserve(isToken0 ? s.token0 : s.token1);
    }

    /// @dev The CONTRACT's pro-rata escrow split on the COMMITTED ledger
    /// ({UniPoolPairAvailability._escrowAvailability}); the production trio projects.
    function committedEscrowAvailability(bool isToken0)
        external
        view
        returns (uint256 order_, uint256 collateral_, uint256 supply_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (order_, collateral_, supply_) = AvailabilityLib._escrowAvailability(isToken0 ? s.token0 : s.token1);
    }

    /// @dev The CONTRACT's grown-value exit payout base on the COMMITTED ledger
    /// ({UniPoolPairClaim._escrowExitPayoutBase}), the function the backing identity is a statement about.
    function committedEscrowExitBase(bool isToken0) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return ClaimLib._escrowExitPayoutBase(isToken0 ? s.token0 : s.token1);
    }

    /// @dev TEST SEAM: the reconstruction bracket's price floor/ceiling in WAD spot units — the edges of the range
    /// {UniPoolPairSweepPlan._curveInputToPrice} can represent. Ticks with `B < pLo` (falling) or `B > pHi` (rising)
    /// are OUT of the reconstruction bracket: the fill segment cannot position them, yet the residual's wider-domain
    /// `getDy` CAN traverse them — the mechanical traversal that leaves a STALE wall for the next opposing swap. Used
    /// to pick the highest/lowest out-of-range tick for the self-heal tests. The bracket + bridge are exactly
    /// {UniPoolPairSweepPlan._curveInputToPrice}'s: {UniPoolPairEffectiveState.bracket} on x0,
    /// `get_p·price_scale/WAD`.
    function reconRangeWad() external view returns (uint256 pLo_, uint256 pHi_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        CryptoSwapMath.CurveState memory c = FeesLib._curveState(s);
        EffState.Bracket memory b = EffState.bracket(c.ann, c.gamma, c.d);
        pLo_ = FixedPointMathLib.fullMulDiv(b.pLo, c.priceScale, WAD); // get_p·price_scale/WAD bridge
        pHi_ = FixedPointMathLib.fullMulDiv(b.pHi, c.priceScale, WAD);
    }

    /// @dev Pure Curve V2 exact-in output on the CURRENT reserves + static fee (no fill) — the control swap.
    function pureCurveOut(bool isToken0Out, uint128 amountIn) external view returns (uint128) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return FeesLib.getAmountOut(FeesLib._curveState(s), isToken0Out, amountIn, FeesLib._feeParams(s));
    }

    /// @dev Read a token0-grid exec bucket at a SPECIFIC version (the production getter reads only the CURRENT version;
    /// after a full-consume the reserved-output accumulators live on the pre-bump slot, so a versioned read is needed).
    function getExecBucket0AtVersion(int24 tick, uint232 version) external view returns (ExecBucket memory b) {
        b = Slot._viewForTest(Utils._getMainStorage().token0.execTick[Ticks._calcTickId(tick, version)], true);
    }

    /// @dev Read a token1-grid exec bucket at a SPECIFIC version (rising-fill analogue of {getExecBucket0AtVersion}).
    function getExecBucket1AtVersion(int24 tick, uint232 version) external view returns (ExecBucket memory b) {
        b = Slot._viewForTest(Utils._getMainStorage().token1.execTick[Ticks._calcTickId(tick, version)], true);
    }

    /// @dev Read a token0-grid NON-LENT (dead) exec sub-bucket at a SPECIFIC version (non-lent-first split).
    function getExecBucketDead0AtVersion(int24 tick, uint232 version) external view returns (ExecBucket memory b) {
        b = Slot._viewForTest(Utils._getMainStorage().token0.execTickDead[Ticks._calcTickId(tick, version)], false);
    }

    /// @dev Read a token1-grid NON-LENT (dead) exec sub-bucket at a SPECIFIC version (non-lent-first split).
    function getExecBucketDead1AtVersion(int24 tick, uint232 version) external view returns (ExecBucket memory b) {
        b = Slot._viewForTest(Utils._getMainStorage().token1.execTickDead[Ticks._calcTickId(tick, version)], false);
    }

    function rawExecBucketAtVersion(bool isToken0, bool isLent, int24 tick, uint232 version)
        external
        view
        returns (ExecBucket memory b)
    {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        TickId id = Ticks._calcTickId(tick, version);
        b = isLent ? t.execTick[id] : t.execTickDead[id];
    }

    /// @dev TEST SEAM (boundPrice plumbing): drive the internal {UniPoolPairSweep.sweep} with a CALLER-SUPPLIED bound
    /// (production {swap} hardcodes an inert bound in 2b). Runs the fill sweep — which fills the crossed walls
    /// at-or-within the bound and emits `OrderFilled` — and returns its result. Mirrors how
    /// `curveInputToPriceForTest`
    /// exposes the seam for isolated testing; the residual/transfers are NOT applied (this test only asserts WHICH
    /// walls the bound lets fill), so it must not be followed by wedge/balance assertions.
    function sweepWithBound(bool isToken0Out, uint128 amountIn, uint256 boundPrice)
        external
        returns (Sweep.SweepResult memory res)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        // the sweep runs on the NET budget (the fee is skimmed by the caller before the sweep); skim it here too so
        // the plumbing test drives the sweep exactly as production {swap} does.
        uint256 net = uint256(amountIn) * (PIPS - (s.lpSwapFeePips + s.protocolSwapFeePips)) / PIPS;
        res = Sweep.sweep(s, isToken0Out, net, boundPrice, s.maxFillTicks, s.lpSwapFeePips, 0);
    }

    /// @dev TEST SEAM: the traversal predicate {UniPoolPairLimitOrder._isTraversedAt}, exposed so the boundary test
    /// can pin the INCLUSIVE `B == spot` semantics exactly (the raw spot lattice never lands on a tick B end-to-end).
    function isTraversedAt(bool inputIsToken0, uint256 b, uint256 spot) external pure returns (bool) {
        return LimitOrderLib._isTraversedAt(inputIsToken0, b, spot);
    }

    /// @dev TEST SEAM: force a LIVE current-version exec sub-bucket's `remainingFactor` to `factor`,
    /// simulating a bucket depleted by fills to an arbitrary factor without the many precise near-full swaps the
    /// natural path needs (a white-box shortcut for the anti-poison entry-factor gate). `lent` selects the sub-bucket
    /// (lent → `execTick`, non-lent → `execTickDead`); only the factor is written, leaving norms/count intact.
    function pokeExecFactor(int24 tick, bool isToken0, bool lent, uint256 factor) external {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        (uint232 version,) = ExecVersions._read(t, tick, lent);
        if (lent) {
            t.execTick[Ticks._calcTickId(tick, version)].remainingFactor = uint128(factor);
        } else {
            t.execTickDead[Ticks._calcTickId(tick, version)].remainingFactor = uint128(factor);
        }
    }

    function memberResting(bytes calldata batch, uint256 orderId)
        external
        view
        returns (uint256 principal_, uint256 shares_, uint256 value_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (Order memory order,) = OrderBatch._load(s, batch, orderId);
        TokenStorage storage side = order.inputIsToken0 ? s.token0 : s.token1;
        if (order.owner == address(0) || order.bucketVersion != LimitOrderExitLib._orderVersion(side, order)) {
            return (0, 0, 0);
        }
        ExecBucket storage bucket = LimitOrderExitLib._orderBucket(side, order);
        LimitOrderExitLib.RestingLegs memory r = LimitOrderExitLib._restingAt(
            order.inputShares,
            order.inputAmount,
            order,
            bucket.remainingFactor,
            bucket.scale - order.entryScale,
            side.supplyIndex
        );
        (principal_, shares_, value_) = (r.principal, r.shares, r.value);
    }

    function memberOutput(bytes calldata batch, uint256 orderId) external view returns (uint256 output_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (Order memory order,) = OrderBatch._load(s, batch, orderId);
        if (order.owner == address(0)) return 0;
        TokenStorage storage side = order.inputIsToken0 ? s.token0 : s.token1;
        output_ = LimitOrderExitLib._memberOutput(
            s, order, LimitOrderExitLib._orderBucket(side, order), order.isLent ? order.inputShares : order.inputAmount
        );
    }

    function scaleEndAcc(bool inputIsToken0, bool isLent, TickId bucketTickId, uint256 scale)
        external
        view
        returns (uint256)
    {
        return Utils._getMainStorage().execScaleAcc[inputIsToken0][isLent][bucketTickId][scale];
    }

    function pokeExecScale(int24 tick, bool isToken0, bool lent, uint64 scale) external {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        (uint232 version,) = ExecVersions._read(t, tick, lent);
        if (lent) {
            t.execTick[Ticks._calcTickId(tick, version)].scale = scale;
        } else {
            t.execTickDead[Ticks._calcTickId(tick, version)].scale = scale;
        }
    }

    /// @dev TEST SEAM: force one side's supply index to `newIndex`, seeding the mature-lending-pool state (a high `L`)
    /// where a small lent order mints only a few supply shares — the regime the share-flooring cases live in. Only
    /// the
    /// index is written; reserve/order share ledgers are left intact (the order fill/cancel bases price off the raw
    /// reserve, not the share claim, so the flow stays consistent).
    function forceSupplyIndex(bool isToken0, uint256 newIndex) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).supplyIndex = newIndex;
    }

    /// @dev PROBE: the WAD spot the curve would land at if ONLY the NET residual (guard's simulated budget) is dumped
    /// —
    /// vs the REAL swap which grows the in-reserve by residualNet + lpFee. Falling (token0-out).
    function netOnlyLandedWad(bool isToken0Out, uint128 amountIn) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        CryptoSwapMath.CurveState memory c = FeesLib._curveState(s);
        uint256 net = uint256(amountIn) * (PIPS - (s.lpSwapFeePips + s.protocolSwapFeePips)) / PIPS;
        uint256 inCoin = isToken0Out ? 1 : 0;
        uint256 outCoin = isToken0Out ? 0 : 1;
        uint256 outAmt = CryptoSwapMath._getDy(c, inCoin, outCoin, net);
        uint256 r0 = c.reserve0;
        uint256 r1 = c.reserve1;
        if (inCoin == 0) {
            r0 += net;
            r1 = r1 > outAmt ? r1 - outAmt : 0;
        } else {
            r1 += net;
            r0 = r0 > outAmt ? r0 - outAmt : 0;
        }
        uint256 x0 = r0 * c.precision0;
        uint256 x1 = FixedPointMathLib.fullMulDiv(r1 * c.precision1, c.priceScale, WAD);
        uint256 pWad = CryptoSwapMath._getP(c.ann, c.gamma, x0, x1, c.d);
        return FixedPointMathLib.fullMulDiv(pWad, c.priceScale, WAD);
    }
}

function deployUniPoolPairFillHarness() returns (UniPoolPairFillHarness harness_) {
    harness_ =
        UniPoolPairFillHarness(deployArtifact("test/harness/UniPoolPairFillHarness.t.sol:UniPoolPairFillHarness", ""));
}
