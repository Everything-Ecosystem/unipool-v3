// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { FillTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";

contract UniPoolPairLockScenarioPricedLeftoverTwinsTest is UniPoolPairLockFixture {
    uint256 internal constant RAW0 = 10_000_370_000_000_007;
    uint256 internal constant RAW1 = 1_000_037_000_000;

    function setUp() public override {
        super.setUp();
        uint256 lpMinted = _deployPair(6, 6, RAW0, RAW1);
        _assertGenesisLock(RAW0, RAW1, lpMinted);
    }

    function _exitUnderAWall() internal returns (Exit memory e_, int24 tick_, uint128 fullIn_) {
        bool placed;
        (placed, tick_) = _placeOrder(false, false, 500);
        assertTrue(placed, "a token1 wall rests above the spot");
        (, fullIn_) = views.quoteFillTick(false, tick_, type(uint128).max / 2);
        e_ = _exitEveryone();
        _assertLeftover(e_);
        assertEq(uint256(e_.status), uint256(PRICED), "the lock slice of this cell still prices");
    }

    function _restoreDepthAndHarvest(Exit memory e, int24 tick) internal {
        (uint256 b0, uint256 b1) = views.previewMintBasis();
        uint256 scale = FixedPointMathLib.max(e.reserve0 / b0, e.reserve1 / b1) + 1;
        _mintAs(newcomer, b0 * scale, b1 * scale);
        (bool harvested, bytes4 selector) = _tryFillPart(false, tick, 10_000);
        assertTrue(
            harvested, string.concat("once the pre-exit depth is back, the wall harvests: ", vm.toString(selector))
        );
        _assertNotShort();
    }

    function _assertBothSwapsTrade() internal {
        (uint256 r0, uint256 r1) = views.getReserves();
        (bool swapped, bytes4 sel) = _swapOrRevertData(true, r0 / 100 + 1);
        assertTrue(swapped, string.concat("a priced leftover swaps token0 in: ", vm.toString(sel)));
        (swapped, sel) = _swapOrRevertData(false, r1 / 100 + 1);
        assertTrue(swapped, string.concat("and token1 in: ", vm.toString(sel)));
    }

    function _assertAnOrderRestsAndALoanPrices() internal {
        uint256 snapshot = vm.snapshotState();
        (, uint128 min1) = views.getMinTokenAmounts();
        _give(token1, maker, uint256(min1) * 10);
        int24 orderTick = _spotTick() + 3;
        vm.prank(maker);
        (,, bytes memory bookBatch) = pair.placeOrder(false, orderTick, min1 * 10, false, maker);
        OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        (bool priced, int24 loanTick) = _loanTick(true, 100);
        assertTrue(priced, "the band names a loan tick");
        (uint256 onTick, uint256 inRange) = views.getAvailableBorrow(loanTick, true);
        assertGt(FixedPointMathLib.min(onTick, inRange), 0, "and the priced leftover lends");
        vm.revertToStateAndDelete(snapshot);
    }

    function _reenterOnTheLeftover(Exit memory e) internal {
        (e.left0, e.left1) = views.getReserves();
        (e.leftBasis0, e.leftBasis1) = views.getMintBasis();
        (e.basis0, e.basis1) = (e.leftBasis0, e.leftBasis1);
        (e.reserve0, e.reserve1) = (e.left0, e.left1);
        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
    }

    function test_fillTick_wallOnAPricedButShallowLeftover_refusesTheFeeCommitUntilThePreExitDepthIsBack() public {
        (Exit memory e, int24 tick, uint128 fullIn) = _exitUnderAWall();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        views.quoteFillTick(false, tick, type(uint128).max / 2);
        _give(token0, trader, fullIn);
        vm.prank(trader);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        pair.fillTick(FillTickParams({ isToken0Out: false, tick: tick, amountIn: fullIn, amountOut: 0, to: trader }));

        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
        _restoreDepthAndHarvest(e, tick);
    }

    function test_swapPlaceOrderAndBorrow_onAPricedLeftover_tradeAndRestWhileTheWallHarvestRefusesTheFeeCommit()
        public
    {
        (Exit memory e, int24 tick,) = _exitUnderAWall();
        _assertBothSwapsTrade();
        (bool harvested, bytes4 selector) = _tryFillPart(false, tick, 5000);
        assertFalse(harvested, "the wall's harvest is refused on the shallow priced leftover");
        assertEq(selector, IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector, "typed fee-commit refusal");
        _assertAnOrderRestsAndALoanPrices();
        _reenterOnTheLeftover(e);
    }
}
