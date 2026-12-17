// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { BPS, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolCapacityModelCurve } from "../../../src/models/UniPoolCapacityModelCurve.sol";
import { CapacityHintForge as Forge } from "../../utils/CapacityHintForge.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { UniPoolCapacityModelCurveFixture } from "./UniPoolCapacityModelCurveFixture.sol";

contract UniPoolCapacityModelCurveOrderHintDoorTest is UniPoolCapacityModelCurveFixture {
    bytes4 internal constant REJECTED = UniPoolCapacityModelCurve.UniPoolCapacityModelCurveHintRejected.selector;
    uint256 internal constant K0_FLOOR = 1e6;
    uint256 internal constant PEG_SNAPPING_SCALE = WAD + 2e12;

    function _orderCtx(bool inputIsToken0) internal pure returns (ICapacityModel.OrderCapacityContext memory ctx) {
        ctx.grid = OnePercentGrid.GRID;
        ctx.inputIsToken0 = inputIsToken0;
        ctx.tick = inputIsToken0 ? int24(53) : int24(76);
        (ctx.rangeLower, ctx.rangeUpper) = inputIsToken0 ? (int24(50), int24(60)) : (int24(70), int24(80));
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
    }

    function _steepestCurveCtx(bool inputIsToken0)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx)
    {
        ctx.grid = TickMath._buildGrid(TickMath._calcLnBase(1_000_000), 1);
        ctx.inputIsToken0 = inputIsToken0;
        ctx.tick = inputIsToken0 ? int24(-30) : int24(29);
        (ctx.rangeLower, ctx.rangeUpper) = (ctx.tick, ctx.tick);
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
        ctx.curve.ann = MIN_A;
        ctx.curve.gamma = MIN_GAMMA;
        ctx.curve.priceScale = WAD;
        ctx.curve.reserve0 = 1e24;
        ctx.curve.reserve1 = 1e24;
    }

    function _pegSnappedLowerEdgeCtx(bool inputIsToken0)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx)
    {
        ctx.grid = TickMath._buildGrid(TickMath._calcLnBase(17), 10);
        ctx.inputIsToken0 = inputIsToken0;
        (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (0, 0, 0);
        ctx.maxLentOrderPerTickBps = uint32(BPS);
        ctx.maxLentOrderPerTickRangeBps = uint32(BPS);
        ctx.curve = _ctx().curve;
        ctx.curve.priceScale = PEG_SNAPPING_SCALE;
        ctx.curve.reserve0 = 1e24;
        ctx.curve.reserve1 = uint128(uint256(1e24) * WAD / PEG_SNAPPING_SCALE);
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

    function _orderHint(ICapacityModel.OrderCapacityContext memory ctx, uint256 legs)
        internal
        pure
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
    {
        hints = _hint(true, ctx.inputIsToken0, ctx.tick, legs);
    }

    function _assertRejected(ICapacityModel.OrderCapacityContext memory ctx, uint256 legs) internal view {
        try model.curveOrderCapacitiesHinted(ctx, legs) returns (uint256, uint256) {
            assertTrue(false, "the hint certified");
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), REJECTED, "rejected as a hint, not as a fault of the leg");
        }
    }

    function _assertLanes(uint256 legs, bool[4] memory recorded, string memory what) internal pure {
        for (uint256 leg; leg < 4; ++leg) {
            assertEq(Forge.lane(legs, leg) != 0, recorded[leg], string.concat(what, ": lane ", vm.toString(leg)));
        }
    }

    /// forge-config: default.isolate = false
    function test_setCapacityHints_theOrderDoorIsKeyedByPairDomainSideAndTick() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            (uint256 searchTick, uint256 searchRange) = model.curveOrderCapacities(ctx);
            uint256 legs = model.curveOrderHints(ctx);
            (uint256 hintedTick, uint256 hintedRange) = model.curveOrderCapacitiesHinted(ctx, legs);
            assertLt(hintedTick, searchTick, "premise: the hinted bound differs from the search");
            IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _orderHint(ctx, legs);

            model.setCapacityHints(address(0xBEEF), hints);
            (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, searchTick, "another pair's hint is not read");
            assertEq(rangeCap, searchRange);

            hints[0].isOrder = false;
            model.setCapacityHints(address(this), hints);
            (tickCap,) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, searchTick, "the borrow domain's hint is not read by an order query");

            hints[0].isOrder = true;
            hints[0].isToken0 = !ctx.inputIsToken0;
            model.setCapacityHints(address(this), hints);
            (tickCap,) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, searchTick, "the other side's hint is not read");

            hints[0].isToken0 = ctx.inputIsToken0;
            hints[0].tick = ctx.tick + 1;
            model.setCapacityHints(address(this), hints);
            (tickCap,) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, searchTick, "another tick's hint is not read");

            hints[0].tick = ctx.tick;
            model.setCapacityHints(address(this), hints);
            (tickCap, rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, hintedTick, "the query's own hint prices it at the certified points");
            assertEq(rangeCap, hintedRange);

            hints[0].legs = 0;
            model.setCapacityHints(address(this), hints);
            (tickCap, rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, searchTick, "a cleared hint leaves the search");
            assertEq(rangeCap, searchRange);
        }
    }

    /// forge-config: default.isolate = false
    function test_grossOrderCapacityFor_aMissingLegFallsBackToTheSearch() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            (uint256 searchTick, uint256 searchRange) = model.curveOrderCapacities(ctx);
            uint256 produced = model.curveOrderHints(ctx);
            for (uint256 leg; leg < 4; ++leg) {
                uint256 legs = Forge.withLane(produced, leg, 0);
                _assertRejected(ctx, legs);
                model.setCapacityHints(address(this), _orderHint(ctx, legs));
                (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
                assertEq(tickCap, searchTick, "a hint missing a leg is dropped whole");
                assertEq(rangeCap, searchRange);
            }
        }
    }

    /// forge-config: default.isolate = false
    function test_grossOrderCapacityFor_aGarbageHintFallsBackToTheSearch() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            (uint256 searchTick, uint256 searchRange) = model.curveOrderCapacities(ctx);
            uint256[4] memory garbage = [uint256(keccak256("garbage")), type(uint256).max, 1, 1 << 63];
            for (uint256 i; i < garbage.length; ++i) {
                _assertRejected(ctx, garbage[i]);
                model.setCapacityHints(address(this), _orderHint(ctx, garbage[i]));
                (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacityFor(ctx, 0, 0);
                assertEq(tickCap, searchTick, "a garbage hint is dropped, the search answers");
                assertEq(rangeCap, searchRange);
            }
        }
    }

    function test_curveOrderHints_recordsALaneForEachLegTheQuerySolvesAndZeroForTheOthers() public view {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0);
            _assertLanes(model.curveOrderHints(ctx), [true, true, true, true], "a tick inside its range");

            ctx.tick = ctx.rangeLower;
            _assertLanes(model.curveOrderHints(ctx), [true, true, false, true], "the range starts on the tick");

            ctx.tick = ctx.rangeUpper - 1;
            _assertLanes(model.curveOrderHints(ctx), [true, true, true, false], "the range ends on the tick");

            (ctx.rangeLower, ctx.rangeUpper) = (ctx.tick, ctx.tick + 1);
            _assertLanes(model.curveOrderHints(ctx), [true, true, false, false], "the range is the tick");

            (ctx.rangeLower, ctx.rangeUpper) = (ctx.tick, ctx.tick);
            _assertLanes(model.curveOrderHints(ctx), [true, true, false, false], "an empty range");

            (ctx.rangeLower, ctx.rangeUpper) = (ctx.tick + 5, ctx.tick - 5);
            _assertLanes(model.curveOrderHints(ctx), [true, true, false, false], "an inverted range");
        }
    }

    function test_curveOrderHints_recordsNoLaneForALegSnappedToThePeg_andTheHintCertifiesWithoutIt() public view {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _pegSnappedLowerEdgeCtx(side == 0);
            Forge.Leg[4] memory legs = Forge.orderLegs(ctx);
            uint256 offThePeg = legs[0].pStar > WAD ? legs[0].pStar - WAD : WAD - legs[0].pStar;
            assertLe(offThePeg * 1e6, legs[0].pStar, "premise: the lower edge's target is inside the peg's window");
            assertGt((legs[1].pStar - WAD) * 1e6, legs[1].pStar, "premise: the upper edge's is outside it");

            (uint256 searchTick,) = model.curveOrderCapacities(ctx);
            assertGt(searchTick, 0, "the tick prices from the peg outward");
            uint256 produced = model.curveOrderHints(ctx);
            _assertLanes(produced, [false, true, false, false], "the snapped leg records nothing");
            (uint256 hintedTick,) = model.curveOrderCapacitiesHinted(ctx, produced);
            assertLe(hintedTick, searchTick, "the hint certifies on its other leg, under the search");
            assertGt(hintedTick, 0);
            (uint256 withALaneOnTheSnappedLeg,) =
                model.curveOrderCapacitiesHinted(ctx, Forge.withLane(produced, 0, type(uint64).max));
            assertEq(withALaneOnTheSnappedLeg, hintedTick, "a lane on the snapped leg is never read");
        }
    }

    function test_curveOrderHints_recordsNoLaneForATargetWhoseMovedTargetFallsInsideThePegsWindow() public view {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _pegSnappedLowerEdgeCtx(side == 0);
            ctx.curve.priceScale = uint256(WAD + 2e12) * WAD / (WAD - 1_002_000_000_000);
            ctx.curve.reserve1 = uint128(uint256(1e24) * WAD / ctx.curve.priceScale);
            uint256 target = Forge.orderLegs(ctx)[0].pStar;
            assertLt(target, WAD, "premise: the lower edge's target sits under the peg");
            assertGt((WAD - target) * 1e6, target, "premise: outside the peg's window");
            uint256 moved = target + (target * 4 + 1e9 - 1) / 1e9 + 64;
            assertLe((WAD - moved) * 1e6, moved, "premise: the target the view moves inward is inside it");

            (uint256 searchTick,) = model.curveOrderCapacities(ctx);
            assertGt(searchTick, 0);
            uint256 produced = model.curveOrderHints(ctx);
            _assertLanes(produced, [false, true, false, false], "the moved target is the peg: no lane");
            (uint256 recordedTick,) = model.curveOrderCapacitiesHinted(ctx, 0);
            assertGt(recordedTick, 0, "the recording run prices the leg from the peg");
            assertLe(recordedTick, searchTick, "under the search");
        }
    }

    function test_curveOrderCapacitiesHinted_withNoHintPricesTheVeryPointsTheHintViewRecords() public view {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext[3] memory ctxs;
            ctxs[0] = _orderCtx(side == 0);
            ctxs[1] = _steepestCurveCtx(side == 0);
            ctxs[2] = _pegSnappedLowerEdgeCtx(side == 0);
            for (uint256 i; i < ctxs.length; ++i) {
                uint256 produced = model.curveOrderHints(ctxs[i]);
                (uint256 certifiedTick, uint256 certifiedRange) = model.curveOrderCapacitiesHinted(ctxs[i], produced);
                (uint256 recordedTick, uint256 recordedRange) = model.curveOrderCapacitiesHinted(ctxs[i], 0);
                assertGt(recordedTick, 0);
                assertEq(recordedTick, certifiedTick, "the producer records the very points it prices (tick)");
                assertEq(recordedRange, certifiedRange, "the producer records the very points it prices (range)");
            }
        }
    }

    function test_curveBorrowCapacitiesHinted_withNoHintPricesTheVeryPointsTheHintViewRecords() public view {
        ICapacityModel.BorrowCapacityContext[3] memory ctxs;
        ctxs[0] = _ctx();
        ctxs[1] = _ctx();
        ctxs[1].isToken0 = false;
        (ctxs[1].tick, ctxs[1].rangeLower, ctxs[1].rangeUpper) = (80, 80, 90);
        ctxs[2] = _ctx();
        ctxs[2].interestMultiplier = 1_050_000_000_000_000_000_000_000_000;
        for (uint256 i; i < ctxs.length; ++i) {
            uint256 produced = model.curveBorrowHints(ctxs[i]);
            (uint256 certifiedTick, uint256 certifiedRange) = model.curveBorrowCapacitiesHinted(ctxs[i], produced);
            (uint256 recordedTick, uint256 recordedRange) = model.curveBorrowCapacitiesHinted(ctxs[i], 0);
            assertGt(recordedTick, 0);
            assertEq(recordedTick, certifiedTick, "the producer records the very points it prices (tick)");
            assertEq(recordedRange, certifiedRange, "the producer records the very points it prices (range)");
        }
    }

    /// forge-config: default.isolate = false
    function test_curveOrderCapacitiesHinted_aLaneOutsideTheAdmittedK0RangeIsRejectedAsAHint() public {
        uint256[7] memory outside = [uint256(1), 1e4, K0_FLOOR - 1, WAD, WAD + 1, 1 << 62, type(uint64).max];
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext[2] memory ctxs;
            ctxs[0] = _orderCtx(side == 0);
            ctxs[1] = _steepestCurveCtx(side == 0);
            for (uint256 i; i < ctxs.length; ++i) {
                (uint256 searchTick, uint256 searchRange) = model.curveOrderCapacities(ctxs[i]);
                assertGt(searchTick, 0);
                uint256 produced = model.curveOrderHints(ctxs[i]);
                for (uint256 k; k < outside.length; ++k) {
                    for (uint256 leg; leg < 2; ++leg) {
                        uint256 legs = Forge.withLane(produced, leg, outside[k]);
                        _assertRejected(ctxs[i], legs);
                        model.setCapacityHints(address(this), _orderHint(ctxs[i], legs));
                        (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacityFor(ctxs[i], 0, 0);
                        assertEq(tickCap, searchTick, "the search answers");
                        assertEq(rangeCap, searchRange);
                    }
                }
            }
        }
    }
}
