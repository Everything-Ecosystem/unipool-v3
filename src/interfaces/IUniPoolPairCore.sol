// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import { IERC5267 } from "@openzeppelin-contracts-5/interfaces/IERC5267.sol";

import "../UniPoolTypes.sol";
import { ICapacityModel } from "../interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../interfaces/IUniPoolFactory.sol";

/**
 * @title UniPool Pair Core Interface
 * @notice The pair's storage, events, errors and state-changing/hot-view surface; the long-tail view surface
 * lives in {IUniPoolPairViews} and both are joined by {IUniPoolPair}.
 * @dev PRICE CONVENTIONS. Every price is WAD on the normalized value axis (`value = reserve · 10^(18 − decimals)`),
 * so the same number means the same economic price on every decimal layout. One orientation serves the curve, the
 * repeg oracle and the lending band: `priceScale`, `lastPrices`, `priceOracle`, `priceBuy` and `priceSell` are all
 * coin0 per coin1 — token1 priced in token0 — computed as `get_p · priceScale / WAD` from the Curve V2 marginal
 * `get_p` on the normalized balances. Loan-side prices are collateral per borrowed: a token1 loan reads the band
 * axis directly, a token0 loan its WAD reciprocal (`WAD² / price`); a tick is `ln(price · M / RAY) / lnBase` on
 * that loan axis and a tick's price is `e^(tick·lnBase) · RAY / M` (`M` = the borrowed side's interest multiplier,
 * `lnBase` the pair's tick grid, {IUniPoolPairViews.getTickGrid}).
 * Example — a pool of 2,000,000 token0 and 1,000 token1 at genesis, on any decimals, on the 1% grid
 * (`lnBase = ln(1.01)`): `priceScale = lastPrices = priceOracle = priceBuy = priceSell = 2000e18` (one token1 is
 * worth 2,000 token0); a token1 loan prices at `2000e18` (tick 764, rounded up), a token0 loan at
 * `WAD² / 2000e18 = 5e14` (tick −763, rounded up); the raw collateral of a 2,000-token0 loan at liquidation tick
 * −660 is `2000 · 1.01^−660 · 1.15 ≈ 3.233` token1, in token1's own raw units.
 */
interface IUniPoolPairCore is IERC5267 {
    /**
     * @notice The storage struct for the pair's configuration.
     * @dev This struct is stored at a fixed storage slot and accessed via assembly for upgradeable contract
     * compatibility; once a proxy is live, fields may only be APPENDED at the tail (append-only rule). The
     * configuration words are grouped by the entry points that read them, so each reader pays few cold slots.
     * Narrowed field widths are entry-enforced (`ann ≤ MAX_A`, `gamma ≤ MAX_GAMMA`, repeg knobs `< WAD`,
     * `maTime ≤ MAX_MA_TIME`, `priceDecay ≤ MAX_PRICE_DECAY`, precisions `≤ 1e18`, ramp end
     * `≤ now + MAX_RAMP_TIME`, timestamps `< 2^64`, the repeg clocks `< 2^40`);
     * the price-axis/D/profit words stay uint256 (TickMath `MAX_PRICE ≈ 2^255`).
     * @param factory The factory contract address.
     * @param capacityModel The capacity model pricing the gross per-tick / per-tick-range BORROW capacity
     * (see {ICapacityModel.grossBorrowCapacity}) and LENT-ORDER capacity (see
     * {ICapacityModel.grossOrderCapacity}), per-pair factory-swappable
     * via {setCapacityModel}.
     * @param maxBorrowPerTickBps The maximum ratio that can be borrowed on a single tick, compared to the available
     * liquidity.
     * @param maxBorrowPerTickRangeBps The maximum ratio that can be borrowed on a tick range, compared to the available
     * liquidity.
     * @param liquidationPenaltyBps The penalty for liquidating a loan (additional collateral required).
     * @param tickBuffer The minimum tick gap required between the current tick and the liquidation tick.
     * @param feeCollector The address that will receive the protocol fees.
     * @param burnFeePips The fee retained in reserves when burning liquidity (pips).
     * @param makerFeeLentPips The share of a filled LENT order's mid-rate LP fee (`lpSwapFeePips` on its net maker
     * output) redirected to its maker (<= PIPS, per-pair via {setMakerFees}); the LP reserve keeps the rest.
     * @param makerFeeNonLentPips The share of a filled NON-LENT order's mid-rate LP fee redirected to its maker
     * (<= PIPS).
     * @param protocolFeeThresholds The realized protocol fee each side needs before mint and burn pay it out: 12 bits
     * per token (token0 in bits 0-11), a 7-bit digit times 10 to a 5-bit exponent, in raw token units.
     * @param precision0 `10^(18 - decimals0)` for token0, scaling raw reserves into the WAD value unit.
     * @param precision1 `10^(18 - decimals1)` for token1.
     * @param borrowLimitBps The maximum ratio of all liquidity that can be borrowed.
     * @param lendBorrowBps The borrowable fraction of the lent escrow: side capacity =
     * `borrowLimitBps·pricingReserve + lendBorrowBps·lentTotal`; the `BPS − lendBorrowBps` remainder is the
     * lent-side swap floor.
     * @param swapFeeGamma The dynamic-fee `fee_gamma` (Curve V2, WAD; LARGER is flatter); 0 disables the dynamic fee
     * and the LP fee is exactly `lpSwapFeePips`.
     * @param swapPriceToleranceBps The maximum allowed spread between the real price and buy/sell prices in basis
     * points.
     * @param maxFillTicks The sweep tick-fill cap: the no-arg {swap} default and the upper clamp for a caller-passed
     * cap (`1..HARD_MAX_FILL_TICKS`), seeded at creation from {PairCreationConfig} and re-tunable via
     * {setFillTicks}.
     * @param invariantDAnn The `ann` the cached `invariantD` was last solved under; a mismatch with the current
     * `(ann, gamma)` forces a re-solve (0 on un-backfilled pairs).
     * @param invariantDGamma The `gamma` the cached `invariantD` was last solved under — `invariantDAnn`'s pair; bit
     * 63 set when `invariantD` was scaled or left stale rather than solved on the committed reserves.
     * @param lpSwapFeePips The fee going to liquidity providers (pips).
     * @param lpSwapOutFeePips The LP fee bound at deep pool imbalance (Curve V2 `out_fee`, pips); unused while
     * `swapFeeGamma` is 0.
     * @param protocolSwapFeePips The fee going to the protocol (pips).
     * @param utilizationFeeMaxPips The LP utilization surcharge at full depletion of the out-side pricing reserve
     * (pips, per-pair via {setUtilizationFee}); 0 disables the surcharge.
     * @param utilizationKinkBps The out-side borrow utilization where the surcharge ramp starts (`>= BPS`,
     * per-pair via {setUtilizationFee}).
     * @param minFillTicks The sweep tick-fill floor: a caller-passed cap clamps up to this (per-pair, via
     * {setFillTicks}).
     * @param futureAnn The `ann` value a ramp is moving toward (the resting value once the ramp completes).
     * @param futureGamma The `gamma` value a ramp is moving toward (the resting value once the ramp completes).
     * @param futureAGammaTime The timestamp at which the current A/gamma ramp completes, doubling as the ramp
     * re-baseline debt: `0` means discharged (the virtual-price non-decrease gate is armed); nonzero relaxes the gate.
     * Every ramp start sets it, including one that leaves `(ann, gamma)` unchanged; a stop moves an open debt's end to
     * its own block and opens none. A past-but-nonzero value is the ramp's completion pass, which
     * {UniPoolPairRepeg.tweakPrice} consumes. `< block.timestamp` (0 included) means no ramp is in progress and
     * {UniPoolPairRamp._currentAGamma} returns `(futureAnn, futureGamma)` directly.
     * @param priceDecay The lending band's linear decay window (seconds).
     * @param priceTimestamp The timestamp of the last `priceOracle` EMA update.
     * @param lastStepTimestamp The timestamp of the last committed `priceScale` step: a block steps at most once.
     * @param maTime The price-oracle EMA time constant (seconds).
     * @param allowedExtraProfit Repeg buffer: profit reserved for LPs before a repeg may consume it (WAD).
     * @param adjustmentStep Minimum fractional step `price_scale` moves toward the oracle on a repeg (WAD).
     * @param initialAnn The `ann` value at the start of the current (or most recent) A/gamma ramp.
     * @param initialGamma The `gamma` value at the start of the current (or most recent) A/gamma ramp.
     * @param initialAGammaTime The timestamp at which the current (or most recent) A/gamma ramp started.
     * @param lentOrderFactorBps The LENT limit-order capacity factor: the order gate's effective per-tick /
     * per-range ratios are `lentOrderFactorBps·maxBorrowPerTickBps/BPS` and
     * `lentOrderFactorBps·maxBorrowPerTickRangeBps/BPS` (see {ICapacityModel}) — one knob scaling the
     * borrow gate's tick shape into the order domain; zero blocks LENT placement.
     * @param priceScale The Curve V2 price scale: coin0 per coin1 (WAD), the transformed-balance scale
     * `x1 = value1 · priceScale / WAD`; seeded at the first mint as `value0 · WAD / value1` and re-centered by repeg
     * toward `priceOracle`.
     * @param invariantD The cached Curve V2 invariant `D` for the current reserves (WAD value unit).
     * @param priceOracle The Curve V2 internal price oracle: the `maTime` EMA of `lastPrices` (WAD) that repeg
     * chases.
     * @param lastPrices The last post-trade marginal spot, `get_p · priceScale / WAD` on the post-trade normalized
     * balances (coin0 per coin1, WAD), at the `priceScale` the trade executed under: a repeg committing in the same
     * call leaves it on the pre-repeg scale (Curve twocrypto-ng parity), so the oracle ingests the traded price. A
     * liquidation commit re-anchors it to the post-seizure spot ({UniPoolPairRepeg.refreshCheckpoint}).
     * @param xcpProfit Cumulative LP profit in constant-product units (WAD; 1e18 == break-even). Repeg profit gate.
     * @param virtualPrice The cached LP virtual price (pool value per share, WAD).
     * @param priceBuy The lending oracle band's upper anchor (WAD, the curve's `get_p · priceScale` orientation:
     * token1 priced in token0 on 18-dec normalized balances, decimals-free — the same axis as `priceScale` and
     * `lastPrices`): ≥ the pre-op marginal spot, advanced by linear decay toward it plus a one-way clamp — see
     * {UniPoolPairPriceEma._advanceBand}: seeded at the first mint as `get_p · priceScale / WAD`, then per block
     * `priceBuy = max(decay(priceBuy → spot), spot)`, and raised by a token1-out swap whose curve leg priced on it to
     * the spot where that leg stopped, when the committed spot did not pass it. A token1 loan prices on this axis, a
     * token0 loan on its WAD reciprocal.
     * @param priceSell The lending oracle band's lower anchor (WAD, same axis): ≤ the pre-op spot, per block
     * `priceSell = min(decay(priceSell → spot), spot)`, and lowered by a token0-out swap whose curve leg priced on it
     * to the spot where that leg stopped, when the committed spot did not pass it.
     * @param minTokenAmount0 The token0 side's minimum position size, in token0's RAW native units (per-pair
     * factory-settable via {setMinTokenAmount}): the token0-sell limit-order placement floor, the live min-residual
     * fill-clamp floor on the token0 grid's surviving bucket residuals ({UniPoolPairSweep}), the live residue floor
     * a partial {cancelOrder} must leave, the token0 borrow-principal floor ({UniPoolPairBorrow._createLoan}),
     * the live residual-principal floor a partial repay must leave behind ({UniPoolPairRepay}), and the liquidity
     * cell's token0 pot floor on an opening amount and a redemption residual's resting ({UniPoolPairFlip}). Raising
     * it makes a live bucket resting at or under the new floor all-or-nothing (see {setMinTokenAmount}). It does
     * NOT bound a loan's derived
     * collateral — that floor is `MIN_COLLATERAL_RAW_UNITS`, since this one is denominated on the side opposite
     * the borrow and would tie the minimum borrow to the pair's price ratio.
     * @param minTokenAmount1 The token1 side's minimum position size, in token1's RAW native units — the token1
     * analogue of `minTokenAmount0` (placement floor, live fill-clamp floor, partial-cancel residue floor, borrow
     * floor, partial-repay residual floor and pot floor alike).
     * @param nextOrderId The ID for the next limit order that will be created.
     * @param orderBatch Per batch key, the hash of the batch's detail ({UniPoolPairOrderBatch}); zero once it holds no
     * open order.
     * @param lastUpdateTimestamp The timestamp when state was last updated via {updateState}.
     * @param pausedMask The paused entry points, as {setPaused} maps the bits.
     * @param tickGrid The pair's tick grid ({TickGrid}), built at {initialize}; only {setTickRangeSize} changes it.
     * @param nextLoanId The ID for the next loan that will be created.
     * @param loanBatch Per batch key, the hash of the batch's detail ({UniPoolPairLoanBatch}); zero once it holds no
     * open loan.
     * @param token0 The storage for token0 information.
     * @param token1 The storage for token1 information.
     * @param supply0 Per-user token0 standalone single-asset supply position (raw principal + yield shares).
     * @param supply1 Per-user token1 standalone supply position — `supply0`'s token1 analogue.
     * @param flipCell Per-tick two-sided liquidity cell (share supply, generation, idle legs).
     * @param nonceBitmap Per-signer used / invalidated bits of the delegations' unordered nonces
     * (owner => `nonce >> 8` => bitmap), Permit2-style.
     * @param supplyToken0 The token0-side supply satellite ({IUniPoolSupplyToken}): the ERC-20 face of `supply0`,
     * sole caller of {transferSupply} on that side; wired once by the factory ({setSupplyTokens}).
     * @param supplyToken1 The token1-side supply satellite — `supplyToken0`'s token1 analogue.
     * @param lpToken The LP token ({IUniPoolLPToken}), sole owner of the LP balances; wired once by the factory.
     * @param lockedLiquidity The LP minted to the dead address at genesis; set once, never burned.
     * @param lpSupply The LP total supply, kept here alone: {mint} and {burn} move it with each LP-token mint / burn.
     * @param liquidityPosition Per owner and tick, the owner's liquidity position (its cell shares).
     * @param execScaleAcc Per side, sub-bucket, slot and scale, the slot's `yieldFillAcc` when that scale ended.
     * @param surplusAdvance0 The token0 growth lent exits paid out of the backing surplus past their booking.
     * @param surplusAdvance1 The token1 analogue of `surplusAdvance0`.
     * @custom:storage-location erc7201:UniPoolPair.storage.main
     */
    struct Storage {
        // ── admin ──
        IUniPoolFactory factory;
        // ── borrow risk: borrow, moveLoanTick, lent placement (one slot) ──
        ICapacityModel capacityModel;
        uint32 maxBorrowPerTickBps;
        uint32 maxBorrowPerTickRangeBps;
        uint16 liquidationPenaltyBps;
        int16 tickBuffer;
        // ── payouts: mint, burn, wall fills (one slot) ──
        address feeCollector;
        uint24 burnFeePips;
        uint24 makerFeeLentPips;
        uint24 makerFeeNonLentPips;
        uint24 protocolFeeThresholds;
        // ── every entry point's preamble, then the swap knobs that fit (one slot) ──
        uint64 precision0;
        uint64 precision1;
        uint16 borrowLimitBps;
        uint16 lendBorrowBps;
        uint64 swapFeeGamma;
        uint16 swapPriceToleranceBps;
        uint16 maxFillTicks;
        // ── every solve of D, then the swap fee rates (one slot) ──
        uint64 invariantDAnn;
        uint64 invariantDGamma;
        uint24 lpSwapFeePips;
        uint24 lpSwapOutFeePips;
        uint24 protocolSwapFeePips;
        uint24 utilizationFeeMaxPips;
        uint16 utilizationKinkBps;
        uint16 minFillTicks;
        // ── every entry point's preamble: the resting curve shape and the band decay (one slot) ──
        uint64 futureAnn;
        uint64 futureGamma;
        uint64 futureAGammaTime;
        uint64 priceDecay;
        // ── oracle and repeg: swaps and fills (one slot) ──
        uint40 priceTimestamp;
        uint40 lastStepTimestamp;
        uint48 maTime;
        uint64 allowedExtraProfit;
        uint64 adjustmentStep;
        // ── ramp start and lent-order capacity (one slot) ──
        uint64 initialAnn;
        uint64 initialGamma;
        uint64 initialAGammaTime;
        uint32 lentOrderFactorBps; // zero = LENT placement blocked
        // ── Curve V2 pricing state ──
        uint256 priceScale;
        uint256 invariantD;
        uint256 priceOracle;
        uint256 lastPrices;
        uint256 xcpProfit;
        uint256 virtualPrice;
        // ── lending price band ──
        uint256 priceBuy;
        uint256 priceSell;
        // ── limit orders ──
        uint128 minTokenAmount0;
        uint128 minTokenAmount1;
        uint256 nextOrderId;
        mapping(uint256 => bytes32) orderBatch;
        // ── accrual clock, pause gate & tick grid (one slot: the pause check warms it for `updateState` and the
        // tick
        // math) ──
        uint64 lastUpdateTimestamp;
        uint64 pausedMask;
        TickGrid tickGrid;
        // ── loans ──
        LoanId nextLoanId;
        mapping(uint256 => bytes32) loanBatch;
        // ── per-token state ──
        TokenStorage token0;
        TokenStorage token1;
        mapping(address => SupplyPosition) supply0;
        mapping(address => SupplyPosition) supply1;
        // ── liquidity cells ──
        mapping(int24 => FlipCell) flipCell;
        // ── signed delegations ──
        mapping(address => mapping(uint256 => uint256)) nonceBitmap; // owner => word => used/invalidated bits
        // ── supply share satellites ──
        address supplyToken0;
        address supplyToken1;
        // ── LP token satellite ──
        address lpToken;
        uint96 lockedLiquidity;
        uint256 lpSupply;
        // ── liquidity positions ──
        mapping(address => mapping(int24 => LiquidityPosition)) liquidityPosition;
        // ── exec bucket rescales ──
        mapping(bool => mapping(bool => mapping(TickId => mapping(uint256 => uint256)))) execScaleAcc;
        // ── surplus advances ──
        uint128 surplusAdvance0;
        uint128 surplusAdvance1;
    }

