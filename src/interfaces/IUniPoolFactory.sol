// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import "../UniPoolTypes.sol";
import { IUniPoolPair } from "./IUniPoolPair.sol";

/**
 * @title IUniPoolFactory
 * @notice Interface for the UniPool Factory contract which manages pair creation and settings.
 */
interface IUniPoolFactory {
    /**
     * @notice The storage struct for the factory state variables: the pair registry and the shared infrastructure
     * addresses. Economic parameters are per-pair creation inputs ({PairCreationConfig}), not factory state.
     * @dev This struct is stored at a fixed storage slot and accessed via assembly for upgradeable contract
     * compatibility; once a proxy is live, fields may only be APPENDED at the tail (append-only rule). The registry
     * mappings are grouped at the tail — this order is the baseline layout of the fresh deployment — and every one
     * of them is written under both token orderings, so the getters are order-insensitive without sorting.
     * @param allPairs An array containing all created pair addresses.
     * @param pairBeacon The beacon every pair ({IUniPoolPair}) proxies point at.
     * @param supplyTokenBeacon The beacon every supply satellite ({IUniPoolSupplyToken}) proxies point at — one
     * implementation for the ERC-20 face of every side of every pair, upgraded in one switch like the pairs.
     * @param lpTokenBeacon The beacon every LP token ({IUniPoolLPToken}) proxies point at, upgraded in one switch.
     * @param capacityModel The capacity model wired into new pairs at creation (see
     * {ICapacityModel.grossBorrowCapacity} and {ICapacityModel.grossOrderCapacity}).
     * @param feeCollector The address that will receive the protocol fees.
     * @param pairCount The number of pairs ever created for a token pair (tokenA => tokenB => count, both
     * orderings); it is also the next creation salt, so salts run `0, 1, 2, ...` per token pair.
     * @param pairBySalt The pair deployed under each creation salt of a token pair (tokenA => tokenB => salt => pair,
     * both orderings); entries are never re-pointed, so every generation stays reachable and all of them coexist.
     * @param isPair The set of every pair this factory ever created; written once at creation and never cleared, so
     * it names a pair by ADDRESS where the mappings above list the pairs of a token couple.
     * @param pairTier The tick tier each pair was created on; written once at creation.
     * @param correctionDelay The seconds between a held push and the first trade that can undo it, which the
     * tick-buffer coupling charges ({minTickBuffer}); written by {initialize} and {setCorrectionDelay}, never zero.
     * @custom:storage-location erc7201:UniPoolFactory.storage.main
     */
    struct Storage {
        address[] allPairs;
        address pairBeacon;
        address supplyTokenBeacon;
        address lpTokenBeacon;
        address capacityModel;
        address feeCollector;
        mapping(address => mapping(address => uint256)) pairCount;
        mapping(address => mapping(address => mapping(uint256 => address))) pairBySalt;
        mapping(address => bool) isPair;
        mapping(address => uint24) pairTier;
        uint64 correctionDelay;
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Events                                   */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Emitted when a UniPoolPair is created.
     * @param token0 The pair's token0, in the creator's order (no address sort).
     * @param token1 The pair's token1.
     * @param pair Address of the UniPoolPair created.
     * @param tier The tick tier the pair is created on: its grid step in hundredths of a basis point.
     * @param salt The creation salt — the pair's generation index for the token pair (`0` for the first pair, then
     * one more per creation).
     * @param totalPairs Number of UniPoolPair created so far.
     */
    event PairCreated(
        address indexed token0, address indexed token1, address pair, uint24 tier, uint256 salt, uint256 totalPairs
    );

    /**
     * @notice Emitted when the factory's borrow-capacity model for new pairs is updated.
     * @param capacityModel The new capacity model contract.
     */
    event CapacityModelUpdated(address indexed capacityModel);

    /**
     * @notice Emitted when the `feeCollector` is updated.
     * @param feeCollector The new fee collector address.
     */
    event FeeCollectorUpdated(address indexed feeCollector);

    /**
     * @notice Emitted when the correction delay the tick-buffer coupling charges is updated.
     * @param correctionDelay The new correction delay, in seconds.
     */
    event CorrectionDelayUpdated(uint64 correctionDelay);

