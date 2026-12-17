// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract StaticFeeSnapshotHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function feeSnapshot(bool isToken0Out, uint128 amountIn)
        external
        view
        returns (uint24 ratePips_, FeesLib.FillFeeSnapshot memory snapshot_)
    {
        (ratePips_, snapshot_) = FeesLib.fillFeeSnapshot(Utils._getMainStorage(), isToken0Out, amountIn);
    }

    function swapFeePipsOf(bool isToken0Out, uint128 amountIn) external view returns (uint24 ratePips_) {
        ratePips_ = FeesLib.swapFeePips(Utils._getMainStorage(), isToken0Out, amountIn);
    }
}

function deployStaticFeeSnapshotHarness() returns (StaticFeeSnapshotHarness harness_) {
    harness_ = StaticFeeSnapshotHarness(
        deployArtifact("test/harness/StaticFeeSnapshotHarness.t.sol:StaticFeeSnapshotHarness", "")
    );
}
