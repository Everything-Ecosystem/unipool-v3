// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_D } from "../../../src/libraries/CryptoSwapConstants.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepeg as Repeg } from "../../../src/libraries/UniPoolPairRepeg.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { FeeOnTransferToken } from "../../integration/UniPoolPairFlash.t.sol";
import { MockERC20 } from "../../integration/UniPoolPairOrders.t.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

contract RepegForceAndDonateHarness {
    uint64 internal constant ANN = 4_000_000;
    uint64 internal constant GAMMA = 1e16;

    MockERC20 public token0Mock;
    MockERC20 public token1Mock;

    function seed(uint256 priceScale, uint256 oracle, uint256 xcpProfit) public {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        token0Mock = new MockERC20("T0", "T0");
        token1Mock = new MockERC20("T1", "T1");
        s.token0.tokenAddress = token0Mock;
        s.token1.tokenAddress = token1Mock;
        s.token0.pricingReserve = uint128(1e18);
        s.token1.pricingReserve = uint128(1e18 * WAD / priceScale);
        s.token0.supplyIndex = RAY;
        s.token1.supplyIndex = RAY;
        s.token0.lowestTick = type(int24).max;
        s.token1.lowestTick = type(int24).max;
        s.precision0 = 1;
        s.precision1 = 1;
        s.priceScale = priceScale;
        s.initialAnn = ANN;
        s.futureAnn = ANN;
        s.initialGamma = GAMMA;
        s.futureGamma = GAMMA;
        s.initialAGammaTime = uint64(block.timestamp);
        s.futureAGammaTime = 0;
        s.priceOracle = oracle;
        s.lastPrices = oracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.maTime = 866;
        s.allowedExtraProfit = 2e12;
        s.adjustmentStep = 2e15;
        s.swapPriceToleranceBps = type(uint16).max;
        uint256 xcp = 2e18 * WAD / 2 / FixedPointMathLib.sqrt(WAD * priceScale);
        s.lpSupply = xcp * WAD / (WAD + 1e13);
        s.virtualPrice = WAD;
        s.xcpProfit = xcpProfit;
    }

    function setCollateral(uint128 collateral0, uint128 collateral1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.token0.collateralBalance, s.token1.collateralBalance) = (collateral0, collateral1);
    }

    function setParked(bool parked0, bool parked1) external {
        Utils._setParked(parked0, parked1);
    }

    function setToken0(IERC20 token) external {
        Utils._getMainStorage().token0.tokenAddress = token;
    }

    function tweak() external returns (bool priceable_) {
        priceable_ = Repeg.tweakPrice(Utils._getMainStorage());
    }

    function forceRepegWrapper() external returns (bool committed_) {
        committed_ = Repeg.forceRepeg();
    }

    function donateWrapper(uint128 amount0, uint128 amount1) external returns (bool committed_) {
        committed_ = Repeg.donate(amount0, amount1);
    }

    function previewWrapper()
        external
        view
        returns (
            bool repegAvailable_,
            uint256 priceScaleCandidate_,
            uint256 virtualPriceCandidate_,
            bool profitGatePassed_,
            uint256 valueLostIfForced_,
            uint256 donationRequired0_,
            uint256 donationRequired1_
        )
    {
        return Repeg.previewRepeg();
    }

    function priceScaleView() external view returns (uint256 priceScale_) {
        priceScale_ = Utils._getMainStorage().priceScale;
    }

    function virtualPriceView() external view returns (uint256 virtualPrice_) {
        virtualPrice_ = Utils._getMainStorage().virtualPrice;
    }

    function xcpProfitView() external view returns (uint256 xcpProfit_) {
        xcpProfit_ = Utils._getMainStorage().xcpProfit;
    }

    function reservesView() external view returns (uint128 reserve0_, uint128 reserve1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        reserve0_ = s.token0.pricingReserve;
        reserve1_ = s.token1.pricingReserve;
    }
}

