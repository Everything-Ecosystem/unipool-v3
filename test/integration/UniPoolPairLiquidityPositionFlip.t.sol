// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket, FlipCell, OrderFilledData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidityPositionFlipTest is UniPoolPairLiquidityPositionFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant WALL = 100_000e18 + 31_337;

    struct Flipped {
        bool fromToken0;
        uint128 value;
        uint128 idle;
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _flips() internal returns (Flipped[] memory flips_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) n++;
        }
        flips_ = new Flipped[](n);
        uint256 j;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.OrderFlipped.selector) continue;
            (uint128 value, uint128 idle,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
            flips_[j++] = Flipped({ fromToken0: logs[i].topics[2] != bytes32(0), value: value, idle: idle });
        }
    }

    function _swapOut(bool isToken0Out, uint128 amountIn) internal returns (uint256 out) {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        uint256 before = (isToken0Out ? token0 : token1).balanceOf(taker);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out = (isToken0Out ? token0 : token1).balanceOf(taker) - before;
        _ok("swap");
    }

    function _cellSnapshots(int24 tick) internal returns (uint256 flips_, uint256 snapshots_, FlipCell memory last_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) flips_++;
            if (logs[i].topics[0] != IUniPoolPairCore.FlipCellUpdated.selector) continue;
            assertEq(int24(int256(uint256(logs[i].topics[1]))), tick, "the snapshot names the flipped tick");
            (last_.totalShares, last_.idle0, last_.idle1, last_.generation) =
                abi.decode(logs[i].data, (uint128, uint128, uint128, uint64));
            snapshots_++;
        }
    }

    function test_flip_wholeWallReRestsItsProceedsToTheWei() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        vm.recordLogs();
        _swapOut(true, 150_000e18);
        Flipped[] memory flips = _flips();
        assertEq(flips.length, 1, "one flip");
        assertTrue(flips[0].fromToken0, "the token0 pot filled");
        assertEq(flips[0].idle, 0, "a healthy destination opens a pot");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0, 0, "the token0 pot was taken whole");
        assertEq(x1, flips[0].value, "the token1 pot holds the whole flipped value");
        assertEq(pair.ledger1().orderBalance, flips[0].value, "custody follows the flip");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "nothing reserved for a pot-only wall");
        assertEq(_cell(tick).totalShares, WALL, "a fill never mints");
    }

    function test_flip_neverMovesTokens() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint256 bal0Before = token0.balanceOf(address(pair));
        uint256 bal1Before = token1.balanceOf(address(pair));
        uint256 out = _swapOut(true, 150_000e18);
        assertEq(bal0Before - token0.balanceOf(address(pair)), out, "token0 delta == taker output only");
        assertEq(token1.balanceOf(address(pair)) - bal1Before, 150_000e18, "token1 delta == swap input only");
    }

    function test_flip_reoscillationConvertsThePotAtConstantSupply() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _swapOut(true, 150_000e18);
        uint256 supply = _cell(tick).totalShares;
        vm.recordLogs();
        _swapOut(false, 400_000e18);
        Flipped[] memory flips = _flips();
        assertEq(flips.length, 1, "the opposite sweep flips the pot back");
        assertFalse(flips[0].fromToken0, "source grid is token1 on the way back");
        assertEq(_cell(tick).totalShares, supply, "the supply never moves on a fill");
        (uint256 x0,) = _legs(tick);
        assertGt(x0, 0, "the pot re-rests on the token0 grid");
    }

    function test_fillTick_drivesTheSameFlipAsASwap() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        vm.recordLogs();
        _fill(true, tick, 30_000e18);
        Flipped[] memory flips = _flips();
        assertEq(flips.length, 1, "fillTick drives the flip");
        assertEq(_dead(true, tick).outputOwed, 0, "no claim for a pot-only wall");
        (, uint256 x1) = _legs(tick);
        assertEq(x1, flips[0].value, "the flipped value rests on the opposite grid");
    }

    function test_quoteAmountOut_parityWithAPotOnThePath() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _deposit(bob, tick - 1, WALL, 0);
        (uint128 quoted,,,) = _views().quoteAmountOut(true, 150_000e18);
        uint256 out = _swapOut(true, 150_000e18);
        assertEq(out, quoted, "quoteAmountOut is exact across the flip path");
        (, uint256 x1) = _legs(tick);
        assertGt(x1, 0, "the flip really happened");
    }

    function test_quoteFillTick_parityOnAPotWall() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        token0.mint(bob, 20_000e18);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, 20_000e18, false, address(0));
        vm.stopPrank();
        (uint128 qOut, uint128 qUsed) = _views().quoteFillTick(true, tick, 9000e18 + 77);
        uint256 balBefore = token1.balanceOf(taker);
        uint128 out = _fill(true, tick, 9000e18 + 77);
        assertEq(out, qOut, "quoteFillTick out == fillTick out");
        assertEq(balBefore + 9000e18 + 77 - token1.balanceOf(taker), qUsed, "quoteFillTick used == pulled");
    }

    function test_close_lastExitNeverBricksAfterInterleavedDepositsAndFills() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, 80_000e18 + 1, 0);
        _deposit(bob, tick, 40_000e18 + 3, 0);
        _deposit(carol, tick, 40_000e18 + 5, 0);
        _fill(true, tick, 30_000e18 + 7);
        _deposit(maker, tick, 20_000e18 + 11, 20_000e18 + 13);
        _swapOut(false, 250_000e18);
        _swapOut(true, 100_000e18);
        _close(bob, tick, 0.3e18);
        _close(alice, tick, 1e18);
        _close(maker, tick, 1e18);
        _close(bob, tick, 1e18);
        _close(carol, tick, 1e18);
        assertEq(_cell(tick).totalShares, 0, "every share redeemed");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0 + x1, 0, "the last redeemer emptied the cell");
    }

    function test_liquidation_neverTouchesALiquidityCell() public {
        int24 tick = _spotTick() + 3;
        _deposit(alice, tick, 0, 40_000e18);
        _openToken1Loan(borrower, 5000e18, 6, false);
        _crashToken0In(2_800_000e18);
        _ok("crash");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        FlipCell memory cellBefore = _cell(tick);
        ExecBucket memory b0Before = _dead(true, tick);
        ExecBucket memory b1Before = _dead(false, tick);
        vm.recordLogs();
        pair.liquidate(100);
        assertEq(_flips().length, 0, "a liquidation flips nothing");
        FlipCell memory cellAfter = _cell(tick);
        assertEq(cellAfter.totalShares, cellBefore.totalShares, "shares untouched");
        assertEq(cellAfter.idle0, cellBefore.idle0, "idle0 untouched");
        assertEq(cellAfter.idle1, cellBefore.idle1, "idle1 untouched");
        assertEq(_dead(true, tick).potNorm, b0Before.potNorm, "pot0 untouched");
        assertEq(_dead(false, tick).potNorm, b1Before.potNorm, "pot1 untouched");
        assertEq(_dead(false, tick).remainingFactor, b1Before.remainingFactor, "factor untouched");
        _ok("liquidate");
        _close(alice, tick, 1e18);
    }

    function test_flipFreePool_emitsNoFlip() public {
        int24 tick = _spotTick();
        token0.mint(bob, WALL);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, WALL, false, address(0));
        vm.stopPrank();
        vm.recordLogs();
        _swapOut(true, 150_000e18);
        assertEq(_flips().length, 0, "a plain wall never flips");
        assertEq(_dead(true, tick).potNorm, 0, "no pot");
    }

    function test_placeLiquidityPaused_cellsKeepFlipping_andStayClosable() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_PLACE_LIQUIDITY, true);
        vm.recordLogs();
        _swapOut(true, 150_000e18);
        assertEq(_flips().length, 1, "a deposit-paused pair keeps flipping its cells");
        (uint256 paid0, uint256 paid1) = _close(alice, tick, 1e18);
        assertGt(paid0 + paid1, 0, "and every position closes");
    }

    function test_flip_proceedsUnderTheMinimumParkInIdle_andTheLastRedeemerTakesThem() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        (, uint128 min1) = _views().getMinTokenAmounts();
        uint128 dust = uint128(uint256(min1) / 3);
        vm.recordLogs();
        _fill(true, tick, dust);
        Flipped[] memory flips = _flips();
        assertEq(flips.length, 1, "the dust fill flips");
        assertEq(flips[0].idle, flips[0].value, "a fresh pot under the minimum parks in idle");
        assertEq(_cell(tick).idle1, flips[0].value, "idle holds it");
        assertEq(_dead(false, tick).potNorm, 0, "no sub-minimum pot opens");
        (uint256 paid0, uint256 paid1) = _close(alice, tick, 1e18);
        assertEq(paid1, flips[0].value, "the last redeemer takes the idle leg");
        assertGt(paid0, 0, "and the token0 pot");
    }

    function test_flip_snapshotsTheCellOnlyWhenItParksInIdle() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        (, uint128 min1) = _views().getMinTokenAmounts();
        vm.recordLogs();
        _fill(true, tick, uint128(uint256(min1) / 3));
        (uint256 flips, uint256 snapshots, FlipCell memory snap) = _cellSnapshots(tick);
        FlipCell memory cell = _cell(tick);
        assertEq(flips, 1, "the dust fill flips into idle");
        assertGt(cell.idle1, 0, "idle holds it");
        assertEq(snapshots, 1, "an idle booking snapshots the cell");
        assertEq(snap.totalShares, cell.totalShares, "the snapshot's supply");
        assertEq(snap.idle0, cell.idle0, "the snapshot's token0 idle");
        assertEq(snap.idle1, cell.idle1, "the snapshot's token1 idle");
        assertEq(snap.generation, cell.generation, "the snapshot's generation");
        vm.recordLogs();
        _swapOut(true, 150_000e18);
        (flips, snapshots,) = _cellSnapshots(tick);
        assertEq(flips, 1, "the swap flips into a pot");
        assertGt(_dead(false, tick).potNorm, 0, "the pot opened");
        assertEq(snapshots, 0, "a pot booking emits no cell snapshot");
        FlipCell memory after_ = _cell(tick);
        assertEq(after_.totalShares, cell.totalShares, "a pot booking keeps the supply");
        assertEq(after_.idle0, cell.idle0, "and the token0 idle");
        assertEq(after_.idle1, cell.idle1, "and the token1 idle");
        assertEq(after_.generation, cell.generation, "and the generation");
    }

    function test_close_residualUnderTheMinimumFlushesToIdle() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (uint128 min0,) = _views().getMinTokenAmounts();
        uint128 amount = uint128(uint256(min0) * 4 + 7);
        _deposit(alice, tick, amount, 0);
        (uint256 first,) = _close(alice, tick, 0.8e18);
        assertGt(_liveShares(alice, tick), 0, "alice still holds");
        assertEq(_dead(true, tick).potNorm, 0, "the sub-minimum residual left the pot");
        assertEq(_dead(true, tick).orderFixedNorm, 0, "and its bucket");
        assertEq(_cell(tick).idle0 + first, amount, "it parked in idle, whole");
        (uint256 rest,) = _close(alice, tick, 1e18);
        assertEq(first + rest, amount, "the flushed idle is redeemed whole");
    }

    function test_flip_proceedsUnderTheMinimumParkInIdle_atADecayedPlainBucketsFactor() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (, uint128 min1) = _views().getMinTokenAmounts();
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _swapOut(true, 150_000e18);
        _deposit(alice, tick, 0, 500e18);
        _fill(false, tick, uint128(uint256(500e18).fullMulDivUp(b, WAD) * 2));
        assertGt(_dead(true, tick).potNorm, 0, "the drained token1 pot re-rests as a token0 pot");
        token1.mint(carol, 500e18);
        vm.startPrank(carol);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick, 500e18, false, address(0));
        vm.stopPrank();
        _fill(false, tick, uint128(uint256(_dead(false, tick).orderFixedNorm * 9 / 10).fullMulDivUp(b, WAD)));
        ExecBucket memory dest = _dead(false, tick);
        assertEq(dest.count, 1, "the plain member still rests");
        assertEq(dest.potNorm, 0, "beside no pot");
        uint128 dust = uint128(uint256(min1) / 3);
        assertGe(uint256(dust).fullMulDiv(RAY, dest.remainingFactor), min1, "its norm at the factor clears the minimum");
        vm.recordLogs();
        _fill(true, tick, dust);
        Flipped[] memory flips = _flips();
        assertEq(flips.length, 1, "the dust fill flips");
        assertEq(flips[0].idle, flips[0].value, "proceeds under the minimum park in idle");
        assertEq(_cell(tick).idle1, flips[0].value, "idle holds them");
        assertEq(_dead(false, tick).potNorm, 0, "no sub-minimum pot opens");
        assertEq(_dead(false, tick).orderFixedNorm, dest.orderFixedNorm, "the plain bucket is untouched");
        (, uint256 paid1) = _close(alice, tick, 1e18);
        assertEq(paid1, flips[0].value, "the last redeemer takes the idle leg");
    }

    function test_close_residualUnderTheMinimumFlushesToIdle_atADecayedFactor() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (, uint128 min1) = _views().getMinTokenAmounts();
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _swapOut(true, 150_000e18);
        _deposit(alice, tick, 0, uint128(uint256(min1) * 2));
        token1.mint(carol, 500e18);
        vm.startPrank(carol);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick, 500e18, false, address(0));
        vm.stopPrank();
        _fill(false, tick, uint128(uint256(_dead(false, tick).orderFixedNorm * 9 / 10).fullMulDivUp(b, WAD)));
        ExecBucket memory decayed = _dead(false, tick);
        uint256 residual = decayed.potNorm - decayed.potNorm / 2;
        assertGe(residual, min1, "half the pot's norm clears the minimum");
        assertLt(residual.fullMulDiv(decayed.remainingFactor, RAY), min1, "while it rests under it");
        assertEq(_cell(tick).idle1, 0, "the cell has no idle token1");
        _close(alice, tick, 0.5e18);
        ExecBucket memory after_ = _dead(false, tick);
        assertEq(after_.potNorm, 0, "the sub-minimum residual left the pot");
        assertEq(after_.orderFixedNorm, decayed.orderFixedNorm - decayed.potNorm, "only the plain member's norm rests");
        assertEq(after_.count, 1, "and the plain member");
        uint256 flushed = _cell(tick).idle1;
        assertEq(flushed, residual.fullMulDiv(decayed.remainingFactor, RAY), "it parked in idle at its resting");
        (, uint256 rest1) = _close(alice, tick, 1e18);
        assertEq(rest1, flushed, "the flushed idle is redeemed whole");
    }

    function test_flip_intoALivePlainBucketBooksThePotAtItsFactor() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _swapOut(true, 120_000e18);
        token1.mint(carol, 10_000e18);
        vm.startPrank(carol);
        token1.approve(address(pair), type(uint256).max);
        uint256 orderId = _views().getNextOrderId();
        pair.placeOrderTracked(false, tick, 10_000e18, false, address(0));
        vm.stopPrank();
        _fill(false, tick, 2000e18);
        ExecBucket memory dest = _dead(false, tick);
        assertGt(dest.count, 0, "the plain member still rests");
        vm.recordLogs();
        _fill(true, tick, 5000e18);
        Flipped[] memory flips = _flips();
        assertEq(flips.length, 1, "the token0 pot flips");
        ExecBucket memory after_ = _dead(false, tick);
        assertEq(after_.remainingFactor, dest.remainingFactor, "the live factor is kept, never reopened at RAY");
        assertGt(after_.potNorm, dest.potNorm, "the pot grew in the plain member's bucket");
        vm.prank(carol);
        pair.cancelOrder(orderId, 0, false, address(0));
        _ok("plain exit");
        _close(alice, tick, 1e18);
    }

    function test_flip_drainInPlaceMidOscillation_noValueLost() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _swapOut(true, 400_000e18);
        assertEq(_views().getExecTickVersionDead(tick, true), 0, "the token0 bucket drained in place");
        assertEq(_dead(true, tick).remainingFactor, 0, "the token0 bucket mass-closed");
        (, uint256 x1) = _legs(tick);
        _swapOut(false, 800_000e18);
        assertEq(_views().getExecTickVersionDead(tick, false), 0, "the token1 pot bucket drained in place");
        assertEq(_dead(false, tick).remainingFactor, 0, "the token1 pot bucket mass-closed");
        (uint256 y0, uint256 y1) = _legs(tick);
        assertEq(y1, 0, "the closed slot's pot reads zero");
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        assertLe(y0, x1.fullMulDiv(b, 1e18) + 1, "the round trip never mints value");
        assertGe(y0 + 2, x1.fullMulDiv(b, 1e18), "the round trip loses only the conversion floors");
        _close(alice, tick, 1e18);
    }

    function test_placeOrder_intoAPotOnlyBucketJoinsAtItsLiveFactor() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 20_000e18 + 1234);
        ExecBucket memory potOnly = _dead(true, tick);
        assertEq(potOnly.count, 0, "the bucket holds the pot alone");
        assertLt(potOnly.remainingFactor, 1e27, "the fill moved the factor off RAY");
        (uint256 alice0,) = _views().previewLiquidityClose(alice, tick, 1e18);
        token0.mint(bob, 10_000e18 + 77);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        uint256 orderId = _views().getNextOrderId();
        pair.placeOrderTracked(true, tick, 10_000e18 + 77, false, address(0));
        vm.stopPrank();
        _ok("plain join");
        assertEq(_dead(true, tick).remainingFactor, potOnly.remainingFactor, "the plain order joins at the live factor");
        (uint256 alice0After,) = _views().previewLiquidityClose(alice, tick, 1e18);
        assertEq(alice0After, alice0, "the pot's resting is untouched by the join");
        vm.prank(bob);
        pair.cancelOrder(orderId, 0, false, address(0));
        _ok("plain exit");
        _close(alice, tick, 1e18);
    }

    function test_membership_potAloneKeepsTheTickSweepable() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _swapOut(true, 400_000e18);
        token1.mint(bob, 10_000e18);
        vm.startPrank(bob);
        token1.approve(address(pair), type(uint256).max);
        uint256 orderId = _views().getNextOrderId();
        pair.placeOrderTracked(false, tick, 10_000e18, false, address(0));
        pair.cancelOrder(orderId, 0, false, address(0));
        vm.stopPrank();
        ExecBucket memory post = _dead(false, tick);
        assertEq(post.count, 0, "the last member left");
        assertGt(post.potNorm, 0, "the pot keeps the bucket populated");
        vm.recordLogs();
        _swapOut(false, 800_000e18);
        assertEq(_flips().length, 1, "the pot alone kept the tick sweepable");
        _close(alice, tick, 1e18);
    }

    function test_close_twoLeg_blockedSideIsAllOrNothing() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 20_000e18);
        deal(address(token1), address(pair), 1);
        FlipCell memory before = _cell(tick);
        uint256 order0 = pair.ledger0().orderBalance;
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.closeLiquidity(tick, 1e18, address(0));
        assertEq(_cell(tick).totalShares, before.totalShares, "no share burned");
        assertEq(pair.ledger0().orderBalance, order0, "no custody debited on the side that could pay");
    }

    function test_close_repeatedFractionsNeverRevert() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        (uint256 c0,) = _close(alice, tick, 0.01e18);
        assertEq(c0, uint256(WALL) / 100, "a hundredth of an unfilled pot");
        _swapOut(true, 120_000e18);
        (, uint256 first) = _close(alice, tick, 0.5e18);
        (, uint256 second) = _close(alice, tick, 0.5e18);
        assertGt(second, 0, "a second close pays half of what was kept");
        assertLt(second, first, "which is less than the first");
        _swapOut(true, 10_000e18);
        _close(alice, tick, 0.5e18);
        _swapOut(true, 400_000e18);
        (, uint256 last) = _close(alice, tick, 1e18);
        assertGt(last, 0, "the last close pays the rest");
        assertEq(_cell(tick).totalShares, 0, "nothing left");
    }

    function test_placeOrder_afterAFill_landsAtBPlusDust_aManualPlacementSucceeds() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _swapOut(true, 120_000e18);
        assertLt(
            pair.spotWad(),
            TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID),
            "a taker-limited fill lands just past B"
        );
        token1.mint(bob, 10_000e18);
        vm.startPrank(bob);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick, 10_000e18, false, address(0));
        vm.stopPrank();
        _ok("manual");
    }

    function test_feesAccrueToTheHoldersAtConstantSupply() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint256 supply = _cell(tick).totalShares;
        _fill(true, tick, 20_000e18);
        assertEq(_cell(tick).totalShares, supply, "fees never mint");
        (uint256 x0, uint256 x1) = _legs(tick);
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        assertGt(x0 + x1.fullMulDiv(b, 1e18), WALL, "the maker fee grew the cell's value at B");
        (uint256 paid0, uint256 paid1) = _close(alice, tick, 1e18);
        assertGt(paid0 + paid1.fullMulDiv(b, 1e18), WALL, "the sole holder takes the fee");
    }

    function test_close_neverDrawsTheClaimPots() public {
        int24 tick = _spotTick();
        token0.mint(bob, 20_000e18);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, 20_000e18, false, address(0));
        vm.stopPrank();
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 20_000e18);
        uint256 claims1 = pair.ledger1().fillClaimsOwed;
        uint256 owed = _dead(true, tick).outputOwed;
        _close(alice, tick, 1e18);
        assertEq(pair.ledger1().fillClaimsOwed, claims1, "the close drew no claim");
        assertEq(_dead(true, tick).outputOwed, owed, "the plain pot is untouched");
    }

    function test_fill_splitIsProportionalToTheNorms() public {
        _setFeesZero();
        int24 tick = _spotTick();
        token0.mint(bob, WALL);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, WALL, false, address(0));
        vm.stopPrank();
        _deposit(alice, tick, WALL, 0);
        vm.recordLogs();
        _swapOut(true, 150_000e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 makerOutput;
        uint256 flipped;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
                makerOutput = d.makerOutput + d.makerFee;
            } else if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                (flipped,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
            }
        }
        uint256 kept = pair.ledger1().fillClaimsOwed;
        assertApproxEqAbs(flipped, kept, 1, "equal norms split the fill in two equal tranches");
        assertLe(flipped + kept, makerOutput, "the tranches never exceed the fill");
        assertGe(flipped + kept + 1, makerOutput, "one floor at most stays unreserved");
    }
}
