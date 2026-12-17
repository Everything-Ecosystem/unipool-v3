// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, InterestParams, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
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
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairRateSettersSettleAtOldParamsTest is Test {
    struct Settled {
        uint256 m0;
        uint256 m1;
        uint256 l0;
        uint256 l1;
        uint256 pot0;
        uint256 cut0;
        uint256 cutFraction0;
        uint256 pot1;
        uint256 cut1;
        uint256 reserveShares0;
        uint256 totalSupplyShares0;
        uint256 lastUpdate;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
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
        (views,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(views));

        _openToken0Loan(18_000e18, 4);
        pair.updateState();
    }

    function test_setInterestRates_raiseSettlesThePendingWindowAtTheOldCurveAndFee() public {
        _assertRateSetterSettlesAtOldParams(
            InterestParams({
                protocolInterestFeePips: 400_000,
                optimalPointBps: 5000,
                interestRateBaseBps: 2000,
                interestRateOptimalBps: 6000,
                interestRateAddBps: 40_000
            })
        );
    }

    function test_setInterestRates_lowerSettlesThePendingWindowAtTheOldCurveAndFee() public {
        _assertRateSetterSettlesAtOldParams(
            InterestParams({
                protocolInterestFeePips: 10_000,
                optimalPointBps: 9500,
                interestRateBaseBps: 0,
                interestRateOptimalBps: 300,
                interestRateAddBps: 5000
            })
        );
    }

    function test_setBorrowLimitBps_lowerLimitSettlesThePendingWindowAtTheOldCapacity() public {
        _assertLimitSetterSettlesAtOldCapacity(2000);
    }

    function test_setBorrowLimitBps_higherLimitSettlesThePendingWindowAtTheOldCapacity() public {
        _assertLimitSetterSettlesAtOldCapacity(9999);
    }

    function _assertRateSetterSettlesAtOldParams(InterestParams memory params) internal {
        uint256 beforeWindow = vm.snapshotState();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        Settled memory expected = _settledNow();
        _assertPreviewsMatch(expected);

        _setToken0Rates(params);

        _assertSettled(_read(), expected);
        (InterestParams memory stored,) = views.getInterestParams();
        assertEq(stored.protocolInterestFeePips, params.protocolInterestFeePips, "the new fee applied");
        assertEq(stored.interestRateBaseBps, params.interestRateBaseBps, "the new base applied");
        assertEq(stored.interestRateOptimalBps, params.interestRateOptimalBps, "the new optimal slope applied");
        assertEq(stored.interestRateAddBps, params.interestRateAddBps, "the new add slope applied");

        vm.revertToState(beforeWindow);
        _setToken0Rates(params);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        Settled memory retro = _read();
        assertTrue(retro.m0 != expected.m0, "the new curve prices the same window to another multiplier");
        assertTrue(retro.pot0 != expected.pot0, "the new curve and fee book another protocol cut");
        assertTrue(retro.cut0 != expected.cut0, "the new curve and fee track another unrealized cut");
        assertTrue(retro.l0 != expected.l0, "the new curve and fee credit the suppliers another index");
    }

    function _assertLimitSetterSettlesAtOldCapacity(uint16 borrowLimitBps) internal {
        uint256 beforeWindow = vm.snapshotState();
        uint256 rateBefore = views.calcVariableInterestRate0();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        Settled memory expected = _settledNow();
        _assertPreviewsMatch(expected);

        _setBorrowLimit(borrowLimitBps);

        _assertSettled(_read(), expected);
        assertEq(views.getBorrowLimitBps(), borrowLimitBps, "the new limit applied");
        assertTrue(views.calcVariableInterestRate0() != rateBefore, "the new limit re-prices from now on");

        vm.revertToState(beforeWindow);
        _setBorrowLimit(borrowLimitBps);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        Settled memory retro = _read();
        assertTrue(retro.m0 != expected.m0, "the new capacity prices the same window to another multiplier");
        assertTrue(retro.pot0 != expected.pot0, "the new capacity books another protocol cut");
        assertTrue(retro.l0 != expected.l0, "the new capacity credits the suppliers another index");
    }

    function _assertPreviewsMatch(Settled memory expected) internal view {
        assertTrue(expected.m0 > views.getInterestMultiplier0(), "a 30-day window is pending");
        assertEq(views.previewInterestMultiplier0(vm.getBlockTimestamp()), expected.m0, "preview M0");
        assertEq(views.previewInterestMultiplier1(vm.getBlockTimestamp()), expected.m1, "preview M1");
        assertEq(views.previewYieldAccumulator(false), expected.l0, "preview L0");
        assertEq(views.previewYieldAccumulator(true), expected.l1, "preview L1");
    }

    function _assertSettled(Settled memory actual, Settled memory expected) internal pure {
        assertEq(actual.lastUpdate, expected.lastUpdate, "the setter settled the window in its own block");
        assertEq(actual.m0, expected.m0, "M0 settled at the old parameters");
        assertEq(actual.m1, expected.m1, "M1 settled at the old parameters");
        assertEq(actual.l0, expected.l0, "L0 settled at the old parameters");
        assertEq(actual.l1, expected.l1, "L1 settled at the old parameters");
        assertEq(actual.pot0, expected.pot0, "token0 fee pot settled at the old parameters");
        assertEq(actual.cut0, expected.cut0, "token0 unrealized cut settled at the old parameters");
        assertEq(actual.cutFraction0, expected.cutFraction0, "token0 cut fraction settled at the old parameters");
        assertEq(actual.pot1, expected.pot1, "token1 fee pot untouched");
        assertEq(actual.cut1, expected.cut1, "token1 unrealized cut untouched");
        assertEq(actual.reserveShares0, expected.reserveShares0, "token0 reserve shares settled at the old parameters");
        assertEq(
            actual.totalSupplyShares0, expected.totalSupplyShares0, "token0 supply shares settled at the old parameters"
        );
    }

    function _settledNow() internal returns (Settled memory settled_) {
        uint256 pending = vm.snapshotState();
        pair.updateState();
        settled_ = _read();
        vm.revertToState(pending);
    }

    function _read() internal view returns (Settled memory settled_) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        settled_ = Settled({
            m0: l0.interestMultiplier,
            m1: l1.interestMultiplier,
            l0: l0.supplyIndex,
            l1: l1.supplyIndex,
            pot0: l0.protocolFeesAccumulated,
            cut0: l0.unrealizedInterestCut,
            cutFraction0: l0.interestCutFraction,
            pot1: l1.protocolFeesAccumulated,
            cut1: l1.unrealizedInterestCut,
            reserveShares0: l0.reserveShares,
            totalSupplyShares0: l0.totalSupplyShares,
            lastUpdate: views.getLastUpdateTimestamp()
        });
    }

    function _setToken0Rates(InterestParams memory params) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: views, isToken0: true });
        factory.setInterestRates(params, tokens);
    }

    function _setBorrowLimit(uint16 borrowLimitBps) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = views;
        factory.setBorrowLimitBps(borrowLimitBps, pairs);
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = views.getReserves();
        int24 currentTick = views.calcTickAtPrice(
            (r1 * 1e18) / r0, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        );
        int24 liqTick = currentTick + views.getTickBuffer() + tickOffset;
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }
}
