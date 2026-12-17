// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

/// @notice File-level constants for the Curve V2 ("cryptoswap", twocrypto-ng) invariant math: the safe-domain
/// bounds for `A`, `gamma`, the invariant `D` and the value-unit balances.
/// @dev Declared at file level so they can be imported by name (`import { MIN_A } from "./CryptoSwapConstants.sol";`),
/// keeping the curve's safe domain defined exactly once. All values are WAD (1e18) unless noted; `ann` is the
/// pre-scaled amplification `A·N^N·A_MULTIPLIER` with `N = 2`.

/// @dev `A` is passed pre-multiplied by this factor (`ann = A·4·A_MULTIPLIER`).
uint256 constant A_MULTIPLIER = 10_000;

/// @dev Minimum `ann` (= 4·A_MULTIPLIER/10).
uint256 constant MIN_A = (4 * A_MULTIPLIER) / 10;
/// @dev Maximum `ann` (= 4·A_MULTIPLIER·10_000, `A = 10_000`).
uint256 constant MAX_A = 4 * A_MULTIPLIER * 10_000;

/// @dev Minimum `gamma`.
uint256 constant MIN_GAMMA = 10 ** 10;
/// @dev Above this `gamma` the {CryptoSwapMath._getY} drift limit tightens.
uint256 constant MAX_GAMMA_SMALL = 2 * 10 ** 16;
/// @dev Maximum `gamma`, at creation and at runtime.
uint256 constant MAX_GAMMA = 2 * 10 ** 17;

/// @dev Minimum supported invariant `D`.
uint256 constant MIN_D = 10 ** 17;
/// @dev Maximum supported invariant `D` (1e33).
uint256 constant MAX_D = 10 ** 15 * 10 ** 18;
/// @dev Minimum supported (largest) balance.
uint256 constant MIN_X = 10 ** 9;
/// @dev Maximum supported (largest) balance (1e33).
uint256 constant MAX_X = 10 ** 15 * 10 ** 18;
/// @dev Minimum balance ratio `x_small·WAD/x_large` (1e-4).
uint256 constant MIN_X_RATIO = 10 ** 14;

/// @dev Maximum dynamic-fee `fee_gamma` (WAD): a LARGER `fee_gamma` damps the fee curve flatter towards
/// `mid_fee`, so this bound is the LEAST dynamic setting, not the sharpest. `0` is UniPool's static-fee
/// sentinel, so the live domain is `[1, MAX_FEE_GAMMA]`.
uint256 constant MAX_FEE_GAMMA = 10 ** 18;

/// @dev Newton iteration cap for the {CryptoSwapMath} solvers; they revert rather than return a wrong value.
uint256 constant MAX_ITER = 255;

/// @dev Newton iteration cap for a warm-seeded attempt; a miss restarts from the cold seed.
uint256 constant SEEDED_MAX_ITER = 16;

/// @dev WAD as int256 — the signed staging unit of the Cardano seed math ({CryptoSwapMath._cardanoYSeed}).
int256 constant IWAD = 1e18;

/// @dev Minimum duration (seconds) of an `A`/`gamma` ramp, and minimum spacing between ramp starts (a stop or pair
/// creation counts as a start); prevents a near-instant parameter jump and redirects compounding the change cap.
uint256 constant MIN_RAMP_TIME = 86_400;

/// @dev Maximum duration (seconds) of an `A`/`gamma` ramp; bounds the uint64 `futureAGammaTime` store.
uint256 constant MAX_RAMP_TIME = 1825 days;

/// @dev Maximum multiplicative change allowed for `ann` in a single ramp, either direction (10x).
uint256 constant MAX_A_CHANGE = 10;

/// @dev Maximum multiplicative change allowed for `gamma` in a single ramp, either direction (10x).
uint256 constant MAX_GAMMA_CHANGE = 10;
