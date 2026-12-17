// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairQuoteAmountInVerifyFixture } from "./UniPoolPairQuoteAmountInVerifyFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairQuoteAmountInVerifyTest is UniPoolPairQuoteAmountInVerifyFixture {
    uint256 internal constant TARGET_RATIO = 2500;

    uint256 internal constant TICK_RADIUS = 12;

    uint256 internal constant NEAR_TICK_RADIUS = 2;

    uint256 internal constant MAX_WALLS_PER_SIDE = 6;

    uint256 internal constant MIN_SIZE_BPS = 10;

    uint256 internal constant MAX_SIZE_BPS = 800;

    struct Book {
        uint256 placed0;
        uint256 placed1;
        uint256 lent;
        uint256 skipped;
    }

    uint256 internal constant TARGETS = 3;

    struct ExactOut {
        uint128 target;
        uint128 rawIn;
        uint128 rawOut;
        uint128 simIn;
        uint128 simOut;
    }

    struct ExactIn {
        uint128 amountIn;
        uint128 rawOut;
        uint256 rawWallOut;
        uint128 simOut;
        uint256 simWallOut;
        uint256 simResidualNetIn;
        uint256 simResidualOut;
    }

    uint256 internal constant GRID_N = 60;

    uint256 internal constant EXACT_OUT_RATIO = 3000;

    uint8 internal constant NO_WALLS = 0;

    uint8 internal constant ONE_WALL = 1;

    uint8 internal constant LADDER = 2;

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _rand(bytes32 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    function _wallSize(uint256 reserve, uint256 r) internal pure returns (uint128) {
        uint256 bps = MIN_SIZE_BPS + (r >> 16) % (MAX_SIZE_BPS - MIN_SIZE_BPS + 1);
        return uint128(reserve * bps / 10_000 + (r >> 32) % 1_000_003);
    }

    function _buildRandomBook(bytes32 seed, uint256 radius) internal returns (Book memory b) {
        int24 st = _spotTick();
        (uint256 r0, uint256 r1) = ipair.getReserves();
        uint256 n0 = 1 + _rand(seed, 0) % MAX_WALLS_PER_SIDE;
        uint256 n1 = 1 + _rand(seed, 1) % MAX_WALLS_PER_SIDE;
        for (uint256 i; i < n0; i++) {
            uint256 r = _rand(seed, 100 + i);
            int24 tick = st - int16(int256(r % (radius + 1)));
            bool isLent = ((r >> 64) & 1) == 1;
            if (_tryPlaceOrder(true, tick, _wallSize(r0, r), isLent)) {
                b.placed0++;
                if (isLent) b.lent++;
            } else {
                b.skipped++;
            }
        }
        for (uint256 i; i < n1; i++) {
            uint256 r = _rand(seed, 200 + i);
            int24 tick = st + 1 + int16(int256(r % radius));
            bool isLent = ((r >> 64) & 1) == 1;
            if (_tryPlaceOrder(false, tick, _wallSize(r1, r), isLent)) {
                b.placed1++;
                if (isLent) b.lent++;
            } else {
                b.skipped++;
            }
        }
    }

    function _logTarget(uint256 outReserve, uint16 targetExp, uint256 jitter) internal pure returns (uint128) {
        int256 lnr = FixedPointMathLib.lnWad(int256(TARGET_RATIO * 1e18));
        uint256 f =
            uint256(FixedPointMathLib.expWad(lnr * int256(uint256(targetExp)) / int256(uint256(type(uint16).max))));
        uint256 target = outReserve * f / 1e22 + jitter % 1013;
        return uint128(target == 0 ? 1 : target);
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_quoteAmountIn_randomBooks(bytes32 seed, bool isToken0Out, uint16 targetExp) public {
        Book memory b = _buildRandomBook(seed, TICK_RADIUS);
        (uint256 r0, uint256 r1) = ipair.getReserves();
        uint128 target = _logTarget(isToken0Out ? r0 : r1, targetExp, _rand(seed, 3));
        uint256 snap = vm.snapshotState();
        Tally memory t;
        _checkExactOut(isToken0Out, target, snap, t);
        console2.log("book placed0 placed1 lent", b.placed0, b.placed1, b.lent);
        console2.log("book skipped", b.skipped);
        console2.log("point walls dust maxDust", t.walls, t.dust, t.maxDust);
        console2.log("point target curveBoundUnavailable", uint256(target), t.curveBoundUnavailable);
    }

    function _sweep(uint256 firstSeed, uint256 count, uint256 radius) internal {
        uint256 genesis = vm.snapshotState();
        Tally memory t;
        Book memory total;
        uint256 token0OutRuns;
        for (uint256 i; i < count; i++) {
            bytes32 seed = keccak256(abi.encode("quoteAmountIn random books", firstSeed + i));
            Book memory b = _buildRandomBook(seed, radius);
            total.placed0 += b.placed0;
            total.placed1 += b.placed1;
            total.lent += b.lent;
            total.skipped += b.skipped;
            bool isToken0Out = (_rand(seed, 5) & 1) == 1;
            if (isToken0Out) token0OutRuns++;
            (uint256 r0, uint256 r1) = ipair.getReserves();
            uint128 target = _logTarget(isToken0Out ? r0 : r1, uint16(_rand(seed, 4)), _rand(seed, 3));
            uint256 snap = vm.snapshotState();
            _checkExactOut(isToken0Out, target, snap, t);
            vm.revertToState(genesis);
        }
        assertEq(t.points, count, "every seed checked");
        _logTally(
            string.concat("random books, tick radius ", vm.toString(radius), ", seeds from ", vm.toString(firstSeed)), t
        );
        console2.log("  token0-out runs", token0OutRuns);
        console2.log("  walls placed token0-sell / token1-sell", total.placed0, total.placed1);
        console2.log("  walls placed lent", total.lent);
        console2.log("  walls skipped (placement refused)", total.skipped);
    }

    function test_quoteAmountIn_randomBooks_radius12_seeds0to127() public {
        _sweep(0, 128, TICK_RADIUS);
    }

    function test_quoteAmountIn_randomBooks_radius12_seeds128to255() public {
        _sweep(128, 128, TICK_RADIUS);
    }

    function test_quoteAmountIn_randomBooks_radius12_seeds256to383() public {
        _sweep(256, 128, TICK_RADIUS);
    }

    function test_quoteAmountIn_randomBooks_radius12_seeds384to511() public {
        _sweep(384, 128, TICK_RADIUS);
    }

    function test_quoteAmountIn_randomBooks_radius2_seeds0to127() public {
        _sweep(0, 128, NEAR_TICK_RADIUS);
    }

    function test_quoteAmountIn_randomBooks_radius2_seeds128to255() public {
        _sweep(128, 128, NEAR_TICK_RADIUS);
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

    function _makeLiquidationPending() internal returns (uint128 preview0, uint128 preview1) {
        _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _swapToken0Out(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        (uint256 stored0, uint256 stored1) = ipair.getReserves();
        (preview0, preview1,) = ipair.getReservesAndFees();
        assertTrue(uint256(preview0) != stored0 || uint256(preview1) != stored1, "a liquidation is pending");
        console2.log("stored reserve0 / preview reserve0", stored0, uint256(preview0));
        console2.log("stored reserve1 / preview reserve1", stored1, uint256(preview1));
    }

    function _targets(bool isToken0Out, uint128 preview0, uint128 preview1)
        internal
        pure
        returns (uint128[TARGETS] memory ts)
    {
        uint256 outReserve = isToken0Out ? preview0 : preview1;
        ts[0] = uint128(outReserve / 1000 + 17);
        ts[1] = uint128(outReserve / 50 + 171);
        ts[2] = uint128(outReserve / 10 + 1717);
    }

    function _checkNextSwapExactOut(bool isToken0Out, uint128 target, uint256 snap)
        internal
        returns (ExactOut memory e)
    {
        (MockERC20 tin,) = _tokens(isToken0Out);
        e.target = target;
        (e.rawIn, e.rawOut) = ipair.quoteAmountIn(isToken0Out, target);
        (e.simIn, e.simOut) = quoter.simulateAmountIn(address(pair), address(tin), target);
        vm.revertToState(snap);
        assertGe(e.simOut, target, "the simulated output covers the target");

        uint256 got = _swapWithFloor(isToken0Out, e.simIn, target);
        assertEq(got, e.simOut, "the next swap (its own preamble, then the fill) delivers the simulated output");
        _assertPoolNotShort();
        vm.revertToState(snap);

        (bool ok, uint256 less) = _trySwapOut(isToken0Out, e.simIn - 1);
        assertTrue(!ok || less < target, "one wei less still reaches the target through the preamble");
        vm.revertToState(snap);

        assertTrue(e.rawIn != e.simIn, "the same-state quote names the same input as the settled one");
        (bool okRaw, uint256 gotRaw) = _trySwapOut(isToken0Out, e.rawIn);
        assertTrue(!okRaw || gotRaw != e.rawOut, "the same-state quote's output is what the next swap pays");
        vm.revertToState(snap);

        try quoter.getAmountIn(address(pair), address(tin), target) returns (uint128 curveOnly) {
            assertLe(e.simIn, curveOnly, "the simulated input exceeds the preamble-exact curve-only bound");
            console2.log("  getAmountIn (curve-only, preamble-exact)", uint256(curveOnly));
        } catch {
            console2.log("  getAmountIn (curve-only, preamble-exact) reverted");
        }
    }

    function _checkSettledExactOut(bool isToken0Out, ExactOut memory e) internal {
        (MockERC20 tin,) = _tokens(isToken0Out);
        (uint128 qIn, uint128 qOut) = ipair.quoteAmountIn(isToken0Out, e.target);
        assertEq(qIn, e.simIn, "after stabilize the same-state quote names the simulated input");
        assertEq(qOut, e.simOut, "after stabilize the same-state quote names the simulated output");
        (uint128 sIn, uint128 sOut) = quoter.simulateAmountIn(address(pair), address(tin), e.target);
        assertEq(sIn, e.simIn, "simulate is idempotent on the settled state (input)");
        assertEq(sOut, e.simOut, "simulate is idempotent on the settled state (output)");
    }

    function _logExactOut(ExactOut memory e) internal pure {
        console2.log("target", uint256(e.target));
        console2.log("  quoteAmountIn    in / out", uint256(e.rawIn), uint256(e.rawOut));
        console2.log("  simulateAmountIn in / out", uint256(e.simIn), uint256(e.simOut));
        console2.log("  |sim - raw| input (wei)", e.simIn > e.rawIn ? e.simIn - e.rawIn : e.rawIn - e.simIn);
        console2.log("  sim > raw", e.simIn > e.rawIn);
    }

    function _runExactOut(bool isToken0Out) internal {
        (uint128 preview0, uint128 preview1) = _makeLiquidationPending();
        uint128[TARGETS] memory ts = _targets(isToken0Out, preview0, preview1);
        uint256 snap = vm.snapshotState();
        ExactOut[TARGETS] memory es;
        for (uint256 i; i < TARGETS; i++) {
            es[i] = _checkNextSwapExactOut(isToken0Out, ts[i], snap);
            _logExactOut(es[i]);
        }

        pair.stabilize();
        (uint256 stored0, uint256 stored1) = ipair.getReserves();
        assertEq(stored0, uint256(preview0), "stabilize commits the previewed reserve0");
        assertEq(stored1, uint256(preview1), "stabilize commits the previewed reserve1");
        for (uint256 i; i < TARGETS; i++) {
            _checkSettledExactOut(isToken0Out, es[i]);
        }
    }

    function test_simulateAmountIn_pricesTheNextSwap_token0Out() public {
        _runExactOut(true);
    }

    function test_simulateAmountIn_pricesTheNextSwap_token1Out() public {
        _runExactOut(false);
    }

    function _checkNextSwapExactIn(bool isToken0Out, uint128 amountIn, uint256 snap)
        internal
        returns (ExactIn memory e)
    {
        (MockERC20 tin,) = _tokens(isToken0Out);
        e.amountIn = amountIn;
        (e.rawOut, e.rawWallOut,,) = ipair.quoteAmountOut(isToken0Out, amountIn);
        (e.simOut, e.simWallOut, e.simResidualNetIn, e.simResidualOut) =
            quoter.simulateAmountOut(address(pair), address(tin), amountIn);
        vm.revertToState(snap);

        uint256 got = _swapWithFloor(isToken0Out, amountIn, e.simOut);
        assertEq(got, e.simOut, "the next swap delivers the simulated exact-in output");
        _assertPoolNotShort();
        vm.revertToState(snap);

        assertTrue(e.rawOut != e.simOut, "the same-state exact-in quote equals the settled one");
        console2.log("amountIn", uint256(amountIn));
        console2.log("  quoteAmountOut    out / wallOut", uint256(e.rawOut), e.rawWallOut);
        console2.log("  simulateAmountOut out / wallOut", uint256(e.simOut), e.simWallOut);
        console2.log("  |sim - raw| output (wei)", e.simOut > e.rawOut ? e.simOut - e.rawOut : e.rawOut - e.simOut);
    }

    function _checkSettledExactIn(bool isToken0Out, ExactIn memory e) internal {
        (MockERC20 tin,) = _tokens(isToken0Out);
        (uint128 qOut, uint256 qWall, uint256 qNetIn, uint256 qResOut) = ipair.quoteAmountOut(isToken0Out, e.amountIn);
        assertEq(qOut, e.simOut, "after stabilize quoteAmountOut names the simulated output");
        assertEq(qWall, e.simWallOut, "after stabilize quoteAmountOut names the simulated wall leg");
        assertEq(qNetIn, e.simResidualNetIn, "after stabilize quoteAmountOut names the simulated residual net in");
        assertEq(qResOut, e.simResidualOut, "after stabilize quoteAmountOut names the simulated residual out");
        (uint128 sOut,,,) = quoter.simulateAmountOut(address(pair), address(tin), e.amountIn);
        assertEq(sOut, e.simOut, "simulateAmountOut is idempotent on the settled state");
    }

    function _runExactIn(bool isToken0Out) internal {
        (uint128 preview0, uint128 preview1) = _makeLiquidationPending();
        uint128 amountIn = uint128(uint256(isToken0Out ? preview1 : preview0) / 100 + 4242);
        uint256 snap = vm.snapshotState();
        ExactIn memory e = _checkNextSwapExactIn(isToken0Out, amountIn, snap);
        pair.stabilize();
        _checkSettledExactIn(isToken0Out, e);
    }

    function test_simulateAmountOut_pricesTheNextSwap_token0Out() public {
        _runExactIn(true);
    }

    function test_simulateAmountOut_pricesTheNextSwap_token1Out() public {
        _runExactIn(false);
    }

    function _buildBook(uint8 book) internal {
        int24 st = _spotTick();
        assertEq(st, 69, "2:1 genesis spot tick");
        (uint256 r0, uint256 r1) = ipair.getReserves();
        assertEq(r0, 2_000_000e18, "genesis reserve0");
        assertEq(r1, 1_000_000e18, "genesis reserve1");
        if (book == NO_WALLS) return;
        if (book == ONE_WALL) {
            _placeOrder(true, 67, uint128(r0 * 4 / 100), false);
            _placeOrder(false, 72, uint128(r1 * 4 / 100), false);
            return;
        }
        _placeOrder(true, 68, uint128(r0 * 5 / 1000), false);
        _placeOrder(true, 65, uint128(r0 * 25 / 1000), true);
        _placeOrder(true, 61, uint128(r0 * 75 / 1000), false);
        _placeOrder(false, 71, uint128(r1 * 5 / 1000), false);
        _placeOrder(false, 74, uint128(r1 * 25 / 1000), false);
        _placeOrder(false, 78, uint128(r1 * 75 / 1000), false);
    }

    function _grid(uint256 reserve, uint256 ratio) internal pure returns (uint128[] memory g) {
        g = new uint128[](GRID_N);
        int256 lnr = FixedPointMathLib.lnWad(int256(ratio * 1e18));
        for (uint256 i; i < GRID_N; i++) {
            uint256 f = uint256(FixedPointMathLib.expWad(lnr * int256(i) / int256(GRID_N - 1)));
            g[i] = uint128(reserve * f / 1e22);
            if (i > 0) require(g[i] > g[i - 1], "grid not ascending");
        }
    }

    function _runBook(uint8 book, bool isToken0Out, string memory label) internal {
        _buildBook(book);
        (uint256 r0, uint256 r1) = ipair.getReserves();
        uint128[] memory grid = _grid(isToken0Out ? r0 : r1, EXACT_OUT_RATIO);
        assertEq(grid[0], (isToken0Out ? r0 : r1) / 10_000, "first target is 0.01 % of the output reserve");
        uint256 snap = vm.snapshotState();
        Tally memory t;
        for (uint256 i; i < grid.length; i++) {
            _checkExactOut(isToken0Out, grid[i], snap, t);
        }
        assertEq(t.points, GRID_N, "every grid target checked");
        _logTally(label, t);
    }

    function test_quoteAmountIn_dataset_noWalls_token0Out() public {
        _runBook(NO_WALLS, true, "no-walls 1to0");
    }

    function test_quoteAmountIn_dataset_noWalls_token1Out() public {
        _runBook(NO_WALLS, false, "no-walls 0to1");
    }

    function test_quoteAmountIn_dataset_oneWall_token0Out() public {
        _runBook(ONE_WALL, true, "one-wall 1to0");
    }

    function test_quoteAmountIn_dataset_oneWall_token1Out() public {
        _runBook(ONE_WALL, false, "one-wall 0to1");
    }

    function test_quoteAmountIn_dataset_ladder_token0Out() public {
        _runBook(LADDER, true, "ladder 1to0");
    }

    function test_quoteAmountIn_dataset_ladder_token1Out() public {
        _runBook(LADDER, false, "ladder 0to1");
    }
}
