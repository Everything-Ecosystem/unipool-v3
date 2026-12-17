// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, InterestParams, LoanId, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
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

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairUnlendCollateralDomainTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant RAY = 1e27;
    uint256 internal constant PENALTY = 1500;
    uint128 internal constant RESERVE0 = 9e30;
    uint128 internal constant RESERVE1 = 3.4e36;
    uint128 internal constant AMOUNT1 = 1.1e34;
    uint128 internal constant BORROW0 = 2.9e22;
    int24 internal constant COLLAT_TICK = 3700;
    int24 internal constant DRIVER_TICK = -683;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);
    address internal driver = address(0xB1B1);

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
        token0.mint(owner, uint256(RESERVE0) + 2e30);
        token1.mint(owner, uint256(RESERVE1) + 1e36);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, RESERVE0, RESERVE1, lp);
        pair = UniPoolPairFillHarness(address(p));
        views = IUniPoolPair(address(pair));

        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = views;
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
        vm.startPrank(address(factory));
        pair.setLendFactor(false, 1_000_000);
        pair.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            false
        );
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_refusesTheGrownValueTheLedgerCannotHold() public {
        (LoanId loanId, uint128 collat) = _openNearMaxLentCollateralLoan();
        _accrue(3);

        (uint256 grown, uint256 yield) = _grown(collat);
        assertGt(grown, type(uint128).max, "arrangement: the grown value still fits the ledger");
        assertLe(yield, type(uint128).max, "arrangement: the yield slice alone already overflows");

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.unlendCollateral(loanId);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.unlendCollateral(loanId);

        assertTrue(views.getLoan(loanId).isLent, "the refused opt-out moved the loan");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendCollateral_refusesTheYieldTheLedgerCannotHold() public {
        (LoanId loanId, uint128 collat) = _openNearMaxLentCollateralLoan();
        _accrue(4);

        (, uint256 yield) = _grown(collat);
        assertGt(yield, type(uint128).max, "arrangement: the yield slice still fits the ledger");

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.unlendCollateral(loanId);

        assertTrue(views.getLoan(loanId).isLent, "the refused opt-out moved the loan");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_repay_returnsTheCollateralWhenTheOptOutIsRefused() public {
        (LoanId loanId, uint128 collat) = _openNearMaxLentCollateralLoan();
        _accrue(3);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.unlendCollateral(loanId);

        uint256 owed = views.getLoan(loanId).amount;
        token0.mint(borrower, owed + 1e30);
        uint256 before = token1.balanceOf(borrower);
        RepayParams memory rp = RepayParams({
            loanId: loanId,
            amount: uint128(owed),
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool repaid,) = pair.repay(rp);
        vm.stopPrank();

        assertTrue(repaid, "the full repay could not close the loan");
        (,, uint256 rehomed) = views.getSupplyPosition(borrower, false);
        uint256 cash = token1.balanceOf(borrower) - before;
        assertGt(rehomed, 0, "arrangement: the exit paid in cash, the re-home leg is untested");
        assertGe(cash + rehomed, collat, "the repay returned less than the posted collateral");
        assertFalse(views.getLoan(loanId).isLent, "the loan survived its own full repay");
    }

    function _openNearMaxLentCollateralLoan() internal returns (LoanId loanId_, uint128 collat_) {
        uint256 m1 = views.getInterestMultiplier1();
        (uint256 r0, uint256 r1) = views.getReserves();
        int24 driverTick = views.calcTickAtPrice(r0 * WAD / r1, m1, views.previewYieldAccumulator(false), true);
        assertGt(int256(DRIVER_TICK), int256(driverTick) + 4, "arrangement: the driver loan opens underwater");

        token1.mint(driver, uint256(AMOUNT1) + 1e30);
        token0.mint(driver, 5e31);
        vm.startPrank(driver);
        token0.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: AMOUNT1, liquidationTick: DRIVER_TICK, maxCollateralIn: type(uint128).max
                }),
                owner: driver,
                to: driver,
                callbackData: ""
            })
        );
        vm.stopPrank();

        uint256 price = views.calcPriceAtTick(COLLAT_TICK, m1, views.previewYieldAccumulator(true), true);
        uint256 expected = ((BPS + PENALTY) * uint256(BORROW0)).fullMulDivUp(price, BPS * WAD);
        token1.mint(borrower, expected + 1e30);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId_, collat_) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: BORROW0, liquidationTick: COLLAT_TICK, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        pair.lendCollateral(loanId_);
        vm.stopPrank();

        assertGt(collat_, 3.2e38, "arrangement: the posted collateral is not near the ledger ceiling");
        assertTrue(views.getLoan(loanId_).isLent, "arrangement: the collateral is not lent");
    }

    function _accrue(uint256 steps) internal {
        for (uint256 i; i < steps; ++i) {
            vm.warp(vm.getBlockTimestamp() + 730 days);
            pair.updateState();
        }
    }

    function _grown(uint128 collat) internal view returns (uint256 grown_, uint256 yield_) {
        Ledger memory l = pair.ledger1();
        grown_ = uint256(collat).fullMulDiv(l.supplyIndex, RAY);
        yield_ = grown_ - collat;
    }
}
