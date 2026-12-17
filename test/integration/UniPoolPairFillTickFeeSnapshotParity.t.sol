// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, FeeParams, FillTickParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairFillTickFeeSnapshotParityTest is Test {
    uint256 constant RAY = 1e27;
    uint16 constant PENALTY_BPS = 3900;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal filler = address(0xF177);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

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
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        factory.setLiquidationPenaltyBps(PENALTY_BPS, _pairs());
    }

    function _pairs() internal view returns (IUniPoolPair[] memory ps) {
        ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(bool inputIsToken0, uint128 inputAmount, int24 tick, bool wantsLent) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, inputAmount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(inputIsToken0, tick, inputAmount, wantsLent, address(0));
        vm.stopPrank();
    }

    function _fill(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (uint128 out, uint128 used) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(filler, amountIn);
        vm.startPrank(filler);
        tin.approve(address(pair), type(uint256).max);
        (out, used) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: filler })
        );
        vm.stopPrank();
    }

    function _tryBorrow(bool isToken0, uint128 amount, int16 margin) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                isToken0 ? (r1 * 1e18) / r0 : (r0 * 1e18) / r1,
                isToken0
                    ? IUniPoolPair(address(pair)).getInterestMultiplier0()
                    : IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(isToken0),
                isToken0
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        MockERC20 collat = isToken0 ? token1 : token0;
        collat.mint(borrower, 10_000_000e18);
        vm.startPrank(borrower);
        collat.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
        } catch { }
        vm.stopPrank();
    }

    function _borrowLadder(bool isToken0, uint128 chunk, uint256 chunks) internal {
        for (uint256 m; m < chunks; m++) {
            _tryBorrow(isToken0, chunk, int16(uint16(m * 6)));
        }
    }

    function _fees() internal view returns (FeeParams memory f) {
        (,, f) = IUniPoolPair(address(pair)).getReservesAndFees();
    }

    function _free(bool isToken0) internal view returns (uint256) {
        return isToken0 ? _fees().freeReserve0 : _fees().freeReserve1;
    }

    function _surchargePips(bool isToken0Out, uint128 amountIn) internal view returns (uint256) {
        (uint128 r0, uint128 r1, FeeParams memory fees) = IUniPoolPair(address(pair)).getReservesAndFees();
        (,, FeeParams memory off) = IUniPoolPair(address(pair)).getReservesAndFees();
        off.utilizationFeeMaxPips = 0;
        CryptoSwapMath.CurveState memory curve = _curve(r0, r1);
        uint256 i = isToken0Out ? 1 : 0;
        return FeesLib._totalSwapFeePips(curve, i, amountIn, fees) - FeesLib._totalSwapFeePips(curve, i, amountIn, off);
    }

    function _curve(uint128 r0, uint128 r1) internal view returns (CryptoSwapMath.CurveState memory curve_) {
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 d, uint256 p0, uint256 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        curve_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory) {
        return isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _armSurcharge(bool isToken0, uint24 maxPips, uint128 amountIn) internal returns (bool armed) {
        factory.setUtilizationFee(maxPips, 10_000, _pairs());
        armed = _surchargePips(isToken0, amountIn) > 0;
    }

    function _assertWedgeBoth() internal view {
        Ledger memory a = pair.ledger0();
        Ledger memory b = pair.ledger1();
        assertGe((uint256(a.reserveShares) * a.supplyIndex) / RAY + 64, a.pricingReserve, "WEDGE inverted on token0");
        assertGe((uint256(b.reserveShares) * b.supplyIndex) / RAY + 64, b.pricingReserve, "WEDGE inverted on token1");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_dynamicPartialFillMatchesQuoteWhenTheFillMovesTheSurcharge() public {
        int24 tick = _spotTick();
        _place(true, 300_000e18, tick, true);
        _borrowLadder(true, 100_000e18, 15);
        factory.setDynamicFee(50_000, 2e15, _pairs());
        uint128 amountIn = 500_000e18;
        assertTrue(_armSurcharge(true, 50_000, amountIn), "the fill must pay a surcharge");

        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 freeBefore = _free(true);

        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, amountIn);
        (uint128 out, uint128 used) = _fill(true, tick, amountIn);

        assertLt(IUniPoolPair(address(pair)).getSideCap(true), capBefore, "the fill must shrink the side cap");
        assertLt(_free(true), freeBefore, "the fill must deplete the free reserve mid-call");
        assertLt(used, amountIn, "must be a partial fill");
        assertEq(out, 300_000e18, "pinned taker output: the whole lent wall, as its cash cancel pays");
        assertEq(used, 160_116_863_320_418_178_857_158, "pinned charged gross == the pre-sweep-rated charge");
        assertEq(quotedOut, out, "quoteFillTick out == fillTick out");
        assertEq(quotedUsed, used, "quoteFillTick charged gross == fillTick charged gross");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_dynamicPartialFillMatchesQuoteOnTheToken1Side() public {
        int24 tick = _spotTick() + 200;
        _place(false, 150_000e18, tick, true);
        _borrowLadder(false, 75_000e18, 10);
        factory.setDynamicFee(50_000, 2e15, _pairs());
        uint128 amountIn = 5_000_000e18;
        assertTrue(_armSurcharge(false, 50_000, amountIn), "the fill must pay a surcharge");

        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(false);

        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(false, tick, amountIn);
        (uint128 out, uint128 used) = _fill(false, tick, amountIn);

        assertLt(IUniPoolPair(address(pair)).getSideCap(false), capBefore, "the fill must shrink the side cap");
        assertLt(used, amountIn, "must be a partial fill");
        assertEq(quotedOut, out, "quoteFillTick out == fillTick out");
        assertEq(quotedUsed, used, "quoteFillTick charged gross == fillTick charged gross");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_fillTick_dynamicPartialFillMatchesQuoteFillTick(
        uint128 wall,
        uint128 amountIn,
        uint24 outFeePips,
        uint64 swapFeeGamma,
        uint24 utilMaxPips
    ) public {
        wall = uint128(bound(wall, 50_000e18, 400_000e18));
        amountIn = uint128(bound(amountIn, 300_000e18, 5_000_000e18));
        outFeePips = uint24(bound(outFeePips, 42_500, 200_000));
        swapFeeGamma = uint64(bound(swapFeeGamma, 1e13, 1e17));
        utilMaxPips = uint24(bound(utilMaxPips, 100, 100_000));

        int24 tick = _spotTick();
        _place(true, wall, tick, true);
        _borrowLadder(true, 150_000e18, 10);
        factory.setDynamicFee(outFeePips, swapFeeGamma, _pairs());
        vm.assume(_armSurcharge(true, utilMaxPips, amountIn));

        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, amountIn);
        (uint128 out, uint128 used) = _fill(true, tick, amountIn);

        vm.assume(used < amountIn);
        assertEq(quotedOut, out, "quoteFillTick out == fillTick out");
        assertEq(quotedUsed, used, "quoteFillTick charged gross == fillTick charged gross");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_fillTick_staticPartialFillMatchesQuoteFillTick(uint128 wall, uint128 amountIn, uint24 utilMaxPips)
        public
    {
        wall = uint128(bound(wall, 50_000e18, 400_000e18));
        amountIn = uint128(bound(amountIn, 300_000e18, 5_000_000e18));
        utilMaxPips = uint24(bound(utilMaxPips, 100, 100_000));

        int24 tick = _spotTick();
        _place(true, wall, tick, true);
        _borrowLadder(true, 150_000e18, 10);
        vm.assume(_armSurcharge(true, utilMaxPips, amountIn));
        assertEq(_fees().swapFeeGamma, 0, "the default path is static");

        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, amountIn);
        (uint128 out, uint128 used) = _fill(true, tick, amountIn);

        vm.assume(used < amountIn);
        assertEq(quotedOut, out, "quoteFillTick out == fillTick out");
        assertEq(quotedUsed, used, "quoteFillTick charged gross == fillTick charged gross");
        _assertWedgeBoth();
    }

    function test_fillTick_dynamicPartialFillOnANonLentWallLeavesTheSurchargeInputsUntouched() public {
        int24 tick = _spotTick();
        _place(true, 300_000e18, tick, false);
        _borrowLadder(true, 150_000e18, 10);
        factory.setDynamicFee(50_000, 2e15, _pairs());
        uint128 amountIn = 1_500_000e18;
        assertTrue(_armSurcharge(true, 50_000, amountIn), "the fill must pay a surcharge");

        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 freeBefore = _free(true);

        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, amountIn);
        (uint128 out, uint128 used) = _fill(true, tick, amountIn);

        assertEq(IUniPoolPair(address(pair)).getSideCap(true), capBefore, "a non-lent wall leaves the side cap unmoved");
        assertEq(_free(true), freeBefore, "free reserve unmoved");
        assertLt(used, amountIn, "must be a partial fill");
        assertEq(quotedOut, out, "quoteFillTick out == fillTick out");
        assertEq(quotedUsed, used, "quoteFillTick charged gross == fillTick charged gross");
        _assertWedgeBoth();
    }
}
