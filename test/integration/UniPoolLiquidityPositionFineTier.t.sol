// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolLiquidityPositionManagerTest } from "./UniPoolLiquidityPositionManager.t.sol";
import { UniPoolPairLiquidityPositionTransferTest } from "./UniPoolPairLiquidityPositionTransfer.t.sol";

contract UniPoolPairLiquidityPositionTransferBasisPointTest is UniPoolPairLiquidityPositionTransferTest {
    function test_setUp_runsOnTheBasisPointGrid() public view {
        (uint64 lnBase,,,) = _views().getTickGrid();
        assertEq(lnBase, 99_995_000_333_308, "lnBase");
        assertEq(factory.getPairTier(address(pair)), 100, "tier");
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 100;
    }
}

contract UniPoolPairLiquidityPositionTransferBeyondInt16Test is UniPoolPairLiquidityPositionTransferTest {
    function test_setUp_restsEveryCellAboveTheInt16Range() public view {
        assertEq(factory.getPairTier(address(pair)), 17, "tier");
        assertGt(_spotTick() - 100, type(int16).max, "a hundred ticks under the spot still lie above the int16 range");
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }
}

contract UniPoolLiquidityPositionManagerBasisPointTest is UniPoolLiquidityPositionManagerTest {
    function test_setUp_runsOnTheBasisPointGrid() public view {
        (uint64 lnBase,,,) = _views().getTickGrid();
        assertEq(lnBase, 99_995_000_333_308, "lnBase");
        assertEq(factory.getPairTier(address(pair)), 100, "tier");
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 100;
    }
}

contract UniPoolLiquidityPositionManagerBeyondInt16Test is UniPoolLiquidityPositionManagerTest {
    function test_setUp_restsEveryLegAboveTheInt16Range() public view {
        assertEq(factory.getPairTier(address(pair)), 17, "tier");
        assertGt(_spotTick() - 100, type(int16).max, "a hundred ticks under the spot still lie above the int16 range");
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }
}
