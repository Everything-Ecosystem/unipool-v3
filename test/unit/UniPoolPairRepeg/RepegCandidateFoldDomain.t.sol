// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_D } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairRamp as Ramp } from "../../../src/libraries/UniPoolPairRamp.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairOrders.t.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { RepegForceAndDonateHarness } from "./PreviewRepeg.t.sol";

contract RepegSurfaceHarness is RepegForceAndDonateHarness {
    struct Surface {
        uint256 priceScale;
        uint256 invariantD;
        uint64 invariantDAnn;
        uint64 invariantDGamma;
        uint256 priceOracle;
        uint256 lastPrices;
        uint256 priceTimestamp;
        uint256 lastStepTimestamp;
        uint256 virtualPrice;
        uint256 xcpProfit;
        uint256 rampDebt;
    }

    function setReserves(uint128 reserve0, uint128 reserve1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.token0.pricingReserve, s.token1.pricingReserve) = (reserve0, reserve1);
    }

    function setOracle(uint256 priceOracle, uint256 lastPrices, uint256 priceTimestamp) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.priceOracle, s.lastPrices, s.priceTimestamp) = (priceOracle, lastPrices, uint40(priceTimestamp));
    }

    function setProfit(uint256 virtualPrice, uint256 xcpProfit) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.virtualPrice, s.xcpProfit) = (virtualPrice, xcpProfit);
    }

    function setLpSupply(uint256 lpSupply) external {
        Utils._getMainStorage().lpSupply = lpSupply;
    }

    function setRepegParams(uint64 allowedExtraProfit, uint64 adjustmentStep, uint48 maTime) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.allowedExtraProfit, s.adjustmentStep, s.maTime) = (allowedExtraProfit, adjustmentStep, maTime);
    }

    function setAllowedExtraProfit(uint64 allowedExtraProfit) external {
        Utils._getMainStorage().allowedExtraProfit = allowedExtraProfit;
    }

    function setMaTime(uint48 maTime) external {
        Utils._getMainStorage().maTime = maTime;
    }

    function setLastStepTimestamp(uint256 lastStepTimestamp) external {
        Utils._getMainStorage().lastStepTimestamp = uint40(lastStepTimestamp);
    }

    function setRamp(uint64 initialAnn, uint64 futureAnn, uint256 initialTime, uint256 futureTime) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.initialAnn, s.futureAnn) = (initialAnn, futureAnn);
        (s.initialAGammaTime, s.futureAGammaTime) = (uint64(initialTime), uint64(futureTime));
    }

    function setRampDebt(uint256 futureAGammaTime) external {
        Utils._getMainStorage().futureAGammaTime = uint64(futureAGammaTime);
    }

    function setCheckpoint(uint256 d, uint64 ann, uint64 gamma) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.invariantD, s.invariantDAnn, s.invariantDGamma) = (d, ann, gamma);
    }

    function refresh() external returns (bool ok_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        ok_ = Repeg.refreshCheckpoint(s, s.lpSupply);
    }

    function rampAGamma(uint64 futureAnn, uint64 futureGamma, uint64 futureTime) external {
        Ramp.rampAGamma(futureAnn, futureGamma, futureTime);
    }

    function stopRampAGamma() external {
        Ramp.stopRampAGamma();
    }

    function surface() external view returns (Surface memory surface_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        surface_ = Surface({
            priceScale: s.priceScale,
            invariantD: s.invariantD,
            invariantDAnn: s.invariantDAnn,
            invariantDGamma: s.invariantDGamma,
            priceOracle: s.priceOracle,
            lastPrices: s.lastPrices,
            priceTimestamp: s.priceTimestamp,
            lastStepTimestamp: s.lastStepTimestamp,
            virtualPrice: s.virtualPrice,
            xcpProfit: s.xcpProfit,
            rampDebt: s.futureAGammaTime
        });
    }

    function status() external view returns (uint8 status_) {
        status_ = uint8(PriceEma.committedStatus(Utils._getMainStorage()));
    }

    function currentAGammaAndD() external view returns (uint256 ann_, uint256 gamma_, uint256 d_) {
        (ann_, gamma_, d_) = Ramp.currentAGammaAndD(Utils._getMainStorage());
    }

    function lpSupplyView() external view returns (uint256 lpSupply_) {
        lpSupply_ = Utils._getMainStorage().lpSupply;
    }

    function coldXcp() external view returns (uint256 xcp_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 x0 = uint256(s.token0.pricingReserve) * s.precision0;
        uint256 x1 = uint256(s.token1.pricingReserve) * s.precision1 * s.priceScale / WAD;
        (uint256 ann, uint256 gamma) = Ramp._currentAGamma(s);
        (uint256 d, bool ok) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
        require(ok);
        xcp_ = CryptoSwapMath._getXcp(d, s.priceScale);
    }
}

