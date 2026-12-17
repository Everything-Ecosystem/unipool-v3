// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { A_MULTIPLIER, MAX_A, MAX_GAMMA_SMALL } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { BPS, RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolCapacityModelCurve } from "../../../src/models/UniPoolCapacityModelCurve.sol";
import { CapacityHintForge as Forge } from "../../utils/CapacityHintForge.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { UniPoolCapacityModelCurveFixture } from "./UniPoolCapacityModelCurveFixture.sol";

contract UniPoolCapacityModelCurveHintBalanceFloorTest is UniPoolCapacityModelCurveFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant BALANCE_FLOOR = 1 << 40;
    uint256 internal constant K0_FLOOR = 1e6;
    int24 internal constant FARTHEST_TICK = 2540;
    int24 internal constant NEAREST_TICK = 1000;
    int24 internal constant SCAN_STEP = 20;
    int24 internal constant UNDER_THE_FLOOR_TICK = 2400;
    int24 internal constant OVER_THE_FLOOR_TICK = 1200;

    struct Verdict {
        bool certified;
        uint256 searchTick;
        uint256 hintedTick;
        uint256 produced;
        uint256 smallestShare;
    }

    function _steepCurve() internal pure returns (ICapacityModel.CurveSnapshot memory curve_) {
        curve_.reserve0 = 1e24;
        curve_.reserve1 = 1e24;
        curve_.ann = MAX_A;
        curve_.gamma = MAX_GAMMA_SMALL;
        curve_.priceScale = WAD;
        curve_.precision0 = 1;
        curve_.precision1 = 1;
    }

    function _orderCtx(bool inputIsToken0, int24 distance)
        internal
        pure
        returns (ICapacityModel.OrderCapacityContext memory ctx_)
    {
        ctx_.curve = _steepCurve();
        ctx_.grid = OnePercentGrid.GRID;
        ctx_.inputIsToken0 = inputIsToken0;
        ctx_.tick = inputIsToken0 ? -distance : distance;
        (ctx_.rangeLower, ctx_.rangeUpper) = (ctx_.tick, ctx_.tick);
        ctx_.maxLentOrderPerTickBps = uint32(BPS);
        ctx_.maxLentOrderPerTickRangeBps = uint32(BPS);
    }

    function _borrowCtx(bool isToken0, int24 distance)
        internal
        pure
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        ctx_.curve = _steepCurve();
        ctx_.grid = OnePercentGrid.GRID;
        ctx_.isToken0 = isToken0;
        ctx_.tick = distance;
        (ctx_.rangeLower, ctx_.rangeUpper) = (distance, distance);
        ctx_.maxBorrowPerTickBps = uint32(BPS);
        ctx_.maxBorrowPerTickRangeBps = uint32(BPS);
        ctx_.interestMultiplier = RAY;
    }

    function _smallestShareAndEdges(
        ICapacityModel.CurveSnapshot memory curve,
        Forge.Leg[4] memory legs,
        uint256 produced
    ) internal pure returns (uint256 smallestShare_) {
        uint256 nnag2 = curve.ann.fullMulDiv(curve.gamma * curve.gamma, A_MULTIPLIER);
        smallestShare_ = type(uint256).max;
        for (uint256 leg; leg < 2; ++leg) {
            uint256 k0 = Forge.lane(produced, leg);
            assertGe(k0, K0_FLOOR, "the recorded point is above the smallest K0 a hint may carry");
            assertLt(k0, WAD, "and off the peg");
            (uint256 u0, uint256 u1) = _referencePoint(curve, WAD, k0, legs[leg].pStar < WAD);
            uint256 spot = CryptoSwapMath._getPUnit(curve.gamma, nnag2, k0, u0, u1);
            uint256 edge = legs[leg].pStar / 1e9 + (legs[leg].pStar >> 30) + 64;
            if (legs[leg].inwardUp) assertGt(spot, legs[leg].pStar + edge, "the recorded spot clears the window");
            else assertLt(spot + edge, legs[leg].pStar, "the recorded spot clears the window");
            smallestShare_ = FixedPointMathLib.min(smallestShare_, FixedPointMathLib.min(u0, u1));
        }
    }

    function _orderVerdict(ICapacityModel.OrderCapacityContext memory ctx) internal view returns (Verdict memory v_) {
        (v_.searchTick,) = model.curveOrderCapacities(ctx);
        assertGt(v_.searchTick, 0, "the search prices the tick");
        v_.produced = model.curveOrderHints(ctx);
        v_.smallestShare = _smallestShareAndEdges(ctx.curve, Forge.orderLegs(ctx), v_.produced);
        try model.curveOrderCapacitiesHinted(ctx, v_.produced) returns (uint256 hintedTick, uint256) {
            (v_.certified, v_.hintedTick) = (true, hintedTick);
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), UniPoolCapacityModelCurve.UniPoolCapacityModelCurveHintRejected.selector);
        }
    }

    function _borrowVerdict(ICapacityModel.BorrowCapacityContext memory ctx) internal view returns (Verdict memory v_) {
        (v_.searchTick,) = model.curveBorrowCapacities(ctx);
        assertGt(v_.searchTick, 0, "the search prices the tick");
        v_.produced = model.curveBorrowHints(ctx);
        v_.smallestShare = _smallestShareAndEdges(ctx.curve, Forge.borrowLegs(ctx), v_.produced);
        try model.curveBorrowCapacitiesHinted(ctx, v_.produced) returns (uint256 hintedTick, uint256) {
            (v_.certified, v_.hintedTick) = (true, hintedTick);
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), UniPoolCapacityModelCurve.UniPoolCapacityModelCurveHintRejected.selector);
        }
    }

    function _assertTheFloorAloneDecides(Verdict memory v, uint256[2] memory seen) internal pure {
        assertEq(
            v.certified,
            v.smallestShare >= BALANCE_FLOOR,
            "a produced hint certifies exactly where both its balances hold 2^40 per unit of D"
        );
        if (v.certified) assertLe(v.hintedTick, v.searchTick, "a certified hint never prices above the search");
        ++seen[v.certified ? 1 : 0];
    }

    function test_curveOrderCapacitiesHinted_refusesAProducedPointUnderTheBalanceFloorAndNoOther() public view {
        for (uint256 side; side < 2; ++side) {
            uint256[2] memory seen;
            for (int24 distance = NEAREST_TICK; distance <= FARTHEST_TICK; distance += SCAN_STEP) {
                _assertTheFloorAloneDecides(_orderVerdict(_orderCtx(side == 0, distance)), seen);
            }
            assertGt(seen[0], 5, "near the price bound the smaller balance is under the floor: refused");
            assertGt(seen[1], 5, "nearer the peg it holds the floor: certified");
        }
    }

    function test_curveBorrowCapacitiesHinted_refusesAProducedPointUnderTheBalanceFloorAndNoOther() public view {
        for (uint256 side; side < 2; ++side) {
            uint256[2] memory seen;
            for (int24 distance = NEAREST_TICK; distance <= FARTHEST_TICK; distance += 2 * SCAN_STEP) {
                _assertTheFloorAloneDecides(_borrowVerdict(_borrowCtx(side == 0, distance)), seen);
            }
            assertGt(seen[0], 3, "near the price bound the smaller balance is under the floor: refused");
            assertGt(seen[1], 3, "nearer the peg it holds the floor: certified");
        }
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

    /// forge-config: default.isolate = false
    function test_grossOrderCapacityFor_aHintUnderTheBalanceFloorLeavesTheSearchToAnswer() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(side == 0, UNDER_THE_FLOOR_TICK);
            Verdict memory refused = _orderVerdict(ctx);
            assertLt(refused.smallestShare, BALANCE_FLOOR, "premise: a point under the floor");
            assertFalse(refused.certified);
            model.setCapacityHints(address(this), _hint(true, ctx.inputIsToken0, ctx.tick, refused.produced));
            (uint256 tickCap,) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, refused.searchTick, "the refused hint is dropped and the search answers");

            ctx = _orderCtx(side == 0, OVER_THE_FLOOR_TICK);
            Verdict memory served = _orderVerdict(ctx);
            assertGe(served.smallestShare, BALANCE_FLOOR, "premise: a point holding the floor");
            assertTrue(served.certified);
            model.setCapacityHints(address(this), _hint(true, ctx.inputIsToken0, ctx.tick, served.produced));
            (tickCap,) = model.grossOrderCapacityFor(ctx, 0, 0);
            assertEq(tickCap, served.hintedTick, "a hint holding the floor is served");
            (tickCap,) = model.grossOrderCapacityFor(ctx, served.hintedTick + 1, 0);
            assertEq(tickCap, served.searchTick, "until the need passes its bound");
        }
    }

    /// forge-config: default.isolate = false
    function test_grossBorrowCapacityFor_aHintUnderTheBalanceFloorLeavesTheSearchToAnswer() public {
        for (uint256 side; side < 2; ++side) {
            ICapacityModel.BorrowCapacityContext memory ctx = _borrowCtx(side == 0, UNDER_THE_FLOOR_TICK);
            Verdict memory refused = _borrowVerdict(ctx);
            assertLt(refused.smallestShare, BALANCE_FLOOR, "premise: a point under the floor");
            assertFalse(refused.certified);
            model.setCapacityHints(address(this), _hint(false, ctx.isToken0, ctx.tick, refused.produced));
            (uint256 tickCap,) = model.grossBorrowCapacityFor(ctx, 0, 0);
            assertEq(tickCap, refused.searchTick, "the refused hint is dropped and the search answers");

            ctx = _borrowCtx(side == 0, OVER_THE_FLOOR_TICK);
            Verdict memory served = _borrowVerdict(ctx);
            assertGe(served.smallestShare, BALANCE_FLOOR, "premise: a point holding the floor");
            assertTrue(served.certified);
            model.setCapacityHints(address(this), _hint(false, ctx.isToken0, ctx.tick, served.produced));
            (tickCap,) = model.grossBorrowCapacityFor(ctx, 0, 0);
            assertEq(tickCap, served.hintedTick, "a hint holding the floor is served");
        }
    }
}
