// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract RepegPreviewPreambleHarness is UniPoolPairFillHarness {
    function seedStarvedRepeg(uint256 oracleBps, uint256 xcpProfitMultiple) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 oracle = s.priceScale * oracleBps / 10_000;
        s.priceOracle = oracle;
        s.lastPrices = oracle;
        s.priceTimestamp = uint40(block.timestamp);
        s.xcpProfit = s.xcpProfit * xcpProfitMultiple;
    }

    function previewSettle() external view returns (uint256 ticks_, bool parked_) {
        LiquidationResult memory r = LiquidatePreview.previewPreamble();
        (ticks_, parked_) = (r.liquidatedTicks0 + r.liquidatedTicks1, r.parked0 || r.parked1);
    }
}

function deployRepegPreviewPreambleHarness() returns (RepegPreviewPreambleHarness harness_) {
    harness_ = RepegPreviewPreambleHarness(
        deployArtifact("test/harness/RepegPreviewPreambleHarness.t.sol:RepegPreviewPreambleHarness", "")
    );
}
