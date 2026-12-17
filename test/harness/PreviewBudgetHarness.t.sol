// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract PreviewBudgetHarness is UniPoolPairFillHarness {
    function previewLiquidationBounded(uint256 maxIter) external view returns (LiquidationResult memory result_) {
        (result_,,) = LiquidatePreview._previewLiquidation(maxIter);
    }

    function committedBand() external view returns (uint256 priceBuy_, uint256 priceSell_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (priceBuy_, priceSell_) = (s.priceBuy, s.priceSell);
    }

    function previewedBand() external view returns (uint256 priceBuy_, uint256 priceSell_) {
        (priceBuy_, priceSell_) = PriceEma.previewBand(Utils._getMainStorage());
    }
}

function deployPreviewBudgetHarness() returns (PreviewBudgetHarness harness_) {
    harness_ = PreviewBudgetHarness(deployArtifact("test/harness/PreviewBudgetHarness.t.sol:PreviewBudgetHarness", ""));
}
