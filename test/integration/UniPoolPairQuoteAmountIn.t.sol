// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { BorrowParams, ExecBucket, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairQuoteAmountInTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant GRID_N = 60;
    uint256 internal constant EXACT_OUT_RATIO = 3000;
    uint256 internal constant SCENARIOS = 4;

    UniPoolQuoter internal quoter;
    IUniPoolPair internal ipair;

    struct Tally {
        uint256 points;
        uint256 dust;
        uint256 maxDust;
        uint256 walls;
    }

    function setUp() public override {
        super.setUp();
        quoter = deployQuoter(owner, address(factory));
        ipair = IUniPoolPair(address(pair));
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _placeOrder(bool inputIsToken0, int24 tick, uint128 amount, bool isLent) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, amount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(inputIsToken0, tick, amount, isLent, address(0));
        vm.stopPrank();
    }

    function _buildScenario(uint8 id) internal {
        if (id == 3) _swapToken0Out(105_000e18);
        int24 st = _spotTick();
        (uint256 r0, uint256 r1) = ipair.getReserves();
        if (id == 0) return;
        if (id == 1) {
            _placeOrder(true, st - 2, uint128(r0 * 4 / 100 + 12_345), false);
            _placeOrder(false, st + 3, uint128(r1 * 4 / 100 + 54_321), false);
            return;
        }
        if (id == 2) {
            _placeOrder(true, st - 1, uint128(r0 * 5 / 1000 + 7), false);
            _placeOrder(true, st - 4, uint128(r0 * 25 / 1000 + 77), true);
            _placeOrder(true, st - 8, uint128(r0 * 75 / 1000 + 777), false);
            _placeOrder(false, st + 2, uint128(r1 * 5 / 1000 + 3), false);
            _placeOrder(false, st + 5, uint128(r1 * 25 / 1000 + 33), true);
            _placeOrder(false, st + 9, uint128(r1 * 75 / 1000 + 333), false);
            return;
        }
        _placeOrder(true, st, uint128(r0 * 5 / 1000 + 7), false);
        _placeOrder(true, st - 1, uint128(r0 * 25 / 1000 + 77), true);
        _placeOrder(false, st + 1, uint128(r1 * 5 / 1000 + 3), false);
        _placeOrder(false, st + 2, uint128(r1 * 25 / 1000 + 33), true);
    }

    function _grid(uint256 reserve, uint256 ratio) internal pure returns (uint128[] memory g) {
        g = new uint128[](GRID_N);
        int256 lnr = FixedPointMathLib.lnWad(int256(ratio * 1e18));
        for (uint256 i; i < GRID_N; i++) {
            uint256 f = uint256(FixedPointMathLib.expWad(lnr * int256(i) / int256(GRID_N - 1)));
            g[i] = uint128(reserve * f / 1e22 + (i * 7919) % 1013);
            if (i > 0) require(g[i] > g[i - 1], "grid not ascending");
        }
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

    function _swapCappedWithFloor(bool isToken0Out, uint128 amountIn, uint128 minOut, uint16 cap)
        internal
        returns (uint256 out)
    {
        (MockERC20 tin, MockERC20 tout) = _tokens(isToken0Out);
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: minOut, isToken0Out: isToken0Out, to: taker, callBackData: ""
            }),
            cap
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

    function _trySwapCappedOut(bool isToken0Out, uint128 amountIn, uint16 cap) internal returns (bool ok, uint256 out) {
        (MockERC20 tin, MockERC20 tout) = _tokens(isToken0Out);
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" }), cap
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

    function _checkPoint(bool isToken0Out, uint128 target, uint256 snap, Tally memory t) internal {
        (uint128 amountIn, uint128 delivered) = ipair.quoteAmountIn(isToken0Out, target);
        assertGe(delivered, target, "delivered covers the target");
        (uint128 forward, uint256 wallOut,,) = ipair.quoteAmountOut(isToken0Out, amountIn);
        assertEq(forward, delivered, "delivered == quoteAmountOut(amountIn)");

        uint256 got = _swapWithFloor(isToken0Out, amountIn, target);
        assertEq(got, delivered, "swap(amountIn) delivers exactly the quoted output");
        _assertPoolNotShort();
        vm.revertToState(snap);

        if (amountIn > 1) {
            (bool ok, uint256 less) = _trySwapOut(isToken0Out, amountIn - 1);
            assertTrue(!ok || less < target, "one wei less still reaches the target");
            vm.revertToState(snap);
        }
        t.points++;
        if (delivered > target) t.dust++;
        if (delivered - target > t.maxDust) t.maxDust = delivered - target;
        if (wallOut > 0) t.walls++;
    }

    function _runGrid(uint8 scenario, bool isToken0Out) internal {
        _buildScenario(scenario);
        (uint256 r0, uint256 r1) = ipair.getReserves();
        uint128[] memory grid = _grid(isToken0Out ? r0 : r1, EXACT_OUT_RATIO);
        uint256 snap = vm.snapshotState();
        Tally memory t;
        for (uint256 i; i < grid.length; i++) {
            _checkPoint(isToken0Out, grid[i], snap, t);
        }
        assertEq(t.points, GRID_N, "every grid point checked");
        console2.log("scenario", uint256(scenario));
        console2.log("isToken0Out", isToken0Out);
        console2.log("points", t.points);
        console2.log("points with dust", t.dust);
        console2.log("max dust (wei)", t.maxDust);
        console2.log("points crossing a wall", t.walls);
    }

    function test_quoteAmountIn_grid_noWalls_token0Out() public {
        _runGrid(0, true);
    }

    function test_quoteAmountIn_grid_noWalls_token1Out() public {
        _runGrid(0, false);
    }

    function test_quoteAmountIn_grid_oneWall_token0Out() public {
        _runGrid(1, true);
    }

    function test_quoteAmountIn_grid_oneWall_token1Out() public {
        _runGrid(1, false);
    }

    function test_quoteAmountIn_grid_ladderWithLentWall_token0Out() public {
        _runGrid(2, true);
    }

    function test_quoteAmountIn_grid_ladderWithLentWall_token1Out() public {
        _runGrid(2, false);
    }

    function test_quoteAmountIn_grid_nearTickWalls_token0Out() public {
        _runGrid(3, true);
    }

    function test_quoteAmountIn_grid_nearTickWalls_token1Out() public {
        _runGrid(3, false);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_quoteAmountIn_parityAndMinimality(uint128 rawTarget, bool isToken0Out, uint8 rawScenario) public {
        _buildScenario(uint8(rawScenario % SCENARIOS));
        (uint256 r0, uint256 r1) = ipair.getReserves();
        uint256 outReserve = isToken0Out ? r0 : r1;
        uint128 target = uint128(bound(rawTarget, 1e15, outReserve * EXACT_OUT_RATIO / 1e4));
        uint256 snap = vm.snapshotState();
        Tally memory t;
        _checkPoint(isToken0Out, target, snap, t);
    }

    function _deadResting0(int24 tick) internal view returns (uint256) {
        ExecBucket memory b = ipair.getExecBucketDead(tick, true);
        return ExecMath._bucketResting(b.orderFixedNorm, b.remainingFactor);
    }

    function test_quoteAmountIn_unreachableBand_namesTheSmallestReachableOutput() public {
        int24 tick = _spotTick();
        _placeOrder(true, tick, 20_000e18, false);
        (uint128 minTokenAmount,) = ipair.getMinTokenAmounts();
        uint256 snap = vm.snapshotState();

        uint128 lo = 1000;
        uint128 hi = 300_000e18;
        {
            _trySwapOut(true, hi);
            assertEq(ipair.getExecTickVersionDead(tick, true), 1, "the search ceiling consumes the wall whole");
            vm.revertToState(snap);
        }
        while (hi - lo > 1) {
            uint128 mid = lo + (hi - lo) / 2;
            _trySwapOut(true, mid);
            bool consumed = ipair.getExecTickVersionDead(tick, true) == 1;
            vm.revertToState(snap);
            if (consumed) hi = mid;
            else lo = mid;
        }
        (, uint256 outFull) = _trySwapOut(true, hi);
        assertEq(_deadResting0(tick), 0, "hi consumes the wall whole");
        vm.revertToState(snap);
        (, uint256 outPin) = _trySwapOut(true, lo);
        assertApproxEqAbs(_deadResting0(tick), minTokenAmount, 1, "lo pins the wall at the placement minimum");
        _assertPoolNotShort();
        vm.revertToState(snap);
        assertGt(outFull, outPin, "the clamp opens a gap in the reachable outputs");
        console2.log("clamp gap (wei)", outFull - outPin);

        uint128 gapTarget = uint128(outFull - 1);
        (uint128 amountIn, uint128 delivered) = ipair.quoteAmountIn(true, gapTarget);
        assertEq(amountIn, hi, "inside the gap the quote names the full fill");
        assertEq(delivered, outFull, "and reports the smallest reachable output above the target");
        assertGt(delivered, gapTarget, "the dust is visible to the caller");

        (uint128 amountInPin, uint128 deliveredPin) = ipair.quoteAmountIn(true, uint128(outPin));
        assertGe(deliveredPin, outPin, "the last reachable output below the gap is covered");
        assertApproxEqAbs(amountInPin, lo, 1e9, "quoted within the curve solve's resolution of the observed input");
        (, uint256 got) = _trySwapOut(true, amountInPin);
        assertEq(got, deliveredPin, "the quoted input delivers the reported output");
        vm.revertToState(snap);
        (bool ok, uint256 less) = _trySwapOut(true, amountInPin - 1);
        assertTrue(!ok || less < outPin, "one wei less falls short");
    }

    function test_quoteAmountIn_staleAllOrNothingWall_namesItsFullFill() public {
        int24 tick = _spotTick();
        _placeOrder(true, tick, 20_000e18, false);
        (uint128 minTokenAmount,) = ipair.getMinTokenAmounts();
        uint256 snap = vm.snapshotState();
        uint128 lo = 1000;
        uint128 hi = 300_000e18;
        while (hi - lo > 1) {
            uint128 mid = lo + (hi - lo) / 2;
            _trySwapOut(true, mid);
            bool consumed = ipair.getExecTickVersionDead(tick, true) == 1;
            vm.revertToState(snap);
            if (consumed) hi = mid;
            else lo = mid;
        }
        _trySwapOut(true, lo);
        uint256 remnant = _deadResting0(tick);
        assertGt(remnant, 0, "the pin leaves a remnant resting");
        assertLe(remnant, minTokenAmount, "the remnant is all-or-nothing");
        assertLt(pair.spotWad(), TickMath._calcPriceAtTick(tick, tickGrid), "the remnant is stale");

        uint128 target = uint128(remnant - 1e6);
        (uint128 amountIn,) = ipair.quoteAmountIn(true, target);
        (, uint256 wallOut,,) = ipair.quoteAmountOut(true, amountIn);
        assertEq(wallOut, remnant, "the quote fills the remnant whole");
        Tally memory t;
        _checkPoint(true, target, vm.snapshotState(), t);
    }

    function test_quoteAmountIn_maxFillTicksOverload_matchesTheCappedSwap() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = ipair;
        factory.setFillTicks(0, 8, pairs);
        int24 st = _spotTick();
        (uint256 r0,) = ipair.getReserves();
        _placeOrder(true, st, uint128(r0 * 5 / 1000 + 7), false);
        _placeOrder(true, st - 1, uint128(r0 * 25 / 1000 + 77), true);
        uint128 target = uint128(r0 * 29 / 100 + 999);
        uint256 snap = vm.snapshotState();

        (uint128 uncapped,) = ipair.quoteAmountIn(true, target);
        (, uint256 wallsUncapped,,) = ipair.quoteAmountOut(true, uncapped);
        assertGt(wallsUncapped, uint256(r0 * 5 / 1000 + 7), "the uncapped swap crosses both walls");
        (uint128 capped, uint128 deliveredCapped) = ipair.quoteAmountIn(true, target, 1);
        (, uint256 wallsCapped,,) = ipair.quoteAmountOut(true, capped, 1);
        assertEq(wallsCapped, uint256(r0 * 5 / 1000 + 7), "the capped swap crosses the first wall only");
        assertGt(capped, uncapped, "one wall instead of two: the capped swap pays more for the same output");
        assertGe(deliveredCapped, target, "the capped quote covers the target");

        uint256 got = _swapCappedWithFloor(true, capped, target, 1);
        assertEq(got, deliveredCapped, "the capped swap delivers exactly the capped quote");
        _assertPoolNotShort();
        vm.revertToState(snap);

        (bool ok, uint256 less) = _trySwapCappedOut(true, capped - 1, 1);
        assertTrue(!ok || less < target, "one wei less falls short under the cap");
        vm.revertToState(snap);

        (uint128 wide, uint128 deliveredWide) = ipair.quoteAmountIn(true, target, type(uint16).max);
        assertEq(wide, uncapped, "a cap above the pair's band clamps to the default");
        assertGe(deliveredWide, target, "and covers the target");
    }

    function test_quoteAmountIn_quoterRoutesToThePair() public {
        _buildScenario(3);
        (uint256 r0, uint256 r1) = ipair.getReserves();
        uint128 target0 = uint128(r0 * 3 / 100 + 5);
        uint128 target1 = uint128(r1 * 3 / 100 + 5);

        (uint128 a, uint128 b) = quoter.quoteAmountIn(address(pair), address(token1), target0);
        (uint128 in0, uint128 out0) = ipair.quoteAmountIn(true, target0);
        assertEq(a, in0, "quoter amountIn == pair amountIn (token0 out)");
        assertEq(b, out0, "quoter delivered == pair delivered (token0 out)");

        (a, b) = quoter.quoteAmountIn(address(pair), address(token0), target1);
        (uint128 in1, uint128 out1) = ipair.quoteAmountIn(false, target1);
        assertEq(a, in1, "quoter amountIn == pair amountIn (token1 out)");
        assertEq(b, out1, "quoter delivered == pair delivered (token1 out)");

        assertLe(
            in0,
            quoter.getAmountIn(address(pair), address(token1), target0),
            "the wall-aware input never exceeds the curve-only upper bound (token0 out)"
        );
        assertLe(
            in1,
            quoter.getAmountIn(address(pair), address(token0), target1),
            "the wall-aware input never exceeds the curve-only upper bound (token1 out)"
        );
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = ipair.getReserves();
        uint256 m0 = ipair.getInterestMultiplier0();
        uint256 yieldAcc = ipair.previewYieldAccumulator(true);
        int24 currentTick = ipair.calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount,
                liquidationTick: currentTick + ipair.getTickBuffer() + tickOffset,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _makeLiquidationPending() internal {
        _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _swapToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        (uint256 stored0, uint256 stored1) = ipair.getReserves();
        (uint128 preview0, uint128 preview1,) = ipair.getReservesAndFees();
        assertTrue(uint256(preview0) != stored0 || uint256(preview1) != stored1, "a liquidation is pending");
    }

    function test_simulateAmountIn_settlesThePreambleFirst() public {
        _makeLiquidationPending();
        uint128 target = 1000e18;
        uint256 snap = vm.snapshotState();

        (uint128 rawIn, uint128 rawOut) = ipair.quoteAmountIn(true, target);
        (uint128 simIn, uint128 simOut) = quoter.simulateAmountIn(address(pair), address(token1), target);
        assertGe(simOut, target, "the simulated input covers the target");
        uint256 got = _swapWithFloor(true, simIn, target);
        assertEq(got, simOut, "the next swap delivers exactly the simulated output");
        _assertPoolNotShort();
        vm.revertToState(snap);

        pair.stabilize();
        (uint128 settledIn, uint128 settledOut) = ipair.quoteAmountIn(true, target);
        assertEq(simIn, settledIn, "simulate == stabilize then quote (input)");
        assertEq(simOut, settledOut, "simulate == stabilize then quote (output)");
        assertTrue(rawIn != simIn || rawOut != simOut, "the raw quote priced the unsettled state");
    }

    function test_quoteAmountIn_revertsTyped() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        ipair.quoteAmountIn(true, 0);
        (uint256 r0,) = ipair.getReserves();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        ipair.quoteAmountIn(true, uint128(r0));
    }

    function test_gas_quoteAmountIn_vsGetAmountIn_vsQuoteAmountOut() public {
        for (uint8 scenario; scenario < SCENARIOS; scenario++) {
            uint256 snap = vm.snapshotState();
            _buildScenario(scenario);
            (uint256 r0,) = ipair.getReserves();
            uint128 target = uint128(r0 * 6 / 100 + 999);

            uint256 g = gasleft();
            (uint128 amountIn,) = ipair.quoteAmountIn(true, target);
            uint256 gasIn = g - gasleft();
            g = gasleft();
            quoter.getAmountIn(address(pair), address(token1), target);
            uint256 gasCurve = g - gasleft();
            g = gasleft();
            ipair.quoteAmountOut(true, amountIn);
            uint256 gasOut = g - gasleft();

            console2.log("scenario", uint256(scenario));
            console2.log("quoteAmountIn gas", gasIn);
            console2.log("getAmountIn gas", gasCurve);
            console2.log("quoteAmountOut gas", gasOut);
            vm.revertToState(snap);
        }
    }

    function test_quoteAmountIn_pinnedWallPastTheFreeReserve_namesItsFullFill() public {
        uint128 wall = 20_000e18;
        int24 tick = _spotTick() - 2;
        _placeOrder(true, tick, wall, false);
        for (int16 i; i < 16; i++) {
            _openToken0Loan(80_000e18, 100 + 2 * i);
        }
        uint128 drain = uint128(ipair.getFreeReserve(true) - 1e9);
        (uint128 drainIn,) = ipair.quoteAmountIn(true, drain, 0);
        _swapCappedWithFloor(true, drainIn, drain, 0);
        assertEq(_deadResting0(tick), wall, "the curve-only drain leaves the wall resting");

        (uint128 minTokenAmount,) = ipair.getMinTokenAmounts();
        uint128 target = wall - minTokenAmount / 2;
        assertLt(ipair.getFreeReserve(true), minTokenAmount / 2, "the free reserve cannot pay the pinned curve leg");

        (uint128 amountIn,) = ipair.quoteAmountIn(true, target);
        (, uint256 wallOut,,) = ipair.quoteAmountOut(true, amountIn);
        assertEq(wallOut, wall, "the quote fills the wall whole");
        Tally memory t;
        _checkPoint(true, target, vm.snapshotState(), t);
    }
}
