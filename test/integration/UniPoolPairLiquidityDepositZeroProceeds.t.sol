// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { OrderPlacement } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairLiquidityDepositZeroProceedsTest is UniPoolPairFillFixture {
    int24 internal constant HIGH_TICK = 3600;
    int24 internal constant LOW_TICK = -3000;

    IUniPoolPair internal lowPair;
    MockERC20 internal lowToken0;
    MockERC20 internal lowToken1;

    function setUp() public override {
        super.setUp();
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        (lowToken0, lowToken1) = address(a) < address(b) ? (a, b) : (b, a);
        uint128 genesis0 = 1e18;
        uint128 genesis1 = uint128(uint256(genesis0) * WAD * 1015 / 1000 / _priceAt(LOW_TICK));
        lowToken0.mint(owner, genesis0);
        lowToken1.mint(owner, genesis1);
        lowToken0.approve(address(factory), type(uint256).max);
        lowToken1.approve(address(factory), type(uint256).max);
        (lowPair,) = createOpenPairWithConfig(
            factory,
            address(lowToken0),
            address(lowToken1),
            _tier(),
            genesis0,
            genesis1,
            lp,
            atMinTickBuffer(factory, _tier(), _pairConfig())
        );
        IUniPoolPair[] memory low = new IUniPoolPair[](1);
        low[0] = lowPair;
        factory.setMinTokenAmount(false, FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR, low);
        _fund(token0, address(pair));
        _fund(lowToken1, address(lowPair));
    }

    function test_placeLiquidity_token0DepositWorthZeroAtTheTickPriceRevertsOrderOutputZero() public {
        uint128 amount = _smallestValuedDeposit(true) - 1;
        _assertPassesTheMinimum(true, amount);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        pair.placeLiquidity(HIGH_TICK, amount, 0, 0, address(0));
    }

    function test_placeLiquidity_token1DepositWorthZeroAtTheTickPriceRevertsOrderOutputZero() public {
        uint128 amount = _smallestValuedDeposit(false) - 1;
        _assertPassesTheMinimum(false, amount);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        lowPair.placeLiquidity(LOW_TICK, 0, amount, 0, address(0));
    }

    function test_placeLiquidity_token0DepositWorthOneUnitAtTheTickPriceIsAccepted() public {
        uint128 amount = _smallestValuedDeposit(true);
        vm.prank(maker);
        (uint128 shares, uint128 pulled0, uint128 pulled1) = pair.placeLiquidity(HIGH_TICK, amount, 0, 0, address(0));
        assertGt(shares, 0, "the deposit minted shares");
        assertEq(pulled0, amount, "the whole offer was pulled");
        assertEq(pulled1, 0, "no token1 was pulled");
    }

    function test_placeLiquidity_token1DepositWorthOneUnitAtTheTickPriceIsAccepted() public {
        uint128 amount = _smallestValuedDeposit(false);
        vm.prank(maker);
        (uint128 shares, uint128 pulled0, uint128 pulled1) = lowPair.placeLiquidity(LOW_TICK, 0, amount, 0, address(0));
        assertGt(shares, 0, "the deposit minted shares");
        assertEq(pulled0, 0, "no token0 was pulled");
        assertEq(pulled1, amount, "the whole offer was pulled");
    }

    function test_previewLiquidityDeposit_depositWorthZeroAtTheTickPriceRevertsOrderOutputZero() public {
        uint128 amount0 = _smallestValuedDeposit(true);
        uint128 amount1 = _smallestValuedDeposit(false);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        IUniPoolPair(address(pair)).previewLiquidityDeposit(HIGH_TICK, amount0 - 1, 0);
        (uint256 shares0,,) = IUniPoolPair(address(pair)).previewLiquidityDeposit(HIGH_TICK, amount0, 0);
        assertGt(shares0, 0, "the token0 preview quotes the one-unit deposit");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        lowPair.previewLiquidityDeposit(LOW_TICK, 0, amount1 - 1);
        (uint256 shares1,,) = lowPair.previewLiquidityDeposit(LOW_TICK, 0, amount1);
        assertGt(shares1, 0, "the token1 preview quotes the one-unit deposit");
    }

    function test_placeOrders_token0DepositEntryWorthZeroAtTheTickPriceRevertsOrderOutputZero() public {
        uint128 amount = _smallestValuedDeposit(true);
        OrderPlacement[] memory entries = new OrderPlacement[](2);
        entries[0] = _order(true, HIGH_TICK - 1, uint128(4 * _priceAt(HIGH_TICK) / WAD));
        entries[1] = _deposit(HIGH_TICK, amount - 1, 0);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        pair.placeOrders(entries, address(0));

        entries[1] = _deposit(HIGH_TICK, amount, 0);
        vm.prank(maker);
        pair.placeOrders(entries, address(0));
        assertGt(
            IUniPoolPair(address(pair)).getLiquidityPosition(maker, HIGH_TICK).shares, 0, "the batch booked the cell"
        );
    }

    function test_placeOrders_token1DepositEntryWorthZeroAtTheTickPriceRevertsOrderOutputZero() public {
        uint128 amount = _smallestValuedDeposit(false);
        OrderPlacement[] memory entries = new OrderPlacement[](2);
        entries[0] = _order(false, LOW_TICK + 1, uint128(4 * WAD / _priceAt(LOW_TICK)));
        entries[1] = _deposit(LOW_TICK, 0, amount - 1);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        lowPair.placeOrders(entries, address(0));

        entries[1] = _deposit(LOW_TICK, 0, amount);
        vm.prank(maker);
        lowPair.placeOrders(entries, address(0));
        assertGt(lowPair.getLiquidityPosition(maker, LOW_TICK).shares, 0, "the batch booked the cell");
    }

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        amount1_ = 5e16;
        amount0_ = uint128(_priceAt(HIGH_TICK) * 1015 / 1000 * amount1_ / WAD);
    }

    function _priceAt(int24 tick) internal pure returns (uint256 price_) {
        price_ = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
    }

    function _smallestValuedDeposit(bool isToken0) internal pure returns (uint128 amount_) {
        uint256 priceHigh = _priceAt(HIGH_TICK);
        uint256 priceLow = _priceAt(LOW_TICK);
        amount_ = uint128(isToken0 ? (priceHigh + WAD - 1) / WAD : (WAD + priceLow - 1) / priceLow);
    }

    function _assertPassesTheMinimum(bool isToken0, uint128 amount) internal view {
        (uint128 min0, uint128 min1) = (isToken0 ? IUniPoolPair(address(pair)) : lowPair).getMinTokenAmounts();
        assertGe(amount, isToken0 ? min0 : min1, "the offer is at or above the side's minimum");
    }

    function _fund(MockERC20 token, address spender) internal {
        token.mint(maker, 1e24);
        vm.prank(maker);
        token.approve(spender, type(uint256).max);
    }

    function _order(bool isToken0, int24 tick, uint128 amount) internal pure returns (OrderPlacement memory entry_) {
        entry_ = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: isToken0,
            isLent: false,
            tick: tick,
            inputAmount: amount,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
    }

    function _deposit(int24 tick, uint128 amount0Max, uint128 amount1Max)
        internal
        pure
        returns (OrderPlacement memory entry_)
    {
        entry_ = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: tick,
            inputAmount: 0,
            amount0Max: amount0Max,
            amount1Max: amount1Max,
            minShares: 0
        });
    }
}