abstract contract RepegSurfaceTest is Test {
    uint256 internal constant NOW = 1_700_000_000;
    uint256 internal constant NO_DONATION = type(uint128).max;

    struct Preview {
        bool available;
        uint256 priceScaleCandidate;
        uint256 virtualPriceCandidate;
        bool gatePassed;
        uint256 valueLost;
        uint256 donation0;
        uint256 donation1;
    }

    function setUp() public virtual {
        placePinnedLibraries();
        vm.warp(NOW);
    }

    function _seeded(uint256 priceScale, uint256 oracle, uint256 xcpProfit)
        internal
        returns (RepegSurfaceHarness harness_)
    {
        harness_ = new RepegSurfaceHarness();
        harness_.seed(priceScale, oracle, xcpProfit);
    }

    function _bookAtRest(RepegSurfaceHarness harness) internal returns (uint256 virtualPrice_, uint256 xcpProfit_) {
        harness.setRampDebt(block.timestamp);
        harness.setLastStepTimestamp(block.timestamp);
        assertTrue(harness.tweak(), "the state prices");
        harness.setLastStepTimestamp(0);
        RepegSurfaceHarness.Surface memory booked = harness.surface();
        assertEq(booked.rampDebt, 0, "the booking pass settled its own debt");
        (virtualPrice_, xcpProfit_) = (booked.virtualPrice, booked.xcpProfit);
    }

    function _candidateScale(uint256 priceScale, uint256 oracle, uint256 adjustmentStep)
        internal
        pure
        returns (uint256 candidate_)
    {
        uint256 norm = oracle * WAD / priceScale;
        norm = norm > WAD ? norm - WAD : WAD - norm;
        uint256 step = adjustmentStep > norm / 5 ? adjustmentStep : norm / 5;
        if (norm <= step) return 0;
        candidate_ = (priceScale * (norm - step) + step * oracle) / norm;
    }

    function _preview(RepegSurfaceHarness harness) internal view returns (Preview memory v_) {
        (
            v_.available,
            v_.priceScaleCandidate,
            v_.virtualPriceCandidate,
            v_.gatePassed,
            v_.valueLost,
            v_.donation0,
            v_.donation1
        ) = harness.previewWrapper();
    }

    function _assertUnavailable(RepegSurfaceHarness harness, string memory where) internal view {
        Preview memory v = _preview(harness);
        assertFalse(v.available, where);
        assertEq(v.priceScaleCandidate, 0, where);
        assertEq(v.virtualPriceCandidate, 0, where);
        assertFalse(v.gatePassed, where);
        assertEq(v.valueLost, 0, where);
        assertEq(v.donation0, NO_DONATION, where);
        assertEq(v.donation1, NO_DONATION, where);
    }

    function _emitted(Vm.Log[] memory logs, bytes32 selector) internal pure returns (bool found_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == selector) return true;
        }
    }

    function _donate(RepegSurfaceHarness harness, uint256 amount0, uint256 amount1)
        internal
        returns (bool committed_, bytes4 error_)
    {
        uint256 snapshot = vm.snapshotState();
        MockERC20 token0 = harness.token0Mock();
        MockERC20 token1 = harness.token1Mock();
        token0.mint(address(this), amount0);
        token1.mint(address(this), amount1);
        token0.approve(address(harness), amount0);
        token1.approve(address(harness), amount1);
        try harness.donateWrapper(uint128(amount0), uint128(amount1)) returns (bool committed) {
            committed_ = committed;
        } catch (bytes memory err) {
            error_ = bytes4(err);
        }
        vm.revertToState(snapshot);
    }

    function _assertSameCheckpoint(RepegSurfaceHarness harness, RepegSurfaceHarness sibling, string memory where)
        internal
        view
    {
        RepegSurfaceHarness.Surface memory a = harness.surface();
        RepegSurfaceHarness.Surface memory b = sibling.surface();
        assertEq(a.priceScale, b.priceScale, string.concat(where, ": price scale"));
        assertEq(a.invariantD, b.invariantD, string.concat(where, ": invariant"));
        assertEq(a.virtualPrice, b.virtualPrice, string.concat(where, ": virtual price"));
        assertEq(a.xcpProfit, b.xcpProfit, string.concat(where, ": xcpProfit"));
        assertEq(a.lastStepTimestamp, b.lastStepTimestamp, string.concat(where, ": step date"));
    }
}

