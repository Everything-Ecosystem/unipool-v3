// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FillTickParams, TickFill } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using OrderBook for IUniPoolPairCore;

contract UniPoolPairFillTickSpreadGuardSellAnchorTest is UniPoolPairFillFixture {
    uint256 internal constant BPS = 10_000;
    uint128 internal constant DISPLACING_SELL_IN = 360_000e18;

    address internal filler = address(0xF177);

    function _place(bool inputIsToken0, uint128 inputAmount, int24 tick) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, inputAmount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        IUniPoolPairCore(address(pair)).placeOrderTracked(inputIsToken0, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function _fundFiller(uint128 amount) internal {
        token0.mint(filler, amount);
        token1.mint(filler, amount);
        vm.startPrank(filler);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _setTolerance(uint16 tolBps) internal {
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(tolBps, only);
    }

    function _fillParams(bool isToken0Out, int24 tick, uint128 amountIn)
        internal
        view
        returns (FillTickParams memory params_)
    {
        params_ = FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: filler });
    }

    function _sellAnchorDisplacementBps() internal returns (uint256 dBps_) {
        pair.updateState();
        (, uint256 priceSell) = IUniPoolPair(address(pair)).getPriceBand();
        uint256 spot = pair.spotWad();
        assertGt(spot, priceSell, "a token1-out swap left the spot above the lagged sell anchor");
        dBps_ = (spot - priceSell) * BPS / priceSell;
    }

    function _displaceAboveTheSellAnchor() internal returns (uint256 dBps_) {
        vm.warp(vm.getBlockTimestamp() + 1);
        _crashToken0In(DISPLACING_SELL_IN);
        vm.warp(vm.getBlockTimestamp() + 1);
        dBps_ = _sellAnchorDisplacementBps();
    }

    function _expectToken1OutFillRefused(int24 tick, uint128 offer) internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        IUniPoolPair(address(pair)).quoteFillTick(false, tick, offer);
        vm.prank(filler);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        pair.fillTick(_fillParams(false, tick, offer));
    }

    function test_fillTick_token1OutPastTheLaggedSellAnchor_revertsExcessiveSpreadUntilTheAnchorDecays() public {
        int24 wallTick = _spotTick() + 40;
        int24 healTick = _spotTick() - 40;
        _place(false, 5000e18, wallTick);
        _place(true, 5000e18, healTick);
        _fundFiller(1_000_000e18);

        uint256 dBps = _displaceAboveTheSellAnchor();
        assertGt(dBps, 3 * FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, "the displacement is over three tolerances");
        assertLt(dBps, DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, "the displacing swap passed its own guard");
        _setTolerance(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS);

        _expectToken1OutFillRefused(wallTick, 1e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(false, 1e18);

        (uint128 healQuoted,) = IUniPoolPair(address(pair)).quoteFillTick(true, healTick, 1000e18);
        vm.prank(filler);
        (uint128 healOut,) = pair.fillTick(_fillParams(true, healTick, 1000e18));
        assertGt(healOut, 0, "a token0-out fill, whose anchor priceBuy tracks the spot, still lands");
        assertEq(healOut, healQuoted, "the healing fill delivers its quote");

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY / 2);
        _expectToken1OutFillRefused(wallTick, 1e18);

        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        (uint128 quotedOut, uint128 quotedIn) = IUniPoolPair(address(pair)).quoteFillTick(false, wallTick, 1e18);
        vm.prank(filler);
        (uint128 out, uint128 used) = pair.fillTick(_fillParams(false, wallTick, 1e18));
        assertGt(out, 0, "once priceSell decayed to the spot the token1-out fill lands");
        assertEq(out, quotedOut, "the recovered fill delivers its quoted output");
        assertEq(used, quotedIn, "the recovered fill charges its quoted input");
    }

    function test_fillTicks_aRefusedWallSecondInTheBatch_revertsTheWholeBatch() public {
        int24 nearTick = _spotTick() + 20;
        int24 farTick = _spotTick() + 60;
        _place(false, 1e18, nearTick);
        _place(false, 600_000e18, farTick);
        _fundFiller(10_000_000e18);

        uint256 dBps = _displaceAboveTheSellAnchor();
        _setTolerance(uint16(dBps + 2));

        (uint128 nearOut,) = IUniPoolPair(address(pair)).quoteFillTick(false, nearTick, 10e18);
        assertEq(nearOut, 1e18, "alone, the near wall fills inside the tolerance");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        IUniPoolPair(address(pair)).quoteFillTick(false, farTick, 9_000_000e18);

        TickFill[] memory fills = new TickFill[](2);
        fills[0] = TickFill({ tick: nearTick, amountOut: 0 });
        fills[1] = TickFill({ tick: farTick, amountOut: 0 });
        uint256 token0Before = token0.balanceOf(filler);
        uint256 token1Before = token1.balanceOf(filler);
        vm.prank(filler);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        pair.fillTicks(false, 9_000_000e18, fills, filler);
        assertEq(token0.balanceOf(filler), token0Before, "the batch charged nothing");
        assertEq(token1.balanceOf(filler), token1Before, "the batch delivered nothing");

        vm.prank(filler);
        (uint128 out,) = pair.fillTick(_fillParams(false, nearTick, 10e18));
        assertEq(out, 1e18, "the near wall the batch would have filled first still rests whole");
    }
}
