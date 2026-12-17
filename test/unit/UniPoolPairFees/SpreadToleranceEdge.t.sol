// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { BPS, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as Fees } from "../../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract SpreadToleranceEdgeHarness {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;

    function seed(uint128 reserve0, uint128 reserve1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = WAD;
        s.initialAnn = ANN;
        s.futureAnn = ANN;
        s.initialGamma = GAMMA;
        s.futureGamma = GAMMA;
        s.initialAGammaTime = uint64(block.timestamp);
        s.futureAGammaTime = uint64(block.timestamp);
        s.priceOracle = WAD;
        s.lastPrices = WAD;
        s.priceTimestamp = uint40(block.timestamp);
        s.lastUpdateTimestamp = uint64(block.timestamp);
        s.maTime = 866;
        s.adjustmentStep = 2e15;
        s.virtualPrice = WAD;
        s.xcpProfit = WAD;
        s.swapPriceToleranceBps = type(uint16).max;
        s.lpSupply = WAD;
    }

    function setGuard(uint16 tolBps, uint256 priceBuy, uint256 priceSell) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.swapPriceToleranceBps = tolBps;
        s.priceBuy = priceBuy;
        s.priceSell = priceSell;
    }

    function requireSpread(bool isToken0Out, uint256 pReal) external view {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        Fees._requireSpreadWithinTolerance(s, isToken0Out, pReal, s.swapPriceToleranceBps);
    }

    function guarded(bool isToken0Out) external returns (bool priceable_) {
        priceable_ = Repeg.tweakPriceGuarded(Utils._getMainStorage(), isToken0Out);
    }

    function validate(bool isToken0Out) external view {
        Fees.validateSpreads(Utils._getMainStorage(), isToken0Out);
    }

    function quoteWithin(bool isToken0Out) external view returns (bool ok_) {
        ok_ = PriceEma.spreadWithinTolerance(Utils._getMainStorage(), isToken0Out, 0, 0);
    }

    function spot() external view returns (bool ok_, uint256 spot_) {
        (ok_, spot_) = PriceEma._trySpotWad(Utils._getMainStorage(), false);
    }
}

