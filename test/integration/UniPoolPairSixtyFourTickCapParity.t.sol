// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { SwapFlowData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairFees } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { UniPoolPairSweepPlan as SweepPlan } from "../../src/libraries/UniPoolPairSweepPlan.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

contract UniPoolPairSixtyFourTickCapParityTest is UniPoolPairSwapWithHintFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant WALLS = 70;
    uint256 internal constant STOPS = 5;

    struct Stop {
        uint128 amountIn;
        uint256 walls;
        string name;
    }

    function setUp() public override {
        super.setUp();
        (, uint16 cap) = _p().getFillTicks();
        assertEq(cap, PairConstants.HARD_MAX_FILL_TICKS, "the pair fills up to the hard cap of ticks");
    }

    function recordSwapFlow(bool isToken0Out, uint128 amountIn)
        external
        returns (Run memory r_, SwapFlowData memory d_)
    {
        Vm.Log[] memory logs;
        (r_, logs) = _swapRunLogged(isToken0Out, amountIn, 0, false, 0);
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(pair) && logs[i].topics.length != 0
                    && logs[i].topics[0] == IUniPoolPairCore.Swap.selector
            ) d_ = abi.decode(logs[i].data, (SwapFlowData));
        }
    }

    function _curve() internal view returns (CryptoSwapMath.CurveState memory c_) {
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 d, uint64 p0, uint64 p1) = _p().getCurveParams();
        (uint256 r0, uint256 r1) = _p().getReserves();
        c_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _reference(bool isToken0Out, uint256 size)
        internal
        view
        returns (uint256[] memory reach_, uint256[] memory costs_)
    {
        uint256 cap = PairConstants.HARD_MAX_FILL_TICKS;
        CryptoSwapMath.CurveState memory c = _curve();
        reach_ = new uint256[](cap);
        costs_ = new uint256[](cap);
        uint256 funded;
        for (uint256 j; j < cap; ++j) {
            uint256 b = TickMath._calcPriceAtTick(wallTicks[j], grid);
            (uint256 positioning, bool inRange) = SweepPlan._curveInputToPriceForTest(c, isToken0Out, b);
            assertTrue(inRange && positioning != 0, "every capped wall lies ahead inside the bracket");
            reach_[j] = funded + positioning;
            costs_[j] = isToken0Out ? size.fullMulDivUp(WAD, b) : size.fullMulDivUp(b, WAD);
            funded += costs_[j];
        }
    }

    function _gross(uint256 net) internal view returns (uint128 gross_) {
        (uint24 lpPips, uint24 protocolPips,) = _p().getFeesPips();
        gross_ = uint128(net.fullMulDivUp(PIPS, PIPS - lpPips - protocolPips));
    }

    function _stops(bool isToken0Out) internal returns (Stop[STOPS] memory s_) {
        uint256 units = isToken0Out ? 5000 : 2500;
        _walls(WALLS, units, isToken0Out, false);
        (uint256[] memory reach, uint256[] memory costs) = _reference(isToken0Out, units * _unit(isToken0Out));
        uint256 cap = PairConstants.HARD_MAX_FILL_TICKS;
        uint256[STOPS] memory walls = [uint256(1), 32, cap - 1, cap, cap];
        for (uint256 i; i < STOPS; ++i) {
            uint256 k = walls[i] - 1;
            bool past = i + 1 == STOPS;
            uint256 net = past ? (reach[k] + costs[k]) * 5 / 4 : reach[k] + costs[k] / 2;
            s_[i] = Stop({
                amountIn: _gross(net),
                walls: walls[i],
                name: past ? "past the capped book" : string.concat("stop at wall ", vm.toString(walls[i]))
            });
        }
    }

    function _assertQuoteMatchesTheSwap(bool isToken0Out, Stop memory s) internal returns (Run memory u_) {
        assertEq(_p().quoteSwapPlan(isToken0Out, s.amountIn), s.walls, string.concat(s.name, ": the planned stop"));
        (uint128 out, uint256 wallOut, uint256 residualNetIn, uint256 residualOut) =
            _p().quoteAmountOut(isToken0Out, s.amountIn);
        SwapFlowData memory d;
        (u_, d) = this.recordSwapFlow(isToken0Out, s.amountIn);
        assertTrue(u_.ok, string.concat(s.name, ": the swap lands"));
        assertEq(u_.out, out, string.concat(s.name, ": the swap delivers the quote"));
        assertEq(u_.fills, s.walls, string.concat(s.name, ": one fill per planned wall"));
        assertEq(d.wallOut, wallOut, string.concat(s.name, ": the wall output is the quoted one"));
        assertEq(d.residualNetIn, residualNetIn, string.concat(s.name, ": the curve input is the quoted one"));
        assertEq(d.residualOut, residualOut, string.concat(s.name, ": the curve output is the quoted one"));
    }

    function _assertHintsBookTheSwap(bool isToken0Out, Stop memory s, Run memory unhinted, uint256 snap) internal {
        uint16[6] memory hints = [uint16(0), 63, 64, 65, type(uint16).max, uint16(s.walls)];
        for (uint256 i; i < hints.length; ++i) {
            Run memory h = this.recordSwap(isToken0Out, s.amountIn, 0, true, hints[i]);
            string memory label = string.concat(s.name, ", hint ", vm.toString(uint256(hints[i])));
            _assertSameRun(unhinted, h, label);
            assertEq(h.returned, h.out, string.concat(label, ": returns what it delivers"));
            vm.revertToState(snap);
        }
    }

    function _assertQuotesAndHints(bool isToken0Out) internal {
        Stop[STOPS] memory stops = _stops(isToken0Out);
        for (uint256 i; i < STOPS; ++i) {
            uint256 snap = vm.snapshotState();
            Run memory unhinted = _assertQuoteMatchesTheSwap(isToken0Out, stops[i]);
            vm.revertToState(snap);
            _assertHintsBookTheSwap(isToken0Out, stops[i], unhinted, snap);
        }
    }

    function _assertExactOutRoundTrip(bool isToken0Out, Stop memory s) internal {
        (uint128 target,,,) = _p().quoteAmountOut(isToken0Out, s.amountIn);
        (uint128 amountIn, uint128 delivered) = _p().quoteAmountIn(isToken0Out, target);
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(_tokenIn(isToken0Out)));
        assertLe(
            amountIn,
            UniPoolPairFees.getAmountIn(info.curve, info.isToken0Out, target, info.fees),
            string.concat(s.name, ": the walls only cheapen the curve-only input")
        );
        assertGe(delivered, target, string.concat(s.name, ": the exact-out quote covers the target"));
        (uint128 forward,,,) = _p().quoteAmountOut(isToken0Out, amountIn);
        assertEq(forward, delivered, string.concat(s.name, ": the forward quote of that input is the delivered output"));
        uint256 snap = vm.snapshotState();
        Run memory r = this.recordSwap(isToken0Out, amountIn, target, false, 0);
        assertTrue(r.ok, string.concat(s.name, ": the swap of the quoted input lands at the target floor"));
        assertEq(r.out, delivered, string.concat(s.name, ": and delivers exactly the quoted output"));
        vm.revertToState(snap);
        Run memory less = this.recordSwap(isToken0Out, amountIn - 1, target, false, 0);
        assertFalse(less.ok, string.concat(s.name, ": one wei less misses the target"));
        assertEq(
            bytes4(less.ret),
            IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
            string.concat(s.name, ": on the slippage floor")
        );
        vm.revertToState(snap);
    }

    function _assertExactOutRoundTrips(bool isToken0Out) internal {
        Stop[STOPS] memory stops = _stops(isToken0Out);
        for (uint256 i; i < STOPS; ++i) {
            _assertExactOutRoundTrip(isToken0Out, stops[i]);
        }
    }

    function test_swap_seventyWallsAtTheTickCap_quoteAndHintsBookTheSwap_token0Out() public {
        _assertQuotesAndHints(true);
    }

    function test_swap_seventyWallsAtTheTickCap_quoteAndHintsBookTheSwap_token1Out() public {
        _assertQuotesAndHints(false);
    }

    function test_quoteAmountIn_seventyWallsAtTheTickCap_roundTripsThroughTheSwap_token0Out() public {
        _assertExactOutRoundTrips(true);
    }

    function test_quoteAmountIn_seventyWallsAtTheTickCap_roundTripsThroughTheSwap_token1Out() public {
        _assertExactOutRoundTrips(false);
    }
}
