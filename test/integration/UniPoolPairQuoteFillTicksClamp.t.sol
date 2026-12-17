// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairQuoteFillTicksClampTest is UniPoolPairFillFixture {
    uint16 internal constant FLOOR = 8;
    uint16 internal constant CEILING = 16;
    uint256 internal constant WALLS = 20;

    struct Quote {
        uint128 amountOut;
        uint256 wallOut;
        uint256 residualNetIn;
        uint256 residualOut;
    }

    struct Capped {
        uint256 out;
        uint256 fills;
        uint256 wallOut;
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function setUp() public override {
        super.setUp();
        factory.setFillTicks(FLOOR, CEILING, _pairs());
    }

    function _pairs() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = IUniPoolPair(address(pair));
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _book(bool isToken0Out) internal {
        int24 st = _spotTick();
        MockERC20 tin = isToken0Out ? token0 : token1;
        uint128 size = isToken0Out ? 5000e18 : 2500e18;
        tin.mint(maker, uint256(size) * WALLS);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        for (uint256 i; i < WALLS; ++i) {
            int24 tick = isToken0Out ? st - 1 - int24(int256(i)) : st + 1 + int24(int256(i));
            pair.placeOrderTracked(isToken0Out, tick, size, false, address(0));
        }
        vm.stopPrank();
    }

    function _quote(bool isToken0Out, uint128 amountIn, uint16 cap) internal view returns (Quote memory q_) {
        (q_.amountOut, q_.wallOut, q_.residualNetIn, q_.residualOut) = _p().quoteAmountOut(isToken0Out, amountIn, cap);
    }

    function _assertSameQuote(Quote memory a, Quote memory b, string memory what) internal pure {
        assertEq(a.amountOut, b.amountOut, string.concat(what, ": the same output"));
        assertEq(a.wallOut, b.wallOut, string.concat(what, ": the same wall output"));
        assertEq(a.residualNetIn, b.residualNetIn, string.concat(what, ": the same curve input"));
        assertEq(a.residualOut, b.residualOut, string.concat(what, ": the same curve output"));
    }

    function _swapCapped(bool isToken0Out, uint128 amountIn, uint128 minOut, uint16 cap)
        internal
        returns (Capped memory c_)
    {
        MockERC20 tin = isToken0Out ? token1 : token0;
        MockERC20 tout = isToken0Out ? token0 : token1;
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: minOut, isToken0Out: isToken0Out, to: taker, callBackData: ""
            }),
            cap
        );
        vm.stopPrank();
        c_.out = tout.balanceOf(taker) - before;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) ++c_.fills;
            if (logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                c_.wallOut = abi.decode(logs[i].data, (SwapFlowData)).wallOut;
            }
        }
    }

    function _trySwapCapped(bool isToken0Out, uint128 amountIn, uint16 cap) internal returns (bool ok_, uint256 out_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        MockERC20 tout = isToken0Out ? token0 : token1;
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" }), cap
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
        out_ = tout.balanceOf(taker) - before;
    }

    function _amountIn(bool isToken0Out) internal pure returns (uint128 amountIn_) {
        amountIn_ = isToken0Out ? 600_000e18 : 1_200_000e18;
    }

    function _assertQuoteOutClamps(bool isToken0Out) internal {
        _book(isToken0Out);
        uint128 amountIn = _amountIn(isToken0Out);
        Quote memory atFloor = _quote(isToken0Out, amountIn, FLOOR);
        Quote memory atCeiling = _quote(isToken0Out, amountIn, CEILING);
        assertGt(atCeiling.wallOut, atFloor.wallOut, "the ceiling fills more walls than the floor on this book");
        assertGt(atCeiling.amountOut, atFloor.amountOut, "and pays the taker more");
        _assertSameQuote(_quote(isToken0Out, amountIn, 2), atFloor, "a cap under the floor quotes the floor");
        _assertSameQuote(_quote(isToken0Out, amountIn, 0), atFloor, "a zero cap quotes the floor");
        _assertSameQuote(_quote(isToken0Out, amountIn, 40), atCeiling, "a cap over the ceiling quotes the ceiling");
        _assertSameQuote(
            _quote(isToken0Out, amountIn, type(uint16).max), atCeiling, "the widest cap quotes the ceiling"
        );

        uint256 snap = vm.snapshotState();
        Capped memory low = _swapCapped(isToken0Out, amountIn, 0, 2);
        assertEq(low.out, atFloor.amountOut, "the swap capped under the floor delivers its quote");
        assertEq(low.wallOut, atFloor.wallOut, "and fills the walls its quote fills");
        assertEq(low.fills, FLOOR, "a cap under the floor fills the floor's count of walls");
        vm.revertToState(snap);

        Capped memory high = _swapCapped(isToken0Out, amountIn, 0, 40);
        assertEq(high.out, atCeiling.amountOut, "the swap capped over the ceiling delivers its quote");
        assertEq(high.wallOut, atCeiling.wallOut, "and fills the walls its quote fills");
        assertEq(high.fills, CEILING, "a cap over the ceiling fills the ceiling's count of walls");
        vm.revertToState(snap);
    }

    function _assertQuoteInClamps(bool isToken0Out) internal {
        _book(isToken0Out);
        uint128 target = _quote(isToken0Out, _amountIn(isToken0Out), CEILING).amountOut;
        (uint128 inFloor, uint128 outFloor) = _p().quoteAmountIn(isToken0Out, target, FLOOR);
        (uint128 inCeiling, uint128 outCeiling) = _p().quoteAmountIn(isToken0Out, target, CEILING);
        assertGt(inFloor, inCeiling, "fewer walls under the floor: the same output costs more input");

        (uint128 inLow, uint128 outLow) = _p().quoteAmountIn(isToken0Out, target, 2);
        assertEq(inLow, inFloor, "a cap under the floor names the floor's input");
        assertEq(outLow, outFloor, "and the floor's output");
        (uint128 inZero, uint128 outZero) = _p().quoteAmountIn(isToken0Out, target, 0);
        assertEq(inZero, inFloor, "a zero cap names the floor's input");
        assertEq(outZero, outFloor, "and the floor's output");
        (uint128 inHigh, uint128 outHigh) = _p().quoteAmountIn(isToken0Out, target, 40);
        assertEq(inHigh, inCeiling, "a cap over the ceiling names the ceiling's input");
        assertEq(outHigh, outCeiling, "and the ceiling's output");
        (uint128 inWide, uint128 outWide) = _p().quoteAmountIn(isToken0Out, target, type(uint16).max);
        assertEq(inWide, inCeiling, "the widest cap names the ceiling's input");
        assertEq(outWide, outCeiling, "and the ceiling's output");

        _assertCappedExactOut(isToken0Out, target, inLow, outLow, 2, FLOOR);
        _assertCappedExactOut(isToken0Out, target, inHigh, outHigh, 40, CEILING);
    }

    function _assertCappedExactOut(
        bool isToken0Out,
        uint128 target,
        uint128 amountIn,
        uint128 delivered,
        uint16 cap,
        uint256 walls
    ) internal {
        string memory what = string.concat("cap ", vm.toString(uint256(cap)));
        assertGe(delivered, target, string.concat(what, ": the exact-out quote covers the target"));
        uint256 snap = vm.snapshotState();
        Capped memory c = _swapCapped(isToken0Out, amountIn, target, cap);
        assertEq(c.out, delivered, string.concat(what, ": the capped swap of the quoted input delivers the quote"));
        assertEq(c.fills, walls, string.concat(what, ": the capped swap fills the clamped count of walls"));
        vm.revertToState(snap);
        (bool ok, uint256 less) = _trySwapCapped(isToken0Out, amountIn - 1, cap);
        assertTrue(!ok || less < target, string.concat(what, ": one wei less falls short of the target"));
        vm.revertToState(snap);
    }

    function test_quoteAmountOut_capOutsideTheBand_clampsLikeTheCappedSwap_token0Out() public {
        _assertQuoteOutClamps(true);
    }

    function test_quoteAmountOut_capOutsideTheBand_clampsLikeTheCappedSwap_token1Out() public {
        _assertQuoteOutClamps(false);
    }

    function test_quoteAmountIn_capOutsideTheBand_clampsLikeTheCappedSwap_token0Out() public {
        _assertQuoteInClamps(true);
    }

    function test_quoteAmountIn_capOutsideTheBand_clampsLikeTheCappedSwap_token1Out() public {
        _assertQuoteInClamps(false);
    }
}
