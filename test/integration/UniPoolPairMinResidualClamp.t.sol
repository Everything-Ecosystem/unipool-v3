// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket, FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { MinResidualClampOracle } from "./MinResidualClampOracle.t.sol";
import { UniPoolPairFillHarness, UniPoolPairSwapFillFixture } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairMinResidualClampTest is UniPoolPairSwapFillFixture, MinResidualClampOracle {
    using FixedPointMathLib for uint256;

    function _clampPair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _deadResting0(int24 tick) internal view returns (uint256 resting_) {
        uint232 version = IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true);
        ExecBucket memory bkt = pair.getExecBucketDead0AtVersion(tick, version);
        resting_ = ExecMath._bucketResting(bkt.orderFixedNorm, bkt.remainingFactor);
    }

    function test_swap_clampPinsResidualAtMin_quoteParity_remainderToCurve() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 wall = 20_000e18;
        _place(maker, true, wall, tick, false);

        uint128 lo = 1000e18;
        uint128 hi = 300_000e18;
        uint128 pinned = 0;
        for (uint256 i = 0; i < 48; i++) {
            uint128 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            _swap(mid, true);
            uint256 resting = _deadResting0(tick);
            vm.revertToState(snap);
            if (resting == 0) {
                hi = mid;
            } else if (resting <= minTokenAmount) {
                pinned = mid;
                break;
            } else {
                lo = mid;
            }
        }
        assertGt(pinned, 0, "the clamp zone is reachable by a plain swap");

        (uint128 quoted,,, uint256 residualOut) = IUniPoolPair(address(pair)).quoteAmountOut(true, pinned);
        uint256 out = _swap(pinned, true);
        assertEq(out, quoted, "quote == exec across the clamped wall");
        assertApproxEqAbs(_deadResting0(tick), minTokenAmount, 1, "the wall keeps exactly one placement minimum");
        assertGt(residualOut, 0, "the shaved wall flow continued into the curve");
        assertGt(out, uint256(wall) - minTokenAmount, "taker delivery spans the clamped wall plus the curve leg");
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_fill_residualNeverInPoisonZone(uint128 wall, uint128 a1, uint128 a2, bool swapFirst) public {
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        wall = uint128(bound(wall, minTokenAmount, 50_000e18));
        a1 = uint128(bound(a1, 1, 120_000e18));
        a2 = uint128(bound(a2, 1, 120_000e18));
        _place(maker, true, wall, tick, false);

        _tryFill(a1, swapFirst, tick);
        _assertClampGuarantee(tick, true, false, "first fill");
        _tryFill(a2, !swapFirst, tick);
        _assertClampGuarantee(tick, true, false, "second fill");
    }

    function _tryFill(uint128 amountIn, bool viaSwap, int24 tick) internal {
        _clampMark(tick, true, false);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        if (viaSwap) {
            try pair.swap(
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
            ) { }
            catch (bytes memory reason) {
                bytes4 sel = bytes4(reason);
                assertTrue(
                    sel == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                        || sel == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector,
                    "unexpected swap revert"
                );
            }
        } else {
            try pair.fillTick(
                FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
            ) { }
            catch (bytes memory reason) {
                assertEq(
                    bytes4(reason), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "unexpected fill revert"
                );
            }
        }
        vm.stopPrank();
    }

    function test_fillTick_largeNormWall_factorClampPinsFactorAtEntryFloor() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 wall = 2_000_000e18;
        _place(maker, true, wall, tick, false);

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 amountIn = uint128((uint256(wall) - minTokenAmount / 2).fullMulDiv(WAD, b) + 2);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint128 out,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();

        uint256 keep = uint256(wall) / 1e9;
        assertGt(keep, minTokenAmount, "the factor-domain floor binds above the placement minimum");
        assertEq(out, wall - keep, "clamped to leave the factor keep, not the placement minimum");
        ExecBucket memory bkt = pair.getExecBucketDead0AtVersion(tick, 0);
        assertEq(ExecMath._bucketResting(bkt.orderFixedNorm, bkt.remainingFactor), keep, "the keep survives as resting");
        assertEq(bkt.scale, 1, "the fill to the entry floor rescaled the bucket");
        assertEq(
            bkt.remainingFactor,
            ExecMath.MIN_ENTRY_FACTOR * ExecMath.SCALE_STEP,
            "max clamped fill pins the factor at the entry floor, one rescale step up"
        );

        uint256 joinId = _place(maker2, true, 10_000e18, tick, false);
        assertEq(
            IUniPoolPair(address(pair)).getOrder(joinId).owner,
            maker2,
            "the ground bucket stays joinable at the entry floor"
        );
    }

    function test_fillTick_largeNormWall_factorClampPinsFactorInBand() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 wall = 2_000_000e18 + 7;
        assertTrue(uint256(wall) % 1e9 != 0, "wall chosen so 1e9 does not divide it");
        _place(maker, true, wall, tick, false);

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 amountIn = uint128((uint256(wall) - minTokenAmount / 2).fullMulDiv(WAD, b) + 2);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint128 out,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();

        uint256 keep = (uint256(wall) + 1e9 - 1) / 1e9;
        assertGt(keep, minTokenAmount, "the factor-domain floor binds above the placement minimum");
        assertEq(out, wall - keep, "clamped to leave the factor keep");
        ExecBucket memory bkt = pair.getExecBucketDead0AtVersion(tick, 0);
        assertApproxEqAbs(
            ExecMath._bucketResting(bkt.orderFixedNorm, bkt.remainingFactor), keep, 1, "residual pinned near the keep"
        );
        uint256 rescaledFloor = ExecMath.MIN_ENTRY_FACTOR * ExecMath.SCALE_STEP;
        assertEq(bkt.scale, 1, "the fill to the entry floor rescaled the bucket");
        assertGt(bkt.remainingFactor, rescaledFloor, "band is strict above MIN when 1e9 does not divide");
        assertLe(
            bkt.remainingFactor - rescaledFloor,
            RAY / wall * ExecMath.SCALE_STEP,
            "factor within the refuter band MIN + RAY/wall, one rescale step up"
        );
    }

    function test_swap_factorClamp_quoteEqualsExec_factorDomainCappedCurveSpill() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 wall = 2_000_000e18;
        uint256 keep = uint256(wall) / 1e9;
        assertGt(keep, minTokenAmount, "the factor-domain floor is the binding clamp, above the placement minimum");
        _place(maker, true, wall, tick, false);

        uint128 lo = 1000e18;
        uint128 hi = 4_100_000e18;
        uint128 pinned = 0;
        for (uint256 i = 0; i < 48; i++) {
            uint128 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            _swap(mid, true);
            uint256 resting = _deadResting0(tick);
            vm.revertToState(snap);
            if (resting == 0) {
                hi = mid;
            } else if (resting <= keep) {
                pinned = mid;
                break;
            } else {
                lo = mid;
            }
        }
        assertGt(pinned, 0, "the factor clamp zone is reachable by a plain swap");

        (uint128 quoted, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) =
            IUniPoolPair(address(pair)).quoteAmountOut(true, pinned);
        uint256 out = _swap(pinned, true);
        assertEq(out, quoted, "quote out == exec out across the factor-domain clamp");
        assertGt(wallOut, 0, "the wall leg filled");
        assertGt(residualNetIn, 0, "the shaved flow moved the curve");
        assertGt(residualOut, 0, "the shaved flow joins the curve residual");

        ExecBucket memory bkt = pair.getExecBucketDead0AtVersion(tick, 0);
        assertApproxEqAbs(_deadResting0(tick), keep, 1, "residual pinned at the factor keep");
        assertEq(bkt.scale, 1, "the clamped fill rescaled the bucket");
        assertEq(
            bkt.remainingFactor,
            ExecMath.MIN_ENTRY_FACTOR * ExecMath.SCALE_STEP,
            "the clamped fill lands the factor at the entry floor, one rescale step up"
        );
    }

    function test_fillTick_nonLentClampGuaranteeIsTheRayIndexInstance() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _place(maker, true, 900e18, tick, false);

        uint256 resting = _clampResting(tick, true, false);
        uint128 amountIn = uint128(
            (resting - uint256(minTokenAmount) / 2)
                .fullMulDiv(WAD, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID)) + 2
        );
        _clampMark(tick, true, false);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();

        assertEq(
            _clampLegIndex(IUniPoolPair(address(pair)).getExecBucketDead(tick, true), true),
            RAY,
            "the non-lent accumulator rests raw principal: its unit index is RAY"
        );
        assertEq(_clampSlack(tick, true, false), 2, "one raw unit plus the reconstruction's last wei");
        _assertClampGuarantee(tick, true, false, "after the clamped non-lent fill");
        assertLe(_clampDeficit(tick, true, false), 1, "at L == RAY the value floor is the identity");
        assertGt(_clampResting(tick, true, false), 0, "the clamp left the bucket resting");
    }
}
