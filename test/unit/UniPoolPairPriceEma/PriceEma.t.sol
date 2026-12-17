// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";

/// @dev Exposes the pure {UniPoolPairPriceEma} primitives externally for testing.
contract PriceEmaHarness {
    function calcDecayedPrice(uint256 price, uint256 pSpot, uint256 elapsed, uint256 decay)
        external
        pure
        returns (uint256)
    {
        return PriceEma._calcDecayedPrice(price, pSpot, elapsed, decay);
    }
}

/**
 * @custom:feature Property tests for the lending band's linear decay law ({UniPoolPairPriceEma._calcDecayedPrice}). The
 * band itself (`max`/`min` clamp against the live spot) is tested in
 * `AdvanceBand.t.sol`, and the marginal-spot pricing basis ({UniPoolPairPriceEma.spotWad}) in `SpotWad.t.sol`.
 * @dev Standard, unit-agnostic fixed-point math (no Curve reference needed); asserts the decay law's properties:
 * no-move-in-block, full collapse at the window, boundedness, monotonicity in elapsed, and the lazy-application
 * compounding pin (split decay retains MORE of the old price — the linear law is intentionally NOT tx-count
 * invariant).
 */
contract TestUniPoolPairPriceEma is Test {
    /// @dev Prices are RAY (1e27)-scaled; bound to a wide-but-safe range around it.
    uint256 internal constant MIN_P = 1e18;
    uint256 internal constant MAX_P = 1e40;
    uint256 internal constant MAX_DECAY = 3600;

    PriceEmaHarness internal h;

    function setUp() public {
        h = new PriceEmaHarness();
    }

    /// @custom:scenario No elapsed time (same block) leaves the anchor unchanged.
    function testFuzz_noMoveInBlock(uint256 price, uint256 pSpot, uint256 decay) public view {
        price = bound(price, MIN_P, MAX_P);
        pSpot = bound(pSpot, MIN_P, MAX_P);
        decay = bound(decay, 1, MAX_DECAY);
        assertEq(h.calcDecayedPrice(price, pSpot, 0, decay), price, "elapsed=0 must not move the anchor");
    }

    /// @custom:scenario Once the decay window has fully elapsed, the anchor collapses EXACTLY onto the spot.
    function testFuzz_fullCollapseAtWindow(uint256 price, uint256 pSpot, uint256 elapsed, uint256 decay) public view {
        price = bound(price, MIN_P, MAX_P);
        pSpot = bound(pSpot, MIN_P, MAX_P);
        decay = bound(decay, 1, MAX_DECAY);
        elapsed = bound(elapsed, decay, 1e9);
        assertEq(h.calcDecayedPrice(price, pSpot, elapsed, decay), pSpot, "elapsed >= decay must land exactly on spot");
    }

    /// @custom:scenario The decayed anchor is a weighted average — it stays between the old anchor and the spot
    /// (exact: the ± step form never over- or undershoots).
    function testFuzz_bounded(uint256 price, uint256 pSpot, uint256 elapsed, uint256 decay) public view {
        price = bound(price, MIN_P, MAX_P);
        pSpot = bound(pSpot, MIN_P, MAX_P);
        elapsed = bound(elapsed, 0, 1e7);
        decay = bound(decay, 1, MAX_DECAY);

        uint256 r = h.calcDecayedPrice(price, pSpot, elapsed, decay);
        (uint256 lo, uint256 hi) = price < pSpot ? (price, pSpot) : (pSpot, price);
        assertGe(r, lo, "decayed anchor below the [price, spot] range");
        assertLe(r, hi, "decayed anchor above the [price, spot] range");
    }

    /// @custom:scenario More elapsed time moves the anchor at least as close to the spot (monotone in elapsed;
    /// exact, since the floored step is non-decreasing in elapsed).
    function testFuzz_monotoneInElapsed(uint256 price, uint256 pSpot, uint256 e1, uint256 e2, uint256 decay)
        public
        view
    {
        price = bound(price, MIN_P, MAX_P);
        pSpot = bound(pSpot, MIN_P, MAX_P);
        decay = bound(decay, 1, MAX_DECAY);
        e1 = bound(e1, 0, 1e6);
        e2 = bound(e2, e1, 1e6); // e2 >= e1

        uint256 r1 = h.calcDecayedPrice(price, pSpot, e1, decay);
        uint256 r2 = h.calcDecayedPrice(price, pSpot, e2, decay);
        uint256 d1 = pSpot > r1 ? pSpot - r1 : r1 - pSpot;
        uint256 d2 = pSpot > r2 ? pSpot - r2 : r2 - pSpot;
        assertLe(d2, d1, "more elapsed did not move the anchor closer to spot");
    }

    /// @custom:scenario Compounding pin: splitting the elapsed interval across two lazy updates
    /// retains AT LEAST as much of the old anchor as one update over the same total elapsed — `(1−a)(1−b) ≥
    /// 1−a−b`.
    /// Frequent pool activity therefore shades the linear law toward exponential (τ = decay), keeping the band open
    /// LONGER — conservative-direction only. The linear law does not (and must not) satisfy tx-count invariance.
    function testFuzz_splitDecayRetainsMore(uint256 price, uint256 pSpot, uint256 e1, uint256 e2, uint256 decay)
        public
        view
    {
        price = bound(price, MIN_P, MAX_P);
        pSpot = bound(pSpot, MIN_P, MAX_P);
        decay = bound(decay, 1, MAX_DECAY);
        e1 = bound(e1, 1, MAX_DECAY);
        e2 = bound(e2, 1, MAX_DECAY);

        uint256 split = h.calcDecayedPrice(h.calcDecayedPrice(price, pSpot, e1, decay), pSpot, e2, decay);
        uint256 once = h.calcDecayedPrice(price, pSpot, e1 + e2, decay);
        uint256 dSplit = pSpot > split ? pSpot - split : split - pSpot;
        uint256 dOnce = pSpot > once ? pSpot - once : once - pSpot;
        // 1 wei of slack: `once`'s floored step can leave it up to 1 wei further from the spot than exact
        assertGe(dSplit + 1, dOnce, "split decay converged further than a single step over the same elapsed");
    }
}