    /**
     * @notice The owner-gated doors a {Delegation} may run ({executeFor}); an {Action} names one as `kind` and
     * carries `abi.encode` of the door's parameters, in the door's order and types, as `data`. Inside a delegation
     * the door authorizes the signer — the ACTOR — in place of `msg.sender`, and an unnamed recipient (`to ==
     * address(0)`) is the actor too; `msg.sender`, the executor, pays every pull. On a direct call the actor is the
     * caller.
     * @param CANCEL_ORDER 0 {cancelOrder}: `(orderId, amountOut, requireCash, to)`.
     * @param COLLECT_ORDER 1 {collectOrder}: `(orderId, to)`.
     * @param UNLEND_SHARES 2 {unlendShares}: `(isToken0, shares, to)`.
     * @param UNLEND_ASSETS 3 {unlendAssets}: `(isToken0, assets, to)`.
     * @param REPAY 4 {repay}: `(RepayParams)`.
     * @param TRANSFER_LOAN 5 {transferLoan}: `(loanId, to)`.
     * @param LEND_COLLATERAL 6 {lendCollateral}: `(loanId)`.
     * @param UNLEND_COLLATERAL 7 {unlendCollateral}: `(loanId)`.
     * @param BURN 8 {burn}: `(lpAmount, to)`.
     * @param CLOSE_LIQUIDITY 9 {closeLiquidity}: `(tick, fractionWad, to)`.
     * @param EXIT_ORDERS 10 {exitOrders}: `(OrderExit[] exits, to)`.
     * @param MOVE_LOAN_TICK 11 {moveLoanTick}: `(MoveLoanTickParams)`.
     * @param TRANSFER_LIQUIDITY 12 {transferLiquidity}: `(tick, shares, to, data)`.
     * @param TRANSFER_ORDER 13 {transferOrder}: `(orderId, to, data)`.
     * @param LEND_COLLATERALS 14 {lendCollateral} on each loan in order, behind one entry preamble that re-runs before
     * a later loan while the last one left a side parked or a multiplier reset pending: `(LoanId[] loanIds)`.
     * @param UNLEND_COLLATERALS 15 {unlendCollateral} on each loan in order, its preamble re-run as for
     * `LEND_COLLATERALS`: `(LoanId[] loanIds)`.
     */
    enum ActionKind {
        CANCEL_ORDER,
        COLLECT_ORDER,
        UNLEND_SHARES,
        UNLEND_ASSETS,
        REPAY,
        TRANSFER_LOAN,
        LEND_COLLATERAL,
        UNLEND_COLLATERAL,
        BURN,
        CLOSE_LIQUIDITY,
        EXIT_ORDERS,
        MOVE_LOAN_TICK,
        TRANSFER_LIQUIDITY,
        TRANSFER_ORDER,
        LEND_COLLATERALS,
        UNLEND_COLLATERALS
    }

    /**
     * @notice Emitted when liquidity is provided to the pool.
     * @param sender Address initiating the mint.
     * @param to Address receiving the LP tokens.
     * @param amount0 Amount of token0 added as liquidity.
     * @param amount1 Amount of token1 added as liquidity.
     * @param lpMinted The LP amount minted to `to`, the genesis lock excluded ({LiquidityLocked}).
     * @param isGenesis Whether this was the pool's first deposit.
     */
    event Mint(
        address indexed sender, address indexed to, uint128 amount0, uint128 amount1, uint256 lpMinted, bool isGenesis
    );

    /**
     * @notice Emitted once, at genesis, when the lock is minted to the dead address.
     * @param lpLocked The LP amount locked for good ({IUniPoolPairViews.getLockedLiquidity}).
     */
    event LiquidityLocked(uint256 lpLocked);

    /**
     * @notice Emitted when liquidity is removed from the pool.
     * @param sender The LP debited: the caller, or a delegation's signer.
     * @param to Address receiving the withdrawn tokens.
     * @param lpBurned The LP amount burned.
     * @param amount0 Amount of token0 returned to the user (principal + interest legs).
     * @param amount1 Amount of token1 returned to the user (principal + interest legs).
     * @param fronted0 The token0 interest leg advanced from the collective liquidity (mirrored by {YieldFronted}).
     * @param fronted1 The token1 interest leg advanced the same way.
     * @param feeExempt Whether this was the last-LP burn (no burn fee).
     */
    event Burn(
        address indexed sender,
        address indexed to,
        uint256 lpBurned,
        uint128 amount0,
        uint128 amount1,
        uint128 fronted0,
        uint128 fronted1,
        bool feeExempt
    );

    /**
     * @notice Emitted when a swap occurs on the pool.
     * @param sender Address initiating the swap.
     * @param to Address receiving the output tokens.
     * @param data The flow breakdown ({SwapFlowData}): fee split and wall-vs-curve route split.
     */
    event Swap(address indexed sender, address indexed to, SwapFlowData data);

    /**
     * @notice Emitted when realized protocol fees are paid to the fee collector (the external entrypoint AND the
     * mint/burn-internal runs, which skip while `PAUSE_DISTRIBUTE_PROTOCOL_FEES` is set and hold a side below its
     * threshold); skipped when both amounts are 0.
     * @param feeCollector The fee recipient.
     * @param amount0 The token0 fees paid.
     * @param amount1 The token1 fees paid.
     * @param protocolFeeRemaining0 The token0 pot after the payout: the unrealized cut plus any held realized slice.
     * @param protocolFeeRemaining1 The token1 pot after the payout: the unrealized cut plus any held realized slice.
     */
    event ProtocolFeesDistributed(
        address indexed feeCollector,
        uint128 amount0,
        uint128 amount1,
        uint128 protocolFeeRemaining0,
        uint128 protocolFeeRemaining1
    );

    /// @notice Emitted when the admin skims a side's ownerless rounding surplus.
    /// @param isToken0 Whether the token0 side was skimmed.
    /// @param to The recipient of the surplus.
    /// @param amount The amount sent.
    event SurplusSkimmed(bool indexed isToken0, address indexed to, uint256 amount);

    /**
     * @notice Emitted when liquidity provider and protocol fees are updated.
     * @param lpSwapFeePips New fee for liquidity providers.
     * @param protocolSwapFeePips New fee for the protocol.
     * @param burnFeePips New fee applied when burning liquidity.
     */
    event FeesUpdated(uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips);

    /// @notice Emitted with {FeesUpdated}: the realized protocol fee a side needs before mint and burn pay it out.
    /// @param protocolFeeThreshold0 New token0 threshold (raw token units); 0 pays any non-zero amount.
    /// @param protocolFeeThreshold1 New token1 threshold (raw token units); 0 pays any non-zero amount.
    event ProtocolFeeThresholdsUpdated(uint256 protocolFeeThreshold0, uint256 protocolFeeThreshold1);

    /**
     * @notice Emitted when the dynamic-fee parameters are updated.
     * @param lpSwapOutFeePips New LP fee bound at deep pool imbalance.
     * @param swapFeeGamma New dynamic-fee `fee_gamma` (WAD; LARGER is flatter); 0 disables the dynamic fee.
     */
    event DynamicFeeUpdated(uint24 lpSwapOutFeePips, uint64 swapFeeGamma);

    /**
     * @notice Emitted when the per-lend-status maker-fee split is updated.
     * @param makerFeeLentPips New share of a filled lent order's mid-rate LP fee redirected to its maker.
     * @param makerFeeNonLentPips New share of a filled non-lent order's mid-rate LP fee redirected to its maker.
     */
    event MakerFeesUpdated(uint24 makerFeeLentPips, uint24 makerFeeNonLentPips);

    /**
     * @notice Emitted when the utilization swap-fee surcharge parameters are updated.
     * @param utilizationFeeMaxPips New LP surcharge at full depletion of the out-side pricing reserve; 0 disables the
     * surcharge.
     * @param utilizationKinkBps New out-side borrow utilization where the surcharge ramp starts.
     */
    event UtilizationFeeUpdated(uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps);

    /**
     * @notice Emitted when the loan fee has been updated.
     * @param token The address of the token for which the loan fee was updated.
     * @param protocolLoanFeePips The new value for the loan fee in pips.
     */
    event LoanFeeUpdated(address indexed token, uint24 protocolLoanFeePips);

    /**
     * @notice Emitted from `announceParams` with what the pair's tick grid fixes at creation; none of it changes.
     * @param lnBase The grid's `ln(base)` (WAD): tick `t` prices at `e^(t·lnBase)`.
     * @param minTick The grid's lowest tick.
     * @param maxTick The grid's highest tick, the saturating ceiling no position rests at.
     */
    event TickGridSet(uint64 lnBase, int24 minTick, int24 maxTick);

    /**
     * @notice Emitted when the pair's borrow-capacity model is updated.
     * @param capacityModel The new capacity model contract.
     */
    event CapacityModelUpdated(address indexed capacityModel);

    /**
     * @notice Emitted when the `feeCollector` is updated.
     * @param feeCollector The new fee collector address.
     */
    event FeeCollectorUpdated(address indexed feeCollector);

    /**
     * @notice Emitted when interest rate parameters are updated.
     * @param token The address of the token for which the interest model was updated.
     * @param protocolInterestFeePips The protocol fee taken on collected interests.
     * @param optimalPointBps New optimal utilization point in basis points.
     * @param interestRateBaseBps New interest rate in basis points (offset applied over the full utilization range).
     * @param interestRateOptimalBps New interest rate at the optimal utilization in basis points.
     * @param interestRateAddBps New interest rate at the maximum utilization in basis points.
     */
    event InterestRatesUpdated(
        address indexed token,
        uint24 protocolInterestFeePips,
        uint16 optimalPointBps,
        uint32 interestRateBaseBps,
        uint32 interestRateOptimalBps,
        uint32 interestRateAddBps
    );

    /**
     * @notice Emitted when the borrow limit basis points are updated.
     * @param borrowLimitBps New maximum ratio in basis points.
     */
    event BorrowLimitBpsUpdated(uint16 borrowLimitBps);

    /**
     * @notice Emitted when the lent escrow's borrowable fraction is updated.
     * @param lendBorrowBps New borrowable fraction of the lent escrow in basis points.
     */
    event LendBorrowBpsUpdated(uint16 lendBorrowBps);

    /**
     * @notice Emitted when a token side's shared lend-budget factor is updated.
     * @param isToken0 Whether the token0 side was updated (true) or the token1 side (false).
     * @param lendFactorBps The new factor: the shared lendable budget caps at `lendFactorBps·pricingReserve/BPS`.
     */
    event LendFactorUpdated(bool isToken0, uint32 lendFactorBps);

    /**
     * @notice Emitted when a token side's minimum position size is updated.
     * @param isToken0 Whether the token0-grid floor was updated (true) or the token1-grid floor (false).
     * @param minTokenAmount The new floor in that token's RAW native units.
     */
    event MinTokenAmountUpdated(bool isToken0, uint128 minTokenAmount);

    /**
     * @notice Emitted when the LENT limit-order capacity factor is updated.
     * @param lentOrderFactorBps The new factor scaling the borrow tick-shape ratios into the order gate (bps;
     * 0 = LENT placement blocked).
     */
    event LentOrderFactorUpdated(uint32 lentOrderFactorBps);

    /**
     * @notice Emitted when the Curve V2 repeg parameters are set: at creation, and by the factory-driven
     * {setRepegParams}.
     * @param allowedExtraProfit The repeg buffer (WAD).
     * @param adjustmentStep The minimum fractional repeg step (WAD).
     * @param maTime The price-oracle EMA time constant (seconds).
     */
    event RepegParamsUpdated(uint64 allowedExtraProfit, uint64 adjustmentStep, uint64 maTime);

    /**
     * @notice Emitted when the lending price-band decay window is set: at creation, and by the factory-driven
     * {setPriceDecay}, which settles the pending band advance at the old window first.
     * @param priceDecay The decay window (seconds).
     */
    event PriceDecayUpdated(uint64 priceDecay);

    /**
     * @notice Emitted when the pair's sweep tick-fill cap band is updated.
     * @param minFillTicks The new floor: a caller-passed cap clamps up to this.
     * @param maxFillTicks The new default cap (no-arg swap) and upper clamp for a caller-passed cap.
     */
    event FillTicksUpdated(uint16 minFillTicks, uint16 maxFillTicks);

    /**
     * @notice Emitted when the pair's pause mask changes, and from `announceParams` with the mask in storage.
     * @dev At creation that announcement precedes the genesis mint and so carries `0`; the factory pauses the pair
     * after the mint, so the creation transaction ends on `PausedMaskUpdated(PAUSE_ALL)`.
     * @param pausedMask The new mask of paused entry points.
     */
    event PausedMaskUpdated(uint64 pausedMask);

    /**
     * @notice Emitted when the liquidation penalty basis points are updated.
     * @param liquidationPenaltyBps New liquidation penalty in basis points.
     */
    event LiquidationPenaltyBpsUpdated(uint16 liquidationPenaltyBps);

    /**
     * @notice Emitted when the max borrow per tick basis points are updated.
     * @param maxBorrowPerTickBps New ratio of how much of the liquidity available on a single tick can be borrowed.
     * @param maxBorrowPerTickRangeBps New ratio of how much of the liquidity available on a tick range can be
     * borrowed.
     */
    event MaxBorrowPerTickAndRangeUpdated(uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps);

    /**
     * @notice Emitted when the swap price tolerance is updated.
     * @param swapPriceToleranceBps New tolerance in basis points.
     */
    event SwapPriceToleranceBpsUpdated(uint16 swapPriceToleranceBps);

    /**
     * @notice Emitted when the tick buffer is updated.
     * @param tickBuffer New minimum tick gap between current tick and liquidation tick.
     */
    event TickBufferUpdated(int16 tickBuffer);

    /**
     * @notice Emitted when the tick range size is updated.
     * @param tickRangeSize New size of a tick range, in ticks.
     */
    event TickRangeSizeUpdated(uint16 tickRangeSize);

    /**
     * @notice Emitted when a new loan is created.
     * @param owner The owner of the loan.
     * @param to The address which received the borrowed tokens.
     * @param loanId The ID of the loan.
     * @param data The loan-defining data ({LoanData}), incl. the packed liquidation `tickId` — the
     * {LiquidatedTick} fan-out key until a {LoanTickMoved} re-keys the loan.
     */
    event Loan(address indexed owner, address indexed to, LoanId indexed loanId, LoanData data);

    /**
     * @notice Emitted when an owner invalidates delegation nonces ({invalidateNonces}).
     * @param owner The signer whose nonces are retired.
     * @param wordPos The 256-nonce word touched (`nonce >> 8`).
     * @param mask The bits set in that word (`1 << (nonce & 0xff)` per nonce).
     */
    event NoncesInvalidated(address indexed owner, uint256 wordPos, uint256 mask);

    /**
     * @notice Emitted when a loan's ownership changed.
     * @param loanId The ID of the loan.
     * @param from The original owner of the loan.
     * @param to The new owner of the loan.
     */
    event LoanOwnershipTransferred(LoanId indexed loanId, address indexed from, address indexed to);

    /**
     * @notice Emitted when a loan's collateral is opted in/out of the binary lend-factor after placement.
     * @param loanId The loan whose collateral lend state changed.
     * @param isToken0 The loan's borrowed side (token0 or token1); the collateral aggregates below
     * (`lentCollatTotalAfter` / `collateralBalanceAfter`) belong to the opposite side. `loanId` alone does not
     * encode it.
     * @param isLent The new lend state (true = lent, false = non-lent custody).
     * @param collateral The post-toggle loan collateral (grows by the crystallized yield on an unlend).
     * @param collateralShares The post-toggle collateral-side supply shares the loan owns (0 after an unlend).
     * @param yieldCrystallized The earned yield folded into the collateral on an unlend (0 on a lend).
     * @param fronted The crystallized yield booked onto the collateral side's net-interest ledger (0 on a lend; a
     * booking from a prepaid credit consumes the credit before building a front).
     * @param lentCollatTotalAfter The side's admitted-lent collateral occupancy after the toggle.
     * @param collateralBalanceAfter The side's collateral escrow aggregate after the toggle.
     * @param collateralWedge The post-toggle opt-in wedge kept as non-lent custody (0 after an unlend).
     */
    event CollateralLendToggled(
        LoanId indexed loanId,
        bool isToken0,
        bool isLent,
        uint128 collateral,
        uint128 collateralShares,
        uint128 yieldCrystallized,
        uint128 fronted,
        uint128 lentCollatTotalAfter,
        uint128 collateralBalanceAfter,
        uint256 collateralWedge
    );

    /**
     * @notice Emitted when a supply position is credited: a standalone deposit ({lendAssets} / {lendShares}), the
     * whole released stack of a {repay}'s lent collateral or of a {cancelOrder}'s lent order the side could not pay
     * in cash (there `shares` move, none are minted), or the growth a {transferSupply} re-lends (`shares == 0`, after
     * its {SupplyTransferred}).
     * @param supplier The position credited: the deposit's or the transfer's recipient (the caller when unnamed), or
     * the re-homing exit's owner (the loan owner or the maker).
     * @param isToken0 Whether the supplied token is token0.
     * @param amount The raw principal credited, at most what `shares` redeem (a transfer's growth: at most what the
     * moved shares redeem past the principal they carried).
     * @param shares The yield-earning supply shares backing the credit.
     */
    event Supplied(address indexed supplier, bool isToken0, uint128 amount, uint128 shares);

    /**
     * @notice Emitted when a standalone single-asset supply is withdrawn ({unlendShares} / {unlendAssets}).
     * @param supplier The lender.
     * @param isToken0 Whether the withdrawn token is token0.
     * @param principal The raw principal withdrawn (decrements `supplyBalance` / capacity).
     * @param paid The underlying sent: `toUnderlying(shares, L)` on {unlendShares}, exactly `assets` on {unlendAssets}.
     * @param shares The supply shares burned.
     * @param fronted The growth leg booked onto the side's net-interest ledger (0 when none; a booking from a prepaid
     * credit consumes the credit before building a front).
     */
    event Unsupplied(
        address indexed supplier, bool isToken0, uint128 principal, uint256 paid, uint128 shares, uint128 fronted
    );

    /**
     * @notice Emitted when supply shares move between two positions of a side — the side's supply satellite ERC-20
     * transfer ({transferSupply}), `from`'s exit then `to`'s deposit of the shares: `raw` leaves `from` with them and
     * reaches `to`; their growth past it, which the exit books ({YieldFronted}), reaches `to` as principal on the
     * `Supplied(to, isToken0, growth, 0)` that follows, when positive.
     * @param from The position debited.
     * @param to The position credited.
     * @param isToken0 Whether the moved position is on the token0 side.
     * @param raw The raw principal `from`'s exit takes with the shares, all of it credited to `to`.
     * @param shares The supply shares moved.
     */
    event SupplyTransferred(address indexed from, address indexed to, bool isToken0, uint128 raw, uint128 shares);

    /**
     * @notice Emitted once, at creation, when the factory wires the pair's two supply satellites ({setSupplyTokens}).
     * @param supplyToken0 The token0-side supply satellite.
     * @param supplyToken1 The token1-side supply satellite.
     */
    event SupplyTokensSet(address supplyToken0, address supplyToken1);

    /**
     * @notice Emitted once, at creation, when the factory wires the pair's LP token ({setLPToken}).
     * @param lpToken The LP token.
     */
    event LPTokenSet(address lpToken);

