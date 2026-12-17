// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, TokenStorage } from "../../src/UniPoolTypes.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "../../src/libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract FreshPotSlotHarness is UniPoolPairFillHarness {
    function deadTag(bool isToken0, int24 tick) external view returns (uint8 tag_) {
        (, tag_) =
            ExecVersions._read(isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1, tick, false);
    }

    function retagDead(bool isToken0, int24 tick, uint8 tag) external {
        ExecVersions._setTag(
            isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1, tick, false, tag
        );
    }

    function deadBucketSlot(bool isToken0, int24 tick) external view returns (uint256 bucket_) {
        TokenStorage storage side = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        (uint232 version,) = ExecVersions._read(side, tick, false);
        ExecBucket storage bucket = side.execTickDead[Ticks._calcTickId(tick, version)];
        assembly {
            bucket_ := bucket.slot
        }
    }

    function spotTick() external view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            PriceEma._spotPriceWad(Utils._getMainStorage()), TickMath.Rounding.Down, Utils._getMainStorage().tickGrid
        );
    }
}

function deployFreshPotSlotHarness() returns (FreshPotSlotHarness harness_) {
    harness_ = FreshPotSlotHarness(deployArtifact("test/harness/FreshPotSlotHarness.t.sol:FreshPotSlotHarness", ""));
}
