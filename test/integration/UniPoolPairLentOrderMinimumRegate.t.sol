// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLentOrderMinimumRegateTest is UniPoolPairFillFixture {
    uint256 internal constant GROWN_INDEX = 3 * RAY + 7;

    function test_placeOrder_token0LentOfferAtTheMinimumWhoseImageFallsUnderItRevertsBelowMinimum() public {
        _assertTheMinimumIsRegatedOnTheImage(true);
    }

    function test_placeOrder_token1LentOfferAtTheMinimumWhoseImageFallsUnderItRevertsBelowMinimum() public {
        _assertTheMinimumIsRegatedOnTheImage(false);
    }

    function _assertTheMinimumIsRegatedOnTheImage(bool isToken0) internal {
        pair.forceSupplyIndex(isToken0, GROWN_INDEX);
        uint128 minimum = _minimum(isToken0);
        assertGt(SupplyIndex._toShares(minimum, GROWN_INDEX), 0, "arrangement: the minimum mints shares");
        assertLt(_image(minimum), minimum, "arrangement: the minimum's share image falls under it");
        uint128 offer = _smallestLentOfferAtTheMinimum(minimum);
        int24 tick = isToken0 ? _spotTick() - 1 : _spotTick() + 1;
        _fund(isToken0, uint256(minimum) * 2 + offer);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrder(isToken0, tick, minimum, true, address(0));

        vm.prank(maker);
        (, uint128 restedPlain) = pair.placeOrderTracked(isToken0, tick, minimum, false, address(0));
        assertEq(restedPlain, minimum, "the same offer rests non-lent, where nothing is quantized");

        assertLt(_image(offer - 1), minimum, "one wei less still images under the minimum");
        vm.prank(maker);
        (uint256 id, uint128 rested) = pair.placeOrderTracked(isToken0, tick, offer, true, address(0));
        assertEq(rested, _image(offer), "the lent order escrows its share image");
        assertGe(rested, minimum, "the escrowed image clears the minimum");
        assertEq(IUniPoolPair(address(pair)).getOrder(id).inputAmount, rested, "the record holds the image");
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        assertEq(l.lentOrderTotal, rested, "the lend budget books the image only");
        assertEq(l.orderBalance, uint256(minimum) + rested, "custody holds the plain offer and the lent image");
    }

    function _minimum(bool isToken0) internal view returns (uint128 minimum_) {
        (uint128 min0, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        minimum_ = isToken0 ? min0 : min1;
    }

    function _image(uint256 offer) internal pure returns (uint256 image_) {
        image_ = SupplyIndex._toUnderlying(SupplyIndex._toShares(offer, GROWN_INDEX), GROWN_INDEX);
    }

    function _smallestLentOfferAtTheMinimum(uint128 minimum) internal pure returns (uint128 offer_) {
        offer_ = minimum;
        while (_image(offer_) < minimum) {
            ++offer_;
        }
    }

    function _fund(bool isToken0, uint256 amount) internal {
        MockERC20 token = isToken0 ? token0 : token1;
        token.mint(maker, amount);
        vm.prank(maker);
        token.approve(address(pair), type(uint256).max);
    }
}
