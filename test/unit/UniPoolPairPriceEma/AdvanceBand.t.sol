// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

/// @dev Holds a real {IUniPoolPairCore.Storage} and exposes {UniPoolPairPriceEma._advanceBand} on it, with a setter to
/// stage curve states (reserves + freshly solved `D`) between advances — the minimal stand-in for the pair's own
/// update-then-trade flow. No A/gamma ramp is in progress, so {UniPoolPairRamp._currentAGamma} reads the resting
/// `futureAnn`/`futureGamma` directly.
contract AdvanceBandHarness {
    IUniPoolPairCore.Storage internal s;

    constructor(uint256 ann, uint256 gamma) {
        s.futureAnn = uint64(ann);
        s.futureGamma = uint64(gamma);
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = 1e18;
        s.priceDecay = 120;
    }

    /// @dev Stages a curve state: sets the pricing reserves and re-solves `D` for them (both tokens 18-decimal,
    /// price scale 1e18, so the value units are the raw reserves).
    function setCurve(uint128 reserve0, uint128 reserve1) external {
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        s.invariantD = CryptoSwapMath._getD(s.futureAnn, s.futureGamma, reserve0, reserve1);
    }

    /// @dev Mirrors the genesis-mint seed: closed band at the current marginal spot in the band's `get_p · priceScale`
    /// orientation. Round-down matches {UniPoolPairPriceEma._advanceBand}'s decay target and {UniPoolPairMint} init.
    function seedBand() external {
        s.priceBuy = PriceEma.spotWad(s, false);
        s.priceSell = s.priceBuy;
    }

    /// @dev Clears `invariantD` to model the pre-first-mint state (the seed/genesis guard).
    function clearInvariantD() external {
        s.invariantD = 0;
    }

    function advance(uint256 elapsed) external {
        PriceEma._advanceBand(s, elapsed);
    }

    function band() external view returns (uint256 priceBuy, uint256 priceSell) {
        (priceBuy, priceSell) = (s.priceBuy, s.priceSell);
    }

    /// @dev The quantity the spot-space band tracks: the marginal spot ({spotWad}, WAD, `get_p · priceScale`) —
    /// the TRUE Curve V2 exchange price, NOT the raw reserve ratio. Round-down matches {_advanceBand}'s decay target.
    function spot() external view returns (uint256) {
        return PriceEma.spotWad(s, false);
    }
}

/**
 * @custom:feature The band's once-per-block advance ({UniPoolPairPriceEma._advanceBand}): linear decay of both
 * anchors toward the pre-op spot plus the one-way clamp, gated on `elapsed != 0` and `invariantD != 0`.
 * @dev Asserts the storage-level properties that the pure-function suites cannot see:
 *  - SAME-BLOCK WICK IMMUNITY: with `elapsed == 0` the whole step is skipped, so a dump-and-restore within one
 *    block leaves both anchors untouched — the wick is never captured; pinning an edge requires holding the
 *    displaced price across a block boundary.
 *  - BLOCK-BOUNDARY CAPTURE: a spot that persisted across a block boundary is captured FULLY into the edge it
 *    escaped (the clamp), while the other edge only decays toward it (the linear law).
 *  - ZERO MARGIN AT REST: once the spot has been held for `priceDecay`, both anchors collapse onto it exactly.
 *  - GENESIS GUARD: no-op before the first mint (`invariantD == 0`).
 */
