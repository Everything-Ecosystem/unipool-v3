// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FeeParams } from "../../../src/UniPoolTypes.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { PIPS, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../../src/libraries/UniPoolPairFees.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract CoveringGrossHarness {
    function trySolveReserveD(CryptoSwapMath.CurveState memory st) external pure returns (uint256, bool) {
        return CryptoSwapMath._trySolveReserveD(st);
    }

    function rateAt(CryptoSwapMath.CurveState memory curve, uint256 i, uint256 amountIn, FeeParams memory fees)
        external
        pure
        returns (uint24)
    {
        return FeesLib._totalSwapFeePips(curve, i, amountIn, fees);
    }

    function fillChargedGross(
        FeesLib.FillFeeSnapshot memory snapshot,
        bool isToken0Out,
        uint256 netUsed,
        uint24 offeredRatePips,
        uint128 amountIn
    ) external pure returns (uint128) {
        return FeesLib.fillChargedGross(snapshot, isToken0Out, netUsed, offeredRatePips, amountIn);
    }

    function getAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) external pure returns (uint128) {
        return FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
    }

    function getAmountOut(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountIn,
        FeeParams memory fees
    ) external pure returns (uint128) {
        return FeesLib.getAmountOut(curve, isToken0Out, amountIn, fees);
    }

    function tryGetAmountIn(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) external view returns (bool ok, uint128 amountIn) {
        try this.getAmountIn(curve, isToken0Out, amountOut, fees) returns (uint128 quoted) {
            return (true, quoted);
        } catch {
            return (false, 0);
        }
    }
}

