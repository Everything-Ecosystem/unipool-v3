// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairSwapSpreadGuardWallsTest is UniPoolPairFillFixture {
    uint128 internal constant BUY_IN = 400_000e18;
    uint128 internal constant BUY_IN_PAST_WALL = 1_400_000e18;
    uint128 internal constant TOKEN0_WALL = 1_000_000e18;

    uint128 internal constant SELL_IN = 1_200_000e18;
    uint128 internal constant SELL_IN_PAST_WALL = 3_000_000e18;
    uint128 internal constant TOKEN1_WALL = 600_000e18;

    function setUp() public override {
        super.setUp();
        assertEq(
            IUniPoolPair(address(pair)).getSwapPriceToleranceBps(),
            DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS,
            "setup: the guard runs at the default tolerance"
        );
        assertEq(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, 1000, "setup: the default tolerance is 1000 bps");
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _placeWall(bool inputIsToken0, uint128 amount, int24 tick) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, amount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(inputIsToken0, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _armTaker(bool isToken0Out, uint128 amountIn) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.prank(taker);
        tin.approve(address(pair), type(uint256).max);
    }

    function _params(bool isToken0Out, uint128 amountIn) internal view returns (SwapParams memory params_) {
        params_ =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" });
    }

    function _assertBothRefuse(bool isToken0Out, uint128 amountIn) internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        _view().quoteAmountOut(isToken0Out, amountIn);

        _armTaker(isToken0Out, amountIn);
        vm.prank(taker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        pair.swap(_params(isToken0Out, amountIn));
    }

    function _assertWallAbsorbedSwapLands(bool isToken0Out, uint128 amountIn) internal {
        (uint128 quoted, uint256 wallOut,,) = _view().quoteAmountOut(isToken0Out, amountIn);
        assertGt(wallOut, 0, "the quote routes the flow through the wall");

        MockERC20 tout = isToken0Out ? token0 : token1;
        uint256 before = tout.balanceOf(taker);
        _armTaker(isToken0Out, amountIn);
        vm.prank(taker);
        pair.swap(_params(isToken0Out, amountIn));
        assertEq(tout.balanceOf(taker) - before, quoted, "the guarded wall-filling swap delivers its quote");

        uint256 spot = pair.spotWad();
        (, uint256 priceBuy, uint256 priceSell) = _band();
        uint256 anchor = isToken0Out ? priceBuy : priceSell;
        uint256 diff = spot > anchor ? spot - anchor : anchor - spot;
        uint256 base = spot < anchor ? spot : anchor;
        assertLe(diff * 10_000, 1000 * base, "the committed spot sits inside the tolerance of the lagged anchor");
    }

    function _band() internal view returns (uint256 spot_, uint256 priceBuy_, uint256 priceSell_) {
        spot_ = pair.spotWad();
        (priceBuy_, priceSell_) = _view().getPriceBand();
    }

    function test_swap_wallAbsorbsABuyTheGuardRefusesCurveOnly() public {
        _assertBothRefuse(true, BUY_IN);

        _placeWall(true, TOKEN0_WALL, _spotTick());

        _assertBothRefuse(true, BUY_IN_PAST_WALL);
        _assertWallAbsorbedSwapLands(true, BUY_IN);
    }

    function test_swap_wallAbsorbsASellTheGuardRefusesCurveOnly() public {
        _assertBothRefuse(false, SELL_IN);

        _placeWall(false, TOKEN1_WALL, _spotTick() + 1);

        _assertBothRefuse(false, SELL_IN_PAST_WALL);
        _assertWallAbsorbedSwapLands(false, SELL_IN);
    }
}
