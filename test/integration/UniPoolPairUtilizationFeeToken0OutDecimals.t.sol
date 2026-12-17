// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, FeeParams, LoanId, LoanParams, SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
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
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

contract UniPoolPairUtilizationFeeToken0OutDecimalsTest is Test {
    struct Layout {
        IUniPoolPair pair;
        DecimalMockERC20 token0;
        DecimalMockERC20 token1;
        uint8 dec0;
        uint8 dec1;
    }

    uint24 internal constant STATIC_PIPS = DefaultPairConfig.LP_SWAP_FEE_PIPS
        + DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
    uint24 internal constant UTIL_MAX_PIPS = 90_000;
    uint16 internal constant KINK_BPS = 10_000;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);
    address internal taker = address(0xB0B);

    UniPoolFactory internal factory;

    function setUp() public {
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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
    }

    function _deployPair(uint8 dec0, uint8 dec1) internal returns (Layout memory l_) {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (l_.token0, l_.token1) = address(a) < address(b) ? (a, b) : (b, a);
        (l_.dec0, l_.dec1) = (dec0, dec1);
        l_.token0.setDecimals(dec0);
        l_.token1.setDecimals(dec1);
        uint128 genesis0 = uint128(2_000_000 * 10 ** dec0);
        uint128 genesis1 = uint128(1_000_000 * 10 ** dec1);
        l_.token0.mint(owner, genesis0);
        l_.token1.mint(owner, genesis1);
        l_.token0.approve(address(factory), type(uint256).max);
        l_.token1.approve(address(factory), type(uint256).max);
        (l_.pair,) = createOpenPairWithConfig(
            factory,
            address(l_.token0),
            address(l_.token1),
            10_000,
            genesis0,
            genesis1,
            lp,
            unguardedPairCreationConfig()
        );
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _only(l_.pair));
    }

    function _only(IUniPoolPair pair) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = pair;
    }

    function _grossBorrowed0(IUniPoolPair pair) internal view returns (uint256 gross_) {
        int128 front = pair.getFrontedYield(true);
        gross_ = pair.getTotalBorrowed0() + (front > 0 ? uint256(uint128(front)) : 0);
    }

    function _utilizationBps0(IUniPoolPair pair) internal view returns (uint256 bps_) {
        bps_ = _grossBorrowed0(pair) * 10_000 / pair.getSideCap(true);
    }

    function _tryBorrowToken0(Layout memory l, uint128 amount, int24 margin) internal {
        UniPoolPair(address(l.pair)).updateState();
        (, uint256 priceSell) = l.pair.getPriceBand();
        int24 tick = l.pair.calcTickAtPrice(WAD * WAD / priceSell, l.pair.getInterestMultiplier0(), RAY, true)
            + l.pair.getTickBuffer() + margin;
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        l.token1.mint(borrower, 1e36);
        vm.startPrank(borrower);
        l.token1.approve(address(l.pair), type(uint256).max);
        try l.pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(l.pair), batch);
        } catch { }
        vm.stopPrank();
    }

    function _borrowToken0ToUtilization(Layout memory l, uint256 targetBps) internal {
        uint256 chunkCap = 60_000 * 10 ** l.dec0;
        for (uint256 m; m < 120; ++m) {
            uint256 goal = l.pair.getSideCap(true) * targetBps / 10_000;
            uint256 gross = _grossBorrowed0(l.pair);
            if (gross + goal / 2000 >= goal) return;
            uint256 chunk = goal - gross;
            _tryBorrowToken0(l, uint128(chunk < chunkCap ? chunk : chunkCap), int24(int256(m * 6)));
        }
        revert("setup: the ladder never reached the target utilization");
    }

    function _liveCurve(IUniPoolPair pair) internal view returns (CryptoSwapMath.CurveState memory st_) {
        (uint128 r0, uint128 r1,) = pair.getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            pair.getCurveParams();
        st_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _liveFees(IUniPoolPair pair) internal view returns (FeeParams memory fees_) {
        (,, fees_) = pair.getReservesAndFees();
    }

    function _modelSurchargeToken0Out(FeeParams memory fees, CryptoSwapMath.CurveState memory curve, uint256 amountIn)
        internal
        pure
        returns (uint256 surchargePips_)
    {
        uint256 reserve0 = curve.reserve0;
        uint256 attributed = reserve0 - fees.freeReserve0;
        uint256 denominator = WAD * curve.precision0;
        uint256 drain = (amountIn * curve.precision1 * fees.priceSell + denominator - 1) / denominator;
        uint256 reserveAfter = drain < fees.freeReserve0 ? reserve0 - drain : attributed;
        uint256 before = Availability._utilizationFeePipsAt(
            attributed, reserve0, fees.utilizationStartBps, fees.utilizationFeeMaxPips
        );
        uint256 after_ = Availability._utilizationFeePipsAt(
            attributed, reserveAfter, fees.utilizationStartBps, fees.utilizationFeeMaxPips
        );
        surchargePips_ = (before + after_ + 1) / 2;
    }

    function _swap(Layout memory l, bool isToken0Out, uint128 amountIn) internal returns (SwapFlowData memory d_) {
        (DecimalMockERC20 tin, DecimalMockERC20 tout) = isToken0Out ? (l.token1, l.token0) : (l.token0, l.token1);
        tin.mint(taker, amountIn);
        uint256 balanceBefore = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(l.pair), type(uint256).max);
        vm.recordLogs();
        l.pair
            .swap(
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
            );
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(l.pair) && logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                d_ = abi.decode(logs[i].data, (SwapFlowData));
            }
        }
        assertEq(tout.balanceOf(taker) - balanceBefore, d_.amountOut, "the Swap event reports the delivery");
    }

    function _setUpDepletedToken0Side(uint8 dec0, uint8 dec1) internal returns (Layout memory l_) {
        l_ = _deployPair(dec0, dec1);
        _borrowToken0ToUtilization(l_, 9990);
        factory.setUtilizationFee(UTIL_MAX_PIPS, KINK_BPS, _only(l_.pair));
        assertGe(_utilizationBps0(l_.pair), 9980, "setup: token0 borrowed to its cap");
        assertEq(_liveFees(l_.pair).utilizationStartBps, 8500, "setup: the ramp starts at the borrow cap");
        assertEq(_liveFees(l_.pair).freeReserve1, l_.pair.getFreeReserve(false), "setup: token1 side carries no debt");
    }

    function _assertRateQuoteAndSwapAgree(Layout memory l, uint128 amountIn) internal returns (uint256 surcharge_) {
        CryptoSwapMath.CurveState memory curve = _liveCurve(l.pair);
        FeeParams memory fees = _liveFees(l.pair);
        surcharge_ = _modelSurchargeToken0Out(fees, curve, amountIn);
        uint24 rate = FeesLib._totalSwapFeePips(curve, 1, amountIn, fees);
        assertEq(
            rate, STATIC_PIPS + surcharge_, "token0-out rate: static plus the ramp mean over the sell-anchor drain"
        );

        (uint128 quoted,,,) = l.pair.quoteAmountOut(true, amountIn);
        uint128 predicted = FeesLib.getAmountOut(curve, true, amountIn, fees);
        uint256 snap = vm.snapshotState();
        SwapFlowData memory d = _swap(l, true, amountIn);
        assertEq(d.totalSwapFeePips, rate, "the executed swap charges the resolved rate");
        assertEq(d.amountOut, quoted, "quoteAmountOut is the swap to the wei");
        assertEq(d.amountOut, predicted, "getAmountOut is the swap to the wei");
        vm.revertToState(snap);

        (uint128 grossIn, uint128 delivered) = l.pair.quoteAmountIn(true, quoted);
        d = _swap(l, true, grossIn);
        assertEq(d.amountOut, delivered, "quoteAmountIn names the swap's exact delivery");
        assertGe(d.amountOut, quoted, "quoteAmountIn covers the requested output");
        assertEq(
            d.totalSwapFeePips,
            STATIC_PIPS + _modelSurchargeToken0Out(fees, curve, grossIn),
            "the covering input pays the ramp mean over its own drain bound"
        );
        vm.revertToState(snap);
    }

    function _openTheBandBelowTheBuyAnchor(Layout memory l) internal {
        _swap(l, false, uint128(20_000 * 10 ** l.dec0));
        vm.warp(vm.getBlockTimestamp() + 30);
        FeeParams memory fees = _liveFees(l.pair);
        (, uint256 storedSell) = l.pair.getPriceBand();
        assertGt(fees.priceBuy, fees.priceSell, "setup: the sell anchor lags below the buy anchor");
        assertGt(fees.priceSell, storedSell, "setup: the next swap projects the lagging sell anchor up");
    }

    function _runGrid(uint8 dec0, uint8 dec1, bool openBand) internal {
        Layout memory l = _setUpDepletedToken0Side(dec0, dec1);
        if (openBand) _openTheBandBelowTheBuyAnchor(l);
        uint256[4] memory wholes = [uint256(2500), 20_000, 60_000, 100_000];
        uint256 last;
        for (uint256 k; k < wholes.length; ++k) {
            uint256 surcharge = _assertRateQuoteAndSwapAgree(l, uint128(wholes[k] * 10 ** l.dec1));
            assertGe(surcharge, last, "the surcharge is non-decreasing in the input");
            last = surcharge;
        }
        assertGt(last, 0, "the largest swap drains past the ramp start");
    }

    function test_swap_token0OutSurchargeIsTheRampMeanOverTheSellAnchorDrain_6x18() public {
        _runGrid(6, 18, false);
    }

    function test_swap_token0OutSurchargeIsTheRampMeanOverTheSellAnchorDrain_18x6() public {
        _runGrid(18, 6, false);
    }

    function test_swap_token0OutSurchargeReadsTheProjectedSellAnchorOnAnOpenBand_6x18() public {
        _runGrid(6, 18, true);
    }

    function test_swap_token0OutSurchargeReadsTheProjectedSellAnchorOnAnOpenBand_18x6() public {
        _runGrid(18, 6, true);
    }
}