    /* -------------------------------------------------------------------------- */
    /*                                   Errors                                   */
    /* -------------------------------------------------------------------------- */

    /// @notice Thrown when attempting to create a pair with identical token addresses.
    error UniPoolFactoryIdenticalAddresses();

    /// @notice Thrown when an address is refused: a zero token, recipient, beacon, fee collector or capacity model,
    /// or, in {skimSurplus}, a pair this factory did not create.
    error UniPoolFactoryInvalidAddress();

    /// @notice Thrown when a basis-point or pip input exceeds the maximum allowed value.
    error UniPoolExceedMax();

    /// @notice Thrown when the optimal utilization point is set to zero.
    error UniPoolZeroOptimalPoint();

    /// @notice Thrown when the liquidation penalty exceeds the allowed maximum.
    error UniPoolMaxPenaltyExceeded();

    /// @notice Thrown when the combined liquidity provider and protocol fee exceeds the allowed maximum.
    error UniPoolExceedMaxFees();

    /// @notice Thrown when the static LP swap fee is below `MIN_LP_SWAP_FEE_PIPS`.
    error UniPoolFactoryLpSwapFeeBelowFloor();

    /// @notice Thrown when the dynamic-fee parameters are invalid (`lpSwapOutFeePips` below the mid LP fee, or
    /// `swapFeeGamma` above the maximum).
    error UniPoolFactoryInvalidDynamicFee();

    /// @notice Thrown when the sum of interest rate parameters exceeds the allowed maximum.
    error UniPoolExceedMaxInterest();

    /// @notice Thrown when the swap price tolerance is below the minimum allowed value.
    error UniPoolFactoryInvalidSwapPriceTolerance();

    /// @notice Thrown when a tick buffer is negative.
    error UniPoolFactoryInvalidTickBuffer();

    /// @notice Thrown when a pair's tick buffer is below its fee band plus one block of band decay
    /// ({minTickBuffer}).
    error UniPoolFactoryTickBufferBelowFeeBand();

    /// @notice Thrown when a correction delay is below `MIN_CORRECTION_DELAY` or above `MAX_PRICE_DECAY`.
    error UniPoolFactoryInvalidCorrectionDelay();

    /// @notice Thrown when the swap fee is not strictly below the liquidation penalty.
    error UniPoolFactorySwapFeeExceedsPenalty();

    /// @notice Thrown when the utilization surcharge kink is below `BPS`, where a capacity exit is still open.
    error UniPoolFactoryUtilizationKinkBelowCap();

    /// @notice Thrown when a fan-out factory setter (`setFees`, `setDynamicFee`, ..., `pause`, `unpause`) is called
    /// with an empty target list; `setFeeCollector` and `setCapacityModel` accept an empty list on purpose.
    error UniPoolFactoryEmptyPairs();

    /// @notice Thrown when a repeg parameter is out of range (`allowedExtraProfit`/`adjustmentStep` at or above
    /// 1e18, or `maTime` outside `MIN_MA_TIME..MAX_MA_TIME`).
    error UniPoolFactoryInvalidRepegParams();

    /// @notice Thrown when the price-band decay window is zero or exceeds the maximum.
    error UniPoolFactoryInvalidPriceDecay();

    /// @notice Thrown when the minimum position-size value is below `MIN_TOKEN_AMOUNT_VALUE_FLOOR`.
    error UniPoolFactoryMinTokenAmountBelowFloor();

    /// @notice Thrown when `ann` or `gamma` is outside the {CryptoSwapMath} safe domain (`MIN_A`..`MAX_A`,
    /// `MIN_GAMMA`..`MAX_GAMMA`).
    error UniPoolFactoryAGammaOutOfBounds();

    /* -------------------------------------------------------------------------- */
    /*                                  Lifecycle                                 */
    /* -------------------------------------------------------------------------- */

    /**
     * @notice Initializes the proxy with the required addresses and default parameters.
     * @dev `admin` becomes the default admin and also receives every operational role, to be handed off to their
     * holders and then revoked.
     * @param admin The default admin.
     * @param pairBeacon The address of the UniPoolPair beacon contract.
     * @param feeCollector Address that will collect the protocol fees.
     * @param supplyTokenBeacon The address of the UniPoolSupplyToken beacon contract (the supply satellites).
     * @param lpTokenBeacon The address of the UniPoolLPToken beacon contract (the LP tokens).
     * @param capacityModel The capacity model new pairs are created with.
     * @param correctionDelay The chain's correction delay in seconds, bounded as {setCorrectionDelay} bounds it.
     */
    function initialize(
        address admin,
        address pairBeacon,
        address feeCollector,
        address supplyTokenBeacon,
        address lpTokenBeacon,
        address capacityModel,
        uint64 correctionDelay
    ) external;

