// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSwapStaleHarvestFeeGateRisingTest is UniPoolPairFillFixture {
    uint128 internal constant GIANT_WALL = 1e32;
    uint128 internal constant DRAIN_IN = 40_000_000e18;
    uint128 internal constant FREEZING_IN = 4e31;
    uint128 internal constant NORMAL_IN = 200_000e18;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function setUp() public override {
        super.setUp();
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, only);
    }

    function _swapToken1Out(uint128 amountIn) internal returns (uint256 out_) {
        token0.mint(taker, amountIn);
        uint256 before = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        out_ = token1.balanceOf(taker) - before;
    }

    function _strandGiantStaleToken1Wall() internal returns (int24 wallTick_) {
        (, uint256 pHiWad) = pair.reconRangeWad();
        wallTick_ = TickMath._calcTickAtPrice(pHiWad, TickMath.Rounding.Down, tickGrid) + 1;
        token1.mint(maker, GIANT_WALL);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, wallTick_, GIANT_WALL, false, address(0));
        vm.stopPrank();

        assertGt(_swapToken1Out(DRAIN_IN), 0, "draining swap succeeds (stale-priority)");
        assertGe(pair.spotWad(), TickMath._calcPriceAtTick(wallTick_, tickGrid), "the drain traversed the wall");
        assertFalse(_unpriceable(), "the drained pool still quotes (pre-condition for the heal-only gate)");
    }

    function _unpriceable() internal view returns (bool unpriceable_) {
        try IUniPoolPair(address(pair)).quoteAmountOut(true, uint128(1e18)) returns (
            uint128, uint256, uint256, uint256
        ) {
            unpriceable_ = false;
        } catch {
            unpriceable_ = true;
        }
    }

    function test_swapStaleHarvest_freezingFeeReverts_token1Out() public {
        _strandGiantStaleToken1Wall();

        token0.mint(taker, FREEZING_IN);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        pair.swap(SwapParams({ amountIn: FREEZING_IN, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();

        assertFalse(_unpriceable(), "the freezing zero-residual harvest was rejected, the curve still quotes");
    }

    function test_swapStaleHarvest_quoteRevertsExactlyLikeSwap_token1Out() public {
        _strandGiantStaleToken1Wall();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(false, FREEZING_IN);
    }

    function test_swapStaleHarvest_normalHarvestStillWorks_token1Out() public {
        _strandGiantStaleToken1Wall();

        (uint128 quoted, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) =
            IUniPoolPair(address(pair)).quoteAmountOut(false, NORMAL_IN);
        assertEq(residualNetIn, 0, "the stale wall absorbs the whole flow");
        assertEq(residualOut, 0, "no curve leg");
        assertEq(wallOut, quoted, "the whole output is the wall's");

        uint128 reserve1Before = pair.ledger1().pricingReserve;
        assertEq(_swapToken1Out(NORMAL_IN), quoted, "a normally-sized stale harvest fills at its quote");
        assertEq(pair.ledger1().pricingReserve, reserve1Before, "zero residual: no out-side curve movement");
        assertFalse(_unpriceable(), "the curve still quotes after a normal stale harvest");
        _assertWedgeBoth();
    }
}
