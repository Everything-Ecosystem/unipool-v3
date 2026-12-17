// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20Dec6 } from "./UniPoolPairFillTick.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;

contract UniPoolPairOrderOutputZeroSidesTest is UniPoolPairFillFixture {
    int24 internal constant LOW_TICK = -3000;
    int24 internal constant SIX_TICK = -1200;
    uint256 internal constant LENT_INDEX = 7 * RAY + 1;

    IUniPoolPair internal lowPair;
    MockERC20 internal lowToken1;
    IUniPoolPair internal sixPair;
    MockERC20 internal sixToken1;

    function setUp() public override {
        super.setUp();
        _createLowPair();
        _createSixPair();
    }

    function test_placeOrder_token1SellWorthZeroAtTheTickPriceRevertsOrderOutputZero() public {
        _assertToken1SellOutputZeroEdge(lowPair, lowToken1, LOW_TICK);
    }

    function test_placeOrder_token1SellWorthZeroInTheSixDecimalToken0RevertsOrderOutputZero() public {
        (,,,, uint64 precision0, uint64 precision1) = sixPair.getCurveParams();
        assertEq(precision0, 1e12, "arrangement: token0 has six decimals");
        assertEq(precision1, 1, "arrangement: token1 has eighteen decimals");
        (, uint128 min1) = sixPair.getMinTokenAmounts();
        assertGt(
            Sweep._outToIn(false, min1, _priceAt(SIX_TICK), 1, 1),
            0,
            "arrangement: on an 18/18 pair the same minimum would buy output"
        );
        _assertToken1SellOutputZeroEdge(sixPair, sixToken1, SIX_TICK);
    }

    function test_placeOrder_lentToken1SellWhoseOfferBuysOutputButWhoseImageDoesNotRevertsOrderOutputZero() public {
        UniPoolPairFillHarness(address(lowPair)).forceSupplyIndex(false, LENT_INDEX);
        uint128 offer = _smallestValuedToken1Sell(lowPair, LOW_TICK);
        uint256 image = SupplyIndex._toUnderlying(SupplyIndex._toShares(offer, LENT_INDEX), LENT_INDEX);
        (, uint128 min1) = lowPair.getMinTokenAmounts();
        assertGt(_output(lowPair, LOW_TICK, offer), 0, "arrangement: the offer buys output at B");
        assertEq(_output(lowPair, LOW_TICK, image), 0, "arrangement: its share image buys none");
        assertGe(image, min1, "arrangement: the image clears the minimum");
        _fund(lowToken1, address(lowPair), 2 * uint256(offer));

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        lowPair.placeOrder(false, LOW_TICK, offer, true, address(0));

        vm.prank(maker);
        (, uint128 rested) = lowPair.placeOrderTracked(false, LOW_TICK, offer, false, address(0));
        assertEq(rested, offer, "the same offer rests non-lent, where the escrow is the offer");
    }

    function _assertToken1SellOutputZeroEdge(IUniPoolPair target, MockERC20 input, int24 tick) internal {
        uint128 threshold = _smallestValuedToken1Sell(target, tick);
        (, uint128 min1) = target.getMinTokenAmounts();
        assertGe(threshold - 1, min1, "arrangement: the worthless offer clears the minimum");
        assertEq(_output(target, tick, threshold - 1), 0, "arrangement: one wei under converts to no output");
        assertEq(_output(target, tick, threshold), 1, "arrangement: the threshold converts to one output unit");
        _fund(input, address(target), 2 * uint256(threshold));

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        target.placeOrder(false, tick, threshold - 1, false, address(0));

        vm.prank(maker);
        (uint256 id, uint128 rested) = target.placeOrderTracked(false, tick, threshold, false, address(0));
        assertEq(rested, threshold, "the one-unit offer rests whole");
        assertEq(target.getOrder(id).tick, tick, "the one-unit offer rests at the tick");
    }

    function _smallestValuedToken1Sell(IUniPoolPair target, int24 tick) internal view returns (uint128 amount_) {
        (,,,, uint64 precision0, uint64 precision1) = target.getCurveParams();
        uint256 b = _priceAt(tick);
        amount_ = uint128((uint256(precision0) * WAD + uint256(precision1) * b - 1) / (uint256(precision1) * b));
    }

    function _output(IUniPoolPair target, int24 tick, uint256 amount) internal view returns (uint256 output_) {
        (,,,, uint64 precision0, uint64 precision1) = target.getCurveParams();
        output_ = Sweep._outToIn(false, amount, _priceAt(tick), precision0, precision1);
    }

    function _priceAt(int24 tick) internal pure returns (uint256 price_) {
        price_ = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
    }

    function _createLowPair() internal {
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        (MockERC20 lowToken0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        lowToken1 = t1;
        uint128 genesis0 = 1e18;
        uint128 genesis1 = uint128(uint256(genesis0) * WAD * 1015 / 1000 / _priceAt(LOW_TICK));
        lowToken0.mint(owner, genesis0);
        lowToken0.approve(address(factory), type(uint256).max);
        lowToken1.mint(owner, genesis1);
        lowToken1.approve(address(factory), type(uint256).max);
        lowPair = _open(address(lowToken0), address(lowToken1), genesis0, genesis1);
        IUniPoolPair[] memory low = new IUniPoolPair[](1);
        low[0] = lowPair;
        factory.setMinTokenAmount(false, FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR, low);
    }

    function _createSixPair() internal {
        sixToken1 = new MockERC20("Mock E", "MCKE");
        MockERC20Dec6 sixToken0 = new MockERC20Dec6();
        while (address(sixToken0) > address(sixToken1)) {
            sixToken0 = new MockERC20Dec6();
        }
        uint128 genesis1 = 1e27;
        uint128 genesis0 = uint128(_priceAt(SIX_TICK) * 1000 / 1015 * genesis1 / WAD / 1e12);
        sixToken0.mint(owner, genesis0);
        sixToken0.approve(address(factory), type(uint256).max);
        sixToken1.mint(owner, genesis1);
        sixToken1.approve(address(factory), type(uint256).max);
        sixPair = _open(address(sixToken0), address(sixToken1), genesis0, genesis1);
    }

    function _open(address t0, address t1, uint128 genesis0, uint128 genesis1) internal returns (IUniPoolPair pair_) {
        (pair_,) = createOpenPairWithConfig(
            factory, t0, t1, _tier(), genesis0, genesis1, lp, atMinTickBuffer(factory, _tier(), _pairConfig())
        );
    }

    function _fund(MockERC20 token, address spender, uint256 amount) internal {
        token.mint(maker, amount);
        vm.prank(maker);
        token.approve(spender, type(uint256).max);
    }
}
