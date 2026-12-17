// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { FillTickParams, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLendBorrowCapFixture } from "./UniPoolPairLendBorrowCap.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

/// @notice Every leg an order exit pays goes to the named recipient — cash, filled output, an auto-flip order's
/// two-token redemption — while the order itself and a re-homed position stay the maker's; `address(0)` names the
/// caller.
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairOrderExitRecipientTest is UniPoolPairLendBorrowCapFixture {
    uint128 internal constant SIZE = 100e18;

    address internal recipient = address(0x5EC1);

    address internal recipient2 = address(0x5EC2);

    struct Balances {
        uint256 t0;
        uint256 t1;
    }

    uint128 internal constant LENT = 100e18;

    address internal rehomeTo = address(0xD1);

    function _balances(address who) internal view returns (Balances memory b_) {
        b_ = Balances({ t0: token0.balanceOf(who), t1: token1.balanceOf(who) });
    }

    /// @dev A taker sells `amountIn` of token1 into the token0-input wall resting at `tick`.
    function _fillAtTick(int24 tick, uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }));
        vm.stopPrank();
    }

    /// @dev A lent order whose escrow is borrowed out to the side cap, so its exit can only re-home.
    function _lentOrderAtCap() internal returns (uint256 lentId) {
        _openRegime();
        lentId = _place(maker, true, SIZE, _spotTick() - 4, true);
        _ladderT0To(IUniPoolPair(address(pair)).getSideCap(true));
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
    }

    function test_cancelOrder_paysTheRestingCashToTheRecipient() public {
        uint256 id = _place(maker, true, SIZE, _spotTick() - 4, false);
        Balances memory makerBefore = _balances(maker);
        Balances memory recBefore = _balances(recipient);

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, false, recipient);

        assertEq(cancelled, SIZE, "the whole resting principal is paid");
        assertEq(token0.balanceOf(recipient) - recBefore.t0, SIZE, "paid to the recipient");
        assertEq(token0.balanceOf(maker), makerBefore.t0, "nothing to the maker");
        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, address(0), "the order left the book");
    }

    function test_cancelOrder_zeroRecipientIsTheCaller() public {
        uint256 id = _place(maker, true, SIZE, _spotTick() - 4, false);
        uint256 before = token0.balanceOf(maker);

        vm.prank(maker);
        pair.cancelOrder(id, 0, false, address(0));

        assertEq(token0.balanceOf(maker) - before, SIZE, "address(0) names the caller");
    }

    function test_cancelOrder_onlyTheMakerCanCancel_whoeverIsNamed() public {
        uint256 id = _place(maker, true, SIZE, _spotTick() - 4, false);

        vm.prank(recipient);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(id, 0, false, recipient);

        vm.prank(recipient);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.collectOrder(id, maker);
    }

    function test_cancelOrder_sliceIsPaidToTheRecipient_andTheRestKeptForTheMaker() public {
        uint256 id = _place(maker, true, SIZE, _spotTick() - 4, false);
        uint256 recBefore = token0.balanceOf(recipient);
        uint256 makerBefore = token0.balanceOf(maker);

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 40e18, false, recipient);

        assertEq(cancelled, 40e18, "the slice");
        assertEq(token0.balanceOf(recipient) - recBefore, 40e18, "the slice is paid to the recipient");
        assertEq(token0.balanceOf(maker), makerBefore, "nothing to the maker");
        Order memory rest = IUniPoolPair(address(pair)).getOrder(id);
        assertEq(rest.owner, maker, "the rest keeps resting, still the maker's");
        assertEq(rest.inputAmount, SIZE - 40e18, "at the lowered anchor");
    }

    function test_cancelOrder_partiallyFilled_paysBothLegsToTheRecipient() public {
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, SIZE, tick, false);
        _fillAtTick(tick, 20e18);
        Balances memory makerBefore = _balances(maker);
        Balances memory recBefore = _balances(recipient);

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, false, recipient);

        assertGt(cancelled, 0, "some principal still rested");
        assertLt(cancelled, SIZE, "part of it was filled");
        assertEq(token0.balanceOf(recipient) - recBefore.t0, cancelled, "the resting input goes to the recipient");
        assertGt(token1.balanceOf(recipient) - recBefore.t1, 0, "the filled output goes to the recipient too");
        assertEq(token0.balanceOf(maker), makerBefore.t0, "no input to the maker");
        assertEq(token1.balanceOf(maker), makerBefore.t1, "no output to the maker");
    }

    function test_collectOrder_paysTheFilledOutputToTheRecipient_andTheOrderStaysTheMakers() public {
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, SIZE, tick, false);
        _fillAtTick(tick, 20e18);
        Balances memory makerBefore = _balances(maker);
        Balances memory recBefore = _balances(recipient);

        vm.prank(maker);
        (uint256 collected,) = pair.collectOrder(id, recipient);

        assertGt(collected, 0, "there was filled output");
        assertEq(token1.balanceOf(recipient) - recBefore.t1, collected, "paid to the recipient");
        assertEq(token1.balanceOf(maker), makerBefore.t1, "nothing to the maker");
        assertEq(token0.balanceOf(recipient), recBefore.t0, "a collect returns no input");
        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, maker, "the order is still the maker's");
    }

    function test_cancelLent_rehomeCreditsTheMakersPosition_notTheRecipients() public {
        uint256 lentId = _lentOrderAtCap();
        Order memory order = IUniPoolPair(address(pair)).getOrder(lentId);
        Balances memory makerBefore = _balances(maker);
        Balances memory recBefore = _balances(recipient);

        (address supplyToken0,) = IUniPoolPair(address(pair)).getSupplyTokens();
        vm.expectEmit(supplyToken0);
        emit IERC20.Transfer(address(0), maker, order.inputShares);
        vm.expectEmit(true, false, false, true, address(pair));
        emit IUniPoolPairCore.Supplied(maker, true, SIZE, order.inputShares);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(lentId, 0, false, recipient);

        assertEq(cancelled, 0, "nothing paid real on a re-home");
        assertEq(token0.balanceOf(recipient), recBefore.t0, "no cash to the recipient");
        assertEq(token0.balanceOf(maker), makerBefore.t0, "no cash to the maker");
        (uint128 makerRaw, uint128 makerShares,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertEq(makerRaw, SIZE, "the whole resting principal is the maker's raw");
        assertEq(makerShares, order.inputShares, "the whole share stack moved to the maker's position");
        (uint128 recRaw, uint128 recShares,) = IUniPoolPair(address(pair)).getSupplyPosition(recipient, true);
        assertEq(recRaw, 0, "nothing on the recipient's position");
        assertEq(recShares, 0, "no shares on the recipient's position");
        assertEq(IUniPoolPair(address(pair)).getOrder(lentId).owner, address(0), "the order left the book");
    }

    function test_cancelLentPartial_rehomesTheSliceOnTheMakersPosition_notTheRecipients() public {
        uint256 lentId = _lentOrderAtCap();

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(lentId, 40e18, false, recipient);

        assertEq(cancelled, 0, "nothing paid real on a re-homed slice");
        (uint128 makerRaw, uint128 makerShares,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
        assertGt(makerRaw, 0, "the slice's principal is the maker's raw");
        assertGe(makerRaw, makerShares, "a position's raw never sits below its shares");
        (uint128 recRaw,,) = IUniPoolPair(address(pair)).getSupplyPosition(recipient, true);
        assertEq(recRaw, 0, "nothing on the recipient's position");
        assertEq(IUniPoolPair(address(pair)).getOrder(lentId).owner, maker, "the rest keeps resting, the maker's");
    }

    function test_closeLiquidity_whole_paysBothTokensToTheRecipient_andThePositionEmpties() public {
        int24 tick = _spotTick();
        token0.mint(maker, SIZE);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, SIZE, 0, 0, address(0));
        vm.stopPrank();
        _fillAtTick(tick, 20e18);
        Balances memory makerBefore = _balances(maker);
        Balances memory recBefore = _balances(recipient);

        vm.prank(maker);
        (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, 1e18, recipient);

        assertGt(paid0, 0, "some token0 still rested");
        assertGt(paid1, 0, "the flipped leg is paid");
        assertEq(token0.balanceOf(recipient) - recBefore.t0, paid0, "the token0 leg goes to the recipient");
        assertEq(token1.balanceOf(recipient) - recBefore.t1, paid1, "the token1 leg goes to the recipient");
        assertEq(token0.balanceOf(maker), makerBefore.t0, "nothing to the maker");
        assertEq(token1.balanceOf(maker), makerBefore.t1, "nothing to the maker");
        assertEq(IUniPoolPair(address(pair)).getLiquidityPosition(maker, tick).shares, 0, "the position emptied");
    }

    function test_closeLiquidity_fraction_paysBothTokensToTheRecipient_andThePositionStaysTheMakers() public {
        int24 tick = _spotTick();
        token0.mint(maker, SIZE);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint128 shares,,) = pair.placeLiquidity(tick, SIZE, 0, 0, address(0));
        vm.stopPrank();
        _fillAtTick(tick, 20e18);
        Balances memory makerBefore = _balances(maker);
        Balances memory recBefore = _balances(recipient);

        vm.prank(maker);
        (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, 0.5e18, recipient);

        assertEq(token0.balanceOf(recipient) - recBefore.t0, paid0, "the token0 leg goes to the recipient");
        assertEq(token1.balanceOf(recipient) - recBefore.t1, paid1, "the token1 leg goes to the recipient");
        assertGt(paid0 + paid1, 0, "half the position is paid");
        assertEq(token0.balanceOf(maker), makerBefore.t0, "nothing to the maker");
        assertEq(token1.balanceOf(maker), makerBefore.t1, "nothing to the maker");
        assertEq(
            IUniPoolPair(address(pair)).getLiquidityPosition(maker, tick).shares,
            shares - shares / 2,
            "the rest is still the maker's"
        );
    }

    function test_exitRecipient_isNamedByEachDoor_withinOneTransaction() public {
        int24 tick = _spotTick();
        uint256 first = _place(address(this), true, SIZE, tick - 4, false);
        uint256 second = _place(address(this), true, SIZE, tick - 2, false);
        uint256 third = _place(address(this), true, SIZE, tick, false);
        _fillAtTick(tick, 20e18);
        Balances memory selfBefore = _balances(address(this));
        Balances memory rec1Before = _balances(recipient);
        Balances memory rec2Before = _balances(recipient2);

        pair.cancelOrder(first, 0, false, recipient);
        pair.cancelOrder(second, 0, false, recipient2);
        pair.collectOrder(third, address(0));

        assertEq(token0.balanceOf(recipient) - rec1Before.t0, SIZE, "the first door paid its own recipient");
        assertEq(token0.balanceOf(recipient2) - rec2Before.t0, SIZE, "the second door paid its own recipient");
        assertGt(token1.balanceOf(address(this)) - selfBefore.t1, 0, "the unnamed collect paid the caller");
        assertEq(token1.balanceOf(recipient), rec1Before.t1, "nothing rode the first door's name");
        assertEq(token1.balanceOf(recipient2), rec2Before.t1, "nothing rode the second door's name");
    }

    function _rehomeLentOrderAtCap() internal returns (uint256 id_) {
        _openRegime();
        id_ = _place(maker, true, LENT, _spotTick() - 4, true);
        _ladderT0To(IUniPoolPair(address(pair)).getSideCap(true));
        vm.warp(vm.getBlockTimestamp() + 12 days);
        pair.updateState();
    }

    function _rehomed() internal view returns (uint128 raw_, uint128 shares_) {
        (raw_, shares_,) = IUniPoolPair(address(pair)).getSupplyPosition(maker, true);
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_sliceThenRest_equalsWhole_onTheRehomePath(uint256 amountOut) public {
        uint256 id = _rehomeLentOrderAtCap();
        (uint128 minAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        amountOut = bound(amountOut, minAmount + 1, LENT - minAmount - 1);

        uint256 base = vm.snapshotState();
        vm.prank(maker);
        uint256 whole = pair.cancelOrder(id, 0, false, rehomeTo);
        (uint128 wholeRaw, uint128 wholeShares) = _rehomed();
        uint256 wholeCash = token0.balanceOf(rehomeTo);
        address wholeOwner = IUniPoolPair(address(pair)).getOrder(id).owner;
        vm.revertToState(base);

        vm.prank(maker);
        uint256 first = pair.cancelOrder(id, amountOut, false, rehomeTo);
        vm.prank(maker);
        uint256 second = pair.cancelOrder(id, 0, false, rehomeTo);
        (uint128 splitRaw, uint128 splitShares) = _rehomed();

        assertEq(whole, 0, "the whole cancel re-homes: nothing is paid real");
        assertEq(first, 0, "the slice re-homes too");
        assertEq(second, 0, "so does the rest");
        assertEq(token0.balanceOf(rehomeTo), wholeCash, "no cash leaves on either route");
        assertEq(splitRaw, wholeRaw, "the same raw principal lands on the maker's position");
        assertEq(splitShares, wholeShares, "the same share stack lands on it");
        (uint128 namedRaw, uint128 namedShares,) = IUniPoolPair(address(pair)).getSupplyPosition(rehomeTo, true);
        assertEq(uint256(namedRaw) + namedShares, 0, "nothing lands on the named recipient");
        assertEq(IUniPoolPair(address(pair)).getOrder(id).owner, wholeOwner, "the order is pruned either way");
    }
}
