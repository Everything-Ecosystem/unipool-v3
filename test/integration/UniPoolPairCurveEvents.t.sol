// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, InterestParams, LoanParams, PairToken, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

/// @dev Pins the curve-layer observability events: {RepegCommitted} on a profit-gated priceScale move and
/// {CurveCheckpointRefreshed} on the discrete-reserve-move re-baselines.
contract UniPoolPairCurveEventsTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(p));
    }

    function _swapToken1In(uint128 amountIn) internal {
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    Vm.Log[] internal capturedLogs;

    function _captureLogs() internal {
        delete capturedLogs;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            capturedLogs.push(logs[i]);
        }
    }

    function _findLog(bytes32 selector) internal returns (bool found, Vm.Log memory log) {
        _captureLogs();
        return _findCaptured(selector);
    }

    function _findCaptured(bytes32 selector) internal view returns (bool found, Vm.Log memory log) {
        for (uint256 i; i < capturedLogs.length; ++i) {
            if (capturedLogs[i].emitter == address(pair) && capturedLogs[i].topics[0] == selector) {
                return (true, capturedLogs[i]);
            }
        }
    }

    struct SyncView {
        uint256 priceScale;
        uint256 invariantD;
        uint256 lastPrices;
        uint256 priceOracle;
        uint256 virtualPrice;
        uint256 xcpProfit;
    }

    function _capturedTrailingSync() internal view returns (SyncView memory d) {
        (bool found, Vm.Log memory log) = _findCaptured(IUniPoolPairCore.OracleSync.selector);
        assertTrue(found, "the op emits its trailing OracleSync");
        (d.priceScale, d.lastPrices, d.priceOracle, d.virtualPrice, d.xcpProfit) =
            abi.decode(log.data, (uint256, uint256, uint256, uint256, uint256));
        (bool foundReserve, Vm.Log memory rlog) = _findCaptured(IUniPoolPairCore.ReserveSync.selector);
        assertTrue(foundReserve, "the op emits its trailing ReserveSync");
        (,, d.invariantD) = abi.decode(rlog.data, (uint128, uint128, uint256));
    }

    function _setupUnderwaterLoan() internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 price = (r1 * 1e18) / r0;
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(price, IUniPoolPair(address(pair)).getInterestMultiplier0(), 1e27, true)
        + IUniPoolPair(address(pair)).getTickBuffer() + 3;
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

        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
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

    function test_repeatedSwaps_emitRepegCommittedMatchingCommittedScale() public {
        bool found;
        Vm.Log memory log;
        uint256 xcpProfitBefore;
        uint256 virtualPriceBefore;
        for (uint256 i; i < 12; ++i) {
            (,,, xcpProfitBefore, virtualPriceBefore) = IUniPoolPair(address(pair)).getOracleState();
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            vm.recordLogs();
            _swapToken1In(30_000e18);
            (found, log) = _findLog(IUniPoolPairCore.RepegCommitted.selector);
            if (found) break;
        }
        assertTrue(found, "a profit-covered oracle divergence eventually commits a repeg");

        (
            uint256 priceScaleOld,
            uint256 priceScaleNew,
            uint256 priceOracle,
            uint256 invariantD,
            uint256 virtualPrice,
            uint256 xcpProfit
        ) = abi.decode(log.data, (uint256, uint256, uint256, uint256, uint256, uint256));

        assertTrue(priceScaleNew != priceScaleOld, "the scale moved");
        bool towardOracle = priceScaleOld < priceOracle
            ? (priceScaleNew > priceScaleOld && priceScaleNew < priceOracle)
            : (priceScaleNew < priceScaleOld && priceScaleNew > priceOracle);
        assertTrue(towardOracle, "the committed scale lies strictly between the old scale and the oracle");
        (,, uint256 storedScale, uint256 storedD,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertEq(priceScaleNew, storedScale, "committed scale matches storage");
        assertEq(invariantD, storedD, "committed invariant matches storage");
        assertGt(virtualPrice, 1e18, "LP value stays above break-even");
        assertGt(xcpProfit, 1e18, "profit tracker grew past break-even");
        uint256 virtualPriceBeforeRepeg = xcpProfit * virtualPriceBefore / xcpProfitBefore;
        assertLt(
            virtualPrice * virtualPrice - xcpProfit * 1e18,
            virtualPriceBeforeRepeg * virtualPriceBeforeRepeg - xcpProfit * 1e18,
            "repeg reduces the virtual-price headroom over cumulative profit"
        );

        SyncView memory d = _capturedTrailingSync();
        assertEq(priceScaleNew, d.priceScale, "committed scale matches the trailing heartbeat");
        assertEq(invariantD, d.invariantD, "committed invariant matches the trailing heartbeat");
        assertEq(virtualPrice, d.virtualPrice, "committed virtual price matches the trailing heartbeat");
        assertEq(priceOracle, d.priceOracle, "oracle matches the trailing heartbeat");
        assertEq(xcpProfit, d.xcpProfit, "profit tracker matches the trailing heartbeat");
    }

    function test_singleSmallSwap_noRepegCommitted() public {
        vm.recordLogs();
        _swapToken1In(1000e18);
        (bool found,) = _findLog(IUniPoolPairCore.RepegCommitted.selector);
        assertFalse(found, "no oracle divergence, no repeg");
    }

    function test_liquidation_emitsCheckpointRefreshedWithSpotReanchor() public {
        _setupUnderwaterLoan();
        vm.recordLogs();
        pair.liquidate();

        (bool found, Vm.Log memory log) = _findLog(IUniPoolPairCore.CurveCheckpointRefreshed.selector);
        assertTrue(found, "the liquidation commit re-baselines the checkpoint");
        (uint256 invariantD, uint256 virtualPrice, uint256 xcpProfit, uint256 lastPrices) =
            abi.decode(log.data, (uint256, uint256, uint256, uint256));

        (,,, uint256 storedD,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertEq(invariantD, storedD, "refreshed invariant matches storage");
        SyncView memory d = _capturedTrailingSync();
        assertEq(invariantD, d.invariantD, "refreshed invariant matches the trailing heartbeat");
        assertEq(virtualPrice, d.virtualPrice, "re-baselined virtual price matches the trailing heartbeat");
        assertEq(xcpProfit, d.xcpProfit, "re-baselined profit tracker matches the trailing heartbeat");
        assertEq(lastPrices, d.lastPrices, "re-anchored spot hold matches the trailing heartbeat");
        assertGt(lastPrices, 0, "spot hold re-anchored");
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), 0, "sanity: the loan was written off");
    }

    function test_swapAfterLiquidation_checkpointConsistentWithRepegPath() public {
        _setupUnderwaterLoan();
        pair.liquidate();
        vm.recordLogs();
        _swapToken1In(1000e18);
        (bool refreshed,) = _findLog(IUniPoolPairCore.CurveCheckpointRefreshed.selector);
        assertFalse(refreshed, "a plain swap re-solves via tweakPrice, never the refresh primitive");
    }
}
