// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    LiquidityPosition,
    LoanId,
    LoanParams,
    OrderCancelledData,
    OrderCollectedData,
    OrderExit,
    OrderPlacement,
    PairCreationConfig,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { ceilingCurvePairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract LiquidityPositionHandler is CommonBase, StdUtils {
    using OrderListsLib for OrderLists;

    UniPoolPairFillHarness public pair;
    MockERC20 public token0;
    MockERC20 public token1;
    address public factory;
    address public taker = address(0x7A4E);
    address public borrower = address(0xB0B0);
    int24 public baseTick;
    OrderLists internal orderLists;
    address[3] public actors = [address(0xA1), address(0xB2), address(0xC3)];

    bool public roundTripsClean = true;
    bool public joinsClean = true;
    bool public lastRedeemersClean = true;
    bool public exitsClean = true;
    bool public closesKeepThePotNormPerShare = true;
    bool public transfersMoveSharesOnly = true;
    uint256 public deposits;
    uint256 public closes;
    uint256 public transfers;
    uint256 public placeBatchesLanded;
    uint256 public exitBatchesLanded;
    uint256 public parkedRefusals;
    uint256 public spreadRefusals;

    /// @dev A batch close's pre-state, read as {close} reads its own before the call.
    struct CloseSnapshot {
        bool last;
        uint256[3] cell;
    }

    constructor(UniPoolPairFillHarness pair_, address factory_, MockERC20 token0_, MockERC20 token1_) {
        pair = pair_;
        factory = factory_;
        token0 = token0_;
        token1 = token1_;
        baseTick =
            TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair))));
        for (uint256 i; i < 3; i++) {
            vm.startPrank(actors[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _tick(uint8 sel) internal view returns (int24 tick_) {
        tick_ = baseTick - 1 + int16(uint16(sel % 3));
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _spreadGuarded() internal view returns (bool guarded_) {
        guarded_ = _views().getSwapPriceToleranceBps() != type(uint16).max;
    }

    function _live(address who, int24 tick) internal view returns (uint256 shares_) {
        LiquidityPosition memory p = _views().getLiquidityPosition(who, tick);
        if (p.generation == _views().getFlipCell(tick).generation) shares_ = p.shares;
    }

    function deposit(uint8 who, uint8 tickSel, uint128 a0, uint128 a1) public {
        address actor = actors[who % 3];
        int24 tick = _tick(tickSel);
        a0 = uint128(bound(a0, 1e15, 60_000e18));
        a1 = uint128(bound(a1, 1e15, 60_000e18));
        if (_views().getFlipCell(tick).totalShares == 0) {
            if (a0 % 2 == 0) a1 = 0;
            else a0 = 0;
        }
        token0.mint(actor, a0);
        token1.mint(actor, a1);
        uint256[3] memory before0;
        uint256[3] memory before1;
        for (uint256 i; i < 3; i++) {
            (before0[i], before1[i]) = _views().previewLiquidityClose(actors[i], tick, WAD);
        }
        vm.prank(actor);
        try pair.placeLiquidity(tick, a0, a1, 0, address(0)) {
            deposits++;
            for (uint256 i; i < 3; i++) {
                if (actors[i] == actor) continue;
                (uint256 after0, uint256 after1) = _views().previewLiquidityClose(actors[i], tick, WAD);
                if (after0 + 2 < before0[i] || after1 + 2 < before1[i]) joinsClean = false;
            }
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairPaused.selector,
                "unexpected deposit revert"
            );
        }
    }

    function roundTrip(uint8 who, uint8 tickSel, uint128 a0, uint128 a1) external {
        address actor = actors[who % 3];
        int24 tick = _tick(tickSel);
        if (_live(actor, tick) != 0) return;
        a0 = uint128(bound(a0, 1e15, 60_000e18));
        a1 = uint128(bound(a1, 1e15, 60_000e18));
        if (_views().getFlipCell(tick).totalShares == 0) a1 = 0;
        token0.mint(actor, a0);
        token1.mint(actor, a1);
        vm.prank(actor);
        try pair.placeLiquidity(tick, a0, a1, 0, address(0)) returns (uint128, uint128 used0, uint128 used1) {
            vm.prank(actor);
            try pair.closeLiquidity(tick, WAD, address(0)) returns (uint256 paid0, uint256 paid1) {
                if (paid0 > used0 || paid1 > used1) roundTripsClean = false;
            } catch (bytes memory reason) {
                require(
                    bytes4(reason) == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                    "unexpected round-trip close revert"
                );
            }
        } catch { }
    }

    function close(uint8 who, uint8 tickSel, uint256 fraction) external {
        address actor = actors[who % 3];
        int24 tick = _tick(tickSel);
        fraction = fraction % 3 == 0 ? WAD : bound(fraction, 1, WAD);
        bool last = fraction == WAD && _live(actor, tick) == _views().getFlipCell(tick).totalShares;
        uint256[2] memory before = [token0.balanceOf(actor), token1.balanceOf(actor)];
        uint256[3] memory cell = [
            uint256(_views().getFlipCell(tick).totalShares),
            _views().getExecBucketDead(tick, true).potNorm,
            _views().getExecBucketDead(tick, false).potNorm
        ];
        vm.prank(actor);
        try pair.closeLiquidity(tick, fraction, address(0)) returns (uint256 paid0, uint256 paid1) {
            closes++;
            if (token0.balanceOf(actor) - before[0] != paid0 || token1.balanceOf(actor) - before[1] != paid1) {
                exitsClean = false;
            }
            if (last && !_empty(tick)) lastRedeemersClean = false;
            if (!last) _checkPotNormPerShare(tick, cell);
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                "unexpected close revert"
            );
        }
    }

    function transfer(uint8 from, uint8 to, uint8 tickSel, uint256 amount) external {
        address[3] memory parties = _parties(from, to);
        int24 tick = _tick(tickSel);
        uint256 live = _live(parties[0], tick);
        uint256 shares = amount % 4 == 0 ? live : bound(amount, 0, live + 1);
        uint256 toBefore = _live(parties[1], tick);
        bytes32 untouched = _untouchedByATransfer(parties[2], tick);
        vm.prank(parties[0]);
        try pair.transferLiquidity(tick, uint128(shares), parties[1], "") {
            transfers++;
            if (
                _untouchedByATransfer(parties[2], tick) != untouched || _live(parties[0], tick) + shares != live
                    || _live(parties[1], tick) != toBefore + shares
            ) transfersMoveSharesOnly = false;
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "unexpected transfer revert"
            );
        }
    }

    function _parties(uint8 from, uint8 to) internal view returns (address[3] memory parties_) {
        uint256 i = from % 3;
        uint256 j = (i + 1 + to % 2) % 3;
        parties_ = [actors[i], actors[j], actors[3 - i - j]];
    }

    function _untouchedByATransfer(address third, int24 tick) internal view returns (bytes32 state_) {
        (uint256 third0, uint256 third1) = _views().previewLiquidityClose(third, tick, WAD);
        state_ = keccak256(
            abi.encode(
                _views().getFlipCell(tick),
                _views().getExecBucketDead(tick, true).potNorm,
                _views().getExecBucketDead(tick, false).potNorm,
                third0,
                third1
            )
        );
    }

    function _checkPotNormPerShare(int24 tick, uint256[3] memory cell) internal {
        uint256 supplyAfter = _views().getFlipCell(tick).totalShares;
        uint256 pot0After = _views().getExecBucketDead(tick, true).potNorm;
        uint256 pot1After = _views().getExecBucketDead(tick, false).potNorm;
        if (pot0After != 0 && pot0After * cell[0] < cell[1] * supplyAfter) closesKeepThePotNormPerShare = false;
        if (pot1After != 0 && pot1After * cell[0] < cell[2] * supplyAfter) closesKeepThePotNormPerShare = false;
    }

    function _empty(int24 tick) internal view returns (bool empty_) {
        empty_ = _views().getExecBucketDead(tick, true).potNorm == 0
            && _views().getExecBucketDead(tick, false).potNorm == 0 && _views().getFlipCell(tick).idle0 == 0
            && _views().getFlipCell(tick).idle1 == 0;
    }

    function placePlain(uint8 who, bool inputIsToken0, uint8 tickSel, uint128 amt, bool lent) external {
        address actor = actors[who % 3];
        int24 tick = _tick(tickSel);
        amt = uint128(bound(amt, 2e15, 40_000e18));
        (inputIsToken0 ? token0 : token1).mint(actor, amt);
        vm.prank(actor);
        try pair.placeOrder(inputIsToken0, tick, amt, lent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.add(actor, id);
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderSharesZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                    || sel == IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector
                    || (lent && sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector),
                "unexpected placement revert"
            );
            if (sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) parkedRefusals++;
        }
    }

    function exitPlain(uint8 who, uint256 idx, bool collectOnly) external {
        address actor = actors[who % 3];
        uint256 count = orderLists.count(actor);
        if (count == 0) return;
        uint256 id = orderLists.at(actor, idx % count);
        vm.prank(actor);
        if (collectOnly) {
            try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
                uint256, uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                orderLists.sync(_views(), actor, id);
            } catch (bytes memory reason) {
                require(
                    bytes4(reason) == IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "unexpected collect revert"
                );
            }
        } else {
            try pair.cancelOrder(id, 0, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                orderLists.sync(_views(), actor, id);
            } catch (bytes memory reason) {
                bytes4 sel = bytes4(reason);
                require(
                    sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                        || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                    "unexpected cancel revert"
                );
            }
        }
    }

    function placeBatch(uint8 who, uint256 seed, uint8 count) external {
        address actor = actors[who % 3];
        (bool priced, int24 spotTick) = _trySpotTick();
        if (!priced) return;
        OrderPlacement[] memory orders = new OrderPlacement[](1 + count % 4);
        uint256[2] memory pulled;
        bool fenced;
        for (uint256 i; i < orders.length; i++) {
            orders[i] = _batchEntry(uint256(keccak256(abi.encode(seed, i))), spotTick);
            if (orders[i].isLiquidity) {
                pulled[0] += orders[i].amount0Max;
                pulled[1] += orders[i].amount1Max;
            } else {
                pulled[orders[i].inputIsToken0 ? 0 : 1] += orders[i].inputAmount;
                if (orders[i].isLent) fenced = true;
            }
        }
        token0.mint(actor, pulled[0]);
        token1.mint(actor, pulled[1]);
        vm.prank(actor);
        try pair.placeOrders(orders, address(0)) returns (uint256 firstId, bytes[] memory bookBatches) {
            OrderBook.keepAll(address(pair), bookBatches);
            placeBatchesLanded++;
            for (uint256 i; i < orders.length; i++) {
                if (orders[i].isLiquidity) deposits++;
                else orderLists.add(actor, firstId++);
            }
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderSharesZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairPaused.selector
                    || sel == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                    || sel == IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector
                    || (fenced && sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector),
                "unexpected batch placement revert"
            );
            if (sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) parkedRefusals++;
        }
    }

    function exitBatch(uint8 who, uint256 seed, uint8 count) external {
        address actor = actors[who % 3];
        OrderExit[] memory exits = _batchExits(actor, seed, count);
        if (exits.length == 0) return;
        CloseSnapshot[] memory snaps = _snapshotCloses(actor, exits);
        uint256[2] memory before = [token0.balanceOf(actor), token1.balanceOf(actor)];
        vm.recordLogs();
        vm.prank(actor);
        try pair.exitOrders(exits, address(0), OrderBook.batchesFor(address(pair), exits)) returns (
            bytes[] memory bookBatches
        ) {
            OrderBook.keepAll(address(pair), bookBatches);
            exitBatchesLanded++;
            (uint256[2] memory reported, uint256[2] memory dust) = _reportedExitPay(actor);
            for (uint256 side; side < 2; side++) {
                uint256 got = (side == 0 ? token0 : token1).balanceOf(actor) - before[side];
                if (got > reported[side] || got + dust[side] < reported[side]) exitsClean = false;
            }
            for (uint256 i; i < exits.length; i++) {
                if (exits[i].kind != uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY)) {
                    orderLists.sync(_views(), actor, exits[i].orderId);
                    continue;
                }
                closes++;
                if (snaps[i].last && !_empty(exits[i].tick)) lastRedeemersClean = false;
                if (!snaps[i].last) _checkPotNormPerShare(exits[i].tick, snaps[i].cell);
            }
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                    || sel == IUniPoolPairCore.UniPoolPairNothingToCollect.selector
                    || sel == IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "unexpected batch exit revert"
            );
        }
    }

    /// @dev One batch entry on the side resting at its tick, so a single crossed entry does not sink the batch:
    /// half deposits sized as {deposit} sizes them, half orders sized as {placePlain} sizes them.
    function _batchEntry(uint256 r, int24 spotTick) internal view returns (OrderPlacement memory entry_) {
        entry_.tick = _tick(uint8(r >> 8));
        bool isToken0 = entry_.tick <= spotTick;
        if (r & 1 == 0) {
            entry_.isLiquidity = true;
            entry_.amount0Max = uint128(bound(r >> 16, 1e15, 60_000e18));
            entry_.amount1Max = uint128(bound(r >> 136, 1e15, 60_000e18));
            if (_views().getFlipCell(entry_.tick).totalShares == 0) {
                if (isToken0) entry_.amount1Max = 0;
                else entry_.amount0Max = 0;
            }
        } else {
            entry_.inputIsToken0 = isToken0;
            entry_.isLent = (r >> 1) % 3 == 0;
            entry_.inputAmount = uint128(bound(r >> 16, 2e15, 40_000e18));
        }
    }

    /// @dev The actor's newest orders, at descending indices so a prune never moves one still to run, whole-cancelled
    /// or collected as {exitPlain} does, and its live positions, each closed at most once with {close}'s fractions.
    function _batchExits(address actor, uint256 seed, uint8 count) internal view returns (OrderExit[] memory exits_) {
        uint256 orders = orderLists.count(actor);
        (int24[3] memory cells, uint256 live) = _liveCells(actor);
        if (orders + live == 0) return exits_;
        exits_ = new OrderExit[](1 + count % (orders + live < 3 ? orders + live : 3));
        uint256 closed;
        for (uint256 i; i < exits_.length; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            if (i - closed == orders || (closed < live && r & 1 == 0)) {
                exits_[i].kind = uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY);
                exits_[i].tick = cells[closed++];
                exits_[i].amount = (r >> 8) % 3 == 0 ? WAD : bound(r >> 8, 1, WAD);
            } else {
                uint256 index = orders - 1 - (i - closed);
                exits_[i].kind = uint8(
                    (r >> 1) % 3 == 0
                        ? IUniPoolPairCore.ActionKind.COLLECT_ORDER
                        : IUniPoolPairCore.ActionKind.CANCEL_ORDER
                );
                exits_[i].orderId = orderLists.at(actor, index);
            }
        }
    }

    function _liveCells(address who) internal view returns (int24[3] memory cells_, uint256 live_) {
        for (uint8 sel; sel < 3; sel++) {
            if (_live(who, _tick(sel)) != 0) cells_[live_++] = _tick(sel);
        }
    }

    function _snapshotCloses(address actor, OrderExit[] memory exits)
        internal
        view
        returns (CloseSnapshot[] memory snaps_)
    {
        snaps_ = new CloseSnapshot[](exits.length);
        for (uint256 i; i < exits.length; i++) {
            if (exits[i].kind != uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY)) continue;
            int24 tick = exits[i].tick;
            uint256 supply = _views().getFlipCell(tick).totalShares;
            snaps_[i].last = exits[i].amount == WAD && _live(actor, tick) == supply;
            snaps_[i].cell = [
                supply, _views().getExecBucketDead(tick, true).potNorm, _views().getExecBucketDead(tick, false).potNorm
            ];
        }
    }

    /// @dev What the batch's events report paid to `actor` per token: each close's legs, each cancel's resting legs
    /// less what a lent cancel re-homed onto its supply position, each settle's filled output. `dust_` is the two
    /// wei a lent cancel's transfer may sit under its reported legs ({IUniPoolPairCore.OrderCancelled}).
    function _reportedExitPay(address actor) internal returns (uint256[2] memory paid_, uint256[2] memory dust_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256[2] memory rehomed;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            if (sig == IUniPoolPairCore.LiquidityRedeemed.selector) {
                (,, uint128 paid0, uint128 paid1) = abi.decode(logs[i].data, (uint128, uint128, uint128, uint128));
                paid_[0] += paid0;
                paid_[1] += paid1;
            } else if (sig == IUniPoolPairCore.OrderCancelled.selector) {
                OrderCancelledData memory c = abi.decode(logs[i].data, (OrderCancelledData));
                paid_[c.inputIsToken0 ? 0 : 1] += uint256(c.principalReturned) + c.yieldPaid;
                if (c.isLent) dust_[c.inputIsToken0 ? 0 : 1] += 2;
            } else if (sig == IUniPoolPairCore.OrderCollected.selector) {
                OrderCollectedData memory d = abi.decode(logs[i].data, (OrderCollectedData));
                paid_[d.inputIsToken0 ? 1 : 0] += d.collectedOutput;
            } else if (
                sig == IUniPoolPairCore.Supplied.selector && address(uint160(uint256(logs[i].topics[1]))) == actor
            ) {
                (bool isToken0, uint128 amount,) = abi.decode(logs[i].data, (bool, uint128, uint128));
                rehomed[isToken0 ? 0 : 1] += amount;
            }
        }
        paid_[0] -= rehomed[0];
        paid_[1] -= rehomed[1];
    }

    function _trySpotTick() internal view returns (bool ok_, int24 tick_) {
        try pair.spotWad() returns (uint256 spot) {
            if (spot < OnePercentGrid.MIN_PRICE * 2 || spot > TickMath.MAX_PRICE / 2) return (false, 0);
            (ok_, tick_) =
            (true, TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair)))));
        } catch { }
    }

    function swap(bool isToken0Out, uint128 amt) external {
        amt = uint128(bound(amt, 1000e18, isToken0Out ? 300_000e18 : 600_000e18));
        (isToken0Out ? token1 : token0).mint(taker, amt);
        vm.prank(taker);
        try pair.swap(
            SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) { }
        catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                    || (_spreadGuarded() && sel == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector),
                "unexpected swap revert"
            );
            if (sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) parkedRefusals++;
            if (sel == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector) spreadRefusals++;
        }
    }

    function fill(bool isToken0Out, uint8 tickSel, uint128 amt) external {
        amt = uint128(bound(amt, 1, 50_000e18));
        (isToken0Out ? token1 : token0).mint(taker, amt);
        vm.prank(taker);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: _tick(tickSel), amountIn: amt, amountOut: 0, to: taker })
        ) { }
        catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                    || (_spreadGuarded() && sel == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector),
                "unexpected fill revert"
            );
            if (sel == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector) spreadRefusals++;
        }
    }

    function borrow(uint128 amt) external {
        amt = uint128(bound(amt, 500e18, 4000e18));
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        if (r0 == 0 || r1 == 0) return;
        int24 liqTick = _views()
            .calcTickAtPrice(
                (r0 * WAD) / r1, _views().getInterestMultiplier1(), _views().previewYieldAccumulator(false), true
            ) + _views().getTickBuffer() + 2;
        token0.mint(borrower, 500_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        try pair.borrow(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: amt, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        ) returns (
            LoanId, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
        } catch { }
        vm.stopPrank();
    }

    function liquidateNow() external {
        pair.liquidate();
    }

    function setMakerFees(bool on) external {
        vm.prank(factory);
        pair.setMakerFees(on ? 100_000 : 0, on ? 900_000 : 0);
    }

    function setPlaceLiquidityPaused(bool on) external {
        vm.prank(factory);
        pair.setPaused(Constants.PAUSE_PLACE_LIQUIDITY, on);
    }

    function warp(uint32 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(uint256(dt), 1 hours, 3 days));
        pair.updateState();
    }
}

