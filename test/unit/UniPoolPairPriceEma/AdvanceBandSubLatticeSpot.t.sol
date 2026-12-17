// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract SubLatticeSpotHarness {
    IUniPoolPairCore.Storage internal s;

    constructor(uint256 ann, uint256 gamma, uint256 priceScale) {
        s.futureAnn = uint64(ann);
        s.futureGamma = uint64(gamma);
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = priceScale;
        s.priceDecay = 120;
    }

    /// @dev Stages a curve state and re-solves `D` for it (both tokens 18-decimal; token1 valued at `priceScale`).
    function setCurve(uint128 reserve0, uint128 reserve1) external {
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        s.invariantD =
            CryptoSwapMath._getD(s.futureAnn, s.futureGamma, reserve0, uint256(reserve1) * s.priceScale / 1e18);
    }

    function seedBand() external {
        s.priceBuy = PriceEma.spotWad(s, false);
        s.priceSell = s.priceBuy;
    }

    function setLastUpdate(uint256 timestamp) external {
        s.lastUpdateTimestamp = uint64(timestamp);
    }

    function advance(uint256 elapsed) external {
        PriceEma._advanceBand(s, elapsed);
    }

    function band() external view returns (uint256 priceBuy, uint256 priceSell) {
        (priceBuy, priceSell) = (s.priceBuy, s.priceSell);
    }

    function preview() external view returns (uint256 priceBuy, uint256 priceSell) {
        (priceBuy, priceSell) = PriceEma.previewBand(s);
    }

    function status() external view returns (PriceEma.Priceability) {
        return PriceEma.committedStatus(s);
    }

    function spot(bool roundUp) external view returns (uint256) {
        return PriceEma.spotWad(s, roundUp);
    }

    function lendingPrice(bool isToken0Borrowed, bool favorBorrower) external view returns (uint256) {
        return PriceEma._lendingPrice(s, isToken0Borrowed, favorBorrower);
    }
}

/**
 * @custom:feature The band advance on a `Priced` curve whose round-down spot floors to zero on the WAD lattice
 * ({UniPoolPairPriceEma._decayBand}). `Priced` bounds the value-unit `get_p` away from zero, not the scaled
 * `get_p · priceScale / WAD`; a zero anchor would divide every token0 lending price (the anchors' WAD reciprocal) by
 * zero. The advance and its preview must HOLD the last lattice-resolvable anchors instead, and resume once the spot
 * is back on the lattice.
 */
