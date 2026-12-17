// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Action, Delegation, Order, OrderExit } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLendBorrowCapFixture } from "./UniPoolPairLendBorrowCap.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCancelInSharesTest is UniPoolPairLendBorrowCapFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant LENT = 100e18;

    function _lentOrderAtCap() internal returns (uint256 lentId, uint256 cap) {
        _openRegime();
        lentId = _place(maker, true, LENT, _spotTick() - 4, true);
        cap = IUniPoolPair(address(pair)).getSideCap(true);
        _ladderT0To(cap);
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
    }

    function _ladderT0Toward(uint256 target) internal {
        for (uint256 j = 0; j < 250; j++) {
            uint256 have = pair.ledger0().totalBorrowed;
            if (have >= target) break;
            uint256 remaining = target - have;
            _tryBorrowToken0(uint128(remaining < 20e18 ? remaining : 20e18), int16(int256(6 + j)));
        }
    }

    function _cancel(uint256 orderId, bool requireCash) internal returns (bool reverted, bytes4 sel, uint256 paid) {
        vm.prank(maker);
        try pair.cancelOrder(orderId, 0, requireCash, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256 p, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            paid = p;
        } catch (bytes memory err) {
            reverted = true;
            if (err.length >= 4) sel = bytes4(err);
        }
    }

    function test_cancelLentAtCap_rehomesWholeInsteadOfBlocking() public {
        (uint256 lentId, uint256 cap) = _lentOrderAtCap();
        Order memory order = IUniPoolPair(address(pair)).getOrder(lentId);
        Ledger memory pre = pair.ledger0();
        uint256 balBefore = token0.balanceOf(maker);
        uint256 grown = uint256(order.inputShares).fullMulDiv(pre.supplyIndex, RAY);

        (address supplyToken0,) = IUniPoolPair(address(pair)).getSupplyTokens();
        vm.expectEmit(supplyToken0);
        emit IERC20.Transfer(address(0), maker, order.inputShares);
        vm.expectEmit(true, false, false, true, address(pair));
        emit IUniPoolPairCore.Supplied(maker, true, LENT, order.inputShares);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(lentId, 0, false, address(0));

        assertEq(cancelled, 0, "nothing is paid real on a re-home");
        assertEq(token0.balanceOf(maker), balBefore, "no cash leaves the pair");
        assertEq(IUniPoolPair(address(pair)).getOrder(lentId).owner, address(0), "the order left the book");
        (uint128 posRaw, uint128 posShares, uint256 posValue) =
            IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertEq(posRaw, LENT, "the whole resting principal is the position's raw");
        assertEq(posShares, order.inputShares, "the whole resting share stack moved to the position");
        assertEq(posValue, grown, "the position values at the grown resting value");
        Ledger memory post = pair.ledger0();
        assertEq(post.lentOrderTotal, pre.lentOrderTotal - LENT, "the lent-order bucket shed the principal");
        assertEq(post.orderBalance, pre.orderBalance - LENT, "the order custody shed the principal");
        assertEq(post.supplyBalance, pre.supplyBalance + LENT, "the supply bucket gained it");
        assertEq(post.totalSupplyShares, pre.totalSupplyShares, "no share burn: the claim moved, not the cash");
        assertEq(post.frontedYield, pre.frontedYield, "nothing fronted");
        assertEq(IUniPoolPair(address(pair)).getSideCap(true), cap, "the re-home is cap-neutral");

        _repayLastN(6);
        uint256 t0Before = token0.balanceOf(maker);
        vm.prank(maker);
        (uint256 withdrawn,) = pair.unlendShares(true, posShares, address(0));
        assertGe(withdrawn, posRaw, "the re-homed position exits at its grown value once headroom frees");
        assertEq(token0.balanceOf(maker) - t0Before, withdrawn, "paid real");
    }

    function test_cancelLentPastCap_zeroShareRemainderCreditsNoPosition() public {
        _lentOrderAtCap();
        assertGt(pair.ledger0().supplyIndex, RAY, "setup: the index grew past RAY");
        int24 tick = _spotTick() - 6;
        uint256 dustId = _place(maker, true, LENT, tick, true);
        Order memory order = IUniPoolPair(address(pair)).getOrder(dustId);
        assertLt(order.inputShares, order.inputAmount, "setup: the order's shares sit below its principal");
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setBorrowLimitBps(100, pairs);
        assertGt(pair.ledger0().totalBorrowed, IUniPoolPair(address(pair)).getSideCap(true), "setup: past the cap");
        pair.pokeExecFactor(tick, true, true, RAY / LENT);

        vm.expectEmit(true, false, false, false, address(pair), 0);
        emit IUniPoolPairCore.Supplied(maker, true, 0, 0);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(dustId, 0, false, address(0));

        assertEq(cancelled, 0, "a zero-share remainder pays nothing");
        assertEq(IUniPoolPair(address(pair)).getOrder(dustId).owner, address(0), "the order left the book");
        (uint128 raw, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertEq(shares, 0, "no share to re-home");
        assertEq(raw, 0, "so no raw is booked without one");
    }

    function test_cancelLentAtCap_withCashPresent_stillRehomesOnCapacity() public {
        (uint256 lentId,) = _lentOrderAtCap();
        token0.mint(address(this), 200e18);
        token0.transfer(address(pair), 200e18);
        uint256 balBefore = token0.balanceOf(maker);

        (bool reverted,, uint256 paid) = _cancel(lentId, false);

        assertFalse(reverted, "the capacity gate re-homes instead of blocking");
        assertEq(paid, 0, "nothing paid real");
        assertEq(token0.balanceOf(maker), balBefore, "cash in hand or not, the exit past the cap is a re-home");
        (uint128 posRaw,,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertEq(posRaw, LENT, "the whole principal re-homed");
    }

    function test_cancelLentAtCap_requireCash_refusesThroughTheCashGates() public {
        (uint256 lentId,) = _lentOrderAtCap();
        uint256 balBefore = token0.balanceOf(maker);

        (bool reverted, bytes4 sel,) = _cancel(lentId, true);
        assertTrue(reverted, "cash required at the cap refuses");
        assertEq(sel, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "the front admission refuses");

        token0.mint(address(this), 200e18);
        token0.transfer(address(pair), 200e18);
        (reverted, sel,) = _cancel(lentId, true);
        assertTrue(reverted, "cash required past the cap refuses even with cash present");
        assertEq(sel, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "the capacity gate refuses");

        assertEq(IUniPoolPair(address(pair)).getOrder(lentId).owner, maker, "the order is intact");
        assertEq(token0.balanceOf(maker), balBefore, "no cash left the pair");
        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertEq(posRaw, 0, "nothing re-homed");
        assertEq(posShares, 0, "no shares moved");
    }

    function test_cancelLentAtCap_requireCashRidesTheBatchAndTheDelegatedCancel() public {
        (uint256 lentId,) = _lentOrderAtCap();
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            orderId: lentId,
            amount: 0,
            requireCash: true,
            tick: 0
        });
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.exitOrders(exits, address(0));

        Delegation memory d = Delegation({
            actions: new Action[](1),
            executor: address(0),
            nonce: 1,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        d.actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            data: abi.encode(lentId, uint256(0), true, address(0))
        });
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.executeFor(maker, d, "");
        assertEq(IUniPoolPair(address(pair)).getOrder(lentId).owner, maker, "the order is intact");

        exits[0].requireCash = false;
        vm.prank(maker);
        pair.exitOrders(exits, address(0));
        (uint128 posRaw,,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertEq(posRaw, LENT, "without it the same batch re-homes the whole principal");
        _assertIdentity0();
    }

    function test_cancelLentPartialAtCap_rehomesTheSliceAndKeepsTheRest() public {
        (uint256 lentId,) = _lentOrderAtCap();
        Order memory order = IUniPoolPair(address(pair)).getOrder(lentId);
        Ledger memory pre = pair.ledger0();
        uint256 balBefore = token0.balanceOf(maker);

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(lentId, 40e18, false, address(0));

        assertEq(cancelled, 0, "nothing is paid real on a re-homed slice");
        assertEq(token0.balanceOf(maker), balBefore, "no cash leaves the pair");
        Order memory rest = IUniPoolPair(address(pair)).getOrder(lentId);
        assertEq(rest.owner, maker, "the rest keeps resting");
        assertLt(rest.inputAmount, order.inputAmount, "at a lowered anchor");
        (uint128 posRaw, uint128 posShares,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertGt(posRaw, 0, "the slice's principal is the position's raw");
        assertGe(posRaw, posShares, "a position's raw never sits below its shares");
        Ledger memory post = pair.ledger0();
        assertEq(pre.orderBalance - post.orderBalance, posRaw, "the custody debit is what the position holds as raw");
        assertEq(pre.lentOrderTotal - post.lentOrderTotal, posRaw, "the lent bucket shed exactly the same slice");
        assertEq(post.supplyBalance - pre.supplyBalance, posRaw, "the supply bucket gained it");
        assertGe(post.totalSupplyShares, pre.totalSupplyShares - 1, "at most the one-wei share excess is burned");
    }

    function test_cancelLent_requireCash_nonLentOrderIsInert() public {
        _openRegime();
        uint256 deadId = _place(maker, true, LENT, _spotTick() - 4, false);
        uint256 balBefore = token0.balanceOf(maker);

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(deadId, 0, true, address(0));

        assertEq(cancelled, LENT, "a non-lent order always exits its principal real");
        assertEq(token0.balanceOf(maker) - balBefore, LENT, "paid real");
    }

    function testFuzz_cancelLent_neverRevertsAndConservesValueAtAnyLadder(uint16 seed) public {
        _openRegime();
        uint256 lentId = _place(maker, true, LENT, _spotTick() - 4, true);
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        _ladderT0Toward((cap * uint256(seed)) / type(uint16).max);
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
        Order memory order = IUniPoolPair(address(pair)).getOrder(lentId);
        uint256 grown = uint256(order.inputShares).fullMulDiv(pair.ledger0().supplyIndex, RAY);
        uint256 balBefore = token0.balanceOf(maker);

        (bool reverted,, uint256 paid) = _cancel(lentId, false);

        assertFalse(reverted, "a lent cancel never reverts without requireCash");
        uint256 cash = token0.balanceOf(maker) - balBefore;
        assertEq(cash, paid, "the reported payout is what the maker received");
        (uint128 posRaw, uint128 posShares, uint256 posValue) =
            IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertTrue(cash == 0 || posShares == 0, "ALL-OR-NOTHING: never both cash and a position");
        assertEq(cash + posValue, grown, "cash or the re-homed valuation is the grown resting value, to the wei");
        assertGe(posRaw, posShares, "a position's raw never sits below its shares");
    }

    function testFuzz_cancelLent_requireCashRefusesExactlyWhereTheDefaultRehomes(uint16 seed) public {
        _openRegime();
        uint256 lentId = _place(maker, true, LENT, _spotTick() - 4, true);
        uint256 cap = IUniPoolPair(address(pair)).getSideCap(true);
        _ladderT0Toward((cap * uint256(seed)) / type(uint16).max);
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
        uint256 snap = vm.snapshotState();

        (bool revertedDefault,, uint256 paidDefault) = _cancel(lentId, false);
        assertFalse(revertedDefault, "the default route never reverts");
        bool rehomed = paidDefault == 0;
        vm.revertToState(snap);

        (bool revertedRequired,, uint256 paidRequired) = _cancel(lentId, true);

        assertEq(revertedRequired, rehomed, "cash required refuses exactly where the default route re-homes");
        if (!rehomed) assertEq(paidRequired, paidDefault, "and pays the same cash where it does not");
    }
}
