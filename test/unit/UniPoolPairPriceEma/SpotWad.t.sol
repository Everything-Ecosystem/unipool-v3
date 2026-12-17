// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

/// @dev Holds a real {IUniPoolPairCore.Storage} and exposes {UniPoolPairPriceEma.spotWad} (the marginal spot in the
/// curve's `get_p · priceScale` orientation on the normalized axis — token1 priced in token0 — that the spot-space
/// band tracks) alongside the normalized balance ratio (the peg reference), so the two can be compared on identical
/// curve states. No A/gamma ramp is staged, so {UniPoolPairRamp._currentAGamma} reads `futureAnn`/`futureGamma`
/// directly.
contract SpotWadHarness {
    IUniPoolPairCore.Storage internal s;

    constructor(uint256 ann, uint256 gamma) {
        s.futureAnn = uint64(ann);
        s.futureGamma = uint64(gamma);
    }

    /// @dev Stages a curve state and solves `D` for it (value units = `reserve · precision · [priceScale for
    /// token1]`).
    function setCurve(uint128 reserve0, uint128 reserve1, uint256 priceScale, uint256 precision0, uint256 precision1)
        external
    {
        s.precision0 = uint64(precision0);
        s.precision1 = uint64(precision1);
        s.priceScale = priceScale;
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        uint256 value0 = uint256(reserve0) * precision0;
        uint256 value1 = (uint256(reserve1) * precision1) * priceScale / 1e18;
        s.invariantD = CryptoSwapMath._getD(s.futureAnn, s.futureGamma, value0, value1);
    }

    function spot(bool roundUp) external view returns (uint256) {
        return PriceEma.spotWad(s, roundUp);
    }

    function normalizedRatio() external view returns (uint256) {
        return
            (uint256(s.token0.pricingReserve) * s.precision0) * 1e18 / (uint256(s.token1.pricingReserve) * s.precision1);
    }
}

/**
 * @custom:feature The spot-space band's tracked quantity ({UniPoolPairPriceEma.spotWad}): the TRUE marginal exchange
 * price in the curve's own `value0/value1` orientation (token1 priced in token0, the `priceScale`/`lastPrices` axis)
 * on the NORMALIZED axis — NOT a balance ratio, and NOT on the raw-reserve axis. This suite pins that the transform
 * is peg-exact against the normalized balance ratio (so genesis seeds the band at the economic price), monotonic in
 * the SAME direction (so consuming it directly never inverts the tick trigger), moves LESS than the balance ratio
 * off-peg (the whole economic point), and is decimals-free: unequal token decimals read the SAME number as their
 * 18/18 twin.
 */