    /**
     * @notice Emitted when several loans are created in one call to the batch {borrow}.
     * @dev This event exists just so indexers can identify which loans were created at the same time.
     * To have the details of each loan, see {Loan}.
     * @param owner The owner of the loan.
     * @param loanIds The IDs of the loans that were created.
     * @param totalLoanFeeAsCollat The fee actually charged on the aggregate borrow (collateral denomination) —
     * the per-loan {Loan} events carry 0 on this path.
     */
    event MultiLoans(address indexed owner, LoanId[] loanIds, uint128 totalLoanFeeAsCollat);

    /**
     * @notice Emitted when a loan has been completely or partially repaid.
     * @param owner The owner of the loan.
     * @param loanId The ID of the loan.
     * @param caller The address that drove the repay (`msg.sender` — the owner, or a delegation's executor).
     * @param data The settlement breakdown ({LoanRepaidData}).
     */
    event LoanRepaid(address indexed owner, LoanId indexed loanId, address indexed caller, LoanRepaidData data);

    /**
     * @notice Emitted when a loan moved to another liquidation tick, keeping its id and debt.
     * @param owner The owner of the loan.
     * @param loanId The ID of the loan.
     * @param caller The address that drove the move (`msg.sender` — the owner, or a delegation's executor).
     * @param data The ticks left and joined and the collateral before and after ({LoanTickMovedData}).
     */
    event LoanTickMoved(address indexed owner, LoanId indexed loanId, address indexed caller, LoanTickMovedData data);

    /**
     * @notice Emitted when a tick is liquidated.
     * @param tickId The closed tick's PK (packed tick number + PRE-bump version) — the key {Loan} (or the loan's
     * latest {LoanTickMoved}) and {TickDataUpdated} reference; close every position stored under it.
     * @param isToken0 Whether token0 was the borrowed side.
     * @param loans The number of positions closed in the tick.
     * @param principal The tick's written-off borrowed principal.
     * @param collateralSeized The tick's collateral seized into the collateral side's reserve (other token).
     * @param lentCollateralSeized The LENT subset of `collateralSeized`.
     * @param collateralSharesSeized The tick's `TickData.collateralShares` — the collateral-side supply shares its
     * lent loans owned — which the commit re-homes whole into the collateral side's `reserveShares`.
     * @param scaledDebtRemoved The tick's entry-basis scaled debt removed from `scaledBorrow`.
     * @param protocolFeeWriteOff The actual phantom-fee decrement applied to `protocolFeesAccumulated`.
     */
    event LiquidatedTick(
        TickId indexed tickId,
        bool isToken0,
        uint256 loans,
        uint128 principal,
        uint128 collateralSeized,
        uint128 lentCollateralSeized,
        uint128 collateralSharesSeized,
        uint256 scaledDebtRemoved,
        uint128 protocolFeeWriteOff
    );

    /**
     * @notice Emitted once per borrowed side per liquidation pass that moved, after the junior write-down committed.
     * @param isToken0 Whether token0 was the borrowed side (also inside `data`; indexed for per-side filtering).
     * @param data The pass summary + post-commit ledger snapshot ({LiquidationCommittedData}); one ABI tuple because
     * legacy codegen cannot emit 14 flat arguments (stack-too-deep).
     * @param collateralSharesSeized The collateral-side supply shares the pass's closed lent loans owned (Σ of the
     * closed ticks' `TickData.collateralShares`), re-homed whole into the collateral side's `reserveShares` — the
     * seizure's own share credit inside `data.collatReserveSharesAfter`, beside the non-lent subset's mint-like fold.
     */
    event LiquidationCommitted(bool indexed isToken0, LiquidationCommittedData data, uint128 collateralSharesSeized);

    /**
     * @notice Emitted when an exit or fill pays out an interest/growth leg, booking it onto the SIGNED net-interest
     * ledger `frontedYield` (a booking from a negative ledger consumes the prepaid credit before building a front).
     * @param isToken0 The side that paid the leg.
     * @param reason The fronting site ({FrontReason}); a swap's or fillTick's fills emit one `FILL` for all of them.
     * @param fronted The ledger increase the booking made (a `FILL`: the sum over the call's fills).
     * @param frontedYieldAfter The signed front ledger after the booking (a `FILL`: after the call's last fill).
     */
    event YieldFronted(bool isToken0, FrontReason reason, uint128 fronted, int128 frontedYieldAfter);

    /**
     * @notice Emitted when the signed front ledger decreases — realized by arriving supplier-net interest (repay, or
     * the wedge-share cash a proportional mint pays in; past zero the decrease accrues the prepaid credit), credited
     * with the reserve a liquidation keeps in the pair for the senior book (`isLoss == false`), or written off as a
     * junior loss (liquidation, incl. the `totalBorrowed == 0` terminal zeroing of the positive part).
     * @param isToken0 The side whose ledger decreased.
     * @param unwound The decrease; where a repay or a liquidation's held reserve saturates the ledger at `int128.min`,
     * the supplier cash that arrived or the reserve held (above the actual decrease; `frontedYieldAfter` is exact).
     * @param frontedYieldAfter Post-op signed front ledger on this side.
     * @param isLoss Whether the unwind is a reserve-impairing write-off (liquidation) rather than a realization.
     */
    event FrontingUnwound(bool isToken0, uint128 unwound, int128 frontedYieldAfter, bool isLoss);

    /**
     * @notice Emitted when a side's surplus advance moves.
     * @param isToken0 The side whose advance moved.
     * @param surplusAdvanceAfter The side's surplus advance after the move.
     */
    event SurplusAdvanceUpdated(bool isToken0, uint128 surplusAdvanceAfter);

    /**
     * @notice The reserve heartbeat. GROUP-SYNC DOCTRINE: the pair's state is published in EIGHT dirty-tracked
     * groups ({ReserveSync} / {OracleSync} / {AccrualSync} / {FeeSync}, one per pair; {DebtSync} / {SharesSync}, one
     * per side); each op emits ONLY the groups it tagged in a transient-storage dirty bitmap, as its LAST events in
     * declaration order — apply the op's domain events first, then the group snapshots. {borrow} (both overloads) and
     * {transferLoan} (direct or through {executeFor}) call the owner's ERC-165 loan-transfer callback after their
     * snapshots; the reentrancy guard is still held, so the callback can only reach the unguarded {flashLoan} and
     * {invalidateNonces}, whose {FlashLoan} / {NoncesInvalidated} then follow the snapshots and move no group. No group
     * changes untagged. Most sites tag a group only when their write moves it; the known exceptions can republish a
     * group unchanged: a swap with no curve leg (its out side's {SharesSync}), an elapsed accrual with no debt
     * outstanding ({AccrualSync}), a liquidation pass that writes off no fee ({FeeSync}) or whose loss leaves the
     * borrowed side's share ledger untouched (that side's {SharesSync}), a burn that pays a dead side nothing (that
     * side's {SharesSync}), and a {forceRepeg} that does not commit ({ReserveSync}; its {OracleSync} is not a
     * republish, since the preamble moved the oracle and the profit checkpoint). A group can also return to its
     * pre-op values within one op: a liquidation that writes off the interest cut its own preamble booked publishes
     * an unchanged {FeeSync}. Every field is
     * a POST-op absolute (idempotent replay, last-wins PER GROUP), and each group's fields are chosen so its emitters
     * always have the underlying slots warm (no cold-load overhead). Fields that no group
     * carries are fully covered by domain events: `frontedYield0/1` by {YieldFronted}/{FrontingUnwound},
     * `lpTotalSupply` by {Mint}/{Burn} + the genesis lock's ERC-20 transfer. Two sub-unit remainders are published by
     * no event: `reserveDustFraction` (the reserve's, below {SharesSync}'s `reserveDust`) and `interestCutFraction`
     * (the protocol cut's). Each is under one raw unit of its side's token, so a replay of the LP claim basis can read
     * 1 raw unit LOW ({getMintBasis}/{previewMintBasis} are exact), and one of the suppliers' unpaid-interest
     * receivable 1 raw unit HIGH.
     * @param reserve0 The token0 pricing reserve.
     * @param reserve1 The token1 pricing reserve.
     * @param invariantD The cached Curve V2 invariant checkpoint (may lag mid-ramp; see {UniPoolPairRamp}).
     */
    event ReserveSync(uint128 reserve0, uint128 reserve1, uint256 invariantD);

    /**
     * @notice The repeg/oracle heartbeat (see {ReserveSync} for the group-sync doctrine): emitted only by the
     * paths that run the repeg engine — swap and {fillTick} commits ({UniPoolPairRepeg.tweakPrice}), {repegDonate},
     * {forceRepeg} whenever its preamble priced the reserves (committed or not: the preamble already moved the
     * oracle and the profit checkpoint), checkpoint refreshes (liquidation), and genesis. A mint or burn touches this
     * group only when it lowers the profit checkpoint onto the virtual price it leaves.
     * @param priceScale The Curve V2 price scale (coin0 per coin1, WAD).
     * @param lastPrices The stored post-trade marginal spot (coin0 per coin1, WAD), at the scale the trade executed
     * under: when a repeg commits in the same call it stays on the pre-repeg scale, not on `priceScale` above. On a
     * checkpoint refresh, the post-seizure spot the liquidation re-anchored it to.
     * @param priceOracle The internal repeg oracle (EMA of `lastPrices`, WAD) that `priceScale` chases.
     * @param virtualPrice The LP virtual price checkpoint (WAD).
     * @param xcpProfit The cumulative LP profit tracker (WAD; 1e18 == break-even).
     * @param bandSpot The committed reserves' marginal spot at `priceScale` (WAD): what the band anchors decay toward
     * until the next update ({UniPoolPairPriceEma._advanceBand}); zero when the committed curve is unpriceable.
     */
    event OracleSync(
        uint256 priceScale,
        uint256 lastPrices,
        uint256 priceOracle,
        uint256 virtualPrice,
        uint256 xcpProfit,
        uint256 bandSpot
    );

    /**
     * @notice The time-accrual heartbeat (see {ReserveSync} for the group-sync doctrine): emitted when the
     * `updateState` preamble advanced state over elapsed time (skipped on same-block follow-up ops unless a multiplier
     * reset is pending), when a swap's anchored curve leg moved a band anchor, and at genesis (the pair's t0
     * baseline). The band anchors are republished as stored, whether the preamble advanced them or held them. The
     * protocol cut's sub-unit remainder (`interestCutFraction`) is not carried (see {ReserveSync}).
     * @param interestMultiplier0 The token0 borrow interest multiplier `M` (RAY).
     * @param interestMultiplier1 The token1 borrow interest multiplier `M` (RAY).
     * @param supplyIndex0 The token0 supplier yield index `L` (RAY).
     * @param supplyIndex1 The token1 supplier yield index `L` (RAY).
     * @param priceBuy The lending band's upper anchor (WAD).
     * @param priceSell The lending band's lower anchor (WAD).
     * @param bandSpot The pre-op spot the preamble's advance decayed the anchors toward (WAD); zero when the advance
     * did not run this call (a same-block follow-up, genesis) or the curve was unpriceable.
     */
    event AccrualSync(
        uint256 interestMultiplier0,
        uint256 interestMultiplier1,
        uint256 supplyIndex0,
        uint256 supplyIndex1,
        uint256 priceBuy,
        uint256 priceSell,
        uint256 bandSpot
    );

    /**
     * @notice The protocol fee-pot heartbeat (see {ReserveSync} for the group-sync doctrine): emitted on every pot
     * or tracked-cut write — the continuous accrual cut, the swap fee, the borrow loan fee, the repay cut-cashing,
     * the liquidation write-off, and the distribution. The pots share storage slots with the reserves, so this
     * snapshot is always warm. The cash-backed reserve is `protocolFeesAccumulated − unrealizedInterestCut` per side.
     * @param protocolFeesAccumulated0 The token0 accumulated protocol fee pot.
     * @param unrealizedInterestCut0 The token0 slice of the pot booked on interest no borrower has paid yet.
     * @param protocolFeesAccumulated1 The token1 accumulated protocol fee pot.
     * @param unrealizedInterestCut1 The token1 slice of the pot booked on interest no borrower has paid yet.
     */
    event FeeSync(
        uint128 protocolFeesAccumulated0,
        uint128 unrealizedInterestCut0,
        uint128 protocolFeesAccumulated1,
        uint128 unrealizedInterestCut1
    );

    /**
     * @notice One token side's debt heartbeat (see {ReserveSync} for the group-sync doctrine): emitted when the
     * side's debt aggregates moved (borrow, repay, liquidation, the reset-guard dust wipe). Excludes the LP-fronted
     * receivable `frontedYield`, which is surfaced only via {YieldFronted}/{FrontingUnwound}; a consumer needing
     * `grossBorrowed = totalBorrowed + frontedYield` must fold those domain events in (they precede this snapshot).
     * @param isToken0 The mutated side.
     * @param totalBorrowed The side's total borrowed principal.
     * @param scaledBorrow The side's scaled-debt accumulator (aggregate debt = `scaledBorrow·M/RAY`).
     */
    event DebtSync(bool indexed isToken0, uint128 totalBorrowed, uint256 scaledBorrow);

    /**
     * @notice One token side's supply-shares heartbeat (see {ReserveSync} for the group-sync doctrine): emitted
     * when the side's share ledger moved (lend/unlend, supply, lent order place/fill/cancel, lent collateral,
     * mint, burn, liquidation, the swap share mirror, an accrual with the lent total past the lend budget). The
     * reserve's sub-unit remainder (`reserveDustFraction`) is
     * not carried (see {ReserveSync}).
     * @param isToken0 The mutated side.
     * @param reserveShares The side's LP-reserve holding in the supply pool (shares).
     * @param totalSupplyShares The side's total supply shares (reserve + order yield legs + lent collateral +
     * supply).
     * @param reserveDust The side's banked sub-share remainder (raw token units).
     */
    event SharesSync(bool indexed isToken0, uint128 reserveShares, uint256 totalSupplyShares, uint128 reserveDust);

    /**
     * @notice Emitted when a profit-gated repeg commits, re-centering `priceScale` toward the internal oracle.
     * @param priceScaleOld The price scale before the move (WAD).
     * @param priceScaleNew The committed price scale (WAD).
     * @param priceOracle The internal repeg oracle the scale moved toward (WAD).
     * @param invariantD The invariant re-solved at the new scale.
     * @param virtualPrice The LP virtual price after the move (WAD).
     * @param xcpProfit The cumulative LP profit tracker after the move (WAD).
     */
    event RepegCommitted(
        uint256 priceScaleOld,
        uint256 priceScaleNew,
        uint256 priceOracle,
        uint256 invariantD,
        uint256 virtualPrice,
        uint256 xcpProfit
    );

    /**
     * @notice Emitted when `forceRepeg` commits a step with the profit gate bypassed.
     * @param priceScaleOld The price scale before the move (WAD).
     * @param priceScaleNew The committed price scale (WAD).
     * @param priceOracle The internal repeg oracle the scale moved toward (WAD).
     * @param invariantD The invariant re-solved at the new scale.
     * @param virtualPrice The LP virtual price after the move (WAD).
     * @param xcpProfit The cumulative LP profit tracker at the time of the move (WAD, unchanged by the move).
     * @param valueLost The LP value the move burned (WAD, the invariant's value axis; 0 if it raised value instead).
     */
    event RepegForced(
        uint256 priceScaleOld,
        uint256 priceScaleNew,
        uint256 priceOracle,
        uint256 invariantD,
        uint256 virtualPrice,
        uint256 xcpProfit,
        uint256 valueLost
    );

    /**
     * @notice Emitted when `repegDonate` funds a repeg.
     * @param donor The caller who funded the donation.
     * @param amount0 The token0 amount donated.
     * @param amount1 The token1 amount donated.
     * @param priceScaleOld The price scale before the move (WAD).
     * @param priceScaleNew The committed price scale (WAD).
     */
    event RepegDonated(
        address indexed donor, uint128 amount0, uint128 amount1, uint256 priceScaleOld, uint256 priceScaleNew
    );

    /**
     * @notice Emitted when a DISCRETE reserve move (a liquidation commit) re-baselines the Curve checkpoint
     * outside the swap-path `tweakPrice` flow. `priceScale` never moves here.
     * @param invariantD The re-solved invariant checkpoint.
     * @param virtualPrice The re-baselined LP virtual price (WAD; a liquidation may legitimately decrease it).
     * @param xcpProfit The re-baselined cumulative profit tracker (WAD).
     * @param lastPrices The repeg oracle's zero-order hold after the refresh (WAD), re-anchored to the committed
     * spot.
     */
    event CurveCheckpointRefreshed(uint256 invariantD, uint256 virtualPrice, uint256 xcpProfit, uint256 lastPrices);

    /**
     * @notice Emitted with the full post-op {TickData} snapshot whenever a loan tick's aggregates change (borrow,
     * repay, loan move, collateral lend/unlend toggle).
     * @param tickId The tick PK (packed tick number + version).
     * @param isToken0 Whether the tick is on the token0 loan grid.
     * @param loans The number of loans in the tick.
     * @param amount The total amount of the borrowed token in this tick.
     * @param collateral The total amount of the collateral token for the loans in this tick.
     * @param lentCollateral The admitted-lent subset of `collateral`.
     * @param collateralShares The collateral-side supply shares the tick's lent loans own (Σ
     * `LoanInfo.collateralShares`), in lockstep with `lentCollateral`: the exact sum a liquidation of the tick
     * re-homes into the collateral side's `reserveShares`.
     * @param scaledDebt The tick's entry-basis scaled-debt slice of the side's `scaledBorrow`.
     */
    event TickDataUpdated(
        TickId indexed tickId,
        bool isToken0,
        uint256 loans,
        uint128 amount,
        uint128 collateral,
        uint128 lentCollateral,
        uint128 collateralShares,
        uint256 scaledDebt
    );

    /**
     * @notice Emitted when a limit order is placed at a static-B execution tick.
     * @param owner The maker who placed the order.
     * @param orderId The ID assigned to the new order.
     * @param data The order-defining data ({OrderPlacedData}), incl. the joined sub-bucket's packed `bucketTickId`,
     * the entry factor/acc anchors, and the post-op escrow aggregates.
     */
    event OrderPlaced(address indexed owner, uint256 indexed orderId, OrderPlacedData data);

    /**
     * @notice Emitted when a maker cancels a resting limit order, or settles a fully filled one with zero
     * amounts. It reports the PAYOUT and, in `data.pruned`, whether the record was deleted: a whole cancel prunes, a
     * slice leaves the order resting. A cancel also emits {OrderCollected} only when it settled filled output or
     * re-anchored a slice — the one event that carries the settled amounts and the rewritten anchors — so a whole
     * cancel that settled nothing is this event alone. Two entity-scoped, individually self-contained events.
     * @param owner The maker who placed and cancelled the order.
     * @param orderId The ID of the cancelled order.
     * @param data The payout and the removal marker ({OrderCancelledData}); one ABI tuple because legacy
     * codegen cannot emit the nine flat fields from the cancel frame (stack-too-deep).
     */
    event OrderCancelled(address indexed owner, uint256 indexed orderId, OrderCancelledData data);