contract RepegCandidateFoldDomainTest is RepegSurfaceTest {
    uint256 internal constant SCALE = 1e18;
    uint256 internal constant ORACLE = 2e18;
    uint256 internal constant CANDIDATE = 1.2e18;
    uint256 internal constant RESERVE = 1e18;

    function _largestCollateral1TheFoldAdmitsAt(uint256 priceScale) internal pure returns (uint128 collateral_) {
        collateral_ = uint128((MAX_D - RESERVE) * WAD / priceScale - RESERVE);
    }

    function _upwardStep(uint256 xcpProfit, uint128 collateral1) internal returns (RepegSurfaceHarness harness_) {
        harness_ = _seeded(SCALE, ORACLE, xcpProfit);
        harness_.setCollateral(0, collateral1);
    }

    function _noStep() internal returns (RepegSurfaceHarness harness_) {
        harness_ = _seeded(SCALE, SCALE, WAD);
    }

    function test_tweakPrice_skipsAnUpwardStepWhoseScaleLeavesTheCollateralFoldDomain() public {
        uint128 edge = _largestCollateral1TheFoldAdmitsAt(CANDIDATE);
        assertLt(edge + 1, _largestCollateral1TheFoldAdmitsAt(SCALE), "the committed scale folds this collateral");
        RepegSurfaceHarness harness = _upwardStep(WAD, edge + 1);
        RepegSurfaceHarness sibling = _noStep();

        vm.recordLogs();
        assertTrue(harness.tweak(), "the skipped step leaves the state priceable");
        assertFalse(_emitted(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), "a step was announced");
        assertTrue(sibling.tweak());

        assertEq(harness.priceScaleView(), SCALE, "the price scale moved");
        assertGt(harness.virtualPriceView(), WAD, "the pre-repeg virtual price was not booked");
        _assertSameCheckpoint(harness, sibling, "the checkpoint of a call with no step");
    }

    function test_tweakPrice_commitsTheSameStepWithOneUnitLessCollateral() public {
        RepegSurfaceHarness harness = _upwardStep(WAD, _largestCollateral1TheFoldAdmitsAt(CANDIDATE));

        vm.recordLogs();
        assertTrue(harness.tweak());

        assertTrue(_emitted(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), "no step was announced");
        assertEq(harness.priceScaleView(), CANDIDATE, "the step the fold admits");
        assertEq(harness.surface().lastStepTimestamp, NOW, "the step is dated");
    }

    function test_forceRepeg_skipsTheStepTheFoldRefusesAndBooksTheCheckpoint() public {
        uint128 edge = _largestCollateral1TheFoldAdmitsAt(CANDIDATE);
        RepegSurfaceHarness harness = _upwardStep(100 * WAD, edge + 1);
        RepegSurfaceHarness sibling = _seeded(SCALE, SCALE, 100 * WAD);

        vm.recordLogs();
        assertFalse(harness.forceRepegWrapper(), "the forced call committed a step the fold refuses");
        assertFalse(_emitted(vm.getRecordedLogs(), IUniPoolPairCore.RepegForced.selector), "a step was announced");
        assertFalse(sibling.forceRepegWrapper());

        _assertSameCheckpoint(harness, sibling, "the checkpoint of a forced call with no step");
    }

    function test_forceRepeg_commitsTheSameStepWithOneUnitLessCollateral() public {
        RepegSurfaceHarness harness = _upwardStep(100 * WAD, _largestCollateral1TheFoldAdmitsAt(CANDIDATE));

        assertTrue(harness.forceRepegWrapper());

        assertEq(harness.priceScaleView(), CANDIDATE);
    }

    function test_previewRepeg_reportsNoStepWhereTheCandidateScaleLeavesTheFoldDomain() public {
        uint128 edge = _largestCollateral1TheFoldAdmitsAt(CANDIDATE);

        _assertUnavailable(_upwardStep(WAD, edge + 1), "one unit past the fold bound");

        Preview memory v = _preview(_upwardStep(WAD, edge));
        assertTrue(v.available, "the fold admits the step at its bound");
        assertEq(v.priceScaleCandidate, CANDIDATE);
    }

    function test_previewRepeg_reportsNoDonationWhoseCandidateLeavesTheFoldDomain_andTheDoorRefusesIt() public {
        Preview memory free = _preview(_upwardStep(4 * WAD, 0));
        assertTrue(free.available && !free.gatePassed, "the step needs a donation");
        assertLt(free.donation0, NO_DONATION, "a token0 donation funds the step without the collateral");
        assertLt(free.donation1, NO_DONATION, "a token1 donation funds the step without the collateral");
        (bool funded0,) = _donate(_upwardStep(4 * WAD, 0), free.donation0, 0);
        (bool funded1,) = _donate(_upwardStep(4 * WAD, 0), 0, free.donation1);
        assertTrue(funded0 && funded1, "both donations commit the step without the collateral");

        RepegSurfaceHarness harness = _upwardStep(4 * WAD, _largestCollateral1TheFoldAdmitsAt(CANDIDATE));
        Preview memory v = _preview(harness);
        assertTrue(v.available, "the undonated reserves sit at the fold bound");
        assertEq(v.priceScaleCandidate, CANDIDATE);
        assertFalse(v.gatePassed);
        assertEq(v.donation0, NO_DONATION, "a token0 donation that funds the gate leaves the fold domain");
        assertEq(v.donation1, NO_DONATION, "a token1 donation that funds the gate leaves the fold domain");

        (bool committed0, bytes4 error0) = _donate(harness, free.donation0, 0);
        (bool committed1, bytes4 error1) = _donate(harness, 0, free.donation1);
        assertFalse(committed0 || committed1, "the door committed a step the fold refuses");
        assertEq(error0, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        assertEq(error1, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
    }
}