contract SpotWadTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000; // DefaultPairConfig.ANN, A = 100
    uint256 internal constant GAMMA = 1e16; // DefaultPairConfig.GAMMA
    uint256 internal constant WAD = 1e18;

    SpotWadHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new SpotWadHarness(ANN, GAMMA);
    }

    /// @custom:property At the balanced peg the marginal spot equals the normalized balance ratio (so genesis-mint
    /// init, which seeds the band from `spotWad`, lands on the economic price).
    function test_pegExact_18dec() public {
        // ETH(18)/USDT(18), peg 2000: reserve0 = 1000 ETH, reserve1 = 2,000,000 USDT, priceScale = WAD/2000.
        h.setCurve(1000e18, 2_000_000e18, 1e18 / 2000, 1, 1);
        // both must read 1/2000 in WAD (one USDT is worth 1/2000 ETH), and agree
        assertApproxEqRel(h.spot(false), WAD / 2000, 0.0001e18, "spot != 1/2000 at peg");
        assertApproxEqRel(h.spot(false), h.normalizedRatio(), 0.0001e18, "spot != normalized ratio at peg");
    }

    /// @custom:property Peg-exact holds for unequal token decimals (6-dec USDT) and reads the SAME number as the
    /// 18/18 twin: the transform carries no precision term, so the tick system consumes a decimals-free price.
    function test_pegExact_6decUsdt() public {
        // ETH(18)/USDT(6): reserve0 = 1000 ETH, reserve1 = 2,000,000 USDT (6-dec), precision1 = 1e12, priceScale =
        // WAD/2000
        h.setCurve(1000e18, 2_000_000e6, 1e18 / 2000, 1, 1e12);
        assertApproxEqRel(h.spot(false), WAD / 2000, 0.0001e18, "spot != 1/2000 at peg (6-dec)");
        assertApproxEqRel(h.spot(false), h.normalizedRatio(), 0.0001e18, "spot != normalized ratio at peg (6-dec)");
        assertLt(h.spot(false), WAD / 2000 * 2, "no 1e12 raw-axis inflation");
    }

    /// @custom:property The 18/6 layout of the same pool reads the same spot too (both orientations of the gap).
    function test_pegExact_6decToken0() public {
        // USDT(6)/ETH(18): reserve0 = 2,000,000 USDT, reserve1 = 1000 ETH, precision0 = 1e12, priceScale = 2000·WAD
        h.setCurve(2_000_000e6, 1000e18, 2000e18, 1e12, 1);
        assertApproxEqRel(h.spot(false), 2000 * WAD, 0.0001e18, "spot != 2000 at peg (6-dec token0)");
        assertApproxEqRel(h.spot(false), h.normalizedRatio(), 0.0001e18, "spot != normalized ratio (6-dec token0)");
    }

    /// @custom:property The marginal spot moves in the SAME direction as the balance ratio value0/value1 (falls when
    /// token0 gets scarcer, rises when it gets abundant) — the no-inversion guarantee for feeding it straight into
    /// the tick math.
    function test_monotonicSameDirectionAsBalanceRatio() public {
        h.setCurve(1000e18, 2_000_000e18, 1e18 / 2000, 1, 1);
        uint256 basePeg = h.spot(false);

        h.setCurve(950e18, 2_000_000e18, 1e18 / 2000, 1, 1); // token0 scarcer
        assertLt(h.spot(false), basePeg, "spot must fall when token0 scarcer");
        assertLt(h.normalizedRatio(), basePeg, "balance ratio must fall when token0 scarcer");

        h.setCurve(1050e18, 2_000_000e18, 1e18 / 2000, 1, 1); // token0 abundant
        assertGt(h.spot(false), basePeg, "spot must rise when token0 abundant");
        assertGt(h.normalizedRatio(), basePeg, "balance ratio must rise when token0 abundant");
    }

    /// @custom:property Off-peg the marginal spot moves FAR LESS than the balance ratio (the flat Curve V2 curve): this
    /// is the economic reason the band reads the marginal spot: it does not chase the amplified ratio.
    function test_marginalMovesLessThanRawOffPeg() public {
        h.setCurve(1000e18, 2_000_000e18, 1e18 / 2000, 1, 1);
        uint256 basePeg = h.spot(false);
        uint256 baseRaw = h.normalizedRatio();

        h.setCurve(950e18, 2_000_000e18, 1e18 / 2000, 1, 1); // token0 scarcer 5%
        uint256 spotDelta = basePeg - h.spot(false);
        uint256 rawDelta = baseRaw - h.normalizedRatio();
        assertLt(spotDelta, rawDelta, "spot must move less than the balance ratio off-peg");
        // and the raw ratio should overshoot by a large factor (curve is flat: ~-5% raw vs << -1% spot)
        assertGt(rawDelta, spotDelta * 10, "balance ratio should amplify the move vs the marginal spot");
    }

    /// @custom:property Round-up never underestimates round-down (favours the protocol at the lending call sites).
    function test_roundUpGteRoundDown() public {
        h.setCurve(950e18, 2_000_000e18, 1e18 / 2000, 1, 1);
        assertGe(h.spot(true), h.spot(false), "roundUp must be >= roundDown");
    }
}