    /**
     * @notice Emitted for each exec sub-bucket a swap or {fillTick} fills, before the call's {FillLedgersUpdated}.
     * @param bucketTickId The filled sub-bucket's PK (packed tick number + its version, before a close bumps it).
     * @param data The fill's amounts and the slot's fields as the fill leaves them ({OrderFilledData}).
     */
    event OrderFilled(TickId indexed bucketTickId, OrderFilledData data);

    /**
     * @notice Emitted once by a swap or {fillTick} that filled a sub-bucket, after its last {OrderFilled}.
     * @param inputIsToken0 Whether the filled makers' INPUT side is token0.
     * @param orderBalanceAfter The input side's order escrow aggregate after the fills.
     * @param lentOrderTotalAfter The input side's admitted-lent order occupancy after the fills.
     * @param fillClaimsOwedAfter The OUTPUT side's reserved fill claims aggregate after the fills.
     */
    event FillLedgersUpdated(
        bool inputIsToken0, uint128 orderBalanceAfter, uint128 lentOrderTotalAfter, uint256 fillClaimsOwedAfter
    );

    /**
     * @notice Emitted after an exec sub-bucket mutation that rewrites most of the slot — a resting-leg cancel, a
     * liquidity cell's booking or redemption: the sub-bucket's full factor/pot snapshot, a FRESH slot's on
     * {ExecBucketPotUpdated}. Every other mutation carries the fields it wrote on its own event — a placement on
     * {OrderPlaced}, a fill on {OrderFilled}, a rescale on {ExecBucketRescaled}, a partial collect's draw on
     * {OutputOwedUpdated}, a closed slot's settle on {ClosedSlotSettled} — and replaying all of them in log order
     * reproduces the current slot {getExecBucket}/{getExecBucketDead} return, exactly. No snapshot is of a closed
     * (version-bumped) slot: a whole consume reports it on {OrderFilled} (`data.massClosed`), its claimants' settles on
     * {ClosedSlotSettled}. An {OrderFilled} with `data.remainingFactorAfter` 0 and `data.massClosed` false drains the
     * slot in place: it keeps its version and is replayed as every field reset to 0, `scale` included, before the next
     * booking's events apply as on a fresh version.
     * @param bucketTickId The mutated sub-bucket's PK (packed tick number + the mutated slot's version).
     * @param data The snapshot ({ExecBucketData}), incl. the `(inputIsToken0, isLent)` key discriminators.
     */
    event ExecBucketUpdated(TickId indexed bucketTickId, ExecBucketData data);

    /// @notice A FRESH dead slot's {ExecBucketUpdated}: a cell pot alone at RAY; its snapshot's other fields are 0.
    /// @param bucketTickId The mutated sub-bucket's PK (packed tick number + the mutated slot's version).
    /// @param inputIsToken0 Whether the slot's maker INPUT side is token0.
    /// @param potNorm The pot norm, also `orderFixedNorm` and `filledYieldValue`; `remainingFactor` RAY unless it is 0.
    event ExecBucketPotUpdated(TickId indexed bucketTickId, bool inputIsToken0, uint256 potNorm);

    /**
     * @notice Emitted when a partial fill rescales a sub-bucket, after its {OrderFilled}: the slot's new scale, the
     * accumulator the ended scale closed at, and the lifted factor and floored norms the rescale wrote (no snapshot
     * follows a fill).
     * @param bucketTickId The rescaled sub-bucket's PK (packed tick number + version).
     * @param data The rescale data ({ExecBucketRescaledData}).
     */
    event ExecBucketRescaled(TickId indexed bucketTickId, ExecBucketRescaledData data);

    /**
     * @notice Emitted when an EXTERNAL counterparty fills the wall at one exec tick ({fillTick} — the RFQ
     * external execution). The per-bucket {OrderFilled} events are emitted alongside, exactly as for a swap-driven
     * fill; this one carries the filler-facing totals.
     * @param sender The external filler (paid the input, received the output).
     * @param isToken0Out Whether token0 was the filler's OUT token (== the filled maker-input grid).
     * @param tick The filled exec tick.
     * @param amountIn The gross IN-token amount charged to the filler (fee included, at the swap fee rate).
     * @param amountOut The OUT-token amount delivered (the filled maker input).
     * @param to The recipient of the output tokens.
     */
    event TickFilled(
        address indexed sender,
        bool isToken0Out,
        int24 indexed tick,
        uint128 amountIn,
        uint128 amountOut,
        address indexed to
    );

    /**
     * @notice Emitted by every {collectOrder} settle, pruning or not, and by a cancel that settled filled output or
     * re-anchored a slice; a whole cancel that settled nothing emits {OrderCancelled} alone, whose `pruned` is then
     * the removal marker. `data.pruned` says whether the record was deleted; when it survives, the same event
     * carries its stored fields as the call leaves them: a partial cancel rewrites the anchors, a collect only
     * re-snaps `yieldAccEntry`.
     * @param owner The maker who collected.
     * @param orderId The order collected.
     * @param data The settle breakdown ({OrderCollectedData}), incl. `pruned` and the order's post-call stored fields.
     */
    event OrderCollected(address indexed owner, uint256 indexed orderId, OrderCollectedData data);

    /**
     * @notice Emitted by a partial-fill collect that drew output from its live sub-bucket's reserved pot: the pot's
     * post-draw value, the one sub-bucket field a collect changes. A collect whose draw rounds to zero changes no
     * sub-bucket field and emits nothing here.
     * @param bucketTickId The sub-bucket's PK (packed tick number + version).
     * @param inputIsToken0 Whether the sub-bucket's maker INPUT side is token0 (the pot is in the OUTPUT token).
     * @param isLent Which sub-bucket (lent / non-lent).
     * @param outputOwed The reserved OUTPUT pot after the draw (`ExecBucket.outputOwed`; on a non-lent sub-bucket
     * also its `fixedOutputOwed`, which is the same pot).
     */
    event OutputOwedUpdated(TickId indexed bucketTickId, bool inputIsToken0, bool isLent, uint256 outputOwed);

    /**
     * @notice Emitted when a claimant of a closed (version-bumped) sub-bucket slot settles: the three fields the
     * settle moves, after it. At the last claimant the slot's custody and pot residue are released, so `outputOwed`
     * and `filledYieldValue` read 0. No snapshot is of a closed slot: the {OrderFilled} that closed it
     * (`data.massClosed`) carries the fields the close wrote, the slot's last live events every other field, and a
     * settle changes none of them.
     * @param bucketTickId The closed slot's PK (packed tick number + the pre-bump version).
     * @param inputIsToken0 Whether the slot's maker INPUT side is token0.
     * @param isLent Which sub-bucket (lent / non-lent).
     * @param count The claimants still to settle.
     * @param outputOwed The reserved OUTPUT pot after this settle (on a non-lent slot also its `fixedOutputOwed`).
     * @param filledYieldValue The slot's custody mirror after this settle (0 once the residue is released).
     */
    event ClosedSlotSettled(
        TickId indexed bucketTickId,
        bool inputIsToken0,
        bool isLent,
        uint64 count,
        uint256 outputOwed,
        uint256 filledYieldValue
    );

    /**
     * @notice Emitted when an order's ownership changed ({transferOrder}); its stored fields are otherwise unchanged.
     * @param orderId The order transferred.
     * @param from The previous owner.
     * @param to The new owner.
     */
    event OrderOwnershipTransferred(uint256 indexed orderId, address indexed from, address indexed to);

    /**
     * @notice Emitted when a dead-bucket fill re-rests the cell pot's tranche as the opposite leg at the same tick.
     * @param tick The filled (and flip-destination) tick.
     * @param fromToken0 Whether the FILLED (source) grid is token0.
     * @param flippedValue The output-token value moved into the cell (pot booking or idle leg).
     * @param idleValue The part of `flippedValue` parked in the cell's idle leg.
     * @param destVersion The destination dead sub-bucket version the pot booking rests under.
     */
    event OrderFlipped(
        int24 indexed tick, bool indexed fromToken0, uint128 flippedValue, uint128 idleValue, uint232 destVersion
    );

    /**
     * @notice Emitted when a flip parks in the cell's idle; a deposit and a close carry the cell on their own events.
     * @param tick The cell's tick.
     * @param totalShares Post-op outstanding shares.
     * @param idle0 Post-op parked token0.
     * @param idle1 Post-op parked token1.
     * @param generation Post-op generation (a deposit into a valueless cell bumps it and voids the older shares).
     */
    event FlipCellUpdated(int24 indexed tick, uint128 totalShares, uint128 idle0, uint128 idle1, uint64 generation);

    /**
     * @notice Emitted when a deposit mints cell shares to `owner`'s position at `tick`.
     * @param owner The position credited.
     * @param tick The cell's tick.
     * @param amount0 The token0 pulled.
     * @param amount1 The token1 pulled.
     * @param shares The shares minted.
     * @param positionShares The position's shares after the deposit.
     * @param generation The cell generation the position's shares belong to.
     * @param cellTotalShares The cell's outstanding shares after the deposit.
     * @param cellIdle0 The cell's parked token0 after the deposit.
     * @param cellIdle1 The cell's parked token1 after the deposit.
     */
    event LiquidityDeposited(
        address indexed owner,
        int24 indexed tick,
        uint128 amount0,
        uint128 amount1,
        uint128 shares,
        uint128 positionShares,
        uint64 generation,
        uint128 cellTotalShares,
        uint128 cellIdle0,
        uint128 cellIdle1
    );

    /**
     * @notice Emitted when `owner` redeems cell shares at `tick` as that share of each cell leg.
     * @param owner The position's owner.
     * @param tick The cell's tick.
     * @param sharesBurned The shares redeemed.
     * @param sharesLeft The position's shares after the redemption.
     * @param paid0 The token0 paid.
     * @param paid1 The token1 paid.
     * @param cellTotalShares The cell's outstanding shares after the redemption.
     * @param cellIdle0 The cell's parked token0 after the redemption.
     * @param cellIdle1 The cell's parked token1 after the redemption.
     */
    event LiquidityRedeemed(
        address indexed owner,
        int24 indexed tick,
        uint128 sharesBurned,
        uint128 sharesLeft,
        uint128 paid0,
        uint128 paid1,
        uint128 cellTotalShares,
        uint128 cellIdle0,
        uint128 cellIdle1
    );

    /**
     * @notice Emitted when cell shares at `tick` move from `from`'s position to `to`'s, the cell unchanged.
     * @param from The position debited.
     * @param to The position credited.
     * @param tick The cell's tick.
     * @param shares The shares moved.
     * @param fromShares The debited position's shares after the move.
     * @param toShares The credited position's shares after the move.
     * @param generation The cell generation both positions' shares belong to.
     */
    event LiquidityTransferred(
        address indexed from,
        address indexed to,
        int24 indexed tick,
        uint128 shares,
        uint128 fromShares,
        uint128 toShares,
        uint64 generation
    );

    /**
     * @notice Emitted when a new Curve V2 `A`/`gamma` ramp is started.
     * @param initialAnn The `ann` value the ramp starts from (the current interpolated value at start time).
     * @param initialGamma The `gamma` value the ramp starts from.
     * @param futureAnn The `ann` value the ramp is moving toward.
     * @param futureGamma The `gamma` value the ramp is moving toward.
     * @param futureAGammaTime The timestamp at which the ramp completes.
     */
    event AGammaRampStarted(
        uint64 initialAnn, uint64 initialGamma, uint64 futureAnn, uint64 futureGamma, uint64 futureAGammaTime
    );

    /**
     * @notice Emitted when an in-progress `A`/`gamma` ramp is stopped, freezing at the current interpolated value;
     * also emitted from `announceParams` as the genesis resting-state baseline.
     * @param ann The `ann` value the ramp is frozen at.
     * @param gamma The `gamma` value the ramp is frozen at.
     */
    event AGammaRampStopped(uint64 ann, uint64 gamma);

    /// @dev The action cannot be performed by the caller.
    error UniPoolPairUnauthorized();

    /// @dev The delegation's nonce was already consumed or invalidated.
    error UniPoolPairInvalidNonce();

    /// @dev A delegation naming no executor is reusable, or pays someone other than its signer: it must be pinned.
    error UniPoolPairDelegationUnpinned();

    /// @dev A delegated action names a kind no door answers to.
    error UniPoolPairInvalidActionKind();

    /// @dev The burn would pay nothing at all, or nothing on a side whose claim basis is not empty (the burner's share
    /// of it rounds below one raw unit).
    error UniPoolPairInsufficientBurnedLiquidity();

    /// @dev The burn would leave the committed curve unpriceable where that harms whoever stays: either terminal
    /// (`OutOfBounds`, `OutOfRatio`) while loans are still open (liquidation prices nothing, or sweeps a whole
    /// side), or `OutOfRatio` while other LPs remain, whose exit it would close. Burn a different amount, or wait
    /// until the loans close.
    error UniPoolPairBurnUnpriceable();

    /// @dev Exit is closed while the committed curve is `OutOfRatio`: a pro-rata exit would leave the loss to
    /// the LPs who stayed.
    error UniPoolPairImpairedBurn();

    /// @dev A borrow or a loan move booked principal on a tick earlier in this transaction: burn first, or later.
    error UniPoolPairBurnAfterDebt();

    /// @dev A loan of this token was booked earlier in this transaction: its lent capital stays. Exit first, or later.
    error UniPoolPairLentExitAfterDebt();

    /// @dev Not enough tokens were provided to mint liquidity.
    error UniPoolPairInsufficientMintedLiquidity();

    /// @dev Not enough liquidity to perform the swap.
    error UniPoolPairInsufficientSwapLiquidity();

    /// @dev Junior entry and exit are closed while this transaction's own preamble walk stopped before proving the
    /// backlog drained (absorption refusal, the tick budget, the pass bound, or a projected commit outside the
    /// curve's priceable domain): the ledger may still carry a pending write-down, so a mint or burn would price
    /// against an overstated basis, and a due loan above the walk's stop still reads as active to {transferLoan} and
    /// {moveLoanTick}.
    /// A swap taking OUT a parked side is closed too (the curve leg would sell that overstated reserve), past a
    /// tick-budget stop as well while that side still holds a due tick; the IN direction stays open. Cleared once a
    /// walk finishes — a later call, an unfenced one (a refilling swap, repay, `liquidate(iter)`) committing the
    /// drain, or inflow lifting the refusal. Exits stay open but front nothing on a parked side
    /// ({UniPoolPairClaim._supplierReceivable}).
    error UniPoolPairLiquidationParked();

    /// @dev A liquidation walk committed a state outside the curve's priceable domain after its plan
    /// ({UniPoolPairLiquidatePreview.planLiquidation}) projected an in-domain end state — a plan/commit divergence,
    /// never an expected path: the plan parks such walks before any tick settles.
    error UniPoolPairLiquidationUnpriceable();

    /// @dev A retained LP fee would grow the reserve into a non-priceable curve (`_tryGetD` rejects the committed
    /// state) on a pure wall-harvest leg (zero-residual swap or tick fill) that carries no other priceability
    /// guard — the fee commit is refused so a voluntary action can never freeze a priceable pool.
    error UniPoolPairFeeCommitUnpriceable();

    /// @dev A surplus skim ran while a flash loan's principal was out of the balance it values.
    error UniPoolPairSurplusDuringFlash();

    /// @dev A payout the side cannot fund and the collective front cannot advance — the front admits nothing while
    /// this transaction's preamble walk left the side parked. Raised on every lent-escrow class (order escrow, loan
    /// collateral AND standalone supply), on a liquidity position's close, and on a maker collecting filled
    /// output — retry once repayments or inflows free the liquidity, or the backlog drains.
    error UniPoolPairInsufficientLiquidity();

    /// @dev A voluntary lent exit would push the side past its two-bucket borrow capacity
    /// (`borrowLimitBps·pricingReserve + lendBorrowBps·lentTotal < totalBorrowed + frontedYield`) — withdraw a
    /// smaller amount or retry once repayments restore the headroom.
    error UniPoolPairLentCapacityExceeded();

    /// @dev The flashloan token is not one of the pair's two tokens.
    error UniPoolPairFlashInvalidToken();

    /// @dev A flash re-entered `flashLoan` on THIS pair during an in-flight flash (nested flash). The callback may
    /// re-enter swap/borrow/repay/lend on this pair (unless the flash runs under another call's held guard), but not
    /// another flash — the self-lock forbids nesting.
    error UniPoolPairFlashNested();

    /// @dev The callback did not transfer the expected amount of tokens.
    error UniPoolPairInsufficientPayment();

    /// @dev The collateral pull (a borrow's collateral and loan fee, or a move's top-up) did not arrive exactly.
    error UniPoolPairInsufficientLoanFee();

    /// @dev A burn would leave a side it pays out of with its debt above that side's borrow cap.
    error UniPoolPairStateBorrowedExceedsMax();

    /// @dev The provided timestamp is too old.
    error UniPoolPairTimestampTooOld();

    /// @dev The provided amount is invalid.
    error UniPoolPairInvalidAmount();

    /// @dev The provided tick number is invalid.
    error UniPoolPairInvalidTick();

    /// @dev Address cannot be the zero address.
    error UniPoolPairZeroAddress();

    /// @dev `maTime` or `priceDecay` is zero at pair initialization; a zero `maTime` bricks the repeg EMA alpha,
    /// a zero `priceDecay` silently removes the band's protective lag ({UniPoolPairPriceEma._calcDecayedPrice}).
    error UniPoolPairZeroTimeWindow();

    /// @dev The receiver is the zero address, the pair for a surplus skim, or the sender for a liquidity or order
    /// transfer.
    error UniPoolPairInvalidTo();

    /// @dev The input amount is less than required to perform the swap.
    error UniPoolPairInsufficientInput();

    /// @dev The output amount is less than the given minimum amount.
    error UniPoolPairInsufficientOutput();

    /// @dev The spread between the buy/sell price and real price would exceed the threshold.
    error UniPoolPairExcessiveSpread();

    /// @dev The Curve V2 LP virtual price decreased (must be non-decreasing outside an A/gamma ramp).
    error UniPoolPairVirtualPriceDecreased();

    /// @dev The swap path is invalid.
    error UniPoolPairInvalidPath();

    /// @dev The pair address was not created through the factory.
    error UniPoolPairPairNotFound();

    /// @dev The sum of pool and liquidity provider fees exceeds maximum.
    error UniPoolPairFeeExceedsMax();

    /// @dev The collateral needed for this loan would overflow the tick data storage, so this tick cannot be used.
    error UniPoolPairCollateralOverflow();

    /// @dev The operation would push the folded balances (`pricingReserve + collateralBalance`, token1 valued at
    /// `priceScale`) past `MAX_D`, or token1's raw sum past `uint128.max`; a later liquidation folds the escrow into
    /// the reserve, which would then leave the scale the curve can solve.
    error UniPoolPairCollateralReserveOverflow();

