// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { GridPreset } from "../utils/PairCreationConfig.sol";
import { UniPoolPairStatefulEnvironment } from "./UniPoolPairStatefulEnvironments.t.sol";

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulThirtyBasisPointTierTest is UniPoolPairStatefulEnvironment {
    function test_setUp_thePairIsOnTheThirtyBasisPointGrid() public view {
        (,,, uint16 rangeSize) = _pairViews().getTickGrid();
        assertGt(rangeSize, 0, "the grid has a range size");
        assertEq(_tier(), GridPreset.THIRTY_BASIS_POINT_TIER, "the campaign's tier");
        assertTrue(_pairViews().getSwapPriceToleranceBps() != type(uint16).max, "the swap price guard is on");
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = GridPreset.THIRTY_BASIS_POINT_TIER;
    }

    function _walkSeed() internal pure override returns (uint256 seed_) {
        seed_ = 54;
    }
}
