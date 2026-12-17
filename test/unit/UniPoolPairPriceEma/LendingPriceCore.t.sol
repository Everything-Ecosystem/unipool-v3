// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";

/// @dev Exposes the pure lending-price selector {UniPoolPairPriceEma._lendingPriceCore} externally for testing.
contract LendingPriceCoreHarness {
    function lendingPriceCore(
        uint256 liveSpot,
        uint256 priceBuy,
        uint256 priceSell,
        bool isToken0Borrowed,
        bool favorBorrower
    ) external pure returns (uint256) {
        return PriceEma._lendingPriceCore(liveSpot, priceBuy, priceSell, isToken0Borrowed, favorBorrower);
    }
}

/**
 * @custom:feature Property tests for the lending-price selector {UniPoolPairPriceEma._lendingPriceCore} — the direct
 * spot-space band's conservative pick between a band anchor and the live marginal spot (`max(priceBuy, spot)` /
 * `min(priceSell, spot)` on the curve's `get_p · priceScale` axis, reciprocated for a token0 loan). Pins the
 * directional bias, at-rest identity and instant-spot manipulation resistance of the direct-spot band.
 * @dev `lendingPriceCore` is unit-agnostic fixed-point selection, so no Curve reference is needed. The marginal-spot
 * pricing basis ({UniPoolPairPriceEma.spotWad}) is covered in `SpotWad.t.sol`; the band's decay/clamp in
 * `AdvanceBand.t.sol`.
 */
contract TestLendingPriceCore is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    /// @dev Prices are WAD-scaled; a wide-but-safe range that keeps the WAD² reciprocal well inside uint256.
    uint256 internal constant MIN_P = 1e18; // 1 WAD
    uint256 internal constant MAX_P = 1e30; // 1e12 WAD

    LendingPriceCoreHarness internal h;

    function setUp() public {
        h = new LendingPriceCoreHarness();
    }

    /// @dev Orders two fuzzed anchors into a valid band (`priceSell <= priceBuy`, the {_advanceBand} invariant).
    function _band(uint256 a, uint256 b) internal pure returns (uint256 priceBuy_, uint256 priceSell_) {
        (priceSell_, priceBuy_) = a < b ? (a, b) : (b, a);
    }

    /// @custom:scenario AT-REST IDENTITY: a band closed on the live spot (`priceBuy == priceSell == liveSpot`) prices
    /// the loan exactly at that spot — the effective price degenerates to the live Curve state (zero margin at rest),
    /// for every `(isToken0Borrowed, favorBorrower)`.
    function testFuzz_atRestIdentity(uint256 spot, bool isToken0Borrowed, bool favorBorrower) public view {
        spot = bound(spot, MIN_P, MAX_P);
        uint256 price = h.lendingPriceCore(spot, spot, spot, isToken0Borrowed, favorBorrower);
        uint256 expected = isToken0Borrowed ? WAD.fullMulDivUp(WAD, spot) : spot;
        assertEq(price, expected, "a closed band on the live spot must price exactly at that spot");
    }

    /// @custom:scenario DIRECTIONAL BIAS: `favorBorrower` MINIMIZES the loan's own price (liquidation / availability),
    /// `!favorBorrower` MAXIMIZES it (borrow validation), for BOTH loan sides.
    function testFuzz_directionalBias(uint256 spot, uint256 a, uint256 b, bool isToken0Borrowed) public view {
        spot = bound(spot, MIN_P, MAX_P);
        a = bound(a, MIN_P, MAX_P);
        b = bound(b, MIN_P, MAX_P);
        (uint256 priceBuy, uint256 priceSell) = _band(a, b);
        uint256 favor = h.lendingPriceCore(spot, priceBuy, priceSell, isToken0Borrowed, true);
        uint256 nonFavor = h.lendingPriceCore(spot, priceBuy, priceSell, isToken0Borrowed, false);
        assertLe(favor, nonFavor, "favorBorrower must never price the loan HIGHER than !favorBorrower");
    }

    /// @custom:scenario INSTANT-SPOT MANIPULATION RESISTANCE (borrow): with a FROZEN band, an attacker pushing the
    /// live spot in the borrower-favorable direction cannot cheapen the borrow price below the band anchor —
    /// `max(priceBuy, spot) >= priceBuy` (token1), `WAD²/min(priceSell, spot) >= WAD²/priceSell` (token0). This is
    /// the
    /// floor that blocks a re-seeder setting a borrower-favorable lending price at a revived terminal (integration:
    /// `UniPoolPairLiquidationCascade.t.sol::test_terminalRevival_frozenFloorBlocksReseederCheapLendingPrice`).
    ///
    function testFuzz_borrowFlooredByFrozenBand(uint256 spot, uint256 a, uint256 b) public view {
        spot = bound(spot, MIN_P, MAX_P);
        a = bound(a, MIN_P, MAX_P);
        b = bound(b, MIN_P, MAX_P);
        (uint256 priceBuy, uint256 priceSell) = _band(a, b);
        // token1 borrow (favorBorrower = false): floored at priceBuy regardless of a manipulated-low live spot
        assertGe(
            h.lendingPriceCore(spot, priceBuy, priceSell, false, false),
            priceBuy,
            "a token1 borrow priced below the frozen upper anchor"
        );
        // token0 borrow (favorBorrower = false): floored at WAD²/priceSell (reciprocal), regardless of the spot
        assertGe(
            h.lendingPriceCore(spot, priceBuy, priceSell, true, false),
            WAD.fullMulDivUp(WAD, priceSell),
            "a token0 borrow priced below the reciprocal frozen floor"
        );
    }

    /// @custom:scenario INSTANT-SPOT MANIPULATION RESISTANCE (liquidation): `favorBorrower = true` is bounded by the
    /// lagged anchor from the liquidation-forcing direction — an attacker cannot inflate the liquidation price above
    /// the band to force liquidations. `min(priceSell, spot) <= priceSell` (token1); `WAD²/max(priceBuy, spot) <=
    /// WAD²/priceBuy` (token0). The symmetric half of the borrow floor above.
    function testFuzz_liquidationCappedByFrozenBand(uint256 spot, uint256 a, uint256 b) public view {
        spot = bound(spot, MIN_P, MAX_P);
        a = bound(a, MIN_P, MAX_P);
        b = bound(b, MIN_P, MAX_P);
        (uint256 priceBuy, uint256 priceSell) = _band(a, b);
        // token1 liquidation (favorBorrower = true): capped at priceSell regardless of a manipulated-high live spot
        assertLe(
            h.lendingPriceCore(spot, priceBuy, priceSell, false, true),
            priceSell,
            "a token1 liquidation priced above the frozen lower anchor"
        );
        // token0 liquidation (favorBorrower = true): capped at WAD²/priceBuy (reciprocal)
        assertLe(
            h.lendingPriceCore(spot, priceBuy, priceSell, true, true),
            WAD.fullMulDivUp(WAD, priceBuy),
            "a token0 liquidation priced above the reciprocal cap"
        );
    }

    function test_lendingPriceCore_token0BorrowSaturatesOnAZeroLiveSpot() public view {
        assertEq(h.lendingPriceCore(0, 2 * WAD, WAD, true, false), type(uint256).max);
    }

    function test_lendingPriceCore_token0LiquidationIgnoresAZeroLiveSpot() public view {
        assertEq(h.lendingPriceCore(0, 2 * WAD, WAD, true, true), WAD / 2);
    }
}