contract TestAdvanceBand is Test {
    // A balanced, in-domain genesis curve: A=100, gamma=1e16, 1:1 peg.
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint128 internal constant PEG_RESERVE = 1_000_000e18;
    // a skewed state, same shape as EffectiveReserves' manipulation fixture (live spot != peg spot)
    uint128 internal constant SKEW_RESERVE0 = 1_000_000e18;
    uint128 internal constant SKEW_RESERVE1 = 1_100_000e18;
    uint256 internal constant PRICE_DECAY = 120;

    AdvanceBandHarness internal h;
    uint256 internal pegSpot;
    uint256 internal skewSpot;

    function setUp() public {
        placePinnedLibraries();
        h = new AdvanceBandHarness(ANN, GAMMA);
        h.setCurve(SKEW_RESERVE0, SKEW_RESERVE1);
        skewSpot = h.spot();
        h.setCurve(PEG_RESERVE, PEG_RESERVE);
        pegSpot = h.spot();
        h.seedBand(); // closed band at the peg spot
        assertTrue(skewSpot != pegSpot, "fixture: the skewed curve must move the spot");
    }

    /// @custom:scenario A same-block wick (move the spot, advance with elapsed = 0, restore) leaves both anchors
    /// untouched — the manipulated spot is never captured, no matter how many same-block updates run.
    function test_sameBlockWickNotCaptured() public {
        h.setCurve(SKEW_RESERVE0, SKEW_RESERVE1); // wick leg: spot pushed off the peg
        h.advance(0); // same-block update: the whole step must be skipped
        (uint256 priceBuy, uint256 priceSell) = h.band();
        assertEq(priceBuy, pegSpot, "same-block advance moved priceBuy");
        assertEq(priceSell, pegSpot, "same-block advance moved priceSell");

        h.setCurve(PEG_RESERVE, PEG_RESERVE); // restore leg: wick complete within the block
        h.advance(0);
        (priceBuy, priceSell) = h.band();
        assertEq(priceBuy, pegSpot, "wick left a trace on priceBuy");
        assertEq(priceSell, pegSpot, "wick left a trace on priceSell");
    }

    /// @custom:scenario A spot held across a block boundary is captured FULLY into the escaped edge by the clamp,
    /// while the opposite edge decays toward it linearly — and the band invariant holds throughout.
    function test_capturesSpotHeldAcrossBlock() public {
        h.setCurve(SKEW_RESERVE0, SKEW_RESERVE1);
        h.advance(12); // one 12s block later, the skewed spot is still there
        (uint256 priceBuy, uint256 priceSell) = h.band();

        (uint256 escaped, uint256 lagging) = skewSpot > pegSpot ? (priceBuy, priceSell) : (priceSell, priceBuy);
        assertEq(escaped, skewSpot, "the escaped edge did not capture the persisted spot");
        // the lagging edge only decays: strictly between the old anchor and the spot after 12s of a 120s window
        uint256 lo = pegSpot < skewSpot ? pegSpot : skewSpot;
        uint256 hi = pegSpot < skewSpot ? skewSpot : pegSpot;
        assertGt(lagging, lo, "lagging edge overshot the spot");
        assertLt(lagging, hi, "lagging edge did not decay at all");
        // band invariant: priceSell <= spot <= priceBuy
        assertLe(priceSell, skewSpot, "band invariant broken below");
        assertGe(priceBuy, skewSpot, "band invariant broken above");
    }

    /// @custom:scenario Zero margin at rest: once the spot has been held for the full decay window, both anchors
    /// collapse exactly onto it.
    function test_bandClosesAfterDecayWindow() public {
        h.setCurve(SKEW_RESERVE0, SKEW_RESERVE1);
        h.advance(PRICE_DECAY);
        (uint256 priceBuy, uint256 priceSell) = h.band();
        assertEq(priceBuy, skewSpot, "priceBuy did not collapse onto the held spot");
        assertEq(priceSell, skewSpot, "priceSell did not collapse onto the held spot");
    }

    /// @custom:scenario Genesis guard: before the first mint (`invariantD == 0`) the advance is a no-op.
    function test_skipsBeforeFirstMint() public {
        h.clearInvariantD();
        h.advance(12);
        (uint256 priceBuy, uint256 priceSell) = h.band();
        assertEq(priceBuy, pegSpot, "pre-mint advance moved priceBuy");
        assertEq(priceSell, pegSpot, "pre-mint advance moved priceSell");
    }
}