    /**
     * @notice Creates a pair with the given per-market configuration, validated against the factory caps, as the
     * token pair's next generation, and leaves it fully paused. The creation salt is the token pair's running count
     * (`0` for the first pair, incremented automatically). The generations of a token pair coexist — one per tick
     * tier or configuration, or a replacement next to a terminally emptied market: each keeps running at its own
     * address and stays a factory pair ({isPair}, {getPairsOf}), and the periphery serves the one its caller names.
     * @dev The pair is paused with `PAUSE_ALL` ({IUniPoolPair.setPaused}) right after its genesis mint: every entry
     * point stays closed while the setters complete its configuration, until {unpause} opens it. The genesis peg
     * `amount0 · precision0 · WAD / (amount1 · precision1)` must be at least {UniPoolPairConstants.MIN_PRICE_SCALE}
     * (20,000 wei), else the pair's first mint reverts {IUniPoolPairCore.UniPoolPairPriceTooSmall}.
     * The tokens keep the order given; nothing sorts them by address. token0 is the curve's numeraire: the invariant
     * `D` is the pool's total value counted in token0, and the curve prices only while it lies in `[MIN_D, MAX_D]`,
     * 0.1 to 1e15 whole token0. Pass the quote asset (a stablecoin, WETH) as token0: as token0, a token worth $100k
     * would need $10k in the pool to trade at all. Any tier whose grid {TickMath._buildGrid} takes is accepted (`17`
     * to `1_718_281`, 0.0017% to 171.8% per tick); any other reverts {TickMath.TickMathInvalidGrid}. The config's
     * `tickBuffer` must be at least {minTickBuffer} of the config on that tier, else
     * {UniPoolFactoryTickBufferBelowFeeBand}.
     * @param token0 The pair's token0, the curve's numeraire.
     * @param token1 The pair's token1.
     * @param tier The pair's tick tier for life: its grid step in hundredths of a basis point (`10_000` is 1%).
     * @param amount0 The amount of token 0 to add as initial liquidity.
     * @param amount1 The amount of token 1 to add as initial liquidity.
     * @param to Address receiving the LP tokens.
     * @param config The economic configuration for the new pair.
     * @return pair_ Address of the pair created.
     * @return lpAmount_ The amount of liquidity tokens minted to the `to` address.
     */
    function createPairWithConfig(
        address token0,
        address token1,
        uint24 tier,
        uint128 amount0,
        uint128 amount1,
        address to,
        PairCreationConfig calldata config
    ) external returns (IUniPoolPair pair_, uint256 lpAmount_);

    /* -------------------------------------------------------------------------- */
    /*                                   Setters                                  */
    /* -------------------------------------------------------------------------- */

    /* ------------------------------- Addresses -------------------------------- */

