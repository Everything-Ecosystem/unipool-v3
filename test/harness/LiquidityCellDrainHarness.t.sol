// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolBitmap } from "../../src/libraries/UniPoolBitmap.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract LiquidityCellDrainHarness is UniPoolPairFillHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    function execBitmapSet(bool isToken0, int24 tick) external view returns (bool set_) {
        TokenStorage storage side = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        set_ = side.execBitmap.get(Utils._calcBitmapIndex(tick));
    }
}

function deployLiquidityCellDrainHarness() returns (LiquidityCellDrainHarness harness_) {
    harness_ = LiquidityCellDrainHarness(
        deployArtifact("test/harness/LiquidityCellDrainHarness.t.sol:LiquidityCellDrainHarness", "")
    );
}
