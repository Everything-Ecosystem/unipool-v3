// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, InterestParams, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { HeartbeatEdgeHarness, deployHeartbeatEdgeHarness } from "../harness/HeartbeatEdgeHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { Ledger, MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for HeartbeatEdgeHarness;

contract UniPoolPairHeartbeatEdgeValuesTest is Test {
    struct AccrualEvt {
        uint256 interestMultiplier0;
        uint256 interestMultiplier1;
        uint256 supplyIndex0;
        uint256 supplyIndex1;
        uint256 priceBuy;
        uint256 priceSell;
        uint256 bandSpot;
    }

    struct OracleEvt {
        uint256 priceScale;
        uint256 lastPrices;
        uint256 priceOracle;
        uint256 virtualPrice;
        uint256 xcpProfit;
        uint256 bandSpot;
    }

    uint256 internal constant RAY = 1e27;
    uint8 internal constant OUT_OF_RATIO = 1;
    uint8 internal constant OUT_OF_BOUNDS = 2;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    HeartbeatEdgeHarness internal pair;
    IUniPoolPair internal views;
    uint256 internal lpMinted;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        HeartbeatEdgeHarness impl = deployHeartbeatEdgeHarness();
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
        (views, lpMinted) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = HeartbeatEdgeHarness(address(views));
    }

    function test_updateState_resetWritingOffAToken0Residual_publishesFeeSyncAndDebtSync0() public {
        _forceResidual(true, 1000e18, 150e18, 1000e18);
        _forceOtherSidePot(false, 7e18, 3e18);

        vm.recordLogs();
        pair.updateState();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertHeartbeat(
            logs, _three(IUniPoolPairCore.AccrualSync.selector, IUniPoolPairCore.FeeSync.selector, _debt())
        );
        _assertFeeSync(logs, 850e18, 0, 7e18, 3e18);
        _assertDebtSync(logs, true);
        assertEq(_accrual(logs).interestMultiplier0, RAY, "the reset published M0 = RAY");
    }

    function test_updateState_resetWritingOffAToken1Residual_publishesFeeSyncAndDebtSync1() public {
        _forceResidual(false, 1000e18, 150e18, 1000e18);
        _forceOtherSidePot(true, 7e18, 3e18);

        vm.recordLogs();
        pair.updateState();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertHeartbeat(
            logs, _three(IUniPoolPairCore.AccrualSync.selector, IUniPoolPairCore.FeeSync.selector, _debt())
        );
        _assertFeeSync(logs, 7e18, 3e18, 850e18, 0);
        _assertDebtSync(logs, false);
        assertEq(_accrual(logs).interestMultiplier1, RAY, "the reset published M1 = RAY");
    }

    function test_updateState_resetWritingOffATrackedCutAlone_publishesFeeSyncAndDebtSync() public {
        _forceResidual(true, 1000e18, 150e18, 0);

        vm.recordLogs();
        pair.updateState();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertHeartbeat(
            logs, _three(IUniPoolPairCore.AccrualSync.selector, IUniPoolPairCore.FeeSync.selector, _debt())
        );
        _assertFeeSync(logs, 850e18, 0, 0, 0);
        _assertDebtSync(logs, true);
    }

    function test_updateState_resetWritingOffAScaledResidualAlone_publishesFeeSyncAndDebtSync() public {
        _forceResidual(true, 1000e18, 0, 1000e18);

        vm.recordLogs();
        pair.updateState();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertHeartbeat(
            logs, _three(IUniPoolPairCore.AccrualSync.selector, IUniPoolPairCore.FeeSync.selector, _debt())
        );
        _assertFeeSync(logs, 1000e18, 0, 0, 0);
        _assertDebtSync(logs, true);
    }

    function test_updateState_resetWithNothingToWriteOff_publishesAccrualSyncAlone() public {
        _forceResidual(true, 1000e18, 0, 0);

        vm.recordLogs();
        pair.updateState();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32[] memory only = new bytes32[](1);
        only[0] = IUniPoolPairCore.AccrualSync.selector;
        _assertHeartbeat(logs, only);
        assertEq(_accrual(logs).interestMultiplier0, RAY, "the reset published M0 = RAY");
        (uint256 pot0,) = views.getAccumulatedProtocolFees();
        assertEq(pot0, 1000e18, "nothing written off the pot");
    }

    function test_updateState_elapsedOnADrainedCurve_publishesAccrualSyncWithZeroBandSpot() public {
        _assertPricedElapsedAccrualPublishesASpot();
        pair.drainPricingReserve(true);
        assertEq(views.getCurveStatus(), OUT_OF_RATIO, "arrangement: the drained curve is not out of ratio");
        _assertElapsedAccrualPublishesZeroBandSpotAndHoldsTheBand();
    }

    function test_updateState_elapsedOnADustCurve_publishesAccrualSyncWithZeroBandSpot() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.prank(lp);
        pair.burn(lpMinted, lp);
        assertEq(views.getCurveStatus(), OUT_OF_BOUNDS, "arrangement: the dust curve is not out of bounds");
        _assertElapsedAccrualPublishesZeroBandSpotAndHoldsTheBand();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_lastLpExitAfterItsPreambleLiquidated_publishesOracleSyncWithZeroBandSpot() public {
        _openToken0Loan();
        _seasonUntilLiquidatable();

        vm.recordLogs();
        vm.prank(lp);
        pair.burn(lpMinted, lp);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(views.getTotalBorrowed0(), 0, "arrangement: the burn's preamble liquidated the loan");
        assertEq(_count(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector), 1, "the liquidation re-solved");
        assertEq(views.getCurveStatus(), OUT_OF_BOUNDS, "arrangement: the last-LP exit left a dust curve");
        assertGt(_accrual(logs).bandSpot, 0, "the preamble advanced the band on the priced pre-op curve");

        assertEq(_count(logs, IUniPoolPairCore.OracleSync.selector), 1, "the oracle group published once");
        OracleEvt memory o = abi.decode(_only(logs, IUniPoolPairCore.OracleSync.selector).data, (OracleEvt));
        assertEq(o.bandSpot, 0, "an unpriced committed curve publishes a zero band spot");
        (,, uint256 priceScale,,,) = views.getCurveParams();
        (uint256 priceOracle, uint256 lastPrices,, uint256 xcpProfit, uint256 virtualPrice) = views.getOracleState();
        assertEq(o.priceScale, priceScale, "priceScale");
        assertEq(o.lastPrices, lastPrices, "lastPrices");
        assertEq(o.priceOracle, priceOracle, "priceOracle");
        assertEq(o.virtualPrice, virtualPrice, "virtualPrice");
        assertEq(o.xcpProfit, xcpProfit, "xcpProfit");
    }

    function _assertPricedElapsedAccrualPublishesASpot() internal {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.recordLogs();
        pair.updateState();
        assertGt(_accrual(vm.getRecordedLogs()).bandSpot, 0, "arrangement: the priced curve published no spot");
    }

    function _assertElapsedAccrualPublishesZeroBandSpotAndHoldsTheBand() internal {
        (uint256 priceBuyBefore, uint256 priceSellBefore) = views.getPriceBand();
        vm.warp(vm.getBlockTimestamp() + 1 hours);

        vm.recordLogs();
        pair.updateState();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32[] memory only = new bytes32[](1);
        only[0] = IUniPoolPairCore.AccrualSync.selector;
        _assertHeartbeat(logs, only);
        AccrualEvt memory a = _accrual(logs);
        assertEq(a.bandSpot, 0, "the advance priced no spot");
        assertEq(a.priceBuy, priceBuyBefore, "the skipped advance held priceBuy");
        assertEq(a.priceSell, priceSellBefore, "the skipped advance held priceSell");
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        assertEq(a.priceBuy, priceBuy, "the event's priceBuy is the stored anchor");
        assertEq(a.priceSell, priceSell, "the event's priceSell is the stored anchor");
        assertEq(views.getLastUpdateTimestamp(), vm.getBlockTimestamp(), "the elapsed preamble settled");
    }

    function _forceResidual(bool isToken0, uint128 pot, uint128 cut, uint256 residual) internal {
        pair.forceProtocolFee(isToken0, pot);
        pair.forceUnrealizedCut(isToken0, cut);
        pair.forceScaledBorrow(isToken0, residual);
        pair.forceTotalBorrowed(isToken0, 0);
        pair.forceInterestMultiplier(isToken0, 50 * RAY);
    }

    function _forceOtherSidePot(bool isToken0, uint128 pot, uint128 cut) internal {
        pair.forceProtocolFee(isToken0, pot);
        pair.forceUnrealizedCut(isToken0, cut);
    }

    function _assertFeeSync(Vm.Log[] memory logs, uint128 pot0, uint128 cut0, uint128 pot1, uint128 cut1)
        internal
        view
    {
        (uint128 fee0, uint128 unrealized0, uint128 fee1, uint128 unrealized1) =
            abi.decode(_only(logs, IUniPoolPairCore.FeeSync.selector).data, (uint128, uint128, uint128, uint128));
        assertEq(fee0, pot0, "FeeSync protocolFeesAccumulated0");
        assertEq(unrealized0, cut0, "FeeSync unrealizedInterestCut0");
        assertEq(fee1, pot1, "FeeSync protocolFeesAccumulated1");
        assertEq(unrealized1, cut1, "FeeSync unrealizedInterestCut1");
        assertEq(pair.unrealizedCut(true), cut0, "stored unrealizedInterestCut0");
        assertEq(pair.unrealizedCut(false), cut1, "stored unrealizedInterestCut1");
        (uint256 stored0, uint256 stored1) = views.getAccumulatedProtocolFees();
        assertEq(stored0, pot0, "stored protocolFeesAccumulated0");
        assertEq(stored1, pot1, "stored protocolFeesAccumulated1");
    }

    function _assertDebtSync(Vm.Log[] memory logs, bool isToken0) internal view {
        Vm.Log memory d = _only(logs, IUniPoolPairCore.DebtSync.selector);
        assertEq(uint256(d.topics[1]), isToken0 ? 1 : 0, "DebtSync names the reset side");
        (uint128 totalBorrowed, uint256 scaledBorrow) = abi.decode(d.data, (uint128, uint256));
        assertEq(totalBorrowed, 0, "DebtSync totalBorrowed");
        assertEq(scaledBorrow, 0, "DebtSync scaledBorrow: the residual is wiped");
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        assertEq(l.scaledBorrow, 0, "stored scaledBorrow");
    }

    function _assertHeartbeat(Vm.Log[] memory logs, bytes32[] memory expected) internal view {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || !_isGroup(logs[i].topics[0])) continue;
            assertLt(n, expected.length, "an extra group heartbeat");
            assertEq(logs[i].topics[0], expected[n], "group heartbeat out of order");
            ++n;
        }
        assertEq(n, expected.length, "a group heartbeat is missing");
    }

    function _isGroup(bytes32 selector) internal pure returns (bool) {
        return selector == IUniPoolPairCore.ReserveSync.selector || selector == IUniPoolPairCore.OracleSync.selector
            || selector == IUniPoolPairCore.AccrualSync.selector || selector == IUniPoolPairCore.FeeSync.selector
            || selector == IUniPoolPairCore.DebtSync.selector || selector == IUniPoolPairCore.SharesSync.selector;
    }

    function _accrual(Vm.Log[] memory logs) internal view returns (AccrualEvt memory a_) {
        a_ = abi.decode(_only(logs, IUniPoolPairCore.AccrualSync.selector).data, (AccrualEvt));
    }

    function _only(Vm.Log[] memory logs, bytes32 selector) internal view returns (Vm.Log memory found_) {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) {
                found_ = logs[i];
                ++seen;
            }
        }
        assertEq(seen, 1, "the event is emitted exactly once");
    }

    function _count(Vm.Log[] memory logs, bytes32 selector) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) ++count_;
        }
    }

    function _three(bytes32 a, bytes32 b, bytes32 c) internal pure returns (bytes32[] memory list_) {
        list_ = new bytes32[](3);
        (list_[0], list_[1], list_[2]) = (a, b, c);
    }

    function _debt() internal pure returns (bytes32) {
        return IUniPoolPairCore.DebtSync.selector;
    }

    function _openToken0Loan() internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = views.getReserves();
        int24 liqTick = views.calcTickAtPrice((r1 * 1e18) / r0, views.getInterestMultiplier0(), 1e27, true)
            + views.getTickBuffer() + 3;
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 1e21, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _seasonUntilLiquidatable() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: views, isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 80_000,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            tokens
        );
        vm.warp(vm.getBlockTimestamp() + 30 days);
    }
}
