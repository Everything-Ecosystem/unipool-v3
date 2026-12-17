// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";

abstract contract UniPoolPairStatefulAtAnExtremePrice is UniPoolPairStatefulWalk {
    function invariant_everyIdentityHoldsAtThisExtremePrice() public view {
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_everyIdentityHoldsAtThisExtremePrice() public {
        _walk(_walkSeed(), 96, 16);
        assertGt(handler.ordersPlaced() + handler.loansOpened() + handler.lpMints(), 0, "the walk landed nothing");
    }

    function test_setUp_thePairOpensAtThisExtremePrice() public view {
        (uint256 reserve0, uint256 reserve1) = _pairViews().getReserves();
        (uint128 genesis0, uint128 genesis1) = _genesis();
        assertEq(reserve0, genesis0, "the genesis token0");
        assertEq(reserve1, genesis1, "the genesis token1");
        uint256 spot = pair.spotWad();
        assertTrue(spot <= WAD / 1e5 || spot >= WAD * 1e5, "the spot is five orders of magnitude from one");
    }

    function test_tour_everyActionFamilyLandsAtThisExtremePrice() public {
        (uint256 reserve0, uint256 reserve1) = _pairViews().getReserves();
        handler.swapExactIn(true, reserve1 / 20);
        handler.placeLimitOrder(true, false, 5, reserve0 / 200);
        handler.placeLimitOrder(false, false, 5, reserve1 / 200);
        handler.placeLimitOrder(true, true, 9, reserve0 / 200);
        handler.supplyLend(true, reserve0 / 40);
        handler.supplyLend(false, reserve1 / 40);
        handler.openLoan(false, reserve1 / 20, 40);
        handler.openLoan(true, reserve0 / 20, 40);
        handler.placeLiquidityPosition(0, 1, reserve0 / 200);
        handler.mintLiquidity(reserve0 / 40);
        handler.warpAndAccrue(1 days);
        handler.swapExactIn(false, reserve0 / 30);
        handler.swapExactIn(true, reserve1 / 60);
        handler.fillWall(0, reserve1 / 100);
        handler.repayLoan(0, type(uint256).max);
        handler.burnLiquidity(lpOf(address(pair)).balanceOf(address(handler)) / 10);
        handler.distributeFees(0);

        assertEq(handler.loansOpened(), 2, "a loan on either side opens at this price");
        assertGe(handler.ordersPlaced(), 2, "orders on either side rest at this price");
        assertEq(handler.liquidityDeposits(), 1, "a liquidity position rests at this price");
        assertEq(handler.lpMints(), 1, "a mint lands at this price");
        assertEq(handler.lpBurns(), 1, "a burn lands at this price");
        assertEq(handler.loanRepays(), 1, "a repay lands at this price");
        _assertEveryStatefulIdentity();
    }

    function _walkSeed() internal pure virtual returns (uint256 seed_);
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulAMillionthPriceTest is UniPoolPairStatefulAtAnExtremePrice {
    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (2_000_000e18, 2e18);
    }

    function _walkSeed() internal pure override returns (uint256 seed_) {
        seed_ = 91;
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulAMillionfoldPriceTest is UniPoolPairStatefulAtAnExtremePrice {
    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (2e18, 2_000_000e18);
    }

    function _walkSeed() internal pure override returns (uint256 seed_) {
        seed_ = 92;
    }
}
