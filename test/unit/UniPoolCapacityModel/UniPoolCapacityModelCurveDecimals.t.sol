// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { TickGrid } from "../../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolCapacityModelCurve } from "../../../src/models/UniPoolCapacityModelCurve.sol";
import { deployUniPoolCapacityModelCurve } from "../../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

contract UniPoolCapacityModelCurveDecimalsTest is Test {
    uint256 internal constant TOLERANCE = 1e15;

    UniPoolCapacityModelCurve internal curveModel;

    uint256 internal constant TOKEN0_LOAN_PEG_PRICE = 320;

    int24 internal constant PRICED_AT_PAR_TICK = OnePercentGrid.MIN_TICK + 120;

    uint16 internal constant WIDE_RANGE_SIZE = 250;

    int24 internal constant WIDE_RANGE_TICK = OnePercentGrid.MIN_TICK + 200;

    uint256 internal constant WIDE_RANGE_MULTIPLIER = RAY * 102 / 100;

    uint256 internal constant TICKS_COUNTED = 150;

    uint256 internal constant CURVE_ZERO_TICKS_WITHOUT_INTEREST = 91;

    int24 internal constant FIRST_TICK_THE_CURVE_PRICES_WITHOUT_INTEREST = OnePercentGrid.MIN_TICK + 74;

    int24 internal constant LAST_TICK_THE_CURVE_ZEROES_WITHOUT_INTEREST = OnePercentGrid.MIN_TICK + 103;

    function setUp() public {
        curveModel = deployUniPoolCapacityModelCurve();
    }

    function _snapshot(uint8 exp0, uint8 exp1) internal pure returns (ICapacityModel.CurveSnapshot memory curve) {
        curve.ann = 100 * 4 * 10_000;
        curve.gamma = 1e16;
        curve.priceScale = 2e18;
        curve.precision0 = 10 ** exp0;
        curve.precision1 = 10 ** exp1;
        curve.reserve0 = uint128(2_000_000e18 / 10 ** exp0);
        curve.reserve1 = uint128(1_000_000e18 / 10 ** exp1);
    }

    function _ctx(uint8 exp0, uint8 exp1, bool isToken0, int16 tick)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx)
    {
        ctx.isToken0 = isToken0;
        ctx.grid = OnePercentGrid.GRID;
        ctx.tick = tick;
        (ctx.rangeLower, ctx.rangeUpper) = Ticks._calcTickRangeBounds(tick, OnePercentGrid.GRID);
        ctx.currentTick = isToken0 ? int16(-70) : int16(69);
        ctx.maxBorrowPerTickBps = 20_000;
        ctx.maxBorrowPerTickRangeBps = 5250;
        ctx.interestMultiplier = RAY;
        ctx.curve = _snapshot(exp0, exp1);
    }

    function _orderCtx(uint8 exp0, uint8 exp1, bool inputIsToken0, int16 tick)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx)
    {
        ctx.inputIsToken0 = inputIsToken0;
        ctx.grid = OnePercentGrid.GRID;
        ctx.tick = tick;
        (ctx.rangeLower, ctx.rangeUpper) = Ticks._calcTickRangeBounds(tick, OnePercentGrid.GRID);
        ctx.maxLentOrderPerTickBps = 20_000;
        ctx.maxLentOrderPerTickRangeBps = 5250;
        ctx.curve = _snapshot(exp0, exp1);
    }

    function _bounds(uint8 exp0, uint8 exp1, bool isToken0, int16 offset)
        internal
        pure
        returns (uint8, uint8, int16, uint256)
    {
        exp0 = uint8(bound(exp0, 0, 12));
        exp1 = uint8(bound(exp1, 0, 12));
        int16 tick = (isToken0 ? int16(-70) : int16(69)) + int16(bound(int256(offset), 1, 150));
        uint256 precisionBorrowed = isToken0 ? 10 ** exp0 : 10 ** exp1;
        return (exp0, exp1, tick, precisionBorrowed);
    }

    function _orderBounds(uint8 exp0, uint8 exp1, bool inputIsToken0, int16 offset)
        internal
        pure
        returns (uint8, uint8, int16, uint256)
    {
        exp0 = uint8(bound(exp0, 0, 12));
        exp1 = uint8(bound(exp1, 0, 12));
        int16 distance = int16(bound(int256(offset), 1, 150));
        int16 tick = inputIsToken0 ? int16(69) - distance : int16(70) + distance;
        uint256 precisionInput = inputIsToken0 ? 10 ** exp0 : 10 ** exp1;
        return (exp0, exp1, tick, precisionInput);
    }

    function _assertValueEqual(uint256 mixed, uint256 precisionBorrowed, uint256 flat, string memory label)
        internal
        pure
    {
        if (flat == 0) {
            assertEq(mixed, 0, label);
        } else {
            assertApproxEqRel(mixed * precisionBorrowed, flat, TOLERANCE, label);
        }
    }

    function testFuzz_curve_borrowScaleInvariantAcrossDecimals(uint8 exp0, uint8 exp1, bool isToken0, int16 offset)
        public
        view
    {
        (uint8 e0, uint8 e1, int16 tick, uint256 pB) = _bounds(exp0, exp1, isToken0, offset);
        (uint256 flatTick, uint256 flatRange) = curveModel.grossBorrowCapacity(_ctx(0, 0, isToken0, tick));
        (uint256 mixedTick, uint256 mixedRange) = curveModel.grossBorrowCapacity(_ctx(e0, e1, isToken0, tick));
        _assertValueEqual(mixedTick, pB, flatTick, "curve tick capacity on the value axis");
        _assertValueEqual(mixedRange, pB, flatRange, "curve range capacity on the value axis");
    }

    function testFuzz_curve_orderScaleInvariantAcrossDecimals(uint8 exp0, uint8 exp1, bool inputIsToken0, int16 offset)
        public
        view
    {
        (uint8 e0, uint8 e1, int16 tick, uint256 pIn) = _orderBounds(exp0, exp1, inputIsToken0, offset);
        (uint256 flatTick, uint256 flatRange) = curveModel.grossOrderCapacity(_orderCtx(0, 0, inputIsToken0, tick));
        (uint256 mixedTick, uint256 mixedRange) = curveModel.grossOrderCapacity(_orderCtx(e0, e1, inputIsToken0, tick));
        _assertValueEqual(mixedTick, pIn, flatTick, "curve lent-order tick capacity on the value axis");
        _assertValueEqual(mixedRange, pIn, flatRange, "curve lent-order range capacity on the value axis");
    }

    function test_curve_mixedDecimalsReadTheSameBorrowDepthAsTheFlatTwin() public view {
        (uint256 flatTick, uint256 flatRange) = curveModel.grossBorrowCapacity(_ctx(0, 0, true, -60));
        (uint256 t6, uint256 r6) = curveModel.grossBorrowCapacity(_ctx(12, 0, true, -60));
        (uint256 t18, uint256 r18) = curveModel.grossBorrowCapacity(_ctx(0, 12, true, -60));
        assertGt(flatTick, 0);
        assertApproxEqRel(t6 * 1e12, flatTick, TOLERANCE, "6/18 tick");
        assertApproxEqRel(r6 * 1e12, flatRange, TOLERANCE, "6/18 range");
        assertApproxEqRel(t18, flatTick, TOLERANCE, "18/6 tick");
        assertApproxEqRel(r18, flatRange, TOLERANCE, "18/6 range");
    }

    function test_curve_mixedDecimalsReadTheSameOrderDepthAsTheFlatTwin() public view {
        (uint256 flatTick, uint256 flatRange) = curveModel.grossOrderCapacity(_orderCtx(0, 0, true, 60));
        (uint256 t6, uint256 r6) = curveModel.grossOrderCapacity(_orderCtx(12, 0, true, 60));
        (uint256 t18, uint256 r18) = curveModel.grossOrderCapacity(_orderCtx(0, 12, true, 60));
        assertGt(flatTick, 0);
        assertApproxEqRel(t6 * 1e12, flatTick, TOLERANCE, "6/18 order tick");
        assertApproxEqRel(r6 * 1e12, flatRange, TOLERANCE, "6/18 order range");
        assertApproxEqRel(t18, flatTick, TOLERANCE, "18/6 order tick");
        assertApproxEqRel(r18, flatRange, TOLERANCE, "18/6 order range");
    }

    function _floorPricedCtx(bool isToken0, TickGrid grid, int24 tick, uint256 multiplier)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        ctx_.isToken0 = isToken0;
        ctx_.grid = grid;
        ctx_.tick = tick;
        (ctx_.rangeLower, ctx_.rangeUpper) = Ticks._calcTickRangeBounds(tick, grid);
        ctx_.maxBorrowPerTickBps = 20_000;
        ctx_.maxBorrowPerTickRangeBps = 5250;
        ctx_.interestMultiplier = multiplier;
        ctx_.curve.ann = 4_000_000;
        ctx_.curve.gamma = 1e16;
        ctx_.curve.precision0 = 1;
        ctx_.curve.precision1 = 1;
        if (isToken0) {
            ctx_.curve.priceScale = WAD * WAD / TOKEN0_LOAN_PEG_PRICE;
            ctx_.curve.reserve1 = 1e16;
            ctx_.curve.reserve0 = uint128(1e16 * ctx_.curve.priceScale / WAD);
        } else {
            ctx_.curve.priceScale = UniPoolPairConstants.MIN_PRICE_SCALE;
            ctx_.curve.reserve0 = 1e20;
            ctx_.curve.reserve1 = uint128(1e20 * WAD / ctx_.curve.priceScale);
        }
    }

    function _withoutRange(ICapacityModel.BorrowCapacityContext memory ctx)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        ctx_ = abi.decode(abi.encode(ctx), (ICapacityModel.BorrowCapacityContext));
        (ctx_.rangeLower, ctx_.rangeUpper) = (ctx.tick, ctx.tick);
    }

    function _assertCurvePrices(ICapacityModel.BorrowCapacityContext memory ctx, bool rangePrices) internal view {
        (uint256 tickCap, uint256 rangeCap) = curveModel.grossBorrowCapacity(ctx);
        assertGt(tickCap, 0);
        assertEq(rangeCap != 0, rangePrices);
        (uint256 tickCapFor, uint256 rangeCapFor) = curveModel.grossBorrowCapacityFor(ctx, 1, 1);
        assertEq(tickCapFor, tickCap);
        assertEq(rangeCapFor, rangeCap);
    }

    function _assertCurveFailsClosedOnPriceTooSmall(ICapacityModel.BorrowCapacityContext memory ctx) internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairPriceTooSmall.selector);
        curveModel.curveBorrowCapacities(ctx);
        (uint256 tickCap, uint256 rangeCap) = curveModel.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
        (tickCap, rangeCap) = curveModel.grossBorrowCapacityFor(ctx, 1, 1);
        assertEq(tickCap, 0);
        assertEq(rangeCap, 0);
    }

    function _zeroTickLegsWithoutInterest(ICapacityModel model, bool isToken0)
        internal
        view
        returns (uint256 zeros_, int24 firstPriced_, int24 lastZero_)
    {
        bool priced;
        for (uint256 i; i < TICKS_COUNTED; ++i) {
            int24 tick = OnePercentGrid.MIN_TICK + int24(int256(i));
            (uint256 tickCap,) =
                model.grossBorrowCapacity(_withoutRange(_floorPricedCtx(isToken0, OnePercentGrid.GRID, tick, RAY)));
            if (tickCap == 0) {
                ++zeros_;
                lastZero_ = tick;
            } else if (!priced) {
                (priced, firstPriced_) = (true, tick);
            }
        }
    }

    function _curveTickPricedAtPar(bool isToken0) internal {
        _assertCurvePrices(_floorPricedCtx(isToken0, OnePercentGrid.GRID, PRICED_AT_PAR_TICK, RAY), true);

        _assertCurveFailsClosedOnPriceTooSmall(
            _floorPricedCtx(isToken0, OnePercentGrid.GRID, PRICED_AT_PAR_TICK, 4 * RAY)
        );
    }

    function _curveLowestTickAtTwiceTheMultiplier(bool isToken0) internal {
        _assertCurveFailsClosedOnPriceTooSmall(
            _floorPricedCtx(isToken0, OnePercentGrid.GRID, OnePercentGrid.MIN_TICK, 2 * RAY)
        );
    }

    function _curveRangeLegOnly(bool isToken0) internal {
        TickGrid wide = TickMath._withRangeSize(OnePercentGrid.GRID, WIDE_RANGE_SIZE);
        ICapacityModel.BorrowCapacityContext memory ctx = _floorPricedCtx(isToken0, wide, WIDE_RANGE_TICK, RAY);
        assertEq(ctx.rangeLower, OnePercentGrid.MIN_TICK);
        _assertCurvePrices(ctx, true);

        ctx.interestMultiplier = WIDE_RANGE_MULTIPLIER;
        _assertCurvePrices(_withoutRange(ctx), false);
        _assertCurveFailsClosedOnPriceTooSmall(ctx);
    }

    function _curveHintedQuery(bool isToken0) internal {
        ICapacityModel.BorrowCapacityContext memory ctx =
            _floorPricedCtx(isToken0, OnePercentGrid.GRID, PRICED_AT_PAR_TICK, RAY);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints[0] = IUniPoolCapacityModelCurve.CapacityHint({
            isOrder: false, isToken0: isToken0, tick: ctx.tick, legs: curveModel.curveBorrowHints(ctx)
        });
        assertGt(hints[0].legs, 0);
        curveModel.setCapacityHints(address(this), hints);
        (uint256 tickCap, uint256 rangeCap) = curveModel.curveBorrowCapacitiesHinted(ctx, hints[0].legs);
        assertGt(tickCap, 0);
        (uint256 tickCapFor, uint256 rangeCapFor) = curveModel.grossBorrowCapacityFor(ctx, tickCap, rangeCap);
        assertEq(tickCapFor, tickCap);
        assertEq(rangeCapFor, rangeCap);

        ctx.interestMultiplier = 4 * RAY;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairPriceTooSmall.selector);
        curveModel.curveBorrowCapacitiesHinted(ctx, hints[0].legs);
        (tickCapFor, rangeCapFor) = curveModel.grossBorrowCapacityFor(ctx, 1, 1);
        assertEq(tickCapFor, 0);
        assertEq(rangeCapFor, 0);
    }

    function test_grossBorrowCapacity_curvePricesATickAtZeroOnceInterestPutsItUnderTheFloor() public {
        _curveTickPricedAtPar(true);
        _curveTickPricedAtPar(false);
    }

    function test_grossBorrowCapacity_curvePricesNinetyOneOfTheLowestTicksAtZeroWithoutInterest() public view {
        for (uint256 side; side < 2; ++side) {
            (uint256 zeros, int24 firstPriced, int24 lastZero) =
                _zeroTickLegsWithoutInterest(ICapacityModel(address(curveModel)), side == 0);
            assertEq(zeros, CURVE_ZERO_TICKS_WITHOUT_INTEREST);
            assertEq(firstPriced, FIRST_TICK_THE_CURVE_PRICES_WITHOUT_INTEREST);
            assertEq(lastZero, LAST_TICK_THE_CURVE_ZEROES_WITHOUT_INTEREST);
        }
    }

    function test_grossBorrowCapacity_curveLowestTickAtTwiceTheMultiplierPricesAtZeroOnBothDoors() public {
        _curveLowestTickAtTwiceTheMultiplier(true);
        _curveLowestTickAtTwiceTheMultiplier(false);
    }

    function test_grossBorrowCapacity_curveFloorPricedRangeLegZeroesATickLegThatPricesAlone() public {
        _curveRangeLegOnly(true);
        _curveRangeLegOnly(false);
    }

    /// forge-config: default.isolate = false
    function test_grossBorrowCapacityFor_curveHintedQueryFallsBackToZeroOnAFloorPricedTick() public {
        _curveHintedQuery(true);
        _curveHintedQuery(false);
    }
}
