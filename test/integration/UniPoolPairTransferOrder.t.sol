// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import {
    Action,
    Delegation,
    ExecBucket,
    FillTickParams,
    LoanId,
    LoanInfo,
    Order,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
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

contract UniPoolPairTransferOrderTest is UniPoolPairFillFixture, BackingSurplusOracle {
    uint128 internal constant SIZE = 20_000e18 + 123_456_789;
    uint256 internal constant SIGNER_PK = 0x7A11;

    address internal heir = address(0x4E12);
    address internal stranger = address(0x57A6);
    address internal signer;

    struct Paid {
        uint256 token0;
        uint256 token1;
    }

    function setUp() public override {
        super.setUp();
        signer = vm.addr(SIGNER_PK);
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _place(address who, bool inputIsToken0, int24 tick, uint128 amount, bool isLent)
        internal
        returns (uint256 id_)
    {
        MockERC20 token = inputIsToken0 ? token0 : token1;
        token.mint(who, amount);
        vm.startPrank(who);
        token.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(inputIsToken0, tick, amount, isLent, address(0));
        vm.stopPrank();
    }

    function _fill(bool isToken0Out, int24 tick, uint128 amountIn) internal {
        MockERC20 token = isToken0Out ? token1 : token0;
        token.mint(taker, amountIn);
        vm.startPrank(taker);
        token.approve(address(pair), type(uint256).max);
        pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _transfer(address from, uint256 id, address to) internal {
        vm.prank(from);
        pair.transferOrder(id, to, "");
    }

    function _exit(address who, uint256 id, bool cancel) internal returns (Paid memory paid_) {
        uint256 before0 = token0.balanceOf(who);
        uint256 before1 = token1.balanceOf(who);
        vm.prank(who);
        if (cancel) pair.cancelOrder(id, 0, true, address(0));
        else pair.collectOrder(id, address(0));
        paid_ = Paid({ token0: token0.balanceOf(who) - before0, token1: token1.balanceOf(who) - before1 });
    }

    function _repayWhole(LoanId loanId) internal {
        LoanInfo memory loan = _views().getLoan(loanId);
        token1.mint(borrower, 2 * uint256(loan.amount));
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (bool repaid,) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(repaid, "the loan was repaid");
    }

    function _ledgers() internal view returns (bytes32 hash_) {
        hash_ = keccak256(
            abi.encode(pair.ledger0(), pair.ledger1(), token0.balanceOf(address(pair)), token1.balanceOf(address(pair)))
        );
    }

    function _pause(uint64 flags) internal {
        vm.prank(address(factory));
        pair.setPaused(flags, true);
    }

    function _expectPaused(uint64 flag) internal {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag));
    }

    function _signed(uint256 id, address to, address executor)
        internal
        view
        returns (Delegation memory d_, bytes memory sig_)
    {
        d_ = Delegation({
            actions: new Action[](1),
            executor: executor,
            nonce: 11,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        d_.actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_ORDER), data: abi.encode(id, to, bytes("")) });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, _views().hashDelegation(signer, d_));
        sig_ = abi.encodePacked(r, s, v);
    }

    function _assertTheHeirIsPaidWhatTheMakerWouldBe(uint256 id, bool cancel) internal {
        uint256 snapshot = vm.snapshotState();
        Paid memory expected = _exit(maker, id, cancel);
        _check("after the maker's exit");
        vm.revertToState(snapshot);

        _transfer(maker, id, heir);
        Paid memory makerBefore = Paid({ token0: token0.balanceOf(maker), token1: token1.balanceOf(maker) });
        Paid memory paid = _exit(heir, id, cancel);

        assertGt(expected.token0 + expected.token1, 0, "the exit pays");
        assertEq(paid.token0, expected.token0, "the heir is paid the maker's token0");
        assertEq(paid.token1, expected.token1, "the heir is paid the maker's token1");
        assertEq(token0.balanceOf(maker), makerBefore.token0, "no token0 to the previous owner");
        assertEq(token1.balanceOf(maker), makerBefore.token1, "no token1 to the previous owner");
        _check("after the heir's exit");
    }

    function _assertCollectAndCancelParity(uint256 id) internal {
        uint256 snapshot = vm.snapshotState();
        _assertTheHeirIsPaidWhatTheMakerWouldBe(id, false);
        vm.revertToState(snapshot);
        _assertTheHeirIsPaidWhatTheMakerWouldBe(id, true);
    }

    function test_transferOrder_movesTheRecordToTheNewOwner_nothingElse() public {
        int24 tick = _spotTick() - 4;
        uint256 id = _place(maker, true, tick, SIZE, false);
        Order memory placed = _views().getOrder(id);
        bytes32 ledgers = _ledgers();
        bytes32 bucket = keccak256(abi.encode(_views().getExecBucketDead(tick, true)));

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.OrderOwnershipTransferred(id, maker, heir);
        vm.prank(maker);
        pair.transferOrder(id, heir, "");

        Order memory moved = _views().getOrder(id);
        assertEq(moved.owner, heir, "the heir owns the order");
        moved.owner = maker;
        assertEq(keccak256(abi.encode(moved)), keccak256(abi.encode(placed)), "no other field moved");
        assertEq(_ledgers(), ledgers, "no ledger and no balance moved");
        assertEq(keccak256(abi.encode(_views().getExecBucketDead(tick, true))), bucket, "the bucket is untouched");
        _check("after the transfer");
    }

    function test_transferOrder_theSenderCanNoLongerExit_theHeirCan() public {
        uint256 id = _place(maker, true, _spotTick() - 4, SIZE, false);
        _transfer(maker, id, heir);

        vm.startPrank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(id, 0, false, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.collectOrder(id, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.transferOrder(id, stranger, "");
        vm.stopPrank();

        Paid memory paid = _exit(heir, id, true);
        assertEq(paid.token0, SIZE, "the heir takes the whole resting principal");
        assertEq(_views().getOrder(id).owner, address(0), "the order left the book");
        _check("after the heir's cancel");
    }

    function test_transferOrder_leavesEveryOtherOrderOfBothOwnersExitable() public {
        int24 st = _spotTick();
        uint256 first = _place(maker, true, st - 4, SIZE, false);
        uint256 second = _place(maker, true, st - 5, SIZE + 7, true);
        uint256 third = _place(maker, false, st + 4, SIZE + 13, false);
        uint256 kept = _place(heir, true, st - 6, SIZE + 29, false);

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.OrderOwnershipTransferred(first, maker, heir);
        vm.prank(maker);
        pair.transferOrder(first, heir, "");

        assertEq(_views().getOrder(first).owner, heir, "the transferred order is the heir's");
        assertEq(_views().getOrder(second).owner, maker, "the sender keeps its second order");
        assertEq(_views().getOrder(third).owner, maker, "the sender keeps its third order");
        assertEq(_views().getOrder(kept).owner, heir, "the heir keeps its own order");

        assertEq(_exit(maker, third, true).token1, SIZE + 13, "the sender's last order exits");
        assertEq(_exit(maker, second, true).token0, SIZE + 7, "the sender's other order exits");
        assertEq(_exit(heir, first, true).token0, SIZE, "the received order exits");
        assertEq(_exit(heir, kept, true).token0, SIZE + 29, "the heir's own order exits");
        _check("after every exit");
    }

    function test_transferOrder_emitsItsOwnEventAlone() public {
        int24 st = _spotTick();
        uint256 first = _place(maker, true, st - 4, SIZE, false);
        uint256 last = _place(maker, true, st - 5, SIZE + 7, false);

        vm.recordLogs();
        vm.prank(maker);
        pair.transferOrder(last, heir, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(logs.length, 1, "one event");
        assertEq(logs[0].topics[0], IUniPoolPairCore.OrderOwnershipTransferred.selector, "the transfer event alone");
        assertEq(_views().getOrder(first).owner, maker, "the sender keeps its other order");
        assertEq(_views().getOrder(last).owner, heir, "the heir holds the transferred order");
    }

    function test_transferOrder_partiallyFilledPlainOrder_theHeirIsPaidAsTheMakerWouldBe() public {
        int24 tick = _spotTick() - 3;
        _place(stranger, true, tick, SIZE, false);
        _fill(true, tick, 2000e18 + 7_777_777);
        uint256 id = _place(maker, true, tick, SIZE + 7, false);
        _fill(true, tick, 5000e18 + 3_333_333);

        ExecBucket memory bucket = _views().getExecBucketDead(tick, true);
        Order memory order = _views().getOrder(id);
        assertLt(order.entryFactor, RAY, "the order joined a partially filled bucket");
        assertLt(bucket.remainingFactor, order.entryFactor, "the order was filled too");
        assertGt(bucket.remainingFactor, 0, "part of it still rests");

        _assertCollectAndCancelParity(id);
    }

    function test_transferOrder_fullyFilledPlainOrder_theHeirCollectsWhatTheMakerWould() public {
        int24 tick = _spotTick() - 3;
        _place(stranger, true, tick, SIZE, false);
        _fill(true, tick, 2000e18 + 7_777_777);
        uint256 id = _place(maker, true, tick, SIZE + 7, false);
        _fill(true, tick, 60_000e18);

        assertTrue(
            _views().getOrder(id).bucketVersion != _views().getExecTickVersionDead(tick, true),
            "the bucket was consumed whole"
        );

        _assertTheHeirIsPaidWhatTheMakerWouldBe(id, false);
        assertEq(_views().getOrder(id).owner, address(0), "the collected order left the book");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transferOrder_lentOrderWithAccruedYield_theHeirIsPaidAsTheMakerWouldBe() public {
        int24 tick = _spotTick() + 4;
        uint256 id = _place(maker, false, tick, SIZE, true);
        _openToken1Loan(borrower, 50_000e18, 20);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        assertGt(pair.ledger1().supplyIndex, RAY, "the lent side accrued while the order rested");
        _fill(false, tick, 9000e18 + 5_555_555);

        ExecBucket memory bucket = _views().getExecBucket(tick, false);
        assertLt(bucket.remainingFactor, RAY, "the order was partially filled");
        assertGt(bucket.remainingFactor, 0, "part of it still rests");
        assertGt(_views().getOrder(id).inputShares, 0, "the order rests on its yield leg");

        _assertCollectAndCancelParity(id);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transferOrder_fullyFilledLentOrder_theHeirCollectsWhatTheMakerWould() public {
        int24 tick = _spotTick() + 4;
        uint256 id = _place(maker, false, tick, SIZE, true);
        (LoanId loanId,) = _openToken1Loan(borrower, 50_000e18, 20);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        assertGt(pair.ledger1().supplyIndex, RAY, "the lent side accrued while the order rested");
        _repayWhole(loanId);
        assertEq(pair.ledger1().totalBorrowed, 0, "nothing of the lent side is out any more");
        _fill(false, tick, 3 * SIZE);

        assertTrue(
            _views().getOrder(id).bucketVersion != _views().getExecTickVersion(tick, false),
            "the bucket was consumed whole"
        );

        _assertTheHeirIsPaidWhatTheMakerWouldBe(id, false);
        assertEq(_views().getOrder(id).owner, address(0), "the collected order left the book");
    }

    function test_transferOrder_gates() public {
        int24 st = _spotTick();
        uint256 id = _place(maker, true, st - 4, SIZE, false);
        uint256 exited = _place(maker, true, st - 5, SIZE, false);
        uint256 unknown = _views().getNextOrderId();

        vm.startPrank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTo.selector);
        pair.transferOrder(id, address(0), "");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTo.selector);
        pair.transferOrder(id, maker, "");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidData.selector);
        pair.transferOrder(id, heir, hex"00");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.transferOrder(unknown, heir, "");
        vm.stopPrank();

        uint256 strangers = _place(stranger, true, st - 6, SIZE, false);
        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.transferOrder(id, heir, "");
        assertEq(_views().getOrder(strangers).owner, stranger, "the stranger's own order is untouched");

        _exit(maker, exited, true);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.transferOrder(exited, heir, "");

        assertEq(_views().getOrder(id).owner, maker, "no refused transfer moved the order");
    }

    function test_transferOrder_revertsUnderItsOwnBitAndTheOrderExitGroup() public {
        uint256 id = _place(maker, true, _spotTick() - 4, SIZE, false);
        assertEq(Constants.PAUSE_TRANSFER_ORDER, uint64(1) << 30, "the next free bit");
        assertTrue(Constants.PAUSE_ORDER_EXIT_GROUP & Constants.PAUSE_TRANSFER_ORDER != 0, "in the order exit group");

        uint256 snapshot = vm.snapshotState();
        _pause(Constants.PAUSE_TRANSFER_ORDER);
        _expectPaused(Constants.PAUSE_TRANSFER_ORDER);
        vm.prank(maker);
        pair.transferOrder(id, heir, "");
        assertEq(_exit(maker, id, true).token0, SIZE, "the cancel stays open");
        vm.revertToState(snapshot);

        _pause(Constants.PAUSE_ORDER_EXIT_GROUP);
        _expectPaused(Constants.PAUSE_TRANSFER_ORDER);
        vm.prank(maker);
        pair.transferOrder(id, heir, "");
        vm.revertToState(snapshot);

        _pause(
            Constants.PAUSE_CANCEL_ORDER | Constants.PAUSE_COLLECT_ORDER | Constants.PAUSE_EXIT_ORDERS
                | Constants.PAUSE_ENTRY
        );
        _transfer(maker, id, heir);
        assertEq(_views().getOrder(id).owner, heir, "a transfer needs neither placements nor exits open");
    }

    function test_executeFor_transferOrderBySignature_movesTheSignersOrder() public {
        uint256 id = _place(signer, true, _spotTick() - 4, SIZE, false);
        (Delegation memory d, bytes memory sig) = _signed(id, heir, address(this));

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.OrderOwnershipTransferred(id, signer, heir);
        pair.executeFor(signer, d, sig);

        assertEq(_views().getOrder(id).owner, heir, "the signer's order moved, not the executor's");
        assertEq(_exit(heir, id, true).token0, SIZE, "the heir exits it");
        _check("after the delegated transfer");
    }

    function test_executeFor_ownBatchTransfersAnOrder() public {
        uint256 id = _place(maker, true, _spotTick() - 4, SIZE, false);
        (Delegation memory d,) = _signed(id, heir, address(0));

        vm.prank(maker);
        pair.executeFor(maker, d, "");

        assertEq(_views().getOrder(id).owner, heir, "the batch moved the caller's order");
    }

    function test_executeFor_transferOrderRefusesNonEmptyData() public {
        uint256 id = _place(maker, true, _spotTick() - 4, SIZE, false);
        (Delegation memory d,) = _signed(id, heir, address(0));
        d.actions[0].data = abi.encode(id, heir, hex"00");
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidData.selector);
        pair.executeFor(maker, d, "");
        assertEq(_views().getOrder(id).owner, maker, "the refused transfer moved nothing");
        _check("after the refused delegated transfer");
    }

    function test_executeFor_transferOrderRefusesAnUnpinnedRecipient_andTheDoorBit() public {
        uint256 id = _place(signer, true, _spotTick() - 4, SIZE, false);
        (Delegation memory unpinned, bytes memory sig) = _signed(id, heir, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        pair.executeFor(signer, unpinned, sig);

        (Delegation memory pinned, bytes memory pinnedSig) = _signed(id, heir, address(this));
        _pause(Constants.PAUSE_TRANSFER_ORDER);
        _expectPaused(Constants.PAUSE_TRANSFER_ORDER);
        pair.executeFor(signer, pinned, pinnedSig);
        assertEq(_views().getOrder(id).owner, signer, "the order stayed the signer's");
    }
}
