// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairGetters as Getters } from "../../src/libraries/UniPoolPairGetters.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract LendBudgetPairHarness is UniPoolPairFillHarness {
    function previewSupplyAccrual(bool isToken0)
        external
        view
        returns (uint256 index_, uint256 cut_, uint256 cutFraction_, uint256 credit_, uint256 creditFraction_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 mNew = Getters._previewInterestMultiplierElapsed(isToken0, block.timestamp - s.lastUpdateTimestamp);
        (index_, cut_, cutFraction_, credit_, creditFraction_) =
            State._previewSupplyAccrual(isToken0 ? s.token0 : s.token1, mNew);
    }

    function previewSupplyIndex(bool isToken0) external view returns (uint256 index_) {
        index_ = State._previewSupplyIndexOf(isToken0);
    }
}

function deployLendBudgetPairHarness() returns (LendBudgetPairHarness harness_) {
    harness_ =
        LendBudgetPairHarness(deployArtifact("test/harness/LendBudgetPairHarness.t.sol:LendBudgetPairHarness", ""));
}
