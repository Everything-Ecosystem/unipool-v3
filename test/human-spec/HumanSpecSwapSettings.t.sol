// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    ExecBucket,
    FeeParams,
    FlipCell,
    OrderValue,
    PairCreationConfig,
    PairToken,
    SwapFlowData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_FEE_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS, BPS_TO_PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { HumanSpecSwapFixture } from "./HumanSpecSwap.t.sol";

abstract contract HumanSpecSwapSettingsFixture is HumanSpecSwapFixture {
    uint256 internal constant FEE_CASES = 8;
    uint256 internal constant KEY_FEE_CASES = 4;
    uint256 internal constant DYNAMIC_CASES = 4;
    uint256 internal constant DRAWS = 48;
    uint16 internal constant UNCHANGED = type(uint16).max;

    function _baseCase() internal pure returns (Settings memory c_) {
        c_.on = true;
        c_.lp = DefaultPairConfig.LP_SWAP_FEE_PIPS;
        c_.protocol = DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        c_.utilizationKink = DefaultPairConfig.UTILIZATION_KINK_BPS;
    }

    function _feeCase(uint256 k) internal pure returns (Settings memory c_) {
        c_ = _baseCase();
        uint24 one = uint24(ONE_PIPS);
        uint24 top = uint24(_feeEnvelope());
        uint24 floor = FactoryConstants.MIN_LP_SWAP_FEE_PIPS;
        if (k == 1) (c_.makerLent, c_.makerNonLent) = (100_000, 900_000);
        if (k == 2) (c_.makerLent, c_.makerNonLent) = (900_000, 100_000);
        if (k == 3) (c_.makerLent, c_.makerNonLent) = (200_000, 900_000);
        if (k == 4) (c_.makerLent, c_.makerNonLent) = (one, one);
        if (k == 5) (c_.lp, c_.protocol, c_.makerLent, c_.makerNonLent) = (floor, 0, one, one);
        if (k == 6) (c_.lp, c_.protocol, c_.makerLent, c_.makerNonLent) = (floor, top - floor, 100_000, 900_000);
        if (k == 7) (c_.lp, c_.protocol, c_.makerLent, c_.makerNonLent) = (top, 0, one, 0);
        c_.afterOrders = k % 2 == 1;
    }

    function _keyFeeCase(uint256 k) internal pure returns (Settings memory c_) {
        uint256[KEY_FEE_CASES] memory picks = [uint256(2), 5, 6, 7];
        c_ = _feeCase(picks[k]);
        c_.afterOrders = k % 2 == 0;
    }

    function _dynamicCase(uint256 k) internal pure returns (Settings memory c_) {
        c_ = _baseCase();
        uint24 one = uint24(ONE_PIPS);
        uint24 top = uint24(_feeEnvelope());
        (c_.makerLent, c_.makerNonLent) = (100_000, 900_000);
        (c_.outFee, c_.feeGamma) = (140_000, 23e14);
        if (k == 1) {
            (c_.lp, c_.protocol, c_.outFee, c_.feeGamma) = (FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, top, 1);
            (c_.makerLent, c_.makerNonLent) = (one, one);
        }
        if (k == 2) {
            (c_.outFee, c_.feeGamma) = (top - c_.protocol, uint64(MAX_FEE_GAMMA));
            (c_.makerLent, c_.makerNonLent) = (900_000, 100_000);
        }
        if (k == 3) {
            (c_.lp, c_.protocol, c_.outFee, c_.feeGamma) = (100_000, 100_000, 100_000, 5e17);
            (c_.makerLent, c_.makerNonLent) = (0, one);
        }
        c_.afterOrders = k % 2 == 1;
    }

    function _drawDynamic(uint256 seed) internal pure returns (Settings memory c_) {
        c_ = _drawSettings(seed);
        if (c_.feeGamma != 0) return c_;
        c_.outFee = uint24(_edge(_mix(seed, 6), c_.lp, _feeEnvelope() - c_.protocol - c_.utilizationMax));
        c_.feeGamma = uint64(_drawGamma(_mix(seed, 7)));
    }

    function _dynamicSurplusAtSettings(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        if (settings.feeGamma == 0) return false;
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        {
            (bool placedPlain,) = _placeStrict(maker, isToken0Out, wall, _tickAway(isToken0Out, 2), false);
            if (!placedPlain) return false;
        }
        (bool placedLent,) = _placeStrict(maker2, isToken0Out, wall, _tickAway(isToken0Out, 2), true);
        _ordersPlaced();
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, placedLent ? 2 * uint256(wall) : uint256(wall));
        if (!found) return false;
        if (_pastTheCurveWithTheDynamicFeeOff(isToken0Out, amountIn)) return false;
        ran_ = _dynamicOnAgainstOff(isToken0Out, amountIn, what) != 0 || settings.outFee == settings.lp;
    }

    function _pastTheCurveWithTheDynamicFeeOff(bool isToken0Out, uint128 amountIn) internal returns (bool past_) {
        uint256 snap = vm.snapshotState();
        factory.setDynamicFee(0, 0, _pairList());
        try _p().quoteAmountOut(isToken0Out, amountIn) returns (uint128, uint256, uint256, uint256) { }
        catch (bytes memory reason) {
            past_ = bytes4(reason) == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _dynamicOnAgainstOff(bool isToken0Out, uint128 amountIn, string memory what)
        internal
        returns (uint256 surchargePips_)
    {
        uint256 snap = vm.snapshotState();
        Flow memory on = _swapFlowNoWorseThanTheCurve(isToken0Out, amountIn, string.concat(what, ", dynamic fee on"));
        _assertFeeRates(on.d, what);
        vm.revertToStateAndDelete(snap);
        factory.setDynamicFee(0, 0, _pairList());
        Flow memory off = _swapFlow(isToken0Out, amountIn, string.concat(what, ", dynamic fee off"));
        _assertFeeRates(off.d, what);
        surchargePips_ = _assertTheSurplusWentToThePool(on, off, what);
    }

    struct FeeGap {
        uint256 base;
        uint256 top;
        uint256[4] bySize;
        uint256[3] byStart;
    }

    function _dynamicFeeRow(uint256 k) internal pure returns (Settings memory c_) {
        c_ = _baseCase();
        uint24 top = uint24(_feeEnvelope()) - c_.protocol;
        (c_.outFee, c_.feeGamma) = (140_000, 23e14);
        if (k == 1) (c_.outFee, c_.feeGamma) = (top, uint64(MAX_FEE_GAMMA));
        if (k == 2) (c_.outFee, c_.feeGamma) = (top, 1);
        if (k == 3) {
            (c_.lp, c_.protocol, c_.outFee) = (FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, uint24(_feeEnvelope()));
        }
        if (k == 4) c_.outFee = c_.lp;
    }

    function _feeRateOf(bool isToken0Out, uint256 amountIn) internal returns (bool ok_, uint256 pips_) {
        if (amountIn == 0 || amountIn > type(uint128).max) return (false, 0);
        uint256 snap = vm.snapshotState();
        (Run memory u, Vm.Log[] memory logs) = _swapRunLogged(isToken0Out, uint128(amountIn), 0, false, 0);
        if (u.ok) (ok_, pips_) = (true, _decode(logs).d.totalSwapFeePips);
        vm.revertToStateAndDelete(snap);
    }

    function _priceScale() internal view returns (uint256 scale_) {
        (,, scale_,,,) = _p().getCurveParams();
    }

    function _openAtThePeg(Shape memory s, Settings memory c) internal returns (bool ok_) {
        settings = c;
        _openShape(s);
        _applySettings();
        (, uint64 step, uint64 time) = _p().getRepegParams();
        factory.setRepegParams(uint64(1e18 - 1), step, time, _pairList());
        uint256 scale = _priceScale();
        uint256 spot = pair.spotWad();
        if (spot != scale) {
            (bool found, uint256 amountIn) = _amountToReach(spot > scale, scale);
            if (!found || !_otherSwap(uint128(amountIn), spot > scale)) return false;
        }
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
        ok_ = true;
    }

    function _feeAlongTheGap(Shape memory s, bool isToken0Out, Settings memory c)
        internal
        returns (bool ran_, FeeGap memory g_)
    {
        if (!_openAtThePeg(s, c)) return (false, g_);
        string memory what = _label(s, isToken0Out);
        {
            (uint24 mid, uint24 protocol,) = _p().getFeesPips();
            (uint24 out,) = _p().getDynamicFeeParams();
            (g_.base, g_.top) = (uint256(mid) + protocol, uint256(out) + protocol);
        }
        uint256 reserveIn = _reserveIn(isToken0Out);
        uint256[4] memory sizes = [reserveIn / 100_000, reserveIn / 1000, reserveIn / 100, reserveIn / 20];
        for (uint256 k; k < 4; ++k) {
            bool ok;
            (ok, g_.bySize[k]) = _feeRateOf(isToken0Out, sizes[k]);
            if (!ok) return (false, g_);
            assertGe(g_.bySize[k], g_.base, string.concat(what, ": the fee is never under its base"));
            assertLe(g_.bySize[k], g_.top, string.concat(what, ": the fee is never over its maximum"));
            if (k != 0) {
                assertGe(
                    g_.bySize[k], g_.bySize[k - 1], string.concat(what, ": a bigger swap from the peg pays no lower")
                );
            }
        }
        g_.byStart[0] = g_.bySize[0];
        uint256[2] memory pushes = [reserveIn / 100, reserveIn / 20];
        for (uint256 p; p < 2; ++p) {
            uint256 snap = vm.snapshotState();
            bool ok = _otherSwap(uint128(pushes[p]), isToken0Out);
            if (ok) (ok, g_.byStart[p + 1]) = _feeRateOf(isToken0Out, sizes[0]);
            vm.revertToStateAndDelete(snap);
            if (!ok) return (false, g_);
            assertGe(
                g_.byStart[p + 1],
                g_.byStart[p],
                string.concat(what, ": further from the peg, the same small swap pays no lower")
            );
            assertLe(g_.byStart[p + 1], g_.top, string.concat(what, ": the fee is never over its maximum"));
        }
        _check(what);
        ran_ = true;
    }

    function _setUtilizationFee(uint24 maxPips, uint16 kink) internal {
        IUniPoolPair[] memory pairs = _pairList();
        (uint24 lpPips, uint24 protocolPips,) = _p().getFeesPips();
        if (uint256(lpPips) + protocolPips + maxPips >= uint256(_p().getLiquidationPenaltyBps()) * BPS_TO_PIPS) {
            factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, pairs);
        }
        factory.setUtilizationFee(maxPips, kink, pairs);
    }

    function _utilizationShape(uint256 curve) internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: curve, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }

    function _overtakenOrderAndHeavyBorrow(bool isToken0Out) internal returns (bool ok_) {
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placedPlain,) = _placeStrict(maker, isToken0Out, _wallSize(isToken0Out), tick, false);
        if (!placedPlain) return false;
        if (!_pushPast(isToken0Out, isToken0Out ? tick - 1 : tick + 1)) return false;
        uint256 limit = _p().getBorrowLimitBps();
        ok_ = _borrowHeavily(isToken0Out, limit - 100) + 2000 >= limit;
    }

    function _amountPastTheOrder(bool isToken0Out) internal view returns (bool found_, uint128 amountIn_) {
        (found_, amountIn_) = _amountForWallOut(isToken0Out, _wallSize(isToken0Out));
        if (!found_) return (false, 0);
        uint128 deeper = amountIn_ + uint128(_reserveIn(isToken0Out) / 40);
        (bool quoted,) = _quotedOut(isToken0Out, deeper);
        if (quoted) amountIn_ = deeper;
    }

    function _surchargeOnAgainstOff(bool isToken0Out, uint128 amountIn, string memory what)
        internal
        returns (uint256 surchargePips_)
    {
        uint256 snap = vm.snapshotState();
        Flow memory on = _swapFlow(isToken0Out, amountIn, string.concat(what, ", surcharge on"));
        _assertFeeRates(on.d, what);
        vm.revertToStateAndDelete(snap);
        (, uint16 kink) = _p().getUtilizationFee();
        factory.setUtilizationFee(0, kink, _pairList());
        Flow memory off = _swapFlow(isToken0Out, amountIn, string.concat(what, ", surcharge off"));
        surchargePips_ = _assertTheSurplusWentToThePool(on, off, what);
    }

    function _utilizationSurplusAt(Shape memory s, bool isToken0Out, uint24 maxPips, uint16 kink, uint16 limitAfter)
        internal
        returns (bool reached_, uint256 surchargePips_)
    {
        _openShape(s);
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        if (!_overtakenOrderAndHeavyBorrow(isToken0Out)) return (false, 0);
        _setUtilizationFee(maxPips, kink);
        if (limitAfter != UNCHANGED) factory.setBorrowLimitBps(limitAfter, _pairList());
        (bool found, uint128 amountIn) = _amountPastTheOrder(isToken0Out);
        if (!found) return (false, 0);
        surchargePips_ = _surchargeOnAgainstOff(isToken0Out, amountIn, _label(s, isToken0Out));
        assertLe(surchargePips_, maxPips, "the surcharge never passes its maximum");
        reached_ = true;
    }

    function _placeLentFarFromThePrice(bool isToken0Out) internal returns (bool placed_) {
        uint128 wall = _wallSize(isToken0Out);
        (placed_,) = _placeStrict(maker2, isToken0Out, 10 * wall, _tickAway(isToken0Out, 30), true);
        if (!placed_) (placed_,) = _placeStrict(maker2, isToken0Out, wall, _tickAway(isToken0Out, 30), true);
        if (!placed_) (placed_,) = _placeStrict(maker2, isToken0Out, wall, _tickAway(isToken0Out, 20), true);
    }

    function _utilizationSurplusWithLentEscrowAt(
        Shape memory s,
        bool isToken0Out,
        uint16 lendBorrowAfter,
        uint32 lendFactorAfter
    ) internal returns (bool reached_, uint256 surchargePips_) {
        _openShape(s);
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        if (!_placeLentFarFromThePrice(isToken0Out)) return (false, 0);
        if (!_overtakenOrderAndHeavyBorrow(isToken0Out)) return (false, 0);
        _setUtilizationFee(90_000, uint16(BPS));
        _setBorrowable(isToken0Out, UNCHANGED, lendBorrowAfter, lendFactorAfter);
        (bool found, uint128 amountIn) = _amountPastTheOrder(isToken0Out);
        if (!found) return (false, 0);
        surchargePips_ = _surchargeOnAgainstOff(isToken0Out, amountIn, _label(s, isToken0Out));
        assertLe(surchargePips_, 90_000, "the surcharge never passes its maximum");
        reached_ = true;
    }

    function _tickFillEqualsSwapUnderTheSurcharge(Shape memory s, bool isToken0Out, uint24 maxPips, uint16 limitAfter)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _openShape(s);
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        uint128 size = 3 * _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        (bool placed, uint256 id) = _placeStrict(maker, isToken0Out, size, tick, false);
        if (!placed) return false;
        if (!_pushPast(isToken0Out, isToken0Out ? tick - 1 : tick + 1)) return false;
        {
            uint256 limit = _p().getBorrowLimitBps();
            if (_borrowHeavily(isToken0Out, limit - 100) + 2000 < limit) return false;
        }
        _setUtilizationFee(maxPips, uint16(BPS));
        if (limitAfter != UNCHANGED) factory.setBorrowLimitBps(limitAfter, _pairList());
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, size - size / 20);
        if (!found) return false;
        ran_ = _assertTickFillBooksTheSwap(isToken0Out, tick, amountIn, id, what);
    }

    function _assertTickFillBooksTheSwap(bool isToken0Out, int24 tick, uint128 amountIn, uint256 id, string memory what)
        internal
        returns (bool surcharged_)
    {
        {
            (,, uint256 residualNetIn,) = _p().quoteAmountOut(isToken0Out, amountIn);
            if (residualNetIn != 0) return false;
        }
        TickProbe memory probe =
            TickProbe({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, plainId: id, lentId: 0 });
        (, SwapFlowData memory swapped) = _assertATickFillBooksTheSwap(probe, what);
        (uint24 lpPips, uint24 protocolPips,) = _p().getFeesPips();
        uint256 surcharge = uint256(swapped.totalSwapFeePips) - lpPips - protocolPips;
        if (surcharge != 0) console2.log("SURCHARGED-TICK-FILL|surcharge in pips", surcharge, what);
        surcharged_ = surcharge != 0;
    }

    function _setFillTicks(uint16 minTicks, uint16 maxTicks) internal {
        factory.setFillTicks(minTicks, maxTicks, _pairList());
        (uint16 lo, uint16 hi) = _p().getFillTicks();
        assertEq(lo, minTicks, "the pair reads the new minimum of ticks");
        assertEq(hi, maxTicks, "the pair reads the new maximum of ticks");
    }

    function _everyCapQuotes(bool isToken0Out, uint128 amountIn) internal view returns (bool quotes_) {
        uint16[6] memory caps = [uint16(0), 1, 2, 4, 64, type(uint16).max];
        for (uint256 i; i < caps.length; ++i) {
            try _p().quoteAmountOut(isToken0Out, amountIn, caps[i]) returns (uint128, uint256, uint256, uint256) { }
            catch {
                return false;
            }
        }
        (quotes_,) = _quotedOut(isToken0Out, amountIn);
    }

    function _tickLimitsAt(Shape memory s, bool isToken0Out, uint16 minTicks, uint16 maxTicks)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _walls(5, UNITS, isToken0Out, false);
        _ordersPlaced();
        uint128 wall = _wallSize(isToken0Out);
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, 4 * uint256(wall) + wall / 2);
        if (!found) return false;
        (, uint256 unlimited,,) = _p().quoteAmountOut(isToken0Out, amountIn);
        _setFillTicks(minTicks, maxTicks);
        if (!_everyCapQuotes(isToken0Out, amountIn)) return false;
        {
            (, uint256 wallOut,,) = _p().quoteAmountOut(isToken0Out, amountIn);
            assertEq(
                wallOut,
                maxTicks >= 5 ? unlimited : uint256(maxTicks) * wall,
                string.concat(what, ": a plain swap fills up to the pair's maximum of ticks")
            );
        }
        ran_ = _assertCapsAreClampedToThePairBounds(isToken0Out, amountIn, what);
    }

    function _sixtyFourTicksAtMost(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _walls(66, 100, isToken0Out, false);
        _ordersPlaced();
        uint256 wall = 100 * _unit(isToken0Out);
        {
            (uint16 minTicks, uint16 maxTicks) = _p().getFillTicks();
            assertEq(minTicks, 0, string.concat(what, ": the fixture leaves the minimum of ticks at zero"));
            assertEq(
                maxTicks, PairConstants.HARD_MAX_FILL_TICKS, string.concat(what, ": the fixture sets the hard maximum")
            );
        }
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, 64 * wall);
        if (!found) return false;
        amountIn += amountIn / 2;
        {
            (bool ok, uint256 wallOut) = _quotedWallOut(isToken0Out, amountIn);
            if (!ok) return false;
            assertEq(wallOut, 64 * wall, string.concat(what, ": a larger swap still fills sixty-four ticks, no more"));
        }
        Flow memory f = _swapFlow(isToken0Out, amountIn, what);
        assertEq(f.d.wallOut, 64 * wall, string.concat(what, ": the swap fills sixty-four ticks of orders"));
        assertEq(f.fills, 64, string.concat(what, ": sixty-four fills"));
        assertEq(_value(orderIds[64]).principal, wall, string.concat(what, ": the sixty-fifth order rests whole"));
        assertEq(_value(orderIds[65]).principal, wall, string.concat(what, ": the sixty-sixth order rests whole"));
        ran_ = isToken0Out
            ? pair.spotWad() < TickMath._calcPriceAtTick(wallTicks[64], grid)
            : pair.spotWad() > TickMath._calcPriceAtTick(wallTicks[64], grid);
    }

    function _minimumOf(bool isToken0) internal view returns (uint128 minimum_) {
        (uint128 m0, uint128 m1) = _p().getMinTokenAmounts();
        minimum_ = isToken0 ? m0 : m1;
    }

    function _minimumFloor(bool isToken0) internal view returns (uint128 floor_) {
        uint256 precision = uint256(10) ** (18 - (isToken0 ? token0 : token1).decimals());
        uint256 valueFloor = (uint256(FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR) + precision - 1) / precision;
        floor_ = uint128(FixedPointMathLib.max(valueFloor, uint256(FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS)));
    }

    function _drawMinimum(uint256 seed, bool isToken0, uint256 top) internal view returns (uint128 minimum_) {
        uint256 floor = _minimumFloor(isToken0);
        uint256 mode = seed % 4;
        if (mode == 0) return uint128(floor);
        if (mode == 1) return uint128(top);
        if (mode == 2) return uint128(floor + (seed >> 8) % (top - floor + 1));
        uint256 scaled = floor * 10 ** ((seed >> 8) % 24);
        minimum_ = uint128(scaled > top ? top : scaled);
    }

    function _minimumCase(bool isToken0, uint256 k) internal view returns (uint128 minimum_) {
        uint128 wall = _wallSize(isToken0);
        if (k == 0) return _minimumFloor(isToken0);
        if (k == 1) return _minimumOf(isToken0);
        if (k == 2) return wall / 4;
        if (k == 3) return 2 * wall;
        if (k == 4) return 5 * wall;
        minimum_ = type(uint128).max;
    }

    function _setMinimum(bool isToken0, uint256 minimumCase, uint256 seed) internal returns (uint128 minimum_) {
        minimum_ = minimumCase < 6
            ? _minimumCase(isToken0, minimumCase)
            : _drawMinimum(seed, isToken0, 5 * uint256(_wallSize(isToken0)));
        factory.setMinTokenAmount(isToken0, minimum_, _pairList());
        assertEq(_minimumOf(isToken0), minimum_, "the pair reads the new minimum");
    }

    function _placeOneAndThree(bool isToken0Out) internal returns (bool placed_, uint256 idA_, uint256 idB_) {
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        bool placedA;
        bool placedB;
        (placedA, idA_) = _placeStrict(maker, isToken0Out, wall, tick, false);
        (placedB, idB_) = _placeStrict(maker2, isToken0Out, 3 * wall, tick, false);
        placed_ = placedA && placedB;
    }

    function _placeLentThenPlain(bool isToken0Out) internal returns (bool placed_, uint256 lentId_, uint256 plainId_) {
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 2);
        bool placedLent;
        bool placedPlain;
        (placedLent, lentId_) = _placeStrict(maker2, isToken0Out, wall, tick, true);
        (placedPlain, plainId_) = _placeStrict(maker, isToken0Out, wall, tick, false);
        placed_ = placedLent && placedPlain;
    }

    function _proRataUnderAMinimum(Shape memory s, bool isToken0Out, uint256 minimumCase, uint256 seed, uint256 bps)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _open(s);
        (bool placed, uint256 idA, uint256 idB) = _placeOneAndThree(isToken0Out);
        if (!placed) return false;
        _ordersPlaced();
        uint128 minimum = _setMinimum(isToken0Out, minimumCase, seed);
        {
            uint256 target = 4 * uint256(_wallSize(isToken0Out)) * bps / BPS + 1;
            (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, target);
            if (!found) return false;
            _swapOrFail(isToken0Out, amountIn, string.concat(what, ", part of the tick"));
        }
        _assertTheTickRestsInProportion(idA, idB, minimum, what);
        ran_ = true;
    }

    function _assertTheTickRestsInProportion(uint256 idA, uint256 idB, uint128 minimum, string memory what)
        internal
        view
    {
        OrderValue memory a = _value(idA);
        OrderValue memory b = _value(idB);
        uint256 rest = a.principal + b.principal;
        assertTrue(
            rest == 0 || rest + 6 >= minimum,
            string.concat(what, ": what rests on the tick is nothing or at least the minimum")
        );
        assertEq(a.closed, b.closed, string.concat(what, ": both orders are finished, or neither"));
        assertApproxEqAbs(
            a.principal * 3,
            b.principal,
            8 + b.principal / 1e10,
            string.concat(what, ": both orders rest in proportion to their size")
        );
        assertApproxEqAbs(
            a.fixedOutput * 3,
            b.fixedOutput,
            8 + b.fixedOutput / 1e10,
            string.concat(what, ": both orders earn in proportion to their size")
        );
    }

    function _takeFromTheTick(bool isToken0Out, uint256 target, bool byTickFill, string memory what)
        internal
        returns (bool taken_)
    {
        int24 tick = _tickAway(isToken0Out, 2);
        if (byTickFill) {
            (bool found, uint128 amountIn) = _amountForTickOut(isToken0Out, tick, target);
            if (!found) return false;
            _fillFlow(isToken0Out, tick, amountIn, string.concat(what, ", tick fill"));
        } else {
            (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, target);
            if (!found) return false;
            _swapOrFail(isToken0Out, amountIn, string.concat(what, ", swap"));
        }
        taken_ = true;
    }

    function _yieldStartsOnceTheOthersAreAtTheMinimum(
        Shape memory s,
        bool isToken0Out,
        uint256 minimumCase,
        uint256 seed,
        uint256 bps,
        bool byTickFill
    ) internal returns (bool yieldFilled_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        (bool placed, uint256 lentId, uint256 plainId) = _placeLentThenPlain(isToken0Out);
        if (!placed) return false;
        _ordersPlaced();
        uint128 minimum = _setMinimum(isToken0Out, minimumCase, seed);
        if (!_takeFromTheTick(isToken0Out, 2 * uint256(_wallSize(isToken0Out)) * bps / BPS + 1, byTickFill, what)) {
            return false;
        }
        yieldFilled_ = _assertYieldWaitedForTheMinimum(plainId, lentId, minimum, _wallSize(isToken0Out), what);
    }

    function _assertYieldWaitedForTheMinimum(
        uint256 plainId,
        uint256 lentId,
        uint128 minimum,
        uint128 wall,
        string memory what
    ) internal view returns (bool yieldFilled_) {
        OrderValue memory plain = _value(plainId);
        OrderValue memory lent = _value(lentId);
        assertTrue(
            plain.closed || plain.principal == wall || plain.principal + 4 >= minimum,
            string.concat(what, ": the order without yield is finished, untouched, or rests at the minimum or more")
        );
        yieldFilled_ = lent.yieldOutput != 0;
        if (!yieldFilled_) return false;
        assertTrue(
            plain.closed || plain.principal <= uint256(minimum) + 4,
            string.concat(what, ": the order with yield starts only once the other is down to the minimum")
        );
        if (!plain.closed) {
            console2.log("ALSO|yield started, token still resting without yield, minimum", plain.principal, minimum);
            console2.log(string.concat("ALSO|yield started before the order without yield was finished|", what));
        }
    }

    function _tickFillOfAnOrderUnderTheMinimum(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 4);
        (bool placed, uint256 id) = _placeStrict(maker, isToken0Out, wall, tick, false);
        if (!placed) return false;
        _ordersPlaced();
        (bool found, uint128 amountIn) = _amountForTickOut(isToken0Out, tick, wall / 2);
        if (!found) return false;
        factory.setMinTokenAmount(isToken0Out, 2 * wall, _pairList());
        {
            (bool quoted,,) = _quotedFill(isToken0Out, tick, amountIn);
            (Run memory r,,) = _fillRun(isToken0Out, tick, amountIn);
            assertFalse(quoted, string.concat(what, ": the quote refuses part of an order under the minimum"));
            assertFalse(r.ok, string.concat(what, ": a tick fill of part of an order under the minimum is refused"));
            assertEq(
                bytes4(r.ret),
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                string.concat(what, ": it is refused because nothing fills")
            );
            assertEq(_value(id).principal, wall, string.concat(what, ": the order rests whole"));
        }
        (found, amountIn) = _amountForTickOut(isToken0Out, tick, wall);
        if (!found) return false;
        _fillFlow(isToken0Out, tick, amountIn, string.concat(what, ", the whole order"));
        assertTrue(_value(id).closed, string.concat(what, ": the same order still fills whole"));
        ran_ = true;
    }

    function _oversizedTickFillPaysForWhatItTakes(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        uint128 wall = _wallSize(isToken0Out);
        int24 tick = _tickAway(isToken0Out, 4);
        {
            (bool placed,) = _placeStrict(maker, isToken0Out, wall, tick, false);
            if (!placed) return false;
        }
        _ordersPlaced();
        (bool found, uint128 amountIn) = _amountForTickOut(isToken0Out, tick, wall);
        if (!found) return false;
        uint256 snap = vm.snapshotState();
        uint128 used;
        uint256 paidInFee;
        {
            Run memory r;
            Flow memory f;
            (r, f, used) = _fillFlow(isToken0Out, tick, 3 * amountIn, string.concat(what, ", oversized tick fill"));
            assertEq(r.out, wall, string.concat(what, ": an oversized offer takes the whole order, no more"));
            assertLt(used, 3 * uint256(amountIn), string.concat(what, ": it is charged less than it offered"));
            paidInFee = used - f.each[0].makerOutput;
        }
        vm.revertToStateAndDelete(snap);
        ran_ = _assertChargedLikeASwapOfWhatItPaid(isToken0Out, used, paidInFee, _crumb(isToken0Out, tick), what);
    }

    function _assertChargedLikeASwapOfWhatItPaid(
        bool isToken0Out,
        uint128 used,
        uint256 paidInFee,
        uint256 crumb,
        string memory what
    ) internal returns (bool ran_) {
        (bool quoted,) = _quotedOut(isToken0Out, used);
        if (!quoted) return false;
        Flow memory sameSize = _swapFlow(isToken0Out, used, string.concat(what, ", swap of what the fill paid"));
        uint256 swapFee = uint256(used) * sameSize.d.totalSwapFeePips / ONE_PIPS;
        assertGe(
            paidInFee + crumb + 2, swapFee, string.concat(what, ": the filler pays at least the fee of such a swap")
        );
        (, uint64 feeGamma) = _p().getDynamicFeeParams();
        (uint24 utilizationPips,) = _p().getUtilizationFee();
        if (feeGamma == 0 && utilizationPips == 0) {
            assertLe(
                paidInFee, swapFee + crumb + 2, string.concat(what, ": with a fixed fee the filler pays exactly that")
            );
        } else if (paidInFee > swapFee + crumb + 2) {
            (uint24 outPips,) = _p().getDynamicFeeParams();
            uint256 abovePips = (paidInFee - swapFee) * ONE_PIPS / used;
            console2.log(
                "OVERSIZED|fee ceiling, gamma, fee paid above a swap of the same amount in pips",
                outPips,
                feeGamma,
                abovePips
            );
            console2.log(string.concat("OVERSIZED|", what));
        }
        ran_ = true;
    }

    function _anchor(bool isToken0Out) internal view returns (uint256 anchor_) {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        anchor_ = isToken0Out ? buy : sell;
    }

    function _bandGap(bool isToken0Out) internal view returns (uint256 gap_) {
        uint256 spot = pair.spotWad();
        uint256 anchor = _anchor(isToken0Out);
        gap_ = anchor > spot ? anchor - spot : spot - anchor;
    }

    function _bandClosesAtItsSpeed(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _ordersPlaced();
        uint64 decay = _p().getPriceDecay();
        if (settings.priceDecay != 0) {
            assertEq(decay, settings.priceDecay, string.concat(what, ": the pair reads the new band speed"));
        }
        _nextBlock(decay + 1);
        pair.updateState();
        uint256 spotBefore = pair.spotWad();
        if (!_curveOnlySwap(uint128(_reserveIn(isToken0Out) / 40), isToken0Out)) return false;
        uint256 gapAtOnce = _bandGap(isToken0Out);
        if (gapAtOnce * 1e5 < spotBefore) return false;
        assertApproxEqRel(
            _anchor(isToken0Out), spotBefore, 1e9, string.concat(what, ": the band keeps the price before the swap")
        );
        if (decay >= 4) _assertTheBandComesPartOfTheWay(isToken0Out, decay, gapAtOnce, what);
        _nextBlock(decay);
        pair.updateState();
        assertLe(
            _bandGap(isToken0Out) * 1e9,
            pair.spotWad(),
            string.concat(what, ": a whole band time with no transaction brings the band back on the spot")
        );
        ran_ = true;
    }

    function _assertTheBandComesPartOfTheWay(bool isToken0Out, uint64 decay, uint256 gapAtOnce, string memory what)
        internal
    {
        _nextBlock(decay / 2);
        pair.updateState();
        uint256 halfWay = _bandGap(isToken0Out);
        assertLt(halfWay, gapAtOnce, string.concat(what, ": half way through, the band has come part of the way"));
        assertGt(halfWay, gapAtOnce / 4, string.concat(what, ": half way through, the band is not back yet"));
        _nextBlock(decay - decay / 2);
        pair.updateState();
        uint256 afterItsTime = _bandGap(isToken0Out);
        assertLe(afterItsTime, halfWay, string.concat(what, ": the band never moves away from the spot"));
        console2.log("BAND|band time", decay, "|gap left after it, one transaction half way, in bps of the first gap");
        console2.log("BAND|", afterItsTime * BPS / gapAtOnce, what);
    }

    function _bandFollowsANewSpeedAtOnce(Shape memory s, bool isToken0Out, uint64 newDecay)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _openShape(s);
        uint64 oldDecay = _p().getPriceDecay();
        _nextBlock(oldDecay + 1);
        pair.updateState();
        if (!_curveOnlySwap(uint128(_reserveIn(isToken0Out) / 40), isToken0Out)) return false;
        uint256 gapAtOnce = _bandGap(isToken0Out);
        if (gapAtOnce * 1e5 < pair.spotWad()) return false;
        factory.setPriceDecay(newDecay, _pairList());
        assertEq(_bandGap(isToken0Out), gapAtOnce, string.concat(what, ": changing the speed does not move the band"));
        _nextBlock(newDecay < oldDecay ? newDecay : oldDecay);
        pair.updateState();
        if (newDecay <= oldDecay) {
            assertLe(
                _bandGap(isToken0Out) * 1e9,
                pair.spotWad(),
                string.concat(what, ": a faster band is back after its new time")
            );
        } else {
            assertGt(
                _bandGap(isToken0Out) * 1e7,
                gapAtOnce,
                string.concat(what, ": a slower band is not back after the old time")
            );
            _nextBlock(newDecay);
            pair.updateState();
            assertLe(
                _bandGap(isToken0Out) * 1e9,
                pair.spotWad(),
                string.concat(what, ": a slower band is back after its new time")
            );
        }
        ran_ = true;
    }

    function _guardOn(uint24 tier, uint16 toleranceBps) internal returns (bool fits_) {
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.fees.lpSwapFeePips, config.fees.protocolSwapFeePips,) = _p().getFeesPips();
        (config.fees.lpSwapOutFeePips, config.fees.swapFeeGamma) = _p().getDynamicFeeParams();
        (config.fees.utilizationFeeMaxPips,) = _p().getUtilizationFee();
        config.curve.swapPriceToleranceBps = toleranceBps;
        config.curve.priceDecay = _p().getPriceDecay();
        uint256 needed = factory.minTickBuffer(tier, config);
        if (needed > uint256(uint16(type(int16).max))) return false;
        if (needed > uint256(int256(_p().getTickBuffer()))) {
            factory.setTickBuffer(int16(int256(needed)), _pairList());
        }
        factory.setSwapPriceToleranceBps(toleranceBps, _pairList());
        assertEq(_p().getSwapPriceToleranceBps(), toleranceBps, "the pair reads the new tolerance");
        fits_ = true;
    }

    function _rulesUnderTheGuard(Shape memory s, bool isToken0Out, uint16 toleranceBps)
        internal
        returns (bool landed_, bool refused_)
    {
        string memory what = _label(s, isToken0Out);
        _openShape(s);
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        int24 tick = _tickAway(isToken0Out, 2);
        {
            (bool placed,) = _placeStrict(maker, isToken0Out, _wallSize(isToken0Out), tick, false);
            if (!placed) return (false, false);
        }
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, _wallSize(isToken0Out) / 2);
        if (!found) return (false, false);
        if (!_guardOn(s.tier, toleranceBps)) return (false, false);
        uint256 outcome = _swapUnderTheGuard(isToken0Out, tick, amountIn, what);
        landed_ = outcome == 1;
        if (outcome == 2) refused_ = _tickFillStillLands(isToken0Out, tick, _wallSize(isToken0Out) / 2, what);
    }

    function _swapUnderTheGuard(bool isToken0Out, int24 tick, uint128 amountIn, string memory what)
        internal
        returns (uint256 outcome_)
    {
        (bool quoted, uint128 quote) = _quotedOut(isToken0Out, amountIn);
        uint256 curveAlone = _curveAlone(isToken0Out, amountIn);
        (Run memory u, Vm.Log[] memory logs) = _swapRunLogged(isToken0Out, amountIn, 0, false, 0);
        if (u.ok != quoted) {
            console2.log(
                string.concat(
                    "GUARD-EDGE|",
                    u.ok ? "the swap lands, its quote is refused" : "the quote lands, its swap is refused",
                    u.ok || bytes4(u.ret) == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector
                        ? ", by the price guard|"
                        : ", by something else|",
                    what
                )
            );
            return 3;
        }
        if (!u.ok) {
            assertEq(
                bytes4(u.ret),
                IUniPoolPairCore.UniPoolPairExcessiveSpread.selector,
                string.concat(what, ": only the price guard refuses the swap")
            );
            return 2;
        }
        assertEq(u.out, quote, string.concat(what, ": the swap pays what the quote said"));
        assertGe(u.out, curveAlone, string.concat(what, ": the orders never cost the taker more than the curve"));
        _check(what);
        Flow memory f = _decode(logs);
        assertGe(f.fills, 1, string.concat(what, ": the order fills"));
        _assertEveryFillPaysItsMaker(f, isToken0Out, tick, what);
        _assertFeeRates(f.d, what);
        outcome_ = 1;
    }

    function _tickFillStillLands(bool isToken0Out, int24 tick, uint256 target, string memory what)
        internal
        returns (bool landed_)
    {
        (bool found, uint128 amountIn) = _amountForTickOut(isToken0Out, tick, target);
        if (!found) return false;
        (Run memory r, Flow memory f,) = _fillFlow(isToken0Out, tick, amountIn, string.concat(what, ", tick fill"));
        assertEq(f.fills, 1, string.concat(what, ": a tick fill still fills the order the swap could not reach"));
        _assertPaidTheTickPrice(isToken0Out, tick, f.each[0], what);
        _assertMakerFeeIsItsShareOfTheBaseFee(f.each[0], what);
        landed_ = r.ok;
    }

    function _borrowableText(bool isToken0) internal view returns (string memory text_) {
        text_ = string.concat(
            "|reserve ratio ",
            vm.toString(uint256(_p().getBorrowLimitBps())),
            "|lend ratio ",
            vm.toString(uint256(_p().getLendBorrowBps())),
            "|lend factor ",
            vm.toString(uint256(_p().getLendFactor(isToken0)))
        );
    }

    function _lentExitAtSetting(Shape memory s, bool isToken0Out, uint256 row) internal returns (LentExit memory x_) {
        (uint16 limit, uint16 lendBorrow, uint32 factor) = _lentSettingRow(row);
        _openShape(s);
        x_ = _lentExitAt(isToken0Out, limit, lendBorrow, factor);
        string memory what = string.concat(_label(s, isToken0Out), _borrowableText(isToken0Out));
        console2.log(
            string.concat(x_.placed ? "LENTEXIT|" : "LENTEXIT-SKIPPED|", what, _lentExitText(x_, _unit(isToken0Out)))
        );
        if (x_.placed) _assertTheFillExitsWhatTheHandCancelPays(x_, what);
    }

    function _lentSettingRow(uint256 k) internal pure returns (uint16 limit_, uint16 lendBorrow_, uint32 factor_) {
        (limit_, lendBorrow_, factor_) = (UNCHANGED, UNCHANGED, type(uint32).max);
        if (k == 1) lendBorrow_ = 0;
        if (k == 2) lendBorrow_ = uint16(BPS);
        if (k == 3) limit_ = uint16(BPS) - 1;
        if (k == 4) limit_ = 7000;
        if (k == 5) limit_ = 0;
        if (k == 6) factor_ = 0;
        if (k == 7) factor_ = PairConstants.MAX_LEND_FACTOR_BPS;
        if (k == 8) (limit_, lendBorrow_) = (7000, 0);
        if (k == 9) (limit_, lendBorrow_) = (7000, uint16(BPS));
        if (k == 10) (limit_, factor_) = (7000, 0);
        if (k == 11) (limit_, factor_) = (7000, PairConstants.MAX_LEND_FACTOR_BPS);
    }

    function _defaultShape() internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }

    function _fmt(uint256 x, uint256 unit) internal pure returns (string memory s_) {
        uint256 frac = (x % unit) * 10_000 / unit;
        string memory pad = frac < 10 ? "000" : frac < 100 ? "00" : frac < 1000 ? "0" : "";
        s_ = string.concat(vm.toString(x / unit), ".", pad, vm.toString(frac));
    }

    function _say(string memory what, uint256 x) internal pure {
        console2.log(string.concat("EXAMPLE|", what, " = ", _fmt(x, 1e18)));
    }

    struct Under {
        bool isToken0Out;
        int24 tick;
        uint128 wall;
        uint256 id;
        uint128 amountIn;
    }

    function _raisedMinimum(bool isToken0, uint256 minimumCase, uint256 seed) internal view returns (uint128 minimum_) {
        uint256 wall = _wallSize(isToken0);
        if (minimumCase == 0) return uint128(wall);
        if (minimumCase == 1) return uint128(2 * wall);
        if (minimumCase == 2) return type(uint128).max;
        minimum_ = uint128(_edge(seed, wall, 10 * wall));
    }

    function _aRaisedMinimumStopsTheOrderWithoutYieldAtTheMinimum(Shape memory s, bool isToken0Out)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _openShape(s);
        Under memory u = Under({
            isToken0Out: isToken0Out, tick: _tickAway(isToken0Out, 2), wall: _wallSize(isToken0Out), id: 0, amountIn: 0
        });
        (bool placed, uint256 lentId, uint256 plainId) = _placeLentThenPlain(isToken0Out);
        if (!placed) return false;
        u.id = plainId;
        factory.setMinTokenAmount(isToken0Out, u.wall / 4, _pairList());
        bool found;
        (found, u.amountIn) = _amountForWallOut(isToken0Out, u.wall - u.wall / 8);
        if (!found) return false;
        Flow memory f = _swapFlow(isToken0Out, u.amountIn, string.concat(what, ", swap into the tick"));
        _assertTheOrderWithoutYieldRestsAtTheMinimum(u, f, lentId, what);
        ran_ = _assertTheRestOfItThenFillsOnlyWhole(u, lentId, what);
    }

    function _assertTheOrderWithoutYieldRestsAtTheMinimum(
        Under memory u,
        Flow memory f,
        uint256 lentId,
        string memory what
    ) internal view {
        OrderValue memory plain = _value(u.id);
        uint256 earnedWithYield = _value(lentId).yieldOutput;
        console2.log(
            "FIGURES|minimum, without yield rests, with yield earned", u.wall / 4, plain.principal, earnedWithYield
        );
        assertEq(f.fills, 2, string.concat(what, ": both kinds of order fill in the swap"));
        assertFalse(f.each[0].isLent, string.concat(what, ": the order without yield fills first"));
        assertTrue(f.each[1].isLent, string.concat(what, ": the order with yield fills second"));
        console2.log("FIGURES|sold without yield, sold with yield", f.each[0].filledInput, f.each[1].filledInput);
        _assertEveryFillPaysItsMaker(f, u.isToken0Out, u.tick, what);
        assertFalse(plain.closed, string.concat(what, ": the order without yield is not finished"));
        assertEq(
            plain.principal, u.wall / 4, string.concat(what, ": the order without yield rests at exactly the minimum")
        );
        assertEq(
            f.each[0].filledInput,
            u.wall - u.wall / 4,
            string.concat(what, ": the order without yield sold all but the minimum")
        );
        assertGe(
            f.each[1].filledInput,
            u.wall / 8,
            string.concat(what, ": the order with yield sold the rest of what the taker took")
        );
        assertLe(
            f.each[1].filledInput,
            u.wall / 8 + _crumb(!u.isToken0Out, u.tick),
            string.concat(what, ": the order with yield sold no more than the rest")
        );
        assertApproxEqAbs(
            earnedWithYield,
            f.each[1].makerOutput + f.each[1].makerFee,
            2,
            string.concat(what, ": the order with yield earned its tick-price proceeds")
        );
    }

    function _assertTheRestOfItThenFillsOnlyWhole(Under memory u, uint256 lentId, string memory what)
        internal
        returns (bool ran_)
    {
        uint256 earnedWithYield = _value(lentId).yieldOutput;
        (bool found, uint128 amountIn) = _amountForWallOut(u.isToken0Out, u.wall / 16);
        if (!found) return false;
        Flow memory f = _swapFlow(u.isToken0Out, amountIn, string.concat(what, ", swap smaller than the rest"));
        assertEq(f.fills, 1, string.concat(what, ": a swap smaller than the rest fills one kind of order"));
        assertTrue(f.each[0].isLent, string.concat(what, ": a swap smaller than the rest fills the order with yield"));
        assertEq(
            _value(u.id).principal, u.wall / 4, string.concat(what, ": the rest without yield is not filled in part")
        );
        assertGt(_value(lentId).yieldOutput, earnedWithYield, string.concat(what, ": the order with yield earns on"));
        (found, amountIn) = _amountForWallOut(u.isToken0Out, u.wall / 4);
        if (!found) return false;
        f = _swapFlow(u.isToken0Out, amountIn, string.concat(what, ", swap as large as the rest"));
        assertFalse(f.each[0].isLent, string.concat(what, ": a swap as large as the rest fills it first"));
        assertEq(f.each[0].filledInput, u.wall / 4, string.concat(what, ": the rest without yield fills whole"));
        assertTrue(_value(u.id).closed, string.concat(what, ": the order without yield is finished"));
        ran_ = true;
    }

    function _orderAndASwapForPartOfIt(Shape memory s, bool isToken0Out, bool overtaken, uint256 partBps)
        internal
        returns (bool ok_, Under memory u_)
    {
        _openShape(s);
        u_.isToken0Out = isToken0Out;
        u_.wall = _wallSize(isToken0Out);
        u_.tick = _tickAway(isToken0Out, 2);
        (ok_, u_.id) = _placeStrict(maker, isToken0Out, u_.wall, u_.tick, false);
        if (!ok_) return (false, u_);
        if (overtaken && !_pushPast(isToken0Out, isToken0Out ? u_.tick - 1 : u_.tick + 1)) return (false, u_);
        (ok_, u_.amountIn) = _amountForWallOut(isToken0Out, uint256(u_.wall) * partBps / BPS);
    }

    function _aSwapTooSmallForTheWholeOrderLeavesItWhole(
        Shape memory s,
        bool isToken0Out,
        bool overtaken,
        uint256 partBps,
        uint256 minimumCase,
        uint256 seed
    ) internal returns (bool ran_) {
        string memory what = string.concat(
            _label(s, isToken0Out), overtaken ? ", order the price passed" : ", order on the path"
        );
        (bool ok, Under memory u) = _orderAndASwapForPartOfIt(s, isToken0Out, overtaken, partBps);
        if (!ok) return false;
        _assertAtTheDefaultMinimumTheSwapFillsPartOfIt(u, partBps, what);
        factory.setMinTokenAmount(isToken0Out, _raisedMinimum(isToken0Out, minimumCase, seed), _pairList());
        if (!_assertTheSwapIsCurveOnlyAndTheOrderRestsWhole(u, what)) return false;
        ran_ = _assertTheOrderThenFillsWhole(u, what);
    }

    function _assertAtTheDefaultMinimumTheSwapFillsPartOfIt(Under memory u, uint256 partBps, string memory what)
        internal
        view
    {
        (bool quoted, uint256 wallOut) = _quotedWallOut(u.isToken0Out, u.amountIn);
        uint256 part = uint256(u.wall) * partBps / BPS;
        assertTrue(quoted, string.concat(what, ": at the default minimum the swap quotes"));
        assertGe(wallOut, part, string.concat(what, ": at the default minimum the swap fills that part of the order"));
        assertLe(
            wallOut,
            part + _crumb(!u.isToken0Out, u.tick),
            string.concat(what, ": at the default minimum the swap fills no more than that part")
        );
    }

    function _assertTheSwapIsCurveOnlyAndTheOrderRestsWhole(Under memory u, string memory what)
        internal
        returns (bool ok_)
    {
        (bool quoted, uint128 quote) = _quotedOut(u.isToken0Out, u.amountIn);
        if (!quoted) return false;
        {
            (, uint256 wallOut) = _quotedWallOut(u.isToken0Out, u.amountIn);
            assertEq(wallOut, 0, string.concat(what, ": under the raised minimum the swap takes none of the order"));
        }
        assertEq(
            quote,
            _curveAlone(u.isToken0Out, u.amountIn),
            string.concat(what, ": the taker receives what the curve alone pays")
        );
        Flow memory f = _swapFlow(u.isToken0Out, u.amountIn, string.concat(what, ", swap too small for the order"));
        console2.log("FIGURES|taker sent, received, of which from the order", u.amountIn, f.d.amountOut, f.d.wallOut);
        assertEq(f.fills, 0, string.concat(what, ": no order fills"));
        assertEq(f.d.wallOut, 0, string.concat(what, ": the orders pay nothing"));
        OrderValue memory v = _value(u.id);
        assertEq(v.principal, u.wall, string.concat(what, ": the order rests whole"));
        assertEq(v.fixedOutput, 0, string.concat(what, ": the order earned nothing"));
        if (f.recentered == 0) {
            uint256 price = TickMath._calcPriceAtTick(u.tick, grid);
            assertTrue(
                u.isToken0Out ? pair.spotWad() < price : pair.spotWad() > price,
                string.concat(what, ": the pool price is past the order")
            );
        }
        ok_ = true;
    }

    function _assertTheOrderThenFillsWhole(Under memory u, string memory what) internal returns (bool ran_) {
        (bool found, uint128 amountIn) = _amountForWallOut(u.isToken0Out, u.wall);
        if (!found) return false;
        Flow memory f = _swapFlow(u.isToken0Out, amountIn, string.concat(what, ", swap large enough for the order"));
        assertEq(f.fills, 1, string.concat(what, ": a swap large enough for the whole order fills it"));
        assertEq(f.ticks[0], u.tick, string.concat(what, ": the fill is on the order's tick"));
        assertEq(f.each[0].filledInput, u.wall, string.concat(what, ": the order fills whole"));
        _assertPaidTheTickPrice(u.isToken0Out, u.tick, f.each[0], what);
        assertTrue(_value(u.id).closed, string.concat(what, ": the order is finished"));
        ran_ = true;
    }

    function _proceedsOfTheWholeFill(bool isToken0Out, uint128 amountIn) internal returns (uint256 proceeds_) {
        uint256 snap = vm.snapshotState();
        Flow memory f = _swapFlow(isToken0Out, amountIn, "swap through the liquidity order");
        if (f.fills == 1) proceeds_ = f.each[0].makerOutput + f.each[0].makerFee;
        vm.revertToStateAndDelete(snap);
    }

    function _proceedsUnderTheOtherMinimumWaitIdle(Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        string memory what = _label(s, isToken0Out);
        _openShape(s);
        factory.setMakerFees(MAKER_SHARE_LENT, MAKER_SHARE_NON_LENT, _pairList());
        Under memory u = Under({
            isToken0Out: isToken0Out, tick: _tickAway(isToken0Out, 2), wall: _wallSize(isToken0Out), id: 0, amountIn: 0
        });
        if (!_placeLiquidityStrict(maker2, isToken0Out, u.wall, u.tick)) return false;
        bool found;
        (found, u.amountIn) = _amountForWallOut(isToken0Out, u.wall);
        if (!found) return false;
        uint256 proceeds = _proceedsOfTheWholeFill(isToken0Out, u.amountIn);
        if (proceeds < _minimumFloor(!isToken0Out) || proceeds >= type(uint128).max) return false;
        _assertProceedsAtTheMinimumRestOnTheOtherSide(u, proceeds, what);
        _assertProceedsUnderTheMinimumWaitIdle(u, proceeds, what);
        _assertTheMakerClosesAndReceivesThem(u, proceeds, what);
        ran_ = true;
    }

    function _assertProceedsAtTheMinimumRestOnTheOtherSide(Under memory u, uint256 proceeds, string memory what)
        internal
    {
        uint256 snap = vm.snapshotState();
        factory.setMinTokenAmount(!u.isToken0Out, uint128(proceeds), _pairList());
        _swapFlow(u.isToken0Out, u.amountIn, string.concat(what, ", proceeds at the minimum"));
        ExecBucket memory opposite = _p().getExecBucketDead(u.tick, !u.isToken0Out);
        FlipCell memory cell = _p().getFlipCell(u.tick);
        assertGt(opposite.potNorm, 0, string.concat(what, ": proceeds at the minimum rest on the other side"));
        assertEq(
            u.isToken0Out ? cell.idle1 : cell.idle0, 0, string.concat(what, ": proceeds at the minimum do not sit idle")
        );
        (bool forSale,) = _amountForWallOut(!u.isToken0Out, proceeds);
        assertTrue(forSale, string.concat(what, ": a swap the other way finds them all for sale"));
        vm.revertToStateAndDelete(snap);
    }

    function _assertProceedsUnderTheMinimumWaitIdle(Under memory u, uint256 proceeds, string memory what) internal {
        factory.setMinTokenAmount(!u.isToken0Out, uint128(proceeds + 1), _pairList());
        _swapFlow(u.isToken0Out, u.amountIn, string.concat(what, ", proceeds under the minimum"));
        ExecBucket memory opposite = _p().getExecBucketDead(u.tick, !u.isToken0Out);
        FlipCell memory cell = _p().getFlipCell(u.tick);
        console2.log(
            "FIGURES|minimum of the other token, proceeds, idle", proceeds + 1, proceeds, cell.idle0 + cell.idle1
        );
        assertEq(opposite.potNorm, 0, string.concat(what, ": proceeds under the minimum do not rest on the other side"));
        assertEq(
            u.isToken0Out ? cell.idle1 : cell.idle0,
            proceeds,
            string.concat(what, ": proceeds under the minimum wait idle, all of them")
        );
        (uint256 leg, uint256 other) = _liquidityLegsOf(maker2, u.isToken0Out, u.tick);
        assertEq(leg, 0, string.concat(what, ": the liquidity order sold all it had"));
        assertEq(other, proceeds, string.concat(what, ": the idle proceeds are still the maker's"));
        (bool forSale,) = _amountForWallOut(!u.isToken0Out, 1);
        assertFalse(forSale, string.concat(what, ": a swap the other way finds nothing for sale"));
    }

    function _assertTheMakerClosesAndReceivesThem(Under memory u, uint256 proceeds, string memory what) internal {
        uint256 before = _tokenIn(u.isToken0Out).balanceOf(maker2);
        vm.prank(maker2);
        (uint256 amount0, uint256 amount1) = _p().closeLiquidity(u.tick, 1e18, maker2);
        assertEq(
            u.isToken0Out ? amount1 : amount0, proceeds, string.concat(what, ": closing pays the maker the proceeds")
        );
        assertEq(u.isToken0Out ? amount0 : amount1, 0, string.concat(what, ": closing pays nothing of the token sold"));
        assertEq(
            _tokenIn(u.isToken0Out).balanceOf(maker2) - before,
            proceeds,
            string.concat(what, ": the maker receives the proceeds that waited")
        );
        _check(string.concat(what, ", liquidity order closed"));
    }

    function _halfTickFillMinimum(bool isToken0, uint256 minimumCase, uint256 seed) internal view returns (uint128 m_) {
        uint128 wall = _wallSize(isToken0);
        if (minimumCase == 0) return wall / 2;
        if (minimumCase == 1) return wall / 2 + wall / 8;
        if (minimumCase == 2) return wall - wall / 100;
        if (minimumCase == 3) return wall;
        if (minimumCase == 4) return 2 * wall;
        m_ = uint128(_edge(seed, _minimumFloor(isToken0), 3 * uint256(wall)));
    }

    function _tickFillOfHalfAnOrderAtARaisedMinimum(Shape memory s, bool isToken0Out, uint256 minimumCase, uint256 seed)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _openShape(s);
        Under memory u = Under({
            isToken0Out: isToken0Out, tick: _tickAway(isToken0Out, 4), wall: _wallSize(isToken0Out), id: 0, amountIn: 0
        });
        bool ok;
        (ok, u.id) = _placeStrict(maker, isToken0Out, u.wall, u.tick, false);
        if (!ok) return false;
        (ok, u.amountIn) = _amountForTickOut(isToken0Out, u.tick, u.wall / 2);
        if (!ok) return false;
        uint128 minimum = _halfTickFillMinimum(isToken0Out, minimumCase, seed);
        factory.setMinTokenAmount(isToken0Out, minimum, _pairList());
        ran_ = minimum >= u.wall
            ? _assertPartOfTheOrderIsRefusedAndTheWholeFills(u, what)
            : _assertTheTickFillLeavesAtLeastTheMinimum(u, minimum, what);
    }

    function _assertPartOfTheOrderIsRefusedAndTheWholeFills(Under memory u, string memory what)
        internal
        returns (bool ran_)
    {
        {
            (bool quoted,,) = _quotedFill(u.isToken0Out, u.tick, u.amountIn);
            (Run memory r,,) = _fillRun(u.isToken0Out, u.tick, u.amountIn);
            assertFalse(quoted, string.concat(what, ": the quote refuses part of an order the minimum covers"));
            assertFalse(r.ok, string.concat(what, ": a tick fill of part of an order the minimum covers is refused"));
            assertEq(
                bytes4(r.ret),
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                string.concat(what, ": it is refused because nothing fills")
            );
            assertEq(r.out, 0, string.concat(what, ": the filler receives nothing"));
            assertEq(_value(u.id).principal, u.wall, string.concat(what, ": the order rests whole"));
        }
        (bool found, uint128 amountIn) = _amountForTickOut(u.isToken0Out, u.tick, u.wall);
        if (!found) return false;
        (Run memory whole,,) = _fillFlow(u.isToken0Out, u.tick, amountIn, string.concat(what, ", the whole order"));
        assertEq(whole.out, u.wall, string.concat(what, ": the filler of the whole order receives all of it"));
        assertTrue(_value(u.id).closed, string.concat(what, ": the order is finished"));
        ran_ = true;
    }

    function _assertTheTickFillLeavesAtLeastTheMinimum(Under memory u, uint128 minimum, string memory what)
        internal
        returns (bool ran_)
    {
        (Run memory r,, uint128 used) = _fillFlow(u.isToken0Out, u.tick, u.amountIn, string.concat(what, ", half"));
        uint256 rest = _value(u.id).principal;
        console2.log("FIGURES|minimum, offered, charged", minimum, u.amountIn, used);
        console2.log("FIGURES|filler received, order rests", r.out, rest);
        assertEq(rest, u.wall - r.out, string.concat(what, ": what the filler received left the order"));
        assertGe(rest, minimum, string.concat(what, ": at least the minimum rests on the tick"));
        if (2 * uint256(minimum) > u.wall) {
            assertEq(rest, minimum, string.concat(what, ": the fill stops where exactly the minimum rests"));
            assertLt(used, u.amountIn, string.concat(what, ": the filler is charged for less than it offered"));
        } else {
            assertGe(r.out, u.wall / 2, string.concat(what, ": the filler receives the half it asked for"));
        }
        ran_ = true;
    }

    function _depletionOf(bool isToken0)
        internal
        view
        returns (uint256 attributed_, uint256 reserve_, uint256 startBps_)
    {
        (uint128 reserve0, uint128 reserve1, FeeParams memory fees) = _p().getReservesAndFees();
        reserve_ = isToken0 ? reserve0 : reserve1;
        attributed_ = FixedPointMathLib.zeroFloorSub(reserve_, isToken0 ? fees.freeReserve0 : fees.freeReserve1);
        startBps_ = fees.utilizationStartBps;
    }

    function _isPastTheThreshold(bool isToken0) internal view returns (bool past_) {
        (uint256 attributed, uint256 reserve, uint256 startBps) = _depletionOf(isToken0);
        past_ = attributed * BPS > startBps * reserve;
    }

    function _staysUnderTheThreshold(bool isToken0, uint256 drawn) internal view returns (bool under_) {
        (uint256 attributed, uint256 reserve, uint256 startBps) = _depletionOf(isToken0);
        under_ = reserve > 3 * drawn && attributed * BPS <= startBps * (reserve - 3 * drawn);
    }

    function _sayDepletion(bool isToken0, string memory what) internal view {
        (uint256 attributed, uint256 reserve, uint256 startBps) = _depletionOf(isToken0);
        console2.log("THRESHOLD|used bps of the reserve, threshold bps", attributed * BPS / reserve, startBps, what);
    }

    function _assertTheSwapPaysTheFeeOfTheSurchargeOff(bool isToken0Out, uint128 amountIn, string memory what)
        internal
        returns (bool ran_)
    {
        (uint24 lpPips, uint24 protocolPips,) = _p().getFeesPips();
        (, uint64 feeGamma) = _p().getDynamicFeeParams();
        uint256 snap = vm.snapshotState();
        Flow memory on = _swapFlow(isToken0Out, amountIn, string.concat(what, ", surcharge on"));
        vm.revertToStateAndDelete(snap);
        _assertFeeRates(on.d, what);
        (, uint16 kink) = _p().getUtilizationFee();
        factory.setUtilizationFee(0, kink, _pairList());
        Flow memory off = _swapFlow(isToken0Out, amountIn, string.concat(what, ", surcharge off"));
        console2.log("THRESHOLD|fee in pips, surcharge on and off", on.d.totalSwapFeePips, off.d.totalSwapFeePips, what);
        if (feeGamma == 0) {
            assertEq(
                on.d.totalSwapFeePips,
                uint256(lpPips) + protocolPips,
                string.concat(what, ": the swap pays the base fee")
            );
        }
        assertEq(
            on.d.totalSwapFeePips,
            off.d.totalSwapFeePips,
            string.concat(what, ": the swap pays the fee rate it pays with the surcharge off")
        );
        assertEq(on.d.amountOut, off.d.amountOut, string.concat(what, ": the taker receives the same amount"));
        assertEq(on.d.lpFee, off.d.lpFee, string.concat(what, ": the LPs keep the same fee"));
        assertEq(on.d.protocolFee, off.d.protocolFee, string.concat(what, ": the protocol takes the same fee"));
        ran_ = true;
    }

    function _underTheThresholdTheSwapPaysTheBaseFee(
        Shape memory s,
        bool isToken0Out,
        uint24 maxPips,
        uint16 kink,
        uint256 borrowBps
    ) internal returns (bool ran_) {
        string memory what = string.concat(_label(s, isToken0Out), ", taking the borrowed token out");
        _openShape(s);
        if (borrowBps != 0) _borrowHeavily(isToken0Out, borrowBps);
        if (s.fee == DYNAMIC_FEE) {
            factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, _pairList());
        }
        _setUtilizationFee(maxPips, kink);
        uint128 amountIn = uint128(_reserveIn(isToken0Out) / 200);
        (bool quoted, uint128 out) = _quotedOut(isToken0Out, amountIn);
        if (!quoted || !_staysUnderTheThreshold(isToken0Out, out)) return false;
        _sayDepletion(isToken0Out, what);
        ran_ = _assertTheSwapPaysTheFeeOfTheSurchargeOff(isToken0Out, amountIn, what);
    }

    function _pastTheThreshold(Shape memory s, bool borrowedIsToken0, uint24 maxPips, uint16 limitAfter)
        internal
        returns (bool past_)
    {
        _openShape(s);
        uint256 limit = _p().getBorrowLimitBps();
        if (_borrowHeavily(borrowedIsToken0, limit - 100) + 2000 < limit) return false;
        _setUtilizationFee(maxPips, uint16(BPS));
        if (limitAfter != UNCHANGED) factory.setBorrowLimitBps(limitAfter, _pairList());
        past_ = _isPastTheThreshold(borrowedIsToken0);
    }

    function _assertTakingTheBorrowedTokenOutPaysTheSurcharge(bool borrowedIsToken0, uint24 maxPips, string memory what)
        internal
        returns (bool ok_)
    {
        uint128 amountIn = uint128(_reserveIn(borrowedIsToken0) / 200);
        (bool quoted,) = _quotedOut(borrowedIsToken0, amountIn);
        if (!quoted) return false;
        (uint24 lpPips, uint24 protocolPips,) = _p().getFeesPips();
        uint256 snap = vm.snapshotState();
        Flow memory out = _swapFlow(borrowedIsToken0, amountIn, string.concat(what, ", taking it out"));
        vm.revertToStateAndDelete(snap);
        uint256 base = uint256(lpPips) + protocolPips;
        console2.log("THRESHOLD|past it, taking the borrowed token out pays pips", out.d.totalSwapFeePips, what);
        assertGt(out.d.totalSwapFeePips, base, string.concat(what, ": past the threshold, taking it out pays more"));
        assertLe(
            out.d.totalSwapFeePips, base + maxPips, string.concat(what, ": the surcharge never passes its maximum")
        );
        ok_ = true;
    }

    function _bringingTheBorrowedTokenBackPaysTheBaseFee(
        Shape memory s,
        bool borrowedIsToken0,
        uint24 maxPips,
        uint16 limitAfter
    ) internal returns (bool ran_) {
        string memory what = string.concat(_label(s, borrowedIsToken0), ", the borrowed token is the out token");
        if (!_pastTheThreshold(s, borrowedIsToken0, maxPips, limitAfter)) return false;
        _sayDepletion(borrowedIsToken0, what);
        if (!_assertTakingTheBorrowedTokenOutPaysTheSurcharge(borrowedIsToken0, maxPips, what)) return false;
        uint128 amountIn = uint128(_reserveIn(!borrowedIsToken0) / 200);
        (bool quoted, uint128 out) = _quotedOut(!borrowedIsToken0, amountIn);
        if (!quoted || !_staysUnderTheThreshold(!borrowedIsToken0, out)) return false;
        ran_ = _assertTheSwapPaysTheFeeOfTheSurchargeOff(
            !borrowedIsToken0, amountIn, string.concat(what, ", bringing it back")
        );
    }

    function _drawnThreshold(uint256 seed) internal returns (bool ran_) {
        Shape memory s = _utilizationShape(_mix(seed, 11) % 10);
        bool borrowedIsToken0 = seed % 2 == 0;
        string memory what = _label(s, borrowedIsToken0);
        _openShape(s);
        _borrowHeavily(borrowedIsToken0, _mix(seed, 1) % (uint256(_p().getBorrowLimitBps()) - 99));
        _setUtilizationFee(
            uint24(
                _edge(
                    _mix(seed, 7),
                    1,
                    _feeEnvelope() - DefaultPairConfig.LP_SWAP_FEE_PIPS - DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS
                )
            ),
            uint16(_edge(_mix(seed, 8), BPS, type(uint16).max))
        );
        if (_mix(seed, 9) % 3 != 0) {
            factory.setBorrowLimitBps(uint16(_edge(_mix(seed, 10), 0, BPS - 1)), _pairList());
        }
        ran_ = _assertTheSurchargeFollowsTheThreshold(borrowedIsToken0, 20 + _mix(seed, 12) % 2000, what);
    }

    function _assertTheSurchargeFollowsTheThreshold(bool borrowedIsToken0, uint256 divisor, string memory what)
        internal
        returns (bool ran_)
    {
        uint128 amountIn = uint128(_reserveIn(borrowedIsToken0) / divisor);
        (bool quoted, uint128 out) = _quotedOut(borrowedIsToken0, amountIn);
        if (quoted && _isPastTheThreshold(borrowedIsToken0)) {
            (uint24 maxPips,) = _p().getUtilizationFee();
            uint256 snap = vm.snapshotState();
            bool landed = _assertTakingTheBorrowedTokenOutPaysTheSurcharge(borrowedIsToken0, maxPips, what);
            vm.revertToStateAndDelete(snap);
            ran_ = landed;
        } else if (quoted && _staysUnderTheThreshold(borrowedIsToken0, out)) {
            uint256 snap = vm.snapshotState();
            ran_ = _assertTheSwapPaysTheFeeOfTheSurchargeOff(borrowedIsToken0, amountIn, what);
            vm.revertToStateAndDelete(snap);
        }
        amountIn = uint128(_reserveIn(!borrowedIsToken0) / divisor);
        (quoted, out) = _quotedOut(!borrowedIsToken0, amountIn);
        if (!quoted || !_staysUnderTheThreshold(!borrowedIsToken0, out)) return ran_;
        ran_ = _assertTheSwapPaysTheFeeOfTheSurchargeOff(
            !borrowedIsToken0, amountIn, string.concat(what, ", bringing it back")
        );
    }

    function _protocolFeeIsTheSameAmount(Shape memory s, bool isToken0Out, uint24 protocolPips)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _openShape(s);
        {
            uint256 limit = _p().getBorrowLimitBps();
            if (_borrowHeavily(isToken0Out, limit - 100) + 2000 < limit) return false;
            (,, uint24 burn) = _p().getFeesPips();
            factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, _pairList());
            factory.setFees(DefaultPairConfig.LP_SWAP_FEE_PIPS, protocolPips, burn, 0, 0, 0, 0, _pairList());
        }
        uint128 amountIn = uint128(_reserveIn(isToken0Out) / 200);
        uint256[4] memory rate;
        uint256[4] memory protocol;
        for (uint256 k; k < 4; ++k) {
            bool landed;
            (landed, rate[k], protocol[k]) = _feesOfTheSwapAt(isToken0Out, amountIn, k, what);
            if (!landed) return false;
        }
        _assertTheSameProtocolAmount(rate, protocol, amountIn, protocolPips, what);
        ran_ = true;
    }

    function _feesOfTheSwapAt(bool isToken0Out, uint128 amountIn, uint256 feeCase, string memory what)
        internal
        returns (bool landed_, uint256 rate_, uint256 protocol_)
    {
        uint256 snap = vm.snapshotState();
        if (feeCase == 1 || feeCase == 3) factory.setDynamicFee(140_000, 1, _pairList());
        if (feeCase >= 2) {
            factory.setUtilizationFee(90_000, uint16(BPS), _pairList());
            factory.setBorrowLimitBps(5000, _pairList());
        }
        (landed_,) = _quotedOut(isToken0Out, amountIn);
        if (landed_) {
            Flow memory f = _swapFlow(isToken0Out, amountIn, string.concat(what, ", fee case ", vm.toString(feeCase)));
            _assertFeeRates(f.d, what);
            (rate_, protocol_) = (f.d.totalSwapFeePips, f.d.protocolFee);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertTheSameProtocolAmount(
        uint256[4] memory rate,
        uint256[4] memory protocol,
        uint128 amountIn,
        uint24 protocolPips,
        string memory what
    ) internal pure {
        console2.log("PROTOCOL|fee in pips: base, dynamic fee up, surcharge on", rate[0], rate[1], rate[2]);
        console2.log(
            "PROTOCOL|protocol amount: base, dynamic fee up, surcharge on", protocol[0], protocol[1], protocol[2]
        );
        assertGt(rate[1], rate[0], string.concat(what, ": the dynamic fee raises the fee the taker pays"));
        assertGt(rate[2], rate[0], string.concat(what, ": the surcharge raises the fee the taker pays"));
        assertGt(rate[3], rate[1], string.concat(what, ": both together raise it more than the dynamic fee alone"));
        assertEq(
            protocol[0],
            uint256(amountIn) * protocolPips / ONE_PIPS,
            string.concat(what, ": the protocol takes its fixed rate on the amount sent")
        );
        assertEq(protocol[1], protocol[0], string.concat(what, ": the same protocol amount with the dynamic fee up"));
        assertEq(protocol[2], protocol[0], string.concat(what, ": the same protocol amount under the surcharge"));
        assertEq(protocol[3], protocol[0], string.concat(what, ": the same protocol amount with both"));
    }

    function _quotesWithNoTick(bool isToken0Out, uint128 amountIn) internal view returns (bool quotes_) {
        try _p().quoteAmountOut(isToken0Out, amountIn, 0) returns (uint128, uint256, uint256, uint256) {
            quotes_ = true;
        } catch { }
    }

    function _aTakerAskingForNoTick(Shape memory s, bool isToken0Out, uint16 minTicks, uint256 ticksOfOrders)
        internal
        returns (bool ran_)
    {
        string memory what = _label(s, isToken0Out);
        _open(s);
        _walls(ticksOfOrders, UNITS, isToken0Out, false);
        _ordersPlaced();
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, ticksOfOrders * uint256(_wallSize(isToken0Out)));
        if (!found) return false;
        amountIn += amountIn / 8;
        _setFillTicks(minTicks, PairConstants.HARD_MAX_FILL_TICKS);
        (found,) = _quotedOut(isToken0Out, amountIn);
        if (!found || !_quotesWithNoTick(isToken0Out, amountIn)) return false;
        uint256 filled = minTicks < ticksOfOrders ? minTicks : ticksOfOrders;
        _assertAskingForNoTickFillsThePairMinimum(isToken0Out, amountIn, filled, ticksOfOrders, what);
        ran_ = filled == ticksOfOrders || _assertTheOrdersLeftWaitForTheNextSwap(isToken0Out, filled, what);
    }

    function _assertAskingForNoTickFillsThePairMinimum(
        bool isToken0Out,
        uint128 amountIn,
        uint256 filled,
        uint256 ticksOfOrders,
        string memory what
    ) internal {
        uint256 quote = _assertTheQuoteForNoTick(isToken0Out, amountIn, filled, ticksOfOrders, what);
        (Flow memory f, uint256 out) = _cappedSwapFlow(isToken0Out, amountIn, 0);
        _check(string.concat(what, ", swap asking for no tick"));
        console2.log("NO-TICK|ticks of orders, filled, taker received", ticksOfOrders, f.fills, out);
        assertEq(out, quote, string.concat(what, ": the swap pays its quote"));
        assertEq(f.fills, filled, string.concat(what, ": one fill for each tick of the pair's minimum"));
        assertEq(
            f.d.wallOut,
            filled * _wallSize(isToken0Out),
            string.concat(what, ": the swap fills the pair's minimum of ticks")
        );
        _assertTheBestOrdersFilledAndTheOthersRest(isToken0Out, filled, what);
    }

    function _assertTheQuoteForNoTick(
        bool isToken0Out,
        uint128 amountIn,
        uint256 filled,
        uint256 ticksOfOrders,
        string memory what
    ) internal view returns (uint256 quote_) {
        uint256 quotedWall;
        (quote_, quotedWall,,) = _p().quoteAmountOut(isToken0Out, amountIn, 0);
        assertEq(
            quotedWall,
            filled * _wallSize(isToken0Out),
            string.concat(what, ": the quote fills the pair's minimum of ticks")
        );
        if (filled == 0) {
            assertEq(quote_, _curveAlone(isToken0Out, amountIn), string.concat(what, ": the swap is the curve alone"));
        }
        if (filled == ticksOfOrders) {
            (uint128 asksNothing,,,) = _p().quoteAmountOut(isToken0Out, amountIn);
            assertEq(
                quote_, asksNothing, string.concat(what, ": the taker receives what a swap that asks nothing pays")
            );
        }
    }

    function _assertTheBestOrdersFilledAndTheOthersRest(bool isToken0Out, uint256 filled, string memory what)
        internal
        view
    {
        uint128 wall = _wallSize(isToken0Out);
        for (uint256 i; i < orderIds.length; ++i) {
            OrderValue memory v = _value(orderIds[i]);
            if (i < filled) {
                assertTrue(v.closed, string.concat(what, ": the best-priced orders are filled whole"));
            } else {
                assertEq(v.principal, wall, string.concat(what, ": the other orders rest whole"));
                assertEq(v.fixedOutput, 0, string.concat(what, ": the other orders earned nothing"));
            }
        }
    }

    function _assertTheOrdersLeftWaitForTheNextSwap(bool isToken0Out, uint256 filled, string memory what)
        internal
        returns (bool ran_)
    {
        uint256 last = TickMath._calcPriceAtTick(wallTicks[wallTicks.length - 1], grid);
        uint256 band = _bandPriceFor(isToken0Out);
        uint256 spot = pair.spotWad();
        assertTrue(
            isToken0Out ? FixedPointMathLib.min(band, spot) < last : FixedPointMathLib.max(band, spot) > last,
            string.concat(what, ": the swap took the curve's price past every order left")
        );
        (bool found, uint128 amountIn) = _amountForWallOut(isToken0Out, _wallSize(isToken0Out) / 2);
        if (!found) return false;
        Flow memory g = _swapFlow(isToken0Out, amountIn, string.concat(what, ", next swap"));
        assertEq(g.d.residualNetIn, 0, string.concat(what, ": the next swap starts with the orders left"));
        assertGt(_value(orderIds[filled]).fixedOutput, 0, string.concat(what, ": the best order left fills first"));
        uint256 left;
        for (uint256 i = filled; i < orderIds.length; ++i) {
            left += _value(orderIds[i]).principal;
        }
        (found, amountIn) = _amountForWallOut(isToken0Out, left);
        if (!found) return false;
        _swapFlow(isToken0Out, amountIn, string.concat(what, ", swap for all the orders left"));
        for (uint256 i = filled; i < orderIds.length; ++i) {
            assertTrue(_value(orderIds[i]).closed, string.concat(what, ": every order left is filled by a later swap"));
        }
        ran_ = true;
    }

    uint256 internal openBandKind;

    function _anOrderInsideTheOpenBandAtSettings(Shape memory s, bool back) internal returns (bool ran_) {
        ran_ = _anOrderInsideTheOpenBandFillsBeforeTheCurve(
            s, back, openBandKind % 3, openBandKind < 3 ? 0 : HALF_WAY_BACK
        );
    }

    function _aRepostedLiquidityOrderAtSettings(Shape memory s, bool back) internal returns (bool ran_) {
        ran_ = _aLiquidityOrderFilledInsideTheOpenBandIsTakenBackFirst(s, back, openBandKind < 3 ? 0 : HALF_WAY_BACK);
    }
}

