// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";

contract WalkedAnchorHarness {
    function walkedAnchor(uint256 anchor, uint256 walkEnd, uint256 spot, bool isToken0Out)
        external
        pure
        returns (uint256)
    {
        return PriceEma._walkedAnchor(anchor, walkEnd, spot, isToken0Out);
    }

    function walkEndSpot(CryptoSwapMath.CurveState memory curve, bool isToken0Out) external pure returns (uint256) {
        return PriceEma._walkEndSpot(curve, isToken0Out);
    }
}

contract UniPoolPairPriceEmaWalkedAnchorTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;

    WalkedAnchorHarness internal h;

    function setUp() public {
        h = new WalkedAnchorHarness();
    }

    function testFuzz_walkedAnchor_aBuyRaisesPriceBuyToTheWalkEndOnlyPastTheSpot(
        uint256 anchor,
        uint256 walkEnd,
        uint256 spot
    ) public view {
        uint256 got = h.walkedAnchor(anchor, walkEnd, spot, false);
        assertGe(got, anchor);
        assertTrue(got == anchor || got == walkEnd);
        if (got != anchor) assertGt(got, spot);
        if (walkEnd > anchor && walkEnd > spot) assertEq(got, walkEnd);
    }

    function testFuzz_walkedAnchor_aSellLowersPriceSellToTheWalkEndOnlyPastTheSpot(
        uint256 anchor,
        uint256 walkEnd,
        uint256 spot
    ) public view {
        uint256 got = h.walkedAnchor(anchor, walkEnd, spot, true);
        assertLe(got, anchor);
        assertTrue(got == anchor || got == walkEnd);
        if (got != anchor) {
            assertLt(got, spot);
            assertGt(got, 0);
        }
        if (walkEnd != 0 && walkEnd < anchor && walkEnd < spot) assertEq(got, walkEnd);
    }

    function test_walkEndSpot_roundsOutwardTheWayTheLegWalked() public view {
        CryptoSwapMath.CurveState memory curve = CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: 2e18 + 7,
            d: 0,
            precision0: 1,
            precision1: 1,
            reserve0: 2_000_000e18,
            reserve1: 1_000_000e18
        });
        uint256 value1 = curve.reserve1 * curve.priceScale / WAD;
        curve.d = CryptoSwapMath._getD(ANN, GAMMA, curve.reserve0, value1);
        uint256 getP = CryptoSwapMath._getP(ANN, GAMMA, curve.reserve0, value1, curve.d);
        assertNotEq(mulmod(getP, curve.priceScale, WAD), 0);
        uint256 floorSpot = getP * curve.priceScale / WAD;
        assertEq(h.walkEndSpot(curve, true), floorSpot);
        assertEq(h.walkEndSpot(curve, false), floorSpot + 1);
    }
}