contract UniPoolPairFeesSpreadToleranceEdgeTest is Test {
    uint16 internal constant TOL = 2500;
    uint256 internal constant FAR = 1;

    SpreadToleranceEdgeHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
        harness = new SpreadToleranceEdgeHarness();
        harness.seed(2e22, 1.5e22);
    }

    function _anchors(bool isToken0Out, uint256 anchor) internal pure returns (uint256 priceBuy_, uint256 priceSell_) {
        (priceBuy_, priceSell_) = isToken0Out ? (anchor, FAR) : (FAR, anchor);
    }

    function _setAnchor(bool isToken0Out, uint256 anchor) internal {
        (uint256 priceBuy, uint256 priceSell) = _anchors(isToken0Out, anchor);
        harness.setGuard(TOL, priceBuy, priceSell);
    }

    function _assertFormulaEdge(bool isToken0Out, uint256 pReal, uint256 anchor, uint256 pastAnchor) internal {
        uint256 diff = pReal > anchor ? pReal - anchor : anchor - pReal;
        uint256 base = pReal < anchor ? pReal : anchor;
        assertEq(diff * BPS, uint256(TOL) * base, "setup: the anchor sits exactly on diff*BPS == tol*min");

        _setAnchor(isToken0Out, anchor);
        harness.requireSpread(isToken0Out, pReal);

        _setAnchor(isToken0Out, pastAnchor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.requireSpread(isToken0Out, pReal);
    }

    function _assertMaxBaseWouldAdmit(uint256 pReal, uint256 pastAnchor) internal pure {
        uint256 diff = pReal > pastAnchor ? pReal - pastAnchor : pastAnchor - pReal;
        uint256 maxBase = pReal > pastAnchor ? pReal : pastAnchor;
        assertLe(diff * BPS, uint256(TOL) * maxBase, "setup: a max(pReal, anchor) base would admit one past");
    }

    function test_requireSpreadWithinTolerance_admitsAnchorAboveSpotAtTheInclusiveEdge_token0Out() public {
        _assertFormulaEdge(true, 1e18, 1.25e18, 1.25e18 + 1);
        _assertMaxBaseWouldAdmit(1e18, 1.25e18 + 1);
    }

    function test_requireSpreadWithinTolerance_admitsAnchorBelowSpotAtTheInclusiveEdge_token0Out() public {
        _assertFormulaEdge(true, 1e18, 0.8e18, 0.8e18 - 1);
        _assertMaxBaseWouldAdmit(1e18, 0.8e18 - 1);
    }

    function test_requireSpreadWithinTolerance_admitsAnchorAboveSpotAtTheInclusiveEdge_token1Out() public {
        _assertFormulaEdge(false, 1e18, 1.25e18, 1.25e18 + 1);
        _assertMaxBaseWouldAdmit(1e18, 1.25e18 + 1);
    }

    function test_requireSpreadWithinTolerance_admitsAnchorBelowSpotAtTheInclusiveEdge_token1Out() public {
        _assertFormulaEdge(false, 1e18, 0.8e18, 0.8e18 - 1);
        _assertMaxBaseWouldAdmit(1e18, 0.8e18 - 1);
    }

    function test_requireSpreadWithinTolerance_refusesOneWeiOfSpotPastTheEdge() public {
        _setAnchor(true, 1e18);
        harness.requireSpread(true, 1.25e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.requireSpread(true, 1.25e18 + 1);

        harness.requireSpread(true, 0.8e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.requireSpread(true, 0.8e18 - 1);
    }

    function test_requireSpreadWithinTolerance_readsOnlyTheLaggedAnchorOfTheDirection() public {
        harness.setGuard(TOL, 1.25e18, 0.8e18 - 1);
        harness.requireSpread(true, 1e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.requireSpread(false, 1e18);

        harness.setGuard(TOL, 1.25e18 + 1, 0.8e18);
        harness.requireSpread(false, 1e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.requireSpread(true, 1e18);
    }

    function _spot() internal view returns (uint256 spot_) {
        bool ok;
        (ok, spot_) = harness.spot();
        assertTrue(ok, "setup: the seeded curve is priceable");
    }

    function _edgeAbove(uint256 spot) internal pure returns (uint256 anchor_) {
        anchor_ = spot + spot * TOL / BPS;
    }

    function _edgeBelow(uint256 spot) internal pure returns (uint256 anchor_) {
        anchor_ = (spot * BPS + BPS + TOL - 1) / (BPS + TOL);
    }

    function _assertCommittedEdge(bool isToken0Out, uint256 anchor, uint256 pastAnchor) internal {
        _setAnchor(isToken0Out, pastAnchor);
        assertFalse(harness.quoteWithin(isToken0Out), "the quote twin refuses one wei past the edge");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.validate(isToken0Out);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.guarded(isToken0Out);

        _setAnchor(isToken0Out, anchor);
        assertTrue(harness.quoteWithin(isToken0Out), "the quote twin admits the edge anchor");
        harness.validate(isToken0Out);
        assertTrue(harness.guarded(isToken0Out), "the swap's guarded tweak admits the edge anchor");
    }

    function test_tweakPriceGuarded_admitsTheLargestAnchorAboveSpotAndRefusesOneMore_token0Out() public {
        uint256 spot = _spot();
        uint256 anchor = _edgeAbove(spot);
        assertLe((anchor - spot) * BPS, uint256(TOL) * spot, "the edge anchor is inside the bound");
        assertGt((anchor + 1 - spot) * BPS, uint256(TOL) * spot, "one wei more is outside the bound");
        _assertCommittedEdge(true, anchor, anchor + 1);
    }

    function test_tweakPriceGuarded_admitsTheLargestAnchorAboveSpotAndRefusesOneMore_token1Out() public {
        uint256 spot = _spot();
        uint256 anchor = _edgeAbove(spot);
        _assertCommittedEdge(false, anchor, anchor + 1);
    }

    function test_tweakPriceGuarded_admitsTheSmallestAnchorBelowSpotAndRefusesOneLess_token0Out() public {
        uint256 spot = _spot();
        uint256 anchor = _edgeBelow(spot);
        assertLe((spot - anchor) * BPS, uint256(TOL) * anchor, "the edge anchor is inside the bound");
        assertGt((spot - anchor + 1) * BPS, uint256(TOL) * (anchor - 1), "one wei less is outside the bound");
        _assertCommittedEdge(true, anchor, anchor - 1);
    }

    function test_tweakPriceGuarded_admitsTheSmallestAnchorBelowSpotAndRefusesOneLess_token1Out() public {
        uint256 spot = _spot();
        uint256 anchor = _edgeBelow(spot);
        _assertCommittedEdge(false, anchor, anchor - 1);
    }
}