    /// @dev The caller is not the owner of the loan (collateral lend/unlend is owner-only).
    error UniPoolPairNotLoanOwner();

    /// @dev The collateral is already in the requested lend state — the lend/unlend toggle is a no-op.
    error UniPoolPairCollateralLendUnchanged();

    /// @dev An explicit collateral lend cannot be admitted: the shared per-token budget is exhausted
    /// (first-come-first-served).
    error UniPoolPairLendBudgetExhausted();

    /// @dev The calculated collateral plus loan fee, or a move's top-up, exceeds the allowed slippage.
    error UniPoolPairCollateralSlippageExceeded();

    /// @dev The loan parameters array is empty.
    error UniPoolPairEmptyLoanParams();

    /// @dev The deadline for the operation has passed.
    error UniPoolPairDeadline();

    /**
     * @dev Cannot create or move a loan with this amount as there is not enough available liquidity on that tick or
     * tick range.
     * @param isToken0 Whether the loan was for token0.
     * @param tick The tick where a loan would be created or moved.
     * @param desiredAmount The amount of the loan which exceeds the available liquidity.
     * @param availableAmount The available amount on the tick or in the tick range containing the tick.
     */
    error UniPoolPairExceedsMaxBorrowable(bool isToken0, int24 tick, uint256 desiredAmount, uint256 availableAmount);

    /**
     * @dev Cannot place a LENT limit order of this size: the capacity model admits less on that execution tick or
     * across its tick range once the lent principal already resting there is netted off.
     * @param inputIsToken0 Whether the maker input (sold) token is token0.
     * @param tick The execution tick the order would rest at.
     * @param desiredAmount The lent principal that exceeds the admitted capacity.
     * @param availableAmount The capacity still admitted on the tick or in its containing tick range.
     */
    error UniPoolPairExceedsMaxLentOrder(
        bool inputIsToken0, int24 tick, uint256 desiredAmount, uint256 availableAmount
    );

    /// @dev `setLentOrderFactor` was passed a factor above the `MAX_LENT_ORDER_FACTOR_BPS` anti-fat-finger
    /// ceiling (zero is the deliberate DISABLED setting, always accepted).
    error UniPoolPairInvalidLentOrderFactor();

    /// @dev A borrow of this amount, or a move to a lower tick, would exceed the side's global liquidity limit.
    error UniPoolPairExceedsMaxTotalBorrow();

    /// @dev The resulting price is smaller than the tick grid's lowest price ({TickMath._minPrice}), or the genesis
    /// peg `priceScale` is smaller than {UniPoolPairConstants.MIN_PRICE_SCALE}.
    error UniPoolPairPriceTooSmall();

    /// @dev The loan does not exist: it was never opened, or it was fully repaid and its entry closed.
    error UniPoolPairLoanNotFound();

    /// @dev A loan batch's detail does not hash to its record.
    error UniPoolPairLoanBatchMismatch();

    /// @dev The loan was already liquidated.
    error UniPoolPairLoanLiquidated();

    /// @dev A loan move names the tick the loan already sits on.
    error UniPoolPairLoanTickUnchanged();

    /// @dev The loan's collateral is lent: a move resizes custody only, so it unlends first.
    error UniPoolPairLoanCollateralLent();

    /// @dev The deposit ratio is off the LP claim basis ({IUniPoolPairViews.previewMintBasis}) by more than one raw
    /// unit of each side: `|basis1·amount0 − basis0·amount1| > basis0 + basis1`.
    error UniPoolPairMintNotProportional();

    /// @dev The borrow's (or a lower tick's) collateral is below the equivalent AMM swap cost (slippage arbitrage).
    error UniPoolPairBorrowCostBelowSwap();

    /// @dev The entry point behind `flag` is paused on this pair ({setPaused}).
    /// @param flag The paused entry point's `pausedMask` bit; {transferSupply} reports both of its doors' bits.
    error UniPoolPairPaused(uint64 flag);

    /// @dev {setPaused} would leave a `PAUSE_LIQUIDATION_GROUP` bit set without every other bit: every entry point
    /// settles liquidations first, so liquidation only stops when everything does.
    error UniPoolPairInvalidPauseMask();

    /// @dev The limit order was not found, or the caller is not its owner.
    error UniPoolPairOrderNotFound();

    /// @dev An order batch's detail does not hash to its record.
    error UniPoolPairOrderBatchMismatch();

    /// @dev {transferOrder} was given a non-empty `data`: no recipient callback reads it.
    error UniPoolPairInvalidData();

    /// @dev The limit order was already fully filled (its bucket version is behind the tick's current version); there
    /// is nothing left to cancel — the maker collects the filled output instead.
    error UniPoolPairOrderFilled();

    /// @dev No fill has accrued to the limit order since it was placed or last settled (its sub-bucket's `yieldFillAcc`
    /// has not moved past `yieldAccEntry`). An accrual under one raw OUTPUT unit passes: the collect pays 0.
    error UniPoolPairNothingToCollect();

    /// @dev The requested A/gamma ramp duration is shorter than {CryptoSwapConstants-MIN_RAMP_TIME}.
    error UniPoolPairRampTimeTooShort();

    /// @dev The requested A/gamma ramp duration is longer than {CryptoSwapConstants-MAX_RAMP_TIME}.
    error UniPoolPairRampTimeTooLong();

    /// @dev The A/gamma ramp starts less than {CryptoSwapConstants-MIN_RAMP_TIME} after the previous ramp start,
    /// stop, or pair creation.
    error UniPoolPairRampTooSoon();

    /// @dev The A/gamma ramp stop found no ramp in progress (`block.timestamp >= futureAGammaTime`).
    error UniPoolPairNoRampInProgress();

    /// @dev The requested future `ann`/`gamma` falls outside the {CryptoSwapMath} safe domain.
    error UniPoolPairAGammaOutOfBounds();

    /// @dev The requested future `ann`/`gamma` changes by more than the allowed multiplicative step from the
    /// current (interpolated) value.
    error UniPoolPairAGammaChangeTooLarge();

    /// @dev The limit order's tick is on the already-crossed side of the current raw spot — a token0-sell wall must
    /// rest strictly BELOW spot, a token1-sell wall strictly ABOVE (`B == spot` counts as crossed).
    error UniPoolPairOrderWouldCross();

    /// @dev The supply satellites are already wired; {setSupplyTokens} is one-shot.
    error UniPoolPairSupplyTokensSet();

    /// @dev The LP token is already wired; {setLPToken} is one-shot.
    error UniPoolPairLPTokenSet();

    /// @dev The limit order's input is below the pair's minimum order size for that token side
    /// (`Storage.minTokenAmount0` / `Storage.minTokenAmount1` — anti dust-grief: under stale-priority a resting wall
    /// imposes a fill on the next opposing taker, so wei-dust walls must not be free to mass-place).
    error UniPoolPairOrderBelowMinimum();

    /// @dev The limit order's FULL input converts to zero raw units of the OUTPUT token at the tick's static price
    /// `B` (it could never pay its maker) — increase the input.
    error UniPoolPairOrderOutputZero();

    /// @dev A LENT limit order's yield leg mints zero supply shares at the current index (`inputAmount·RAY/L`
    /// floors to 0) — it would rest with no fillable/redeemable value yet debit its full principal on cancel;
    /// increase the input or place non-lent.
    error UniPoolPairOrderSharesZero();

    /// @dev The tick's live execution sub-bucket is depleted below the minimum join factor — retry once a crossing
    /// swap resets the bucket, or place at another tick.
    error UniPoolPairOrderTickExhausted();

    /// @dev A `lendFactorBps` passed to `setLendFactor` exceeds the anti-fat-finger guard (`MAX_LEND_FACTOR_BPS`).
    error UniPoolPairLendFactorExceedsMax();

    /// @dev A min-order floor whose VALUE-equivalent (`minTokenAmount · precision`) is below
    /// `MIN_TOKEN_AMOUNT_VALUE_FLOOR` — the ECONOMIC duty. Same predicate at `setMinTokenAmount` and at `initialize`.
    error UniPoolPairMinTokenAmountBelowFloor();

    /// @dev A min-order floor whose RAW UNIT COUNT is below `MIN_TOKEN_AMOUNT_RAW_UNITS` — the SAFETY duty, which the
    /// value floor cannot serve because it scales with decimals and the fillable fraction does not. Same predicate
    /// at `setMinTokenAmount` and at `initialize`.
    error UniPoolPairMinTokenAmountBelowRawFloor();
    /// @notice Thrown when a pair is created on a token whose `decimals()` is unreadable or outside the admissible
    /// band.
    error UniPoolPairTokenDecimalsOutOfBand();
    /// @notice Thrown when a pair is created on a token whose `symbol()` is missing, empty or not printable text.
    error UniPoolPairTokenSymbolUnreadable();

    /// @dev An invalid sweep tick-fill band: `maxFillTicks == 0`, `minFillTicks > maxFillTicks`, or
    /// `maxFillTicks > HARD_MAX_FILL_TICKS`. Same predicate at `setFillTicks` and at `initialize`.
    error UniPoolPairInvalidFillTicks();

    /// @dev A maker-fee share passed to `setMakerFees` exceeds `PIPS` — the maker cannot take more than the whole LP
    /// fee of its fill (the LP reserve must keep a non-negative complement).
    error UniPoolPairMakerFeeShareExceedsMax();

    /// @dev A protocol fee threshold's digit exceeds 127 or its exponent 31, the widths of its 12-bit word.
    error UniPoolPairInvalidProtocolFeeThreshold();

    /// @dev `setRepegParams` was passed an out-of-bounds set: `allowedExtraProfit` or `adjustmentStep` at/above WAD
    /// (whole-unit fractions), `maTime < MIN_MA_TIME` (the oracle-EMA alpha denominator — would brick repeg), or
    /// `maTime > MAX_MA_TIME`, which `initialize` refuses too (the field is 48 bits wide).
    error UniPoolPairInvalidRepegParams();

    /// @dev `setPriceDecay` was passed zero (never a divisor — a zero silently removes the band's protective
    /// lag) or a window above `MAX_PRICE_DECAY`.
    error UniPoolPairInvalidPriceDecay();

    /// @dev `repegDonate` did not move `price_scale`: the donated reserves are unpriceable, no candidate step exists
    /// (`previewRepeg().repegAvailable_` false), the profit gate still fails, or the block already spent its one step.
    error UniPoolPairRepegDonationInsufficient();

    /// @dev {placeLiquidity} would mint fewer shares than `minShares`.
    error UniPoolPairLiquiditySlippage();

    /// @dev {closeLiquidity} or {transferLiquidity} found no live shares in the actor's position at the tick.
    error UniPoolPairLiquidityPositionNotFound();

    /// @dev The borrowed principal is below the side's anti dust-grief floor (`Storage.minTokenAmount0` /
    /// `Storage.minTokenAmount1`): every open tick is per-tick work in the liquidation cascade, so a loan must
    /// carry at least the pair's minimum position size. Also raised by a partial {repay} whose residual
    /// principal, counted from the requested amount, would fall below that floor.
    error UniPoolPairBorrowBelowMinimum();

    /// @dev The collateral the loan would post is below the anti dust-grief floor `MIN_COLLATERAL_RAW_UNITS`
    /// (1000 raw units, decimals-independent). The amount is derived from `amountOut` and the
    /// liquidation tick rather than named by the caller, so a lopsided decimal pair can otherwise derive a
    /// collateral of a single raw unit; such a position sits below one supply share from the first accrual step
    /// onward, which denies {lendCollateral} until a {moveLoanTick} to a higher tick tops the collateral up — that
    /// opt-in mints `floor(collateral·RAY/L)` shares against a monotone `L` and rejects a zero result. The floor is
    /// checked at borrow and at {moveLoanTick}: a partial {repay} releases collateral pro rata and can leave less,
    /// down to one unit.
    error UniPoolPairCollateralBelowMinimum();

    /**
     * @notice Initializes the pair with the given parameters.
     * @param params The parameters for initializing the pair.
     */
    function initialize(InitPairParams calldata params) external;

    /**
     * @notice Emits the tick grid ({TickGridSet}) and the parameter-update events for the pair's current
     * configuration without changing any state.
     * @dev This function can only be called by the factory, right after pair creation to announce the pair's parameter
     * baseline (after `PairCreated`, so indexers observe the pool before its parameters). It runs before the genesis
     * mint, which the creation pause would refuse, so its {PausedMaskUpdated} carries `0`; the pair leaves its creation
     * on the later `PausedMaskUpdated(PAUSE_ALL)`.
     */
    function announceParams() external;

    /**
     * @notice Wires the pair's two supply satellites ({IUniPoolSupplyToken}) — the factory's one-shot right after
     * creation. They are the sole callers of {transferSupply}, so the wiring never moves again.
     * @param supplyToken0 The token0-side satellite. Must not be the zero address.
     * @param supplyToken1 The token1-side satellite. Must not be the zero address.
     */
    function setSupplyTokens(address supplyToken0, address supplyToken1) external;

    /**
     * @notice Wires the pair's LP token ({IUniPoolLPToken}) — the factory's one-shot right after creation, before
     * the genesis mint. It is the only contract the pair mints and burns liquidity through.
     * @param lpToken The LP token. Must not be the zero address.
     */
    function setLPToken(address lpToken) external;

    /**
     * @notice Adds liquidity to the pool.
     * @dev Should be called from a contract that makes safety checks, like the {UniPoolRouter}.
     * The payment is pulled before any mint write: during the payment callback the ledger and pricing views return the
     * pre-mint state, and only the balance-derived views see the payment land. Reverts {UniPoolPairInvalidTo} when `to`
     * is the zero address, and
     * {UniPoolPairPriceTooSmall} when a genesis peg `value0 · WAD / value1` sits below
     * {UniPoolPairConstants.MIN_PRICE_SCALE} (below it an accepted curve state can floor the spot to zero).
     * @param amount0 Amount of token0 to add.
     * @param amount1 Amount of token1 to add.
     * @param to Address receiving the LP tokens.
     * @param data The additional data required to perform the token transfer with the callback.
     * @return liquidity_ Amount of LP tokens minted.
     */
    function mint(uint128 amount0, uint128 amount1, address to, bytes calldata data)
        external
        returns (uint256 liquidity_);

    /**
     * @notice Removes liquidity from the pool by burning `lpAmount` of the actor's LP tokens — the caller's, or a
     * delegation's signer's ({executeFor}, the `BURN` {ActionKind}).
     * @dev Should be called from a contract that makes safety checks, like the {UniPoolRouter}.
     * It reverts on an excessive loan utilization, and after a borrow or a loan move earlier in the transaction.
     * @param lpAmount Amount of the actor's LP tokens to burn.
     * @param to Address receiving the withdrawn tokens (`address(0)` = the actor).
     * @return amount0_ Amount of token0 returned.
     * @return amount1_ Amount of token1 returned.
     */
    function burn(uint256 lpAmount, address to) external returns (uint128 amount0_, uint128 amount1_);

    /**
     * @notice Swaps an exact input amount of one token for as much of the other as possible; reverts if the output
     * is below `params.amountOut`.
     * @param params The swap parameters.
     * @dev The pair calls the `msg.sender`'s callback to retrieve the tokens, after the swap's writes and the output
     * transfer: during it the ledger and pricing views return the post-swap state. Reverts
     * `UniPoolPairLiquidationParked` when the preamble's liquidation walk left the OUT side parked, past a tick-budget
     * stop as well while that side still holds a due tick (its reserve still carries a write-down the walk did not
     * settle); the opposite direction refills that side and stays open.
     */
    function swap(SwapParams calldata params) external;

    /**
     * @notice {swap} capped at a caller-supplied number of order-bearing ticks, clamped to the pair's band.
     * @param params The swap parameters.
     * @param maxFillTicks The caller's requested tick-fill cap (clamped to the pair's `[minFillTicks, maxFillTicks]`).
     */
    function swap(SwapParams calldata params, uint16 maxFillTicks) external;

    /**
     * @notice {swap} with the caller's hint: `kStar`, the in-path wall count it expects the swap to fill — the walls
     * past the stale prefix the split plan fills ({IUniPoolPairViews.quoteSwapPlan}). The hint moves where the
     * boundary search starts, never what the swap books: a wrong, stale or garbage hint costs gas, nothing else.
     * @param params The swap parameters.
     * @param kStar The in-path wall count the caller expects the swap to fill.
     * @return amountOut_ The total output delivered.
     */
    function swapWithHint(SwapParams calldata params, uint16 kStar) external returns (uint128 amountOut_);

    /**
     * @notice Fills the order wall resting at `params.tick` at its static price `B` with the caller's own assets —
     * EXTERNAL execution (RFQ): wherever the pool spot is, under {swap}'s spread guard; the maker's contract is
     * the price, and past the guard the timing gate is economic (a filler only profits when `B` beats their market
     * plus the fee). The makers are paid exactly as by a swap-driven fill (reserved output, collected via
     * {collectOrder}; a flipped tranche's proceeds and maker fee re-rest in the flip cell instead); the retained LP
     * fee is the only reserve move, but the fill runs {swap}'s full post-trade pass — oracle EMA advance, profit
     * accrual, D checkpoint and a possible `priceScale` repeg.
     * @dev The fee is {swap}'s rate, charged only on the used portion. Reverts {UniPoolPairInvalidAmount},
     * {UniPoolPairInsufficientOutput} (nothing fillable, or below `params.amountOut`), {UniPoolPairInvalidTo},
     * {UniPoolPairCollateralReserveOverflow}, {UniPoolPairExcessiveSpread}, {UniPoolPairFeeCommitUnpriceable},
     * {UniPoolPairInsufficientInput}, and {TickMath.TickMathInvalidTick} outside the grid's closed
     * `[minTick, maxTick]`: the ceiling tick, where no order rests, is priced and finds nothing fillable.
     * @param params The fill parameters ({FillTickParams}).
     * @return amountOut_ The OUT-token amount delivered to `params.to` (the filled maker input).
     * @return amountInUsed_ The gross IN-token amount pulled from the caller (`<= params.amountIn`).
     */
    function fillTick(FillTickParams calldata params) external returns (uint128 amountOut_, uint128 amountInUsed_);

    /**
     * @notice Fills each wall of `fills` in order as {fillTick} would, each offered what the earlier ones left of
     * `amountIn`.
     * @dev Each fill checks {fillTick}'s pause bit, runs its own entry preamble, pays its output and pulls its input
     * before the next one; the tagged `Sync` groups are emitted once, after the last fill. Reverts
     * {UniPoolPairInvalidAmount} on an empty list or once `amountIn` is spent, and as {fillTick} on any one fill.
     * @param isToken0Out Whether token0 is the OUT token of every fill.
     * @param amountIn The maximum GROSS input offered to the first fill.
     * @param fills The walls in fill order, each with its own output floor.
     * @param to The recipient of every fill's output.
     * @return amountOut_ The OUT-token amount delivered to `to` by all the fills.
     * @return amountInUsed_ The gross IN-token amount pulled from the caller by all the fills (`<= amountIn`).
     */
    function fillTicks(bool isToken0Out, uint128 amountIn, TickFill[] calldata fills, address to)
        external
        returns (uint256 amountOut_, uint128 amountInUsed_);

