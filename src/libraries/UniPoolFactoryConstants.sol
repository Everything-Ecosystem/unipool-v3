// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

/// @title Constants for the UniPool Factory
library UniPoolFactoryConstants {
    /// @notice Minimum price-oracle EMA time constant (seconds): only keeps the EMA alpha's denominator non-zero.
    uint256 internal constant MIN_MA_TIME = 1;

    /// @notice Maximum price-oracle EMA time constant (Curve V2's `ma_half_time` cap of 7 days).
    uint256 internal constant MAX_MA_TIME = 7 days;

    /// @notice Maximum lending price-band decay window (seconds).
    uint64 internal constant MAX_PRICE_DECAY = 3600;

    /// @notice The shortest correction delay a factory accepts (seconds): `block.timestamp` counts whole seconds, so
    /// the band advances at most once a second however fast the chain's blocks are.
    uint64 internal constant MIN_CORRECTION_DELAY = 1;

    /// @notice Minimum per-side min-order VALUE (18-dec value units) any pair may adopt: the ECONOMIC floor, which
    /// scales with decimals so "1e-6 whole tokens" costs the same at every precision (anti dust-grief).
    uint128 internal constant MIN_TOKEN_AMOUNT_VALUE_FLOOR = 1e12;

    /// @notice Minimum per-side min-order RAW UNIT COUNT any pair may adopt: the SAFETY floor, deliberately
    /// decimals-INDEPENDENT because the rounding a limit order can lose on a deeply filled bucket is counted in units
    /// of its leg (raw units non-lent, supply shares worth `L/RAY` raw lent): under two on its resting, plus under
    /// one per rescale ({UniPoolPairClaim.rescaleBucket}) on its output. At 1000 that is under 0.2% of a minimum
    /// non-lent order that lives through no rescale.
    /// @dev The fill clamp does not read this floor as a factor: its factor floor is the constant
    /// {UniPoolPairExecMath.MIN_ENTRY_FACTOR} on both legs, and a bucket filled under
    /// {UniPoolPairExecMath.RESCALE_FLOOR} rescales, so a fill may take all but `max(minTokenAmount, resting ·
    /// MIN_ENTRY_FACTOR / remainingFactor)` of any live bucket — `1e-9` of the resting at a full factor, up to
    /// `1e-3` just above the rescale floor — on either leg and at any supply index.
    uint128 internal constant MIN_TOKEN_AMOUNT_RAW_UNITS = 1000;
    /// @notice Smallest token `decimals()` a pair may be created on. Below this a `minTokenAmountValue` of 0.001
    /// whole tokens seeds `minTokenAmount` at or near the 1-raw-unit clamp, where one raw unit of rounding is a
    /// whole minimum position.
    uint8 internal constant MIN_TOKEN_DECIMALS = 6;

    /// @notice Largest token `decimals()` a pair may be created on; `precision = 10^(18 − decimals)`.
    uint8 internal constant MAX_TOKEN_DECIMALS = 18;

    /// @notice Minimum price spread tolerance in basis points (1%).
    uint16 internal constant MIN_SWAP_PRICE_TOLERANCE_BPS = 100;

    /// @notice Minimum static LP swap fee in pips (0.0001%), the floor of the dynamic LP band (Curve V2's
    /// `mid_fee`). It forbids a zero LP fee: any nonzero rate retains at least one raw unit on every swap and fill,
    /// and that fee outweighs the Curve V2 integer solvers' residual error, which a zero fee lets read as an LP loss
    /// at the `>=` virtual-price gate ({UniPoolPairRepeg}). One pip is the smallest nonzero rate.
    uint24 internal constant MIN_LP_SWAP_FEE_PIPS = 1;

    /// @notice Maximum allowed protocol fee taken on paid interests (90%).
    uint24 internal constant MAX_PROTOCOL_INTEREST_FEE_PIPS = 900_000;

    /// @notice Maximum allowed combined interest rate in basis points (1'000%). This is the rate the curve yields
    /// at exactly 100% utilization, since the supra-optimal ramp reaches `base + optimal + add` there; above it the
    /// ramp keeps climbing until this bound saturates it. It leaves a curve summing to 20'000 bps a five-fold
    /// head-room, and matches the hard ceiling Aave v3.5 enforces on its own rate strategy.
    uint32 internal constant MAX_INTEREST_RATE_BPS = 100_000;

    /// @notice Maximum liquidation penalty in basis points (40%).
    uint16 internal constant MAX_LIQUIDATION_PENALTY_BPS = 4000;

    /// @notice Maximum allowed combined fee (liquidity providers + protocol) in pips (40%).
    uint24 internal constant MAX_COMBINED_SWAP_FEES_PIPS = 400_000;

    /// @notice Maximum burn fee in pips (20%).
    uint24 internal constant MAX_BURN_FEE_PIPS = 200_000;

    /// @notice Maximum loan fee in pips (10%).
    uint24 internal constant MAX_PROTOCOL_LOAN_FEE_PIPS = 100_000;

    /// @notice Maximum borrow per tick in basis points (2000%).
    uint32 internal constant MAX_BORROW_PER_TICK_BPS = 200_000;

    /// @notice Maximum borrow per tick range in basis points (1000%).
    uint32 internal constant MAX_BORROW_PER_TICK_RANGE_BPS = 100_000;

    /// @notice Maximum LENT limit-order capacity factor (10x): effective order ratios are the borrow tick-shape
    /// ratios scaled by the factor, so 10x of `MAX_BORROW_PER_TICK_BPS` stays well inside uint32.
    uint32 internal constant MAX_LENT_ORDER_FACTOR_BPS = 100_000;

    /// @notice Default LENT limit-order capacity factor (1x): a fresh pair's order gate admits exactly the borrow
    /// gate's per-tick / per-range ratios — the two gates measure the same curve depth, so starting them equal
    /// keeps order admission and borrow gating coherent until a per-pair calibration says otherwise.
    uint32 internal constant DEFAULT_LENT_ORDER_FACTOR_BPS = 10_000;

    /// @notice Initial wait between scheduling and accepting a default-admin transfer; the admin can change it.
    uint48 internal constant DEFAULT_ADMIN_DELAY = 1 days;
}
