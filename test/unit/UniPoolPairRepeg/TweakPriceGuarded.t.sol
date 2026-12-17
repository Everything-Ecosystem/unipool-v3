// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { BPS, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as Fees } from "../../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract TweakPriceGuardedHarness {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;

    function seed(uint128 reserve0, uint128 reserve1, uint256 priceScale, uint256 priceOracle) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.pricingReserve = reserve0;
        s.token1.pricingReserve = reserve1;
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = priceScale;
        s.initialAnn = ANN;
        s.futureAnn = ANN;
        s.initialGamma = GAMMA;
        s.futureGamma = GAMMA;
        s.initialAGammaTime = uint64(block.timestamp);
        s.futureAGammaTime = uint64(block.timestamp);
        s.priceOracle = priceOracle;
        s.lastPrices = priceOracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.maTime = 866;
        s.allowedExtraProfit = 0;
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

    function setParked(bool parked0, bool parked1) external {
        Utils._setParked(parked0, parked1);
    }

    function guarded(bool isToken0Out) external returns (bool priceable_) {
        priceable_ = Repeg.tweakPriceGuarded(Utils._getMainStorage(), isToken0Out);
    }

    function tweakThenValidate(bool isToken0Out) external returns (bool priceable_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        priceable_ = Repeg.tweakPrice(s);
        Fees.validateSpreads(s, isToken0Out);
    }

    function tweak() external returns (bool priceable_) {
        priceable_ = Repeg.tweakPrice(Utils._getMainStorage());
    }

    function spot() external view returns (bool ok_, uint256 spot_) {
        (ok_, spot_) = PriceEma._trySpotWad(Utils._getMainStorage(), false);
    }

    function priceScaleView() external view returns (uint256 priceScale_) {
        priceScale_ = Utils._getMainStorage().priceScale;
    }
}

