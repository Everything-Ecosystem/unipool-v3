// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolPairQuoteAmountInVerifyFixture is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    UniPoolQuoter internal quoter;
    IUniPoolPair internal ipair;

    uint128 internal constant PROBE_INSIDE_BAND = 1e6;
    uint128 internal constant PROBE_BEYOND_BAND = 1e8;

    struct Tally {
        uint256 points;
        uint256 dust;
        uint256 maxDust;
        uint256 maxDustTarget;
        uint256 maxDustRelWad;
        uint256 walls;
        uint256 curveBoundUnavailable;
        uint256 cheaperInsideBand;
        uint256 cheaperBeyondBand;
    }

    function setUp() public virtual override {
        super.setUp();
        quoter = deployQuoter(owner, address(factory));
        ipair = IUniPoolPair(address(pair));
        assertEq(ipair.getSwapPriceToleranceBps(), type(uint16).max, "the fixture disables the spread guard");
    }

    function _placeOrder(bool inputIsToken0, int24 tick, uint128 amount, bool isLent)
        internal
        returns (uint128 rested)
    {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, amount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        (, rested) = pair.placeOrderTracked(inputIsToken0, tick, amount, isLent, address(0));
        vm.stopPrank();
    }

    function _tryPlaceOrder(bool inputIsToken0, int24 tick, uint128 amount, bool isLent) internal returns (bool ok) {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, amount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        try pair.placeOrder(inputIsToken0, tick, amount, isLent, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            ok = true;
        } catch { }
        vm.stopPrank();
    }

    function _tokens(bool isToken0Out) internal view returns (MockERC20 tin, MockERC20 tout) {
        (tin, tout) = isToken0Out ? (token1, token0) : (token0, token1);
    }

    function _swapWithFloor(bool isToken0Out, uint128 amountIn, uint128 minOut) internal returns (uint256 out) {
        (MockERC20 tin, MockERC20 tout) = _tokens(isToken0Out);
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: minOut, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out = tout.balanceOf(taker) - before;
    }

    function _trySwapOut(bool isToken0Out, uint128 amountIn) internal returns (bool ok, uint256 out) {
        (MockERC20 tin, MockERC20 tout) = _tokens(isToken0Out);
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ok = true;
        } catch { }
        vm.stopPrank();
        out = tout.balanceOf(taker) - before;
    }

    function _assertNotShort(Ledger memory l, uint256 bal, bool isToken0, string memory side) internal view {
        uint256 realizedFees = ipair.getRealizedFeeReserve(isToken0);
        uint256 grossBorrowed = l.totalBorrowed + l.frontedYield;
        uint256 escrowSpill = grossBorrowed.zeroFloorSub(l.pricingReserve);
        uint256 reserved = uint256(l.pricingReserve).zeroFloorSub(grossBorrowed) + realizedFees
            + (uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance).zeroFloorSub(escrowSpill)
            + l.fillClaimsOwed;
        assertGe(bal, reserved, string.concat("pool short on ", side));
    }

    function _assertPoolNotShort() internal view {
        _assertNotShort(pair.ledger0(), token0.balanceOf(address(pair)), true, "token0");
        _assertNotShort(pair.ledger1(), token1.balanceOf(address(pair)), false, "token1");
        _assertWedgeBoth();
    }

    function _checkExactOut(bool isToken0Out, uint128 target, uint256 snap, Tally memory t) internal {
        (uint128 amountIn, uint128 delivered) = ipair.quoteAmountIn(isToken0Out, target);
        assertGe(delivered, target, "delivered covers the target");

        uint256 got = _swapWithFloor(isToken0Out, amountIn, target);
        assertEq(got, delivered, "swap(amountIn, floor = target) delivers exactly the quoted output");
        _assertPoolNotShort();
        vm.revertToState(snap);

        if (amountIn > 1) {
            (bool ok, uint256 less) = _trySwapOut(isToken0Out, amountIn - 1);
            assertTrue(!ok || less < target, "one wei less still reaches the target");
            vm.revertToState(snap);
        }
        if (_reachesTarget(isToken0Out, amountIn, PROBE_INSIDE_BAND, target, snap)) t.cheaperInsideBand++;
        if (_reachesTarget(isToken0Out, amountIn, PROBE_BEYOND_BAND, target, snap)) t.cheaperBeyondBand++;

        (MockERC20 tin,) = _tokens(isToken0Out);
        try quoter.getAmountIn(address(pair), address(tin), target) returns (uint128 curveOnly) {
            assertLe(amountIn, curveOnly, "the wall-aware input exceeds the curve-only upper bound");
        } catch {
            t.curveBoundUnavailable++;
        }
        (, uint256 wallOut,,) = ipair.quoteAmountOut(isToken0Out, amountIn);

        t.points++;
        if (wallOut > 0) t.walls++;
        if (delivered > target) {
            t.dust++;
            uint256 d = delivered - target;
            if (d > t.maxDust) {
                t.maxDust = d;
                t.maxDustTarget = target;
            }
            uint256 rel = d * 1e18 / target;
            if (rel > t.maxDustRelWad) t.maxDustRelWad = rel;
        }
    }

    function _reachesTarget(bool isToken0Out, uint128 amountIn, uint128 probe, uint128 target, uint256 snap)
        internal
        returns (bool reaches)
    {
        if (amountIn <= probe) return false;
        (bool ok, uint256 out) = _trySwapOut(isToken0Out, amountIn - probe);
        reaches = ok && out >= target;
        vm.revertToState(snap);
    }

    function _logTally(string memory label, Tally memory t) internal pure {
        console2.log(label);
        console2.log("  points", t.points);
        console2.log("  points crossing a wall", t.walls);
        console2.log("  points with dust", t.dust);
        console2.log("  max dust (wei)", t.maxDust);
        console2.log("  max dust target (wei)", t.maxDustTarget);
        console2.log("  max dust / target (wad)", t.maxDustRelWad);
        console2.log("  curve-only bound unavailable", t.curveBoundUnavailable);
        console2.log("  cheaper input 1e6 wei below the quote", t.cheaperInsideBand);
        console2.log("  cheaper input 1e8 wei below the quote", t.cheaperBeyondBand);
    }
}