abstract contract UniPoolPairLiquidityPositionInvariantsBase is UniPoolPairLiquidityPositionFixture {
    LiquidityPositionHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = new LiquidityPositionHandler(pair, address(factory), token0, token1);
        for (uint256 i; i < 3; i++) {
            _track(handler.baseTick() - 1 + int16(uint16(i)));
        }
        targetContract(address(handler));
    }

    function test_positionHandler_batchDoorsLandAndPayWhatTheyReport() public virtual {
        for (uint256 i; i < 12; i++) {
            handler.placeBatch(uint8(i), uint256(keccak256(abi.encode("place", i))), uint8(i));
            if (i % 3 == 2) handler.swap(i % 2 == 0, uint128(20_000e18 + i * 10_000e18));
            if (i % 2 == 1) handler.exitBatch(uint8(i), uint256(keccak256(abi.encode("exit", i))), uint8(i));
        }
        assertGt(handler.placeBatchesLanded(), 0, "no placeOrders batch landed");
        assertGt(handler.exitBatchesLanded(), 0, "no exitOrders batch landed");
        assertTrue(handler.exitsClean(), "a batch exit paid other tokens than its events report");
        assertTrue(handler.lastRedeemersClean(), "a batch close left value after the cell's last redeemer");
        assertTrue(handler.closesKeepThePotNormPerShare(), "a batch close lowered the stayers' pot norm per share");
        _ok("batch");
    }

    function test_positionHandler_transfersLandAndMoveSharesOnly() public virtual {
        for (uint256 i; i < 12; i++) {
            handler.deposit(uint8(i), uint8(i), uint128(5000e18 + i * 1e18), uint128(3000e18 + i * 1e18));
            if (i % 3 == 2) handler.fill(i % 2 == 0, uint8(i), uint128(1000e18 + i * 100e18));
            handler.transfer(uint8(i), uint8(i / 2), uint8(i), uint256(keccak256(abi.encode("transfer", i))));
            if (i % 4 == 3) handler.close(uint8(i + 1), uint8(i), 0.4e18);
        }
        assertGt(handler.transfers(), 0, "no transfer landed");
        assertTrue(handler.transfersMoveSharesOnly(), "a transfer moved more than its shares, or touched the cell");
        _ok("transfers");
    }

    function _sumOutputOwed(bool gridIsToken0) internal view returns (uint256 sum_) {
        for (uint256 i; i < 3; i++) {
            int24 tick = cellTicks[i];
            uint232 deadVer = _views().getExecTickVersionDead(tick, gridIsToken0);
            for (uint232 v; v <= deadVer; v++) {
                sum_ += gridIsToken0
                    ? pair.getExecBucketDead0AtVersion(tick, v).outputOwed
                    : pair.getExecBucketDead1AtVersion(tick, v).outputOwed;
            }
            uint232 lentVer = _views().getExecTickVersion(tick, gridIsToken0);
            for (uint232 v; v <= lentVer; v++) {
                sum_ += gridIsToken0
                    ? pair.getExecBucket0AtVersion(tick, v).outputOwed
                    : pair.getExecBucket1AtVersion(tick, v).outputOwed;
            }
        }
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_positionsSumToTheSupply_andTheLedgerStaysWhole() public {
        _ok("invariant");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_potsStayInTheirDomain() public view {
        (uint128 min0, uint128 min1) = _views().getMinTokenAmounts();
        for (uint256 i; i < cellTicks.length; i++) {
            ExecBucket memory d0 = _dead(true, cellTicks[i]);
            ExecBucket memory d1 = _dead(false, cellTicks[i]);
            assertTrue(d0.potNorm == 0 || d0.potNorm >= min0, "a token0 pot under the floor");
            assertTrue(d1.potNorm == 0 || d1.potNorm >= min1, "a token1 pot under the floor");
            assertTrue(d0.potNorm == 0 || ExecMath._bucketResting(d0.potNorm, d0.remainingFactor) != 0, "pot0 sliver");
            assertTrue(d1.potNorm == 0 || ExecMath._bucketResting(d1.potNorm, d1.remainingFactor) != 0, "pot1 sliver");
        }
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_fillClaimsOwedEqualsTheSumOfThePots() public view {
        assertEq(pair.ledger0().fillClaimsOwed, _sumOutputOwed(false), "token0 fillClaimsOwed != sum outputOwed");
        assertEq(pair.ledger1().fillClaimsOwed, _sumOutputOwed(true), "token1 fillClaimsOwed != sum outputOwed");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_roundTripsGainNothing() public view {
        assertTrue(handler.roundTripsClean(), "a deposit-then-redeem paid out more than it pulled");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_joinsNeverDiluteTheHolders() public view {
        assertTrue(handler.joinsClean(), "a join shrank another holder's redemption beyond its reading's floors");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_closesNeverLowerThePotNormPerShare() public view {
        assertTrue(handler.closesKeepThePotNormPerShare(), "a close lowered the stayers' pot norm per share");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_theLastRedeemerEmptiesTheCell() public view {
        assertTrue(handler.lastRedeemersClean(), "a cell kept value after its last redeemer");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_closesPayWhatTheyReport() public view {
        assertTrue(handler.exitsClean(), "a close moved other tokens than it reported");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_transfersMoveSharesOnly() public view {
        assertTrue(handler.transfersMoveSharesOnly(), "a transfer moved more than its shares, or touched the cell");
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
contract UniPoolPairLiquidityPositionInvariantsTest is UniPoolPairLiquidityPositionInvariantsBase {
    function test_positionHandler_acceptsALentPlacementRefusedOverAParkedLiquidation() public {
        for (uint256 i; i < 31; i++) {
            handler.borrow(67_836_839_095_441);
        }
        handler.borrow(2971);
        handler.borrow(19_873);
        handler.swap(false, 16_640_581_738_049_130_746);
        handler.borrow(23_543);
        for (uint256 i; i < 8; i++) {
            handler.swap(false, 16_640_581_738_049_130_746);
        }
        handler.borrow(19_138_081_729_785_077_990_833_010_625_190);
        for (uint256 i; i < 7; i++) {
            handler.swap(false, 16_640_581_738_049_130_746);
        }
        handler.warp(85_654);
        handler.placePlain(69, true, 24, 2004, true);
        assertEq(handler.parkedRefusals(), 1, "the lent placement did not meet the parked fence");
        _ok("a lent placement refused over a parked liquidation");
    }

    function test_ok_aBookClearedByAPassThenABorrowInItsBlock_reachesTheRoundedTermsFloorAndNoFurther() public {
        for (uint256 i; i < 4; i++) {
            _loanThenCrash(3500e18 + 10_241, 400_000e18 + 10_242, 180_629);
        }
        _swapToken0Out(40_000e18);
        _loanThenCrash(3500e18 + 38, 400_000e18 + 39, 173_001);
        _swapToken0Out(1000e18 + 2);
        _loanThenCrash(3500e18 + 2_063_769_705, 400_000e18 + 2_063_769_706, 143_224);
        _openToken1Loan(borrower, 3500e18 + 405_891_882_787_090_981, 2);
        _crashToken0In(599_000e18 + 64);
        vm.warp(vm.getBlockTimestamp() + 222_023);
        assertEq(pair.ledger1().totalBorrowed, 7000e18 + 405_891_884_850_860_686, "two loans are due");

        _openToken1Loan(borrower, 3500e18 + 101, 2);
        assertEq(pair.ledger1().totalBorrowed, 3500e18 + 101, "the pass cleared the book before the new loan");
        assertGt(pair.ledger1().interestCutFraction, 0, "the new book starts with the old carry");
        (int256 ownerless,) = _views().getRoundingSurplus(false);
        assertEq(ownerless, -2, "the value's fraction and the carry stand alone before any interest");
        _ok("a cleared book and a borrow in its block");

        vm.warp(vm.getBlockTimestamp() + 108_931);
        pair.updateState();
        (ownerless,) = _views().getRoundingSurplus(false);
        assertEq(ownerless, -4, "the receivable, the value and the carry round over what the pass left");
        assertEq(_roundedTermsFloor(false), -4, "the floor counts those terms and no more");
        assertEq(pair.ledger1().totalSupplyShares, pair.ledger1().reserveShares, "no other shares on the side");
        _ok("the new book's first interest");
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _loanThenCrash(uint128 borrowed, uint128 token0In, uint256 untouched) internal {
        _openToken1Loan(borrower, borrowed, 2);
        _crashToken0In(token0In);
        vm.warp(vm.getBlockTimestamp() + untouched);
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
contract UniPoolPairLiquidityPositionInvariantsCeilingCurveTest is UniPoolPairLiquidityPositionInvariantsBase {
    function test_positionHandler_acceptsASwapRefusedByTheSpreadGuard() public {
        _swapsLeaveTheSpotUnderTheLaggedAnchor();
        handler.swap(true, 3313);
        assertEq(handler.spreadRefusals(), 1, "the swap did not meet the spread guard");
        _ok("a swap refused by the spread guard");
    }

    function test_positionHandler_acceptsAFillRefusedByTheSpreadGuard() public {
        _swapsLeaveTheSpotUnderTheLaggedAnchor();
        vm.prank(address(factory));
        pair.setSwapPriceToleranceBps(500);
        handler.fill(true, 1, 1000e18);
        assertEq(handler.spreadRefusals(), 1, "the fill did not meet the spread guard");
        _ok("a fill refused by the spread guard");
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }

    function _swapsLeaveTheSpotUnderTheLaggedAnchor() internal {
        handler.placeBatch(2, 242_761_520_398_071_812_611_095_998_628_314_261_279_200_669_502_894_508_684, 222);
        handler.deposit(12, 251, 60_889_194_145, 123_879_650_817_978_278_422_676_539);
        handler.deposit(195, 216, 11_287, 12_432_382);
        handler.swap(false, 883_061_733_393);
        handler.swap(false, 17_048);
        handler.warp(4);
        handler.swap(true, 3313);
        handler.swap(true, 3313);
        handler.swap(false, 50_001);
        for (uint256 i; i < 3; i++) {
            handler.swap(true, 3313);
        }
        handler.swap(false, 4_622_721_258_152_280_171_872_407_575_344_443_012);
        handler.swap(true, 3313);
        assertEq(handler.spreadRefusals(), 0, "the guard refused before the spot stood under the anchor");
    }
}
