// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEmaLib } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairSwap as SwapLib } from "../../src/libraries/UniPoolPairSwap.sol";
import { UniPoolPairUtils as UtilsLib } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

contract BandSpreadHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function extGetAmountIn(bool isToken0Out, uint128 amountOut) external view returns (uint128) {
        SwapLib.SwapInfo memory si = SwapLib._getSwapInfoFromStorage(isToken0Out);
        return FeesLib.getAmountIn(si.curve, isToken0Out, amountOut, si.fees);
    }

    function extGetAmountOut(bool isToken0Out, uint128 amountIn) external view returns (uint128) {
        SwapLib.SwapInfo memory si = SwapLib._getSwapInfoFromStorage(isToken0Out);
        return FeesLib.getAmountOut(si.curve, isToken0Out, amountIn, si.fees);
    }

    function extGetAmountOutRaw(bool isToken0Out, uint128 amountIn) external view returns (uint128) {
        SwapLib.SwapInfo memory si = SwapLib._getSwapInfoFromStorage(isToken0Out);
        si.fees.priceBuy = 0;
        si.fees.priceSell = type(uint256).max;
        return FeesLib.getAmountOut(si.curve, isToken0Out, amountIn, si.fees);
    }

    function extLiveSpot() external view returns (uint256 spot_) {
        (, spot_) = PriceEmaLib._trySpotWad(UtilsLib._getMainStorage(), false);
    }

    function extSetBand(uint256 priceBuy, uint256 priceSell) external {
        IUniPoolPairCore.Storage storage s = UtilsLib._getMainStorage();
        (s.priceBuy, s.priceSell) = (priceBuy, priceSell);
    }
}

function deployBandSpreadHarness() returns (BandSpreadHarness harness_) {
    harness_ = BandSpreadHarness(deployArtifact("test/harness/BandSpreadHarness.t.sol:BandSpreadHarness", ""));
}
