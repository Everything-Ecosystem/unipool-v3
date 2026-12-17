// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    BorrowParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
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
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolPairLendingFlowsDecimalsTest is Test {
    struct Layout {
        IUniPoolPair pair;
        DecimalMockERC20 token0;
        DecimalMockERC20 token1;
        uint8 dec0;
        uint8 dec1;
    }

    address internal owner = address(this);

    address internal feeCollector = address(0xFEE);

    address internal lp = address(0xA11CE);

    address internal trader = address(0xB0110);

    UniPoolFactory internal factory;

    address internal borrower = address(0xB0110);

    address internal maker = address(0x1A4E);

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

    function _deployPair(uint8 dec0, uint8 dec1, uint256 whole0, uint256 whole1) internal returns (Layout memory l_) {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (l_.token0, l_.token1) = address(a) < address(b) ? (a, b) : (b, a);
        (l_.dec0, l_.dec1) = (dec0, dec1);
        l_.token0.setDecimals(dec0);
        l_.token1.setDecimals(dec1);
        uint128 genesis0 = uint128(whole0 * 10 ** dec0);
        uint128 genesis1 = uint128(whole1 * 10 ** dec1);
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

        l_.token0.mint(trader, 1e36);
        l_.token1.mint(trader, 1e36);
        vm.startPrank(trader);
        l_.token0.approve(address(l_.pair), type(uint256).max);
        l_.token1.approve(address(l_.pair), type(uint256).max);
        vm.stopPrank();
    }

    function _deployMatrix() internal returns (Layout[4] memory l_) {
        l_[0] = _deployPair(6, 18, 2_000_000, 1000);
        l_[1] = _deployPair(18, 18, 2_000_000, 1000);
        l_[2] = _deployPair(18, 6, 2_000_000, 1000);
        l_[3] = _deployPair(8, 8, 2_000_000, 1000);
    }

    function _scale(uint256 raw, uint8 dec) internal pure returns (uint256 value_) {
        value_ = raw * 10 ** (18 - dec);
    }

    function _quantum(uint8 dec) internal pure returns (uint256 quantum_) {
        quantum_ = 10 ** (18 - dec);
    }

    function _token0BorrowTick(IUniPoolPair pair) internal view returns (int24 tick_) {
        (, uint256 priceSell) = pair.getPriceBand();
        tick_ = pair.calcTickAtPrice(WAD * WAD / priceSell, pair.getInterestMultiplier0(), RAY, true);
    }

    function _token0LiquidationTick(IUniPoolPair pair) internal view returns (int24 tick_) {
        (uint256 priceBuy,) = pair.getPriceBand();
        tick_ = pair.calcTickAtPrice(WAD * WAD / priceBuy, pair.getInterestMultiplier0(), RAY, false);
    }

    function _token1BorrowTick(IUniPoolPair pair) internal view returns (int24 tick_) {
        (uint256 priceBuy,) = pair.getPriceBand();
        tick_ = pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
    }

    function _borrow(IUniPoolPair pair, bool isToken0, uint128 amountOut, int24 tick)
        internal
        returns (LoanId id_, LoanInfo memory loan_)
    {
        vm.prank(trader);
        (id_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: trader,
                to: trader,
                callbackData: ""
            })
        );
        loan_ = pair.getLoan(id_);
    }

    function _repay(IUniPoolPair pair, LoanId id, uint128 amount) internal {
        vm.prank(trader);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function _swap(IUniPoolPair pair, bool isToken0Out, uint256 wholeIn, uint8 decIn) internal {
        vm.prank(trader);
        pair.swap(
            SwapParams({
                amountIn: uint128(wholeIn * 10 ** decIn),
                amountOut: 0,
                isToken0Out: isToken0Out,
                to: trader,
                callBackData: ""
            })
        );
    }

    function _assertInTickDomain(int24 tick, string memory label) internal pure {
        assertGe(tick, OnePercentGrid.MIN_TICK, string.concat(label, ": below MIN_TICK"));
        assertLe(tick, OnePercentGrid.MAX_TICK, string.concat(label, ": above MAX_TICK"));
    }

    function test_currentTick_bothLoanSidesInsideDomainAndReciprocal() public {
        Layout[4] memory l = _deployMatrix();
        int24 tick0 = _token0BorrowTick(l[1].pair);
        int24 tick1 = _token1BorrowTick(l[1].pair);
        assertEq(tick0, -763, "token0 side: log_1.01(1/2000) = -763.9 rounded up");
        assertEq(tick1, 764, "token1 side: log_1.01(2000) = 763.9 rounded up");
        for (uint256 i; i < 4; ++i) {
            assertEq(_token0BorrowTick(l[i].pair), tick0, "token0 current tick differs across layouts");
            assertEq(_token1BorrowTick(l[i].pair), tick1, "token1 current tick differs across layouts");
            _assertInTickDomain(tick0, "token0");
            _assertInTickDomain(tick1, "token1");
        }
        assertLe(tick0 + tick1, 1, "the two loan orientations are WAD reciprocals: ticks cancel up to rounding");
        assertGe(tick0 + tick1, -1);
    }

    function test_borrow_token1LoanDecimalMatrixAgreesInValue() public {
        Layout[4] memory l = _deployMatrix();
        int24 tick = _token1BorrowTick(l[1].pair) + l[1].pair.getTickBuffer() + 100;
        LoanInfo[4] memory loans;
        for (uint256 i; i < 4; ++i) {
            (, loans[i]) = _borrow(l[i].pair, false, uint128(10 ** l[i].dec1), tick);
            assertEq(loans[i].tick, tick, "stored token1 loan tick");
            _assertInTickDomain(loans[i].tick, "token1 loan");
        }
        uint256 expectedCollateral = _scale(loans[1].collateral, l[1].dec0);
        assertGt(expectedCollateral, 2000e18, "1 token1 at +104 ticks with the penalty needs more than 2,000 token0");
        (uint256 expectedFee,) = l[1].pair.getAccumulatedProtocolFees();
        assertEq(expectedFee, 2e17, "1 bps of the 2,000-token0 loan value");
        for (uint256 i; i < 4; ++i) {
            assertApproxEqAbs(
                _scale(loans[i].collateral, l[i].dec0),
                expectedCollateral,
                _quantum(l[i].dec0),
                "token1-loan collateral (token0) on the value axis"
            );
            (uint256 fee,) = l[i].pair.getAccumulatedProtocolFees();
            assertEq(_scale(fee, l[i].dec0), expectedFee, "token1-loan fee (token0) on the value axis");
        }
    }

    function test_repay_decimalMatrixReleasesCollateralInValue() public {
        Layout[4] memory l = _deployMatrix();
        int24 tick = _token0BorrowTick(l[1].pair) + l[1].pair.getTickBuffer() + 100;
        uint256[4] memory released;
        for (uint256 i; i < 4; ++i) {
            (LoanId id, LoanInfo memory before) = _borrow(l[i].pair, true, uint128(2000 * 10 ** l[i].dec0), tick);
            uint256 balanceBefore = l[i].token1.balanceOf(trader);
            _repay(l[i].pair, id, uint128(1000 * 10 ** l[i].dec0));
            LoanInfo memory remaining = l[i].pair.getLoan(id);
            assertEq(remaining.amount, before.amount / 2, "half the principal remains");
            assertEq(remaining.collateral, before.collateral - before.collateral / 2, "collateral released pro rata");
            released[i] = _scale(l[i].token1.balanceOf(trader) - balanceBefore, l[i].dec1);
            assertEq(released[i], _scale(before.collateral / 2, l[i].dec1), "the released collateral was paid out");
        }
        for (uint256 i; i < 4; ++i) {
            assertApproxEqAbs(released[i], released[1], _quantum(l[i].dec1), "released collateral on the value axis");
        }
    }

    function test_lend_decimalMatrixSupplyPositionAgreesInValue() public {
        Layout[4] memory l = _deployMatrix();
        for (uint256 i; i < 4; ++i) {
            vm.prank(trader);
            (uint128 shares, uint128 amount) = l[i].pair.lendAssets(true, uint128(100 * 10 ** l[i].dec0), address(0));
            assertEq(_scale(amount, l[i].dec0), 100e18, "lent amount");
            (uint128 raw, uint128 positionShares, uint256 value) = l[i].pair.getSupplyPosition(trader, true);
            assertEq(positionShares, shares);
            assertEq(_scale(raw, l[i].dec0), 100e18, "supply position raw on the value axis");
            assertApproxEqAbs(_scale(value, l[i].dec0), 100e18, _quantum(l[i].dec0), "supply position value");
        }
    }

    function test_liquidate_decimalMatrixSeizesInValue() public {
        Layout[4] memory l = _deployMatrix();
        int24 tick = _token0BorrowTick(l[1].pair) + l[1].pair.getTickBuffer() + 2;
        LoanInfo[4] memory loans;
        LoanId[4] memory ids;
        for (uint256 i; i < 4; ++i) {
            (ids[i], loans[i]) = _borrow(l[i].pair, true, uint128(2000 * 10 ** l[i].dec0), tick);
        }
        uint256 decay = l[1].pair.getPriceDecay();
        uint256 pushes;
        while (_token0LiquidationTick(l[1].pair) < tick + 1) {
            assertLt(pushes++, 200, "the push loop never reached the liquidation level");
            for (uint256 i; i < 4; ++i) {
                _swap(l[i].pair, true, 20, l[i].dec1);
            }
            vm.warp(vm.getBlockTimestamp() + decay + 1);
            for (uint256 i; i < 4; ++i) {
                l[i].pair.updateState();
            }
        }
        for (uint256 i; i < 4; ++i) {
            assertGe(_token0LiquidationTick(l[i].pair), tick + 1, "every layout crossed the liquidation level");
        }
        LiquidationResult[4] memory results;
        for (uint256 i; i < 4; ++i) {
            results[i] = l[i].pair.liquidate();
            assertEq(results[i].liquidatedTicks0, 1, "the one token0 tick liquidated");
            assertEq(results[i].totalPositions0, 1);
            assertEq(results[i].liquidatedTicks1, 0);
            assertEq(_scale(results[i].totalAmount0, l[i].dec0), 2000e18, "liquidated principal on the value axis");
            assertEq(results[i].totalCollateral1, loans[i].collateral, "the loan's whole token1 collateral was seized");
            assertEq(results[i].totalCollateral0, 0, "no token0 collateral: no token1 loans were liquidated");
        }
        uint256 expectedSeized = _scale(results[1].totalCollateral1, l[1].dec1);
        for (uint256 i; i < 4; ++i) {
            assertApproxEqAbs(
                _scale(results[i].totalCollateral1, l[i].dec1),
                expectedSeized,
                _quantum(l[i].dec1),
                "seized collateral on the value axis"
            );
            assertFalse(l[i].pair.getIsLoanActive(ids[i]), "the loan is dead after liquidation");
        }
    }

    function test_lowPriceLayout_bothLoanSidesInsideTickDomain() public {
        Layout memory l = _deployPair(18, 6, 2_000_000, 20);
        int24 tick0 = _token0BorrowTick(l.pair);
        int24 tick1 = _token1BorrowTick(l.pair);
        assertEq(tick0, -1157, "token0 worth 1e-5 token1: log_1.01(1e-5) = -1157.04 rounded up");
        assertEq(tick1, 1158, "token1 worth 1e5 token0: 1157.04 rounded up");
        _assertInTickDomain(tick0, "token0");
        _assertInTickDomain(tick1, "token1");

        int16 buffer = l.pair.getTickBuffer();
        (, LoanInfo memory loan0) = _borrow(l.pair, true, 2000e18, tick0 + buffer + 50);
        (, LoanInfo memory loan1) = _borrow(l.pair, false, 1e5, tick1 + buffer + 50);
        _assertInTickDomain(loan0.tick, "token0 loan");
        _assertInTickDomain(loan1.tick, "token1 loan");
        assertGt(loan0.collateral, 20_000, "2,000 token0 = 0.02 token1 = 20,000 raw at 1x");
        assertLt(loan0.collateral, 3 * 20_000);
        assertGt(loan1.collateral, 10_000e18, "0.1 token1 = 10,000 token0 at 1x");
        assertLt(loan1.collateral, 3 * 10_000e18);
    }

    function _deployAxisPair(uint8 dec0, uint8 dec1, uint256 whole0, uint256 whole1)
        internal
        returns (IUniPoolPair pair)
    {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (DecimalMockERC20 token0, DecimalMockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);
        uint128 genesis0 = uint128(whole0 * 10 ** dec0);
        uint128 genesis1 = uint128(whole1 * 10 ** dec1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);

        token0.mint(borrower, 1e36);
        token1.mint(borrower, 1e36);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _deployAxisMatrix() internal returns (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse) {
        mixed = _deployAxisPair(6, 18, 2_000_000, 1000);
        flat = _deployAxisPair(18, 18, 2_000_000, 1000);
        inverse = _deployAxisPair(18, 6, 2_000_000, 1000);
    }

    function _bandTick(IUniPoolPair pair) internal view returns (int24 tick_) {
        (, uint256 priceSell) = pair.getPriceBand();
        tick_ = pair.calcTickAtPrice(WAD * WAD / priceSell, RAY, RAY, false);
    }

    function _token0LoanParams(uint128 amountOut, int24 tick) internal view returns (BorrowParams memory bp_) {
        bp_ = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amountOut, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _borrowToken0(IUniPoolPair pair, uint128 amountOut, int24 tick) internal returns (LoanInfo memory loan_) {
        vm.prank(borrower);
        (LoanId id,) = pair.borrowTracked(_token0LoanParams(amountOut, tick));
        loan_ = pair.getLoan(id);
    }

    function test_getPriceBand_decimalMatrixAgrees() public {
        (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse) = _deployAxisMatrix();
        (uint256 buyFlat, uint256 sellFlat) = flat.getPriceBand();
        (uint256 buyMixed, uint256 sellMixed) = mixed.getPriceBand();
        (uint256 buyInverse, uint256 sellInverse) = inverse.getPriceBand();

        assertEq(buyFlat, 2000e18, "18/18 band seeds at value0/value1 = 2000, the curve orientation");
        assertEq(sellFlat, buyFlat);
        assertEq(buyMixed, buyFlat, "6/18 band equals the 18/18 twin (no 1e12 raw-axis factor)");
        assertEq(sellMixed, sellFlat);
        assertEq(buyInverse, buyFlat, "18/6 band equals the 18/18 twin (no 1e-12 raw-axis factor)");
        assertEq(sellInverse, sellFlat);
        assertEq(_bandTick(mixed), _bandTick(flat));
        assertEq(_bandTick(inverse), _bandTick(flat));
    }

    function test_getAvailableBorrow_decimalMatrixAgreesOnValueAxis() public {
        (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse) = _deployAxisMatrix();
        int24 tick = _bandTick(flat) + 100;

        (uint256 mixedTick, uint256 mixedRange) = mixed.getAvailableBorrow(tick, true);
        (uint256 flatTick, uint256 flatRange) = flat.getAvailableBorrow(tick, true);
        (uint256 inverseTick, uint256 inverseRange) = inverse.getAvailableBorrow(tick, true);

        assertGt(flatTick, 0, "the gate admits borrows at the same absolute tick on every layout");
        assertApproxEqRel(mixedTick * 1e12, flatTick, 1e15, "6/18 tick capacity equals the 18/18 twin's value");
        assertApproxEqRel(mixedRange * 1e12, flatRange, 1e15, "6/18 range capacity equals the 18/18 twin's value");
        assertApproxEqRel(inverseTick, flatTick, 1e15, "18/6 tick capacity equals the 18/18 twin's value");
        assertApproxEqRel(inverseRange, flatRange, 1e15, "18/6 range capacity equals the 18/18 twin's value");
    }

    function test_borrow_decimalMatrixCollateralAgreesInValue() public {
        (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse) = _deployAxisMatrix();
        int24 tick = _bandTick(flat) + flat.getTickBuffer() + 100;

        LoanInfo memory mixedLoan = _borrowToken0(mixed, 2000e6, tick);
        LoanInfo memory flatLoan = _borrowToken0(flat, 2000e18, tick);
        LoanInfo memory inverseLoan = _borrowToken0(inverse, 2000e18, tick);

        assertGt(flatLoan.collateral, 1e18, "2,000 token0 at +100 ticks needs more than 1 token1");
        assertEq(mixedLoan.collateral, flatLoan.collateral, "6/18 collateral (18-dec token1) equals the 18/18 twin");
        assertApproxEqAbs(
            uint256(inverseLoan.collateral) * 1e12,
            flatLoan.collateral,
            1e12,
            "18/6 collateral (6-dec token1) equals the 18/18 twin on the value axis, up to one raw unit"
        );
    }

    function test_lowPriceToken0_on18_6_isPricedOnTheNormalizedAxis() public {
        IUniPoolPair pair = _deployAxisPair(18, 6, 2_000_000, 20);
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        assertEq(priceBuy, 1e23, "token0 worth 1e-5 token1: 1e5 token0 per token1, not the 1e35 raw ratio");
        assertEq(priceSell, 1e23);

        int24 bandTick = _bandTick(pair);
        assertEq(bandTick, -1158, "inside the tick domain, not the MIN_TICK - 1 sentinel");
        assertGt(bandTick, OnePercentGrid.MIN_TICK);

        int16 buffer = pair.getTickBuffer();
        vm.startPrank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.borrow(_token0LoanParams(2000e18, bandTick + buffer));
        vm.stopPrank();

        LoanInfo memory loan = _borrowToken0(pair, 2000e18, bandTick + buffer + 50);
        assertGt(loan.collateral, 20_000, "collateral exceeds the 1x value (2,000 * 1e-5 token1 = 20,000 raw)");
        assertLt(loan.collateral, 3 * 20_000, "collateral is a small multiple of value, not the 10x floor artefact");
    }

    function _deployCapacityPair(uint8 dec0, uint8 dec1)
        internal
        returns (IUniPoolPair pair, DecimalMockERC20 token0, DecimalMockERC20 token1)
    {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);

        uint128 genesis0 = uint128(2_000_000 * 10 ** dec0);
        uint128 genesis1 = uint128(1000 * 10 ** dec1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
    }

    function test_getAvailableLentOrder_decimalMatrixAgreesOnValueAxis() public {
        (IUniPoolPair mixed,,) = _deployCapacityPair(6, 18);
        (IUniPoolPair flat,,) = _deployCapacityPair(18, 18);
        (IUniPoolPair inverse,,) = _deployCapacityPair(18, 6);

        (uint256 mixedTick, uint256 mixedRange) = mixed.getAvailableLentOrder(760, true);
        (uint256 flatTick, uint256 flatRange) = flat.getAvailableLentOrder(760, true);
        (uint256 inverseTick, uint256 inverseRange) = inverse.getAvailableLentOrder(760, true);

        assertGt(mixedTick, 0, "the gate still admits lent placements");
        assertApproxEqRel(mixedTick * 1e12, flatTick, 1e15, "6/18 tick capacity equals the 18/18 twin's value");
        assertApproxEqRel(mixedRange * 1e12, flatRange, 1e15, "6/18 range capacity equals the 18/18 twin's value");
        assertApproxEqRel(inverseTick, flatTick, 1e15, "18/6 tick capacity equals the 18/18 twin's value");
        assertApproxEqRel(inverseRange, flatRange, 1e15, "18/6 range capacity equals the 18/18 twin's value");
    }

    function test_placeOrder_mixedDecimalWholeBudgetOnOneTickBlocked() public {
        (IUniPoolPair pair, DecimalMockERC20 token0,) = _deployCapacityPair(6, 18);
        (uint256 availTick,) = pair.getAvailableLentOrder(760, true);
        uint128 reserve0 = 2_000_000e6;
        assertLt(availTick, uint256(reserve0) / 25, "per-tick cap binds to a sliver of the side");

        uint128 oversized = uint128(uint256(reserve0) / 4);
        token0.mint(maker, oversized);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, int16(760), oversized, availTick
            )
        );
        pair.placeOrderTracked(true, 760, oversized, true, address(0));
        vm.stopPrank();
    }
}