contract TestAdvanceBandSubLatticeSpot is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant PRICE_DECAY = 120;
    // 10x value imbalance at the floor scale: spot 12 wei, on the lattice
    uint128 internal constant LATTICE_RESERVE0 = 10e18;
    uint128 internal constant LATTICE_RESERVE1 = 1e36;
    // 100x: the last lattice step, spot 1 wei
    uint128 internal constant EDGE_RESERVE0 = 1e18;
    uint128 internal constant EDGE_RESERVE1 = 1e36;
    // 150x: still Priced, round-down spot 0
    uint128 internal constant FLOOR_RESERVE0 = 1e18;
    uint128 internal constant FLOOR_RESERVE1 = 1.5e36;

    SubLatticeSpotHarness internal h;
    uint256 internal latticeSpot;

    function setUp() public {
        placePinnedLibraries();
        h = new SubLatticeSpotHarness(ANN, GAMMA, OnePercentGrid.MIN_PRICE);
        h.setCurve(LATTICE_RESERVE0, LATTICE_RESERVE1);
        h.seedBand();
        latticeSpot = h.spot(false);
        assertGt(latticeSpot, 1, "fixture: the lattice spot must sit above one wei");
    }

    /// @custom:scenario Fixture sanity: the floored state is `Priced`, its round-down spot is 0, its round-up spot 1.
    function test_fixture_flooredStateIsPricedWithZeroRoundDownSpot() public {
        h.setCurve(FLOOR_RESERVE0, FLOOR_RESERVE1);
        assertEq(uint8(h.status()), uint8(PriceEma.Priceability.Priced), "Priced");
        assertEq(h.spot(false), 0, "round-down spot floors to zero");
        assertEq(h.spot(true), 1, "round-up spot is one wei");
    }

    /// @custom:scenario A full decay window over a floored spot leaves both anchors on the last lattice spot.
    function test_advanceBand_holdsAnchorsOnFlooredSpot() public {
        h.setCurve(FLOOR_RESERVE0, FLOOR_RESERVE1);
        h.advance(PRICE_DECAY);
        (uint256 priceBuy, uint256 priceSell) = h.band();
        assertEq(priceBuy, latticeSpot, "priceBuy left the lattice");
        assertEq(priceSell, latticeSpot, "priceSell left the lattice");
        h.advance(1);
        (priceBuy, priceSell) = h.band();
        assertEq(priceSell, latticeSpot, "a partial window moved priceSell toward zero");
    }

    /// @custom:scenario The preview mirrors the hold: what every preamble-gated view prices against stays nonzero.
    function test_previewBand_holdsAnchorsOnFlooredSpot() public {
        h.setCurve(FLOOR_RESERVE0, FLOOR_RESERVE1);
        h.setLastUpdate(vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + PRICE_DECAY);
        (uint256 priceBuy, uint256 priceSell) = h.preview();
        assertEq(priceBuy, latticeSpot, "previewed priceBuy left the lattice");
        assertEq(priceSell, latticeSpot, "previewed priceSell left the lattice");
    }

    /// @custom:scenario Every lending price still resolves after the hold: the token0 borrow validation pick
    /// `min(priceSell, liveSpot)` reads the rounded-down live spot, zero here, so its reciprocal saturates (no new
    /// token0 borrow), and the other three picks read the held anchor or the rounded-up live spot.
    function test_lendingPrice_resolvesOnFlooredSpot() public {
        h.setCurve(FLOOR_RESERVE0, FLOOR_RESERVE1);
        h.advance(PRICE_DECAY);
        assertEq(h.lendingPrice(true, false), type(uint256).max, "token0 borrow validation");
        assertEq(
            h.lendingPrice(true, true), FixedPointMathLib.fullMulDivUp(WAD, WAD, latticeSpot), "token0 liquidation"
        );
        assertEq(h.lendingPrice(false, false), latticeSpot, "token1 borrow validation");
        assertEq(h.lendingPrice(false, true), 1, "token1 liquidation");
    }

    function test_lendingPrice_token0BorrowPricesOnTheRoundDownLiveSpotBelowTheBand() public {
        h.setCurve(EDGE_RESERVE0, EDGE_RESERVE1);
        uint256 spotDown = h.spot(false);
        assertEq(h.spot(true), spotDown + 1, "fixture: the live spot is off the lattice");
        assertLt(h.spot(true), latticeSpot, "fixture: the live spot does not bind below the band");
        assertEq(h.lendingPrice(true, false), FixedPointMathLib.fullMulDivUp(WAD, WAD, spotDown));
        assertEq(h.lendingPrice(false, false), latticeSpot);
    }

    /// @custom:scenario One wei is still on the lattice: the advance lands both anchors on it, and the hold ends
    /// when the spot comes back from zero.
    function test_advanceBand_resumesOnOneWeiSpot() public {
        h.setCurve(EDGE_RESERVE0, EDGE_RESERVE1);
        assertEq(h.spot(false), 1, "fixture: edge spot is one wei");
        h.advance(PRICE_DECAY);
        (uint256 priceBuy, uint256 priceSell) = h.band();
        assertEq(priceBuy, 1, "priceBuy did not land on the one-wei spot");
        assertEq(priceSell, 1, "priceSell did not land on the one-wei spot");

        h.setCurve(FLOOR_RESERVE0, FLOOR_RESERVE1);
        h.advance(PRICE_DECAY);
        (priceBuy, priceSell) = h.band();
        assertEq(priceSell, 1, "the floored spot pulled priceSell to zero");

        h.setCurve(LATTICE_RESERVE0, LATTICE_RESERVE1);
        h.advance(PRICE_DECAY);
        (priceBuy, priceSell) = h.band();
        assertEq(priceBuy, latticeSpot, "the advance did not resume on priceBuy");
        assertEq(priceSell, latticeSpot, "the advance did not resume on priceSell");
    }
}
