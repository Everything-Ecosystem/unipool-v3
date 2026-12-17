// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { RepegDoorsHarness, deployRepegDoorsHarness } from "../harness/RepegDoorsHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairRepegDoorsTest is Test, BackingSurplusOracle {
    uint256 internal constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal donor = address(0xD0D0);
    address internal stranger = address(0x5712);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    RepegDoorsHarness internal pair;

    function setUp() public {
        vm.warp(1_700_000_000);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        RepegDoorsHarness impl = deployRepegDoorsHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = RepegDoorsHarness(address(p));
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness) {
        return UniPoolPairFillHarness(address(pair));
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20) {
        return isT0 ? token0 : token1;
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _v() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    function _donationRequired0() internal view returns (uint256 amount_) {
        (,,,,, amount_,) = _v().previewRepeg();
    }

    function _donate(uint256 amount0) internal returns (bool committed_) {
        token0.mint(donor, amount0);
        vm.startPrank(donor);
        token0.approve(address(pair), amount0);
        committed_ = _v().repegDonate(uint128(amount0), 0);
        vm.stopPrank();
    }

    function _hasLog(bytes32 selector) internal returns (bool found_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) return true;
        }
    }

    function _syncGroups() internal returns (uint256 groups_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic == IUniPoolPairCore.ReserveSync.selector) {
                (uint128 reserve0, uint128 reserve1, uint256 invariantD) =
                    abi.decode(logs[i].data, (uint128, uint128, uint256));
                (uint256 stored0, uint256 stored1) = _v().getReserves();
                (,,, uint256 storedD,,) = _v().getCurveParams();
                assertEq(reserve0, stored0);
                assertEq(reserve1, stored1);
                assertEq(invariantD, storedD);
                groups_ |= State.SYNC_RESERVE;
            } else if (topic == IUniPoolPairCore.OracleSync.selector) {
                (uint256 priceScale,,, uint256 virtualPrice,) =
                    abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
                assertEq(priceScale, pair.priceScaleView());
                assertEq(virtualPrice, pair.virtualPriceView());
                groups_ |= State.SYNC_ORACLE;
            } else if (topic == IUniPoolPairCore.SharesSync.selector) {
                bool isToken0 = uint256(logs[i].topics[1]) == 1;
                (uint128 reserveShares,,) = abi.decode(logs[i].data, (uint128, uint256, uint128));
                assertEq(reserveShares, (isToken0 ? pair.ledger0() : pair.ledger1()).reserveShares);
                groups_ |= isToken0 ? State.SYNC_SHARES0 : State.SYNC_SHARES1;
            }
        }
    }

    function _swap(bool isToken0In, uint128 amountIn, address who) internal returns (uint256 out_) {
        MockERC20 tokenIn = isToken0In ? token0 : token1;
        MockERC20 tokenOut = isToken0In ? token1 : token0;
        tokenIn.mint(who, amountIn);
        uint256 before = tokenOut.balanceOf(who);
        vm.startPrank(who);
        tokenIn.approve(address(pair), amountIn);
        _v().swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: !isToken0In, to: who, callBackData: "" }));
        vm.stopPrank();
        out_ = tokenOut.balanceOf(who) - before;
    }

    function _driftPastTheFeeFundedRepeg() internal returns (uint256 oracle_) {
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setFees(2000, 500, 0, 0, 0, 0, 0, _pairs());
        _swap(true, 300_000e18, address(this));
        for (uint256 i; i < 10; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            _swap(true, 1e18, address(this));
        }
        (oracle_,,) = pair.repegOracle();
    }

    function _bestToken1InArbAt(uint256 oracle) internal returns (int256 best_) {
        uint128[12] memory amounts = [
            uint128(1e18),
            3e18,
            10e18,
            30e18,
            100e18,
            300e18,
            1000e18,
            3000e18,
            10_000e18,
            30_000e18,
            100_000e18,
            300_000e18
        ];
        best_ = type(int256).min;
        for (uint256 i; i < amounts.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            uint256 out0 = _swap(false, amounts[i], address(0xA7B));
            int256 pnl = int256(out0) - int256(uint256(amounts[i]) * oracle / WAD);
            if (pnl > best_) best_ = pnl;
            vm.revertToState(snapshot);
        }
    }

    function _findValueLost() internal returns (bool found_, uint256 valueLost_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.RepegForced.selector) {
                (,,,,,, valueLost_) =
                    abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
                return (true, valueLost_);
            }
        }
    }

    function _donateOutcome(bool isToken0, uint256 amount) internal returns (bool committed_, bytes4 error_) {
        uint256 snapshot = vm.snapshotState();
        MockERC20 token = isToken0 ? token0 : token1;
        token.mint(donor, amount);
        vm.startPrank(donor);
        token.approve(address(pair), amount);
        try _v().repegDonate(isToken0 ? uint128(amount) : 0, isToken0 ? 0 : uint128(amount)) returns (bool committed) {
            committed_ = committed;
        } catch (bytes memory err) {
            error_ = bytes4(err);
        }
        vm.stopPrank();
        vm.revertToState(snapshot);
    }

    function _assertTheSpreadGuardAloneRefuses(bool isToken0, uint256 amount) internal {
        uint256 snapshot = vm.snapshotState();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        (bool committedWithoutTheGuard,) = _donateOutcome(isToken0, amount);
        vm.revertToState(snapshot);
        assertTrue(committedWithoutTheGuard, "the donation funds the repeg");
        (bool committed, bytes4 error_) = _donateOutcome(isToken0, amount);
        assertFalse(committed);
        assertEq(error_, IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
    }

    function _donateBothOutcome(uint256 amount0, uint256 amount1) internal returns (bool committed_, bytes4 error_) {
        uint256 snapshot = vm.snapshotState();
        token0.mint(donor, amount0);
        token1.mint(donor, amount1);
        vm.startPrank(donor);
        token0.approve(address(pair), amount0);
        token1.approve(address(pair), amount1);
        try _v().repegDonate(uint128(amount0), uint128(amount1)) returns (bool committed) {
            committed_ = committed;
        } catch (bytes memory err) {
            error_ = bytes4(err);
        }
        vm.stopPrank();
        vm.revertToState(snapshot);
    }

    function _assertExactBoundary(bool isToken0, uint256 amount, string memory where) internal {
        assertLt(amount, type(uint128).max, where);
        (bool committed,) = _donateOutcome(isToken0, amount);
        assertTrue(committed, where);
        (bool committedBelow, bytes4 errorBelow) = _donateOutcome(isToken0, amount - 1);
        assertFalse(committedBelow, where);
        assertEq(errorBelow, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, where);
    }

    function _unguardedDonations() internal returns (uint256 amount0_, uint256 amount1_) {
        uint256 snapshot = vm.snapshotState();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        (,,,,, amount0_, amount1_) = _v().previewRepeg();
        vm.revertToState(snapshot);
    }

    function _swapSucceeds(bool isToken0In, uint128 amountIn) internal returns (bool ok_) {
        uint256 snapshot = vm.snapshotState();
        MockERC20 tokenIn = isToken0In ? token0 : token1;
        tokenIn.mint(address(this), amountIn);
        tokenIn.approve(address(pair), amountIn);
        SwapParams memory params = SwapParams({
            amountIn: amountIn, amountOut: 0, isToken0Out: !isToken0In, to: address(this), callBackData: ""
        });
        try _v().swap(params) {
            ok_ = true;
        } catch { }
        vm.revertToState(snapshot);
    }

    function _swapToTheGuardEdge(bool isToken0In) internal {
        uint128 lo;
        uint128 hi = 1_000_000e18;
        while (hi - lo > 1e18) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_swapSucceeds(isToken0In, mid)) lo = mid;
            else hi = mid;
        }
        _swap(isToken0In, lo, address(this));
    }

    function _assertPreviewIsExact(string memory where) internal {
        (,,, bool gatePassed,, uint256 amount0, uint256 amount1) = _v().previewRepeg();
        assertFalse(gatePassed, where);
        _assertExactBoundary(true, amount0, where);
        _assertExactBoundary(false, amount1, where);
    }

    function _assertForcedCommitMatchesThePreview(string memory where) internal {
        (bool available, uint256 priceScaleCandidate, uint256 virtualPriceCandidate,, uint256 valueLostPreviewed,,) =
            _v().previewRepeg();
        assertTrue(available, where);

        vm.recordLogs();
        bool[] memory committed = factory.forceRepeg(_pairs());
        (bool found, uint256 valueLost) = _findValueLost();

        assertTrue(committed[0] && found, where);
        assertEq(pair.priceScaleView(), priceScaleCandidate, where);
        assertEq(pair.virtualPriceView(), virtualPriceCandidate, where);
        assertEq(valueLost, valueLostPreviewed, where);
    }

    function _startRampMidDrift() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (uint64 ann, uint64 gamma,,,,) = _v().getCurveParams();
        factory.rampAGamma(ann * 2, gamma, uint64(vm.getBlockTimestamp() + 10 days), _pairs());
        vm.warp(vm.getBlockTimestamp() + 3 days);
    }

    function test_forceRepeg_revertsWhenNotCalledByTheFactory() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        _v().forceRepeg();
    }

    function test_factoryForceRepeg_revertsWithoutTheConfiguratorRole() public {
        IUniPoolPair[] memory pairs = _pairs();
        bytes32 role = factory.CONFIGURATOR_ROLE();
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, role)
        );
        factory.forceRepeg(pairs);
    }

    function test_factoryForceRepeg_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.forceRepeg(new IUniPoolPair[](0));
    }

    function test_factoryForceRepeg_returnsFalseOnACenteredPair() public {
        bool[] memory committed = factory.forceRepeg(_pairs());

        assertFalse(committed[0]);
    }

    function test_factoryForceRepeg_recentersAStarvedPairTowardTheOracle() public {
        pair.seedStarvedRepeg(8000, 100);
        uint256 priceScaleBefore = pair.priceScaleView();
        (bool available,,, bool gatePassed,,,) = _v().previewRepeg();
        assertTrue(available);
        assertFalse(gatePassed);

        vm.recordLogs();
        bool[] memory committed = factory.forceRepeg(_pairs());

        assertTrue(committed[0]);
        assertLt(pair.priceScaleView(), priceScaleBefore);
        assertTrue(_hasLog(IUniPoolPairCore.RepegForced.selector));
        _check("after forceRepeg");
    }

    function test_repegDonate_fundsTheStarvedRepegAtThePreviewedAmount() public {
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        pair.seedStarvedRepeg(8000, 4);
        uint256 priceScaleBefore = pair.priceScaleView();
        uint256 amount = _donationRequired0();
        assertLt(amount, type(uint128).max);
        uint256 reserveBalanceBefore = token0.balanceOf(address(pair));

        vm.recordLogs();
        assertTrue(_donate(amount));

        assertLt(pair.priceScaleView(), priceScaleBefore);
        assertEq(token0.balanceOf(address(pair)), reserveBalanceBefore + amount);
        assertTrue(_hasLog(IUniPoolPairCore.RepegDonated.selector));
        _check("after repegDonate");
    }

    function test_repegDonate_revertsAToken0DonationThatMovesTheSpotPastTheSwapTolerance() public {
        pair.seedStarvedRepeg(10_050, 1);
        _assertTheSpreadGuardAloneRefuses(true, 2_000_000e18);
    }

    function test_repegDonate_revertsAToken1DonationThatMovesTheSpotPastTheSwapTolerance() public {
        pair.seedStarvedRepeg(9950, 1);
        _assertTheSpreadGuardAloneRefuses(false, 1_000_000e18);
    }

    function test_repegDonate_passesAProportionalTwoSidedDonation() public {
        pair.seedStarvedRepeg(10_050, 1);
        (bool committed, bytes4 error_) = _donateBothOutcome(20_000e18, 10_000e18);
        assertEq(error_, bytes4(0));
        assertTrue(committed, "a donation in the reserve ratio barely moves the spot");
    }

    function test_repegDonate_revertsATwoSidedDonationLopsidedOnEitherToken() public {
        pair.seedStarvedRepeg(10_050, 1);
        uint256 snapshot = vm.snapshotState();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        (bool unguarded0,) = _donateBothOutcome(2_000_000e18, 1e18);
        (bool unguarded1,) = _donateBothOutcome(1e18, 1_000_000e18);
        vm.revertToState(snapshot);
        assertTrue(unguarded0 && unguarded1, "both fund the repeg without the guard");

        (bool committed0, bytes4 error0) = _donateBothOutcome(2_000_000e18, 1e18);
        (bool committed1, bytes4 error1) = _donateBothOutcome(1e18, 1_000_000e18);
        assertFalse(committed0 || committed1);
        assertEq(error0, IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        assertEq(error1, IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
    }

    function test_repegDonate_previewedDonationsOfBothTokensPassTheSpreadGuardAfterADrift() public {
        _driftPastTheFeeFundedRepeg();
        factory.setSwapPriceToleranceBps(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, _pairs());
        (,,,,, uint256 amount0, uint256 amount1) = _v().previewRepeg();
        assertLt(amount0, type(uint128).max);
        assertLt(amount1, type(uint128).max);
        (bool committed0,) = _donateOutcome(true, amount0);
        (bool committed1,) = _donateOutcome(false, amount1);
        assertTrue(committed0);
        assertTrue(committed1);
    }

    function test_previewRepeg_reportsNoSingleSidedDonationTheSpreadGuardRefuses() public {
        pair.seedStarvedRepeg(8000, 4);
        uint256 snapshot = vm.snapshotState();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        uint256 unguarded0 = _donationRequired0();
        vm.revertToState(snapshot);
        assertLt(unguarded0, type(uint128).max, "without the guard a token0 donation funds the repeg");
        (bool committed, bytes4 error_) = _donateOutcome(true, unguarded0);
        assertFalse(committed);
        assertEq(error_, IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);

        assertEq(_donationRequired0(), type(uint128).max, "the guarded preview reports no single-sided amount");
    }

    function test_previewRepeg_reportsNoSingleSidedToken1DonationTheSpreadGuardRefuses() public {
        pair.seedStarvedRepeg(8000, 4);
        uint256 snapshot = vm.snapshotState();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        (,,,,,, uint256 unguarded1) = _v().previewRepeg();
        vm.revertToState(snapshot);
        assertLt(unguarded1, type(uint128).max, "without the guard a token1 donation funds the repeg");
        (bool committed, bytes4 error_) = _donateOutcome(false, unguarded1);
        assertFalse(committed);
        assertEq(error_, IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);

        (,,,,,, uint256 guarded1) = _v().previewRepeg();
        assertEq(guarded1, type(uint128).max, "the guarded preview reports no single-sided token1 amount");
    }

    function test_previewRepeg_capsAFarDownwardStepAtHalfTheTolerance_theToken0DonationShownCommitsExactly() public {
        pair.seedStarvedRepeg(2000, 1);
        uint256 scale = pair.priceScaleView();
        (bool available, uint256 candidate,,,, uint256 amount0,) = _v().previewRepeg();
        assertTrue(available);
        assertApproxEqRel(scale - candidate, scale * DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS / 20_000, 1e9);
        _assertExactBoundary(true, amount0, "a capped downward step");
    }

    function test_previewRepeg_capsAFarUpwardStepAtHalfTheTolerance_theToken1DonationShownCommitsExactly() public {
        pair.seedStarvedRepeg(18_000, 1);
        uint256 scale = pair.priceScaleView();
        (bool available, uint256 candidate,,,,, uint256 amount1) = _v().previewRepeg();
        assertTrue(available);
        assertApproxEqRel(candidate - scale, scale * DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS / 20_000, 1e9);
        _assertExactBoundary(false, amount1, "a capped upward step");
    }

    function test_repegDonate_refusesEveryAmountInTheBlockOfASteppingSwap_theGateMinimumTheBlockAfter() public {
        vm.warp(vm.getBlockTimestamp() + 120);
        _swapToTheGuardEdge(true);
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        _swap(true, 1e18, address(this));
        assertEq(pair.lastStepTimestamp(), vm.getBlockTimestamp(), "the block's first swap took the step");
        _swapToTheGuardEdge(true);

        (bool available,,, bool gatePassed,, uint256 need0, uint256 need1) = _v().previewRepeg();
        assertTrue(available, "a candidate step is left");
        assertFalse(gatePassed, "the block's step is taken");
        assertEq(need0, type(uint128).max, "no token0 donation funds a second step");
        assertEq(need1, type(uint128).max, "no token1 donation funds a second step");
        (bool committed0, bytes4 error0) = _donateOutcome(true, 100_000e18);
        (bool committed1, bytes4 error1) = _donateOutcome(false, 100_000e18);
        assertFalse(committed0 || committed1, "the door refuses both tokens");
        assertEq(error0, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        assertEq(error1, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);

        vm.warp(vm.getBlockTimestamp() + 1);
        (, uint256 unguarded1) = _unguardedDonations();
        (,,,,,, uint256 amount1) = _v().previewRepeg();
        assertEq(amount1, unguarded1, "the band moved with the block: the guard no longer binds the step");
        _assertExactBoundary(false, amount1, "the block after a stepping swap to the guard edge");
    }

    function test_repegDonate_syncsTheCurveAndTheDonatedSideShares() public {
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        pair.seedStarvedRepeg(8000, 4);
        uint256 amount = _donationRequired0();

        vm.recordLogs();
        assertTrue(_donate(amount));

        assertEq(_syncGroups(), State.SYNC_RESERVE | State.SYNC_ORACLE | State.SYNC_SHARES0);
        _check("after a synced donation");
    }

    function test_factoryForceRepeg_syncsTheCurve() public {
        pair.seedStarvedRepeg(8000, 100);

        vm.recordLogs();
        assertTrue(factory.forceRepeg(_pairs())[0]);

        assertEq(_syncGroups(), State.SYNC_RESERVE | State.SYNC_ORACLE);
    }

    function test_repegDonate_revertsOneWeiBelowThePreviewedAmountWithoutTakingFunds() public {
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        pair.seedStarvedRepeg(8000, 4);
        uint256 amount = _donationRequired0() - 1;
        token0.mint(donor, amount);
        vm.startPrank(donor);
        token0.approve(address(pair), amount);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        _v().repegDonate(uint128(amount), 0);
        vm.stopPrank();

        assertEq(token0.balanceOf(donor), amount);
    }

    function test_repegDonate_revertsOnACenteredPair() public {
        token0.mint(donor, 1e18);
        vm.startPrank(donor);
        token0.approve(address(pair), 1e18);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        _v().repegDonate(1e18, 0);
        vm.stopPrank();
    }

    function test_repegDonate_isPausedByTheTradePreset() public {
        pair.seedStarvedRepeg(8000, 4);
        factory.pause(Constants.PAUSE_TRADE_GROUP, _pairs());

        vm.prank(donor);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_REPEG_DONATE)
        );
        _v().repegDonate(1, 0);
    }

    function test_repegDonate_paysTheDonationToTheLpsAndNothingToTheDonor() public {
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        pair.seedStarvedRepeg(8000, 4);
        uint256 amount = _donationRequired0();
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);

        uint256 snapshot = vm.snapshotState();
        vm.prank(lp);
        (uint128 out0Without, uint128 out1Without) = _v().burn(lpBalance, lp);
        vm.revertToState(snapshot);

        _donate(amount);
        vm.prank(lp);
        (uint128 out0With, uint128 out1With) = _v().burn(lpBalance, lp);

        assertGt(out0With, out0Without);
        assertLe(out0With - out0Without, amount);
        assertEq(out1With, out1Without);
        assertEq(token0.balanceOf(donor), 0);
        assertEq(lpOf(address(pair)).balanceOf(donor), 0);
    }

    function test_factoryForceRepeg_burnsTheLpValueThePreviewAnnouncedAfterAnUnfundedDrift() public {
        _driftPastTheFeeFundedRepeg();
        (bool available,,, bool gatePassed, uint256 valueLostPreviewed,,) = _v().previewRepeg();
        assertTrue(available);
        assertFalse(gatePassed);
        assertGt(valueLostPreviewed, 0);

        vm.recordLogs();
        factory.forceRepeg(_pairs());
        (bool found, uint256 valueLost) = _findValueLost();

        assertTrue(found);
        assertEq(valueLost, valueLostPreviewed);
        _check("after an unfunded forceRepeg");
    }

    function test_repegDonate_opensLessArbitrageThanTheDonationCostsAfterAnUnfundedDrift() public {
        uint256 oracle = _driftPastTheFeeFundedRepeg();
        uint256 amount = _donationRequired0();
        assertLt(amount, type(uint128).max);

        assertTrue(_donate(amount));
        vm.warp(vm.getBlockTimestamp() + 200);
        _v().updateState();

        int256 bestArb = _bestToken1InArbAt(oracle);
        assertLt(bestArb, int256(amount / 100));
        _check("after a funded repeg and the band decay");
    }

    /// forge-config: default.fuzz.runs = 32
    function testFuzz_previewRepeg_staysExactForBothTokensAsTheOracleAdvances(uint256 wait) public {
        _driftPastTheFeeFundedRepeg();
        vm.warp(vm.getBlockTimestamp() + bound(wait, 0, 7 days));

        _assertPreviewIsExact("after the wait");
    }

    function test_previewRepeg_staysExactForBothTokensMidRamp() public {
        _driftPastTheFeeFundedRepeg();
        _startRampMidDrift();

        _assertPreviewIsExact("mid ramp");
    }

    function test_previewRepeg_matchesTheForcedCommitAfterTheOracleMoves() public {
        _driftPastTheFeeFundedRepeg();
        vm.warp(vm.getBlockTimestamp() + 1 hours);

        _assertForcedCommitMatchesThePreview("one hour after the drift");
    }

    function test_previewRepeg_matchesTheForcedCommitMidRamp() public {
        _driftPastTheFeeFundedRepeg();
        _startRampMidDrift();

        _assertForcedCommitMatchesThePreview("mid ramp");
    }
}