contract PreviewRepegTest is Test {
    RepegForceAndDonateHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_700_000_000);
        harness = new RepegForceAndDonateHarness();
    }

    function _fund(MockERC20 token, uint256 amount) internal {
        token.mint(address(this), amount);
        token.approve(address(harness), amount);
    }

    function _findLog(bytes32 selector) internal returns (bool found_, Vm.Log memory log_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == selector) return (true, logs[i]);
        }
    }

    function _assertUnavailable() internal view {
        (
            bool available,
            uint256 candidate,
            uint256 vpCandidate,
            bool gatePassed,
            uint256 valueLost,
            uint256 d0,
            uint256 d1
        ) = harness.previewWrapper();
        assertFalse(available, "available");
        assertEq(candidate, 0, "priceScaleCandidate");
        assertEq(vpCandidate, 0, "virtualPriceCandidate");
        assertFalse(gatePassed, "profitGatePassed");
        assertEq(valueLost, 0, "valueLostIfForced");
        assertEq(d0, type(uint128).max, "donationRequired0");
        assertEq(d1, type(uint128).max, "donationRequired1");
    }

    function _assertAvailable() internal view {
        (bool available,,,,,,) = harness.previewWrapper();
        assertTrue(available, "a step exists while no side is parked");
    }

    function test_previewRepeg_reportsUnavailableWithSentinelDonationsWhenAlreadyCentered() public {
        harness.seed(2e18, 2e18, 100 * WAD);

        _assertUnavailable();
    }

    function test_previewRepeg_reportsGatePassedAndNoDonationWhenProfitCovers() public {
        harness.seed(2e18, 0, WAD);

        (bool available,, uint256 vpCandidate, bool gatePassed,, uint256 d0, uint256 d1) = harness.previewWrapper();

        assertTrue(available);
        assertGt(vpCandidate, 0);
        assertTrue(gatePassed);
        assertEq(d0, 0);
        assertEq(d1, 0);
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_previewRepeg_reportsUnavailableWithSentinelDonationsWhenToken0IsParked() public {
        harness.seed(2e18, 0, 4 * WAD);
        _assertAvailable();

        harness.setParked(true, false);

        _assertUnavailable();
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_previewRepeg_reportsUnavailableWithSentinelDonationsWhenToken1IsParked() public {
        harness.seed(2e18, 0, 4 * WAD);
        _assertAvailable();

        harness.setParked(false, true);

        _assertUnavailable();
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_previewRepeg_reportsNoStepWhileParkedAndForceRepegCommitsNone() public {
        harness.seed(2e18, 0, 100 * WAD);
        _assertAvailable();
        harness.setParked(true, false);
        uint256 priceScaleBefore = harness.priceScaleView();

        _assertUnavailable();
        assertFalse(harness.forceRepegWrapper());
        assertEq(harness.priceScaleView(), priceScaleBefore);
    }

    function test_previewRepeg_donationRequiredActuallyFundsTheGate() public {
        harness.seed(2e18, 0, 4 * WAD);

        (,,, bool gatePassed,, uint256 donationRequired0,) = harness.previewWrapper();
        assertFalse(gatePassed, "seed must be gate-failing for this test to be meaningful");
        assertLt(donationRequired0, type(uint128).max, "must be fundable within the search bound");

        _fund(harness.token0Mock(), donationRequired0);
        assertTrue(harness.donateWrapper(uint128(donationRequired0), 0));
    }

    function test_previewRepeg_oneWeiLessThanRequiredFailsToFund() public {
        harness.seed(2e18, 0, 4 * WAD);

        (,,,,, uint256 donationRequired0,) = harness.previewWrapper();
        assertGt(donationRequired0, 0, "seed must require a nonzero donation");

        _fund(harness.token0Mock(), donationRequired0 - 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        harness.donateWrapper(uint128(donationRequired0 - 1), 0);
    }

    function test_previewRepeg_reportsNoDonationTheCommittedScaleFoldRefuses() public {
        harness.seed(2e18, 0, 4 * WAD);
        (,,,,,, uint256 amount1) = harness.previewWrapper();
        assertLt(amount1, type(uint128).max, "a token1 donation funds the repeg");
        (, uint128 reserve1) = harness.reservesView();
        uint256 committedBound1 = (MAX_D - 1e18) * WAD / 2e18;
        harness.setCollateral(0, uint128(committedBound1 - reserve1 - amount1 / 2));

        (,,,,,, uint256 folded1) = harness.previewWrapper();
        assertEq(folded1, type(uint128).max, "no single-sided token1 amount clears the committed-scale fold");
        MockERC20 token1 = harness.token1Mock();
        token1.mint(address(this), amount1);
        token1.approve(address(harness), amount1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        harness.donateWrapper(0, uint128(amount1));
    }

    function test_previewRepeg_valueLostIfForcedMatchesForceRepegsEmittedValue() public {
        harness.seed(2e18, 0, 100 * WAD);

        (,,,, uint256 valueLostPreviewed,,) = harness.previewWrapper();

        vm.recordLogs();
        harness.forceRepegWrapper();
        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.RepegForced.selector);
        assertTrue(found);
        (,,,,,, uint256 valueLostEmitted) =
            abi.decode(log.data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));

        assertEq(valueLostPreviewed, valueLostEmitted);
    }

    function test_donate_revertsOnZeroZero() public {
        harness.seed(2e18, 0, 100 * WAD);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        harness.donateWrapper(0, 0);
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_donate_revertsWhileParked() public {
        harness.seed(2e18, 0, 100 * WAD);
        harness.setParked(true, false);
        _fund(harness.token0Mock(), 1e18);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        harness.donateWrapper(1e18, 0);
    }

    function test_donate_revertsWithoutMovingBalancesWhenInsufficient() public {
        harness.seed(2e18, 0, 1_000_000 * WAD);
        MockERC20 token0 = harness.token0Mock();
        _fund(token0, 1e15);
        uint256 balanceBefore = token0.balanceOf(address(this));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        harness.donateWrapper(1e15, 0);

        assertEq(token0.balanceOf(address(this)), balanceBefore, "a reverted donate must not move funds");
    }

    function test_donate_commitsAndCreditsTheReserveWhenSufficient() public {
        harness.seed(2e18, 0, 4 * WAD);
        MockERC20 token0 = harness.token0Mock();
        uint256 donation = 1000e18;
        _fund(token0, donation);
        (uint128 reserve0Before,) = harness.reservesView();
        uint256 priceScaleBefore = harness.priceScaleView();

        assertTrue(harness.donateWrapper(uint128(donation), 0));

        (uint128 reserve0After,) = harness.reservesView();
        assertEq(reserve0After, reserve0Before + donation);
        assertEq(token0.balanceOf(address(harness)), donation);
        assertLt(harness.priceScaleView(), priceScaleBefore);
    }

    function test_donate_emitsRepegDonatedWithTheDonorAndAmounts() public {
        harness.seed(2e18, 0, 4 * WAD);
        MockERC20 token0 = harness.token0Mock();
        uint256 donation = 1000e18;
        _fund(token0, donation);

        vm.recordLogs();
        harness.donateWrapper(uint128(donation), 0);
        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.RepegDonated.selector);
        assertTrue(found, "RepegDonated not emitted");

        address donor = address(uint160(uint256(log.topics[1])));
        (uint128 amount0, uint128 amount1,,) = abi.decode(log.data, (uint128, uint128, uint256, uint256));
        assertEq(donor, address(this));
        assertEq(amount0, donation);
        assertEq(amount1, 0);
    }

    function test_donate_worksWithToken1Only() public {
        harness.seed(2e18, 0, 4 * WAD);
        MockERC20 token1 = harness.token1Mock();
        uint256 donation = 1000e18;
        _fund(token1, donation);
        (, uint128 reserve1Before) = harness.reservesView();

        assertTrue(harness.donateWrapper(0, uint128(donation)));

        (, uint128 reserve1After) = harness.reservesView();
        assertEq(reserve1After, reserve1Before + donation);
    }

    function test_donate_revertsOnAFeeOnTransferTokenInsteadOfCreditingAShortReserve() public {
        harness.seed(2e18, 0, 4 * WAD);
        FeeOnTransferToken fot = new FeeOnTransferToken();
        fot.setParams(100, type(uint256).max);
        harness.setToken0(fot);
        fot.mint(address(this), 1000e18);
        fot.approve(address(harness), 1000e18);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        harness.donateWrapper(1000e18, 0);
    }

    function test_starvedSeed_normalTweakPriceCannotFundTheGate() public {
        harness.seed(2e18, 0, 100 * WAD);
        uint256 priceScaleBefore = harness.priceScaleView();

        assertTrue(harness.tweak());
        assertEq(harness.priceScaleView(), priceScaleBefore, "seed must be gate-failing");
    }

    function test_forceRepeg_commitsAStepTheProfitGateWouldHaveDeclined() public {
        harness.seed(2e18, 0, 100 * WAD);
        uint256 priceScaleBefore = harness.priceScaleView();

        assertTrue(harness.forceRepegWrapper());

        assertLt(harness.priceScaleView(), priceScaleBefore);
    }

    function test_forceRepeg_emitsRepegForcedWithTheXcpProfitItRead() public {
        harness.seed(2e18, 0, 100 * WAD);

        vm.recordLogs();
        harness.forceRepegWrapper();
        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.RepegForced.selector);
        assertTrue(found, "RepegForced not emitted");

        (,,,,, uint256 xcpProfit, uint256 valueLost) =
            abi.decode(log.data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
        assertEq(xcpProfit, harness.xcpProfitView());
        assertEq(valueLost, 0, "this candidate raises virtual price, so nothing is lost");
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_forceRepeg_freezesWhileToken0IsParked() public {
        harness.seed(2e18, 0, 100 * WAD);
        harness.setParked(true, false);
        uint256 priceScaleBefore = harness.priceScaleView();

        assertFalse(harness.forceRepegWrapper());
        assertEq(harness.priceScaleView(), priceScaleBefore);
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_forceRepeg_freezesWhileToken1IsParked() public {
        harness.seed(2e18, 0, 100 * WAD);
        harness.setParked(false, true);
        uint256 priceScaleBefore = harness.priceScaleView();

        assertFalse(harness.forceRepegWrapper());
        assertEq(harness.priceScaleView(), priceScaleBefore);
    }

    /// @dev One transaction: the later calls read what the first left in transient storage.
    /// forge-config: default.isolate = false
    function test_forceRepeg_booksTheCheckpointWhileParkedAsTweakPriceDoes() public {
        harness.seed(2e18, 0, 100 * WAD);
        harness.setParked(true, false);
        RepegForceAndDonateHarness sibling = new RepegForceAndDonateHarness();
        sibling.seed(2e18, 0, 100 * WAD);
        sibling.setParked(true, false);

        assertFalse(harness.forceRepegWrapper());
        assertTrue(sibling.tweak());
        assertNotEq(sibling.virtualPriceView(), WAD);
        assertEq(harness.virtualPriceView(), sibling.virtualPriceView());
        assertEq(harness.xcpProfitView(), sibling.xcpProfitView());
        assertEq(harness.priceScaleView(), sibling.priceScaleView());
    }

    function test_forceRepeg_returnsFalseWhenAlreadyCentered() public {
        harness.seed(2e18, 2e18, 100 * WAD);

        assertFalse(harness.forceRepegWrapper());
    }

    function test_forceRepeg_agreesWithTweakPriceWhenTheGateWouldPass() public {
        harness.seed(2e18, 0, WAD);
        RepegForceAndDonateHarness sibling = new RepegForceAndDonateHarness();
        sibling.seed(2e18, 0, WAD);

        assertTrue(harness.tweak());
        assertTrue(sibling.forceRepegWrapper());
        assertEq(harness.priceScaleView(), sibling.priceScaleView());
        assertEq(harness.virtualPriceView(), sibling.virtualPriceView());
    }
}
