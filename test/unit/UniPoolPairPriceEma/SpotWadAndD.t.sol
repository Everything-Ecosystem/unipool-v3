// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract SpotWadAndDHarness {
    IUniPoolPairCore.Storage internal s;

    constructor(uint256 ann, uint256 gamma) {
        s.futureAnn = uint64(ann);
        s.futureGamma = uint64(gamma);
    }

    function setCurve(uint128 reserve0, uint128 reserve1, uint256 priceScale, uint256 precision0, uint256 precision1)
        external
    {
        s.precision0 = uint64(precision0);
        s.precision1 = uint64(precision1);
        s.priceScale = priceScale;
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
    }

    function setCheckpoint(uint256 d) external {
        s.invariantD = d;
    }

    function cache() external {
        PriceEma.cacheCommittedLendingTicks(s, 0, 0);
    }

    function spot(bool roundUp) external view returns (uint256) {
        return PriceEma.spotWad(s, roundUp);
    }

    function spotAndD(bool roundUp) external view returns (uint256, uint256) {
        return PriceEma.spotWadAndD(s, roundUp);
    }

    function freshD() external view returns (uint256) {
        uint256 value0 = uint256(s.token0.pricingReserve) * s.precision0;
        uint256 value1 = (uint256(s.token1.pricingReserve) * s.precision1) * s.priceScale / 1e18;
        return CryptoSwapMath._getD(s.futureAnn, s.futureGamma, value0, value1);
    }
}

contract SpotWadAndDTest is Test {
    uint256 internal constant ANN = 100 * 4 * 10_000;
    uint256 internal constant GAMMA = 1e16;

    uint128 internal constant R0 = 2_000_000e18;
    uint128 internal constant R1 = 1_370_000e18;
    uint256 internal constant PS = 1_459_854_014_598_540_145;

    SpotWadAndDHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new SpotWadAndDHarness(ANN, GAMMA);
        h.setCurve(R0, R1, PS, 1, 1);
    }

    function test_spotWadAndD_returnsSpotWadAndTheFreshSolve() public view {
        (uint256 spotUp, uint256 d) = h.spotAndD(true);
        (uint256 spotDown, uint256 dDown) = h.spotAndD(false);
        assertEq(spotUp, h.spot(true));
        assertEq(spotDown, h.spot(false));
        assertEq(d, h.freshD());
        assertEq(dDown, d);
    }

    function test_spotWadAndD_solvesTheReservesNotTheCheckpoint() public {
        h.setCheckpoint(h.freshD() * 2);
        (, uint256 d) = h.spotAndD(true);
        assertEq(d, h.freshD());
    }

    function test_spotWadAndD_solvesMixedDecimalsInValueUnits() public {
        h.setCurve(1000e18, 2_000_000e6, 1e18 / 2000, 1, 1e12);
        (uint256 spot, uint256 d) = h.spotAndD(true);
        assertEq(spot, h.spot(true));
        assertEq(d, h.freshD());
    }

    function test_spotWadAndD_cachedSolveMatchesFresh() public {
        (uint256 spot, uint256 d) = h.spotAndD(true);
        h.cache();
        (uint256 cachedSpot, uint256 cachedD) = h.spotAndD(true);
        assertEq(cachedSpot, spot);
        assertEq(cachedD, d);
    }

    function test_spotWadAndD_cacheMissesAfterReserveChange() public {
        h.cache();
        (, uint256 cachedD) = h.spotAndD(true);
        h.setCurve(R0 * 11 / 10, R1, PS, 1, 1);
        (uint256 spot, uint256 d) = h.spotAndD(true);
        assertEq(spot, h.spot(true));
        assertEq(d, h.freshD());
        assertTrue(d != cachedD);
    }

    function test_spotWadAndD_revertsOnUnpriceableReserves() public {
        h.setCurve(1e12, R1, PS, 1, 1);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.spotAndD(true);
    }

    function test_spotWadAndD_revertsOnUnpriceableReservesFromTheCache() public {
        h.setCurve(1e12, R1, PS, 1, 1);
        h.cache();
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.spotAndD(true);
    }
}