    /**
     * @notice Borrows a token from the pair, while providing the other token as collateral.
     * @dev The pair calls the `msg.sender`'s {IUniPoolPairBorrowCallback} when it reports that interface through
     * ERC-165, after every loan write: during it the views show the loan and its fee booked. Otherwise, the token
     * must be approved for spending.
     * If `params.owner` supports the {IUniPoolPairLoanTransferCallback} interface, the
     * {IUniPoolPairLoanTransferCallback-uniPoolPairLoanTransferCallback} callback will be executed.
     * @param params The parameters for the loan.
     * @return loanId_ The unique identifier for the loan.
     * @return collateral_ Amount paid as collateral (other token compared to borrowed token).
     * @return batch_ The loan's batch detail, which every later door on it takes back.
     */
    function borrow(BorrowParams calldata params)
        external
        returns (LoanId loanId_, uint128 collateral_, bytes memory batch_);

    /**
     * @notice Borrows a token from the pair, while providing the other token as collateral.
     * This function creates a loan for every element in the `loanParams` array.
     * @dev The pair calls the `msg.sender`'s {IUniPoolPairBorrowCallback} when it reports that interface through
     * ERC-165, after every loan write: during it the views show the loan and its fee booked. Otherwise, the token
     * must be approved for spending.
     * If `params.owner` supports the {IUniPoolPairLoanTransferCallback} interface, the
     * {IUniPoolPairLoanTransferCallback-uniPoolPairLoansTransferCallback} callback will be executed.
     * @param params The parameters for the loan.
     * @return loanIds_ The unique identifiers of every created loan.
     * @return collateral_ Amount paid as collateral (other token compared to borrowed token).
     * @return batch_ The loans' batch detail, which every later door on one of them takes back.
     */
    function borrow(BorrowMultipleParams calldata params)
        external
        returns (LoanId[] memory loanIds_, uint128 collateral_, bytes memory batch_);

    /**
     * @notice Repays the entirety or part of a loan; the actor (the caller, or a delegation's signer) must own it.
     * @dev The pair calls the `msg.sender`'s {IUniPoolPairRepayCallback} when it reports that interface through
     * ERC-165, after the debt write-off: during it the views show the loan repaid. Otherwise, the token must be
     * approved for spending. The released collateral's cash goes to `params.to` (`address(0)` names the owner); a
     * re-home credits the owner. Repaying a loan whose collateral is LENT releases it from the COLLATERAL side's lent
     * bucket and pays it ALL-OR-NOTHING: the grown share value cash-at-exit (fronting the yield it advances) when that
     * side can deliver it now — within its two-bucket capacity, and inside the payout base plus what the collective
     * can front — otherwise the released shares and their lent principal are RE-HOMED into the owner's supply
     * position on that side (emits {Supplied}; exit later via {unlendShares} under the normal lent-exit discipline)
     * and the released opt-in wedge, under one share price, is left to the pool. The release also re-homes after a
     * borrow or a loan move of the collateral token earlier in the transaction, while `lendBorrowBps` is nonzero.
     * `requireCash` refuses the re-home instead: the repay then reverts {UniPoolPairInsufficientLiquidity},
     * {UniPoolPairLentCapacityExceeded} or {UniPoolPairLentExitAfterDebt}, as {unlendCollateral} would. The route is
     * reported by {LoanRepaid}'s `collateralPayout` (0 on a re-home) and is chosen from live state; closing the debt
     * itself is never blocked unless cash is required. A partial repay must leave a live position: the residual
     * principal, counted from the requested amount (`loan.amount − params.amount`), stays at or above the side's
     * minimum position size (reverts {UniPoolPairBorrowBelowMinimum}) and the residual scaled-debt slice at or above
     * `MIN_SCALED_DEBT` (reverts {UniPoolPairInvalidAmount}); closing in full is always exempt. The principal written
     * off can round below the request, so a repay can be refused although the loan it would leave meets the minimum,
     * never the reverse. Lent collateral is released as its shares' image plus the opt-in wedge, both pro rata
     * (rounded down) on a partial slice, so a full close or an opt-out returns at most the posted custody plus its
     * shares' growth. A full repay CLOSES the loan's entry in its batch record, so repaying it again reverts
     * {UniPoolPairLoanNotFound}.
     * @param params The parameters of the repay action.
     * @param batch The loan's batch detail.
     * @return success_ Whether the loan could be repaid (true) or was liquidated (false) — in THIS transaction or an
     * earlier one; a liquidated loan is always reported, never reverted.
     * @return remainingAmount_ The remaining loan size.
     * @return batch_ The batch's detail after the repay.
     */
    function repay(RepayParams calldata params, bytes calldata batch)
        external
        returns (bool success_, uint256 remainingAmount_, bytes memory batch_);

    /**
     * @notice Opts an open loan's collateral INTO the shared per-token lend budget after the fact.
     * @dev The ONLY site that converts loan collateral into supply shares — `borrow` admits collateral as pure
     * custody and never converts, so "lent collateral" is literally `borrow` followed by this call. The shares'
     * price (rounded up) is booked as lent; the remainder stays the borrower's non-lent custody (`collateralWedge`).
     * First-come-first-served: reverts {UniPoolPairLendBudgetExhausted} if the shared budget cannot admit
     * it (no silent downgrade — this is an explicit action). The actor — the caller, or a delegation's signer —
     * must be the loan owner; reverts if already lent. A never-opened or fully-repaid loan reverts
     * {UniPoolPairLoanNotFound}, as {repay} does.
     * @param loanId The ID of the loan whose collateral to lend.
     * @param batch The loan's batch detail.
     * @return batch_ The batch's detail after the opt-in.
     */
    function lendCollateral(LoanId loanId, bytes calldata batch) external returns (bytes memory batch_);

    /**
     * @notice Opts an open loan's collateral OUT of the shared per-token lend budget after the fact.
     * @dev Burns the collateral's supply shares and frees its shared-budget occupancy, returning it to non-lent custody
     * without closing the loan. Block-and-retry: reverts {UniPoolPairInsufficientLiquidity} while the collateral is
     * borrowed out (spilled) and {UniPoolPairLentCapacityExceeded} while the exit would leave the side past its
     * two-bucket capacity — even fully cash-backed — until repayments restore it, and
     * {UniPoolPairLentExitAfterDebt} after a borrow or a loan move of the collateral token earlier in the transaction
     * while `lendBorrowBps` is nonzero. The actor — the caller, or a delegation's signer — must be the loan owner;
     * reverts if not lent. A never-opened or fully-repaid loan reverts {UniPoolPairLoanNotFound}, as {repay} does.
     * @param loanId The ID of the loan whose collateral to un-lend.
     * @param batch The loan's batch detail.
     * @return batch_ The batch's detail after the opt-out.
     */
    function unlendCollateral(LoanId loanId, bytes calldata batch) external returns (bytes memory batch_);

    /**
     * @notice Supplies `assets` as standalone lending liquidity — earn the supplier yield + add borrow capacity,
     * with no order and no loan.
     * @dev The ERC-4626 `deposit` half. Mints yield-earning supply shares and occupies the shared per-token lend
     * budget (order escrow + collateral + supply). ALL-OR-NOTHING first-come-first-served: reverts
     * {UniPoolPairLendBudgetExhausted} if the budget cannot admit the full amount. The token must be approved for
     * spending. Fungible per caller (additional deposits accumulate). Called by the side's supply satellite (its
     * ERC-4626 `deposit`), the pair pulls through {IUniPoolSupplyToken.pullAssets} instead: the satellite moves the
     * amount from its own caller straight to the pair.
     * @param isToken0 Whether to supply token0 (true) or token1 (false).
     * @param assets The raw underlying deposited — PULLED IN FULL. The shares are floored, so a caller whose amount
     * is not a whole multiple of the share price forfeits the remainder: up to one share (`< supplyIndex / RAY + 1`
     * wei) stays in the pair as un-reserved backing that no ledger claims: exits may spend it as cash, but no one
     * owns it until the admin surplus skim ({IUniPoolFactory.skimSurplus}) takes it out. Callers wanting an exact
     * round trip name the shares instead ({lendShares}).
     * @param to The position credited (`address(0)` = the caller); the pull is from the caller, or from the
     * satellite's caller.
     * @return shares_ The yield-earning supply shares minted to the caller (floored).
     * @return amount_ The principal CREDITED to the position — the shares' exact image, `<= assets`. The difference
     * is the forfeited remainder; it is pulled but never booked.
     */
    function lendAssets(bool isToken0, uint128 assets, address to) external returns (uint128 shares_, uint128 amount_);

    /**
     * @notice Mints exactly `shares` of standalone lending liquidity, charging what they cost.
     * @dev The ERC-4626 `mint` half, and the exact-round-trip door: the caller names the shares and pays their
     * ceiled price, so the forfeit is at most ONE WEI rather than {lendAssets}'s one share price. Same budget gate,
     * same parked fence, and the same pull through the satellite when the side's satellite calls (its `mint`).
     * @param isToken0 Whether to supply token0 (true) or token1 (false).
     * @param shares The supply shares to mint.
     * @param to The position credited (`address(0)` = the caller); the pull is from the caller, or from the
     * satellite's caller.
     * @return assets_ The underlying PULLED — the shares' price, ceiled, so the caller never underpays.
     * @return amount_ The principal CREDITED to the position — the shares' exact image, `>= assets_ - 1`.
     */
    function lendShares(bool isToken0, uint128 shares, address to) external returns (uint128 assets_, uint128 amount_);

    /**
     * @notice Redeems exactly `shares` of standalone supply, paid the underlying they redeem for.
     * @dev The ERC-4626 `redeem` half. Frees the burned shares' principal occupancy; the principal debit follows
     * the shares and rounds UP, so the position never keeps raw with no shares behind it. Pays the shares' whole
     * grown value, fronting the unfunded slice from the collective liquidity. Block-and-retry: reverts
     * {UniPoolPairInsufficientLiquidity} when the front cannot be advanced, and {UniPoolPairLentCapacityExceeded}
     * when the exit would leave the side past its two-bucket capacity — even fully cash-backed. Retry once
     * repayments restore it (the position is safe); size a partial exit with
     * {IUniPoolPairViews.getMaxUnlendShares}. Reverts {UniPoolPairLentExitAfterDebt} first after a borrow or a loan
     * move of this token earlier in the transaction while `lendBorrowBps` is nonzero: retry in a later transaction.
     * Inside a flash of this token the gates count the flashed principal as present, so this exit, like every lent
     * exit paid in cash ({unlendAssets}, {unlendCollateral}, a lent cancel or repay that takes the cash route), can
     * pass them and revert in the token's transfer with the token's own error.
     * @param isToken0 Whether to withdraw token0 (true) or token1 (false).
     * @param shares The supply shares to burn; must not exceed the position's balance — there is no clamp,
     * an over-sized request reverts {UniPoolPairInvalidAmount}. Size it with {getMaxUnlendShares}.
     * @param to The recipient of the payout (`address(0)` = the actor); the position drawn down is the actor's.
     * @return withdrawn_ The underlying paid to `to` — the shares' whole grown value.
     * @return amount_ The principal removed from the position.
     */
    function unlendShares(bool isToken0, uint128 shares, address to)
        external
        returns (uint256 withdrawn_, uint128 amount_);

    /**
     * @notice Withdraws exactly `assets` of standalone supply, burning the shares that cover them.
     * @dev The ERC-4626 `withdraw` half. The share burn is CEILED, so the caller receives `assets` exactly and
     * forfeits the sub-share overshoot — the mirror of {lendAssets}'s deposit remainder. A caller wanting the whole
     * value of its shares names the shares instead ({unlendShares}). Same block-and-retry gates as {unlendShares}.
     * @param isToken0 Whether to withdraw token0 (true) or token1 (false).
     * @param assets The underlying to receive; paid EXACTLY.
     * @param to The recipient of the payout (`address(0)` = the actor); the position drawn down is the actor's.
     * @return shares_ The supply shares burned — ceiled, so the burn covers the payout.
     * @return amount_ The principal removed from the position.
     */
    function unlendAssets(bool isToken0, uint128 assets, address to) external returns (uint128 shares_, uint128 amount_);

    /**
     * @notice Moves `shares` of standalone supply from `from`'s position to `to`'s as `from`'s {unlendShares} exit
     * then `to`'s {lendShares} deposit of the same shares, in one step and with no token moving: the side's supply
     * satellite ERC-20 transfer, and that satellite is the only caller.
     * @dev Reverts wherever that exit or that deposit would: `UniPoolPairPaused` (both bits) while either door is
     * paused, then the exit's gates on `from` — the same-transaction debt fence, the accrue + liquidation-settle
     * preamble, the payout base and fronting ceiling (`UniPoolPairInsufficientLiquidity`), the side's capacity
     * (`UniPoolPairLentCapacityExceeded`) — and the deposit's on `to`: the parked fence
     * (`UniPoolPairLiquidationParked`) and the lend budget (`UniPoolPairLendBudgetExhausted`). The principal leaves
     * `from` as the exit takes it, the exit books the shares' growth past it (`toUnderlying(shares, L) − principal`)
     * as it would pay it, and `to` is credited the shares and their image.
     * @param isToken0 Whether the moved position is on the token0 side.
     * @param from The position debited.
     * @param to The position credited. Must not be the zero address.
     * @param shares The supply shares moved; `0 < shares <= from's shares`.
     */
    function transferSupply(bool isToken0, address from, address to, uint128 shares) external;

    /**
     * @notice {unlendShares} with `owner` as the actor, as a delegation's signer is ({executeFor}): the side's supply
     * satellite ERC-4626 `redeem`, and that satellite is the only caller (it charges the share allowance). Checks the
     * door's pause bit first, then the caller.
     * @param isToken0 Whether to withdraw token0 (true) or token1 (false).
     * @param owner The position drawn down.
     * @param shares The supply shares to burn.
     * @param to The recipient of the payout (`address(0)` = `owner`).
     * @return withdrawn_ The underlying paid to `to` — the shares' whole grown value.
     * @return amount_ The principal removed from the position.
     */
    function unlendSharesFrom(bool isToken0, address owner, uint128 shares, address to)
        external
        returns (uint256 withdrawn_, uint128 amount_);

    /**
     * @notice {unlendAssets} with `owner` as the actor, as a delegation's signer is ({executeFor}): the side's supply
     * satellite ERC-4626 `withdraw`, and that satellite is the only caller (it charges the share allowance). Checks
     * the door's pause bit first, then the caller.
     * @param isToken0 Whether to withdraw token0 (true) or token1 (false).
     * @param owner The position drawn down.
     * @param assets The underlying to receive; paid EXACTLY.
     * @param to The recipient of the payout (`address(0)` = `owner`).
     * @return shares_ The supply shares burned — ceiled, so the burn covers the payout.
     * @return amount_ The principal removed from the position.
     */
    function unlendAssetsFrom(bool isToken0, address owner, uint128 assets, address to)
        external
        returns (uint128 shares_, uint128 amount_);

    /**
     * @notice Transfers the ownership of `loanId` to `to`; the actor — the caller, or a delegation's signer
     * ({executeFor}) — must be its owner.
     * @dev If `to` supports the {IUniPoolPairLoanTransferCallback} interface, the
     * {IUniPoolPairLoanTransferCallback-uniPoolPairLoanTransferCallback} callback will be executed.
     * Additionally, `to`⁠ receives the loan without consenting to it. Any address can unexpectedly receive a loan
     * position, which may alter their behaviour (e.g. a bot that automatically repays all loans it owns could be forced
     * to repay a loan it did not originally open). A never-opened or fully-repaid loan reverts
     * {UniPoolPairLoanNotFound}, as {repay} does; a liquidated one reverts {UniPoolPairLoanLiquidated}; any loan
     * reverts {UniPoolPairLiquidationParked} while the call's own liquidation walk is parked. Delegations
     * are per SIGNER, not per loan: moving a loan does not retire the mover's outstanding delegations on it (they
     * fail on ownership until it comes back) — invalidate the nonce to cancel one.
     * @param loanId The loan to transfer.
     * @param to The new owner; never `address(0)` ({UniPoolPairZeroAddress}).
     * @param batch The loan's batch detail.
     * @return batch_ The batch's detail after the transfer.
     * @return movedBatch_ The detail of the loan's own record when it left a batch of several, else empty.
     */
    function transferLoan(LoanId loanId, address to, bytes calldata batch)
        external
        returns (bytes memory batch_, bytes memory movedBatch_);

    /**
     * @notice Moves a loan to another liquidation tick in place; the actor (caller or delegation signer) must own it.
     * @dev Keeps the loan's id, principal and scaled debt (no interest settled, no loan fee) and prices its
     * collateral at the destination and the current penalty. A lower tick passes a new borrow's gates and may release;
     * a higher tick pulls what it lacks and hands back an excess only where those gates pass, else keeps it, and is
     * refused by them only on the destination's per-tick and per-range capacity, which both directions must fit. A
     * pull comes from `msg.sender` (its {IUniPoolPairBorrowCallback} with a zero fee, else `transferFrom`); a release
     * goes to `params.to`, the owner when zero. A lent collateral reverts {UniPoolPairLoanCollateralLent}: unlend, move
     * and lend in one {executeFor}. On an unpriceable committed curve both directions revert `CryptoSwapInvalidInput`,
     * as {borrow} does; {repay} still closes the loan.
     * @param params The move parameters.
     * @param batch The loan's batch detail.
     * @return collateral_ The loan's collateral after the move.
     * @return batch_ The batch's detail after the move.
     */
    function moveLoanTick(MoveLoanTickParams calldata params, bytes calldata batch)
        external
        returns (uint128 collateral_, bytes memory batch_);

    /**
     * @notice Runs `delegation.actions` in order, atomically, as `signer`: every owner-gated door they name (see
     * {ActionKind}) authorizes the signer in place of the caller, while the caller pays every token pull. A
     * non-empty `signature` must be the signer's — EOA or ERC-1271 — over {hashDelegation}; the caller must then be
     * `delegation.executor`, or anyone when it is `address(0)` — an unpinned one then names no recipient but zero or
     * the signer ({UniPoolPairDelegationUnpinned}); `delegation.deadline` must not have passed
     * ({UniPoolPairDeadline}); a one-shot delegation consumes its nonce, a `reusable` one requires it unconsumed
     * ({UniPoolPairInvalidNonce}) AND an executor ({UniPoolPairDelegationUnpinned}) — {invalidateNonces} retires
     * either. With `signer == msg.sender` and an EMPTY `signature` the caller batches its own actions, no check
     * applied. Any revert undoes the whole batch; an unknown kind reverts {UniPoolPairInvalidActionKind}, and a
     * repay whose loan was liquidated reverts {UniPoolPairLoanLiquidated} instead of reporting it — a batch never
     * lands halfway in silence.
     * @param signer The owner the actions run as.
     * @param delegation The actions, executor, nonce, deadline and reuse rule.
     * @param signature The signer's EIP712 signature over `signer` and `delegation`, or empty for the caller's own
     * batch.
     * @param batches The batch details of the loans and orders the actions touch, each once and in any order
     * (unsigned).
     * @return batches_ The same details after the actions, then the record of each loan or order a transfer moved out.
     */
    function executeFor(
        address signer,
        Delegation calldata delegation,
        bytes calldata signature,
        bytes[] calldata batches
    ) external returns (bytes[] memory batches_);

