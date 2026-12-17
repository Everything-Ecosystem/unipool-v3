// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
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
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;

contract UniPoolPairPriceSurfaceDecimalsTest is Test {
    struct PriceState {
        uint256 priceScale;
        uint256 invariantD;
        uint256 priceOracle;
        uint256 lastPrices;
        uint256 virtualPrice;
        uint256 xcpProfit;
        uint256 priceBuy;
        uint256 priceSell;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0110);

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

    function _deployPair(uint8 dec0, uint8 dec1) internal returns (IUniPoolPair pair) {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (DecimalMockERC20 token0, DecimalMockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);
        uint128 genesis0 = uint128(2_000_000 * 10 ** dec0);
        uint128 genesis1 = uint128(1000 * 10 ** dec1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);

        token0.mint(trader, 1e36);
        token1.mint(trader, 1e36);
        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _deployMatrix()
        internal
        returns (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse, IUniPoolPair compact)
    {
        mixed = _deployPair(6, 18);
        flat = _deployPair(18, 18);
        inverse = _deployPair(18, 6);
        compact = _deployPair(8, 8);
    }

    function _priceState(IUniPoolPair pair) internal view returns (PriceState memory state_) {
        (,, state_.priceScale, state_.invariantD,,) = pair.getCurveParams();
        (state_.priceOracle, state_.lastPrices,, state_.xcpProfit, state_.virtualPrice) = pair.getOracleState();
        (state_.priceBuy, state_.priceSell) = pair.getPriceBand();
    }

    function _assertPriceStateEq(PriceState memory probed, PriceState memory expected, string memory label) internal {
        assertEq(probed.priceScale, expected.priceScale, string.concat(label, ": priceScale"));
        assertEq(probed.invariantD, expected.invariantD, string.concat(label, ": invariantD"));
        assertEq(probed.priceOracle, expected.priceOracle, string.concat(label, ": priceOracle"));
        assertEq(probed.lastPrices, expected.lastPrices, string.concat(label, ": lastPrices"));
        assertEq(probed.virtualPrice, expected.virtualPrice, string.concat(label, ": virtualPrice"));
        assertEq(probed.xcpProfit, expected.xcpProfit, string.concat(label, ": xcpProfit"));
        assertEq(probed.priceBuy, expected.priceBuy, string.concat(label, ": priceBuy"));
        assertEq(probed.priceSell, expected.priceSell, string.concat(label, ": priceSell"));
    }

    function _assertPriceStateApproxEq(
        PriceState memory probed,
        PriceState memory expected,
        uint256 maxRelDelta,
        string memory label
    ) internal {
        assertApproxEqRel(probed.priceScale, expected.priceScale, maxRelDelta, string.concat(label, ": priceScale"));
        assertApproxEqRel(probed.invariantD, expected.invariantD, maxRelDelta, string.concat(label, ": invariantD"));
        assertApproxEqRel(probed.priceOracle, expected.priceOracle, maxRelDelta, string.concat(label, ": priceOracle"));
        assertApproxEqRel(probed.lastPrices, expected.lastPrices, maxRelDelta, string.concat(label, ": lastPrices"));
        assertApproxEqRel(
            probed.virtualPrice, expected.virtualPrice, maxRelDelta, string.concat(label, ": virtualPrice")
        );
        assertApproxEqRel(probed.xcpProfit, expected.xcpProfit, maxRelDelta, string.concat(label, ": xcpProfit"));
        assertApproxEqRel(probed.priceBuy, expected.priceBuy, maxRelDelta, string.concat(label, ": priceBuy"));
        assertApproxEqRel(probed.priceSell, expected.priceSell, maxRelDelta, string.concat(label, ": priceSell"));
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

    function _borrowToken0(IUniPoolPair pair, uint128 amountOut) internal returns (LoanInfo memory loan_) {
        (, uint256 priceSell) = pair.getPriceBand();
        int24 tick = pair.calcTickAtPrice(WAD * WAD / priceSell, RAY, RAY, false) + pair.getTickBuffer() + 100;
        vm.prank(trader);
        (LoanId id,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: trader,
                to: trader,
                callbackData: ""
            })
        );
        loan_ = pair.getLoan(id);
    }

    function test_getOracleState_genesisDecimalMatrixIdentical() public {
        (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse, IUniPoolPair compact) = _deployMatrix();
        PriceState memory expected = _priceState(flat);

        assertEq(expected.priceScale, 2000e18, "priceScale = 2,000,000 value0 / 1,000 value1");
        assertEq(expected.lastPrices, 2000e18);
        assertEq(expected.priceOracle, 2000e18);
        assertEq(expected.virtualPrice, WAD);
        assertEq(expected.xcpProfit, WAD);
        assertEq(expected.invariantD, 4_000_000e18, "balanced genesis: D = value0 + value1*priceScale");
        assertEq(expected.priceBuy, 2_000_000e18 * WAD / 1000e18, "band seeds at the whole-token ratio 2000");
        assertEq(expected.priceBuy, expected.priceScale, "the band and priceScale share one orientation");
        assertEq(expected.priceSell, expected.priceBuy);

        _assertPriceStateEq(_priceState(mixed), expected, "6/18");
        _assertPriceStateEq(_priceState(inverse), expected, "18/6");
        _assertPriceStateEq(_priceState(compact), expected, "8/8");
    }

    function test_getOracleState_afterSwapsAndWarpDecimalMatrixAgrees() public {
        (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse, IUniPoolPair compact) = _deployMatrix();

        _swap(mixed, true, 5, 18);
        _swap(flat, true, 5, 18);
        _swap(inverse, true, 5, 6);
        _swap(compact, true, 5, 8);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _swap(mixed, false, 8000, 6);
        _swap(flat, false, 8000, 18);
        _swap(inverse, false, 8000, 18);
        _swap(compact, false, 8000, 8);

        PriceState memory expected = _priceState(flat);
        assertNotEq(expected.priceBuy, 2000e18, "the swaps moved the band off its genesis seed");
        assertGe(expected.priceBuy, expected.priceSell);
        _assertPriceStateApproxEq(_priceState(mixed), expected, 1e9, "6/18");
        _assertPriceStateApproxEq(_priceState(inverse), expected, 1e9, "18/6");
        _assertPriceStateApproxEq(_priceState(compact), expected, 1e9, "8/8");
    }

    function test_borrow_storedTickAndLoanFeeDecimalMatrixAgree() public {
        (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse, IUniPoolPair compact) = _deployMatrix();

        LoanInfo memory flatLoan = _borrowToken0(flat, 2000e18);
        LoanInfo memory mixedLoan = _borrowToken0(mixed, 2000e6);
        LoanInfo memory inverseLoan = _borrowToken0(inverse, 2000e18);
        LoanInfo memory compactLoan = _borrowToken0(compact, 2000e8);

        assertEq(mixedLoan.tick, flatLoan.tick, "6/18 stored loan tick");
        assertEq(inverseLoan.tick, flatLoan.tick, "18/6 stored loan tick");
        assertEq(compactLoan.tick, flatLoan.tick, "8/8 stored loan tick");

        assertApproxEqAbs(
            uint256(compactLoan.collateral) * 1e10, flatLoan.collateral, 1e10, "8/8 collateral on the value axis"
        );

        (, uint256 flatFee) = flat.getAccumulatedProtocolFees();
        (, uint256 mixedFee) = mixed.getAccumulatedProtocolFees();
        (, uint256 inverseFee) = inverse.getAccumulatedProtocolFees();
        (, uint256 compactFee) = compact.getAccumulatedProtocolFees();

        assertEq(flatFee, 1e14, "1 bps of the 1-token1 loan value");
        assertEq(mixedFee, flatFee, "6/18 loan fee (18-dec token1)");
        assertEq(inverseFee * 1e12, flatFee, "18/6 loan fee on the value axis");
        assertEq(compactFee * 1e10, flatFee, "8/8 loan fee on the value axis");
    }

    function test_quoteAmountOut_decimalMatrixAgreesInValue() public {
        (IUniPoolPair mixed, IUniPoolPair flat, IUniPoolPair inverse, IUniPoolPair compact) = _deployMatrix();

        (uint128 flatOut,,,) = flat.quoteAmountOut(true, 1e18);
        (uint128 mixedOut,,,) = mixed.quoteAmountOut(true, 1e18);
        (uint128 inverseOut,,,) = inverse.quoteAmountOut(true, 1e6);
        (uint128 compactOut,,,) = compact.quoteAmountOut(true, 1e8);

        assertGt(flatOut, 1890e18, "1 token1 buys ~1,900 token0 at peg after fees");
        assertApproxEqAbs(uint256(mixedOut) * 1e12, flatOut, 1e12, "6/18 execution value, up to one raw unit");
        assertEq(inverseOut, flatOut, "18/6 token0 output is 18-dec on both");
        assertApproxEqAbs(uint256(compactOut) * 1e10, flatOut, 1e10, "8/8 execution value, up to one raw unit");
    }
}