abstract contract HumanSpecSwapSettingsRunner is HumanSpecSwapSettingsFixture {
    uint256 internal constant FEE_SPLIT = 0;
    uint256 internal constant DYNAMIC_SURPLUS = 1;
    uint256 internal constant COLLECT = 2;
    uint256 internal constant LIQUIDITY_ORDER = 3;
    uint256 internal constant OVERTAKEN_FIRST = 4;
    uint256 internal constant CURVE_TO_NEXT_TICK = 5;
    uint256 internal constant WITHOUT_YIELD_FIRST = 6;
    uint256 internal constant BETTER_TICK_FIRST = 7;
    uint256 internal constant PRO_RATA = 8;
    uint256 internal constant PLAIN_AND_LIQUIDITY = 9;
    uint256 internal constant ROUTER = 10;
    uint256 internal constant BAND_PRICE = 11;
    uint256 internal constant BAND_SPEED = 12;
    uint256 internal constant TICK_FILL_EQUALS_SWAP = 13;
    uint256 internal constant TICK_FILL_AHEAD = 14;
    uint256 internal constant TICK_FILL_WITHOUT_YIELD_FIRST = 15;
    uint256 internal constant TICK_LIMIT_ON_THE_PATH = 16;
    uint256 internal constant TICK_LIMIT_OVERTAKEN = 17;
    uint256 internal constant SIXTY_FOUR_TICKS = 18;
    uint256 internal constant TICK_FILL_OVERSIZED = 19;
    uint256 internal constant OPEN_BAND_ORDER = 20;
    uint256 internal constant OPEN_BAND_REPOSTED = 21;

    function _ruleOf(uint256 id) internal pure returns (function(Shape memory, bool) internal returns (bool) rule_) {
        if (id == OPEN_BAND_ORDER) return _anOrderInsideTheOpenBandAtSettings;
        if (id == OPEN_BAND_REPOSTED) return _aRepostedLiquidityOrderAtSettings;
        if (id == FEE_SPLIT) return _takerFeeIsSplitBetweenMakerLpAndProtocol;
        if (id == DYNAMIC_SURPLUS) return _dynamicSurplusAtSettings;
        if (id == COLLECT) return _filledOrdersWaitForTheirMakerToCollect;
        if (id == LIQUIDITY_ORDER) return _filledLiquidityOrderRestsOnTheOtherSideAtTheSameTick;
        if (id == OVERTAKEN_FIRST) return _ordersPricedBetterThanTheCurveFillFirst;
        if (id == CURVE_TO_NEXT_TICK) return _curveMovesOnlyUntilTheNextTickWithOrders;
        if (id == WITHOUT_YIELD_FIRST) return _sameTickOrdersWithoutYieldFillFirst;
        if (id == BETTER_TICK_FIRST) return _betterPricedTickFillsFirstEvenWhenItsOrderYields;
        if (id == PRO_RATA) return _sameKindOrdersShareAFillInProportion;
        if (id == PLAIN_AND_LIQUIDITY) return _sameTickPlainOrderAndLiquidityOrderShareTheFill;
        if (id == ROUTER) return _routedSwapBooksTheDirectSwap;
        if (id == BAND_PRICE) return _curveLegPaysTheBandPriceNotTheRawSpot;
        if (id == BAND_SPEED) return _bandClosesAtItsSpeed;
        if (id == TICK_FILL_EQUALS_SWAP) return _fillTickBooksWhatASwapBooks;
        if (id == TICK_FILL_AHEAD) return _anyoneFillsATickThePriceHasNotReached;
        if (id == TICK_FILL_WITHOUT_YIELD_FIRST) return _fillTickFillsOrdersWithoutYieldFirst;
        if (id == TICK_LIMIT_ON_THE_PATH) return _swapFillsAtMostTheTickLimitThenUsesTheCurve;
        if (id == TICK_LIMIT_OVERTAKEN) return _moreOvertakenTicksThanTheLimit;
        if (id == TICK_FILL_OVERSIZED) return _oversizedTickFillPaysForWhatItTakes;
        return _sixtyFourTicksAtMost;
    }

    function _exercise(uint256 id, Shape memory s, bool isToken0Out) internal returns (bool ran_) {
        ran_ = _ruleOf(id)(s, isToken0Out);
        if (ran_ && settings.on && id != COLLECT) _assertTheRuleRanAtTheSettings(id == DYNAMIC_SURPLUS);
    }

    function _assertTheRuleRanAtTheSettings(bool dynamicFeeTurnedOff) internal view {
        (uint24 lpPips, uint24 protocolPips,) = _p().getFeesPips();
        (uint24 lentShare, uint24 nonLentShare) = _p().getMakerFeesPips();
        (uint24 outPips, uint64 feeGamma) = _p().getDynamicFeeParams();
        (uint24 utilizationPips, uint16 kink) = _p().getUtilizationFee();
        assertEq(lpPips, settings.lp, "the rule ran at the LP fee of its case");
        assertEq(protocolPips, settings.protocol, "the rule ran at the protocol fee of its case");
        assertEq(lentShare, settings.makerLent, "the rule ran at the lent maker share of its case");
        assertEq(nonLentShare, settings.makerNonLent, "the rule ran at the non-lent maker share of its case");
        assertEq(utilizationPips, settings.utilizationMax, "the rule ran at the utilization maximum of its case");
        assertEq(kink, settings.utilizationKink, "the rule ran at the utilization kink of its case");
        if (!dynamicFeeTurnedOff) {
            assertEq(feeGamma, settings.feeGamma, "the rule ran at the dynamic fee gamma of its case");
            if (settings.feeGamma != 0) {
                assertEq(outPips, settings.outFee, "the rule ran at the fee ceiling of its case");
            }
        }
        if (settings.priceDecay != 0) {
            assertEq(_p().getPriceDecay(), settings.priceDecay, "the rule ran at the band speed of its case");
        }
    }

    uint256 internal constant ANY_BAND_PRICE = 0;
    uint256 internal constant ANY_BAND_SPEED = 1;
    uint256 internal constant ANY_TICK_LIMIT = 2;
    uint256 internal constant ANY_MINIMUM_PRO_RATA = 3;
    uint256 internal constant ANY_MINIMUM_YIELD = 4;
    uint256 internal constant ANY_MINIMUM_YIELD_TICK_FILL = 5;
    uint256 internal constant ANY_GUARD = 6;
    uint256 internal constant ANY_UTILIZATION = 7;
    uint256 internal constant ANY_NEW_BAND_SPEED = 8;
    uint256 internal constant ANY_UTILIZATION_WITH_LENT = 9;
    uint256 internal constant ANY_SURCHARGED_TICK_FILL = 10;

    function _everyShapeEveryCase(
        uint256 id,
        function(uint256) internal pure returns (Settings memory) table,
        uint256 cases,
        bool everyCurve,
        string memory name
    ) internal {
        uint256[3] memory few = [uint256(0), 4, 7];
        for (uint256 k; k < cases; ++k) {
            uint256 ran;
            for (uint256 i; i < (everyCurve ? 10 : 3); ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    settings = table(k);
                    if (_exercise(id, _shapeAt(everyCurve ? i : few[i]), d == 0)) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log(string.concat("TABLE|", name, "|case, exercised, of"), k, ran, everyCurve ? 20 : 6);
            assertGe(ran, 1, string.concat(name, ": the rule is exercised at every value of the table"));
        }
    }

    function _census(uint256 id, bool dynamicOn, string memory name) internal {
        uint256 ran;
        uint256 salt = uint256(keccak256(bytes(name)));
        for (uint256 i; i < DRAWS; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            uint256 seed = _mix(i, salt);
            settings = dynamicOn ? _drawDynamic(seed) : _drawSettings(seed);
            if (_exercise(id, _seededShape(_mix(seed, 77)), seed % 2 == 0)) ++ran;
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
        }
        _sayCensus(name, ran);
    }

    function _sayCensus(string memory name, uint256 ran) internal pure {
        console2.log(string.concat("CENSUS|", name, "|exercised, skipped"), ran, DRAWS - ran);
        assertGe(ran, 1, string.concat(name, ": at least one draw exercises the rule"));
    }

    function _fuzzAt(uint256 id, uint256 shapeSeed, uint256 settingsSeed, bool isToken0Out, bool dynamicOn) internal {
        settings = dynamicOn ? _drawDynamic(settingsSeed) : _drawSettings(settingsSeed);
        bool ran = _ruleOf(id)(_seededShape(_mix(shapeSeed, 77)), isToken0Out);
        if (ran && id != COLLECT) _assertTheRuleRanAtTheSettings(id == DYNAMIC_SURPLUS);
        vm.assume(ran);
    }

    function _drawnUtilization(uint256 seed, bool isToken0Out) internal returns (bool reached_) {
        uint256 top = _feeEnvelope() - DefaultPairConfig.LP_SWAP_FEE_PIPS - DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        uint24 maxPips = uint24(_edge(_mix(seed, 7), 0, top));
        uint16 kink = uint16(_edge(_mix(seed, 8), BPS, type(uint16).max));
        uint16 limitAfter = _mix(seed, 9) % 3 == 0 ? UNCHANGED : uint16(_edge(_mix(seed, 10), 0, BPS - 1));
        (reached_,) =
            _utilizationSurplusAt(_utilizationShape(_mix(seed, 11) % 10), isToken0Out, maxPips, kink, limitAfter);
    }

    function _drawnRun(uint256 kind, uint256 seed) internal returns (bool ran_) {
        Shape memory s = _seededShape(_mix(seed, 77));
        bool isToken0Out = seed % 2 == 0;
        if (kind == ANY_BAND_PRICE || kind == ANY_BAND_SPEED) {
            settings = _baseCase();
            settings.priceDecay = uint64(_edge(_mix(seed, 1), 1, FactoryConstants.MAX_PRICE_DECAY));
            return _exercise(kind == ANY_BAND_PRICE ? BAND_PRICE : BAND_SPEED, s, isToken0Out);
        }
        if (kind == ANY_TICK_LIMIT) {
            uint16 maxTicks = uint16(_edge(_mix(seed, 2), 1, PairConstants.HARD_MAX_FILL_TICKS));
            return _tickLimitsAt(s, isToken0Out, uint16(_edge(_mix(seed, 3), 0, maxTicks)), maxTicks);
        }
        if (kind == ANY_MINIMUM_PRO_RATA) {
            return _proRataUnderAMinimum(s, isToken0Out, 6, _mix(seed, 4), _mix(seed, 5) % BPS + 1);
        }
        if (kind == ANY_MINIMUM_YIELD || kind == ANY_MINIMUM_YIELD_TICK_FILL) {
            return _yieldStartsOnceTheOthersAreAtTheMinimum(
                s, isToken0Out, 6, _mix(seed, 4), _mix(seed, 5) % BPS + 1, kind == ANY_MINIMUM_YIELD_TICK_FILL
            );
        }
        if (kind == ANY_GUARD) {
            uint16 tolerance =
                uint16(_edge(_mix(seed, 6), FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, type(uint16).max));
            (bool landed, bool refused) = _rulesUnderTheGuard(s, isToken0Out, tolerance);
            return landed || refused;
        }
        if (kind == ANY_UTILIZATION) return _drawnUtilization(seed, isToken0Out);
        if (kind == ANY_UTILIZATION_WITH_LENT) {
            (ran_,) = _utilizationSurplusWithLentEscrowAt(
                _utilizationShape(_mix(seed, 11) % 10),
                isToken0Out,
                _mix(seed, 13) % 3 == 0 ? UNCHANGED : uint16(_edge(_mix(seed, 14), 0, BPS)),
                _mix(seed, 15) % 3 == 0
                    ? type(uint32).max
                    : uint32(_edge(_mix(seed, 16), 0, PairConstants.MAX_LEND_FACTOR_BPS))
            );
            return ran_;
        }
        if (kind == ANY_SURCHARGED_TICK_FILL) {
            uint256 top = _feeEnvelope() - DefaultPairConfig.LP_SWAP_FEE_PIPS - DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
            return _tickFillEqualsSwapUnderTheSurcharge(
                _utilizationShape(_mix(seed, 11) % 10),
                isToken0Out,
                uint24(_edge(_mix(seed, 7), 1, top)),
                uint16(_edge(_mix(seed, 10), 0, BPS - 1))
            );
        }
        ran_ = _bandFollowsANewSpeedAtOnce(
            s, isToken0Out, uint64(_edge(_mix(seed, 12), 1, FactoryConstants.MAX_PRICE_DECAY))
        );
    }

    function _countOfKind(uint256 kind, string memory name) internal {
        uint256 ran;
        for (uint256 i; i < DRAWS; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            if (_drawnRun(kind, _mix(i, 4242 + kind))) ++ran;
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
        }
        console2.log(string.concat("CENSUS|", name, "|exercised, skipped"), ran, DRAWS - ran);
    }

    function _censusOfKind(uint256 kind, string memory name) internal {
        uint256 ran;
        for (uint256 i; i < DRAWS; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            if (_drawnRun(kind, _mix(i, 4242 + kind))) ++ran;
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
        }
        _sayCensus(name, ran);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSwapSettingsTest is HumanSpecSwapSettingsRunner {
    function test_settings_everySetterRefusesAValueOutsideItsRange() public {
        _openShape(_defaultShape());
        IUniPoolPair[] memory pairs = _pairList();
        uint24 top = uint24(_feeEnvelope());
        uint24 one = uint24(ONE_PIPS);
        uint24 lp = DefaultPairConfig.LP_SWAP_FEE_PIPS;
        uint24 protocol = DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        uint24 atThePenalty = uint24(uint256(_p().getLiquidationPenaltyBps()) * BPS_TO_PIPS - 1);
        uint128 underTheFloor = _minimumFloor(true) - 1;
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryLpSwapFeeBelowFloor.selector);
        factory.setFees(0, 0, 0, 0, 0, 0, 0, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxFees.selector);
        factory.setFees(1, FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS, 0, 0, 0, 0, 0, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setFees(1, atThePenalty, 0, 0, 0, 0, 0, pairs);
        factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setFees(1, top, 0, 0, 0, 0, 0, pairs);
        factory.setFees(1, top - 1, 0, 0, 0, 0, 0, pairs);
        factory.setFees(top, 0, 0, 0, 0, 0, 0, pairs);
        factory.setFees(lp, protocol, 0, 0, 0, 0, 0, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax.selector);
        factory.setMakerFees(one + 1, 0, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax.selector);
        factory.setMakerFees(0, one + 1, pairs);
        factory.setMakerFees(one, one, pairs);
        factory.setMakerFees(0, 0, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setDynamicFee(top, uint64(MAX_FEE_GAMMA) + 1, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setDynamicFee(lp - 1, 1, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setDynamicFee(top - protocol + 1, 1, pairs);
        factory.setDynamicFee(top - protocol, 1, pairs);
        factory.setDynamicFee(lp, uint64(MAX_FEE_GAMMA), pairs);
        factory.setDynamicFee(0, 0, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryUtilizationKinkBelowCap.selector);
        factory.setUtilizationFee(1, uint16(BPS) - 1, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setUtilizationFee(top - lp - protocol + 1, uint16(BPS), pairs);
        factory.setUtilizationFee(top - lp - protocol, type(uint16).max, pairs);
        factory.setUtilizationFee(0, uint16(BPS), pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPriceDecay.selector);
        factory.setPriceDecay(0, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPriceDecay.selector);
        factory.setPriceDecay(FactoryConstants.MAX_PRICE_DECAY + 1, pairs);
        factory.setPriceDecay(1, pairs);
        factory.setPriceDecay(FactoryConstants.MAX_PRICE_DECAY, pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidSwapPriceTolerance.selector);
        factory.setSwapPriceToleranceBps(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS - 1, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        factory.setFillTicks(0, 0, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        factory.setFillTicks(2, 1, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS + 1, pairs);
        factory.setFillTicks(1, 1, pairs);
        factory.setFillTicks(PairConstants.HARD_MAX_FILL_TICKS, PairConstants.HARD_MAX_FILL_TICKS, pairs);
        vm.expectRevert();
        factory.setMinTokenAmount(true, underTheFloor, pairs);
        factory.setMinTokenAmount(true, underTheFloor + 1, pairs);
        factory.setMinTokenAmount(false, type(uint128).max, pairs);
        _refusesBorrowableOutsideItsRange(pairs);
    }

    function _refusesBorrowableOutsideItsRange(IUniPoolPair[] memory pairs) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: _p(), isToken0: true });
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setBorrowLimitBps(uint16(BPS), pairs);
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setLendBorrowBps(uint16(BPS) + 1, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendFactorExceedsMax.selector);
        factory.setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS + 1, sides);
        factory.setBorrowLimitBps(uint16(BPS) - 1, pairs);
        factory.setBorrowLimitBps(0, pairs);
        factory.setLendBorrowBps(uint16(BPS), pairs);
        factory.setLendBorrowBps(0, pairs);
        factory.setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS, sides);
        factory.setLendFactor(0, sides);
    }

    function test_settings_tightGuardNeedsAWideEnoughTickBuffer() public {
        _openShape(_defaultShape());
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setSwapPriceToleranceBps(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, _pairList());
        assertTrue(
            _guardOn(10_000, DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS), "the guard is set once the buffer fits"
        );
        assertTrue(_guardOn(10_000, FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS), "the tightest guard is set");
    }

    function test_settings_feeSplit_everyFeeAndMakerShare_everyCurve() public {
        _everyShapeEveryCase(FEE_SPLIT, _feeCase, FEE_CASES, true, "fee split");
    }

    function test_settings_feeSplit_everyDynamicFee_everyCurve() public {
        _everyShapeEveryCase(FEE_SPLIT, _dynamicCase, DYNAMIC_CASES, true, "fee split, dynamic fee");
    }

    function test_settings_dynamicSurplusGoesToThePool_everyDynamicFee_everyCurve() public {
        _everyShapeEveryCase(DYNAMIC_SURPLUS, _dynamicCase, DYNAMIC_CASES, true, "dynamic surplus");
    }

    function test_settings_filledOrdersWaitForTheirMaker_everyKeyFee_everyCurve() public {
        _everyShapeEveryCase(COLLECT, _keyFeeCase, KEY_FEE_CASES, true, "collect");
    }

    function test_settings_filledLiquidityOrderRestsOnTheOtherSide_everyKeyFee_everyCurve() public {
        _everyShapeEveryCase(LIQUIDITY_ORDER, _keyFeeCase, KEY_FEE_CASES, true, "liquidity order");
    }

    function test_settings_ordersPricedBetterThanTheCurveFillFirst_everyKeyFee_everyCurve() public {
        _everyShapeEveryCase(OVERTAKEN_FIRST, _keyFeeCase, KEY_FEE_CASES, true, "overtaken orders first");
    }

    function test_settings_curveMovesOnlyUntilTheNextTick_everyKeyFee_threeCurves() public {
        _everyShapeEveryCase(CURVE_TO_NEXT_TICK, _keyFeeCase, KEY_FEE_CASES, false, "curve to the next tick");
    }

    function test_settings_ordersWithoutYieldFillFirst_everyKeyFee_threeCurves() public {
        _everyShapeEveryCase(WITHOUT_YIELD_FIRST, _keyFeeCase, KEY_FEE_CASES, false, "without yield first");
    }

    function test_settings_betterPricedTickFillsFirst_everyKeyFee_threeCurves() public {
        _everyShapeEveryCase(BETTER_TICK_FIRST, _keyFeeCase, KEY_FEE_CASES, false, "better tick first");
    }

    function test_settings_sameKindOrdersShareAFill_everyKeyFee_threeCurves() public {
        _everyShapeEveryCase(PRO_RATA, _keyFeeCase, KEY_FEE_CASES, false, "pro rata");
    }

    function test_settings_plainAndLiquidityOrdersShareAFill_everyKeyFee_threeCurves() public {
        _everyShapeEveryCase(PLAIN_AND_LIQUIDITY, _keyFeeCase, KEY_FEE_CASES, false, "plain and liquidity");
    }

    function test_settings_routedSwapBooksTheDirectSwap_everyKeyFee_threeCurves() public {
        _everyShapeEveryCase(ROUTER, _keyFeeCase, KEY_FEE_CASES, false, "router");
    }

    function test_settings_curveLegPaysTheBandPrice_everyKeyFee_threeCurves() public {
        _everyShapeEveryCase(BAND_PRICE, _keyFeeCase, KEY_FEE_CASES, false, "band price");
    }

    function _decayCase(uint256 k) internal pure returns (Settings memory c_) {
        uint64[5] memory decays = [uint64(1), 12, DefaultPairConfig.PRICE_DECAY, 900, FactoryConstants.MAX_PRICE_DECAY];
        c_ = _baseCase();
        c_.priceDecay = decays[k];
    }

    function test_settings_curveLegPaysTheBandPrice_everyBandSpeed_everyCurve() public {
        _everyShapeEveryCase(BAND_PRICE, _decayCase, 5, true, "band price, band speed");
    }

    function test_settings_bandClosesAtItsSpeed_everyBandSpeed_everyCurve() public {
        _everyShapeEveryCase(BAND_SPEED, _decayCase, 5, true, "band speed");
    }

    function test_settings_bandFollowsANewSpeedAtOnce_everyCurve() public {
        uint64[3] memory decays = [uint64(1), 30, FactoryConstants.MAX_PRICE_DECAY];
        for (uint256 k; k < decays.length; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_bandFollowsANewSpeedAtOnce(_shapeAt(i), d == 0, decays[k])) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|band speed changed while open|new speed", decays[k], "|exercised", ran);
            assertGe(ran, 1, "the change of speed is exercised");
        }
    }

    function test_settings_tickLimit_everyMinimumAndMaximum_everyCurve() public {
        uint16[2][8] memory bounds = [
            [uint16(0), 1],
            [uint16(1), 1],
            [uint16(0), 3],
            [uint16(2), 3],
            [uint16(3), 3],
            [uint16(0), DefaultPairConfig.MAX_FILL_TICKS],
            [uint16(0), PairConstants.HARD_MAX_FILL_TICKS],
            [PairConstants.HARD_MAX_FILL_TICKS, PairConstants.HARD_MAX_FILL_TICKS]
        ];
        for (uint256 k; k < bounds.length; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_tickLimitsAt(_shapeAt(i), d == 0, bounds[k][0], bounds[k][1])) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|tick limit|min", bounds[k][0], "|max", bounds[k][1]);
            console2.log("TABLE|tick limit|exercised", ran);
            assertGe(ran, 1, "every pair of bounds is exercised");
        }
    }

    function test_settings_tickLimit_bestOrdersOnly_limitsOneTwoFour_everyCurve() public {
        uint16[3] memory limits = [uint16(1), 2, 4];
        for (uint256 k; k < limits.length; ++k) {
            uint256 onThePath;
            uint256 overtaken;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    tickLimit = limits[k];
                    if (_exercise(TICK_LIMIT_ON_THE_PATH, _shapeAt(i), d == 0)) ++onThePath;
                    vm.revertToState(root);
                    tickLimit = limits[k];
                    if (_exercise(TICK_LIMIT_OVERTAKEN, _shapeAt(i), d == 0)) ++overtaken;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|best orders only|limit", limits[k]);
            console2.log("TABLE|best orders only|on the path", onThePath, "|overtaken", overtaken);
            assertGe(onThePath, 1, "the limit is exercised on orders on the path");
            assertGe(overtaken, 1, "the limit is exercised on overtaken orders");
        }
    }

    function test_settings_tickLimit_sixtyFourTicksAtMost_everyCurve() public {
        uint256 ran;
        for (uint256 i; i < 10; ++i) {
            for (uint256 d; d < 2; ++d) {
                uint256 freePointer = FrameMemory.mark();
                uint256 root = vm.snapshotState();
                bool ok = _exercise(SIXTY_FOUR_TICKS, _shapeAt(i), d == 0);
                console2.log(string.concat(ok ? "RAN|" : "SKIPPED|", _label(_shapeAt(i), d == 0)));
                if (ok) ++ran;
                vm.revertToStateAndDelete(root);
                FrameMemory.release(freePointer);
            }
        }
        assertGe(ran, 1, "the hard limit of sixty-four ticks is exercised");
    }

    function test_settings_proRata_everyMinimum_everyCurve() public {
        uint256[3] memory parts = [uint256(1250), 5000, 9000];
        for (uint256 k; k < 6; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_proRataUnderAMinimum(_shapeAt(i), d == 0, k, 0, parts[(i + k) % 3])) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|pro rata under a minimum|case", k, "|exercised", ran);
            assertGe(ran, 1, "every minimum is exercised");
        }
    }

    function test_settings_ordersWithYieldWaitForTheMinimum_everyMinimum_everyCurve() public {
        uint256[3] memory parts = [uint256(2500), 4400, 7500];
        for (uint256 k; k < 6; ++k) {
            uint256 ran;
            uint256 yieldFilled;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    for (uint256 p; p < parts.length; ++p) {
                        uint256 freePointer = FrameMemory.mark();
                        uint256 root = vm.snapshotState();
                        if (_yieldStartsOnceTheOthersAreAtTheMinimum(_shapeAt(i), d == 0, k, 0, parts[p], false)) {
                            ++yieldFilled;
                        }
                        ++ran;
                        vm.revertToStateAndDelete(root);
                        FrameMemory.release(freePointer);
                    }
                }
            }
            console2.log("TABLE|yield waits for the minimum|case", k);
            console2.log("TABLE|yield waits for the minimum|runs", ran, "|with a yield fill", yieldFilled);
        }
    }

    function _utilizationCase(uint256 k) internal pure returns (uint24 maxPips_, uint16 kink_, uint16 limitAfter_) {
        (maxPips_, kink_, limitAfter_) = (90_000, uint16(BPS), UNCHANGED);
        if (k == 1) limitAfter_ = 5000;
        if (k == 2) kink_ = type(uint16).max;
        if (k == 3) {
            maxPips_ =
                uint24(_feeEnvelope()) - DefaultPairConfig.LP_SWAP_FEE_PIPS - DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        }
        if (k == 4) limitAfter_ = uint16(BPS) - 1;
        if (k == 5) (maxPips_, limitAfter_) = (1, 0);
    }

    function _utilizationRow(uint256 curve, bool isToken0Out) internal returns (bool every_, uint256[6] memory pips_) {
        every_ = true;
        for (uint256 k; k < 6; ++k) {
            (uint24 maxPips, uint16 kink, uint16 limitAfter) = _utilizationCase(k);
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            bool reached;
            (reached, pips_[k]) =
                _utilizationSurplusAt(_utilizationShape(curve), isToken0Out, maxPips, kink, limitAfter);
            every_ = every_ && reached;
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
        }
    }

    function _assertUtilizationRow(uint256[6] memory pips, string memory what) internal pure {
        console2.log(string.concat("UTILIZATION|", what));
        console2.log("UTILIZATION|base, lower reserve ratio, highest kink", pips[0], pips[1], pips[2]);
        console2.log("UTILIZATION|highest maximum, highest reserve ratio, one pip", pips[3], pips[4], pips[5]);
        assertGe(pips[1], pips[0], string.concat(what, ": a lower reserve ratio starts the surcharge sooner"));
        assertEq(pips[2], 0, string.concat(what, ": at the highest kink the surcharge never starts"));
        assertGe(pips[3], pips[0], string.concat(what, ": a higher maximum never lowers the surcharge"));
        assertLe(pips[4], pips[0], string.concat(what, ": a higher reserve ratio starts the surcharge later"));
        assertLe(pips[5], 1, string.concat(what, ": a maximum of one pip caps the surcharge at one pip"));
    }

    function test_settings_utilizationSurplusGoesToThePool_everyMaximumKinkAndReserveRatio_onePercentGrid() public {
        uint256 rows;
        for (uint256 i; i < 10; ++i) {
            for (uint256 d; d < 2; ++d) {
                (bool every, uint256[6] memory pips) = _utilizationRow(i, d == 0);
                if (!every) continue;
                ++rows;
                _assertUtilizationRow(pips, _label(_utilizationShape(i), d == 0));
            }
        }
        console2.log("TABLE|utilization surplus|pairs exercised at the six values", rows);
        assertGe(rows, 1, "the utilization surcharge is exercised");
    }

    function _lentEscrowCase(uint256 k) internal pure returns (uint16 lendBorrowAfter_, uint32 lendFactorAfter_) {
        (lendBorrowAfter_, lendFactorAfter_) = (UNCHANGED, type(uint32).max);
        if (k == 1) lendBorrowAfter_ = 0;
        if (k == 2) lendBorrowAfter_ = uint16(BPS);
        if (k == 3) lendFactorAfter_ = 0;
        if (k == 4) lendFactorAfter_ = PairConstants.MAX_LEND_FACTOR_BPS;
    }

    function test_settings_utilizationSurplusGoesToThePool_everyLendRatioAndLendFactor_onePercentGrid() public {
        for (uint256 k; k < 5; ++k) {
            (uint16 lendBorrowAfter, uint32 lendFactorAfter) = _lentEscrowCase(k);
            uint256 reached;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    (bool ok, uint256 pips) = _utilizationSurplusWithLentEscrowAt(
                        _utilizationShape(i), d == 0, lendBorrowAfter, lendFactorAfter
                    );
                    if (ok) {
                        ++reached;
                        console2.log("UTILIZATION-LENT|case, curve, surcharge in pips", k, i * 2 + d, pips);
                    }
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|utilization surplus, lent escrow on the side|case", k, "|exercised", reached);
        }
    }

    function testFuzz_settings_utilizationSurplusGoesToThePool_anyLendRatioAndLendFactor(uint256 seed) public {
        _drawnRun(ANY_UTILIZATION_WITH_LENT, _mix(seed, 1));
    }

    function test_census_utilizationWithLentEscrow() public {
        _countOfKind(ANY_UTILIZATION_WITH_LENT, "utilization surplus, lent escrow on the side");
    }

    function test_settings_rulesUnderThePriceGuard_everyTolerance_everyCurve() public {
        uint16[5] memory tolerances = [
            FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS,
            DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS,
            20_000,
            type(uint16).max - 1,
            type(uint16).max
        ];
        for (uint256 k; k < tolerances.length; ++k) {
            uint256 landed;
            uint256 refused;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    (bool ok, bool no) = _rulesUnderTheGuard(_shapeAt(i), d == 0, tolerances[k]);
                    if (ok) ++landed;
                    if (no) ++refused;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|price guard|tolerance", tolerances[k]);
            console2.log("TABLE|price guard|landed", landed, "|refused, tick fill landed", refused);
            assertGe(landed + refused, 1, "every tolerance is exercised");
        }
    }

    function test_settings_tickFillRefusedWhileTheBandIsWiderThanANewTolerance() public {
        _openShape(_utilizationShape(0));
        uint128 wall = _wallSize(true);
        int24 tick = _tickAway(true, 60);
        (bool placed,) = _placeStrict(maker, true, wall, tick, false);
        assertTrue(placed, "the order is placed");
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
        uint256 tolerance = FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS;
        for (uint256 i; i < 40 && _bandGap(true) * BPS <= pair.spotWad() * tolerance * 2; ++i) {
            assertTrue(_curveOnlySwap(uint128(_reserveIn(true) / 40), true), "a swap moves the price");
        }
        assertGt(_bandGap(true) * BPS, pair.spotWad() * tolerance * 2, "the band is open twice as wide as the guard");
        assertGt(pair.spotWad(), TickMath._calcPriceAtTick(tick, grid), "the price has not reached the order");
        (bool found, uint128 amountIn) = _amountForTickOut(true, tick, wall / 2);
        assertTrue(found, "the tick fill is sized");
        assertTrue(_guardOn(10_000, FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS), "the tightest guard is set");
        (bool quoted,,) = _quotedFill(true, tick, amountIn);
        (Run memory r,,) = _fillRun(true, tick, amountIn);
        assertEq(r.ok, quoted, "the quote lands exactly when the tick fill does");
        assertFalse(r.ok, "the tick fill is refused while the band is wider than the tolerance");
        assertEq(bytes4(r.ret), IUniPoolPairCore.UniPoolPairExcessiveSpread.selector, "the price guard refuses it");
        _nextBlock(_p().getPriceDecay() + 1);
        (r,,) = _fillFlow(true, tick, amountIn, "tick fill once the band is back");
        assertTrue(r.ok, "the tick fill lands once the band is back on the spot");
    }

    function testFuzz_settings_feeSplit_anySettings(uint256 shapeSeed, uint256 settingsSeed, bool isToken0Out) public {
        _fuzzAt(FEE_SPLIT, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_dynamicSurplusGoesToThePool_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(DYNAMIC_SURPLUS, shapeSeed, settingsSeed, isToken0Out, true);
    }

    function dynamicOnAgainstOff(bool isToken0Out, uint128 amountIn, string memory what)
        external
        returns (uint256 surchargePips_)
    {
        surchargePips_ = _dynamicOnAgainstOff(isToken0Out, amountIn, what);
    }

    function _dynamicSurplusDrawTheCurveCannotPayWithTheFeeOff() internal returns (Shape memory s_, uint128 amountIn_) {
        settings = _drawDynamic(32_095_468_308_603_329_057_375_777_695_204_117_350_341_280_774_737_694_407);
        s_ = _seededShape(_mix(95_780_971_304_118_053_647_396_689_196_894_324_965_184_982_401_323_154_227, 77));
        assertFalse(
            _dynamicSurplusAtSettings(s_, false), "a swap the curve cannot pay with the fee off exercises nothing"
        );
        bool found;
        (found, amountIn_) = _amountForWallOut(false, _wallSize(false));
        assertTrue(found, "with the dynamic fee on, a swap takes the order whole");
    }

    function test_settings_dynamicSurplus_aSwapTheCurveCannotPayWithTheFeeOff_isNotExercised() public {
        (, uint128 amountIn) = _dynamicSurplusDrawTheCurveCannotPayWithTheFeeOff();
        assertTrue(_pastTheCurveWithTheDynamicFeeOff(false, amountIn), "the fee-off quote refuses for liquidity");
        uint256 snap = vm.snapshotState();
        assertTrue(this.recordSwap(false, amountIn, 0, false, 0).ok, "with the dynamic fee on, the swap lands");
        vm.revertToStateAndDelete(snap);
        factory.setDynamicFee(0, 0, _pairList());
        Run memory off = this.recordSwap(false, amountIn, 0, false, 0);
        assertFalse(off.ok, "with the dynamic fee off, the swap is refused");
        assertEq(
            bytes4(off.ret),
            IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector,
            "the curve cannot pay the larger net input"
        );
    }

    function test_settings_dynamicSurplus_aFeeOffRefusalOtherThanLiquidity_failsTheRule() public {
        (Shape memory s, uint128 amountIn) = _dynamicSurplusDrawTheCurveCannotPayWithTheFeeOff();
        vm.mockCallRevert(
            address(pair),
            abi.encodeWithSignature("quoteAmountOut(bool,uint128)", false, amountIn),
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector)
        );
        assertFalse(_pastTheCurveWithTheDynamicFeeOff(false, amountIn), "another refusal is not the curve's limit");
        vm.clearMockedCalls();
        string memory what = _label(s, false);
        vm.expectRevert(bytes(string.concat(what, ", dynamic fee off: the swap lands")));
        this.dynamicOnAgainstOff(false, amountIn, what);
    }

    function testFuzz_settings_filledOrdersWaitForTheirMaker_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(COLLECT, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_filledLiquidityOrderRestsOnTheOtherSide_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(LIQUIDITY_ORDER, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_ordersPricedBetterThanTheCurveFillFirst_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(OVERTAKEN_FIRST, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_curveMovesOnlyUntilTheNextTick_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(CURVE_TO_NEXT_TICK, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_ordersWithoutYieldFillFirst_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(WITHOUT_YIELD_FIRST, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_betterPricedTickFillsFirst_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(BETTER_TICK_FIRST, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_sameKindOrdersShareAFill_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(PRO_RATA, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_plainAndLiquidityOrdersShareAFill_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(PLAIN_AND_LIQUIDITY, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_routedSwapBooksTheDirectSwap_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(ROUTER, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_curveLegPaysTheBandPrice_anyBandSpeed(uint256 seed) public {
        vm.assume(_drawnRun(ANY_BAND_PRICE, _mix(seed, 1)));
    }

    function testFuzz_settings_bandClosesAtItsSpeed_anyBandSpeed(uint256 seed) public {
        vm.assume(_drawnRun(ANY_BAND_SPEED, _mix(seed, 1)));
    }

    function testFuzz_settings_bandFollowsANewSpeedAtOnce_anyBandSpeed(uint256 seed) public {
        vm.assume(_drawnRun(ANY_NEW_BAND_SPEED, _mix(seed, 1)));
    }

    function testFuzz_settings_tickLimit_anyMinimumAndMaximum(uint256 seed) public {
        vm.assume(_drawnRun(ANY_TICK_LIMIT, _mix(seed, 1)));
    }

    function testFuzz_settings_proRata_anyMinimum(uint256 seed) public {
        vm.assume(_drawnRun(ANY_MINIMUM_PRO_RATA, _mix(seed, 1)));
    }

    function testFuzz_settings_ordersWithYieldWaitForTheMinimum_anyMinimum(uint256 seed) public {
        vm.assume(_drawnRun(ANY_MINIMUM_YIELD, _mix(seed, 1)));
    }

    function testFuzz_settings_utilizationSurplusGoesToThePool_anyMaximumKinkAndReserveRatio(uint256 seed) public {
        vm.assume(_drawnRun(ANY_UTILIZATION, _mix(seed, 1)));
    }

    function testFuzz_settings_rulesUnderThePriceGuard_anyTolerance(uint256 seed) public {
        vm.assume(_drawnRun(ANY_GUARD, _mix(seed, 1)));
    }

    function test_census_feeSplit() public {
        _census(FEE_SPLIT, false, "fee split");
    }

    function test_census_dynamicSurplus() public {
        _census(DYNAMIC_SURPLUS, true, "dynamic surplus");
    }

    function test_census_collect() public {
        _census(COLLECT, false, "collect");
    }

    function test_census_liquidityOrder() public {
        _census(LIQUIDITY_ORDER, false, "liquidity order");
    }

    function test_census_overtakenOrdersFirst() public {
        _census(OVERTAKEN_FIRST, false, "overtaken orders first");
    }

    function test_census_curveToTheNextTick() public {
        _census(CURVE_TO_NEXT_TICK, false, "curve to the next tick");
    }

    function test_census_withoutYieldFirst() public {
        _census(WITHOUT_YIELD_FIRST, false, "without yield first");
    }

    function test_census_betterTickFirst() public {
        _census(BETTER_TICK_FIRST, false, "better tick first");
    }

    function test_census_proRata() public {
        _census(PRO_RATA, false, "pro rata");
    }

    function test_census_plainAndLiquidity() public {
        _census(PLAIN_AND_LIQUIDITY, false, "plain and liquidity");
    }

    function test_census_router() public {
        _census(ROUTER, false, "router");
    }

    function test_census_bandPrice_anyBandSpeed() public {
        _censusOfKind(ANY_BAND_PRICE, "band price, any band speed");
    }

    function test_census_bandSpeed() public {
        _censusOfKind(ANY_BAND_SPEED, "band speed");
    }

    function test_census_newBandSpeed() public {
        _censusOfKind(ANY_NEW_BAND_SPEED, "band speed changed while open");
    }

    function test_census_tickLimit() public {
        _censusOfKind(ANY_TICK_LIMIT, "tick limit");
    }

    function test_census_proRataUnderAMinimum() public {
        _censusOfKind(ANY_MINIMUM_PRO_RATA, "pro rata under a minimum");
    }

    function test_census_ordersWithYieldWaitForTheMinimum() public {
        _censusOfKind(ANY_MINIMUM_YIELD, "yield waits for the minimum, runs with a yield fill");
    }

    function test_census_priceGuard() public {
        _censusOfKind(ANY_GUARD, "price guard");
    }

    function test_census_utilization() public {
        _censusOfKind(ANY_UTILIZATION, "utilization surplus");
    }

    function test_settings_aRaisedMinimum_orderWithoutYieldStopsAtTheMinimum_thenTheOrderWithYieldFills_everyCurve()
        public
    {
        _everyShape(_aRaisedMinimumStopsTheOrderWithoutYieldAtTheMinimum, 1);
    }

    function _everyRaisedMinimumEveryCurve(bool overtaken) internal {
        for (uint256 k; k < 3; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_aSwapTooSmallForTheWholeOrderLeavesItWhole(
                            _shapeAt(i), d == 0, overtaken, overtaken ? 2500 : 5000, k, 0
                        )) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|swap too small for the whole order|minimum case", k, "|exercised", ran);
            assertGe(ran, 1, "every raised minimum is exercised");
        }
    }

    function test_settings_aRaisedMinimum_swapTooSmallForTheWholeOrderGoesPastIt_everyCurve() public {
        _everyRaisedMinimumEveryCurve(false);
    }

    function test_settings_aRaisedMinimum_swapTooSmallForTheWholeOvertakenOrderSkipsIt_everyCurve() public {
        _everyRaisedMinimumEveryCurve(true);
    }

    function test_settings_aRaisedMinimum_filledLiquidityOrderProceedsUnderItWaitIdle_everyCurve() public {
        _everyShape(_proceedsUnderTheOtherMinimumWaitIdle, 1);
    }

    function testFuzz_settings_aRaisedMinimum_orderWithoutYieldStopsAtTheMinimum_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        vm.assume(_aRaisedMinimumStopsTheOrderWithoutYieldAtTheMinimum(_seededShape(shapeSeed), isToken0Out));
    }

    function testFuzz_settings_aRaisedMinimum_swapTooSmallForTheWholeOrderLeavesItWhole_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out,
        uint256 pick
    ) public {
        vm.assume(
            _aSwapTooSmallForTheWholeOrderLeavesItWhole(
                _seededShape(shapeSeed), isToken0Out, pick % 2 == 0, 1000 + (pick >> 8) % 8001, 3, pick >> 32
            )
        );
    }

    function testFuzz_settings_aRaisedMinimum_filledLiquidityOrderProceedsUnderItWaitIdle_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out
    ) public {
        vm.assume(_proceedsUnderTheOtherMinimumWaitIdle(_seededShape(shapeSeed), isToken0Out));
    }

    function _thresholdShape(uint256 curve, bool dynamicFee) internal pure returns (Shape memory s_) {
        s_ = _utilizationShape(curve);
        if (dynamicFee) s_.fee = DYNAMIC_FEE;
    }

    function _underTheThresholdCase(uint256 k)
        internal
        pure
        returns (uint24 maxPips_, uint16 kink_, uint256 borrowBps_, bool dynamicFee_)
    {
        (maxPips_, kink_, borrowBps_) = (90_000, uint16(BPS), 4000);
        if (k == 1) borrowBps_ = 0;
        if (k == 2) borrowBps_ = 7000;
        if (k == 3) {
            maxPips_ =
                uint24(_feeEnvelope()) - DefaultPairConfig.LP_SWAP_FEE_PIPS - DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        }
        if (k == 4) maxPips_ = 1;
        if (k == 5) (kink_, borrowBps_) = (type(uint16).max, 8400);
        if (k == 6) dynamicFee_ = true;
    }

    function test_settings_utilizationSurcharge_underTheThresholdTheSwapPaysExactlyTheBaseFee_onePercentGrid() public {
        for (uint256 k; k < 7; ++k) {
            (uint24 maxPips, uint16 kink, uint256 borrowBps, bool dynamicFee) = _underTheThresholdCase(k);
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_underTheThresholdTheSwapPaysTheBaseFee(
                            _thresholdShape(i, dynamicFee), d == 0, maxPips, kink, borrowBps
                        )) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|under the threshold, base fee|case", k, "|exercised", ran);
            assertGe(ran, 1, "every case under the threshold is exercised");
        }
    }

    function test_settings_utilizationSurcharge_underTheThresholdTheSwapPaysExactlyTheBaseFee_everyGrid() public {
        uint256[2] memory borrows = [uint256(0), 4000];
        for (uint256 k; k < borrows.length; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_underTheThresholdTheSwapPaysTheBaseFee(_shapeAt(i), d == 0, 90_000, uint16(BPS), borrows[k])) {
                        ++ran;
                    }
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|under the threshold, base fee, every grid|borrow target", borrows[k], "|exercised", ran);
            assertGe(ran, 1, "every grid is exercised under the threshold");
        }
    }

    function test_settings_utilizationSurcharge_bringingTheBorrowedTokenBackPaysExactlyTheBaseFee_onePercentGrid()
        public
    {
        uint24 top =
            uint24(_feeEnvelope()) - DefaultPairConfig.LP_SWAP_FEE_PIPS - DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        uint24[4] memory maxima = [uint24(90_000), top, 1, 90_000];
        uint16[4] memory limits = [uint16(5000), 5000, 7000, 0];
        for (uint256 k; k < 4; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_bringingTheBorrowedTokenBackPaysTheBaseFee(_utilizationShape(i), d == 0, maxima[k], limits[k]))
                    {
                        ++ran;
                    }
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|bringing the borrowed token back, base fee|case", k, "|exercised", ran);
            assertGe(ran, 1, "every case past the threshold is exercised");
        }
    }

    function testFuzz_settings_utilizationSurcharge_startsPastTheThreshold_onTheTokenTakenOutOnly(uint256 seed) public {
        vm.assume(_drawnThreshold(_mix(seed, 1)));
    }

    function test_settings_protocolFeeIsTheSameAmount_withTheDynamicFeeUpAndUnderTheSurcharge_onePercentGrid() public {
        uint24[2] memory rates = [DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS, 100_000];
        for (uint256 k; k < rates.length; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_protocolFeeIsTheSameAmount(_utilizationShape(i), d == 0, rates[k])) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|protocol fee is the same amount|protocol rate", rates[k], "|exercised", ran);
            assertGe(ran, 1, "every protocol rate is exercised");
        }
    }

    function testFuzz_settings_protocolFeeIsTheSameAmount_anyProtocolRate(uint256 seed) public {
        vm.assume(
            _protocolFeeIsTheSameAmount(
                _utilizationShape(_mix(seed, 11) % 10), seed % 2 == 0, uint24(_edge(_mix(seed, 2), 0, 160_000))
            )
        );
    }

    function test_settings_takerAskingForNoTick_fillsThePairMinimumOfTicks_everyCurve() public {
        uint16[2][6] memory cases =
            [[uint16(3), 3], [uint16(0), 3], [uint16(2), 3], [uint16(3), 2], [uint16(1), 1], [uint16(64), 3]];
        for (uint256 k; k < cases.length; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_aTakerAskingForNoTick(_shapeAt(i), d == 0, cases[k][0], cases[k][1])) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|taker asking for no tick|pair minimum", cases[k][0], "|ticks of orders", cases[k][1]);
            console2.log("TABLE|taker asking for no tick|exercised", ran);
            assertGe(ran, 1, "every pair minimum is exercised");
        }
    }

    function testFuzz_settings_takerAskingForNoTick_fillsThePairMinimumOfTicks_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out,
        uint256 pick
    ) public {
        uint16 minTicks = pick % 8 == 7 ? PairConstants.HARD_MAX_FILL_TICKS : uint16(pick % 8);
        vm.assume(_aTakerAskingForNoTick(_seededShape(shapeSeed), isToken0Out, minTicks, 1 + (pick >> 8) % 5));
    }

    function test_settings_openBand_orderInsideTheBandFillsFirst_everyKeyFee_threeCurves() public {
        for (uint256 kind; kind < 3; ++kind) {
            openBandKind = kind;
            _everyShapeEveryCase(
                OPEN_BAND_ORDER, _keyFeeCase, KEY_FEE_CASES, false, string.concat("open band", _kindName(kind))
            );
        }
    }

    function _openBandSpeedCase(uint256 k) internal pure returns (Settings memory c_) {
        c_ = _decayCase(k + 1);
    }

    function test_settings_openBand_orderInsideTheBandFillsFirst_bandOnItsWayBack_everyBandSpeed_everyCurve() public {
        openBandKind = 3;
        _everyShapeEveryCase(OPEN_BAND_ORDER, _openBandSpeedCase, 4, true, "open band, band on its way back");
    }

    function test_settings_openBand_filledLiquidityOrderTakenBackFirst_everyFeeAndMakerShare_threeCurves() public {
        _everyShapeEveryCase(OPEN_BAND_REPOSTED, _feeCase, FEE_CASES, false, "open band, liquidity order taken back");
    }

    function testFuzz_settings_openBand_orderInsideTheBandFillsFirst_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        openBandKind = _mix(settingsSeed, 21) % 6;
        _fuzzAt(OPEN_BAND_ORDER, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_openBand_filledLiquidityOrderTakenBackFirst_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        openBandKind = _mix(settingsSeed, 21) % 2 == 0 ? 0 : 3;
        _fuzzAt(OPEN_BAND_REPOSTED, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function _assertTheSmallSwapAtThePeg(uint256 row, FeeGap memory g, string memory what) internal pure {
        if (row == 2) {
            for (uint256 k; k < 4; ++k) {
                assertEq(g.bySize[k], g.top, string.concat(what, ": at the smallest gamma every swap pays the maximum"));
            }
            assertEq(g.byStart[2], g.top, string.concat(what, ": at the smallest gamma every swap pays the maximum"));
        } else if (row == 4) {
            for (uint256 k; k < 4; ++k) {
                assertEq(g.bySize[k], g.base, string.concat(what, ": a maximum equal to the base fee is a fixed fee"));
            }
            assertEq(g.byStart[2], g.base, string.concat(what, ": a maximum equal to the base fee is a fixed fee"));
        } else {
            assertEq(
                g.bySize[0], g.base + 1, string.concat(what, ": at the peg a small swap pays the base fee, rounded up")
            );
            assertGt(
                g.bySize[3], g.bySize[0], string.concat(what, ": a swap of a twentieth pays more than a small one")
            );
            assertGt(g.byStart[2], g.byStart[0], string.concat(what, ": far from the peg a small swap pays more"));
        }
    }

    function _assertTheDefaultCurveRow(uint256 row, FeeGap memory g) internal pure {
        uint256[7][5] memory pinned = [
            [uint256(50_001), 50_043, 54_063, 100_772, 50_001, 53_832, 97_959],
            [uint256(50_001), 50_001, 50_035, 50_873, 50_001, 50_034, 50_821],
            [uint256(399_999), 399_999, 399_999, 399_999, 399_999, 399_999, 399_999],
            [uint256(2), 175, 16_667, 208_293, 2, 16_431, 185_351],
            [uint256(50_000), 50_000, 50_000, 50_000, 50_000, 50_000, 50_000]
        ];
        for (uint256 k; k < 4; ++k) {
            assertEq(g.bySize[k], pinned[row][k], "default curve: the fee of each size, in pips, as measured");
        }
        for (uint256 p; p < 3; ++p) {
            assertEq(g.byStart[p], pinned[row][4 + p], "default curve: the fee further from the peg, as measured");
        }
    }

    function test_settings_dynamicFee_risesWithTheGapToThePeg_atTheBoundsOfItsSettings_everyCurve() public {
        for (uint256 row; row < 5; ++row) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    Shape memory s = _shapeAt(i);
                    (bool ok, FeeGap memory g) = _feeAlongTheGap(s, d == 0, _dynamicFeeRow(row));
                    if (ok) {
                        ++ran;
                        console2.log(string.concat("FEEGAP|row ", vm.toString(row), "|", _label(s, d == 0)));
                        console2.log("FEEGAP|base, top, small", g.base, g.top, g.bySize[0]);
                        console2.log("FEEGAP|sizes", g.bySize[1], g.bySize[2], g.bySize[3]);
                        console2.log("FEEGAP|further from the peg", g.byStart[1], g.byStart[2]);
                        _assertTheSmallSwapAtThePeg(row, g, _label(s, d == 0));
                        if (i == 4) _assertTheDefaultCurveRow(row, g);
                    }
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|dynamic fee along the gap to the peg|row", row, "|exercised", ran);
            assertEq(ran, 20, "the dynamic fee is measured on every curve, both ways");
        }
    }

    function testFuzz_settings_dynamicFee_risesWithTheGapToThePeg_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        Settings memory c = _drawDynamic(settingsSeed);
        c.utilizationMax = 0;
        (bool ran,) = _feeAlongTheGap(_seededShape(shapeSeed), isToken0Out, c);
        vm.assume(ran);
    }

    function test_settings_lentOrderFilledBySwap_exitsExactlyWhatAHandCancelPays_everyLendSetting_everyCurve() public {
        uint256[3] memory regimes;
        for (uint256 row; row < 12; ++row) {
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    LentExit memory x = _lentExitAtSetting(_utilizationShape(i), d == 0, row);
                    if (x.placed) ++regimes[x.handWhole != 0 ? 0 : x.bySwap != 0 ? 1 : 2];
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
        }
        console2.log("LENTEXIT|regimes: whole, part, nothing", regimes[0], regimes[1], regimes[2]);
        assertGe(regimes[0], 84, "the swap takes lent orders whole under most settings");
        assertGe(regimes[1], 31, "the swap takes part of lent orders under a lowered reserve ratio");
        assertGe(regimes[2], 53, "nothing leaves a lent order when the reserve ratio leaves no room");
    }

    function testFuzz_settings_lentOrderFilledBySwap_exitsExactlyWhatAHandCancelPays_anyLendSetting(
        uint256 shapeSeed,
        uint256 seed,
        bool isToken0Out
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openShape(s);
        uint16 limit = _mix(seed, 1) % 3 == 0 ? UNCHANGED : uint16(_edge(_mix(seed, 2), 0, BPS - 1));
        uint16 lendBorrow = _mix(seed, 3) % 3 == 0 ? UNCHANGED : uint16(_edge(_mix(seed, 4), 0, BPS));
        uint32 factor = _mix(seed, 5) % 3 == 0
            ? type(uint32).max
            : uint32(_edge(_mix(seed, 6), 0, PairConstants.MAX_LEND_FACTOR_BPS));
        LentExit memory x = _lentExitAt(isToken0Out, limit, lendBorrow, factor);
        if (x.placed) _assertTheFillExitsWhatTheHandCancelPays(x, _shapeName(s));
    }

    function test_settings_fillTickBooksWhatASwapBooks_everyFeeAndMakerShare_everyCurve() public {
        _everyShapeEveryCase(TICK_FILL_EQUALS_SWAP, _feeCase, FEE_CASES, true, "tick fill equals swap");
    }

    function test_settings_fillTickBooksWhatASwapBooks_everyDynamicFee_everyCurve() public {
        _everyShapeEveryCase(
            TICK_FILL_EQUALS_SWAP, _dynamicCase, DYNAMIC_CASES, true, "tick fill equals swap, dynamic fee"
        );
    }

    function test_settings_anyoneFillsATickThePriceHasNotReached_everyKeyFee_everyCurve() public {
        _everyShapeEveryCase(TICK_FILL_AHEAD, _keyFeeCase, KEY_FEE_CASES, true, "tick fill ahead of the price");
    }

    function test_settings_anyoneFillsATickThePriceHasNotReached_everyDynamicFee_everyCurve() public {
        _everyShapeEveryCase(
            TICK_FILL_AHEAD, _dynamicCase, DYNAMIC_CASES, true, "tick fill ahead of the price, dynamic fee"
        );
    }

    function test_settings_fillTickFillsOrdersWithoutYieldFirst_everyKeyFee_everyCurve() public {
        _everyShapeEveryCase(
            TICK_FILL_WITHOUT_YIELD_FIRST, _keyFeeCase, KEY_FEE_CASES, true, "tick fill, without yield first"
        );
    }

    function test_settings_oversizedTickFillPaysForWhatItTakes_everyFeeAndMakerShare_everyCurve() public {
        _everyShapeEveryCase(TICK_FILL_OVERSIZED, _feeCase, FEE_CASES, true, "oversized tick fill");
    }

    function test_settings_oversizedTickFillPaysForWhatItTakes_everyDynamicFee_everyCurve() public {
        _everyShapeEveryCase(TICK_FILL_OVERSIZED, _dynamicCase, DYNAMIC_CASES, true, "oversized tick fill, dynamic fee");
    }

    function testFuzz_settings_oversizedTickFillPaysForWhatItTakes_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(TICK_FILL_OVERSIZED, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function test_census_oversizedTickFill() public {
        _census(TICK_FILL_OVERSIZED, false, "oversized tick fill");
    }

    function test_settings_fillTickBooksWhatASwapBooks_underAnActiveSurcharge_onePercentGrid() public {
        uint24 top =
            uint24(_feeEnvelope()) - DefaultPairConfig.LP_SWAP_FEE_PIPS - DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        uint24[3] memory maxima = [uint24(90_000), 90_000, top];
        uint16[3] memory limits = [UNCHANGED, 5000, 5000];
        for (uint256 k; k < 3; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_tickFillEqualsSwapUnderTheSurcharge(_utilizationShape(i), d == 0, maxima[k], limits[k])) {
                        ++ran;
                    }
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|tick fill equals swap, surcharge active|case", k, "|exercised", ran);
        }
    }

    function testFuzz_settings_fillTickBooksWhatASwapBooks_underAnActiveSurcharge(uint256 seed) public {
        _drawnRun(ANY_SURCHARGED_TICK_FILL, _mix(seed, 1));
    }

    function test_census_fillTickUnderAnActiveSurcharge() public {
        _countOfKind(ANY_SURCHARGED_TICK_FILL, "tick fill equals swap, surcharge active");
    }

    function test_settings_fillTick_anOrderUnderARaisedMinimumFillsOnlyWhole_everyCurve() public {
        _everyShape(_tickFillOfAnOrderUnderTheMinimum, 1);
    }

    function test_settings_fillTick_ordersWithYieldWaitForTheMinimum_everyMinimum_everyCurve() public {
        uint256[3] memory parts = [uint256(2500), 4400, 7500];
        for (uint256 k; k < 6; ++k) {
            uint256 ran;
            uint256 yieldFilled;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    for (uint256 p; p < parts.length; ++p) {
                        uint256 freePointer = FrameMemory.mark();
                        uint256 root = vm.snapshotState();
                        if (_yieldStartsOnceTheOthersAreAtTheMinimum(_shapeAt(i), d == 0, k, 0, parts[p], true)) {
                            ++yieldFilled;
                        }
                        ++ran;
                        vm.revertToStateAndDelete(root);
                        FrameMemory.release(freePointer);
                    }
                }
            }
            console2.log("TABLE|tick fill, yield waits for the minimum|case", k);
            console2.log("TABLE|tick fill, yield waits for the minimum|runs", ran, "|with a yield fill", yieldFilled);
        }
    }

    function testFuzz_settings_fillTickBooksWhatASwapBooks_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(TICK_FILL_EQUALS_SWAP, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_anyoneFillsATickThePriceHasNotReached_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(TICK_FILL_AHEAD, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_fillTickFillsOrdersWithoutYieldFirst_anySettings(
        uint256 shapeSeed,
        uint256 settingsSeed,
        bool isToken0Out
    ) public {
        _fuzzAt(TICK_FILL_WITHOUT_YIELD_FIRST, shapeSeed, settingsSeed, isToken0Out, false);
    }

    function testFuzz_settings_fillTick_ordersWithYieldWaitForTheMinimum_anyMinimum(uint256 seed) public {
        vm.assume(_drawnRun(ANY_MINIMUM_YIELD_TICK_FILL, _mix(seed, 1)));
    }

    function test_census_fillTick_ordersWithYieldWaitForTheMinimum() public {
        _censusOfKind(ANY_MINIMUM_YIELD_TICK_FILL, "tick fill, yield waits for the minimum, runs with a yield fill");
    }

    function test_census_fillTickEqualsSwap() public {
        _census(TICK_FILL_EQUALS_SWAP, false, "tick fill equals swap");
    }

    function test_census_fillTickAheadOfThePrice() public {
        _census(TICK_FILL_AHEAD, false, "tick fill ahead of the price");
    }

    function test_census_fillTickWithoutYieldFirst() public {
        _census(TICK_FILL_WITHOUT_YIELD_FIRST, false, "tick fill, without yield first");
    }

    function test_settings_fillTick_aRaisedMinimum_leavesNothingOrTheMinimumOnTheTick_everyCurve() public {
        for (uint256 k; k < 5; ++k) {
            uint256 ran;
            for (uint256 i; i < 10; ++i) {
                for (uint256 d; d < 2; ++d) {
                    uint256 freePointer = FrameMemory.mark();
                    uint256 root = vm.snapshotState();
                    if (_tickFillOfHalfAnOrderAtARaisedMinimum(_shapeAt(i), d == 0, k, 0)) ++ran;
                    vm.revertToStateAndDelete(root);
                    FrameMemory.release(freePointer);
                }
            }
            console2.log("TABLE|tick fill of half an order under a raised minimum|case", k, "|exercised", ran);
            assertGe(ran, 1, "every raised minimum is exercised");
        }
    }

    function testFuzz_settings_fillTick_aRaisedMinimum_leavesNothingOrTheMinimumOnTheTick_anyMatrixPair(
        uint256 shapeSeed,
        bool isToken0Out,
        uint256 seed
    ) public {
        vm.assume(_tickFillOfHalfAnOrderAtARaisedMinimum(_seededShape(shapeSeed), isToken0Out, 5, seed));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSwapSettingsExamples is HumanSpecSwapSettingsFixture {
    function _sayFlow(string memory what, Flow memory f) internal pure {
        _say(string.concat(what, ": taker pays"), f.d.amountIn);
        _say(string.concat(what, ": fee paid by the taker"), uint256(f.d.protocolFee) + f.d.lpFee + f.d.makerFee);
        _say(string.concat(what, ": fee to the protocol"), f.d.protocolFee);
        _say(string.concat(what, ": fee kept by the LPs"), f.d.lpFee);
        _say(string.concat(what, ": fee to the makers"), f.d.makerFee);
        for (uint256 i; i < f.fills; ++i) {
            string memory who = string.concat(what, f.each[i].isLent ? ", order with yield" : ", order without yield");
            _say(string.concat(who, ": sold"), f.each[i].filledInput);
            _say(string.concat(who, ": proceeds at the tick price"), f.each[i].makerOutput);
            _say(string.concat(who, ": fee earned"), f.each[i].makerFee);
        }
    }

    function _hundredOfFee(bool lent, uint24 lentShare, uint24 nonLentShare) internal returns (Flow memory f_) {
        _openShape(_defaultShape());
        settings = _baseCase();
        (settings.lp, settings.protocol) = (10_000, 0);
        (settings.makerLent, settings.makerNonLent) = (lentShare, nonLentShare);
        _applySettings();
        int24 tick = _tickAway(true, 2);
        (bool placed,) = _placeStrict(lent ? maker2 : maker, true, _wallSize(true), tick, lent);
        assertTrue(placed, "the order is placed");
        assertTrue(_pushPast(true, tick - 1), "the price passes the order");
        f_ = _swapFlow(true, uint128(10_000 * _unit(false)), "ten thousand sent, one per cent of fee");
        assertEq(f_.fills, 1, "the order fills");
        _assertEveryFillPaysItsMaker(f_, true, tick, "hundred of fee");
        _assertFeeRates(f_.d, "hundred of fee");
    }

    function test_example_hundredOfFee_orderWithoutYieldAtNinetyPerCent() public {
        Flow memory f = _hundredOfFee(false, 100_000, 900_000);
        _sayFlow("without yield, 90 %", f);
        assertEq(uint256(f.d.lpFee) + f.d.makerFee, 100e18, "the taker pays one hundred of fee");
        assertApproxEqAbs(f.d.makerFee, 89.1e18, 1e12, "the maker receives ninety per cent of the base fee on its net");
        assertApproxEqAbs(f.d.lpFee, 10.9e18, 1e12, "the LPs keep the rest");
    }

    function test_example_hundredOfFee_orderWithYieldAtTenThenTwentyPerCent() public {
        uint256 root = vm.snapshotState();
        _sayFlow("with yield, 10 %", _hundredOfFee(true, 100_000, 900_000));
        vm.revertToState(root);
        _sayFlow("with yield, 20 %", _hundredOfFee(true, 200_000, 900_000));
        vm.revertToStateAndDelete(root);
        _sayFlow("with yield, 90 %, without yield 10 %", _hundredOfFee(true, 900_000, 100_000));
    }

    function test_example_oversizedTickFill_dynamicFee() public {
        _openShape(_defaultShape());
        settings = _dynamicCase(0);
        _applySettings();
        uint128 wall = _wallSize(true);
        int24 tick = _tickAway(true, 4);
        (bool placed,) = _placeStrict(maker, true, wall, tick, false);
        assertTrue(placed, "the order is placed");
        (bool found, uint128 amountIn) = _amountForTickOut(true, tick, wall);
        assertTrue(found, "the tick fill is sized");
        uint256 snap = vm.snapshotState();
        (Run memory r, Flow memory f, uint128 used) = _fillFlow(true, tick, 3 * amountIn, "oversized tick fill");
        _say("oversized: filler offers token1", 3 * uint256(amountIn));
        _say("oversized: filler is charged token1", used);
        _say("oversized: filler receives token0", r.out);
        _say("oversized: maker proceeds at the tick price", f.each[0].makerOutput);
        _say("oversized: fee paid by the filler", used - f.each[0].makerOutput);
        vm.revertToState(snap);
        Flow memory sameSize = _swapFlow(true, used, "swap of what the fill paid");
        console2.log("EXAMPLE|fee rate of a swap of the same amount, in pips =", sameSize.d.totalSwapFeePips);
        _say("fee a swap of the same amount pays", uint256(used) * sameSize.d.totalSwapFeePips / ONE_PIPS);
        vm.revertToStateAndDelete(snap);
        (r, f, used) = _fillFlow(true, tick, amountIn, "tick fill sized for the order");
        _say("sized for the order: filler is charged token1", used);
        _say("sized for the order: filler receives token0", r.out);
        _say("sized for the order: fee paid by the filler", used - f.each[0].makerOutput);
    }
}
