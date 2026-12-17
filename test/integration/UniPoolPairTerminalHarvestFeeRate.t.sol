// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm } from "forge-std/Vm.sol";

import { FeeParams, PairCreationConfig, SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairDrainHarness, deployUniPoolPairDrainHarness } from "./UniPoolPairOutOfRatioTerminal.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairTerminalHarvestFeeRateTest is UniPoolPairFillFixture {
    uint24 internal constant MID_LP_PIPS = DefaultPairConfig.LP_SWAP_FEE_PIPS;
    uint24 internal constant OUT_LP_PIPS = 85_000;
    uint64 internal constant FEE_GAMMA = 23e14;
    uint24 internal constant UTIL_MAX_PIPS = 50_000;
    uint24 internal constant PROTOCOL_PIPS = DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
    uint128 internal constant WALL = 100_000e18;
    uint128 internal constant AMOUNT_IN = 10_000e18;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairDrainHarness()));
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        config_.fees.lpSwapOutFeePips = OUT_LP_PIPS;
        config_.fees.swapFeeGamma = FEE_GAMMA;
        config_.fees.utilizationFeeMaxPips = UTIL_MAX_PIPS;
    }

    function _placeWall(bool inputIsToken0, int24 tick) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, WALL);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(inputIsToken0, tick, WALL, false, address(0));
        vm.stopPrank();
    }

    function _liveCurve() internal view returns (CryptoSwapMath.CurveState memory st_) {
        (uint128 r0, uint128 r1,) = IUniPoolPair(address(pair)).getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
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

    function _modelSurcharge(CryptoSwapMath.CurveState memory curve, FeeParams memory fees, bool isToken0Out)
        internal
        pure
        returns (uint256 surchargePips_)
    {
        (uint256 reserve, uint256 free) = isToken0Out
            ? (uint256(curve.reserve0), fees.freeReserve0)
            : (uint256(curve.reserve1), fees.freeReserve1);
        uint256 attributed = reserve > free ? reserve - free : 0;
        uint256 drain = isToken0Out
            ? (uint256(AMOUNT_IN) * fees.priceSell + WAD - 1) / WAD
            : (uint256(AMOUNT_IN) * WAD + fees.priceBuy - 1) / fees.priceBuy;
        uint256 reserveAfter = drain < free ? reserve - drain : attributed;
        uint256 before =
            Availability._utilizationFeePipsAt(attributed, reserve, fees.utilizationStartBps, UTIL_MAX_PIPS);
        uint256 after_ =
            Availability._utilizationFeePipsAt(attributed, reserveAfter, fees.utilizationStartBps, UTIL_MAX_PIPS);
        surchargePips_ = (before + after_ + 1) / 2;
    }

    function _harvest(bool isToken0Out) internal returns (SwapFlowData memory d_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, AMOUNT_IN);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(
            SwapParams({ amountIn: AMOUNT_IN, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                d_ = abi.decode(logs[i].data, (SwapFlowData));
            }
        }
    }

    function _only() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _expectedRate(bool isToken0Out) internal view returns (uint256 lpPips_, uint256 ratePips_) {
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        (,, FeeParams memory fees) = IUniPoolPair(address(pair)).getReservesAndFees();
        uint256 i = isToken0Out ? 1 : 0;
        lpPips_ = CryptoSwapMath._getDynamicFeePips(curve, i, AMOUNT_IN, MID_LP_PIPS, OUT_LP_PIPS, FEE_GAMMA);
        uint256 surcharge = _modelSurcharge(curve, fees, isToken0Out);
        assertEq(surcharge, 0, "a zero out-side reserve has no attributed debt to ramp on");
        ratePips_ = lpPips_ + surcharge + PROTOCOL_PIPS;
        assertEq(FeesLib._totalSwapFeePips(curve, i, AMOUNT_IN, fees), ratePips_, "the resolved rate");
    }

    function _assertHarvestChargesTheResolvedRate(bool isToken0Out) internal {
        (uint256 lpPips, uint256 rate) = _expectedRate(isToken0Out);
        assertGt(lpPips, MID_LP_PIPS, "the dynamic probe prices above the mid");
        assertLt(lpPips, OUT_LP_PIPS, "the probe reads the cached pre-drain invariant, not the out bound");

        (uint128 quoted, uint256 wallOut, uint256 residualNetIn,) =
            IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, AMOUNT_IN);
        assertEq(residualNetIn, 0, "the wall absorbs the whole net budget");
        assertEq(wallOut, quoted, "wall-only quote");

        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        uint256 snap = vm.snapshotState();
        SwapFlowData memory d = _harvest(isToken0Out);
        assertGt(d.amountOut, 0, "the harvest lands");
        assertEq(d.amountOut, quoted, "quoteAmountOut is the harvest to the wei");
        assertEq(d.totalSwapFeePips, rate, "the harvest charges the dynamic probe rate plus the protocol fee");
        assertEq(d.residualOut, 0, "no curve leg");
        (uint256 reserve0After, uint256 reserve1After) = IUniPoolPair(address(pair)).getReserves();
        assertEq(isToken0Out ? reserve0After : reserve1After, 0, "the drained out side is never drawn");
        assertEq(isToken0Out ? reserve1After : reserve0After, isToken0Out ? reserve1 : reserve0, "fee credit withheld");
        vm.revertToState(snap);

        factory.setUtilizationFee(0, DefaultPairConfig.UTILIZATION_KINK_BPS, _only());
        SwapFlowData memory noSurcharge = _harvest(isToken0Out);
        assertEq(noSurcharge.totalSwapFeePips, rate, "the surcharge adds nothing on the drained out side");
        assertEq(noSurcharge.amountOut, d.amountOut, "same harvest with the surcharge off");
        vm.revertToState(snap);

        factory.setDynamicFee(0, 0, _only());
        SwapFlowData memory staticRate = _harvest(isToken0Out);
        assertEq(staticRate.totalSwapFeePips, MID_LP_PIPS + PROTOCOL_PIPS, "the static twin charges the mid");
        assertGt(staticRate.amountOut, d.amountOut, "the dynamic probe charged the harvest more than the mid");
        vm.revertToState(snap);
    }

    function test_swap_token1DrainedHarvestChargesTheDynamicProbeRateWithTheSurchargeOn() public {
        _placeWall(false, _spotTick() + 5);
        UniPoolPairDrainHarness(address(pair)).drainPricingReserve(false);
        _assertHarvestChargesTheResolvedRate(false);
    }

    function test_swap_token0DrainedHarvestChargesTheDynamicProbeRateWithTheSurchargeOn() public {
        _placeWall(true, _spotTick() - 5);
        UniPoolPairDrainHarness(address(pair)).drainPricingReserve(true);
        _assertHarvestChargesTheResolvedRate(true);
    }

    function test_swap_drainedHarvestResolvesTheRateAfterThePreambleWritesTheOutSideDebtOff() public {
        _openToken1Loan(borrower, 60_000e18, 6);
        _placeWall(false, _spotTick() + 5);
        UniPoolPairDrainHarness(address(pair)).drainPricingReserve(false);
        assertGt(IUniPoolPair(address(pair)).getTotalBorrowed1(), 0, "setup: token1 debt on the drained side");

        (, uint256 rate) = _expectedRate(false);
        SwapFlowData memory d = _harvest(false);
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed1(), 0, "the preamble liquidated the drained side's debt");
        assertGt(d.amountOut, 0, "the harvest lands");
        assertEq(d.totalSwapFeePips, rate, "the rate is the one the previewed post-preamble state resolves");
    }

    function test_swap_reverseHarvestAtADrainedInSideRevertsTyped() public {
        _placeWall(false, _spotTick() + 5);
        UniPoolPairDrainHarness(address(pair)).drainPricingReserve(true);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(false, AMOUNT_IN);

        token0.mint(taker, AMOUNT_IN);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: AMOUNT_IN, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }
}
