// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolBitmap } from "../../src/libraries/UniPoolBitmap.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairPlaceOrdersHarness is UniPoolPairFillHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    function execBitmapWordAt(bool isToken0, int24 tick)
        external
        view
        returns (uint256 top_, uint256 mid_, uint256 word_)
    {
        TokenStorage storage side = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        uint256 index = Utils._calcBitmapIndex(tick);
        top_ = side.execBitmap.top;
        mid_ = side.execBitmap.mid[index >> 16];
        word_ = side.execBitmap.wordOf(index);
    }
}

function deployUniPoolPairPlaceOrdersHarness() returns (UniPoolPairPlaceOrdersHarness harness_) {
    harness_ = UniPoolPairPlaceOrdersHarness(
        deployArtifact("test/harness/UniPoolPairPlaceOrdersHarness.t.sol:UniPoolPairPlaceOrdersHarness", "")
    );
}
