// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolBitmap } from "../../src/libraries/UniPoolBitmap.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { LentMirrorHarness } from "./LentMirrorHarness.t.sol";

contract OrderExitLedgerHarness is LentMirrorHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    function execBitmapSet(bool isToken0, int24 tick) external view returns (bool set_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        set_ = (isToken0 ? s.token0 : s.token1).execBitmap.get(Utils._calcBitmapIndex(tick));
    }
}

function deployOrderExitLedgerHarness() returns (OrderExitLedgerHarness harness_) {
    harness_ =
        OrderExitLedgerHarness(deployArtifact("test/harness/OrderExitLedgerHarness.t.sol:OrderExitLedgerHarness", ""));
}
