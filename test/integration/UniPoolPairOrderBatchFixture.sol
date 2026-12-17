// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { FillTickParams, OrderExit, OrderPlacement } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairLoanBatchFixture } from "./UniPoolPairLoanBatchFixture.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairOrderBatchFixture is UniPoolPairLoanBatchFixture, BackingSurplusOracle {
    uint256 internal constant ORDER = 1 << 254;
    uint256 internal constant MAX_ORDERS = 10;
    uint256 internal constant RAY = 1e27;

    struct Grid {
        uint256 firstId;
        uint256 count;
        bytes[] batches;
        bool[] lent;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = UniPoolPairFillHarness(address(pair));
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? token0 : token1));
    }

    function _spotTickNow() internal view returns (int24 tick_) {
        tick_ = pair.calcTickAtPrice(_spotWad(), RAY, RAY, false);
    }

    function _levelTick(uint256 i, int24 spot) internal pure returns (int24 tick_) {
        int24 step = int24(int256(2 + i / 2));
        tick_ = i % 2 == 0 ? spot - step : spot + step;
    }

    function _lentSize(bool isToken0, int24 tick) internal view returns (uint128 size_) {
        (uint256 onTick, uint256 inRange) = pair.getAvailableLentOrder(tick, isToken0);
        uint256 room = (onTick < inRange ? onTick : inRange) / 4;
        uint256 unit = _unit(isToken0);
        size_ = uint128(room < unit ? room : unit);
        (uint128 min0, uint128 min1) = pair.getMinTokenAmounts();
        if (size_ < 4 * (isToken0 ? min0 : min1)) size_ = 0;
    }

    function _entries(uint256 n, uint256 lentMask) internal view returns (OrderPlacement[] memory entries_) {
        int24 spot = _spotTickNow();
        entries_ = new OrderPlacement[](n);
        for (uint256 i; i < n; ++i) {
            bool isToken0 = i % 2 == 0;
            int24 tick = _levelTick(i, spot);
            bool lent = (lentMask >> (i % 256)) & 1 == 1;
            uint128 amount = _unit(isToken0) * uint128(1 + i % 3);
            if (lent) {
                uint128 room = _lentSize(isToken0, tick);
                if (room == 0) lent = false;
                else amount = room;
            }
            entries_[i] = OrderPlacement({
                isLiquidity: false,
                inputIsToken0: isToken0,
                isLent: lent,
                tick: tick,
                inputAmount: amount,
                amount0Max: 0,
                amount1Max: 0,
                minShares: 0
            });
        }
    }

    function _place(address who, uint256 n, uint256 lentMask) internal returns (Grid memory g_) {
        OrderPlacement[] memory entries = _entries(n, lentMask);
        vm.recordLogs();
        vm.prank(who);
        (g_.firstId, g_.batches) = pair.placeOrders(entries, address(0));
        _ingest();
        OrderBook.keepAll(address(pair), g_.batches);
        g_.count = n;
        g_.lent = new bool[](n);
        for (uint256 i; i < n; ++i) {
            g_.lent[i] = entries[i].isLent;
        }
    }

    function _placeOne(address who, bool isToken0) internal returns (uint256 id_, bytes memory batch_) {
        int24 tick = _levelTick(isToken0 ? 0 : 1, _spotTickNow());
        uint128 amount = _unit(isToken0);
        vm.recordLogs();
        vm.prank(who);
        (id_,, batch_) = pair.placeOrder(isToken0, tick, amount, false, address(0));
        _ingest();
        OrderBook.keep(OrderBook.BOOK, address(pair), batch_);
    }

    function _ingest() internal {
        OrderBook.ingest(OrderBook.EVENTS, address(pair), vm.getRecordedLogs());
    }

    function _detail(uint256 id) internal view returns (bytes memory batch_) {
        batch_ = OrderBook.batchOf(address(pair), id);
    }

    function _cancel(address who, uint256 id, uint256 amountOut) internal returns (bytes memory batch_) {
        vm.recordLogs();
        vm.prank(who);
        (, batch_) = pair.cancelOrder(id, amountOut, false, address(0), _detail(id));
        _ingest();
        OrderBook.keep(OrderBook.BOOK, address(pair), batch_);
    }

    function _collect(address who, uint256 id) internal returns (bytes memory batch_) {
        vm.recordLogs();
        vm.prank(who);
        (,, batch_) = pair.collectOrder(id, address(0), _detail(id));
        _ingest();
        OrderBook.keep(OrderBook.BOOK, address(pair), batch_);
    }

    function _transfer(address who, uint256 id, address to)
        internal
        returns (bytes memory batch_, bytes memory moved_)
    {
        vm.recordLogs();
        vm.prank(who);
        (batch_, moved_) = pair.transferOrder(id, to, "", _detail(id));
        _ingest();
        OrderBook.keep(OrderBook.BOOK, address(pair), batch_);
        OrderBook.keep(OrderBook.BOOK, address(pair), moved_);
    }

    function _exitAll(address who, Grid memory g) internal {
        uint256 n;
        for (uint256 i; i < g.count; ++i) {
            if (OrderBook.getOrder(pair, g.firstId + i).owner == who) ++n;
        }
        OrderExit[] memory exits = new OrderExit[](n);
        n = 0;
        for (uint256 i; i < g.count; ++i) {
            if (OrderBook.getOrder(pair, g.firstId + i).owner != who) continue;
            exits[n++] = OrderExit({
                kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
                orderId: g.firstId + i,
                amount: 0,
                requireCash: false,
                tick: 0
            });
        }
        if (n == 0) return;
        bytes[] memory batches = OrderBook.batchesFor(address(pair), exits);
        vm.recordLogs();
        vm.prank(who);
        OrderBook.keepAll(address(pair), pair.exitOrders(exits, address(0), batches));
        _ingest();
    }

    function _fillLevel(Grid memory g, uint256 i, uint256 shareBps) internal {
        bool isToken0Out = i % 2 == 0;
        int24 tick = OrderBook.getOrder(pair, g.firstId + i).tick;
        (, uint128 used) = pair.quoteFillTick(isToken0Out, tick, type(uint128).max / 4);
        vm.recordLogs();
        vm.prank(taker);
        pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out,
                tick: tick,
                amountIn: uint128(uint256(used) * shareBps / 10_000),
                amountOut: 0,
                to: taker
            })
        );
        _ingest();
    }

    function _record(uint256 key) internal view returns (bytes32 record_) {
        record_ = pair.getOrderBatch(key);
    }

    function _assertRecordOf(uint256 id, string memory label) internal view {
        uint256 key = OrderBook.keyOf(OrderBook.BOOK, address(pair), id);
        bytes memory held = OrderBook.batchAt(OrderBook.BOOK, address(pair), key);
        bytes memory rebuilt = OrderBook.batchAt(OrderBook.EVENTS, address(pair), key);
        assertEq(keccak256(rebuilt), keccak256(held), string.concat(label, ": the events rebuild the detail"));
        if (_hasOpen(held)) {
            assertEq(_record(key), keccak256(held), string.concat(label, ": the record hashes the detail"));
        } else {
            assertEq(_record(key), bytes32(0), string.concat(label, ": a record with no open order is deleted"));
        }
    }

    function _assertGrid(Grid memory g, string memory label) internal {
        for (uint256 i; i < g.count; ++i) {
            _assertRecordOf(g.firstId + i, label);
        }
        _check(label);
    }

    function _hasOpen(bytes memory batch) internal pure returns (bool open_) {
        for (uint256 i; i < _count(batch); ++i) {
            if (uint128(_word(batch, 3 + 3 * i)) != 0) return true;
        }
    }
}
