// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { UniPoolPairSwapFillFixture } from "./UniPoolPairSwapFill.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract SwapStaleHarvestFeeGate is UniPoolPairSwapFillFixture {
    function _strandGiantStaleWall() internal returns (int24 wallTick_) {
        (uint256 pLoWad,) = pair.reconRangeWad();
        wallTick_ = TickMath._calcTickAtPrice(pLoWad, TickMath.Rounding.Up, OnePercentGrid.GRID) - 1;
        _place(maker, true, 1e32, wallTick_, false);

        uint256 out1 = _swap(20_000_000e18, true);
        assertGt(out1, 0, "draining swap succeeds (stale-priority)");
        assertLe(
            pair.spotWad(), TickMath._calcPriceAtTick(wallTick_, OnePercentGrid.GRID), "the drain traversed the wall"
        );
        assertFalse(_unpriceable(), "the drained pool still quotes (pre-condition for the heal-only gate)");
    }

    function test_swapStaleHarvest_freezingFeeReverts() public {
        _strandGiantStaleWall();

        uint128 amountIn = 4e31;
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();

        assertFalse(_unpriceable(), "the freezing zero-residual harvest was rejected, the curve still quotes");
    }

    function test_swapStaleHarvest_quoteRevertsExactlyLikeSwap() public {
        _strandGiantStaleWall();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        IUniPoolPairViews(address(pair)).quoteAmountOut(true, 4e31);
    }

    function test_swapStaleHarvest_normalHarvestStillWorks() public {
        _strandGiantStaleWall();

        uint128 t0ReserveBefore = pair.ledger0().pricingReserve;
        uint256 out2 = _swap(100_000e18, true);
        assertGt(out2, 0, "a normally-sized stale harvest still fills");
        assertEq(pair.ledger0().pricingReserve, t0ReserveBefore, "zero residual: no out-side curve movement");
        assertFalse(_unpriceable(), "the curve still quotes after a normal stale harvest");
        _assertWedgeBoth();
    }

    function testFuzz_swapStaleHarvest_neverFreezesPriceablePool(uint128 amountIn) public {
        _strandGiantStaleWall();
        amountIn = uint128(bound(amountIn, 1e18, 1e32));

        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) { }
            catch { }
        vm.stopPrank();

        assertFalse(_unpriceable(), "no stale harvest leaves a priceable pool unpriceable");
    }

    function _unpriceable() internal view returns (bool) {
        try IUniPoolPairViews(address(pair)).quoteAmountOut(true, uint128(1e18)) returns (
            uint128, uint256, uint256, uint256
        ) {
            return false;
        } catch {
            return true;
        }
    }
}
