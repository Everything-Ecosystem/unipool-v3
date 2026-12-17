// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Action, Delegation, FillTickParams, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairCancelOrderFuzzTest is UniPoolPairFillFixture {
    uint256 internal constant SIGNER_PK = 0xA11CE5E4;
    uint128 internal constant SIZE = 40_317e18;

    address internal signer;
    address internal recipient = address(0xD0);

    struct Snap {
        uint256 recipient0;
        uint256 recipient1;
        uint256 maker0;
        uint256 position;
        address owner;
        uint256 orderBalance;
        uint256 supplyBalance;
        uint256 totalSupplyShares;
        uint256 lentOrderTotal;
    }

    function setUp() public virtual override {
        super.setUp();
        signer = vm.addr(SIGNER_PK);

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMakerFees(30_000, 15_000, pairs);

        _fund(maker);
        _fund(signer);
        _fund(taker);
    }

    function _fund(address who) internal {
        token0.mint(who, 5_000_000e18);
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _place(address who, uint128 amount, int24 tick, bool isLent) internal returns (uint256 id_) {
        vm.prank(who);
        (id_,) = pair.placeOrderTracked(true, tick, amount, isLent, address(0));
    }

    function _sized(int24 tick, uint128 size, bool isLent) internal view returns (uint128 size_) {
        size_ = size;
        if (!isLent) return size_;
        (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint256 capacity = onTick < inRange ? onTick : inRange;
        if (capacity < size_) size_ = uint128(capacity * 9 / 10);
        vm.assume(size_ > _minTokenAmount0());
    }

    function _fillAtTick(int24 tick, uint128 amountIn) internal {
        vm.prank(taker);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
    }

    function _order(uint256 id) internal view returns (Order memory o_) {
        o_ = IUniPoolPair(address(pair)).getOrder(id);
    }

    function _minTokenAmount0() internal view returns (uint128 m_) {
        (m_,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
    }

    function _restingValue(uint256 id, address who) internal returns (uint256 v_) {
        uint256 snap = vm.snapshotState();
        vm.prank(who);
        v_ = pair.cancelOrder(id, 0, false, address(0));
        vm.revertToState(snap);
    }

    function _snap(address who) internal view returns (Snap memory s_) {
        Ledger memory l = pair.ledger0();
        (, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(recipient, true);
        s_ = Snap({
            recipient0: token0.balanceOf(recipient),
            recipient1: token1.balanceOf(recipient),
            maker0: token0.balanceOf(who),
            position: shares,
            owner: address(0),
            orderBalance: l.orderBalance,
            supplyBalance: l.supplyBalance,
            totalSupplyShares: l.totalSupplyShares,
            lentOrderTotal: l.lentOrderTotal
        });
    }

    function _assertPoolNotShort() internal view {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        assertGe(token0.balanceOf(address(pair)), r0, "token0 short of its reserve");
        assertGe(token1.balanceOf(address(pair)), r1, "token1 short of its reserve");
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_sliceThenRest_paysOneWholeCancelLessTheKeptWei(uint256 amountOut, bool lent) public {
        int24 tick = _spotTick() - 5;
        uint128 size = _sized(tick, SIZE, lent);
        uint256 id = _place(maker, size, tick, lent);
        _fillAtTick(tick, uint128(uint256(3119e18) * size / SIZE));
        uint256 resting = _restingValue(id, maker);
        uint256 minAmount = _minTokenAmount0();
        vm.assume(resting > 2 * minAmount + 2);
        amountOut = bound(amountOut, minAmount + 1, resting - minAmount - 1);

        uint256 base = vm.snapshotState();
        vm.prank(maker);
        uint256 whole = pair.cancelOrder(id, 0, false, recipient);
        Snap memory afterWhole = _snap(maker);
        afterWhole.owner = _order(id).owner;
        _assertPoolNotShort();
        vm.revertToState(base);

        vm.prank(maker);
        uint256 first = pair.cancelOrder(id, amountOut, false, recipient);
        assertGt(first, 0, "a slice always moves value");
        _assertPoolNotShort();
        vm.prank(maker);
        uint256 second = pair.cancelOrder(id, 0, false, recipient);
        Snap memory afterSplit = _snap(maker);
        afterSplit.owner = _order(id).owner;
        _assertPoolNotShort();

        assertLe(first + second, whole, "slice + rest pays above one whole cancel");
        uint256 kept = whole - (first + second);
        assertLe(kept, 1, "slice + rest pays more than one wei under one whole cancel");
        assertEq(
            afterWhole.recipient0 - afterSplit.recipient0,
            kept,
            "the recipient holds the same token0, less the kept wei"
        );
        assertEq(afterSplit.recipient1, afterWhole.recipient1, "the recipient holds the same token1");
        assertEq(afterSplit.position, afterWhole.position, "the same re-homed position, if any");
        assertEq(afterSplit.owner, afterWhole.owner, "the order is pruned either way");
        assertEq(afterSplit.orderBalance, afterWhole.orderBalance, "the bucket releases the kept wei at its last exit");
        assertEq(afterSplit.supplyBalance, afterWhole.supplyBalance, "same supply bucket");
        assertEq(afterSplit.totalSupplyShares, afterWhole.totalSupplyShares, "same share count");
        assertEq(afterSplit.lentOrderTotal, afterWhole.lentOrderTotal, "same lent-order bucket");
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_amountOutAboveResting_reverts(uint256 amountOut, bool lent) public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, _sized(tick, SIZE, lent), tick, lent);
        uint256 resting = _restingValue(id, maker);
        amountOut = bound(amountOut, resting + 1, type(uint128).max);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.cancelOrder(id, amountOut, false, recipient);
        assertEq(_order(id).owner, maker, "the refused over-ask leaves the order untouched");
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_residueUnderMinimum_reverts(uint256 amountOut) public {
        int24 tick = _spotTick() - 5;
        uint256 id = _place(maker, SIZE, tick, false);
        uint256 resting = _restingValue(id, maker);
        uint256 minAmount = _minTokenAmount0();
        amountOut = bound(amountOut, resting - minAmount + 1, resting - 1);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.cancelOrder(id, amountOut, false, recipient);

        vm.prank(maker);
        uint256 atTheFloor = pair.cancelOrder(id, resting - minAmount, false, recipient);
        assertEq(atTheFloor, resting - minAmount, "the ask exactly at the floor is admitted");
        assertEq(_order(id).inputAmount, minAmount, "the residue rests exactly at the minimum");
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_zeroAmountOut_isWhole_lentAndNonLent(uint256 seed) public {
        bool lent = seed % 2 == 0;
        int24 tick = _spotTick() - 5;
        uint128 asked = uint128(bound(seed, 20_000e18, 60_000e18));
        uint128 size = _sized(tick, asked, lent);
        uint256 id = _place(maker, size, tick, lent);
        if (seed % 3 == 0) _fillAtTick(tick, uint128(bound(seed, 1e18, 4000e18) * size / asked));
        uint256 resting = _restingValue(id, maker);
        vm.assume(resting > 0);

        uint256 base = vm.snapshotState();
        vm.prank(maker);
        uint256 whole = pair.cancelOrder(id, 0, false, recipient);
        Snap memory afterWhole = _snap(maker);
        afterWhole.owner = _order(id).owner;
        vm.revertToState(base);

        vm.prank(maker);
        uint256 maximal = pair.cancelOrder(id, resting, false, recipient);
        Snap memory afterMaximal = _snap(maker);
        afterMaximal.owner = _order(id).owner;

        assertEq(maximal, whole, "the maximal slice reports the whole value");
        assertEq(afterMaximal.recipient0, afterWhole.recipient0, "same recipient wei");
        assertEq(afterMaximal.position, afterWhole.position, "same re-homed position");
        assertEq(afterMaximal.owner, afterWhole.owner, "same pruned slot");
        assertEq(afterMaximal.orderBalance, afterWhole.orderBalance, "same orderBalance");
        assertEq(afterMaximal.supplyBalance, afterWhole.supplyBalance, "same supplyBalance");
        assertEq(afterMaximal.totalSupplyShares, afterWhole.totalSupplyShares, "same totalSupplyShares");
        assertEq(afterMaximal.lentOrderTotal, afterWhole.lentOrderTotal, "same lentOrderTotal");
        _assertPoolNotShort();
    }

    function _runCancelAsSigner(uint256 id, uint256 amountOut, address to) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), data: abi.encode(id, amountOut, false, to)
        });
        Delegation memory d = Delegation({
            actions: actions,
            executor: taker,
            nonce: 1,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SIGNER_PK, IUniPoolPair(address(pair)).hashDelegation(signer, d));
        vm.prank(taker);
        pair.executeFor(signer, d, abi.encodePacked(r, s, v));
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_delegatedCancelOrder(uint256 amountOut, bool named) public {
        uint256 id = _place(signer, SIZE, _spotTick() - 5, false);
        uint256 resting = _restingValue(id, signer);
        amountOut = bound(amountOut, 0, resting - _minTokenAmount0());
        address paid = named ? recipient : signer;
        uint256 paidBefore = token0.balanceOf(paid);
        uint256 executorBefore = token0.balanceOf(taker);

        _runCancelAsSigner(id, amountOut, named ? recipient : address(0));

        assertEq(
            token0.balanceOf(paid) - paidBefore,
            amountOut == 0 ? resting : amountOut,
            "the signer's value goes to the named recipient, the signer when unnamed"
        );
        if (named) assertEq(token0.balanceOf(taker), executorBefore, "never the executor");
        assertEq(_order(id).owner, amountOut == 0 ? address(0) : signer, "pruned on a whole cancel, kept on a slice");
        _assertPoolNotShort();
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_cancelOrder_neverReachesALiquidityPosition(uint256 orderId, uint256 amountOut) public {
        int24 tick = _spotTick();
        vm.prank(maker);
        (uint128 shares,,) = pair.placeLiquidity(tick, SIZE, 0, 0, address(0));
        _fillAtTick(tick, 2711e18);
        amountOut = bound(amountOut, 0, type(uint128).max);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(orderId, amountOut, false, recipient);
        assertEq(
            IUniPoolPair(address(pair)).getLiquidityPosition(maker, tick).shares, shares, "the position is untouched"
        );
        _assertPoolNotShort();
    }
}

