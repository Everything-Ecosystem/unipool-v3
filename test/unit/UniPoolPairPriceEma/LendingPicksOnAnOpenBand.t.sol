// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";

contract LendingPicksOnAnOpenBandHarness {
    function pick(uint256 liveSpot, uint256 priceBuy, uint256 priceSell, bool isToken0Borrowed, bool favorBorrower)
        external
        pure
        returns (uint256)
    {
        return PriceEma._lendingPriceCore(liveSpot, priceBuy, priceSell, isToken0Borrowed, favorBorrower);
    }
}

contract LendingPicksOnAnOpenBandTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant PRICE_SELL = 90e18;
    uint256 internal constant PRICE_BUY = 110e18;
    uint256 internal constant SPOT_BELOW = 80e18;
    uint256 internal constant SPOT_INSIDE = 100e18;
    uint256 internal constant SPOT_ABOVE = 120e18;

    LendingPicksOnAnOpenBandHarness internal h;

    function setUp() public {
        h = new LendingPicksOnAnOpenBandHarness();
    }

    function _token1Borrow(uint256 spot) internal view returns (uint256) {
        return h.pick(spot, PRICE_BUY, PRICE_SELL, false, false);
    }

    function _token1Liquidation(uint256 spot) internal view returns (uint256) {
        return h.pick(spot, PRICE_BUY, PRICE_SELL, false, true);
    }

    function _token0Borrow(uint256 spot) internal view returns (uint256) {
        return h.pick(spot, PRICE_BUY, PRICE_SELL, true, false);
    }

    function _token0Liquidation(uint256 spot) internal view returns (uint256) {
        return h.pick(spot, PRICE_BUY, PRICE_SELL, true, true);
    }

    function test_lendingPriceCore_token1BorrowPicksPriceBuyAboveASpotInsideTheBand() public view {
        assertEq(_token1Borrow(SPOT_INSIDE), PRICE_BUY, "max(priceBuy, spot) with priceBuy above the spot");
        assertEq(_token1Borrow(SPOT_BELOW), PRICE_BUY, "max(priceBuy, spot) with the spot under the band");
        assertEq(_token1Borrow(PRICE_BUY - 1), PRICE_BUY, "a spot one wei under priceBuy still reads priceBuy");
    }

    function test_lendingPriceCore_token1BorrowPicksASpotAboveTheBand() public view {
        assertEq(_token1Borrow(SPOT_ABOVE), SPOT_ABOVE, "max(priceBuy, spot) with the spot over the band");
        assertEq(_token1Borrow(PRICE_BUY + 1), PRICE_BUY + 1, "a spot one wei over priceBuy reads the spot");
    }

    function test_lendingPriceCore_token1LiquidationPicksMinOfPriceSellAndTheSpot() public view {
        assertEq(_token1Liquidation(SPOT_INSIDE), PRICE_SELL, "min(priceSell, spot) with the spot inside the band");
        assertEq(_token1Liquidation(SPOT_ABOVE), PRICE_SELL, "min(priceSell, spot) with the spot over the band");
        assertEq(_token1Liquidation(SPOT_BELOW), SPOT_BELOW, "min(priceSell, spot) with the spot under the band");
    }

    function test_lendingPriceCore_token0BorrowIsTheRoundedUpReciprocalOfMinOfPriceSellAndTheSpot() public view {
        assertEq(_token0Borrow(SPOT_INSIDE), 11_111_111_111_111_112, "ceil(WAD^2 / priceSell), a spot inside");
        assertEq(_token0Borrow(SPOT_ABOVE), 11_111_111_111_111_112, "ceil(WAD^2 / priceSell), a spot over the band");
        assertEq(_token0Borrow(SPOT_BELOW), 12_500_000_000_000_000, "WAD^2 / spot exactly, a spot under the band");
        assertEq(_token0Borrow(3e18), 333_333_333_333_333_334, "the reciprocal rounds up, never down");
    }

    function test_lendingPriceCore_token0LiquidationIsTheRoundedUpReciprocalOfMaxOfPriceBuyAndTheSpot() public view {
        assertEq(_token0Liquidation(SPOT_INSIDE), 9_090_909_090_909_091, "ceil(WAD^2 / priceBuy), a spot inside");
        assertEq(_token0Liquidation(SPOT_BELOW), 9_090_909_090_909_091, "ceil(WAD^2 / priceBuy), a spot under");
        assertEq(_token0Liquidation(SPOT_ABOVE), 8_333_333_333_333_334, "ceil(WAD^2 / spot), a spot over the band");
        assertEq(_token0Liquidation(125e18), 8_000_000_000_000_000, "WAD^2 / spot exactly when it divides");
    }

    function test_lendingPriceCore_everyPickOnTheOpenBandLiesBetweenItsTwoOperands() public view {
        uint256[3] memory spots = [SPOT_BELOW, SPOT_INSIDE, SPOT_ABOVE];
        for (uint256 k; k < spots.length; ++k) {
            uint256 spot = spots[k];
            assertGe(_token1Borrow(spot), PRICE_BUY, "a token1 borrow never under priceBuy");
            assertGe(_token1Borrow(spot), spot, "a token1 borrow never under the spot");
            assertLe(_token1Liquidation(spot), PRICE_SELL, "a token1 liquidation never over priceSell");
            assertLe(_token1Liquidation(spot), spot, "a token1 liquidation never over the spot");
            assertGe(_token0Borrow(spot) * PRICE_SELL, WAD * WAD, "a token0 borrow never under 1/priceSell");
            assertLe((_token0Liquidation(spot) - 1) * PRICE_BUY, WAD * WAD, "a token0 liquidation within 1/priceBuy");
        }
    }
}
