// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult, LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairBasisPointGridSmokeTest is UniPoolPairFillFixture {
    uint24 internal constant BASIS_POINT_TIER = 100;
    uint64 internal constant LN_BASE_BP = 99_995_000_333_308;

    function test_getTickGrid_readsTheBasisPointGrid() public view {
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = IUniPoolPair(address(pair)).getTickGrid();
        assertEq(lnBase, LN_BASE_BP, "lnBase");
        assertEq(minTick, -322_378, "minTick");
        assertEq(maxTick, 1_353_113, "maxTick");
        assertEq(rangeSize, 10, "rangeSize");
        assertEq(factory.getPairTier(address(pair)), BASIS_POINT_TIER, "tier");
        int24 spotTick = _spotTick();
        assertEq(
            IUniPoolPair(address(pair)).calcPriceAtTick(spotTick, RAY, RAY, false),
            TickMath._calcPriceAtTick(spotTick, TickMath._buildGrid(LN_BASE_BP, 10)),
            "the pair prices its ticks on its grid"
        );
    }

    function test_smokeFlow_orderFillBorrowAndLiquidationOnTheBasisPointGrid() public {
        int24 orderTick = _spotTick() - 30;
        token0.mint(maker, 10_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, orderTick, 10_000e18, false, address(0));
        vm.stopPrank();

        (LoanId loanId, uint128 collateral) = _openToken1Loan(borrower, 10e18, 20);
        assertGt(collateral, 0, "the loan posted collateral");
        assertGt(IUniPoolPair(address(pair)).getLoan(loanId).tick, 6900, "the liquidation tick is a basis-point tick");

        _swapToken0Out(100_000e18);
        assertLt(_spotTick(), orderTick, "the swap crossed the order's tick");
        vm.prank(maker);
        (uint256 collected,) = pair.collectOrder(orderId, address(0));
        assertGt(collected, 0, "the fine-grid order filled");

        LiquidationResult memory r = _crashAndLiquidate();
        assertGe(r.liquidatedTicks1, 1, "the fine-grid loan's tick liquidated");
        assertGe(r.totalPositions1, 1, "the fine-grid loan liquidated");
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = BASIS_POINT_TIER;
    }
}