contract UniPoolPairFeesCoveringGrossTest is Test {
    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;
    uint128 internal constant RESERVE = 1e24;
    uint24 internal constant MID_FEE = 42_500;
    uint24 internal constant OUT_FEE = 200_000;
    uint24 internal constant PROTOCOL_FEE = 7500;
    uint64 internal constant FEE_GAMMA = 2e15;

    CoveringGrossHarness internal harness;
    CryptoSwapMath.CurveState internal curve;
    FeeParams internal fees;

    function setUp() public {
        placePinnedLibraries();
        harness = new CoveringGrossHarness();
        _setCurve(RESERVE, RESERVE);
        fees = FeeParams({
            lpSwapFeePips: MID_FEE,
            lpSwapOutFeePips: OUT_FEE,
            swapFeeGamma: FEE_GAMMA,
            protocolSwapFeePips: PROTOCOL_FEE,
            utilizationFeeMaxPips: 0,
            utilizationStartBps: 0,
            freeReserve0: 0,
            freeReserve1: 0,
            priceBuy: WAD,
            priceSell: WAD
        });
    }

    function _setCurve(uint128 reserve0, uint128 reserve1) internal {
        curve = CryptoSwapMath.CurveState({
            ann: ANN,
            gamma: GAMMA,
            priceScale: WAD,
            d: 0,
            precision0: 1,
            precision1: 1,
            reserve0: reserve0,
            reserve1: reserve1
        });
        (uint256 d, bool ok) = harness.trySolveReserveD(curve);
        assertTrue(ok, "setup: the reserves do not price");
        curve.d = d;
    }

    function _snapshot() internal view returns (FeesLib.FillFeeSnapshot memory snapshot_) {
        snapshot_ = FeesLib.FillFeeSnapshot({ fees: fees, curve: curve });
    }

    function _boundRatePips() internal view returns (uint256 bound_) {
        bound_ = uint256(OUT_FEE) + PROTOCOL_FEE;
    }

    function _upperGross(uint256 net) internal view returns (uint256 upper_) {
        uint256 denominator = PIPS - _boundRatePips();
        upper_ = (net * PIPS + denominator - 1) / denominator;
    }

    function _endRates(uint256 net, uint256 i) internal view returns (uint256 atNet_, uint256 atUpper_) {
        atNet_ = harness.rateAt(curve, i, net, fees);
        atUpper_ = harness.rateAt(curve, i, _upperGross(net), fees);
    }

    function _impliedRatePips(uint256 gross, uint256 net) internal pure returns (uint256 rate_) {
        rate_ = (gross - net) * PIPS / gross;
    }

    function _assertCoversAndChargesTheHigherEndRate(uint256 gross, uint256 net, uint256 i) internal view {
        uint256 resolved = harness.rateAt(curve, i, gross, fees);
        assertGe(gross * (PIPS - resolved) / PIPS, net, "the gross does not net the budget at the rate it resolves to");
        (uint256 atNet, uint256 atUpper) = _endRates(net, i);
        uint256 higher = atNet > atUpper ? atNet : atUpper;
        uint256 implied = _impliedRatePips(gross, net);
        assertLe(implied, higher, "the charge exceeds the higher end rate");
        assertGe(implied + 1, higher, "the charge sits below the higher end rate by more than the ceiling rounding");
    }

    function test_fillChargedGross_worseningPartialFill_chargesTheHigherEndRateNotTheBandMax() public view {
        uint256 net = 5e22;
        uint128 offer = 5e23;
        uint24 offered = harness.rateAt(curve, 1, offer, fees);
        (uint256 atNet, uint256 atUpper) = _endRates(net, 1);
        assertGt(atUpper, atNet, "setup: a token1-in fill on a balanced pool must worsen the balance");
        assertGt(offered, atUpper, "setup: the offer's own rate must sit above the covering interval");

        uint256 gross = harness.fillChargedGross(_snapshot(), true, net, offered, offer);

        _assertCoversAndChargesTheHigherEndRate(gross, net, 1);
        assertLt(_impliedRatePips(gross, net), _boundRatePips(), "the charge reached the band's worst case");
        assertLt(_impliedRatePips(gross, net), offered, "the charge reached the un-paid offer's rate");
    }

    function test_fillChargedGross_improvingPartialFill_chargesTheRateAtTheNet() public {
        _setCurve(RESERVE / 4, RESERVE);
        uint256 net = 5e22;
        uint128 offer = 5e23;
        (uint256 atNet, uint256 atUpper) = _endRates(net, 0);
        assertGe(atNet, atUpper, "setup: a token0-in fill on a token0-short pool must improve the balance");
        uint24 offered = harness.rateAt(curve, 0, offer, fees);

        uint256 gross = harness.fillChargedGross(_snapshot(), false, net, offered, offer);

        _assertCoversAndChargesTheHigherEndRate(gross, net, 0);
    }

    function test_fillChargedGross_staticRate_grossesUpTheOfferedRateOnce() public view {
        FeeParams memory staticFees = fees;
        staticFees.swapFeeGamma = 0;
        FeesLib.FillFeeSnapshot memory snapshot = FeesLib.FillFeeSnapshot({ fees: staticFees, curve: curve });
        uint256 net = 5e22;
        uint24 offered = MID_FEE + PROTOCOL_FEE;

        uint256 gross = harness.fillChargedGross(snapshot, true, net, offered, 5e23);

        uint256 denominator = PIPS - offered;
        assertEq(gross, (net * PIPS + denominator - 1) / denominator, "static rate: one gross-up at the offered rate");
    }

    function test_fillChargedGross_neverExceedsTheOffer() public view {
        uint256 net = 5e22;
        uint128 offer = uint128(net + 1);

        uint256 gross = harness.fillChargedGross(_snapshot(), true, net, harness.rateAt(curve, 1, offer, fees), offer);

        assertEq(gross, offer, "the charge is clamped at the offer");
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_fillChargedGross_coversItsOwnRateOnAnyState(
        uint128 reserve0Seed,
        uint128 reserve1Seed,
        uint96 netSeed,
        uint64 feeGammaSeed,
        bool isToken0Out
    ) public {
        uint128 reserve0 = uint128(bound(uint256(reserve0Seed), 1e21, 1e27));
        uint128 reserve1 = uint128(bound(uint256(reserve1Seed), reserve0 / 50, uint256(reserve0) * 50));
        curve.reserve0 = reserve0;
        curve.reserve1 = reserve1;
        (uint256 d, bool ok) = harness.trySolveReserveD(curve);
        vm.assume(ok);
        curve.d = d;
        fees.swapFeeGamma = uint64(bound(uint256(feeGammaSeed), 1e12, 1e18));
        uint256 i = isToken0Out ? 1 : 0;
        uint256 inReserve = i == 0 ? reserve0 : reserve1;
        uint256 net = bound(uint256(netSeed), 1e15, inReserve / 2);

        uint256 gross = harness.fillChargedGross(_snapshot(), isToken0Out, net, 0, type(uint128).max);

        _assertCoversAndChargesTheHigherEndRate(gross, net, i);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_getAmountIn_neverUnderQuotesTheExactInSwap(
        uint128 reserve0Seed,
        uint128 reserve1Seed,
        uint96 outSeed,
        bool isToken0Out
    ) public {
        uint128 reserve0 = uint128(bound(uint256(reserve0Seed), 1e21, 1e27));
        uint128 reserve1 = uint128(bound(uint256(reserve1Seed), reserve0 / 50, uint256(reserve0) * 50));
        curve.reserve0 = reserve0;
        curve.reserve1 = reserve1;
        (uint256 d, bool ok) = harness.trySolveReserveD(curve);
        vm.assume(ok);
        curve.d = d;
        uint256 outReserve = isToken0Out ? reserve0 : reserve1;
        uint128 amountOut = uint128(bound(uint256(outSeed), 1e15, outReserve / 4));
        (bool quotable, uint128 amountIn) = harness.tryGetAmountIn(curve, isToken0Out, amountOut, fees);
        vm.assume(quotable);

        assertGe(harness.getAmountOut(curve, isToken0Out, amountIn, fees), amountOut, "the quoted input under-delivers");
    }
}
