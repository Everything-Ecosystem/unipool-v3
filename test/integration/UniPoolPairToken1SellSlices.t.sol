// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;

contract UniPoolPairToken1SellSlicesTest is UniPoolPairActorRoundingFixture {
    uint128 internal constant SIZE = 10_000e6;
    uint128 internal constant SLICE = 4000e6;
    uint128 internal constant LOAN = 50_000e6;
    uint256 internal constant SEASONED_INDEX = 3e27 + 7;
    uint256 internal constant ONE_SHARE = (SEASONED_INDEX + RAY - 1) / RAY;

    address internal rehomeTo = address(0xD1);

    function setUp() public override {
        super.setUp();
        _deploy(_config(3));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
    }

    function test_cancelOrder_aToken1SellSliceFloorsItsResidueAtTheToken1Minimum() public {
        int24 tick = _spotTick() + 4;
        uint128 orderBalanceBefore = pair.ledger1().orderBalance;
        uint256 id = _place(maker, false, tick, SIZE, false);
        uint128 min1 = _minOrder(false);
        assertLt(min1, _minOrder(true), "arrangement: token1's raw minimum sits under token0's");
        uint256 whole = _wholeCancelPaid(id);
        assertEq(whole, SIZE, "a non-lent whole cancel pays the escrow");

        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        ipair.cancelOrder(id, SIZE - min1 + 1, false, maker, batch);

        uint256 base = token1.balanceOf(maker);
        vm.prank(maker);
        uint256 sliced = ipair.cancelOrder(id, SIZE - min1, false, maker);
        assertEq(sliced, SIZE - min1, "a slice leaving the token1 minimum pays its ask");
        assertEq(ipair.getOrder(id).inputAmount, min1, "the order keeps exactly the token1 minimum");

        vm.prank(maker);
        uint256 rest = ipair.cancelOrder(id, 0, false, maker);
        assertEq(sliced + rest, whole, "the slice and the rest pay one whole cancel");
        assertEq(token1.balanceOf(maker) - base, whole, "the maker receives it in token1");
        assertEq(ipair.getOrder(id).owner, address(0), "the order left the book");
        assertEq(pair.ledger1().orderBalance, orderBalanceBefore, "the token1 escrow is released whole");
    }

    function test_cancelOrder_lentToken1SellSlicesThenTheRestPayOneWholeCancelOnTheToken1Index() public {
        pair.forceSupplyIndex(false, SEASONED_INDEX);
        int24 tick = _spotTick() + 4;
        Ledger memory side0 = pair.ledger0();
        Ledger memory before = pair.ledger1();
        uint256 id = _place(maker, false, tick, SIZE, true);
        Order memory order = ipair.getOrder(id);
        assertEq(order.inputShares, uint256(SIZE) * RAY / SEASONED_INDEX, "the order's shares are on token1's index");
        uint128 min1 = _minOrder(false);
        uint256 whole = _wholeCancelPaid(id);

        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        ipair.cancelOrder(id, whole - min1 + 1, true, maker, batch);

        uint256 base = token1.balanceOf(maker);
        uint256[3] memory asks = [uint256(SLICE), 2500e6 + 3, 1];
        uint256 total;
        for (uint256 i; i < asks.length; ++i) {
            vm.prank(maker);
            uint256 paid = ipair.cancelOrder(id, asks[i], true, maker);
            assertGt(paid, 0, "a cash slice pays token1");
            assertLe(paid, asks[i] + ONE_SHARE, "a lent slice pays at most one token1 share above its ask");
            total += paid;
        }
        vm.prank(maker);
        total += ipair.cancelOrder(id, 0, true, maker);

        Ledger memory afterExit = pair.ledger1();
        assertEq(token1.balanceOf(maker) - base, total, "the maker receives what the calls report");
        assertLe(total, whole, "the slices and the rest pay at most one whole cancel");
        assertLe(whole - total, 2 * asks.length, "and fall at most two wei a slice short of it");
        assertEq(afterExit.lentOrderTotal, before.lentOrderTotal, "the token1 lent book is released whole");
        assertEq(afterExit.orderBalance, before.orderBalance, "the token1 escrow is released whole");
        assertEq(afterExit.totalSupplyShares, before.totalSupplyShares, "every share the order minted is burned");
        assertEq(pair.ledger0().totalSupplyShares, side0.totalSupplyShares, "token0's share pool is untouched");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelOrder_lentToken1SellSlicePastTheCapRehomesOntoTheToken1SupplyPosition() public {
        uint256 id = _lentOrderPastTheToken1Cap();

        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        ipair.cancelOrder(id, SLICE, true, rehomeTo, batch);

        (uint128 wholeRaw, uint128 wholeShares) = _wholeRehome(id);
        _assertSliceRehomesOntoToken1(id);

        vm.prank(maker);
        uint256 second = ipair.cancelOrder(id, 0, false, rehomeTo);
        (uint128 splitRaw, uint128 splitShares,) = ipair.getSupplyPosition(maker, false);
        assertEq(second, 0, "the rest re-homes too");
        assertEq(token1.balanceOf(rehomeTo), 0, "no token1 leaves the pair");
        assertEq(splitRaw, wholeRaw, "the slice and the rest re-home the whole cancel's raw");
        assertEq(splitShares, wholeShares, "and its shares");
        assertEq(ipair.getOrder(id).owner, address(0), "the order left the book");
    }

    function _lentOrderPastTheToken1Cap() internal returns (uint256 id_) {
        pair.forceSupplyIndex(false, SEASONED_INDEX);
        id_ = _place(maker, false, _spotTick() + 4, SIZE, true);
        _openLoan(false, LOAN);
        vm.startPrank(address(factory));
        ipair.setLendBorrowBps(0);
        ipair.setBorrowLimitBps(1);
        vm.stopPrank();
        assertLt(pair.committedSideCap(false), pair.ledger1().totalBorrowed, "arrangement: token1 is past its cap");
    }

    function _wholeRehome(uint256 id) internal returns (uint128 raw_, uint128 shares_) {
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        assertEq(ipair.cancelOrder(id, 0, false, rehomeTo), 0, "the whole cancel re-homes: nothing is paid real");
        (raw_, shares_,) = ipair.getSupplyPosition(maker, false);
        vm.revertToState(snap);
    }

    function _assertSliceRehomesOntoToken1(uint256 id) internal {
        Ledger memory pre = pair.ledger1();
        vm.prank(maker);
        assertEq(ipair.cancelOrder(id, SLICE, false, rehomeTo), 0, "the re-homed slice pays nothing real");
        (uint128 sliceRaw,,) = ipair.getSupplyPosition(maker, false);
        Ledger memory mid = pair.ledger1();
        assertGt(sliceRaw, 0, "the slice lands on the maker's token1 position");
        (uint128 namedRaw, uint128 namedShares,) = ipair.getSupplyPosition(rehomeTo, false);
        assertEq(uint256(namedRaw) + namedShares, 0, "nothing lands on the named recipient");
        assertEq(pre.orderBalance - mid.orderBalance, sliceRaw, "token1's custody debit is the position's raw");
        assertEq(pre.lentOrderTotal - mid.lentOrderTotal, sliceRaw, "token1's lent book sheds the same raw");
        assertEq(mid.supplyBalance - pre.supplyBalance, sliceRaw, "token1's supply bucket gains it");
        (uint128 raw0, uint128 shares0,) = ipair.getSupplyPosition(maker, true);
        assertEq(uint256(raw0) + shares0, 0, "nothing lands on the token0 side");
    }

    function _wholeCancelPaid(uint256 id) internal returns (uint256 paid_) {
        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        paid_ = ipair.cancelOrder(id, 0, false, maker);
        vm.revertToState(snap);
    }
}
