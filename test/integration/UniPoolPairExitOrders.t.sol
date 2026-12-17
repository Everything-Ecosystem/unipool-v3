// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";

import { Action, Delegation, OrderExit, OrderPlacement } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import {
    UniPoolPairExitOrdersHarness,
    deployUniPoolPairExitOrdersHarness
} from "../harness/UniPoolPairExitOrdersHarness.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairExitOrdersTest is UniPoolPairFillFixture, BackingSurplusOracle {
    uint256 internal constant SIGNER_PK = 0x5161E;
    uint256 internal constant ENTRIES = 6;

    uint8 internal constant CANCEL = uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER);
    uint8 internal constant COLLECT = uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER);
    uint8 internal constant CLOSE = uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY);
    uint8 internal constant TRANSFER = uint8(IUniPoolPairCore.ActionKind.TRANSFER_ORDER);

    address internal signer;
    address internal recipient = address(0x5EC1);
    address internal executor = address(0x5EED);

    struct Run {
        bool ok;
        bytes32 state;
        bytes32 events;
    }

    struct Book {
        uint256[] ids;
        int24[] ticks;
        bool[] isCell;
    }

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairExitOrdersHarness()));
        signer = vm.addr(SIGNER_PK);
        factory.setMakerFees(100_000, 900_000, _pairs());
        _fund(maker);
        _fund(signer);
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _pairs() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = IUniPoolPair(address(pair));
    }

    function _views() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _fund(address who) internal {
        token0.mint(who, 100_000_000e18);
        token1.mint(who, 100_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _expectPaused(uint64 flag) internal {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag));
    }

    function _order(bool isToken0, int24 tick, uint128 amount, bool isLent)
        internal
        pure
        returns (OrderPlacement memory p_)
    {
        p_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: isToken0,
            isLent: isLent,
            tick: tick,
            inputAmount: amount,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }

    function _deposit(bool isToken0, int24 tick, uint128 amount) internal pure returns (OrderPlacement memory p_) {
        p_ = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: isToken0 ? amount : 0,
            amount1Max: isToken0 ? 0 : amount,
            minShares: 0
        });
    }

    function _orderExit(Book memory b, uint256 k, uint8 kind, uint256 amount, bool requireCash)
        internal
        pure
        returns (OrderExit memory e_)
    {
        e_ = OrderExit({ kind: kind, orderId: b.ids[k], amount: amount, requireCash: requireCash, tick: 0 });
    }

    function _closeExit(Book memory b, uint256 k, uint256 fractionWad) internal pure returns (OrderExit memory e_) {
        e_ = OrderExit({ kind: CLOSE, orderId: 0, amount: fractionWad, requireCash: false, tick: b.ticks[k] });
    }

    function _bookFor(address who) internal returns (Book memory b_) {
        int24 st = _spotTick();
        OrderPlacement[] memory entries = new OrderPlacement[](ENTRIES);
        entries[0] = _order(true, st, 150_000e18, false);
        entries[1] = _deposit(true, st - 1, 60_000e18);
        entries[2] = _order(true, st - 3, 20_000e18, false);
        entries[3] = _order(true, st - 4, 20_000e18, true);
        entries[4] = _deposit(false, st + 2, 30_000e18);
        entries[5] = _order(false, st + 4, 40_000e18, false);
        vm.prank(who);
        uint256 id = pair.placeOrdersTracked(entries, address(0));
        b_.ids = new uint256[](ENTRIES);
        b_.ticks = new int24[](ENTRIES);
        b_.isCell = new bool[](ENTRIES);
        for (uint256 k; k < ENTRIES; ++k) {
            b_.ticks[k] = entries[k].tick;
            b_.isCell[k] = entries[k].isLiquidity;
            if (b_.isCell[k]) continue;
            b_.ids[k] = id++;
        }
        _swapToken0Out(200_000e18);
    }

    function _mixedExits(Book memory b) internal pure returns (OrderExit[] memory exits_) {
        exits_ = new OrderExit[](6);
        exits_[0] = _orderExit(b, 5, CANCEL, 15_000e18, false);
        exits_[1] = _closeExit(b, 4, 0.5e18);
        exits_[2] = _orderExit(b, 3, CANCEL, 0, false);
        exits_[3] = _orderExit(b, 2, CANCEL, 0, false);
        exits_[4] = _closeExit(b, 1, 1e18);
        exits_[5] = _orderExit(b, 0, COLLECT, 0, false);
    }

    function _without(OrderExit[] memory exits, uint8 kind) internal pure returns (OrderExit[] memory kept_) {
        uint256 n;
        for (uint256 i; i < exits.length; ++i) {
            if (exits[i].kind != kind) ++n;
        }
        kept_ = new OrderExit[](n);
        n = 0;
        for (uint256 i; i < exits.length; ++i) {
            if (exits[i].kind != kind) kept_[n++] = exits[i];
        }
    }

    function _runSingle(OrderExit memory e, address who, address to) internal returns (bool ok_) {
        bytes memory data;
        if (e.kind == CANCEL) {
            data = abi.encodeCall(
                IUniPoolPairCore.cancelOrder,
                (e.orderId, e.amount, e.requireCash, to, OrderBook.batchOf(address(pair), e.orderId))
            );
        } else if (e.kind == COLLECT) {
            data = abi.encodeCall(
                IUniPoolPairCore.collectOrder, (e.orderId, to, OrderBook.batchOf(address(pair), e.orderId))
            );
        } else {
            data = abi.encodeCall(IUniPoolPairCore.closeLiquidity, (e.tick, e.amount, to));
        }
        vm.prank(who);
        bytes memory ret;
        (ok_, ret) = address(pair).call(data);
        if (!ok_ || e.kind == CLOSE) return ok_;
        bytes memory batch;
        if (e.kind == CANCEL) (, batch) = abi.decode(ret, (uint256, bytes));
        else (,, batch) = abi.decode(ret, (uint256, uint256, bytes));
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
    }

    function _signedExits(OrderExit[] memory exits, address to, address exec, uint256 nonce)
        internal
        view
        returns (Delegation memory d_, bytes memory sig_)
    {
        d_ = Delegation({
            actions: new Action[](1),
            executor: exec,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        d_.actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS), data: abi.encode(exits, to) });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, _views().hashDelegation(signer, d_));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _expectDelegatedNotFound(uint8 kind, bytes memory data) internal {
        Delegation memory d = Delegation({
            actions: new Action[](1),
            executor: executor,
            nonce: 11,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        d.actions[0] = Action({ kind: kind, data: data });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, _views().hashDelegation(signer, d));
        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.executeFor(signer, d, abi.encodePacked(r, s, v));
    }

    function _expectEveryDoorNotFound(uint256 orderId) internal {
        OrderExit[] memory exits = new OrderExit[](1);
        vm.startPrank(signer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(orderId, 0, false, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(orderId, 1000e18 + 3, false, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.collectOrder(orderId, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.transferOrder(orderId, recipient, "");
        exits[0] = OrderExit({ kind: CANCEL, orderId: orderId, amount: 0, requireCash: false, tick: 0 });
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.exitOrders(exits, address(0));
        exits[0].kind = COLLECT;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.exitOrders(exits, address(0));
        vm.stopPrank();
        _expectDelegatedNotFound(CANCEL, abi.encode(orderId, uint256(0), false, address(0)));
        _expectDelegatedNotFound(COLLECT, abi.encode(orderId, address(0)));
        _expectDelegatedNotFound(TRANSFER, abi.encode(orderId, recipient, bytes("")));
    }

    function _isSync(bytes32 topic) internal pure returns (bool) {
        return topic == IUniPoolPairCore.ReserveSync.selector || topic == IUniPoolPairCore.OracleSync.selector
            || topic == IUniPoolPairCore.AccrualSync.selector || topic == IUniPoolPairCore.FeeSync.selector
            || topic == IUniPoolPairCore.DebtSync.selector || topic == IUniPoolPairCore.SharesSync.selector;
    }

    function _isCloseEvent(bytes32 topic) internal pure returns (bool) {
        return topic == IUniPoolPairCore.LiquidityRedeemed.selector
            || topic == IUniPoolPairCore.ExecBucketUpdated.selector
            || topic == IUniPoolPairCore.ExecBucketPotUpdated.selector;
    }

    function _isPairPayment(Vm.Log memory log) internal view returns (bool) {
        return log.topics.length == 3 && log.topics[0] == IERC20.Transfer.selector
            && log.topics[1] == bytes32(uint256(uint160(address(pair))))
            && (log.emitter == address(token0) || log.emitter == address(token1));
    }

    function _flushPaid(bytes32 h, uint256[2] memory paid, bytes32 payee) internal view returns (bytes32 h_) {
        h_ = h;
        bytes32[] memory topics = new bytes32[](3);
        (topics[0], topics[1], topics[2]) = (IERC20.Transfer.selector, bytes32(uint256(uint160(address(pair)))), payee);
        for (uint256 k; k < 2; ++k) {
            if (paid[k] == 0) continue;
            h_ = keccak256(abi.encode(h_, k == 0 ? address(token0) : address(token1), topics, abi.encode(paid[k])));
            paid[k] = 0;
        }
    }

    function _events(Vm.Log[] memory logs) internal view returns (bytes32 h_) {
        uint256[2] memory paid;
        bytes32 payee;
        bool afterClose;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || _isSync(logs[i].topics[0])) continue;
            if (afterClose && _isPairPayment(logs[i])) {
                paid[logs[i].emitter == address(token0) ? 0 : 1] += abi.decode(logs[i].data, (uint256));
                payee = logs[i].topics[2];
                continue;
            }
            afterClose = _isCloseEvent(logs[i].topics[0]);
            if (!afterClose) h_ = _flushPaid(h_, paid, payee);
            h_ = keccak256(abi.encode(h_, logs[i].emitter, logs[i].topics, logs[i].data));
        }
        h_ = _flushPaid(h_, paid, payee);
    }

    function _pairPayments(Vm.Log[] memory logs, address token) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == token && _isPairPayment(logs[i])) ++count_;
        }
    }

    function _tickState(int24 tick) internal view returns (bytes32 h_) {
        IUniPoolPair v = _views();
        h_ = keccak256(abi.encode(v.getExecBucket(tick, true), v.getExecBucket(tick, false)));
        h_ = keccak256(abi.encode(h_, v.getExecBucketDead(tick, true), v.getExecBucketDead(tick, false)));
        h_ = keccak256(abi.encode(h_, v.getFlipCell(tick)));
        UniPoolPairExitOrdersHarness harness = UniPoolPairExitOrdersHarness(address(pair));
        (uint256 top0, uint256 mid0, uint256 word0) = harness.execBitmapWordAt(true, tick);
        (uint256 top1, uint256 mid1, uint256 word1) = harness.execBitmapWordAt(false, tick);
        h_ = keccak256(abi.encode(h_, top0, mid0, word0, top1, mid1, word1));
    }

    function _supply(address who) internal view returns (bytes32 h_) {
        (uint128 raw0, uint128 shares0,) = _views().getSupplyPosition(who, true);
        (uint128 raw1, uint128 shares1,) = _views().getSupplyPosition(who, false);
        h_ = keccak256(abi.encode(raw0, shares0, raw1, shares1));
    }

    function _balances(address who) internal view returns (bytes32 h_) {
        h_ = keccak256(abi.encode(token0.balanceOf(who), token1.balanceOf(who)));
    }

    function _state(Book memory b, address who, address to) internal view returns (bytes32 h_) {
        IUniPoolPair v = _views();
        h_ = keccak256(abi.encode(pair.ledger0(), pair.ledger1(), v.getNextOrderId()));
        for (uint256 k; k < b.ticks.length; ++k) {
            bytes memory held =
                b.isCell[k] ? abi.encode(v.getLiquidityPosition(who, b.ticks[k])) : abi.encode(v.getOrder(b.ids[k]));
            h_ = keccak256(abi.encode(h_, held, _tickState(b.ticks[k])));
        }
        h_ = keccak256(abi.encode(h_, _supply(who), _supply(to)));
        h_ = keccak256(abi.encode(h_, _balances(address(pair)), _balances(who), _balances(to)));
    }

    function _runBatch(Book memory b, OrderExit[] memory exits, address who, address to)
        internal
        returns (Run memory r_)
    {
        bytes[] memory batches = OrderBook.batchesFor(address(pair), exits);
        vm.recordLogs();
        vm.prank(who);
        bytes memory ret;
        (r_.ok, ret) = address(pair).call(abi.encodeCall(IUniPoolPairCore.exitOrders, (exits, to, batches)));
        r_.events = _events(vm.getRecordedLogs());
        if (r_.ok) OrderBook.keepAll(address(pair), abi.decode(ret, (bytes[])));
        if (r_.ok) r_.state = _state(b, who, to);
    }

    function _runSingles(Book memory b, OrderExit[] memory exits, address who, address to)
        internal
        returns (Run memory r_)
    {
        vm.recordLogs();
        r_.ok = true;
        for (uint256 i; i < exits.length; ++i) {
            if (!_runSingle(exits[i], who, to)) {
                r_.ok = false;
                break;
            }
        }
        r_.events = _events(vm.getRecordedLogs());
        if (r_.ok) r_.state = _state(b, who, to);
    }

    function _assertBatchEqualsSingles(Book memory b, OrderExit[] memory exits, address who, address to)
        internal
        returns (bool ok_)
    {
        uint256 snapshot = vm.snapshotState();
        Run memory batch = _runBatch(b, exits, who, to);
        if (batch.ok) _check("after the exit batch");
        vm.revertToState(snapshot);
        Run memory singles = _runSingles(b, exits, who, to);
        assertEq(batch.ok, singles.ok, "the batch lands exactly when every single exit does");
        if (batch.ok) {
            assertEq(batch.state, singles.state, "same orders, buckets, cells, positions, lists and balances");
            assertEq(batch.events, singles.events, "same events, transfers included, in the same order");
        }
        vm.revertToState(snapshot);
        if (batch.ok) _runBatch(b, exits, who, to);
        ok_ = batch.ok;
    }

    function test_exitOrders_mixedExitsEqualTheSameSinglesInOneBlock() public {
        Book memory b = _bookFor(maker);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 12);
        assertTrue(_assertBatchEqualsSingles(b, _mixedExits(b), maker, address(0)));
        _check("after the mixed exits");
    }

    function test_exitOrders_namedRecipientTakesEveryLegAsTheSinglesPayIt() public {
        Book memory b = _bookFor(maker);
        bytes32 makerBalances = _balances(maker);
        bytes32 makerSupply = _supply(maker);
        assertTrue(_assertBatchEqualsSingles(b, _mixedExits(b), maker, recipient));
        assertEq(_balances(maker), makerBalances, "no leg paid the maker");
        assertEq(_supply(maker), makerSupply, "no leg re-homed onto the maker");
        assertGt(token0.balanceOf(recipient) + token1.balanceOf(recipient), 0, "the recipient was paid");
    }

    function test_exitOrders_withOpenLoansEqualsTheSameSingles() public {
        _openToken1Loan(borrower, 5000e18, 6);
        _openToken1Loan(borrower, 4000e18, 9);
        Book memory b = _bookFor(maker);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(_assertBatchEqualsSingles(b, _mixedExits(b), maker, address(0)));
    }

    function test_exitOrders_whenTheFirstPreambleLiquidatesTheLastLoanEqualsTheSingles() public {
        _openToken1Loan(borrower, 5000e18, 6);
        Book memory b = _bookFor(maker);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 1);
        OrderExit[] memory exits = new OrderExit[](3);
        exits[0] = _orderExit(b, 3, CANCEL, 0, false);
        exits[1] = _orderExit(b, 2, CANCEL, 0, false);
        exits[2] = _closeExit(b, 1, 1e18);
        assertTrue(_assertBatchEqualsSingles(b, exits, maker, address(0)));
        assertEq(_views().getInterestMultiplier1(), RAY, "the reset the later exits forced has landed");
    }

    function test_exitOrders_emptiesTheWholeBook() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = new OrderExit[](ENTRIES);
        for (uint256 i; i < ENTRIES; ++i) {
            uint256 k = ENTRIES - 1 - i;
            exits[i] = b.isCell[k] ? _closeExit(b, k, 1e18) : _orderExit(b, k, CANCEL, 0, false);
        }
        vm.prank(maker);
        pair.exitOrders(exits, address(0));
        for (uint256 k; k < ENTRIES; ++k) {
            if (b.isCell[k]) {
                assertEq(_views().getLiquidityPosition(maker, b.ticks[k]).shares, 0, "every position was closed");
            } else {
                assertEq(_views().getOrder(b.ids[k]).owner, address(0), "every order left the book");
            }
        }
        _check("after a whole exit");
    }

    function test_exitOrders_exitsNameTheirOrdersByIdInAnyOrder() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = new OrderExit[](3);
        exits[0] = _orderExit(b, 2, CANCEL, 0, false);
        exits[1] = _orderExit(b, 5, CANCEL, 15_000e18, false);
        exits[2] = _orderExit(b, 3, CANCEL, 0, false);
        assertTrue(_assertBatchEqualsSingles(b, exits, maker, address(0)));
        assertEq(_views().getOrder(b.ids[2]).owner, address(0), "the first whole cancel pruned its order");
        assertEq(_views().getOrder(b.ids[3]).owner, address(0), "the second whole cancel pruned its order");
        assertEq(_views().getOrder(b.ids[5]).owner, maker, "the sliced order rests");
    }

    function test_exitOrders_anOrderExitedTwiceRevertsTheBatch() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = new OrderExit[](2);
        exits[0] = _orderExit(b, 2, CANCEL, 0, false);
        exits[1] = _orderExit(b, 2, CANCEL, 0, false);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.exitOrders(exits, address(0));
        assertEq(_views().getOrder(b.ids[2]).owner, maker, "the first exit was undone with the batch");
        assertFalse(_assertBatchEqualsSingles(b, exits, maker, address(0)));
    }

    function test_exitOrders_someoneElsesOrderOrPositionReverts() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = _orderExit(b, 2, CANCEL, 0, false);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.exitOrders(exits, address(0));
        exits[0] = _closeExit(b, 1, 1e18);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.exitOrders(exits, address(0));
    }

    function test_exitOrders_anOrderTheActorDoesNotHoldRevertsAtEveryDoor() public {
        Book memory b = _bookFor(maker);
        vm.startPrank(signer);
        (uint256 pruned,) = pair.placeOrderTracked(true, _spotTick() - 6, 20_000e18 + 17, false, address(0));
        pair.cancelOrder(pruned, 0, false, address(0));
        vm.stopPrank();
        assertEq(_views().getOrder(pruned).owner, address(0), "the whole cancel pruned the signer's order");
        bytes32 before = _state(b, maker, signer);
        _expectEveryDoorNotFound(b.ids[2]);
        _expectEveryDoorNotFound(pruned);
        _expectEveryDoorNotFound(_views().getNextOrderId());
        assertEq(_state(b, maker, signer), before, "no refused exit moved an order, a ledger or a balance");
        assertEq(_views().getOrder(b.ids[2]).owner, maker, "the maker's order is still the maker's");
        _check("after the refused exits");
    }

    function test_exitOrders_closeAtAnOrdersTickHoldsNoPositionAndReverts() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = _closeExit(b, 2, 1e18);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector);
        pair.exitOrders(exits, address(0));
    }

    function test_exitOrders_zeroOrOversizedFractionReverts() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = _closeExit(b, 1, 0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.exitOrders(exits, address(0));
        exits[0].amount = 1e18 + 1;
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.exitOrders(exits, address(0));
    }

    function test_exitOrders_aNestedBatchKindReverts() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = _orderExit(b, 0, uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS), 0, false);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidActionKind.selector);
        pair.exitOrders(exits, address(0));
    }

    function testFuzz_exitOrders_anyOtherKindReverts(uint8 kind) public {
        vm.assume(kind != CANCEL && kind != COLLECT && kind != CLOSE);
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = OrderExit({ kind: kind, orderId: 0, amount: 1, requireCash: false, tick: 0 });
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidActionKind.selector);
        pair.exitOrders(exits, address(0));
    }

    function test_exitOrders_revertsOnAnEmptyBatch() public {
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.exitOrders(new OrderExit[](0), address(0));
    }

    function test_exitOrders_eachExitChecksItsOwnDoorBit() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = _mixedExits(b);
        uint8[3] memory kinds = [CANCEL, COLLECT, CLOSE];
        uint64[3] memory flags =
            [Constants.PAUSE_CANCEL_ORDER, Constants.PAUSE_COLLECT_ORDER, Constants.PAUSE_CLOSE_LIQUIDITY];
        for (uint256 i; i < kinds.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            factory.pause(flags[i], _pairs());
            vm.prank(maker);
            _expectPaused(flags[i]);
            pair.exitOrders(exits, address(0));
            assertTrue(_assertBatchEqualsSingles(b, _without(exits, kinds[i]), maker, address(0)));
            vm.revertToState(snapshot);
        }
    }

    function test_exitOrders_batchBitPausesTheBatchOnly() public {
        Book memory b = _bookFor(maker);
        OrderExit[] memory exits = _mixedExits(b);
        factory.pause(Constants.PAUSE_EXIT_ORDERS, _pairs());
        vm.prank(maker);
        _expectPaused(Constants.PAUSE_EXIT_ORDERS);
        pair.exitOrders(exits, address(0));
        assertTrue(_runSingles(b, exits, maker, address(0)).ok, "every single door stays open");
    }

    function test_exitOrders_viaASignedDelegationEqualsTheDirectBatch() public {
        Book memory b = _bookFor(signer);
        OrderExit[] memory exits = _mixedExits(b);
        uint256 snapshot = vm.snapshotState();
        vm.prank(signer);
        pair.exitOrders(exits, recipient);
        bytes32 direct = _state(b, signer, recipient);
        vm.revertToState(snapshot);

        (Delegation memory d, bytes memory sig) = _signedExits(exits, recipient, executor, 7);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        assertEq(_state(b, signer, recipient), direct, "the delegated batch is the signer's own batch");
    }

    function test_exitOrders_delegatedZeroRecipientPaysTheSignerNeverTheExecutor() public {
        Book memory b = _bookFor(signer);
        OrderExit[] memory exits = _mixedExits(b);
        uint256 snapshot = vm.snapshotState();
        vm.prank(signer);
        pair.exitOrders(exits, address(0));
        bytes32 direct = _state(b, signer, executor);
        vm.revertToState(snapshot);

        (Delegation memory d, bytes memory sig) = _signedExits(exits, address(0), executor, 9);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        assertEq(_state(b, signer, executor), direct, "the unnamed recipient is the signer, never the executor");
    }

    function test_exitOrders_unpinnedDelegationPaysOnlyItsSigner() public {
        Book memory b = _bookFor(signer);
        OrderExit[] memory exits = _mixedExits(b);
        (Delegation memory d, bytes memory sig) = _signedExits(exits, recipient, address(0), 8);
        vm.prank(executor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        pair.executeFor(signer, d, sig);

        uint256 snapshot = vm.snapshotState();
        vm.prank(signer);
        pair.exitOrders(exits, address(0));
        bytes32 direct = _state(b, signer, signer);
        vm.revertToState(snapshot);

        (d, sig) = _signedExits(exits, signer, address(0), 8);
        vm.prank(executor);
        pair.executeFor(signer, d, sig);
        assertEq(_state(b, signer, signer), direct, "an unpinned batch paying its signer is the signer's own batch");
    }

    function _cellsAndOrder(address who) internal returns (Book memory b_) {
        int24 st = _spotTick();
        OrderPlacement[] memory entries = new OrderPlacement[](4);
        for (uint256 k; k < 3; ++k) {
            entries[k] = _deposit(true, st - 2 - int24(int256(k)), 40_000e18);
        }
        entries[3] = _order(true, st - 6, 30_000e18, false);
        vm.prank(who);
        uint256 id = pair.placeOrdersTracked(entries, address(0));
        b_.ids = new uint256[](4);
        b_.ticks = new int24[](4);
        b_.isCell = new bool[](4);
        for (uint256 k; k < 4; ++k) {
            (b_.ticks[k], b_.isCell[k]) = (entries[k].tick, entries[k].isLiquidity);
        }
        b_.ids[3] = id;
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _closeRun(Book memory b, uint256 n) internal pure returns (OrderExit[] memory exits_) {
        exits_ = new OrderExit[](n);
        for (uint256 k; k < n; ++k) {
            exits_[k] = _closeExit(b, k, 1e18);
        }
    }

    function _token0Owed(Book memory b, uint256 closes) internal view returns (uint256 owed_) {
        for (uint256 k; k < closes; ++k) {
            (uint256 x0, uint256 x1) = _views().previewLiquidityClose(maker, b.ticks[k], 1e18);
            assertEq(x1, 0, "a token0 cell pays token0 alone");
            owed_ += x0;
        }
    }

    function _cutToken0BaseTo(uint256 base) internal {
        (uint256 orderBase,) = _views().getEscrowPayoutBase(true);
        deal(address(token0), address(pair), token0.balanceOf(address(pair)) - (orderBase - base));
        (orderBase,) = _views().getEscrowPayoutBase(true);
        assertEq(orderBase, base, "the cut leaves the token0 order payout base at the target");
    }

    function _assertRunEqualsSingles(Book memory b, OrderExit[] memory exits) internal returns (bool ok_) {
        uint256 snapshot = vm.snapshotState();
        Run memory batch = _runBatch(b, exits, maker, address(0));
        vm.revertToState(snapshot);
        Run memory singles = _runSingles(b, exits, maker, address(0));
        vm.revertToState(snapshot);
        assertEq(batch.ok, singles.ok, "the batch lands exactly when every single exit does");
        if (batch.ok) {
            assertEq(batch.state, singles.state, "same orders, buckets, cells, positions, lists and balances");
            assertEq(batch.events, singles.events, "same events, a run of closes paying its sum once per token");
        }
        ok_ = batch.ok;
    }

    function test_exitOrders_aRunOfClosesPaysOncePerTokenTheSumTheSinglesPay() public {
        Book memory b = _bookFor(maker);
        vm.roll(vm.getBlockNumber() + 1);
        OrderExit[] memory exits = new OrderExit[](3);
        exits[0] = _closeExit(b, 4, 0.5e18);
        exits[1] = _closeExit(b, 1, 1e18);
        exits[2] = _closeExit(b, 4, 1e18);
        (uint256 a0, uint256 a1) = _views().previewLiquidityClose(maker, b.ticks[1], 1e18);
        (uint256 c0, uint256 c1) = _views().previewLiquidityClose(maker, b.ticks[4], 1e18);
        assertGt(a0 + c0, 0, "the run owes token0");
        assertGt(a1 + c1, 0, "the run owes token1");
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(maker);
        pair.exitOrders(exits, address(0), new bytes[](0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_pairPayments(logs, address(token0)), 1, "the run pays its token0 once");
        assertEq(_pairPayments(logs, address(token1)), 1, "the run pays its token1 once");
        vm.revertToState(snapshot);
        assertTrue(_assertBatchEqualsSingles(b, exits, maker, address(0)));
    }

    function test_exitOrders_aRunOfClosesRefusesTheCloseTheBalanceTheEarlierClosesLeaveCannotPay() public {
        Book memory b = _cellsAndOrder(maker);
        _cutToken0BaseTo(_token0Owed(b, 2));
        OrderExit[] memory exits = _closeRun(b, 3);
        assertFalse(_assertRunEqualsSingles(b, exits), "the third close is short, as its single is");
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.exitOrders(exits, address(0), new bytes[](0));
    }

    function test_exitOrders_aRunOfClosesPaysEveryCloseTheBalanceCoversToTheUnit() public {
        Book memory b = _cellsAndOrder(maker);
        uint256 owed = _token0Owed(b, 2);
        uint256 snapshot = vm.snapshotState();
        _cutToken0BaseTo(owed);
        assertTrue(_assertRunEqualsSingles(b, _closeRun(b, 2)), "the base pays both closes to the unit");
        vm.revertToState(snapshot);
        _cutToken0BaseTo(owed - 1);
        assertFalse(_assertRunEqualsSingles(b, _closeRun(b, 2)), "one unit short refuses the second close");
    }

    function test_exitOrders_aRunOfClosesIsPaidBeforeTheOrderExitAfterIt() public {
        Book memory b = _cellsAndOrder(maker);
        uint256 owed = _token0Owed(b, 2);
        uint256 principal = _views().getOrderValue(b.ids[3]).principal;
        OrderExit[] memory exits = new OrderExit[](3);
        (exits[0], exits[1]) = (_closeExit(b, 0, 1e18), _closeExit(b, 1, 1e18));
        exits[2] = _orderExit(b, 3, CANCEL, 0, false);
        uint256 snapshot = vm.snapshotState();
        _cutToken0BaseTo(owed + principal);
        assertTrue(_assertRunEqualsSingles(b, exits), "the base pays the closes, then the cancel");
        vm.revertToState(snapshot);
        _cutToken0BaseTo(owed + principal - 1);
        assertFalse(_assertRunEqualsSingles(b, exits), "the cancel reads the balance the closes' payment left");
    }

    function test_exitOrders_aRunOfClosesPaysWhatItOwesBeforeTheRerunPreamble() public {
        _openToken1Loan(borrower, 5000e18, 6);
        Book memory b = _bookFor(maker);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 1);
        OrderExit[] memory exits = new OrderExit[](3);
        exits[0] = _closeExit(b, 1, 0.5e18);
        exits[1] = _closeExit(b, 4, 1e18);
        exits[2] = _closeExit(b, 1, 1e18);
        assertTrue(_assertBatchEqualsSingles(b, exits, maker, address(0)));
        assertEq(_views().getInterestMultiplier1(), RAY, "the reset the later closes forced has landed");
    }

    function testFuzz_exitOrders_equalsTheSameSinglesInOneBlock(uint256 seed) public {
        if (seed % 3 == 1) _openToken1Loan(borrower, 3000e18, 7);
        Book memory b = _bookFor(maker);
        if (seed % 2 == 0) _crashToken0In(uint128(bound(seed >> 4, 1e18, 150_000e18)));
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + bound(seed >> 12, 1, 3 days));
        uint256 n = bound(seed >> 24, 1, ENTRIES);
        OrderExit[] memory exits = new OrderExit[](n);
        for (uint256 i; i < n; ++i) {
            uint256 k = ENTRIES - 1 - i;
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            if (b.isCell[k]) {
                exits[i] = _closeExit(b, k, bound(r, 1, 1e18));
            } else if (r % 3 == 0) {
                exits[i] = _orderExit(b, k, COLLECT, 0, false);
            } else {
                uint256 amountOut = r % 3 == 1 ? 0 : bound(r >> 8, 1e18, 10_000e18);
                exits[i] = _orderExit(b, k, CANCEL, amountOut, (r >> 16) % 2 == 0);
            }
        }
        if (_assertBatchEqualsSingles(b, exits, maker, address(0))) _check("after a fuzzed exit batch");
    }
}
