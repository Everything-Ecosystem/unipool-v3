// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairExecVersions as ExecVersions } from "../../src/libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairExitBackstopHarness is UniPoolPairFillHarness {
    function pokeOrderBatchRecord(uint256 key, bytes32 record) external {
        Utils._getMainStorage().orderBatch[key] = record;
    }

    function pokeRestingShares(int24 tick, bool isToken0, uint256 shares) external {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        (uint232 version,) = ExecVersions._read(t, tick, true);
        t.execTick[Ticks._calcTickId(tick, version)].restingShares = shares;
    }

    function lentBucket(int24 tick, bool isToken0) external view returns (ExecBucket memory bucket_) {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        (uint232 version,) = ExecVersions._read(t, tick, true);
        bucket_ = t.execTick[Ticks._calcTickId(tick, version)];
    }
}

function deployUniPoolPairExitBackstopHarness() returns (UniPoolPairExitBackstopHarness harness_) {
    harness_ = UniPoolPairExitBackstopHarness(
        deployArtifact("test/harness/UniPoolPairExitBackstopHarness.t.sol:UniPoolPairExitBackstopHarness", "")
    );
}
