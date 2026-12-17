// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    InterestParams,
    LoanParams,
    Order,
    OrderPlacedData,
    OrderPlacement,
    PairToken
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import {
    UniPoolPairPlaceOrdersHarness,
    deployUniPoolPairPlaceOrdersHarness
} from "../harness/UniPoolPairPlaceOrdersHarness.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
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

contract UniPoolPairPlaceOrdersTest is UniPoolPairFillFixture, BackingSurplusOracle {
    uint128 internal constant CELL_SEED = 10_000e18 + 123_456_789_123;
    uint128 internal constant CELL_FILL = 3000e18 + 7_777_777;

    address internal namedOwner = address(0x0E2);
    address internal cellHolder = address(0xCE11);

    struct Run {
        bool ok;
        bytes32 state;
        bytes32 events;
    }

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairPlaceOrdersHarness()));
        factory.setMakerFees(100_000, 900_000, _pairs());
        _fund(maker);
        _fund(cellHolder);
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
        p_ = _join(tick, isToken0 ? amount : 0, isToken0 ? 0 : amount, 0);
    }

    function _join(int24 tick, uint128 amount0Max, uint128 amount1Max, uint128 minShares)
        internal
        pure
        returns (OrderPlacement memory p_)
    {
        p_ = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: amount0Max,
            amount1Max: amount1Max,
            minShares: minShares
        });
    }

    function _range(int24 st, uint256 perSide, uint128 amount, bool asDeposits)
        internal
        pure
        returns (OrderPlacement[] memory entries_)
    {
        entries_ = new OrderPlacement[](2 * perSide);
        for (uint256 i; i < perSide; ++i) {
            int16 step = int16(int256(i));
            entries_[i] = asDeposits ? _deposit(true, st - step, amount) : _order(true, st - step, amount, false);
            entries_[perSide + i] = asDeposits
                ? _deposit(false, st + 1 + step, amount / 2)
                : _order(false, st + 1 + step, amount / 2, false);
        }
    }

    function _mixed(int24 st) internal pure returns (OrderPlacement[] memory entries_) {
        entries_ = new OrderPlacement[](9);
        entries_[0] = _order(true, st - 1, 10_000e18, false);
        entries_[1] = _deposit(true, st - 1, 7000e18);
        entries_[2] = _order(true, st - 2, 5000e18, true);
        entries_[3] = _deposit(false, st + 2, 3000e18);
        entries_[4] = _order(false, st + 2, 4000e18, false);
        entries_[5] = _order(false, st + 3, 2500e18, true);
        entries_[6] = _order(true, st - 1, 1000e18, false);
        entries_[7] = _deposit(false, st + 5, 6000e18);
        entries_[8] = _join(st - 1, 2000e18, 500e18, 0);
    }

    function _joinBatch(int24 st) internal pure returns (OrderPlacement[] memory entries_) {
        entries_ = new OrderPlacement[](4);
        entries_[0] = _join(st, 5000e18, 5000e18, 0);
        entries_[1] = _order(false, st + 2, 3000e18, false);
        entries_[2] = _deposit(true, st - 2, 4000e18);
        entries_[3] = _join(st - 2, 1000e18, 700e18, 0);
    }

    function _twoSidedCell(int24 tick) internal {
        vm.prank(cellHolder);
        pair.placeLiquidity(tick, CELL_SEED, 0, 0, address(0));
        token1.mint(taker, CELL_FILL);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: CELL_FILL, amountOut: 0, to: taker }));
        vm.stopPrank();
        (uint256 leg0, uint256 leg1) = _views().previewLiquidityClose(cellHolder, tick, 1e18);
        assertGt(leg0, 0, "the cell still rests token0");
        assertGt(leg1, 0, "the fill flipped token1 into the cell");
    }

    function _seedBacklogPastTheCap(uint256 extra) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        pair.updateState();
        IUniPoolPair v = _views();
        (uint256 r0, uint256 r1) = v.getReserves();
        int24 base = v.calcTickAtPrice(
            (r1 * WAD) / r0, v.getInterestMultiplier0(), v.previewYieldAccumulator(true), true
        ) + v.getTickBuffer();
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        for (uint256 i; i < Constants.PREAMBLE_LIQUIDATION_ITER + extra; ++i) {
            int24 tick = base + int24(int256(i + 1));
            uint256 amount = 2e15;
            if (i >= Constants.PREAMBLE_LIQUIDATION_ITER) {
                (uint256 onTick, uint256 inRange) = v.getAvailableBorrow(tick, true);
                amount = (onTick < inRange ? onTick : inRange) / 2;
            }
            pair.borrowTracked(
                BorrowParams({
                    isToken0: true,
                    loanParams: LoanParams({
                        amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
                    }),
                    owner: borrower,
                    to: borrower,
                    callbackData: ""
                })
            );
        }
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _without(OrderPlacement[] memory entries, bool isLiquidity)
        internal
        pure
        returns (OrderPlacement[] memory kept_)
    {
        uint256 n;
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].isLiquidity != isLiquidity) ++n;
        }
        kept_ = new OrderPlacement[](n);
        n = 0;
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].isLiquidity != isLiquidity) kept_[n++] = entries[i];
        }
    }

    function _orderCount(OrderPlacement[] memory entries) internal pure returns (uint256 n_) {
        for (uint256 i; i < entries.length; ++i) {
            if (!entries[i].isLiquidity) ++n_;
        }
    }

    function _maxima(OrderPlacement[] memory entries) internal pure returns (uint256 total0_, uint256 total1_) {
        for (uint256 i; i < entries.length; ++i) {
            OrderPlacement memory e = entries[i];
            if (e.isLiquidity) {
                total0_ += e.amount0Max;
                total1_ += e.amount1Max;
            } else if (e.inputIsToken0) {
                total0_ += e.inputAmount;
            } else {
                total1_ += e.inputAmount;
            }
        }
    }

    function _depositedAt(OrderPlacement[] memory entries, uint256 before, int24 tick) internal pure returns (bool) {
        for (uint256 i; i < before; ++i) {
            if (entries[i].isLiquidity && entries[i].tick == tick) return true;
        }
        return false;
    }

    function _ownerOf(address owner_) internal view returns (address) {
        return owner_ == address(0) ? maker : owner_;
    }

    function _placeSingle(OrderPlacement memory e, address owner_) internal returns (bool ok_) {
        bytes memory data = e.isLiquidity
            ? abi.encodeCall(IUniPoolPairCore.placeLiquidity, (e.tick, e.amount0Max, e.amount1Max, e.minShares, owner_))
            : abi.encodeCall(IUniPoolPairCore.placeOrder, (e.inputIsToken0, e.tick, e.inputAmount, e.isLent, owner_));
        vm.prank(maker);
        bytes memory ret;
        (ok_, ret) = address(pair).call(data);
        if (ok_) OrderBook.keepReturned(address(pair), data, ret);
    }

    function _isSyncOrTransfer(bytes32 topic) internal pure returns (bool) {
        return topic == IUniPoolPairCore.ReserveSync.selector || topic == IUniPoolPairCore.OracleSync.selector
            || topic == IUniPoolPairCore.AccrualSync.selector || topic == IUniPoolPairCore.FeeSync.selector
            || topic == IUniPoolPairCore.DebtSync.selector || topic == IUniPoolPairCore.SharesSync.selector
            || topic == IERC20.Transfer.selector;
    }

    function _domainEvents(Vm.Log[] memory logs) internal pure returns (bytes32 h_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || _isSyncOrTransfer(logs[i].topics[0])) continue;
            bytes memory data = logs[i].data;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderPlaced.selector) {
                OrderPlacedData memory d = abi.decode(data, (OrderPlacedData));
                d.batchKey = 0;
                data = abi.encode(d);
            }
            h_ = keccak256(abi.encode(h_, logs[i].emitter, logs[i].topics, data));
        }
    }

    function _versions(int24 tick) internal view returns (bytes32 h_) {
        IUniPoolPair v = _views();
        h_ = keccak256(
            abi.encode(
                v.getExecTickVersion(tick, true),
                v.getExecTickVersion(tick, false),
                v.getExecTickVersionDead(tick, true),
                v.getExecTickVersionDead(tick, false)
            )
        );
    }

    function _tickState(int24 tick) internal view returns (bytes32 h_) {
        IUniPoolPair v = _views();
        h_ = keccak256(abi.encode(v.getExecBucket(tick, true), v.getExecBucket(tick, false)));
        h_ = keccak256(abi.encode(h_, v.getExecBucketDead(tick, true), v.getExecBucketDead(tick, false)));
        h_ = keccak256(abi.encode(h_, v.getFlipCell(tick), _versions(tick)));
        UniPoolPairPlaceOrdersHarness harness = UniPoolPairPlaceOrdersHarness(address(pair));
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

    function _state(OrderPlacement[] memory entries, address owner_, uint256 firstId)
        internal
        view
        returns (bytes32 h_)
    {
        IUniPoolPair v = _views();
        uint256 next = v.getNextOrderId();
        h_ = keccak256(abi.encode(pair.ledger0(), pair.ledger1(), next));
        for (uint256 id = firstId; id < next; ++id) {
            h_ = keccak256(abi.encode(h_, v.getOrder(id)));
        }
        for (uint256 i; i < entries.length; ++i) {
            int24 tick = entries[i].tick;
            h_ = keccak256(abi.encode(h_, _tickState(tick), v.getLiquidityPosition(owner_, tick)));
        }
        h_ = keccak256(abi.encode(h_, _supply(owner_)));
        h_ = keccak256(abi.encode(h_, _balances(address(pair)), _balances(maker), _balances(owner_)));
    }

    function _runBatch(OrderPlacement[] memory entries, address owner_) internal returns (Run memory r_) {
        uint256 firstId = _views().getNextOrderId();
        vm.recordLogs();
        vm.prank(maker);
        bytes memory data = abi.encodeCall(IUniPoolPairCore.placeOrders, (entries, owner_));
        bytes memory ret;
        (r_.ok, ret) = address(pair).call(data);
        if (r_.ok) OrderBook.keepReturned(address(pair), data, ret);
        r_.events = _domainEvents(vm.getRecordedLogs());
        if (r_.ok) r_.state = _state(entries, _ownerOf(owner_), firstId);
    }

    function _runSingles(OrderPlacement[] memory entries, address owner_) internal returns (Run memory r_) {
        uint256 firstId = _views().getNextOrderId();
        vm.recordLogs();
        r_.ok = true;
        for (uint256 i; i < entries.length; ++i) {
            if (!_placeSingle(entries[i], owner_)) {
                r_.ok = false;
                break;
            }
        }
        r_.events = _domainEvents(vm.getRecordedLogs());
        if (r_.ok) r_.state = _state(entries, _ownerOf(owner_), firstId);
    }

    function _assertBatchEqualsSingles(OrderPlacement[] memory entries, address owner_) internal returns (bool ok_) {
        uint256 snapshot = vm.snapshotState();
        Run memory batch = _runBatch(entries, owner_);
        if (batch.ok) _check("after the batch");
        vm.revertToState(snapshot);
        Run memory singles = _runSingles(entries, owner_);
        assertEq(batch.ok, singles.ok, "the batch lands exactly when every single does");
        if (batch.ok) {
            assertEq(batch.state, singles.state, "same orders, buckets, cells, positions, ledgers, lists and balances");
            assertEq(batch.events, singles.events, "same domain events in the same order");
        }
        vm.revertToState(snapshot);
        if (batch.ok) _runBatch(entries, owner_);
        ok_ = batch.ok;
    }

    function _assertRefusedWhole(OrderPlacement[] memory entries, bytes4 refusal) internal {
        bytes32 makerBalances = _balances(maker);
        uint256 nextBefore = _views().getNextOrderId();
        vm.prank(maker);
        vm.expectRevert(refusal);
        pair.placeOrdersTracked(entries, address(0));
        assertEq(_balances(maker), makerBalances, "nothing pulled");
        assertEq(_views().getNextOrderId(), nextBefore, "no order booked");
        for (uint256 i; i < entries.length; ++i) {
            assertEq(_views().getLiquidityPosition(maker, entries[i].tick).shares, 0, "no position opened");
        }
        assertFalse(_assertBatchEqualsSingles(entries, address(0)));
    }

    function _bookRemainders(OrderPlacement[] memory entries, uint256 firstId) internal {
        uint256 id = firstId;
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].isLiquidity) continue;
            Order memory o = _views().getOrder(id++);
            _bookAdmission(entries[i].inputIsToken0, entries[i].inputAmount, o.inputAmount);
        }
    }

    function _depositLogs(Vm.Log[] memory logs, uint256 shares, uint256 amount0, uint256 amount1)
        internal
        pure
        returns (uint256 n_)
    {
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IUniPoolPairCore.OrderPlaced.selector, "a deposit places no order");
            if (logs[i].topics[0] != IUniPoolPairCore.LiquidityDeposited.selector) continue;
            ++n_;
            (uint128 used0, uint128 used1, uint128 minted, uint128 held,) =
                abi.decode(logs[i].data, (uint128, uint128, uint128, uint128, uint64));
            assertEq(minted, shares, "the batch mints the preview's shares");
            assertEq(held, shares, "the position holds the mint");
            assertEq(used0, amount0, "the batch books the preview's token0");
            assertEq(used1, amount1, "the batch books the preview's token1");
        }
    }

    function _expectPayBack(MockERC20 token, uint256 unused) internal {
        if (unused == 0) {
            vm.expectCall(address(token), abi.encodeWithSelector(IERC20.transfer.selector), uint64(0));
        } else {
            vm.expectCall(address(token), abi.encodeCall(IERC20.transfer, (maker, unused)), uint64(1));
        }
    }

    function test_placeOrders_mixedBatchEqualsTheSameSinglesInOneBlock() public {
        assertTrue(_assertBatchEqualsSingles(_mixed(_spotTick()), address(0)));
    }

    function test_placeOrders_twoSidedOrderRangeEqualsTheSameSinglesInOneBlock() public {
        assertTrue(_assertBatchEqualsSingles(_range(_spotTick(), 10, 20_000e18, false), address(0)));
    }

    function test_placeOrders_twoSidedDepositRangeEqualsTheSameSinglesInOneBlock() public {
        assertTrue(_assertBatchEqualsSingles(_range(_spotTick(), 10, 20_000e18, true), address(0)));
    }

    function test_placeOrders_twoSidedJoinAmongOrdersEqualsTheSameSingles() public {
        int24 st = _spotTick();
        _twoSidedCell(st);
        assertTrue(_assertBatchEqualsSingles(_joinBatch(st), address(0)));
        assertGt(_views().getLiquidityPosition(maker, st).shares, 0, "the join minted the caller's position");
    }

    function test_placeOrders_aDepositsUnusedMaximaComeBackToTheCaller() public {
        int24 st = _spotTick();
        _twoSidedCell(st);
        OrderPlacement[] memory entries = _joinBatch(st);
        (uint256 max0, uint256 max1) = _maxima(entries);
        uint256 maker0 = token0.balanceOf(maker);
        uint256 maker1 = token1.balanceOf(maker);
        uint256 snapshot = vm.snapshotState();
        assertTrue(_runSingles(entries, address(0)).ok, "every single lands");
        uint256 spent0 = maker0 - token0.balanceOf(maker);
        uint256 spent1 = maker1 - token1.balanceOf(maker);
        vm.revertToState(snapshot);
        assertLt(spent1, max1, "a token1 maximum goes unused");

        vm.expectCall(address(token0), abi.encodeCall(IERC20.transferFrom, (maker, address(pair), max0)), uint64(1));
        vm.expectCall(address(token1), abi.encodeCall(IERC20.transferFrom, (maker, address(pair), max1)), uint64(1));
        _expectPayBack(token0, max0 - spent0);
        _expectPayBack(token1, max1 - spent1);
        vm.prank(maker);
        pair.placeOrdersTracked(entries, address(0));
        assertEq(maker0 - token0.balanceOf(maker), spent0, "the caller nets what the singles pull in token0");
        assertEq(maker1 - token1.balanceOf(maker), spent1, "the caller nets what the singles pull in token1");
        _check("after a batch paying maxima back");
    }

    function test_placeOrders_namedOwnerEqualsTheSameSinglesInOneBlock() public {
        OrderPlacement[] memory entries = _mixed(_spotTick());
        bytes32 ownerBalances = _balances(namedOwner);
        assertTrue(_assertBatchEqualsSingles(entries, namedOwner));
        uint256 named;
        for (uint256 id = 1; id < _views().getNextOrderId(); ++id) {
            address owner = _views().getOrder(id).owner;
            assertTrue(owner != maker, "the payer owns no order");
            if (owner == namedOwner) ++named;
        }
        assertEq(named, _orderCount(entries), "every order is the named owner's");
        for (uint256 i; i < entries.length; ++i) {
            if (!entries[i].isLiquidity) continue;
            int24 tick = entries[i].tick;
            assertGt(_views().getLiquidityPosition(namedOwner, tick).shares, 0, "every position is the named owner's");
            assertEq(_views().getLiquidityPosition(maker, tick).shares, 0, "the payer holds no position");
        }
        assertEq(_balances(namedOwner), ownerBalances, "the unused maxima go back to the payer, never to the owner");
    }

    function test_placeOrders_withOpenLoansEqualsTheSameSinglesInOneBlock() public {
        _openToken1Loan(borrower, 5000e18, 6);
        _openToken1Loan(borrower, 4000e18, 9);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(_assertBatchEqualsSingles(_mixed(_spotTick()), address(0)));
    }

    function test_placeOrders_whenTheFirstPreambleLiquidatesTheLastLoanEqualsTheSingles() public {
        _openToken1Loan(borrower, 5000e18, 6);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 1);
        int24 st = _spotTick();
        OrderPlacement[] memory entries = new OrderPlacement[](3);
        entries[0] = _deposit(true, st - 5, 10_000e18);
        entries[1] = _order(true, st - 4, 10_000e18, false);
        entries[2] = _order(false, st + 12, 1000e18, false);
        assertTrue(_assertBatchEqualsSingles(entries, address(0)));
        assertEq(_views().getInterestMultiplier1(), RAY, "the reset the batch's later entries forced has landed");
    }

    function test_placeOrders_entriesAfterAReRunThatMovesTheSpotEqualTheSingles() public {
        _seedBacklogPastTheCap(8);
        int24 far = _spotTick() + 30;
        uint256 snapshot = vm.snapshotState();
        assertTrue(_placeSingle(_deposit(false, far, 1000e18), address(0)), "the first preamble stops at the cap");
        int24 first = _spotTick();
        assertTrue(_placeSingle(_deposit(false, far + 1, 1000e18), address(0)), "the second settles the rest");
        int24 second = _spotTick();
        vm.revertToState(snapshot);
        assertLt(second, first, "the re-run's liquidations move the spot below the first preamble's tick");
        OrderPlacement[] memory entries = new OrderPlacement[](4);
        entries[0] = _deposit(false, far, 1000e18);
        entries[1] = _deposit(false, first, 1000e18);
        entries[2] = _order(false, first, 1000e18, false);
        entries[3] = _deposit(false, second + 1, 1000e18);
        assertTrue(_assertBatchEqualsSingles(entries, address(0)));
    }

    function test_placeOrders_returnsConsecutiveIds() public {
        int24 st = _spotTick();
        OrderPlacement[] memory entries = _mixed(st);
        vm.prank(maker);
        pair.placeOrderTracked(true, st - 10, 10_000e18, false, address(0));
        uint256 nextBefore = _views().getNextOrderId();
        vm.prank(maker);
        uint256 firstId = pair.placeOrdersTracked(entries, address(0));
        assertEq(firstId, nextBefore, "the first id is the next id");
        uint256 k;
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].isLiquidity) continue;
            Order memory o = _views().getOrder(firstId + k);
            assertEq(o.owner, maker, "every order is the caller's");
            assertEq(o.tick, entries[i].tick, "entry order is kept");
            assertEq(o.inputIsToken0, entries[i].inputIsToken0, "side is kept");
            ++k;
        }
        assertEq(_views().getNextOrderId(), firstId + k, "one id per order entry, none per deposit");
    }

    function test_placeOrders_aDepositEntryMintsWhatItsPreviewQuotesAndTakesNoOrderId() public {
        int24 tick = _spotTick() - 1;
        (uint256 shares, uint256 amount0, uint256 amount1) = _views().previewLiquidityDeposit(tick, 10_000e18, 0);
        OrderPlacement[] memory entries = new OrderPlacement[](1);
        entries[0] = _deposit(true, tick, 10_000e18);
        uint256 nextBefore = _views().getNextOrderId();
        vm.recordLogs();
        vm.prank(maker);
        uint256 firstId = pair.placeOrdersTracked(entries, address(0));
        assertEq(_depositLogs(vm.getRecordedLogs(), shares, amount0, amount1), 1, "one deposit, one event");
        assertEq(firstId, nextBefore, "an order-less batch reports the unspent next id");
        assertEq(_views().getNextOrderId(), nextBefore, "a deposit takes no order id");
        assertEq(_views().getLiquidityPosition(maker, tick).shares, shares, "the caller's position holds the mint");
    }

    function test_placeOrders_pullsEachTokenOnceAndExactly() public {
        OrderPlacement[] memory entries = _range(_spotTick(), 4, 10_000e18, true);
        uint256 maker0 = token0.balanceOf(maker);
        uint256 maker1 = token1.balanceOf(maker);
        vm.expectCall(
            address(token0), abi.encodeCall(IERC20.transferFrom, (maker, address(pair), uint256(40_000e18))), uint64(1)
        );
        vm.expectCall(
            address(token1), abi.encodeCall(IERC20.transferFrom, (maker, address(pair), uint256(20_000e18))), uint64(1)
        );
        _expectPayBack(token0, 0);
        _expectPayBack(token1, 0);
        vm.prank(maker);
        pair.placeOrdersTracked(entries, address(0));
        assertEq(maker0 - token0.balanceOf(maker), 40_000e18, "token0 deposits pulled whole");
        assertEq(maker1 - token1.balanceOf(maker), 20_000e18, "token1 deposits pulled whole");
        _check("after a two-sided batch");
    }

    function test_placeOrders_oneSidedBatchNeverTouchesTheOtherToken() public {
        int24 st = _spotTick();
        OrderPlacement[] memory entries = new OrderPlacement[](3);
        entries[0] = _deposit(false, st + 2, 1000e18);
        entries[1] = _order(false, st + 3, 1000e18, false);
        entries[2] = _deposit(false, st + 4, 1000e18);
        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.transferFrom.selector), uint64(0));
        vm.expectCall(address(token0), abi.encodeWithSelector(IERC20.transfer.selector), uint64(0));
        vm.prank(maker);
        pair.placeOrdersTracked(entries, address(0));
        _check("after a one-sided batch");
    }

    function test_placeOrders_emitsOneSyncAfterEveryEntry() public {
        int24 st = _spotTick();
        OrderPlacement[] memory entries = new OrderPlacement[](3);
        entries[0] = _order(true, st - 1, 10_000e18, true);
        entries[1] = _deposit(true, st - 2, 10_000e18);
        entries[2] = _order(true, st - 3, 10_000e18, true);
        vm.recordLogs();
        vm.prank(maker);
        pair.placeOrdersTracked(entries, address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 shareSyncs;
        uint256 booked;
        uint256 lastBooked;
        uint256 firstSync = type(uint256).max;
        for (uint256 i; i < logs.length; ++i) {
            bytes32 topic = logs[i].topics[0];
            if (topic == IUniPoolPairCore.SharesSync.selector) {
                ++shareSyncs;
                if (i < firstSync) firstSync = i;
            }
            if (topic == IUniPoolPairCore.OrderPlaced.selector || topic == IUniPoolPairCore.LiquidityDeposited.selector)
            {
                ++booked;
                lastBooked = i;
            }
        }
        assertEq(booked, 3, "one OrderPlaced or LiquidityDeposited per entry");
        assertEq(shareSyncs, 1, "the lent entries share one SharesSync");
        assertGt(firstSync, lastBooked, "the sync group closes the batch");
    }

    function test_placeOrders_revertsOnAnEmptyBatch() public {
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeOrdersTracked(new OrderPlacement[](0), address(0));
    }

    function test_placeOrders_aCrossedOrderEntryRevertsTheWholeBatch() public {
        int24 st = _spotTick();
        OrderPlacement[] memory entries = new OrderPlacement[](3);
        entries[0] = _order(true, st - 1, 10_000e18, false);
        entries[1] = _deposit(false, st + 2, 1000e18);
        entries[2] = _order(true, st + 3, 10_000e18, false);
        _assertRefusedWhole(entries, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
    }

    function test_placeOrders_aRefusedDepositEntryRevertsTheWholeBatch() public {
        int24 st = _spotTick();
        (uint128 min0,) = _views().getMinTokenAmounts();
        OrderPlacement[] memory refused = new OrderPlacement[](5);
        refused[0] = _deposit(true, st + 3, 10_000e18);
        refused[1] = _join(st - 2, 10_000e18, 10_000e18, 0);
        refused[2] = _join(st - 2, 0, 0, 0);
        refused[3] = _deposit(true, st - 2, min0 - 1);
        refused[4] = _deposit(false, OnePercentGrid.MAX_TICK, 10_000e18);
        bytes4[5] memory refusals = [
            IUniPoolPairCore.UniPoolPairOrderWouldCross.selector,
            IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
            IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
            IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector,
            IUniPoolPairCore.UniPoolPairInvalidTick.selector
        ];
        for (uint256 i; i < refused.length; ++i) {
            OrderPlacement[] memory entries = new OrderPlacement[](3);
            entries[0] = _order(true, st - 1, 10_000e18, false);
            entries[1] = refused[i];
            entries[2] = _order(false, st + 2, 3000e18, false);
            _assertRefusedWhole(entries, refusals[i]);
        }
    }

    function test_placeOrders_aDepositBelowItsMinSharesRevertsTheWholeBatch() public {
        int24 st = _spotTick();
        (uint256 minted,,) = _views().previewLiquidityDeposit(st - 1, 7000e18, 0);
        OrderPlacement[] memory entries = new OrderPlacement[](3);
        entries[0] = _order(true, st - 2, 10_000e18, false);
        entries[1] = _join(st - 1, 7000e18, 0, uint128(minted + 1));
        entries[2] = _order(false, st + 2, 3000e18, false);
        _assertRefusedWhole(entries, IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        entries[1].minShares = uint128(minted);
        assertTrue(_assertBatchEqualsSingles(entries, address(0)));
        assertEq(_views().getLiquidityPosition(maker, st - 1).shares, minted, "the position holds the quoted shares");
    }

    function test_placeOrders_orderEntryBelowTheMinimumRevertsTheBatch() public {
        (uint128 min0,) = _views().getMinTokenAmounts();
        OrderPlacement[] memory entries = new OrderPlacement[](2);
        entries[0] = _deposit(true, _spotTick() - 1, 10_000e18);
        entries[1] = _order(true, _spotTick() - 2, min0 - 1, false);
        _assertRefusedWhole(entries, IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
    }

    function test_placeOrders_orderEntryOutsideTheTickDomainRevertsTheBatch() public {
        OrderPlacement[] memory entries = new OrderPlacement[](1);
        entries[0] = _order(false, type(int16).max, 10_000e18, false);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.placeOrdersTracked(entries, address(0));
    }

    function test_placeOrders_lentEntriesSeeTheCapacityTheEarlierEntriesUsed() public {
        vm.prank(address(factory));
        pair.setLendFactor(true, 1_000_000);
        int24 tick = _spotTick() - 2;
        (uint256 avail,) = _views().getAvailableLentOrder(tick, true);
        uint128 first = uint128(avail * 3 / 4);
        OrderPlacement[] memory entries = new OrderPlacement[](3);
        entries[0] = _order(true, tick, first, true);
        entries[1] = _deposit(true, tick, 5000e18);
        entries[2] = _order(true, tick, first, true);
        uint256 snapshot = vm.snapshotState();
        vm.startPrank(maker);
        pair.placeOrderTracked(true, tick, first, true, address(0));
        pair.placeLiquidity(tick, 5000e18, 0, 0, address(0));
        vm.stopPrank();
        (uint256 left,) = _views().getAvailableLentOrder(tick, true);
        vm.revertToState(snapshot);
        vm.prank(maker);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, tick, first, left)
        );
        pair.placeOrdersTracked(entries, address(0));
        assertFalse(_assertBatchEqualsSingles(entries, address(0)));
        entries[2].inputAmount = uint128(left / 2);
        assertTrue(_assertBatchEqualsSingles(entries, address(0)));
    }

    function test_placeOrders_lentEntriesShareTheLendBudgetInOrder() public {
        vm.prank(address(factory));
        pair.setLendFactor(true, 1);
        (uint256 reserve0,) = _views().getReserves();
        uint128 budget = uint128(reserve0 / 10_000);
        OrderPlacement[] memory entries = new OrderPlacement[](3);
        entries[0] = _order(true, _spotTick() - 3, budget / 2 + 1, true);
        entries[1] = _deposit(true, _spotTick() - 3, 1000e18);
        entries[2] = _order(true, _spotTick() - 4, budget / 2 + 1, true);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.placeOrdersTracked(entries, address(0));
        assertFalse(_assertBatchEqualsSingles(entries, address(0)));
    }

    function test_placeOrders_lentEntryForfeitsItsSubShareRemainderLikeItsSingle() public {
        _openToken1Loan(borrower, 5000e18, 6, false);
        _openToken1Loan(borrower, 5000e18, 8, false);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
        int24 st = _spotTick();
        OrderPlacement[] memory entries = new OrderPlacement[](3);
        entries[0] = _order(false, st + 2, 1000e18 + 7, true);
        entries[1] = _deposit(false, st + 2, 900e18 + 5);
        entries[2] = _order(false, st + 3, 1234e18 + 3, true);
        assertTrue(_assertBatchEqualsSingles(entries, address(0)));
        _bookRemainders(entries, _views().getNextOrderId() - _orderCount(entries));
        _check("after lent entries with remainders");
    }

    function test_placeOrders_reopenedBucketTakesTheDepositsPotThenSnapshotsItsAccumulator() public {
        int24 tick = _spotTick();
        vm.prank(maker);
        (uint256 first,) = pair.placeOrderTracked(true, tick, 200_000e18, false, address(0));
        _swapToken0Out(150_000e18);
        vm.prank(maker);
        pair.cancelOrder(first, 0, false, address(0));
        _crashToken0In(200_000e18);
        ExecBucket memory reset = _views().getExecBucketDead(tick, true);
        assertEq(reset.count, 0, "the last member left");
        assertGt(reset.yieldFillAcc, 0, "the accumulator outlives the reset");

        OrderPlacement[] memory entries = new OrderPlacement[](2);
        entries[0] = _deposit(true, tick, 10_000e18);
        entries[1] = _order(true, tick, 10_000e18, false);
        assertTrue(_assertBatchEqualsSingles(entries, address(0)));
        ExecBucket memory joined = _views().getExecBucketDead(tick, true);
        Order memory o = _views().getOrder(_views().getNextOrderId() - 1);
        assertEq(o.yieldAccEntry, joined.yieldFillAcc, "the order snapshots the persisted accumulator");
        assertEq(o.entryFactor, RAY, "the deposit re-opened the bucket at the full factor");
        assertEq(joined.count, 1, "the order is the bucket's one member");
        assertGt(joined.potNorm, 0, "the deposit rests as the bucket's pot");
        assertEq(
            _views().getLiquidityPosition(maker, tick).shares,
            _views().getFlipCell(tick).totalShares,
            "the caller's position holds the whole cell"
        );
        _check("after re-opening a bucket");
    }

    function test_placeOrders_ownerDefaultsToTheCaller() public {
        int24 st = _spotTick();
        OrderPlacement[] memory entries = new OrderPlacement[](2);
        entries[0] = _order(true, st - 1, 10_000e18, false);
        entries[1] = _deposit(false, st + 2, 5000e18);
        vm.prank(maker);
        uint256 id = pair.placeOrdersTracked(entries, address(0));
        assertEq(_views().getOrder(id).owner, maker, "the unnamed owner of an order is the caller");
        assertGt(_views().getLiquidityPosition(maker, st + 2).shares, 0, "the unnamed position owner is the caller");
    }

    function test_placeOrders_eachEntryChecksItsOwnDoorBit() public {
        OrderPlacement[] memory entries = _mixed(_spotTick());
        bool[2] memory isLiquidity = [false, true];
        uint64[2] memory flags = [Constants.PAUSE_PLACE_ORDER, Constants.PAUSE_PLACE_LIQUIDITY];
        for (uint256 i; i < flags.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            factory.pause(flags[i], _pairs());
            vm.prank(maker);
            _expectPaused(flags[i]);
            pair.placeOrdersTracked(entries, address(0));
            assertTrue(_assertBatchEqualsSingles(_without(entries, isLiquidity[i]), address(0)));
            vm.revertToState(snapshot);
        }
    }

    function test_placeOrders_batchBitPausesTheBatchOnly() public {
        OrderPlacement[] memory entries = _mixed(_spotTick());
        factory.pause(Constants.PAUSE_PLACE_ORDERS, _pairs());
        vm.prank(maker);
        _expectPaused(Constants.PAUSE_PLACE_ORDERS);
        pair.placeOrdersTracked(entries, address(0));
        assertTrue(_runSingles(entries, address(0)).ok, "every single door stays open");
    }

    function testFuzz_placeOrders_equalsTheSameSinglesInOneBlock(uint256 seed) public {
        uint256 shape = seed % 4;
        if (shape == 1) {
            _openToken1Loan(borrower, 3000e18, 7);
        } else if (shape == 2) {
            _swapToken0Out(uint128(bound(seed >> 8, 1e18, 300_000e18)));
        } else if (shape == 3) {
            _openToken1Loan(borrower, 3000e18, 7);
            vm.warp(vm.getBlockTimestamp() + bound(seed >> 16, 1, 60 days));
            vm.roll(vm.getBlockNumber() + 1);
        }
        int24 st = _spotTick();
        uint256 n = bound(seed >> 32, 1, 12);
        OrderPlacement[] memory entries = new OrderPlacement[](n);
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            bool isToken0 = r & 1 == 0;
            int16 offset = int16(int256(bound(r >> 8, 0, 6)));
            int24 tick = isToken0 ? st - offset : st + 1 + offset;
            uint128 amount = uint128(bound(r >> 24, 1e16, 50_000e18));
            if ((r >> 1) % 3 != 0) {
                entries[i] = _order(isToken0, tick, amount, (r >> 3) % 3 == 0);
                continue;
            }
            entries[i] = _deposit(isToken0, tick, amount);
            if ((r >> 4) % 2 == 0 && _depositedAt(entries, i, tick)) {
                if (isToken0) entries[i].amount1Max = amount;
                else entries[i].amount0Max = amount;
            }
        }
        if (_assertBatchEqualsSingles(entries, address(0))) {
            _bookRemainders(entries, _views().getNextOrderId() - _orderCount(entries));
            _check("after a fuzzed batch");
        }
    }
}