    /**
     * @notice Retires the caller's delegation nonces: every bit of `mask` in the 256-nonce word `wordPos` — the
     * cancel primitive for an outstanding {Delegation}, one-shot or reusable.
     * @param wordPos The word (`nonce >> 8`).
     * @param mask The bits to set (`1 << (nonce & 0xff)` per nonce).
     */
    function invalidateNonces(uint256 wordPos, uint256 mask) external;

    /**
     * @notice The EIP712 digest of `signer`'s {Delegation} under this pair's domain — what the signer signs for
     * {executeFor}. It names the signer, so a signature made for one account is valid for no other account of the
     * same key.
     * @param signer The account the delegation runs as.
     * @param delegation The delegation to hash.
     * @return digest_ The typed-data digest.
     */
    function hashDelegation(address signer, Delegation calldata delegation) external view returns (bytes32 digest_);

    /**
     * @notice Places a limit order that rests at a tick's static price `B` until the realized spot reaches it.
     * @dev The input token is pulled from the caller. Reverts {UniPoolPairInvalidTick} (tick outside the grid's
     * `[minTick, maxTick)` — the one domain of stored ticks, shared with borrow liquidation ticks; the ceiling is not
     * an order tick), {UniPoolPairOrderWouldCross}, {UniPoolPairOrderBelowMinimum},
     * {UniPoolPairOrderOutputZero}, or {UniPoolPairOrderTickExhausted} on an invalid placement.
     * @param inputIsToken0 Whether the deposited input is token0 (sell token0) or token1 (sell token1 / buy token0).
     * @param tick The tick whose static price `B` = `TickMath._calcPriceAtTick(tick, grid)` is the fixed execution
     * price, in the grid's `[minTick, maxTick)`.
     * @param inputAmount The input to deposit and rest — PULLED IN FULL (ERC-4626 `deposit`, the same trade
     * {lendAssets} books). On a LENT placement the ESCROW is the minted shares' floored image, so the maker forfeits up
     * to one share (`< supplyIndex / RAY + 1` wei) to un-reserved backing no ledger claims. A non-lent placement
     * escrows it verbatim and forfeits nothing.
     * @param isLent Whether to opt the order into lending (its input earns supplier yield and joins the side's
     * borrow capacity); reverts {UniPoolPairLendBudgetExhausted} if the shared per-token budget can't admit the full
     * amount.
     * @param owner The order's owner (`address(0)` = the caller); the input is always pulled from the caller.
     * @return orderId_ The unique identifier for the new order.
     * @return inputAmount_ The input ACTUALLY RESTED (`<= inputAmount`; equal when not lent). The pull is always
     * `inputAmount`; the difference is the forfeited remainder.
     * @return batch_ The detail of the order's record: a batch of one.
     */
    function placeOrder(bool inputIsToken0, int24 tick, uint128 inputAmount, bool isLent, address owner)
        external
        returns (uint256 orderId_, uint128 inputAmount_, bytes memory batch_);

    /**
     * @notice A resting PLAIN limit order's ONE exit door: `amountOut == 0` cancels the WHOLE position, `amountOut > 0`
     * takes that much resting value out and leaves the rest resting at a lowered anchor. Either way the filled output
     * is settled first and the reward-debt basis re-snapped. Routing is by lend status: a NON-LENT order exits its
     * resting principal REAL; a LENT order exits ALL-OR-NOTHING — its grown value in cash with the unrealized part
     * fronted from the collective liquidity when the side can deliver it now (within its two-bucket capacity, and
     * inside the payout base plus what the collective can front), otherwise its resting principal and shares re-homed
     * WHOLE onto the maker's supply position (emits {Supplied}; no cash leaves — exit later via {unlendShares}
     * under the normal lent-exit discipline), and re-homed too after a borrow or a loan move of the input token earlier
     * in the transaction while `lendBorrowBps` is nonzero. `requireCash` refuses the re-home: the cancel then reverts
     * block-and-retry — {UniPoolPairInsufficientLiquidity} when the front cannot be advanced,
     * {UniPoolPairLentCapacityExceeded} when the exit would leave the side past its two-bucket capacity,
     * {UniPoolPairLentExitAfterDebt} after that borrow or move. NEVER a minted claim for the resting leg. A slice
     * reverts {UniPoolPairOrderBelowMinimum} when the residue would land inside `(0, minTokenAmount0/1)` and
     * {UniPoolPairInvalidAmount} when `amountOut` exceeds the resting leg or would move no value at all; a fully-filled
     * order accepts the whole cancel only, `amountOut > 0` reverting {UniPoolPairOrderFilled}. Every leg the exit pays
     * — the resting cash, the settled filled output — goes to `to`; a re-homed position, like the order itself,
     * stays the maker's.
     * @dev Only the maker may cancel — directly, or through a delegation they signed ({executeFor}); a refused
     * cash-required lent cancel leaves the order intact and can be retried once repayments restore the
     * liquidity/capacity. `entryFactor` is never touched, so every aggregate decrement telescopes exactly across
     * any number of slices. A member whose resting floors to zero (a dust member of a deeply filled or rescaled
     * bucket) reads as filled: its whole cancel pays its filled output and no principal, and a slice reverts
     * {UniPoolPairInvalidAmount}. On a LENT order a nonzero `amountOut` is quantized UP to whole supply shares, so the
     * payout can exceed it by under one share price. A slice keeps in custody the CEILING of what its residue
     * reconstructs to, so it pays up to one wei under that: the wei leaves with the bucket's residue on a non-lent
     * order and stays reserved on a lent one.
     * @param orderId The ID of the order to cancel.
     * @param amountOut The resting value to take out, or 0 for the whole position.
     * @param requireCash Whether a LENT exit must pay cash: reverts instead of re-homing the resting shares.
     * @param to The recipient of every leg paid (cash, filled output; a re-home credits the maker); 0 = the actor.
     * @param batch The order's batch detail ({UniPoolPairOrderBatchMismatch} unless it hashes to its record).
     * @return cancelled_ The resting-leg value paid REAL this call (0 on a fully-filled settle and on a re-home).
     * @return batch_ The detail its record hashes after the cancel.
     */
    function cancelOrder(uint256 orderId, uint256 amountOut, bool requireCash, address to, bytes calldata batch)
        external
        returns (uint256 cancelled_, bytes memory batch_);

    /**
     * @notice Collects the filled OUTPUT of a (partially or fully) filled PLAIN limit order (the swap-hook fill).
     * @dev Only the maker may collect — directly, or through a delegation they signed ({executeFor}). The output is
     * the maker's reward-debt draw on the bucket's RESERVED output pool — `registered weight · (yieldFillAcc −
     * yieldAccEntry) / ACC_SCALE`, summed per scale with the weight floored by `SCALE_STEP` at each rescale since
     * the order's entry ({ExecBucketRescaled}), the kept output (proceeds + maker fee) of exactly the fills it rested
     * for, each at
     * that fill's own rates: fixed at fill time, NOT re-valued at the current index, NOT blended across supply-index
     * epochs and NOT moved by a later maker-fee change; a bucket-version mismatch means the order is 100% filled. The
     * output was reserved (senior, non-borrowable, physically backed by the taker's payment), so it is always paid
     * REAL and never gated by utilization; no deferred claim class exists. A collect re-snaps `yieldAccEntry` only:
     * the settled fills fall behind the snapshot, so a double-collect is impossible. It never re-anchors the order:
     * `inputAmount`, `inputShares` and `entryFactor` keep their values (only a partial cancel lowers the first two),
     * and the resting part is not stored but derived from the bucket's `remainingFactor`
     * ({UniPoolPairLimitOrderExit._restingAt}). A fully-filled order is pruned. A cancel of a partially-filled order
     * settles the filled output first, then returns the unfilled input. The filled output goes to `to`; the order
     * itself stays the maker's.
     * @param orderId The ID of the order to collect.
     * @param to The recipient of the filled output; 0 = the actor.
     * @param batch The order's batch detail ({UniPoolPairOrderBatchMismatch} unless it hashes to its record).
     * @return collectedOutput_ The real OUTPUT amount delivered this call.
     * @return claimedOutput_ Always 0 (the shortfall class is retired).
     * @return batch_ The detail its record hashes after the collect.
     */
    function collectOrder(uint256 orderId, address to, bytes calldata batch)
        external
        returns (uint256 collectedOutput_, uint256 claimedOutput_, bytes memory batch_);

    /**
     * @notice Transfers the ownership of `orderId` to `to`; the actor — the caller, or a delegation's signer
     * ({executeFor}) — must be its owner. Nothing else about the order changes: `to` now cancels and collects it.
     * @dev `to` receives the order without consenting to it, as {placeOrder} already allows through `owner`. The
     * order stays in its record when it is the record's only one, else it leaves it for a record of its own.
     * @param orderId The ID of the order to transfer.
     * @param to The new owner: neither zero nor the actor ({UniPoolPairInvalidTo}).
     * @param data Reserved for a recipient callback: must be empty ({UniPoolPairInvalidData}).
     * @param batch The order's batch detail ({UniPoolPairOrderBatchMismatch} unless it hashes to its record).
     * @return batch_ The detail its record hashes after the transfer.
     * @return movedBatch_ The detail of the order's own record when it left a batch of several, else empty.
     */
    function transferOrder(uint256 orderId, address to, bytes calldata data, bytes calldata batch)
        external
        returns (bytes memory batch_, bytes memory movedBatch_);

    /**
     * @notice Deposits into `tick`'s two-sided cell and credits `owner`'s position there with the cell shares the
     * deposit adds: an empty cell, or one that values to zero, takes one token; a one-sided cell takes its own
     * token; a two-sided cell takes both in its current ratio. A cell with shares takes only what the shares it
     * mints cost, up to the maximums.
     * @dev A single-token deposit meets {placeOrder}'s minimum, zero-output and anti-crossed gates; a two-sided one
     * needs the spot within one tick of the cell's price, or a crossed leg no taker can fill, which it tops up as
     * idle. The cell's pot rests at `B` in both grids and re-rests each filled leg's proceeds as the other leg in the
     * same transaction.
     * @param tick The cell's tick.
     * @param amount0Max The most token0 to pull.
     * @param amount1Max The most token1 to pull.
     * @param minShares The fewest shares to accept ({UniPoolPairLiquiditySlippage} below it).
     * @param owner The position credited (`address(0)` = the caller); the pull is always from the caller.
     * @return shares_ The shares minted.
     * @return amount0_ The token0 pulled.
     * @return amount1_ The token1 pulled.
     */
    function placeLiquidity(int24 tick, uint128 amount0Max, uint128 amount1Max, uint128 minShares, address owner)
        external
        returns (uint128 shares_, uint128 amount0_, uint128 amount1_);

    /**
     * @notice Redeems `fractionWad` of the actor's position at `tick` as that share of each cell leg, both tokens.
     * @dev All-or-nothing across both sides' escrow payout bases ({UniPoolPairInsufficientLiquidity},
     * block-and-retry). The position keeps the exact remainder; the last redeemer of a cell takes every leg whole.
     * @param tick The cell's tick.
     * @param fractionWad The fraction to close, WAD-scaled (nonzero, at most `1e18`).
     * @param to The recipient of both legs (`address(0)` = the actor).
     * @return amount0_ The token0 paid.
     * @return amount1_ The token1 paid.
     */
    function closeLiquidity(int24 tick, uint256 fractionWad, address to)
        external
        returns (uint256 amount0_, uint256 amount1_);

    /**
     * @notice Moves `shares` of the actor's live shares at `tick` to `to`'s position there; the cell is unchanged.
     * @dev Then calls `to`'s {IUniPoolPairLiquidityTransferCallback} when `to` reports it through ERC-165.
     * @param tick The cell's tick.
     * @param shares The shares moved: nonzero, at most the actor's live shares ({UniPoolPairInvalidAmount}).
     * @param to The position credited: neither zero nor the actor ({UniPoolPairInvalidTo}).
     * @param data Passed through to `to`'s callback.
     */
    function transferLiquidity(int24 tick, uint128 shares, address to, bytes calldata data) external;

    /**
     * @notice Places each entry as its single door would, in order, behind one entry preamble.
     * @dev Pulls once per token before any booking: every order's offer and every deposit's maxima; the maxima a
     * deposit leaves unused are paid back to the caller at the end. All or nothing. Each entry also checks the pause
     * bit of its single door ({placeOrder} or {placeLiquidity}). The preamble re-runs before each later entry when
     * the first leaves a side parked or a multiplier reset pending.
     * @param orders The entries: limit orders and liquidity-position deposits.
     * @param owner The owner of every order and position (`address(0)` = the caller); the pulls are from the caller.
     * @return firstOrderId_ The id the batch's first order took; the batch's order ids are consecutive. A batch of
     * deposits only takes no id: it returns the next unused one, and `batches_` is empty.
     * @return batches_ The details of the orders' records, one per ten orders in id order, each keyed by its first
     * order's id ({UniPoolPairOrderBatch.MAX_ORDERS}).
     */
    function placeOrders(OrderPlacement[] calldata orders, address owner)
        external
        returns (uint256 firstOrderId_, bytes[] memory batches_);

    /**
     * @notice Runs each exit as its door would, in order, behind one entry preamble.
     * @dev Each exit checks the pause bit of its own door; a run of liquidity closes pays once per token at its end.
     * The preamble re-runs before each later exit when the first leaves a side parked or a multiplier reset pending.
     * @param exits The exits: order cancels and collects, liquidity-position closes.
     * @param to The recipient of every leg paid (`address(0)` = the actor); a lent cancel's re-home credits the maker.
     * @param batches The batch details of the orders exited, each once and in any order.
     * @return batches_ The same details after the exits.
     */
    function exitOrders(OrderExit[] calldata exits, address to, bytes[] calldata batches)
        external
        returns (bytes[] memory batches_);

    /**
     * @notice Liquidates positions that have reached their liquidation threshold.
     * @dev This function processes a fixed amount of liquidations per call, `STANDALONE_LIQUIDATION_ITER`.
     * @return result_ The result of the liquidation process.
     */
    function liquidate() external returns (LiquidationResult memory result_);

    /**
     * @notice Liquidates positions that have reached their liquidation threshold.
     * @dev The keeper drain for a backlog too large for an entry point's bounded preamble: never reverts and
     * makes whatever progress absorption and the curve's priceable domain allow; the remainder stays unsettled for
     * the next call. A walk whose projected end state would leave the domain parks instead of committing. A side
     * still holding a due tick at the committed state, one this call's own commit armed included, returns `parked`.
     * @param iter The per-side tick budget; `0` still walks one tick whenever the walk commits at all.
     * @return result_ The result of the liquidation process.
     */
    function liquidate(uint256 iter) external returns (LiquidationResult memory result_);

    /**
     * @notice Advances the lending price band and re-accrues the supply index and interest multipliers.
     * @dev This function is called internally before each user action.
     */
    function updateState() external;

    /**
     * @notice Runs the entry-point preamble on its own: {updateState}, then the bounded plan-first liquidation
     * settle every state-changing action starts with.
     * @dev The exact-quote hook: an `eth_call` that runs this before {IUniPoolPairViews.quoteAmountOut} quotes the
     * state a same-block swap actually executes against ({IUniPoolQuoter.simulateAmountOut}). Permissionless.
     */
    function stabilize() external;

    /// @notice Transfers the REALIZED (physically-present) portion of the accumulated protocol fees to the fee
    /// collector and decrements the counters by exactly what was transferred; the cut booked on outstanding unpaid
    /// interest stays accumulated and realizes as borrowers repay. Pays a side below its threshold too.
    function distributeProtocolFees() external;

    /// @notice Donates `amount0`/`amount1` to the reserve to fund the profit-gated repeg; reverts unless it moves.
    /// @dev No deadline or minimum step, and any excess goes to the LPs (one minted just before included): size it
    /// from a same-block {IUniPoolPairViews.previewRepeg}, since the minimum moves with every swap and oracle advance.
    /// @param amount0 The token0 amount to donate.
    /// @param amount1 The token1 amount to donate.
    /// @return committed_ Always true: a donation that does not move `priceScale` reverts instead.
    function repegDonate(uint128 amount0, uint128 amount1) external returns (bool committed_);

    /// @notice Commits the repeg step toward the internal oracle without the profit gate; LPs bear the cost.
    /// @dev This function can only be called by the factory ({IUniPoolFactory.forceRepeg}).
    /// @return committed_ Whether a candidate step existed and committed.
    function forceRepeg() external returns (bool committed_);

    /// @notice Emitted on a native pair flashloan.
    /// @param borrower The address that took (and the callback fired on) the flash — `msg.sender` of `flashLoan`.
    /// @param token The loaned token.
    /// @param amount The loaned amount.
    /// @param fee The fee charged on top of the principal (0 on a zero-fee source).
    event FlashLoan(address indexed borrower, address indexed token, uint256 amount, uint256 fee);

    /// @notice The maximum a native flashloan can lend for `token` = the pair's FULL physical `balanceOf` (NOT netted
    /// against senior obligations, NOT `pricingReserve`): the atomicity (repaid-or-revert) protects every senior claim
    /// regardless of how much is lent, the standard EIP-3156 / Aave / Morpho bound. Zero for an unknown token and while
    /// `PAUSE_FLASH_LOAN` is set ({setPaused}), so an integrator probing it never calls a paused {flashLoan}.
    /// @param token The token to flash.
    /// @return max_ The full physical balance, or zero.
    function maxFlashLoan(address token) external view returns (uint256 max_);

    /// @notice The fee charged for flashing `amount` of `token` (currently always 0 — own-reserve, Morpho parity).
    /// @param token The token to flash.
    /// @param amount The amount to flash.
    /// @return fee_ The flash fee.
    function flashFee(address token, uint256 amount) external view returns (uint256 fee_);

