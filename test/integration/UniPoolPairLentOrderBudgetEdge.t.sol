// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLentOrderBudgetEdgeTest is UniPoolPairFillFixture {
    uint32 internal constant LEND_FACTOR_BPS = 1;
    uint256 internal constant BPS = 10_000;

    function test_placeOrder_token0LentOrderFillingTheLendBudgetToTheWeiIsAdmittedAndOneWeiMoreReverts() public {
        _assertTheBudgetAdmitsToTheWei(true);
    }

    function test_placeOrder_token1LentOrderFillingTheLendBudgetToTheWeiIsAdmittedAndOneWeiMoreReverts() public {
        _assertTheBudgetAdmitsToTheWei(false);
    }

    function _assertTheBudgetAdmitsToTheWei(bool isToken0) internal {
        vm.prank(address(factory));
        pair.setLendFactor(isToken0, LEND_FACTOR_BPS);
        pair.updateState();
        Ledger memory l = _ledger(isToken0);
        assertEq(l.supplyIndex, RAY, "arrangement: a share-exact supply index");
        uint256 budget = uint256(LEND_FACTOR_BPS) * l.pricingReserve / BPS;
        uint256 occupied = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
        uint128 room = uint128(budget - occupied);
        uint128 minimum = _minimum(isToken0);
        assertGe(room, minimum, "arrangement: the budget's room admits a minimum order");
        int24 tick = isToken0 ? _spotTick() - 2 : _spotTick() + 2;
        _fund(isToken0, 3 * uint256(room) + 2 * uint256(minimum));

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.placeOrder(isToken0, tick, room + 1, true, address(0));

        vm.prank(maker);
        (uint256 id, uint128 rested) = pair.placeOrderTracked(isToken0, tick, room, true, address(0));
        assertEq(rested, room, "the order filling the room rests whole");
        assertTrue(IUniPoolPair(address(pair)).getOrder(id).isLent, "the order is admitted lent");
        Ledger memory filled = _ledger(isToken0);
        assertEq(filled.pricingReserve, l.pricingReserve, "the placement moved no pricing reserve");
        assertEq(
            uint256(filled.lentOrderTotal) + filled.lentCollatTotal + filled.supplyBalance,
            budget,
            "the lend budget is occupied to the wei"
        );

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        pair.placeOrder(isToken0, tick, minimum, true, address(0));

        vm.prank(maker);
        (, uint128 restedPlain) = pair.placeOrderTracked(isToken0, tick, minimum, false, address(0));
        assertEq(restedPlain, minimum, "a non-lent order is not gated by the lend budget");
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _minimum(bool isToken0) internal view returns (uint128 minimum_) {
        (uint128 min0, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        minimum_ = isToken0 ? min0 : min1;
    }

    function _fund(bool isToken0, uint256 amount) internal {
        MockERC20 token = isToken0 ? token0 : token1;
        token.mint(maker, amount);
        vm.prank(maker);
        token.approve(address(pair), type(uint256).max);
    }
}