contract RepegTweakPriceGuardedTest is Test {
    using SafeCastLib for uint256;

    uint16 internal constant WIDE_TOLERANCE_BPS = 4000;

    TweakPriceGuardedHarness internal harness;
    TweakPriceGuardedHarness internal baseline;
    TweakPriceGuardedHarness internal probe;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
        harness = new TweakPriceGuardedHarness();
        baseline = new TweakPriceGuardedHarness();
        probe = new TweakPriceGuardedHarness();
    }

    function test_tweakPriceGuarded_admitsTheCommittedRepegSpotAtTheToleranceEdge() public {
        (uint256 preSpot, uint256 postSpot) = _seedRepeg();
        assertGt(postSpot, preSpot);
        uint256 edge = _lowerEdge(postSpot);
        harness.setGuard(WIDE_TOLERANCE_BPS, edge, edge);

        assertTrue(harness.guarded(true));
        assertEq(harness.priceScaleView(), 1.2e18);
    }

    function test_tweakPriceGuarded_refusesTheCommittedRepegSpotOneWeiPastTheEdge_thePreRepegSpotInside() public {
        (uint256 preSpot, uint256 postSpot) = _seedRepeg();
        uint256 anchor = _lowerEdge(postSpot) - 1;
        assertLe((preSpot - anchor) * BPS, uint256(WIDE_TOLERANCE_BPS) * anchor);
        harness.setGuard(WIDE_TOLERANCE_BPS, anchor, anchor);
        baseline.setGuard(WIDE_TOLERANCE_BPS, anchor, anchor);
        baseline.setParked(true, false);

        assertTrue(baseline.guarded(true));
        assertEq(baseline.priceScaleView(), WAD);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.guarded(true);
    }

    function test_tweakPriceGuarded_commitsAStepThatMovesARefusedSpotBackInside() public {
        (uint256 preSpot, uint256 postSpot) = _seedRepeg();
        uint256 anchor = (preSpot + postSpot) / 2 * (BPS + WIDE_TOLERANCE_BPS) / BPS;
        harness.setGuard(WIDE_TOLERANCE_BPS, anchor, anchor);
        baseline.setGuard(WIDE_TOLERANCE_BPS, anchor, anchor);
        baseline.setParked(true, false);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        baseline.guarded(true);
        assertTrue(harness.guarded(true));
        assertEq(harness.priceScaleView(), 1.2e18);
    }

    function test_tweakPriceGuarded_admitsTheUnmovedSpotWithoutARepeg() public {
        harness.seed(2e22, 1.5e22, WAD, WAD);
        (, uint256 spotNow) = harness.spot();
        harness.setGuard(0, spotNow, spotNow);

        assertTrue(harness.guarded(true));
        assertEq(harness.priceScaleView(), WAD);
    }

    function test_tweakPriceGuarded_refusesOneWeiOffTheCommittedSpot() public {
        harness.seed(2e22, 1.5e22, WAD, WAD);
        (, uint256 spotNow) = harness.spot();
        harness.setGuard(0, spotNow + 1, spotNow + 1);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        harness.guarded(true);
    }

    function test_tweakPriceGuarded_checksOnlyTheLaggedAnchor() public {
        harness.seed(2e22, 1.5e22, WAD, WAD);
        baseline.seed(2e22, 1.5e22, WAD, WAD);
        (, uint256 spotNow) = harness.spot();
        harness.setGuard(0, spotNow, 1);
        baseline.setGuard(0, spotNow, 1);

        assertTrue(harness.guarded(true));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        baseline.guarded(false);
    }

    function test_tweakPriceGuarded_skipsTheGuardOnAnUnpriceableCurve() public {
        harness.seed(1e17, 1e22, WAD, WAD);
        harness.setGuard(0, 1, 1);

        assertFalse(harness.guarded(true));
    }

    function test_tweakPriceGuarded_skipsTheGuardAtTheDisabledSentinel() public {
        harness.seed(2e22, 1.5e22, WAD, WAD);
        harness.setGuard(type(uint16).max, 1, 1);

        assertTrue(harness.guarded(true));
    }

    function testFuzz_tweakPriceGuarded_matchesTweakPriceThenValidateSpreads(
        uint256 reserveSeed,
        uint256 scaleSeed,
        uint256 oracleSeed,
        uint256 guardSeed,
        bool isToken0Out
    ) public {
        uint256 priceScale = bound(scaleSeed, 0.5e18, 2e18);
        (uint128 reserve0, uint128 reserve1) = _reserves(reserveSeed, priceScale);
        uint256 oracle = _oracle(oracleSeed, priceScale);
        bool parked = guardSeed % 8 == 0;
        harness.seed(reserve0, reserve1, priceScale, oracle);
        baseline.seed(reserve0, reserve1, priceScale, oracle);
        probe.seed(reserve0, reserve1, priceScale, oracle);
        harness.setParked(parked, false);
        baseline.setParked(parked, false);
        probe.setParked(parked, false);

        (uint16 tolBps, uint256 anchor) = _guard(guardSeed, priceScale);
        harness.setGuard(tolBps, anchor, anchor);
        baseline.setGuard(tolBps, anchor, anchor);

        vm.recordLogs();
        vm.record();
        (bool okGuarded, bytes memory retGuarded) =
            address(harness).call(abi.encodeCall(harness.guarded, (isToken0Out)));
        Vm.Log[] memory logsGuarded = vm.getRecordedLogs();
        (bool okBaseline, bytes memory retBaseline) =
            address(baseline).call(abi.encodeCall(baseline.tweakThenValidate, (isToken0Out)));
        Vm.Log[] memory logsBaseline = vm.getRecordedLogs();

        assertEq(okGuarded, okBaseline);
        assertEq(retGuarded, retBaseline);
        _assertSameLogs(logsGuarded, logsBaseline);
        _assertSameWrites();
    }

    function _seedRepeg() internal returns (uint256 preSpot_, uint256 postSpot_) {
        harness.seed(1e22, 1e22, WAD, 2 * WAD);
        baseline.seed(1e22, 1e22, WAD, 2 * WAD);
        probe.seed(1e22, 1e22, WAD, 2 * WAD);
        probe.setGuard(WIDE_TOLERANCE_BPS, 1, 1);
        (, preSpot_) = probe.spot();
        assertTrue(probe.tweak());
        assertEq(probe.priceScaleView(), 1.2e18);
        (, postSpot_) = probe.spot();
    }

    function _lowerEdge(uint256 spot) internal pure returns (uint256 anchor_) {
        anchor_ = (spot * BPS + BPS + WIDE_TOLERANCE_BPS - 1) / (BPS + WIDE_TOLERANCE_BPS);
    }

    function _reserves(uint256 seed, uint256 priceScale) internal pure returns (uint128 reserve0_, uint128 reserve1_) {
        if (seed % 8 == 0) {
            uint256 exponent0 = 6 + (seed >> 8) % 28;
            uint256 exponent1 = exponent0 + (seed >> 16) % 9 - 4;
            return ((10 ** exponent0).toUint128(), (10 ** exponent1).toUint128());
        }
        uint256 reserve0 = bound(seed >> 8, 1e20, 1e26);
        uint256 reserve1 = reserve0 * WAD / priceScale;
        reserve1 = bound(seed >> 128, reserve1 - reserve1 / 20, reserve1 + reserve1 / 20);
        (reserve0_, reserve1_) = (reserve0.toUint128(), reserve1.toUint128());
    }

    function _oracle(uint256 seed, uint256 priceScale) internal pure returns (uint256 oracle_) {
        uint256 mode = seed % 3;
        if (mode == 0) return priceScale;
        if (mode == 1) return priceScale * bound(seed >> 8, 0.5e18, 2e18) / WAD;
        oracle_ = priceScale * bound(seed >> 8, 0.999e18, 1.001e18) / WAD;
    }

    function _guard(uint256 seed, uint256 priceScale) internal returns (uint16 tolBps_, uint256 anchor_) {
        tolBps_ = (seed >> 4) % 16 == 0
            ? type(uint16).max
            : uint16((seed >> 6) % 2 == 0 ? bound(seed >> 8, 0, 400) : bound(seed >> 8, 400, 6000));
        probe.setGuard(tolBps_, 1, 1);
        anchor_ = priceScale;
        (bool ok, uint256 preSpot) = probe.spot();
        if (ok) anchor_ = preSpot;
        uint256 mode = (seed >> 24) % 3;
        if (mode != 0) {
            try probe.tweak() returns (bool priceable) {
                (bool okPost, uint256 postSpot) = probe.spot();
                if (priceable && okPost) {
                    anchor_ = mode == 1 ? postSpot : _anchorRefusingTheStep(preSpot, postSpot, tolBps_);
                }
            } catch { }
        }
        if (mode != 2) anchor_ = anchor_ * bound(seed >> 32, 0.97e18, 1.03e18) / WAD;
        if (anchor_ == 0) anchor_ = 1;
    }

    function _anchorRefusingTheStep(uint256 preSpot, uint256 postSpot, uint16 tolBps)
        internal
        pure
        returns (uint256 anchor_)
    {
        if (tolBps == type(uint16).max) return postSpot;
        uint256 mid = (preSpot + postSpot) / 2;
        anchor_ = postSpot > preSpot ? mid * BPS / (BPS + tolBps) : mid * (BPS + tolBps) / BPS;
    }

    function _assertSameLogs(Vm.Log[] memory a, Vm.Log[] memory b) internal pure {
        assertEq(a.length, b.length);
        for (uint256 i; i < a.length; ++i) {
            assertEq(a[i].topics, b[i].topics);
            assertEq(a[i].data, b[i].data);
        }
    }

    function _assertSameWrites() internal {
        (, bytes32[] memory writesGuarded) = vm.accesses(address(harness));
        (, bytes32[] memory writesBaseline) = vm.accesses(address(baseline));
        for (uint256 i; i < writesGuarded.length; ++i) {
            bytes32 slot = writesGuarded[i];
            assertEq(vm.load(address(harness), slot), vm.load(address(baseline), slot));
        }
        for (uint256 i; i < writesBaseline.length; ++i) {
            bytes32 slot = writesBaseline[i];
            assertEq(vm.load(address(harness), slot), vm.load(address(baseline), slot));
        }
    }
}
