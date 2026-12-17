// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    Action,
    Delegation,
    ExecBucket,
    FlipCell,
    LiquidityPosition,
    OrderFilledData,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;

contract UniPoolPairLiquidityPositionTest is UniPoolPairLiquidityPositionFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant BID = 10_000e18 + 123_456_789_123;

    uint128 internal constant ASK = 4000e18 + 987_654_321_987;

    uint256 internal constant SIGNER_PK = 0x5161;

    uint128 internal constant SMALL_BID = 1e17;

    uint256 internal constant WHOLE = 1e18;

    function _twoSided(int24 tick) internal {
        _deposit(alice, tick, BID, 0);
        _fill(true, tick, 3000e18 + 7_777_777);
        (uint256 x0, uint256 x1) = _legs(tick);
        assertGt(x0, 0, "token0 leg resting");
        assertGt(x1, 0, "token1 leg booked by the flip");
    }

    function test_placeLiquidity_genesisRestsTheWholeDepositAsThePot() public {
        int24 tick = _spotTick() - 2;
        _track(tick);
        uint256 balanceBefore = pair.ledger0().orderBalance;
        token0.mint(alice, BID);
        vm.startPrank(alice);
        token0.approve(address(pair), type(uint256).max);
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.LiquidityDeposited(alice, tick, BID, 0, BID, BID, 0, BID, 0, 0);
        (uint128 shares, uint128 used0, uint128 used1) = pair.placeLiquidity(tick, BID, 0, 0, address(0));
        vm.stopPrank();
        _ok("genesis");
        assertEq(used0, BID, "the whole deposit is pulled");
        assertEq(used1, 0, "no token1 pulled");
        assertEq(shares, BID, "an 18-decimal genesis mints one share per raw unit credited");
        assertEq(_cell(tick).totalShares, shares, "supply is the genesis mint");
        LiquidityPosition memory p = _position(alice, tick);
        assertEq(p.shares, shares, "the position holds the mint");
        ExecBucket memory dead = _dead(true, tick);
        assertEq(dead.potNorm, dead.orderFixedNorm, "the pot is the whole dead norm");
        assertEq(dead.count, 0, "the pot is not a member");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0, BID, "a fresh open credits the whole deposit");
        assertEq(x1, 0, "nothing on token1");
        assertEq(pair.ledger0().orderBalance - balanceBefore, BID, "custody follows the deposit");
    }

    function test_placeLiquidity_token1GenesisRestsAboveTheSpot() public {
        int24 tick = _spotTick() + 2;
        (uint128 shares, uint128 used0, uint128 used1) = _deposit(alice, tick, 0, ASK);
        assertEq(used0, 0, "no token0 pulled");
        assertEq(used1, ASK, "the whole deposit is pulled");
        assertEq(shares, ASK, "an 18-decimal genesis mints one share per raw unit credited");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0, 0, "nothing on token0");
        assertEq(x1, ASK, "the token1 pot holds the deposit");
    }

    function test_placeLiquidity_anEmptyCellTakesExactlyOneToken() public {
        int24 tick = _spotTick() - 2;
        token0.mint(alice, BID);
        token1.mint(alice, BID);
        vm.startPrank(alice);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeLiquidity(tick, BID, BID, 0, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeLiquidity(tick, 0, 0, 0, address(0));
        vm.stopPrank();
    }

    function test_placeLiquidity_singleTokenGates() public {
        int24 st = _spotTick();
        token0.mint(alice, BID);
        token1.mint(alice, BID);
        vm.startPrank(alice);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeLiquidity(st + 2, BID, 0, 0, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeLiquidity(st - 2, 0, BID, 0, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeLiquidity(st - 2, 1, 0, 0, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeLiquidity(OnePercentGrid.MAX_TICK, 0, BID, 0, address(0));
        (uint256 minted,,) = _views().previewLiquidityDeposit(st - 2, BID, 0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        pair.placeLiquidity(st - 2, BID, 0, uint128(minted + 1), address(0));
        vm.stopPrank();
    }

    function test_placeLiquidity_refusedWhenPaused_closeStaysOpen() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        token0.mint(bob, BID);
        vm.prank(bob);
        token0.approve(address(pair), type(uint256).max);
        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_PLACE_LIQUIDITY, true);
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_PLACE_LIQUIDITY)
        );
        pair.placeLiquidity(tick, BID, 0, 0, address(0));
        (uint256 paid0,) = _close(alice, tick, 1e18);
        assertEq(paid0, BID, "a deposit-paused pair still pays the whole position back");
        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_CLOSE_LIQUIDITY, true);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_CLOSE_LIQUIDITY)
        );
        pair.closeLiquidity(tick, 1e18, address(0));
    }

    function test_placeLiquidity_oneSidedJoinMintsItsCreditShareAndNeverDilutes() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        (uint256 aliceBefore,) = _views().previewLiquidityClose(alice, tick, 1e18);
        (uint256 x0Before,) = _legs(tick);
        uint256 supplyBefore = _cell(tick).totalShares;
        (uint128 shares, uint128 used0,) = _deposit(bob, tick, ASK, 0);
        (uint256 x0After,) = _legs(tick);
        uint256 credit = x0After - x0Before;
        assertLe(credit, used0, "the leg never grows past the pull");
        assertLe(uint256(shares) * x0Before, credit * supplyBefore, "the joiner's share never exceeds its credit");
        (uint256 aliceAfter,) = _views().previewLiquidityClose(alice, tick, 1e18);
        assertGe(aliceAfter, aliceBefore, "the incumbent's redemption never shrinks");
    }

    function test_placeLiquidity_secondDepositEmitsThePositionTotal() public {
        int24 tick = _spotTick() - 2;
        (uint128 first,,) = _deposit(alice, tick, BID, 0);
        (uint256 shares,,) = _views().previewLiquidityDeposit(tick, ASK, 0);
        uint64 generation = _cell(tick).generation;
        token0.mint(alice, ASK);
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.LiquidityDeposited(
            alice, tick, ASK, 0, uint128(shares), first + uint128(shares), generation, first + uint128(shares), 0, 0
        );
        vm.prank(alice);
        pair.placeLiquidity(tick, ASK, 0, 0, address(0));
        _ok("second deposit");
        assertEq(_position(alice, tick).shares, first + shares, "the position adds the second mint");
    }

    function _cellEvent(bytes32 selector, int24 tick)
        internal
        returns (uint256 found_, uint256 snapshots_, FlipCell memory cell_)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.FlipCellUpdated.selector) snapshots_++;
            if (logs[i].topics[0] != selector) continue;
            assertEq(int24(int256(uint256(logs[i].topics[2]))), tick, "the event names the cell's tick");
            found_++;
            if (selector == IUniPoolPairCore.LiquidityDeposited.selector) {
                (,,,, cell_.generation, cell_.totalShares, cell_.idle0, cell_.idle1) =
                    abi.decode(logs[i].data, (uint128, uint128, uint128, uint128, uint64, uint128, uint128, uint128));
            } else {
                (,,,, cell_.totalShares, cell_.idle0, cell_.idle1) =
                    abi.decode(logs[i].data, (uint128, uint128, uint128, uint128, uint128, uint128, uint128));
            }
        }
    }

    function test_placeLiquidity_theDepositCarriesTheCellAfterIt_anIdleParkedLegIncluded() public {
        int24 tick = _spotTick() - 3;
        _deposit(alice, tick, BID, 0);
        (, uint128 min1) = _views().getMinTokenAmounts();
        _fill(true, tick, min1 / 2);
        uint256 idleBefore = _cell(tick).idle1;
        vm.recordLogs();
        (,, uint128 used1) = _deposit(bob, tick, 3 * BID, ASK);
        (uint256 found, uint256 snapshots, FlipCell memory got) =
            _cellEvent(IUniPoolPairCore.LiquidityDeposited.selector, tick);
        FlipCell memory cell = _cell(tick);
        assertEq(found, 1, "one deposit event");
        assertEq(snapshots, 0, "a deposit emits no cell snapshot");
        assertEq(cell.idle1, idleBefore + used1, "the join parked its crossed leg in idle");
        assertEq(got.totalShares, cell.totalShares, "the event's cell supply");
        assertEq(got.idle0, cell.idle0, "the event's token0 idle");
        assertEq(got.idle1, cell.idle1, "the event's token1 idle");
        assertEq(got.generation, cell.generation, "the event's generation");
    }

    function test_placeLiquidity_intoACellWithoutShares_carriesTheZeroIdleTheCellHolds() public {
        _setFeesZero();
        int24 below = _spotTick();
        int24 above = _spotTick() + 3;
        (uint128 min0,) = _views().getMinTokenAmounts();
        _deposit(alice, below, uint128(uint256(min0) * 4 + 7), 0);
        _close(alice, below, 0.8e18);
        assertGt(_cell(below).idle0, 0, "the redemption flushed its residual to idle");
        _close(alice, below, 1e18);
        assertEq(_cell(below).totalShares, 0, "the last redeemer left the cell without shares");
        vm.recordLogs();
        _deposit(bob, below, BID, 0);
        (uint256 found,, FlipCell memory got) = _cellEvent(IUniPoolPairCore.LiquidityDeposited.selector, below);
        FlipCell memory cell = _cell(below);
        assertEq(found, 1, "one deposit event into the emptied cell");
        assertEq(got.totalShares, cell.totalShares, "the event's cell supply");
        assertEq(got.idle0, cell.idle0, "the event's token0 idle");
        assertEq(got.idle1, cell.idle1, "the event's token1 idle");
        vm.recordLogs();
        _deposit(bob, above, 0, ASK);
        (found,, got) = _cellEvent(IUniPoolPairCore.LiquidityDeposited.selector, above);
        cell = _cell(above);
        assertEq(found, 1, "one deposit event into a new cell");
        assertEq(got.totalShares, cell.totalShares, "the new cell's supply");
        assertEq(got.idle0, cell.idle0, "the new cell's token0 idle");
        assertEq(got.idle1, cell.idle1, "the new cell's token1 idle");
    }

    function test_closeLiquidity_theRedemptionCarriesTheCellAfterIt_aFlushedResidualIncluded() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (uint128 min0,) = _views().getMinTokenAmounts();
        _deposit(alice, tick, uint128(uint256(min0) * 4 + 7), 0);
        vm.recordLogs();
        _close(alice, tick, 0.8e18);
        (uint256 found, uint256 snapshots, FlipCell memory got) =
            _cellEvent(IUniPoolPairCore.LiquidityRedeemed.selector, tick);
        FlipCell memory cell = _cell(tick);
        assertEq(found, 1, "one redemption event");
        assertEq(snapshots, 0, "a close emits no cell snapshot");
        assertGt(cell.idle0, 0, "the residual under the minimum flushed to idle");
        assertEq(got.totalShares, cell.totalShares, "the event's cell supply");
        assertEq(got.idle0, cell.idle0, "the event's token0 idle");
        assertEq(got.idle1, cell.idle1, "the event's token1 idle");
        vm.recordLogs();
        _close(alice, tick, 1e18);
        (found, snapshots, got) = _cellEvent(IUniPoolPairCore.LiquidityRedeemed.selector, tick);
        assertEq(found, 1, "one redemption event for the rest");
        assertEq(snapshots, 0, "the last close emits no cell snapshot");
        assertEq(uint256(got.totalShares) + got.idle0 + got.idle1, 0, "the last close reports the cell empty");
        assertEq(_cell(tick).idle0, 0, "the last redeemer took the idle");
    }

    function test_placeLiquidity_oneSidedCellRefusesTheOtherToken() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        token1.mint(bob, BID);
        vm.startPrank(bob);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeLiquidity(tick, 0, BID, 0, address(0));
        vm.stopPrank();
    }

    function test_placeLiquidity_oneSidedCellIgnoresTheOtherMaximum() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        (uint128 shares, uint128 used0, uint128 used1) = _deposit(bob, tick, ASK, ASK);
        assertGt(shares, 0, "the join mints");
        assertEq(used0, ASK, "the cell's own token is pulled whole");
        assertEq(used1, 0, "the other token is never pulled into a one-sided cell");
    }

    function test_placeLiquidity_twoSidedJoinTakesBothInRatio_previewEqualsExecution() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        (uint256 x0, uint256 x1) = _legs(tick);
        uint256 supply = _cell(tick).totalShares;
        (uint256 alice0, uint256 alice1) = _views().previewLiquidityClose(alice, tick, 1e18);
        uint128 shares;
        {
            (uint256 previewShares, uint256 preview0, uint256 preview1) =
                _views().previewLiquidityDeposit(tick, ASK, ASK);
            uint128 used0;
            uint128 used1;
            (shares, used0, used1) = _deposit(bob, tick, ASK, ASK);
            assertEq(shares, previewShares, "preview shares == minted");
            assertEq(used0, preview0, "preview token0 == pulled");
            assertEq(used1, preview1, "preview token1 == pulled");
            assertLe(used0, ASK, "token0 within its maximum");
            assertLe(used1, ASK, "token1 within its maximum");
            assertTrue(used0 + 1 >= ASK || used1 + 1 >= ASK, "one maximum binds");
        }
        (uint256 y0, uint256 y1) = _legs(tick);
        assertLe(uint256(shares) * x0, (y0 - x0) * supply, "never dilutes the token0 leg");
        assertLe(uint256(shares) * x1, (y1 - x1) * supply, "never dilutes the token1 leg");
        (y0, y1) = _views().previewLiquidityClose(alice, tick, 1e18);
        assertGe(y0, alice0, "the incumbent keeps its token0");
        assertGe(y1, alice1, "the incumbent keeps its token1");
    }

    function test_placeLiquidity_twoSidedJoinBoundByItsFilledLeg_pullsOnlyWhatItsSharesCost() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, BID, 0);
        _fill(true, tick, 5000e18 + 7_777_777);
        (uint256 x0, uint256 x1) = _legs(tick);
        uint256 supply = _cell(tick).totalShares;
        uint256 factor = _dead(true, tick).remainingFactor;
        uint128 a0 = uint128(x0 / 7);
        assertGt(x1, x0 * 4, "the flipped leg outweighs the filled one");
        assertLt(
            ExecMath._bucketResting(ExecMath._normalize(a0, factor), factor),
            a0,
            "booking the maximum floors a raw unit"
        );
        (uint128 shares, uint128 used0, uint128 used1) = _deposit(bob, tick, a0, uint128(x1));
        assertLe(used0, a0, "token0 within its maximum");
        assertLe(used0, uint256(shares).fullMulDivUp(x0, supply) + 1, "token0 pays only for the minted shares");
        assertLe(used1, uint256(shares).fullMulDivUp(x1, supply) + 1, "token1 pays only for the minted shares");
    }

    function test_placeLiquidity_twoSidedJoinNeedsBothTokens() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        token0.mint(bob, ASK);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeLiquidity(tick, ASK, 0, 0, address(0));
        vm.stopPrank();
    }

    function test_placeLiquidity_twoSidedJoinRefusedOnceTheSpotIsATickAway() public {
        int24 st = _spotTick();
        int24 tick = st - 3;
        _twoSided(tick);
        factory.setFillTicks(1, 1, _pairs());
        token0.mint(maker, BID);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, st, BID, false, address(0));
        vm.stopPrank();
        _swapDir(true, 200_000e18);
        assertLt(
            pair.spotWad(),
            TickMath._calcPriceAtTick(tick - 1, OnePercentGrid.GRID),
            "the spot ran a tick past the cell"
        );
        (uint256 x0, uint256 x1) = _legs(tick);
        assertGt(x0, 0, "the capped sweep left the token0 leg stale");
        assertGt(x1, 0, "the token1 leg still rests");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        _views().previewLiquidityDeposit(tick, ASK, ASK);
        token0.mint(bob, ASK);
        token1.mint(bob, ASK);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeLiquidity(tick, ASK, ASK, 0, address(0));
        vm.stopPrank();
    }

    function test_placeLiquidity_twoSidedJoinATickAway_overAnIdleCrossedLeg_booksThatLegIdle() public {
        int24 tick = _spotTick() - 3;
        _deposit(alice, tick, BID, 0);
        (, uint128 min1) = _views().getMinTokenAmounts();
        _fill(true, tick, min1 / 2);
        assertLt(
            TickMath._calcPriceAtTick(tick + 1, OnePercentGrid.GRID), pair.spotWad(), "the spot is a tick past the cell"
        );
        assertEq(_dead(false, tick).potNorm, 0, "the crossed leg holds no pot");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(_cell(tick).idle1, x1, "the crossed leg is idle only");
        uint256 supply = _cell(tick).totalShares;
        (uint256 previewShares, uint256 preview0, uint256 preview1) =
            _views().previewLiquidityDeposit(tick, 3 * BID, ASK);
        (uint128 shares, uint128 used0, uint128 used1) = _deposit(bob, tick, 3 * BID, ASK);
        assertEq(shares, previewShares, "preview shares == minted");
        assertEq(used0, preview0, "preview token0 == pulled");
        assertEq(used1, preview1, "preview token1 == pulled");
        assertGe(used1, min1, "the crossed part alone would open a pot");
        assertEq(_dead(false, tick).potNorm, 0, "yet no pot rests at the crossed price");
        assertEq(_cell(tick).idle1, x1 + used1, "the crossed part parks in idle");
        (uint256 y0, uint256 y1) = _legs(tick);
        assertLe(uint256(shares) * x0, (y0 - x0) * supply, "never dilutes the token0 leg");
        assertLe(uint256(shares) * x1, (y1 - x1) * supply, "never dilutes the token1 leg");
    }

    function test_placeLiquidity_aSwapEndingInsideTheWall_leavesTheCellJoinableATickAway() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        (uint256 resting0,) = _legs(tick);
        (, uint128 min1) = _views().getMinTokenAmounts();
        uint256 snapshot = vm.snapshotState();
        uint256 lo;
        uint256 hi = 200_000e18;
        while (hi - lo > min1 / 8) {
            uint256 mid = (lo + hi) / 2;
            _swapDir(true, uint128(mid));
            (uint256 left0,) = _legs(tick);
            vm.revertToState(snapshot);
            if (left0 < resting0) hi = mid;
            else lo = mid;
        }
        _swapDir(true, uint128(hi + min1 / 4));
        assertGt(_cell(tick).idle1, 0, "the swap's last fill parks under the minimum");
        assertEq(_dead(false, tick).potNorm, 0, "and opens no pot");
        uint256 above = TickMath._calcPriceAtTick(tick + 1, OnePercentGrid.GRID);
        for (uint256 i; i < 60 && pair.spotWad() <= above; ++i) {
            _swapDir(false, 10_000e18);
        }
        assertGt(pair.spotWad(), above, "the spot moved a tick past the cell");
        (uint128 shares,,) = _deposit(bob, tick, ASK, ASK);
        assertGt(shares, 0, "the cell still takes a join");
    }

    function test_closeLiquidity_wholePaysBothLegsAndTheLastRedeemerEmptiesTheCell() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        (uint256 x0, uint256 x1) = _legs(tick);
        (uint256 preview0, uint256 preview1) = _views().previewLiquidityClose(alice, tick, 1e18);
        uint256 before0 = token0.balanceOf(alice);
        uint256 before1 = token1.balanceOf(alice);
        (uint256 paid0, uint256 paid1) = _close(alice, tick, 1e18);
        assertEq(paid0, x0, "the last redeemer takes the whole token0 leg");
        assertEq(paid1, x1, "the last redeemer takes the whole token1 leg");
        assertEq(paid0, preview0, "preview token0 == paid");
        assertEq(paid1, preview1, "preview token1 == paid");
        assertEq(token0.balanceOf(alice) - before0, paid0, "token0 transferred");
        assertEq(token1.balanceOf(alice) - before1, paid1, "token1 transferred");
        assertEq(_cell(tick).totalShares, 0, "no supply left");
        (uint256 y0, uint256 y1) = _legs(tick);
        assertEq(y0 + y1, 0, "the cell is empty");
        assertEq(_dead(true, tick).orderFixedNorm, 0, "the token0 bucket reset");
        assertEq(_dead(false, tick).orderFixedNorm, 0, "the token1 bucket reset");
    }

    function test_closeLiquidity_theWholeCloseLetsAPlainOrderReopenTheSlotAtRay() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        assertLt(_dead(true, tick).remainingFactor, RAY, "the fill moved the pot's factor off RAY");
        _close(alice, tick, WAD);
        token0.mint(bob, ASK);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, ASK, false, address(0));
        vm.stopPrank();
        _ok("plain reopen");
        assertEq(_views().getOrder(orderId).entryFactor, RAY, "the order opens the slot at RAY");
        ExecBucket memory b = _dead(true, tick);
        assertEq(b.remainingFactor, RAY, "the slot reopened at RAY");
        assertEq(b.count, 1, "one member");
        assertEq(b.potNorm, 0, "no pot on the reopened slot");
        assertEq(b.orderFixedNorm, ASK, "the norm holds the order alone");
        _fill(true, tick, 1000e18 + 3);
        uint256 principal = _views().getOrderValue(orderId).principal;
        uint256 output = _views().getOrderValue(orderId).fixedOutput;
        assertGt(output, 0, "the order was filled");
        uint256 before0 = token0.balanceOf(bob);
        uint256 before1 = token1.balanceOf(bob);
        vm.prank(bob);
        pair.cancelOrder(orderId, 0, false, address(0));
        _ok("plain exit");
        assertEq(token0.balanceOf(bob) - before0, principal, "the cancel pays the order's resting principal");
        assertEq(token1.balanceOf(bob) - before1, output, "the cancel pays the order's fill output");
    }

    function test_closeLiquidity_theWholeCloseLetsADepositReopenTheSlotAtRay() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        assertLt(_dead(true, tick).remainingFactor, RAY, "the fill moved the pot's factor off RAY");
        _close(alice, tick, WAD);
        (uint128 shares, uint128 used0, uint128 used1) = _deposit(bob, tick, ASK, 0);
        assertEq(used0, ASK, "the whole deposit is pulled");
        assertEq(used1, 0, "no token1 pulled");
        assertEq(_cell(tick).totalShares, shares, "the deposit is the cell's whole supply");
        ExecBucket memory b = _dead(true, tick);
        assertEq(b.remainingFactor, RAY, "the deposit reopened the slot at RAY");
        assertEq(b.count, 0, "the pot is not a member");
        assertEq(b.potNorm, ASK, "the pot holds the deposit alone");
        assertEq(b.orderFixedNorm, b.potNorm, "the pot is the slot's whole norm");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0, ASK, "the token0 leg holds the deposit whole");
        assertEq(x1, 0, "nothing on token1");
        (uint256 preview0, uint256 preview1) = _views().previewLiquidityClose(bob, tick, WAD);
        (uint256 paid0, uint256 paid1) = _close(bob, tick, WAD);
        assertEq(paid0, preview0, "preview token0 == paid");
        assertEq(paid1, preview1, "preview token1 == paid");
        assertEq(paid0, ASK, "the reopened pot pays the deposit back whole");
    }

    function test_closeLiquidity_fractionThenRestEqualsTheShareArithmetic() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        _deposit(bob, tick, ASK, ASK);
        uint256 shares = _liveShares(alice, tick);
        (uint256 part0, uint256 part1) = _close(alice, tick, 0.37e18);
        assertEq(_liveShares(alice, tick), shares - shares.fullMulDiv(0.37e18, 1e18), "the exact remainder is kept");
        {
            (uint256 rest0, uint256 rest1) = _views().previewLiquidityClose(alice, tick, 1e18);
            (uint256 paid0, uint256 paid1) = _close(alice, tick, 1e18);
            assertEq(paid0, rest0, "preview of the rest == paid token0");
            assertEq(paid1, rest1, "preview of the rest == paid token1");
            assertGt(part0 + paid0, 0, "token0 paid");
            assertGt(part1 + paid1, 0, "token1 paid");
        }
        assertEq(_liveShares(alice, tick), 0, "nothing kept");
        (uint256 bob0, uint256 bob1) = _close(bob, tick, 1e18);
        assertGt(bob0 + bob1, 0, "bob paid");
        (uint256 y0, uint256 y1) = _legs(tick);
        assertEq(y0 + y1, 0, "the last redeemer empties the cell");
    }

    function test_closeLiquidity_gates() public {
        int24 tick = _spotTick() - 2;
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.closeLiquidity(tick, 1e18, address(0));
        _deposit(alice, tick, BID, 0);
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.closeLiquidity(tick, 0, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.closeLiquidity(tick, 1e18 + 1, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.closeLiquidity(tick, uint256(1e18) / BID / 2, address(0));
        vm.stopPrank();
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.closeLiquidity(tick, 1e18, address(0));
    }

    function test_closeLiquidity_paysTheNamedRecipient() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        address recipient = address(0x5EC1);
        vm.prank(alice);
        (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, 1e18, recipient);
        assertEq(token0.balanceOf(recipient), paid0, "token0 to the recipient");
        assertEq(token1.balanceOf(recipient), paid1, "token1 to the recipient");
        _ok("recipient");
    }

    function test_placeLiquidity_forAnOwnerPullsFromTheCaller() public {
        int24 tick = _spotTick() - 2;
        token0.mint(bob, BID);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        (uint128 shares,,) = pair.placeLiquidity(tick, BID, 0, 0, alice);
        vm.stopPrank();
        _track(tick);
        assertEq(token0.balanceOf(bob), 0, "the caller paid");
        assertEq(_liveShares(alice, tick), shares, "the owner holds the shares");
        assertEq(_liveShares(bob, tick), 0, "the caller holds nothing");
        _ok("owner");
    }

    function test_executeFor_closeLiquidityBySignature() public {
        address signer = vm.addr(SIGNER_PK);
        holders.push(signer);
        int24 tick = _spotTick();
        _deposit(signer, tick, BID, 0);
        _fill(true, tick, 3000e18);
        (uint256 preview0, uint256 preview1) = _views().previewLiquidityClose(signer, tick, 0.5e18);
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY), data: abi.encode(tick, uint256(0.5e18), carol)
        });
        Delegation memory delegation = Delegation({
            actions: actions,
            executor: address(this),
            nonce: 7,
            deadline: uint40(vm.getBlockTimestamp()),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, pair.hashDelegation(signer, delegation));
        pair.executeFor(signer, delegation, abi.encodePacked(r, s, v));
        assertEq(token0.balanceOf(carol), preview0, "token0 to the named recipient");
        assertEq(token1.balanceOf(carol), preview1, "token1 to the named recipient");
        _ok("delegation");
    }

    function test_flip_splitsTheFillBetweenPotAndPlainMembers_floorDustStaysUnreserved() public {
        int24 tick = _spotTick() - 1;
        uint256 orderId = _views().getNextOrderId();
        token0.mint(bob, ASK);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, ASK, false, address(0));
        vm.stopPrank();
        _deposit(alice, tick, BID, 0);
        uint256 claims1Before = pair.ledger1().fillClaimsOwed;
        uint256 order1Before = pair.ledger1().orderBalance;
        vm.recordLogs();
        _fill(true, tick, 2000e18 + 1_234_567);
        (uint256 makerOutput, uint256 makerFee, uint256 flipped) = _lastFill();
        uint256 reserved = pair.ledger1().fillClaimsOwed - claims1Before;
        uint256 booked = pair.ledger1().orderBalance - order1Before;
        assertEq(booked, flipped, "the pot's tranche re-rests as token1 custody");
        assertLe(reserved + flipped, makerOutput + makerFee, "the tranches never exceed the fill");
        assertGe(reserved + flipped + 2, makerOutput + makerFee, "at most the two floors stay unreserved");
        ExecBucket memory bucket = _dead(true, tick);
        uint256 plainNorm = bucket.orderFixedNorm - bucket.potNorm;
        assertLe(flipped * bucket.orderFixedNorm, (makerOutput + makerFee) * bucket.potNorm, "the pot's tranche floors");
        assertLe(reserved * bucket.orderFixedNorm, (makerOutput + makerFee) * plainNorm, "the plain tranche floors");
        vm.prank(bob);
        (uint256 collected,) = pair.collectOrder(orderId, address(0));
        assertLe(collected, reserved, "the plain member collects within its reserved tranche");
        assertGe(collected + 2, reserved, "the plain member collects its whole tranche, less floor dust");
        _ok("collect");
    }

    function _lastFill() internal returns (uint256 makerOutput_, uint256 makerFee_, uint256 flipped_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            (makerOutput_, makerFee_) = (d.makerOutput, d.makerFee);
        }
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.OrderFlipped.selector) continue;
            (uint128 value,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
            flipped_ = value;
        }
    }

    function test_previewLiquidityClose_aZeroOrOversizedFractionRevertsInvalidAmountAsTheDoorDoes() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        IUniPoolPair views = _views();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        views.previewLiquidityClose(alice, tick, 0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        views.previewLiquidityClose(alice, tick, WHOLE + 1);

        vm.startPrank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.closeLiquidity(tick, 0, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.closeLiquidity(tick, WHOLE + 1, address(0));
        vm.stopPrank();

        (uint256 preview0, uint256 preview1) = views.previewLiquidityClose(alice, tick, WHOLE);
        assertGt(preview0, 0, "the whole position previews its payout");
        (uint256 paid0, uint256 paid1) = _close(alice, tick, WHOLE);
        assertEq(paid0, preview0, "the door pays the previewed token0");
        assertEq(paid1, preview1, "the door pays the previewed token1");
    }

    function test_previewLiquidityClose_returnsZeroWhereTheDoorRevertsForAnOwnerWithoutAPosition() public {
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);

        (uint256 preview0, uint256 preview1) = _views().previewLiquidityClose(bob, tick, WHOLE);
        assertEq(preview0 + preview1, 0, "an owner without a position previews nothing");

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.closeLiquidity(tick, WHOLE, address(0));
    }

    function test_previewLiquidityClose_returnsZeroWhereTheDoorRevertsForAFractionThatFloorsToNoShare() public {
        int24 tick = _spotTick() - 2;
        (uint128 shares,,) = _deposit(alice, tick, SMALL_BID, 0);
        assertLt(shares, WHOLE, "arrangement: one wei of fraction still buys a share");

        (uint256 preview0, uint256 preview1) = _views().previewLiquidityClose(alice, tick, 1);
        assertEq(preview0 + preview1, 0, "a fraction that floors to no share previews nothing");

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.closeLiquidity(tick, 1, address(0));

        (preview0,) = _views().previewLiquidityClose(alice, tick, WHOLE);
        assertGt(preview0, 0, "the whole position still previews its payout");
    }
}

