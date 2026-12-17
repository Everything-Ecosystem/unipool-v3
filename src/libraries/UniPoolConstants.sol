// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

/// @notice File-level shared fixed-point primitives for the whole UniPool system (curve math,
/// pair, factory). Imported by name — `import { RAY, WAD, BPS } from "./UniPoolConstants.sol";`
/// — so each unit is defined exactly once.

/// @dev 1e18 — the fixed-point "one" (Curve / price / LP math).
uint256 constant WAD = 1e18;
/// @dev 1e27 — the fixed-point "one" for interest multipliers, supply indices and rates.
uint256 constant RAY = 1e27;
/// @dev 1e4 — the basis-point divisor (10_000).
uint256 constant BPS = 1e4;
/// @dev 1e23 — bps → RAY scaling (RAY / BPS).
uint256 constant BPS_TO_RAY = RAY / BPS;
/// @dev 1e6 — the fee divisor: a pip is a hundredth of a basis point. Every fee is in pips, a rate charged on an
/// amount (swap, burn, loan) and a share of a fee (maker shares, the protocol interest cut) alike; every other
/// ratio (utilization, limits, penalty, tolerance, interest rates) stays in bps.
uint256 constant PIPS = 1e6;
/// @dev 1e2 — bps → pips scaling (PIPS / BPS).
uint256 constant BPS_TO_PIPS = PIPS / BPS;
/// @dev 1e39 — the reward-debt accumulators' scale, RAY × 1e12: a uint128 advance over a 1e3 norm fits 2^256.
uint256 constant ACC_SCALE = 1e39;
/// @dev 1e21 — the scale of the protocol interest cut's carried sub-unit remainder, under 2^72.
uint256 constant CUT_FRACTION_SCALE = 1e21;
/// @dev 1e3 — the smallest scaled-debt slice a loan books; caps ceil-rounding at 1/MIN_SCALED_DEBT of its debt.
uint256 constant MIN_SCALED_DEBT = 1e3;
/// @dev 1e3 raw units — the smallest collateral a loan may post. Deliberately decimals-INDEPENDENT and deliberately
/// NOT the collateral side's `minTokenAmount`: that floor is denominated on the OTHER side, so gating on it would
/// couple the minimum borrow to the pair's price ratio. This one only keeps a loan clear of the one-raw-unit
/// cliff, where the whole collateral sits under a single supply share and {UniPoolPairLend.lendCollateral} is
/// deniable from the first accrual step at any rate.
uint256 constant MIN_COLLATERAL_RAW_UNITS = 1e3;
