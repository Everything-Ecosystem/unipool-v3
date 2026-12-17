// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";

contract BandOnlyLendingPriceHarness {
    function bandOnly(uint256 priceBuy, uint256 priceSell, bool isToken0Borrowed, bool favorBorrower)
        external
        pure
        returns (uint256)
    {
        return PriceEma._bandOnlyLendingPrice(priceBuy, priceSell, isToken0Borrowed, favorBorrower);
    }

    function core(uint256 spot, uint256 priceBuy, uint256 priceSell, bool isToken0Borrowed, bool favorBorrower)
        external
        pure
        returns (uint256)
    {
        return PriceEma._lendingPriceCore(spot, priceBuy, priceSell, isToken0Borrowed, favorBorrower);
    }

    function trySpotBacked(
        CryptoSwapMath.CurveState memory curve,
        uint256 priceBuy,
        uint256 priceSell,
        bool isToken0Borrowed,
        bool favorBorrower
    ) external view returns (PriceEma.Priceability status, uint256 price) {
        uint256 liveSpot;
        (status, liveSpot) = PriceEma._trySpot(curve, true);
        if (status != PriceEma.Priceability.Priced) return (status, 0);
        price = PriceEma._lendingPriceCore(liveSpot, priceBuy, priceSell, isToken0Borrowed, favorBorrower);
    }
}

contract BandOnlyLendingPriceTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant MIN_P = 1e18;
    uint256 internal constant MAX_P = 1e30;
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;

    BandOnlyLendingPriceHarness internal h;

    function setUp() public {
        h = new BandOnlyLendingPriceHarness();
    }

    function _band(uint256 a, uint256 b) internal pure returns (uint256 priceBuy_, uint256 priceSell_) {
        a = bound(a, MIN_P, MAX_P);
        b = bound(b, MIN_P, MAX_P);
        (priceSell_, priceBuy_) = a < b ? (a, b) : (b, a);
    }

    function _curve(uint128 reserve0, uint128 reserve1) internal pure returns (CryptoSwapMath.CurveState memory) {
        return CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: WAD,
            d: 0,
            precision0: 1,
            precision1: 1,
            reserve0: reserve0,
            reserve1: reserve1
        });
    }

    function testFuzz_bandOnlyLendingPrice_token1LoanReadsTheLenientEdgeDirectly(uint256 a, uint256 b) public view {
        (uint256 priceBuy, uint256 priceSell) = _band(a, b);
        assertEq(h.bandOnly(priceBuy, priceSell, false, true), priceSell, "token1 liquidation: the lower edge");
        assertEq(h.bandOnly(priceBuy, priceSell, false, false), priceBuy, "token1 borrow: the upper edge");
    }

    function testFuzz_bandOnlyLendingPrice_token0LoanReadsTheReciprocalOfTheLenientEdge(uint256 a, uint256 b)
        public
        view
    {
        (uint256 priceBuy, uint256 priceSell) = _band(a, b);
        assertEq(
            h.bandOnly(priceBuy, priceSell, true, true),
            WAD.fullMulDivUp(WAD, priceBuy),
            "token0 liquidation: WAD^2 / upper edge"
        );
        assertEq(
            h.bandOnly(priceBuy, priceSell, true, false),
            WAD.fullMulDivUp(WAD, priceSell),
            "token0 borrow: WAD^2 / lower edge"
        );
    }

    function testFuzz_bandOnlyLendingPrice_equalsCoreWithTheEdgeAsTheLiveSpot(
        uint256 a,
        uint256 b,
        bool isToken0Borrowed,
        bool favorBorrower
    ) public view {
        (uint256 priceBuy, uint256 priceSell) = _band(a, b);
        uint256 edge = (isToken0Borrowed != favorBorrower) ? priceSell : priceBuy;
        assertEq(
            h.bandOnly(priceBuy, priceSell, isToken0Borrowed, favorBorrower),
            h.core(edge, priceBuy, priceSell, isToken0Borrowed, favorBorrower)
        );
    }

    function testFuzz_bandOnlyLendingPrice_neverMoreLenientThanTheSpotBackedPick(
        uint256 a,
        uint256 b,
        uint256 spot,
        bool isToken0Borrowed
    ) public view {
        (uint256 priceBuy, uint256 priceSell) = _band(a, b);
        spot = bound(spot, MIN_P, MAX_P);
        assertLe(
            h.core(spot, priceBuy, priceSell, isToken0Borrowed, true),
            h.bandOnly(priceBuy, priceSell, isToken0Borrowed, true),
            "a frozen band can only over-liquidate relative to a priced spot"
        );
        assertGe(
            h.core(spot, priceBuy, priceSell, isToken0Borrowed, false),
            h.bandOnly(priceBuy, priceSell, isToken0Borrowed, false),
            "a frozen band can only under-price a borrow relative to a priced spot"
        );
    }

    function test_trySpot_dustCurveIsOutOfBoundsWithNoPrice() public view {
        (PriceEma.Priceability status, uint256 price) = h.trySpotBacked(_curve(1000, 1000), 2e18, 1e18, true, true);
        assertEq(uint8(status), uint8(PriceEma.Priceability.OutOfBounds));
        assertEq(price, 0);
    }

    function test_trySpot_healthyCurveIsPricedOffTheSpotBackedPick() public view {
        (PriceEma.Priceability status, uint256 price) =
            h.trySpotBacked(_curve(1_000_000e18, 1_000_000e18), 2e18, 5e17, false, true);
        assertEq(uint8(status), uint8(PriceEma.Priceability.Priced));
        assertEq(price, 5e17, "token1 liquidation: min(priceSell, spot) with the spot near 1");
    }
}
