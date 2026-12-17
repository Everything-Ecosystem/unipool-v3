// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairFees as Fees } from "../../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract TrySpotPriceWadHarness {
    IUniPoolPairCore.Storage internal s;

    constructor(uint256 ann, uint256 gamma) {
        s.futureAnn = uint64(ann);
        s.futureGamma = uint64(gamma);
    }

    function setCurve(uint128 reserve0, uint128 reserve1, uint256 priceScale) external {
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = priceScale;
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        uint256 value0 = uint256(reserve0);
        uint256 value1 = uint256(reserve1) * priceScale / 1e18;
        s.invariantD = CryptoSwapMath._getD(s.futureAnn, s.futureGamma, value0, value1);
        s.invariantDAnn = s.futureAnn;
        s.invariantDGamma = s.futureGamma;
    }

    function drain(bool isToken0) external {
        (isToken0 ? s.token0 : s.token1).pricingReserve = 0;
    }

    function setReservesRaw(uint128 reserve0, uint128 reserve1) external {
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
    }

    function trySpot() external view returns (bool ok_, uint256 spot_) {
        (,, ok_, spot_) = PriceEma.sweepBasis(Fees._curveState(s), true, s.priceBuy, s.priceSell);
    }

    function status() external view returns (PriceEma.Priceability status_) {
        status_ = PriceEma.committedStatus(s);
    }

    function spot() external view returns (uint256) {
        return PriceEma._spotPriceWad(s);
    }
}

contract TrySpotPriceWadTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant WAD = 1e18;

    TrySpotPriceWadHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new TrySpotPriceWadHarness(ANN, GAMMA);
        h.setCurve(2_000_000e18, 1_000_000e18, 2e18);
    }

    function test_sweepBasis_spotMatchesSpotPriceWadOnHealthyCurve() public view {
        (bool ok, uint256 trySpot) = h.trySpot();
        assertTrue(ok, "healthy curve is priceable");
        assertEq(trySpot, h.spot(), "exact parity with the reverting reader");
        assertApproxEqRel(trySpot, 2e18, 0.0001e18, "balanced 2:1 pool spots at the price scale");
    }

    function test_sweepBasis_spotMatchesSpotPriceWadOffPeg() public {
        h.setCurve(2_400_000e18, 800_000e18, 2e18);
        (bool ok, uint256 trySpot) = h.trySpot();
        assertTrue(ok, "skewed curve is priceable");
        assertEq(trySpot, h.spot(), "exact parity off-peg");
    }

    function test_sweepBasis_token0OutOfRatioClassifiesZero() public {
        h.drain(true);
        (bool ok, uint256 trySpot) = h.trySpot();
        assertTrue(ok, "token0 drain classifies");
        assertEq(trySpot, 0, "falling sentinel: every token0-sell wall stale/traversed");
        assertEq(h.spot(), 0, "the sentinel equals getP's own x0 == 0 limit");
    }

    function test_sweepBasis_token1OutOfRatioClassifiesMax() public {
        h.drain(false);
        (bool ok, uint256 trySpot) = h.trySpot();
        assertTrue(ok, "token1 drain classifies");
        assertEq(trySpot, type(uint256).max, "rising sentinel: every token1-sell wall stale/traversed");
        vm.expectRevert(FixedPointMathLib.FullMulDivFailed.selector);
        h.spot();
    }

    function test_sweepBasis_unclassifiableUnpriceableIsNotOk() public {
        h.setReservesRaw(1_000_000e18, 1e18);
        (bool ok, uint256 trySpot) = h.trySpot();
        assertFalse(ok, "below MIN_X_RATIO with both sides nonzero: no drain orientation to classify");
        assertEq(trySpot, 0, "no spot on the failure value");
    }

    function _assertStatus(PriceEma.Priceability expected, string memory reason) internal view {
        assertEq(uint256(h.status()), uint256(expected), reason);
    }

    function test_committedStatus_pricedOnHealthyCurve() public view {
        _assertStatus(PriceEma.Priceability.Priced, "a priceable curve is not a terminal");
    }

    function test_committedStatus_outOfBoundsBelowAbsoluteScaleFloor() public {
        h.setReservesRaw(1000, 500);
        _assertStatus(PriceEma.Priceability.OutOfBounds, "balanced dust below MIN_X is the absolute-scale terminal");
    }

    function test_committedStatus_outOfBoundsInSubMinDWindow() public {
        h.setReservesRaw(2e12, 1e12);
        _assertStatus(PriceEma.Priceability.OutOfBounds, "above MIN_X but any solved D lands below MIN_D");
    }

    function test_committedStatus_outOfRatioOnRatioBreak() public {
        h.setReservesRaw(1_000_000e18, 1e18);
        _assertStatus(PriceEma.Priceability.OutOfRatio, "a ratio break is OutOfRatio, never the absolute-scale class");
    }
}