contract UniPoolPairLiquidityPositionBottomTickTest is UniPoolPairLiquidityPositionFixture {
    function test_placeLiquidity_bottomTickJoinWithTheSpotUnderTheGrid_refusesAFillableCrossedPot() public {
        int24 tick = TickMath._minTick(tickGrid);
        uint256 b = TickMath._calcPriceAtTick(tick, tickGrid);
        assertGt(pair.spotWad(), b, "the spot opens above the grid's lowest tick");
        _deposit(alice, tick, 10e18, 0);
        _fill(true, tick, 1e30);
        (, uint256 x1) = _legs(tick);
        assertGt(x1, 0, "the fill flips into the token1 leg");
        uint256 pot0 = _dead(true, tick).potNorm;
        _sinkSpotUnder(b * 3 / 4);
        assertEq(_dead(true, tick).potNorm, pot0, "the curve swaps leave the token0 wall resting");
        token0.mint(bob, 1e18);
        token1.mint(bob, 1e32);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        pair.placeLiquidity(tick, 1e18, 1e32, 0, address(0));
        vm.stopPrank();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        _views().previewLiquidityDeposit(tick, 1e18, 1e32);
    }

    function test_placeLiquidity_bottomTickJoinWithTheSpotUnderTheGrid_booksTheCrossedLegIdle() public {
        int24 tick = TickMath._minTick(tickGrid);
        _sinkSpotUnder(TickMath._calcPriceAtTick(tick, tickGrid) * 3 / 4);
        _deposit(alice, tick, 0, 1e32);
        (uint128 min0,) = _views().getMinTokenAmounts();
        _fill(false, tick, min0 / 2);
        assertEq(_dead(true, tick).potNorm, 0, "the crossed leg holds no pot");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(_cell(tick).idle0, x0, "the crossed leg is idle only");
        uint256 supply = _cell(tick).totalShares;
        (uint256 previewShares, uint256 preview0, uint256 preview1) =
            _views().previewLiquidityDeposit(tick, 3 * min0, 1e33);
        (uint128 shares, uint128 used0, uint128 used1) = _deposit(bob, tick, 3 * min0, 1e33);
        assertEq(shares, previewShares, "preview shares == minted");
        assertEq(used0, preview0, "preview token0 == pulled");
        assertEq(used1, preview1, "preview token1 == pulled");
        assertGe(used0, min0, "the crossed part alone would open a pot");
        assertEq(_dead(true, tick).potNorm, 0, "yet no pot rests at the crossed price");
        assertEq(_cell(tick).idle0, x0 + used0, "the crossed part parks in idle");
        (uint256 y0, uint256 y1) = _legs(tick);
        assertLe(uint256(shares) * x0, (y0 - x0) * supply, "never dilutes the token0 leg");
        assertLe(uint256(shares) * x1, (y1 - x1) * supply, "never dilutes the token1 leg");
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (1000e18, 15e33);
    }

    /// @dev `_sinkSpotUnder` crashes the spot under the grid in one block, past what the spread guard admits.
    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _sinkSpotUnder(uint256 price) internal {
        for (uint256 i; i < 40 && pair.spotWad() >= price; ++i) {
            token1.mint(taker, 2e33);
            vm.startPrank(taker);
            token1.approve(address(pair), type(uint256).max);
            pair.swap(SwapParams({ amountIn: 2e33, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }), 0);
            vm.stopPrank();
        }
        assertLt(pair.spotWad(), price, "the spot sinks under the grid's lowest price");
    }
}
