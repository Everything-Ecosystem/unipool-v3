// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS, RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolCapacityModelCurve } from "../../../src/models/UniPoolCapacityModelCurve.sol";
import { CapacityHintForge as Forge } from "../../utils/CapacityHintForge.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { UniPoolCapacityModelCurveFixture } from "./UniPoolCapacityModelCurveFixture.sol";

contract UniPoolCapacityModelCurveFailsClosedThroughTheGateTest is UniPoolCapacityModelCurveFixture {
    using FixedPointMathLib for uint256;

    bytes4 internal constant DOMAIN = UniPoolCapacityModelCurve.UniPoolCapacityModelCurveDomain.selector;
    uint256 internal constant MIN_P = 1e7;
    uint256 internal constant MAX_P = 1e29;
    uint256 internal constant STALE_CHECKPOINT = 2e24;
    uint256 internal constant GARBAGE_LEGS = type(uint256).max;
    uint256 internal constant DEEP_POOL = 1e30;

    function _orderCtx(bool inputIsToken0) internal pure returns (ICapacityModel.OrderCapacityContext memory ctx) {
        ctx.grid = OnePercentGrid.GRID;
        ctx.inputIsToken0 = inputIsToken0;
        ctx.tick = inputIsToken0 ? int24(53) : int24(76);
        (ctx.rangeLower, ctx.rangeUpper) = inputIsToken0 ? (int24(50), int24(60)) : (int24(70), int24(80));
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
    }

    function _borrowTickCtx(bool isToken0, int24 tick)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx)
    {
        ctx = _ctx();
        ctx.isToken0 = isToken0;
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (tick, tick, tick);
    }

    function _orderTickCtx(bool inputIsToken0, int24 tick)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx)
    {
        ctx = _orderCtx(inputIsToken0);
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (tick, tick, tick);
    }

    function _balancedAt(ICapacityModel.CurveSnapshot memory curve, uint256 priceScale, uint256 value) internal pure {
        curve.priceScale = priceScale;
        curve.reserve0 = uint128(value);
        curve.reserve1 = uint128(value.fullMulDiv(WAD, priceScale));
    }

    function _shiftedUp(uint256 price) internal pure returns (uint256 shifted) {
        shifted = price + price.mulDivUp(2, 1e6);
    }

    function _shiftedDown(uint256 price) internal pure returns (uint256 shifted) {
        shifted = price - price.mulDivUp(2, 1e6);
    }

    function _hint(bool isOrder, bool isToken0, int24 tick, uint256 legs)
        internal
        pure
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
    {
        hints = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints[0] =
            IUniPoolCapacityModelCurve.CapacityHint({ isOrder: isOrder, isToken0: isToken0, tick: tick, legs: legs });
    }

    function _assertOrderIsZeroThroughEveryDoor(ICapacityModel.OrderCapacityContext memory ctx, uint256 storedLegs)
        internal
    {
        (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacity(ctx);
        assertEq(tickCap, 0, "the preview's tick cap");
        assertEq(rangeCap, 0, "the preview's range cap");
        uint256[4] memory stored = [uint256(0), storedLegs, GARBAGE_LEGS, 1];
        for (uint256 i; i < stored.length; ++i) {
            model.setCapacityHints(address(this), _hint(true, ctx.inputIsToken0, ctx.tick, stored[i]));
            (tickCap, rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, 0, "the gate's tick cap, whatever hint is stored");
            assertEq(rangeCap, 0, "the gate's range cap, whatever hint is stored");
            (tickCap, rangeCap) = model.grossOrderCapacityFor(ctx, 1, 1);
            assertEq(tickCap + rangeCap, 0, "and whatever the need");
        }
        model.setCapacityHints(address(this), _hint(true, ctx.inputIsToken0, ctx.tick, 0));
    }

    function _assertBorrowIsZeroThroughEveryDoor(ICapacityModel.BorrowCapacityContext memory ctx, uint256 storedLegs)
        internal
    {
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacity(ctx);
        assertEq(tickCap, 0, "the preview's tick cap");
        assertEq(rangeCap, 0, "the preview's range cap");
        uint256[4] memory stored = [uint256(0), storedLegs, GARBAGE_LEGS, 1];
        for (uint256 i; i < stored.length; ++i) {
            model.setCapacityHints(address(this), _hint(false, ctx.isToken0, ctx.tick, stored[i]));
            (tickCap, rangeCap) = model.grossBorrowCapacityFor(ctx, 0, 0);
            assertEq(tickCap, 0, "the gate's tick cap, whatever hint is stored");
            assertEq(rangeCap, 0, "the gate's range cap, whatever hint is stored");
            (tickCap, rangeCap) = model.grossBorrowCapacityFor(ctx, 1, 1);
            assertEq(tickCap + rangeCap, 0, "and whatever the need");
        }
        model.setCapacityHints(address(this), _hint(false, ctx.isToken0, ctx.tick, 0));
    }

    function _assertOrderLegsRevertDomain(ICapacityModel.OrderCapacityContext memory ctx, uint256 legs) internal {
        vm.expectRevert(DOMAIN);
        model.curveOrderCapacities(ctx);
        vm.expectRevert(DOMAIN);
        model.curveOrderHints(ctx);
        vm.expectRevert(DOMAIN);
        model.curveOrderCapacitiesHinted(ctx, legs);
    }

    function _assertBorrowLegsRevertDomain(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs) internal {
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacities(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowHints(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacitiesHinted(ctx, legs);
    }

    function _assertOrderPricesAndReturnsItsHint(ICapacityModel.OrderCapacityContext memory ctx)
        internal
        view
        returns (uint256 legs_)
    {
        (uint256 tickCap,) = model.curveOrderCapacities(ctx);
        assertGt(tickCap, 0, "the leg prices");
        legs_ = model.curveOrderHints(ctx);
        assertGt(legs_, 0, "and records a hint");
        (uint256 grossTick,) = model.grossOrderCapacity(ctx);
        assertEq(grossTick, tickCap);
    }

    function _assertBorrowPricesAndReturnsItsHint(ICapacityModel.BorrowCapacityContext memory ctx)
        internal
        view
        returns (uint256 legs_)
    {
        (uint256 tickCap,) = model.curveBorrowCapacities(ctx);
        assertGt(tickCap, 0, "the leg prices");
        legs_ = model.curveBorrowHints(ctx);
        assertGt(legs_, 0, "and records a hint");
        (uint256 grossTick,) = model.grossBorrowCapacity(ctx);
        assertEq(grossTick, tickCap);
    }

    /// forge-config: default.isolate = false
    function test_grossOrderCapacity_oneSidedOrDustPoolPricesAtZeroWhateverTheCheckpointThroughEveryDoor() public {
        uint128[2][5] memory reserves = [
            [uint128(0), 1_000_000e18],
            [uint128(2_000_000e18), 0],
            [uint128(2_000_000e18), 1],
            [uint128(1), 1_000_000e18],
            [uint128(4e16), 15e15]
        ];
        uint256[4] memory checkpoints = [uint256(0), 1, STALE_CHECKPOINT, type(uint128).max];
        for (uint256 side; side < 2; ++side) {
            uint256 healthy = _assertOrderPricesAndReturnsItsHint(_orderCtx(side == 0));
            for (uint256 shape; shape < reserves.length; ++shape) {
                for (uint256 k; k < checkpoints.length; ++k) {
                    ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
                    (ctx.curve.reserve0, ctx.curve.reserve1) = (reserves[shape][0], reserves[shape][1]);
                    ctx.curve.invariantD = checkpoints[k];
                    _assertOrderLegsRevertDomain(ctx, healthy);
                    _assertOrderIsZeroThroughEveryDoor(ctx, healthy);
                }
            }
        }
    }

    /// forge-config: default.isolate = false
    function test_curveOrderCapacities_token0SellWhoseLowerEdgeIsBelowMinPRevertsDomainAndPricesAtZero() public {
        ICapacityModel.OrderCapacityContext memory ctx = _orderTickCtx(true, -2475);
        uint256 lowerPrice = _shiftedUp(TickMath._calcPriceAtTick(ctx.tick, ctx.grid));
        _balancedAt(ctx.curve, lowerPrice.fullMulDiv(WAD, MIN_P), 1e24);
        assertEq(Forge.orderLegs(ctx)[0].pStar, MIN_P);
        uint256 atTheBound = _assertOrderPricesAndReturnsItsHint(ctx);

        _balancedAt(ctx.curve, lowerPrice.fullMulDiv(WAD, MIN_P - 1), 1e24);
        assertEq(Forge.orderLegs(ctx)[0].pStar, MIN_P - 1);
        assertGt(Forge.orderLegs(ctx)[1].pStar, MIN_P);
        _assertOrderLegsRevertDomain(ctx, atTheBound);
        _assertOrderIsZeroThroughEveryDoor(ctx, atTheBound);
    }

    /// forge-config: default.isolate = false
    function test_curveOrderCapacities_token1SellWhoseUpperEdgeIsAboveMaxPRevertsDomainAndPricesAtZero() public {
        ICapacityModel.OrderCapacityContext memory ctx = _orderTickCtx(false, 5599);
        uint256 upperPrice = _shiftedDown(TickMath._calcPriceAtTick(ctx.tick + 1, ctx.grid));
        _balancedAt(ctx.curve, upperPrice.fullMulDiv(WAD, MAX_P), DEEP_POOL);
        assertEq(Forge.orderLegs(ctx)[1].pStar, MAX_P);
        uint256 atTheBound = _assertOrderPricesAndReturnsItsHint(ctx);

        _balancedAt(ctx.curve, upperPrice.fullMulDiv(WAD, MAX_P + 1), DEEP_POOL);
        assertEq(Forge.orderLegs(ctx)[1].pStar, MAX_P + 1);
        assertLt(Forge.orderLegs(ctx)[0].pStar, MAX_P);
        vm.expectRevert(DOMAIN);
        model.curveOrderCapacities(ctx);
        vm.expectRevert(DOMAIN);
        model.curveOrderHints(ctx);
        _assertOrderIsZeroThroughEveryDoor(ctx, atTheBound);
    }

    /// forge-config: default.isolate = false
    function test_curveBorrowCapacities_token1LoanWhoseUpperEdgeIsAboveMaxPRevertsDomainAndPricesAtZero() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _borrowTickCtx(false, 5599);
        uint256 upperPrice = _shiftedDown(Ticks._calcPriceAtTick(ctx.tick + 1, RAY, RAY, false, ctx.grid));
        _balancedAt(ctx.curve, upperPrice.fullMulDiv(WAD, MAX_P), DEEP_POOL);
        assertEq(Forge.borrowLegs(ctx)[1].pStar, MAX_P);
        uint256 atTheBound = _assertBorrowPricesAndReturnsItsHint(ctx);

        _balancedAt(ctx.curve, upperPrice.fullMulDiv(WAD, MAX_P + 1), DEEP_POOL);
        assertEq(Forge.borrowLegs(ctx)[1].pStar, MAX_P + 1);
        assertLt(Forge.borrowLegs(ctx)[0].pStar, MAX_P);
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacities(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowHints(ctx);
        _assertBorrowIsZeroThroughEveryDoor(ctx, atTheBound);
    }

    /// forge-config: default.isolate = false
    function test_curveBorrowCapacities_token0LoanWhoseUpperEdgeIsBelowMinPRevertsDomainAndPricesAtZero() public {
        ICapacityModel.BorrowCapacityContext memory ctx = _borrowTickCtx(true, 2475);
        uint256 upperPrice = _shiftedDown(Ticks._calcPriceAtTick(ctx.tick + 1, RAY, RAY, false, ctx.grid));
        uint256 reciprocalAtMinP = WAD * WAD / MIN_P;
        _balancedAt(ctx.curve, reciprocalAtMinP.fullMulDiv(WAD, upperPrice), 1e24);
        assertEq(Forge.borrowLegs(ctx)[1].pStar, MIN_P);
        uint256 atTheBound = _assertBorrowPricesAndReturnsItsHint(ctx);

        _balancedAt(ctx.curve, (reciprocalAtMinP + 1).fullMulDivUp(WAD, upperPrice), 1e24);
        assertEq(Forge.borrowLegs(ctx)[1].pStar, MIN_P - 1);
        assertGt(Forge.borrowLegs(ctx)[0].pStar, MIN_P);
        vm.expectRevert(DOMAIN);
        model.curveBorrowCapacities(ctx);
        vm.expectRevert(DOMAIN);
        model.curveBorrowHints(ctx);
        _assertBorrowIsZeroThroughEveryDoor(ctx, atTheBound);
    }

    /// forge-config: default.isolate = false
    function test_grossCapacity_zeroPriceScaleOrPrecisionRevertsDomainAndPricesAtZeroThroughEveryDoor() public {
        for (uint256 zeroed; zeroed < 3; ++zeroed) {
            for (uint256 side; side < 2; ++side) {
                ICapacityModel.OrderCapacityContext memory orderCtx = _orderCtx(side == 0);
                uint256 orderLegs = _assertOrderPricesAndReturnsItsHint(orderCtx);
                ICapacityModel.BorrowCapacityContext memory borrowCtx = _ctx();
                borrowCtx.isToken0 = side == 0;
                if (side == 1) (borrowCtx.tick, borrowCtx.rangeLower, borrowCtx.rangeUpper) = (80, 80, 90);
                uint256 borrowLegs = _assertBorrowPricesAndReturnsItsHint(borrowCtx);

                if (zeroed == 0) (orderCtx.curve.priceScale, borrowCtx.curve.priceScale) = (0, 0);
                if (zeroed == 1) (orderCtx.curve.precision0, borrowCtx.curve.precision0) = (0, 0);
                if (zeroed == 2) (orderCtx.curve.precision1, borrowCtx.curve.precision1) = (0, 0);
                _assertOrderLegsRevertDomain(orderCtx, orderLegs);
                _assertOrderIsZeroThroughEveryDoor(orderCtx, orderLegs);
                _assertBorrowLegsRevertDomain(borrowCtx, borrowLegs);
                _assertBorrowIsZeroThroughEveryDoor(borrowCtx, borrowLegs);
            }
        }
    }

    /// forge-config: default.isolate = false
    function test_grossCapacity_tickAtOrAboveTheGridCeilingPricesAtZeroThroughEveryDoor() public {
        bytes memory offTheGrid = abi.encodeWithSelector(TickMath.TickMathInvalidTick.selector);
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory orderCtx = _orderTickCtx(side == 0, OnePercentGrid.MAX_TICK);
            vm.expectRevert(DOMAIN);
            model.curveOrderCapacities(orderCtx);
            _assertOrderIsZeroThroughEveryDoor(orderCtx, GARBAGE_LEGS);

            orderCtx = _orderTickCtx(side == 0, OnePercentGrid.MAX_TICK + 1);
            vm.expectRevert(offTheGrid);
            model.curveOrderCapacities(orderCtx);
            vm.expectRevert(offTheGrid);
            model.curveOrderHints(orderCtx);
            _assertOrderIsZeroThroughEveryDoor(orderCtx, GARBAGE_LEGS);

            ICapacityModel.BorrowCapacityContext memory borrowCtx =
                _borrowTickCtx(side == 0, OnePercentGrid.MAX_TICK + 1);
            vm.expectRevert(offTheGrid);
            model.curveBorrowCapacities(borrowCtx);
            vm.expectRevert(offTheGrid);
            model.curveBorrowHints(borrowCtx);
            _assertBorrowIsZeroThroughEveryDoor(borrowCtx, GARBAGE_LEGS);

            borrowCtx = _borrowTickCtx(side == 0, OnePercentGrid.MAX_TICK);
            _assertBorrowIsZeroThroughEveryDoor(borrowCtx, GARBAGE_LEGS);
        }
    }
}
