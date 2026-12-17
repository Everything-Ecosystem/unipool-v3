// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract ReenteringTaker is IUniPoolSwapCallback {
    IUniPoolPair internal target;

    function swap(IUniPoolPair pair, uint128 amountIn) external {
        target = pair;
        pair.swapWithHint(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" }), 1
        );
    }

    function uniPoolSwapCallback(IERC20 tokenIn, uint128 amountIn, bytes calldata) external {
        target.swapWithHint(
            SwapParams({ amountIn: 1e18, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" }), 0
        );
        tokenIn.transfer(msg.sender, amountIn);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supported_) {
        supported_ = interfaceId == type(IUniPoolSwapCallback).interfaceId || interfaceId == 0x01ffc9a7;
    }
}

contract UniPoolPairSwapWithHintTest is UniPoolPairSwapWithHintFixture {
    struct Book {
        uint256 n;
        uint256 units;
        bool lent;
        bool isToken0Out;
    }

    function setUp() public override {
        super.setUp();
        _leaveGenesis();
        assertTrue(_borrowFar(), "a loan accrues interest across the scenarios");
        assertGt(_p().getTotalBorrowed0(), 0, "the pool is past genesis: debt outstanding");
    }

    function _scan(bool isToken0Out, uint256 n, string memory what) internal {
        uint256 reserveIn = _reserveIn(isToken0Out);
        uint256 interior;
        for (uint256 i; i <= 14; ++i) {
            uint128 amountIn = uint128(reserveIn * (1 << i) / (1 << 13));
            uint16 k;
            try _p().quoteSwapPlan(isToken0Out, amountIn) returns (uint16 plan) {
                k = plan;
            } catch { }
            if (k != 0 && k < n) ++interior;
            _assertHintsBookTheSwap(
                isToken0Out, amountIn, k, k, string.concat(what, " amount 2^", vm.toString(i), "/2^13")
            );
        }
        if (n > 1) assertGt(interior, 0, string.concat(what, ": some swap stops inside the walls"));
    }

    function _book(Book memory b) internal {
        _walls(b.n, b.units, b.isToken0Out, b.lent);
    }

    function test_swapWithHint_curveOnly_booksTheSwap_token0Out() public {
        _scan(true, 0, "curve only, token0 out");
    }

    function test_swapWithHint_curveOnly_booksTheSwap_token1Out() public {
        _scan(false, 0, "curve only, token1 out");
    }

    function test_swapWithHint_oneWall_booksTheSwap_bothDirections() public {
        uint256 snap = vm.snapshotState();
        _book(Book({ n: 1, units: 20_000, lent: true, isToken0Out: true }));
        _scan(true, 1, "one lent wall, token0 out");
        vm.revertToState(snap);
        _book(Book({ n: 1, units: 150_000, lent: false, isToken0Out: false }));
        _scan(false, 1, "one wall, token1 out");
    }

    function test_swapWithHint_threeWalls_booksTheSwap_bothDirections() public {
        uint256 snap = vm.snapshotState();
        _book(Book({ n: 3, units: 20_000, lent: true, isToken0Out: true }));
        _scan(true, 3, "three lent walls, token0 out");
        vm.revertToState(snap);
        _book(Book({ n: 3, units: 10_000, lent: true, isToken0Out: false }));
        _scan(false, 3, "three lent walls, token1 out");
    }

    function test_swapWithHint_eightDeadWalls_booksTheSwap_bothDirections() public {
        uint256 snap = vm.snapshotState();
        _book(Book({ n: 8, units: 300_000, lent: false, isToken0Out: true }));
        _scan(true, 8, "eight deep walls, token0 out");
        vm.revertToState(snap);
        _book(Book({ n: 8, units: 150_000, lent: false, isToken0Out: false }));
        _scan(false, 8, "eight deep walls, token1 out");
    }

    function test_swapWithHint_twentyWalls_booksTheSwap_bothDirections() public {
        uint256 snap = vm.snapshotState();
        _book(Book({ n: 20, units: 20_000, lent: true, isToken0Out: true }));
        _scan(true, 20, "twenty walls, token0 out");
        vm.revertToState(snap);
        _book(Book({ n: 20, units: 10_000, lent: true, isToken0Out: false }));
        _scan(false, 20, "twenty walls, token1 out");
    }

    function test_swapWithHint_atTheBornTickCap_booksTheSwap() public {
        factory.setFillTicks(0, 8, _pairList());
        _book(Book({ n: 20, units: 20_000, lent: true, isToken0Out: true }));
        _scan(true, 8, "twenty walls, cap 8");
    }

    function test_swapWithHint_stalePrefixThenInPath_countsEveryCrossedWall() public {
        _book(Book({ n: 8, units: 20_000, lent: true, isToken0Out: true }));
        token1.mint(arb, 400_000e18);
        vm.startPrank(arb);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 400_000e18, amountOut: 0, isToken0Out: true, to: arb, callBackData: "" }), 2);
        vm.stopPrank();
        _nextBlock(12);
        _book(Book({ n: 8, units: 20_000, lent: true, isToken0Out: true }));
        uint128[4] memory amounts = [uint128(70_000e18), 100_000e18, 130_000e18, 170_000e18];
        for (uint256 a; a < amounts.length; ++a) {
            uint16 k = _plan(true, amounts[a]);
            Run memory u = _swapRunUnderSnapshot(true, amounts[a]);
            assertGt(u.fills, 0, "the stale prefix fills");
            _assertHintsBookTheSwap(
                true, amounts[a], k, k + 6, string.concat("stale prefix 6 + 8 in-path, amount ", vm.toString(a))
            );
        }
    }

    function _swapRunUnderSnapshot(bool isToken0Out, uint128 amountIn) internal returns (Run memory r_) {
        uint256 snap = vm.snapshotState();
        r_ = _swapRun(isToken0Out, amountIn, 0, false, 0);
        vm.revertToState(snap);
    }

    function _staleCase(uint256 change, uint256 param, int256 resizePct, string memory what) internal {
        uint256 root = vm.snapshotState();
        bool isToken0Out = true;
        if (change == 7) _borrowTight(false, 30_000e18, 2);
        _book(Book({ n: 8, units: 300_000, lent: false, isToken0Out: isToken0Out }));
        uint128 amountIn = 693_889e18;
        uint16 stale = _plan(isToken0Out, amountIn);
        assertGt(stale, 0, string.concat(what, ": the plan reaches the walls"));
        if (change == 1) assertTrue(_otherSwap(uint128(param), isToken0Out), what);
        if (change == 2) assertTrue(_otherSwap(uint128(param), !isToken0Out), what);
        if (change == 3) assertTrue(_fillWall(isToken0Out, wallTicks[1], uint128(param)), what);
        if (change == 4) _place(maker2, isToken0Out, uint128(param), wallTicks[1], false);
        if (change == 5) {
            vm.prank(maker2);
            pair.cancelOrder(orderIds[1], 0, false, address(0));
        }
        if (change == 6) {
            (uint256 ann,,,,,) = _p().getCurveParams();
            factory.rampAGamma(uint64(ann * 2), _gamma(), uint64(vm.getBlockTimestamp() + 1 days), _pairList());
        }
        if (change == 7) assertTrue(_otherSwap(uint128(param), !isToken0Out), what);
        _nextBlock(change == 0 || change == 6 ? param : (change == 7 ? 600 : 1));
        amountIn = uint128(uint256(int256(uint256(amountIn)) + int256(uint256(amountIn)) * resizePct / 100));
        if (change == 7) {
            uint256 snap = vm.snapshotState();
            uint256 debt = _p().getTotalBorrowed1();
            _swapRun(isToken0Out, amountIn, 0, false, 0);
            assertLt(_p().getTotalBorrowed1(), debt, "the swap's own preamble liquidates the tight loan");
            vm.revertToState(snap);
        }
        _assertStaleHintBooksTheSwap(isToken0Out, amountIn, stale, what);
        vm.revertToState(root);
    }

    function test_staleHint_afterATradeInTheSwapsDirection_booksTheSwap() public {
        _staleCase(1, 1000e18, 0, "trade same direction 0.1 %");
        _staleCase(1, 10_000e18, 0, "trade same direction 1 %");
        _staleCase(1, 231_296e18, 0, "trade same direction crossing a wall");
        _staleCase(1, 462_592e18, 0, "trade same direction crossing several walls");
    }

    function test_staleHint_afterATradeAgainstTheSwap_booksTheSwap() public {
        _staleCase(2, 2000e18, 0, "trade opposite 0.1 %");
        _staleCase(2, 20_000e18, 0, "trade opposite 1 %");
        _staleCase(2, 120_000e18, 0, "trade opposite large");
    }

    function test_staleHint_afterAFillTickOrAnOrderMove_booksTheSwap() public {
        _staleCase(3, 50_000e18, 0, "fillTick on the second wall");
        _staleCase(4, 300_000e18, 0, "order placed on the second wall");
        _staleCase(5, 0, 0, "order cancelled on the second wall");
    }

    function test_staleHint_afterBandDecayOrARamp_booksTheSwap() public {
        _staleCase(0, 1, 0, "band decay +1 s");
        _staleCase(0, 12, 0, "band decay +12 s");
        _staleCase(0, 600, 0, "band decay +600 s");
        _staleCase(6, 60, 0, "A ramp x2 started, +60 s");
    }

    function test_staleHint_onAnotherAmount_booksTheSwap() public {
        _staleCase(0, 0, -1, "amountIn -1 %");
        _staleCase(0, 0, 1, "amountIn +1 %");
        _staleCase(0, 0, -10, "amountIn -10 %");
        _staleCase(0, 0, 10, "amountIn +10 %");
    }

    function test_staleHint_withALiquidationInTheSwapsPreamble_booksTheSwap() public {
        _staleCase(7, 480_000e18, 0, "liquidation in the swap preamble");
    }

    function test_swapWithHint_quoteSwapPlanIsTheFilledInPathWallCount() public {
        _book(Book({ n: 8, units: 20_000, lent: false, isToken0Out: true }));
        uint128[5] memory amounts = [uint128(60_000e18), 120_000e18, 181_898e18, 300_000e18, 600_000e18];
        for (uint256 a; a < amounts.length; ++a) {
            uint16 k = _p().quoteSwapPlan(true, amounts[a]);
            assertEq(_plan(true, amounts[a]), k, "the quoter's plan is the pair's on a settled pool");
            Run memory u = _swapRunUnderSnapshot(true, amounts[a]);
            assertLe(u.fills, k, "no wall past the plan fills");
            assertGe(u.fills + 1, k, "every wall the plan names fills, the boundary one possibly empty");
        }
    }

    function test_swapWithHint_quoteAmountOutIsTheHintedSwapsOutput() public {
        _book(Book({ n: 8, units: 20_000, lent: true, isToken0Out: true }));
        uint128 amountIn = 181_898e18;
        (uint128 quoted,,,) = _p().quoteAmountOut(true, amountIn);
        Run memory h = _swapRun(true, amountIn, 0, true, _p().quoteSwapPlan(true, amountIn));
        assertTrue(h.ok, "the hinted swap lands");
        assertEq(h.out, quoted, "quote == hinted execution");
        assertEq(h.returned, quoted, "the return is the quote");
        _check("after the quoted hinted swap");
    }

    function test_swapWithHint_revertsAsTheSwapDoes() public {
        _book(Book({ n: 3, units: 20_000, lent: true, isToken0Out: true }));
        uint128 amountIn = 116_415e18;
        uint16 k = _p().quoteSwapPlan(true, amountIn);
        (uint128 quoted,,,) = _p().quoteAmountOut(true, amountIn);
        uint256 snap = vm.snapshotState();
        Run memory u = _swapRun(true, amountIn, quoted + 1, false, 0);
        vm.revertToState(snap);
        Run memory h = _swapRun(true, amountIn, quoted + 1, true, k);
        vm.revertToState(snap);
        assertFalse(u.ok, "a floor one wei past the output refuses");
        assertEq(bytes4(h.ret), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "the slippage error");
        _assertSameRun(u, h, "slippage floor");
        u = _swapRun(true, 0, 0, false, 0);
        vm.revertToState(snap);
        h = _swapRun(true, 0, 0, true, k);
        vm.revertToState(snap);
        assertEq(bytes4(h.ret), IUniPoolPairCore.UniPoolPairInvalidAmount.selector, "a zero swap refuses");
        _assertSameRun(u, h, "zero input");
        factory.pause(PairConstants.PAUSE_SWAP, _pairList());
        u = _swapRun(true, amountIn, 0, false, 0);
        h = _swapRun(true, amountIn, 0, true, k);
        assertFalse(h.ok, "the swap pause bit closes the hinted door");
        _assertSameRun(u, h, "paused");
    }

    function test_swapWithHint_refusesReentryFromTheSwapCallback() public {
        _book(Book({ n: 3, units: 20_000, lent: true, isToken0Out: true }));
        ReenteringTaker t = new ReenteringTaker();
        token1.mint(address(t), 200_000e18);
        vm.expectRevert();
        t.swap(_p(), 100_000e18);
    }

    function test_quoteSwapPlan_revertsOnAZeroInput() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        _p().quoteSwapPlan(true, 0);
    }
}

contract UniPoolPairSwapWithHintAtGenesisTest is UniPoolPairSwapWithHintFixture {
    function _amountReaching(uint256 k) internal view returns (uint128 amount_) {
        uint128 lo;
        uint128 hi = uint128(_reserveIn(true));
        while (hi - lo > 1e15) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_p().quoteSwapPlan(true, mid) >= k) hi = mid;
            else lo = mid;
        }
        amount_ = hi;
    }

    function test_freshHint_afterASameBlockReversalAtGenesis_booksTheSwap() public {
        int24 st = _spotTick();
        for (uint256 i; i < 8; ++i) {
            _place(maker, true, 20_000e18, st - int24(int256(i)), true);
        }
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        assertTrue(_otherSwap(5000e18, false), "a trade the other way opens the block");
        uint128 amountIn = _amountReaching(4) + 1000e18;
        uint16 k = _plan(true, amountIn);
        assertEq(k, 4, "the swap stops inside the fourth wall");
        _assertHintsBookTheSwap(true, amountIn, k, k, "same-block reversal at genesis");
    }
}