    /// @notice Lends `amount` of `token` to the CALLER for one call (Morpho-style: no `receiver`, so the callback
    /// {IUniPoolFlashBorrower.onUniPoolFlashLoan} fires on `msg.sender` and can never be pointed at a third party). The
    /// caller must APPROVE `amount + fee`, which the pair PULLS before returning. The callback may re-enter
    /// swap/borrow/repay/lend on THIS pair (only a NESTED flash is forbidden, {UniPoolPairFlashNested}) when the flash
    /// is entered with the reentrancy guard clear: one taken inside another of this pair's callbacks inherits that
    /// call's held guard and reaches no guarded door. See {UniPoolPairFlash} for why same-pair composition is safe.
    /// @param token The token to flash (one of the pair's two tokens).
    /// @param amount The amount to flash (`<= maxFlashLoan(token)`); 0 is a no-op round trip, which reverts inside a
    /// token that rejects zero-value transfers.
    /// @param data Opaque data forwarded to the callback.
    function flashLoan(address token, uint256 amount, bytes calldata data) external;

    /**
     * @notice The pair's EIP-712 domain separator, the one a signed {Delegation} ({executeFor}) is verified
     * against.
     * @return separator_ The domain separator.
     */
    function DOMAIN_SEPARATOR() external view returns (bytes32 separator_);

    /**
     * @notice Sets the pair's capacity model.
     * @dev This function can only be called by the factory. The one slot gates NEW borrows, both {moveLoanTick}
     * directions AND NEW lent limit-order placements (see {ICapacityModel.grossBorrowCapacity} /
     * {ICapacityModel.grossOrderCapacity} for the per-domain trust envelopes); no other exit consults it, so no state
     * settlement is needed before swapping it.
     * @param capacityModel The new capacity model contract. Must not be the zero address.
     */
    function setCapacityModel(ICapacityModel capacityModel) external;

    /**
     * @notice Sets the address that will receive fees.
     * @dev This function can only be called by the factory.
     * @param feeCollector New address that will receive fees. Must not be the zero address.
     */
    function setFeeCollector(address feeCollector) external;

    /**
     * @notice Sets `lpSwapFeePips`, `protocolSwapFeePips`, `burnFeePips` and the protocol fee thresholds for this pair.
     * @dev This function can only be called by the factory.
     * @param lpSwapFeePips New fee going to liquidity providers.
     * @param protocolSwapFeePips New fee going to the protocol.
     * @param burnFeePips New burn fee retained in reserves when burning liquidity.
     * @param protocolFeeThresholds New thresholds: token0's 12-bit word in bits 0-11, token1's in bits 12-23.
     */
    function setFees(uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips, uint24 protocolFeeThresholds)
        external;

    /**
     * @notice Sets the dynamic-fee parameters (Curve V2 `out_fee` / `fee_gamma`). `swapFeeGamma == 0` disables the
     * dynamic fee (the LP fee stays the static `lpSwapFeePips`).
     * @dev This function can only be called by the factory (which validates the bounds and the
     * liquidation-penalty coupling on the worst-case fee
     * `lpSwapOutFeePips + protocolSwapFeePips + utilizationFeeMaxPips`).
     * @param lpSwapOutFeePips New LP fee bound at deep pool imbalance.
     * @param swapFeeGamma New dynamic-fee `fee_gamma` (WAD); LARGER is flatter, towards `mid_fee`.
     */
    function setDynamicFee(uint24 lpSwapOutFeePips, uint64 swapFeeGamma) external;

    /**
     * @notice Sets the per-lend-status maker-fee split: the share of a filled order's LP fee at the static mid rate
     * (`lpSwapFeePips` on its net maker output) redirected to its maker, keyed by the order's binary lend status. The
     * LP reserve keeps the rest, including any dynamic-fee premium, surcharge and gross-up.
     * @dev This function can only be called by the factory; reverts {UniPoolPairMakerFeeShareExceedsMax} if either
     * share exceeds `PIPS`.
     * @param makerFeeLentPips New share for filled lent (yield-earning) orders (<= PIPS).
     * @param makerFeeNonLentPips New share for filled non-lent orders (<= PIPS).
     */
    function setMakerFees(uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) external;

    /**
     * @notice Sets the utilization swap-fee surcharge parameters: the LP fee gains a surcharge on the direction that
     * drains a borrowed-out reserve, zero until the borrow utilization
     * (`(totalBorrowed + max(frontedYield, 0)) / sideCap`) passes `utilizationKinkBps`, then linear in the depletion
     * of the out-side pricing reserve up to `utilizationFeeMaxPips` once no free reserve is left; each swap pays the
     * ramp's mean over its own drain. `utilizationFeeMaxPips == 0` disables the surcharge.
     * @dev This function can only be called by the factory (which validates the bounds and the
     * liquidation-penalty coupling on the worst-case fee including the surcharge).
     * @param utilizationFeeMaxPips New LP surcharge at full depletion of the out-side pricing reserve.
     * @param utilizationKinkBps New out-side borrow utilization where the surcharge ramp starts (`>= BPS`).
     */
    function setUtilizationFee(uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps) external;

    /**
     * @notice Sets `protocolLoanFeePips` for the specified token.
     * @dev This function can only be called by the factory.
     * @param protocolLoanFeePips The value of the loan fee, in pips.
     * @param isToken0 Whether to update the fee for token0 (true) or token1 (false) loans.
     */
    function setProtocolLoanFeePips(uint24 protocolLoanFeePips, bool isToken0) external;

    /// @notice Sends a side's ownerless rounding surplus to `to` (factory only).
    /// @param isToken0 Whether to skim the token0 side.
    /// @param to The recipient of the surplus.
    /// @param maxAmount The most this call may send.
    /// @return skimmed_ The amount sent: `min(skimmable, maxAmount)`.
    function skimSurplus(bool isToken0, address to, uint256 maxAmount) external returns (uint256 skimmed_);

    /**
     * @notice Sets the interest rate parameters for the borrow curve.
     * @dev This function can only be called by the factory. Always accrues the pending window first (via
     * `updateState`), so the change applies prospectively: the elapsed window is priced at the OLD curve and the cut
     * booked on still-unpaid interest is not re-priced.
     * @param params The interest rate model parameters.
     * @param isToken0 True if interest rate of token 0 should be updated, false otherwise.
     */
    function setInterestRates(InterestParams calldata params, bool isToken0) external;

    /**
     * @notice Sets one token side's shared lend-budget factor: the lendable budget shared by order escrow, loan
     * collateral AND standalone supply caps at `lendFactorBps·pricingReserve/BPS`.
     * @dev This function can only be called by the factory; reverts {UniPoolPairLendFactorExceedsMax} above
     * `MAX_LEND_FACTOR_BPS`. No lower bound: zero, or any factor under the side's current occupancy, makes new
     * supply, lent orders and collateral opt-ins revert {UniPoolPairLendBudgetExhausted}, and the lent principal
     * past the budget stops counting toward the side cap (the borrow, loan-move, burn and lent-exit gates, the front
     * envelope and the interest rate read it) and stops taking a larger part of the interest (at zero the lent
     * shares earn none); repays and non-lent orders never read the factor, and placed positions stay. Runs the
     * accrual preamble (`updateState`) first: a
     * budget under the lent total also shrinks the rate's utilization denominator, so the pending window settles at
     * the old factor.
     * @param isToken0 Whether to update the token0 side (true) or the token1 side (false).
     * @param lendFactorBps The new shared lend-budget factor in basis points (<= `MAX_LEND_FACTOR_BPS`).
     */
    function setLendFactor(bool isToken0, uint32 lendFactorBps) external;

    /**
     * @notice Sets the maximum ratio of all liquidity that can be borrowed.
     * @dev This function can only be called by the factory. Always accrues the pending window first (via
     * `updateState`), so the elapsed window is priced at the OLD capacity.
     * @param borrowLimitBps Borrow limit expressed in basis points.
     */
    function setBorrowLimitBps(uint16 borrowLimitBps) external;

    /**
     * @notice Sets the borrowable fraction of the lent escrow: side capacity =
     * `borrowLimitBps·pricingReserve + lendBorrowBps·lentTotal`.
     * @dev This function can only be called by the factory; the factory bounds the value to `<= BPS` (`BPS` = the
     * whole lent escrow counts, 0 = the lent escrow adds no capacity). While it is nonzero a token's lent capital stays
     * for the rest of a transaction that booked a loan of it ({UniPoolPairLentExitAfterDebt}). Always accrues the
     * pending window first (via `updateState`), so the elapsed window is priced at the OLD capacity.
     * @param lendBorrowBps The new borrowable fraction of the lent escrow in basis points.
     */
    function setLendBorrowBps(uint16 lendBorrowBps) external;

    /**
     * @notice Sets the liquidation penalty.
     * @dev This function can only be called by the factory.
     * This percentage is added to the required collateral amount which is given to the LP in case of liquidation.
     * @param liquidationPenaltyBps Penalty fee in basis points applied to liquidated positions.
     */
    function setLiquidationPenaltyBps(uint16 liquidationPenaltyBps) external;

    /**
     * @notice Sets the maximum ratio that can be borrowed compared to the available liquidity (tick and tick range).
     * @dev This function can only be called by the factory. COUPLING: these ratios are also the lent-order gate's
     * base shape (`lentOrderFactorBps` scales them — see {setLentOrderFactor}), so changing them moves order
     * admission too.
     * @param maxBorrowPerTickBps Max borrow ratio per tick in basis points.
     * @param maxBorrowPerTickRangeBps Max borrow ratio per tick range in basis points.
     */
    function setMaxBorrowPerTickAndRange(uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) external;

    /**
     * @notice Sets the tick buffer.
     * @dev This function can only be called by the factory.
     * @param tickBuffer Minimum tick gap between the current tick and the liquidation tick.
     */
    function setTickBuffer(int16 tickBuffer) external;

    /**
     * @notice Sets the size of a tick range, keeping the grid's `lnBase`, `minTick` and `maxTick`.
     * @dev This function can only be called by the factory.
     * @param tickRangeSize New size of a tick range, in ticks (`1..TickMath.MAX_RANGE_SIZE`).
     */
    function setTickRangeSize(uint16 tickRangeSize) external;

    /**
     * @notice Sets the swap price tolerance.
     * @dev This function can only be called by the factory.
     * @param swapPriceToleranceBps Tolerance in basis points for price spread validation.
     */
    function setSwapPriceToleranceBps(uint16 swapPriceToleranceBps) external;

    /**
     * @notice Starts (or redirects) a Curve V2 `A`/`gamma` ramp toward new target values.
     * @dev This function can only be called by the factory. The ramp starts from the CURRENT interpolated value (so
     * redirecting an in-progress ramp composes correctly) and moves linearly toward `futureAnn`/`futureGamma`,
     * completing at `futureTime`. Reverts {UniPoolPairRampTooSoon} within {CryptoSwapConstants-MIN_RAMP_TIME} of the
     * previous ramp start, stop, or pair creation. Always runs `updateState` first, settling the pending band advance
     * at the pre-ramp shape.
     * @param futureAnn The `ann` value to ramp toward.
     * @param futureGamma The `gamma` value to ramp toward.
     * @param futureTime The timestamp at which the ramp completes; must be at least
     * {CryptoSwapConstants-MIN_RAMP_TIME} in the future.
     */
    function rampAGamma(uint64 futureAnn, uint64 futureGamma, uint64 futureTime) external;

    /**
     * @notice Stops an in-progress `A`/`gamma` ramp, freezing it at its current interpolated value.
     * @dev This function can only be called by the factory. Reverts {UniPoolPairNoRampInProgress} unless a ramp is
     * in progress. Restarts the {CryptoSwapConstants-MIN_RAMP_TIME} wait before the next {rampAGamma}. Runs no
     * `updateState`: the frozen shape prices the pending band advance at the same spot either way.
     */
    function stopRampAGamma() external;

    /**
     * @notice Sets the Curve V2 repeg parameters: the xcp-profit margin a repeg preserves, the minimum
     * `price_scale` move fraction, and the price-oracle EMA time window.
     * @dev This function can only be called by the factory; reverts {UniPoolPairInvalidRepegParams} unless
     * `allowedExtraProfit < WAD && adjustmentStep < WAD && MIN_MA_TIME <= maTime <= MAX_MA_TIME`. Gates FUTURE
     * repegs; the pending oracle-EMA window (anchored at `priceTimestamp`) re-prices at the new `maTime`.
     * @param allowedExtraProfit The new xcp-profit margin kept before a repeg may spend profit (WAD fraction).
     * @param adjustmentStep The new minimum `price_scale` move fraction per repeg (WAD fraction).
     * @param maTime The new price-oracle EMA time window in seconds (`MIN_MA_TIME..MAX_MA_TIME`).
     */
    function setRepegParams(uint64 allowedExtraProfit, uint64 adjustmentStep, uint64 maTime) external;

    /**
     * @notice Sets the lending price-band decay window: the seconds over which the band anchors decay linearly to
     * spot.
     * @dev This function can only be called by the factory; reverts {UniPoolPairInvalidPriceDecay} unless
     * `0 < priceDecay <= MAX_PRICE_DECAY`. Always runs `updateState` first, settling the pending band advance at
     * the OLD window.
     * @param priceDecay The new decay window in seconds (`1..MAX_PRICE_DECAY`).
     */
    function setPriceDecay(uint64 priceDecay) external;

    /**
     * @notice Sets one token side's minimum position size, in that token's RAW native units: the floor gating order
     * placement ({placeOrder}), the min-residual fill clamp (a fill leaves the bucket at least this much resting or
     * consumes it whole), the residue a partial {cancelOrder} leaves, the borrow principal ({borrow}), and the
     * residual a partial {repay} leaves behind.
     * @dev This function can only be called by the factory. The placement and borrow gates apply to FUTURE positions
     * only; the fill clamp and the partial-cancel and partial-repay residue gates read the floor LIVE, so a RAISE
     * reaches open positions: a bucket resting at or under the new floor fills only whole — a LENT one whose
     * delivery cap is under its resting fills nothing until the cap recovers or its makers cancel — and a partial
     * {cancelOrder} or {repay} that would leave less than the floor reverts. Full cancels and repays are not gated.
     *
     * The parameter carries TWO duties in TWO denominations, and RAISING IT TRADES ONE AGAINST THE OTHER:
     * - ECONOMIC (value-denominated, scales with decimals): a floor is what a dust order COSTS to place, so raising
     *   it makes dust-grief dearer. Bounded below by `MIN_TOKEN_AMOUNT_VALUE_FLOOR` on `minTokenAmount · precision`
     *   (reverts {UniPoolPairMinTokenAmountBelowFloor}).
     * - SAFETY (raw-unit-denominated, decimals-INDEPENDENT): the rounding a member of a deeply filled bucket can
     *   lose is counted in units of its leg — raw units on the non-lent leg, supply shares worth `L/RAY` raw on the
     *   lent one — under two on its resting, plus under one (at `B`) per rescale on its output, so the floor's raw
     *   magnitude bounds that loss relative to the smallest position. Bounded below by `MIN_TOKEN_AMOUNT_RAW_UNITS`
     *   (reverts {UniPoolPairMinTokenAmountBelowRawFloor}): under 0.2% of a minimum non-lent order that lives
     *   through no rescale.
     *
     * The two floors cross at 9 decimals: above it the value floor dominates, below it the raw floor does. A fill
     * leaves a bucket at least `max(minTokenAmount, resting · MIN_ENTRY_FACTOR / remainingFactor)` resting (`1e-9`
     * of it at a full factor, up to `1e-3` just above `RESCALE_FLOOR`) or takes it whole; the withheld residual
     * leaves via a whole-bucket fill or {cancelOrder} (always available), and a bucket rescaled under the factor
     * floor stays partially fillable for every later joiner.
     * @param isToken0 Whether to set the token0-grid floor (true) or the token1-grid floor (false).
     * @param minTokenAmount The new floor in that token's raw native units; must clear both floors.
     */
    function setMinTokenAmount(bool isToken0, uint128 minTokenAmount) external;

    /**
     * @notice Sets the LENT limit-order capacity factor: the order gate's effective ratios are the borrow
     * tick-shape ratios scaled by this factor ({ICapacityModel}).
     * @dev This function can only be called by the factory and applies to FUTURE placements only — a resting order
     * is never re-gated, so shrinking the factor can never block a fill, cancel or collect. Zero blocks LENT
     * placement entirely; above `MAX_LENT_ORDER_FACTOR_BPS` reverts {UniPoolPairInvalidLentOrderFactor}.
     * @param lentOrderFactorBps The new factor in basis points (`BPS` = order ratios == borrow ratios).
     */
    function setLentOrderFactor(uint32 lentOrderFactorBps) external;

    /**
     * @notice Sets the pair's sweep tick-fill cap band: the no-arg {swap} uses `maxFillTicks`; a caller-passed cap
     * clamps to `[minFillTicks, maxFillTicks]`.
     * @dev This function can only be called by the factory; reverts {UniPoolPairInvalidFillTicks} unless
     * `maxFillTicks != 0 && minFillTicks <= maxFillTicks && maxFillTicks <= HARD_MAX_FILL_TICKS`. Re-tunes a live
     * pair; the first cap arrives in {PairCreationConfig}.
     * @param minFillTicks The floor a caller-passed cap clamps up to (may be 0 to permit a pure-curve swap).
     * @param maxFillTicks The default cap and upper clamp (`1..HARD_MAX_FILL_TICKS`).
     */
    function setFillTicks(uint16 minFillTicks, uint16 maxFillTicks) external;

    /**
     * @notice Pauses (`paused`) or unpauses the entry points in `flags`; bits already in the target state are left as
     * they are.
     * @dev This function can only be called by the factory. A pure storage write (no accrual), so it works on a pair
     * whose state update reverts. One bit per entry point ({UniPoolPairConstants} `PAUSE_*`), except the two
     * {swap} overloads sharing `PAUSE_SWAP` and the two {liquidate} overloads sharing `PAUSE_LIQUIDATE`; each action
     * of {executeFor}, and each entry of {placeOrders} / {exitOrders}, checks its own door's bit on top of the
     * batch's. {moveLoanTick} takes `PAUSE_MOVE_LOAN_UP` or `PAUSE_MOVE_LOAN_DOWN` by direction, and
     * `PAUSE_MOVE_LOAN_DOWN` also stops a move up from handing back an excess (the loan keeps it). Without
     * reverting, `PAUSE_DISTRIBUTE_PROTOCOL_FEES` also makes {mint} and {burn} skip their fee payout. Operation
     * presets `PAUSE_*_GROUP`, and `PAUSE_ENTRY`, `PAUSE_EXIT`, `PAUSE_ALL`. Never paused: {updateState},
     * {invalidateNonces}, the LP token, views. {transferSupply} has no bit of its own: it pauses with
     * `PAUSE_UNLEND_SHARES` or `PAUSE_LEND_SHARES`, the doors it nets, so `PAUSE_ENTRY`, `PAUSE_EXIT` and `PAUSE_ALL`
     * each stop it. Reverts
     * {UniPoolPairInvalidPauseMask} if the result sets a `PAUSE_LIQUIDATION_GROUP` bit without every other bit.
     * @param flags The entry points to update.
     * @param paused True to pause them, false to unpause them.
     */
    function setPaused(uint64 flags, bool paused) external;
}