    /**
     * @notice Sets the capacity model for the given pairs, or the factory model for new pairs.
     * @dev The one slot gates NEW borrows AND NEW lent limit-order placements atomically; a reverting or
     * zero-returning `grossOrderCapacity` leg halts lent admission too. The zero address is rejected.
     * @param capacityModel The new capacity model contract. Must not be the zero address.
     * @param pairs Optional list of pairs to update (if empty, the factory model for new pairs is changed).
     */
    function setCapacityModel(address capacityModel, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the address that will receive fees.
     * @param feeCollector New address that will receive fees.
     * @param pairs Optional list of pairs to update (if empty, the default parameters for new pairs are changed).
     */
    function setFeeCollector(address feeCollector, IUniPoolPair[] calldata pairs) external;

    /* ---------------------------------- Fees ---------------------------------- */

    /**
     * @notice Sets the fees for a set of given pairs.
     * @dev Note that the loan fee must be set with {setProtocolLoanFeePips}, because it can be different for both
     * tokens in each pair. The update must also keep each target's WORST-CASE swap fee within the combined-fee
     * maximum and strictly below the liquidation penalty (see {setDynamicFee}), and its tick buffer at or above
     * {minTickBuffer} ({UniPoolFactoryTickBufferBelowFeeBand}).
     * @param lpSwapFeePips New fee going to liquidity providers.
     * @param protocolSwapFeePips New fee going to the protocol.
     * @param burnFeePips New fee applied when burning liquidity.
     * @param protocolFeeThresholdDigit0 Digit of the realized token0 protocol fee mint and burn pay out at (<= 127).
     * @param protocolFeeThresholdExponent0 Power of ten of the token0 threshold, in raw token units (<= 31).
     * @param protocolFeeThresholdDigit1 Digit of the realized token1 protocol fee mint and burn pay out at (<= 127).
     * @param protocolFeeThresholdExponent1 Power of ten of the token1 threshold, in raw token units (<= 31).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setFees(
        uint24 lpSwapFeePips,
        uint24 protocolSwapFeePips,
        uint24 burnFeePips,
        uint8 protocolFeeThresholdDigit0,
        uint8 protocolFeeThresholdExponent0,
        uint8 protocolFeeThresholdDigit1,
        uint8 protocolFeeThresholdExponent1,
        IUniPoolPair[] calldata pairs
    ) external;

    /**
     * @notice Sets the dynamic-fee parameters of a set of given pairs. `swapFeeGamma == 0` disables
     * the dynamic fee (the LP fee stays the static `lpSwapFeePips`); enabling requires `lpSwapOutFeePips` at or above
     * the target's mid LP fee and keeps the WORST-CASE swap fee
     * `lpSwapOutFeePips + protocolSwapFeePips + utilizationFeeMaxPips` within the combined-fee maximum and strictly
     * below the liquidation penalty, and the tick buffer at or above {minTickBuffer}.
     * @param lpSwapOutFeePips New LP fee bound at deep pool imbalance.
     * @param swapFeeGamma New dynamic-fee `fee_gamma` (WAD, at most `MAX_FEE_GAMMA`); LARGER is flatter.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setDynamicFee(uint24 lpSwapOutFeePips, uint64 swapFeeGamma, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the per-lend-status maker-fee split on the given pairs (the share of a filled order's LP fee at the
     * static mid rate redirected to its maker, keyed by the order's binary lend status; the LP reserve keeps the rest).
     * @dev Per-pair knob; see {IUniPoolPair.setMakerFees} for the bounds.
     * @param makerFeeLentPips New share for filled lent (yield-earning) orders (<= PIPS).
     * @param makerFeeNonLentPips New share for filled non-lent orders (<= PIPS).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setMakerFees(uint24 makerFeeLentPips, uint24 makerFeeNonLentPips, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the utilization swap-fee surcharge of a set of given pairs: an LP surcharge on the direction that
     * drains a borrowed-out reserve, zero until the out side's borrow utilization
     * (`(totalBorrowed + max(frontedYield, 0)) / sideCap`, the interest model's ratio) passes `utilizationKinkBps`,
     * then linear in the depletion of its pricing reserve up to `utilizationFeeMaxPips` once no free reserve is left;
     * each swap pays the ramp's mean over its own drain. `utilizationFeeMaxPips == 0` disables the surcharge.
     * Enabling keeps the WORST-CASE swap fee including the surcharge within the combined-fee maximum and strictly
     * below the liquidation penalty, and the tick buffer at or above {minTickBuffer}.
     * @param utilizationFeeMaxPips New LP surcharge at full depletion of the out-side pricing reserve.
     * @param utilizationKinkBps New out-side borrow utilization where the surcharge ramp starts (`>= BPS`).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setUtilizationFee(uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps, IUniPoolPair[] calldata pairs)
        external;

    /**
     * @notice Sets the loan fee for a set of given tokens in some pairs.
     * @param protocolLoanFeePips The new value for the loan fee in pips.
     * @param tokens The list of tokens (pair-boolean tuples) to update. Must not be empty.
     */
    function setProtocolLoanFeePips(uint24 protocolLoanFeePips, PairToken[] calldata tokens) external;

    /// @notice Sends one pair side's ownerless rounding surplus to `to`.
    /// @param pair The pair to skim; it must be one this factory created ({UniPoolFactoryInvalidAddress} otherwise).
    /// @param isToken0 Whether to skim the token0 side.
    /// @param to The recipient of the surplus.
    /// @param maxAmount The most this call may send; `type(uint256).max` sends all of it.
    /// @return skimmed_ The amount sent.
    function skimSurplus(IUniPoolPair pair, bool isToken0, address to, uint256 maxAmount)
        external
        returns (uint256 skimmed_);

    /* -------------------------------- Interest -------------------------------- */

    /**
     * @notice Sets the interest rate parameters for the borrow curve.
     * @dev Each targeted pair settles its pending accrual window at the OLD curve before the change takes effect.
     * @param params The parameters of the interest model.
     * @param tokens The list of tokens (pair-boolean tuples) to update. Must not be empty.
     */
    function setInterestRates(InterestParams calldata params, PairToken[] calldata tokens) external;

    /**
     * @notice Sets the shared lend-budget factor for the given tokens in some
     * pairs.
     * @dev Per-token knob; see {IUniPoolPair.setLendFactor} for the semantics.
     * @param lendFactorBps The new shared lend-budget factor in basis points (<= `MAX_LEND_FACTOR_BPS`).
     * @param tokens The list of tokens (pair-boolean tuples) to update. Must not be empty.
     */
    function setLendFactor(uint32 lendFactorBps, PairToken[] calldata tokens) external;

    /* ------------------------------ Borrow risk ------------------------------- */

    /**
     * @notice Sets the maximum ratio of all liquidity that can be borrowed.
     * @dev Each targeted pair settles its pending accrual window at the OLD capacity before the change takes effect.
     * @param borrowLimitBps Borrow limit expressed in basis points.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setBorrowLimitBps(uint16 borrowLimitBps, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the borrowable fraction of the lent escrow (the lent bucket of the two-bucket borrow cap);
     * bounded to `<= BPS`.
     * @dev While it is nonzero a token's lent capital stays for the rest of a transaction that booked a loan of it.
     * Each targeted pair settles its pending accrual window at the OLD capacity before the change takes effect.
     * @param lendBorrowBps The new borrowable fraction of the lent escrow in basis points.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setLendBorrowBps(uint16 lendBorrowBps, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the liquidation penalty.
     * @param liquidationPenaltyBps Penalty fee in basis points applied to liquidated positions.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setLiquidationPenaltyBps(uint16 liquidationPenaltyBps, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the maximum ratio that can be borrowed compared to the available liquidity (tick and tick range).
     * @param maxBorrowPerTickBps Max borrow ratio per tick in basis points.
     * @param maxBorrowPerTickRangeBps Max borrow ratio per tick range in basis points.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setMaxBorrowPerTickAndRange(
        uint32 maxBorrowPerTickBps,
        uint32 maxBorrowPerTickRangeBps,
        IUniPoolPair[] calldata pairs
    ) external;

    /**
     * @notice Sets the tick buffer, at or above each target's {minTickBuffer} ({UniPoolFactoryTickBufferBelowFeeBand}).
     * @param tickBuffer Minimum tick gap between the current and liquidation ticks (`>= 0`).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setTickBuffer(int16 tickBuffer, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the correction delay the tick-buffer coupling charges ({minTickBuffer}): the seconds between a held
     * push and the first trade that can undo it: the chain's block time, or a little more on a chain whose arbitrage
     * reacts slower. {initialize} sets the first one; a new one applies to every check that runs after it.
     * @dev Factory-wide, no pair list. Pairs already live are not re-checked: a longer delay reaches a pair at its
     * next checked setter, and a minimum it lifts past `type(int16).max` holds them until the tolerance comes down.
     * Bounded by `MIN_CORRECTION_DELAY` and `MAX_PRICE_DECAY`, else {UniPoolFactoryInvalidCorrectionDelay}.
     * @param correctionDelay The new correction delay, in seconds.
     */
    function setCorrectionDelay(uint64 correctionDelay) external;

    /**
     * @notice Sets the size of a tick range, the span the per-range borrow and lent-order caps apply to.
     * @param tickRangeSize The new range size, in ticks (`1..TickMath.MAX_RANGE_SIZE`).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setTickRangeSize(uint16 tickRangeSize, IUniPoolPair[] calldata pairs) external;

    /* ------------------------------ Swap & curve ------------------------------ */

    /**
     * @notice Sets the swap price tolerance, keeping each target's tick buffer at or above {minTickBuffer}.
     * @dev Stores the value without moving the band. Lowered below a pair's live spread (its spot against
     * {IUniPoolPairViews.getPriceBand}), it refuses every trade in the direction that widens the spread, dust
     * included, until the band decays inside the new tolerance, at most `priceDecay` later; the other direction
     * stays open.
     * @param swapPriceToleranceBps Tolerance in basis points for price spread validation. If using `uint16.max`, then
     * the check is disabled and any spread is acceptable, and so is any tick buffer.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setSwapPriceToleranceBps(uint16 swapPriceToleranceBps, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Starts (or redirects) a Curve V2 `A`/`gamma` ramp on the given pairs.
     * @dev This is a per-pair runtime operation with no factory-level default (new pairs always start at rest at
     * their genesis `ann`/`gamma`): the `pairs` list must not be empty. See {IUniPoolPair.rampAGamma} for the bounds,
     * including the {CryptoSwapConstants-MIN_RAMP_TIME} spacing between ramps. Each targeted pair settles its pending
     * band-advance window at the pre-ramp shape before the ramp starts.
     * @param futureAnn The `ann` value to ramp toward.
     * @param futureGamma The `gamma` value to ramp toward.
     * @param futureTime The timestamp at which the ramp completes.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function rampAGamma(uint64 futureAnn, uint64 futureGamma, uint64 futureTime, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Stops an in-progress `A`/`gamma` ramp on the given pairs, freezing at the current interpolated value.
     * @dev This is a per-pair runtime operation with no factory-level default: the `pairs` list must not be empty,
     * and every pair must have a ramp in progress.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function stopRampAGamma(IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the Curve V2 repeg parameters on the given pairs.
     * @dev Per-pair knob; see {IUniPoolPair.setRepegParams} for the bounds.
     * @param allowedExtraProfit The new xcp-profit margin kept before a repeg may spend profit (WAD fraction).
     * @param adjustmentStep The new minimum `price_scale` move fraction per repeg (WAD fraction).
     * @param maTime The new price-oracle EMA time window in seconds (`MIN_MA_TIME..MAX_MA_TIME`).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setRepegParams(
        uint64 allowedExtraProfit,
        uint64 adjustmentStep,
        uint64 maTime,
        IUniPoolPair[] calldata pairs
    ) external;

    /**
     * @notice Sets the lending price-band decay window on the given pairs.
     * @dev Per-pair knob; see {IUniPoolPair.setPriceDecay} for the bounds. Each targeted pair settles its pending
     * band-advance window at the OLD decay before the change takes effect. A shorter window lets a push enter the band
     * faster: the tick buffer must stay at or above {minTickBuffer}.
     * @param priceDecay The new decay window in seconds (`1..MAX_PRICE_DECAY`).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setPriceDecay(uint64 priceDecay, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Forces a gate-free repeg on the given pairs; see {IUniPoolPair.forceRepeg} — LP value may drop.
     * @param pairs The list of pairs to force-repeg. Must not be empty.
     * @return committed_ Per pair, whether a candidate step existed and committed.
     */
    function forceRepeg(IUniPoolPair[] calldata pairs) external returns (bool[] memory committed_);

    /* --------------------------------- Orders --------------------------------- */

    /**
     * @notice Sets one token side's minimum position size (the anti dust-grief floor) on the given pairs, in that
     * token's RAW native units.
     * @dev Per-pair knob; `pairs` must not be empty (new pairs take theirs from `config.orders.minTokenAmountValue`, in
     * the 18-decimal value unit); see {IUniPoolPair.setMinTokenAmount} for the bounds. The pair reads the floor
     * live, so a raise reaches open positions: a bucket resting at or under it fills only whole, and a partial
     * cancel or repay that would leave less than it reverts.
     * @param isToken0 Whether to set the token0-grid floor (true) or the token1-grid floor (false) on each pair.
     * @param minTokenAmount The new floor in that token's raw native units (both minimums apply; no upper bound).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setMinTokenAmount(bool isToken0, uint128 minTokenAmount, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the LENT limit-order capacity factor on the given pairs.
     * @dev Per-pair knob; `pairs` must not be empty (new pairs are seeded from the factory constants at
     * `initialize`, not from {PairCreationConfig}). See {IUniPoolPair.setLentOrderFactor} for the bound and the
     * zero disabled setting.
     * @param lentOrderFactorBps The new factor in basis points scaling the borrow tick-shape ratios.
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setLentOrderFactor(uint32 lentOrderFactorBps, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Sets the sweep tick-fill cap band on the given pairs.
     * @dev Re-tunes a live pair; a new pair's cap comes from {PairOrderConfig.maxFillTicks}.
     * @param minFillTicks The floor a caller-passed cap clamps up to (may be 0).
     * @param maxFillTicks The default cap and upper clamp (`1..HARD_MAX_FILL_TICKS`).
     * @param pairs The list of pairs to update. Must not be empty.
     */
    function setFillTicks(uint16 minFillTicks, uint16 maxFillTicks, IUniPoolPair[] calldata pairs) external;

    /* ---------------------------------- Pause --------------------------------- */

    /**
     * @notice Pauses the entry points in `flags` on the given pairs; `PAUSE_ALL` pauses every function.
     * @dev Batch forwarder; bits, presets and the `PAUSE_LIQUIDATION_GROUP` rule on {IUniPoolPair.setPaused}. Bits
     * already paused stay paused.
     * @param flags The entry points to pause.
     * @param pairs The pairs to update (reverts on an empty list).
     */
    function pause(uint64 flags, IUniPoolPair[] calldata pairs) external;

    /**
     * @notice Unpauses the entry points in `flags` on the given pairs; `PAUSE_ALL` unpauses every function.
     * @dev Batch forwarder; a partial unpause of a fully paused pair must clear `PAUSE_LIQUIDATION_GROUP` first.
     * @param flags The entry points to unpause.
     * @param pairs The pairs to update (reverts on an empty list).
     */
    function unpause(uint64 flags, IUniPoolPair[] calldata pairs) external;

    /* -------------------------------------------------------------------------- */
    /*                                   Getters                                  */
    /* -------------------------------------------------------------------------- */

    /* ---------------------------------- Roles --------------------------------- */

    /**
     * @notice Gets the role that authorizes factory upgrades.
     * @return role_ The role identifier.
     */
    function UPGRADER_ROLE() external view returns (bytes32 role_);

    /**
     * @notice Gets the role that sets the factory defaults and the live pairs' parameters.
     * @return role_ The role identifier.
     */
    function CONFIGURATOR_ROLE() external view returns (bytes32 role_);

    /**
     * @notice Gets the role that creates pairs.
     * @return role_ The role identifier.
     */
    function PAIR_CREATOR_ROLE() external view returns (bytes32 role_);

    /**
     * @notice Gets the role that pauses pair entry points.
     * @return role_ The role identifier.
     */
    function PAUSER_ROLE() external view returns (bytes32 role_);

    /**
     * @notice Gets the role that unpauses pair entry points.
     * @return role_ The role identifier.
     */
    function UNPAUSER_ROLE() external view returns (bytes32 role_);

    /* ------------------------------- Addresses -------------------------------- */

    /**
     * @notice Gets the beacon every pair ({IUniPoolPair}) proxies point at.
     * @return pairBeacon_ The address of the pair beacon contract.
     */
    function getPairBeacon() external view returns (address pairBeacon_);

    /**
     * @notice Gets the beacon every supply satellite ({IUniPoolSupplyToken}) proxies point at.
     * @return supplyTokenBeacon_ The address of the supply-token beacon contract.
     */
    function getSupplyTokenBeacon() external view returns (address supplyTokenBeacon_);

    /**
     * @notice Gets the beacon every LP token ({IUniPoolLPToken}) proxies point at.
     * @return lpTokenBeacon_ The address of the LP-token beacon contract.
     */
    function getLPTokenBeacon() external view returns (address lpTokenBeacon_);

    /**
     * @notice Gets the borrow-capacity model wired into new pairs.
     * @return capacityModel_ The capacity model contract.
     */
    function getCapacityModel() external view returns (address capacityModel_);

    /**
     * @notice Gets the address of the protocol fee collector.
     * @return feeCollector_ Address of the fee collector.
     */
    function getFeeCollector() external view returns (address feeCollector_);

    /* ------------------------------ Borrow risk ------------------------------- */

    /**
     * @notice Gets the smallest tick buffer a pair created with `config` on `tier` may carry, the bound every setter
     * of its terms keeps too: the worst-case swap fee's band edge to edge, `1 / (1 − f)² − 1`, plus one correction
     * delay of lending-band decay at the spread tolerance, `tolerance · min(1, correctionDelay / priceDecay)`
     * ({getCorrectionDelay}), in ticks of the tier's grid. Below it, a push no trade can profitably undo, from a pool
     * resting at the band's far edge, carries the band onto a new loan's liquidation price.
     * @dev Zero with the spread guard off (`swapPriceToleranceBps == type(uint16).max`): no buffer bounds a push the
     * guard does not cap. Reverts {TickMath.TickMathInvalidGrid} on a tier or range size no grid takes.
     * @param tier The tick tier, in hundredths of a basis point.
     * @param config The economic configuration; its `tickBuffer` is not read.
     * @return minTickBuffer_ The smallest admitted tick buffer, in ticks of the tier's grid.
     */
    function minTickBuffer(uint24 tier, PairCreationConfig calldata config)
        external
        view
        returns (uint256 minTickBuffer_);

    /**
     * @notice Gets the correction delay the tick-buffer coupling charges ({setCorrectionDelay}).
     * @return correctionDelay_ The correction delay in seconds.
     */
    function getCorrectionDelay() external view returns (uint64 correctionDelay_);

    /* -------------------------------- Registry -------------------------------- */

    /**
     * @notice Tells whether this factory created the address — ANY generation of its token pair.
     * @dev The membership test a periphery contract asks before granting an address pair authority: a token couple
     * may have several pairs, so a pair is named by address and never by its couple alone.
     * @param pair The address to test.
     * @return isPair_ True when this factory created `pair`.
     */
    function isPair(address pair) external view returns (bool isPair_);

    /// @notice Gets the tick tier a pair was created on.
    /// @param pair The pair.
    /// @return tier_ The pair's tick tier; zero when this factory did not create `pair`.
    function getPairTier(address pair) external view returns (uint24 tier_);

    /**
     * @notice Gets the number of pairs ever created for the token pair — also the salt its next creation deploys
     * under.
     * @dev The order of the token arguments does not matter.
     * @param token0 Address of the token0.
     * @param token1 Address of the token1.
     * @return count_ Number of pairs created for the token pair.
     */
    function getPairCount(address token0, address token1) external view returns (uint256 count_);

    /**
     * @notice Gets the pair deployed under the given creation salt of the token pair (its generation index).
     * @dev The order of the token arguments does not matter. Neither does address order: the pair's own token0 is
     * whichever token its creator passed first ({IUniPoolPairViews.getTokens}). Returns `address(0)` for a salt at or
     * past {getPairCount}.
     * @param token0 Address of the token0.
     * @param token1 Address of the token1.
     * @param salt The creation salt.
     * @return pair_ Address of the pair.
     */
    function getPairBySalt(address token0, address token1, uint256 salt) external view returns (address pair_);

    /**
     * @notice Gets every pair created for the token pair, oldest first; they coexist, and {getPairTier} tells the
     * tick tier of each.
     * @dev Reads `pairBySalt` for salts `0 .. getPairCount - 1`: one storage read per generation of this token pair,
     * no external calls. The order of the token arguments does not matter. Off-chain, the same list is the
     * `PairCreated` logs filtered on the indexed `token0` / `token1` topics, in both token orders.
     * @param token0 Address of the token0.
     * @param token1 Address of the token1.
     * @return pairs_ The pairs created for the token pair, in creation order (empty for an unknown token pair).
     */
    function getPairsOf(address token0, address token1) external view returns (address[] memory pairs_);

    /**
     * @notice Gets the address of the pair at index provided.
     * @param index Index of the pair.
     * @return pair_ Address of the pair.
     */
    function getPairAtIndex(uint256 index) external view returns (address pair_);

    /**
     * @notice Gets the total number of pairs.
     * @return length_ Total number of pairs.
     */
    function getAllPairsLength() external view returns (uint256 length_);
}
