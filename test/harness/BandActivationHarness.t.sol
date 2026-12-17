// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairSwap as SwapLib } from "../../src/libraries/UniPoolPairSwap.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { BandSpreadHarness } from "./BandSpreadHarness.t.sol";

contract BandActivationHarness is BandSpreadHarness {
    using FixedPointMathLib for uint256;

    function extGetAmountInRaw(bool isToken0Out, uint128 amountOut) external view returns (uint128) {
        SwapLib.SwapInfo memory si = SwapLib._getSwapInfoFromStorage(isToken0Out);
        si.fees.priceBuy = 0;
        si.fees.priceSell = type(uint256).max;
        return FeesLib.getAmountIn(si.curve, isToken0Out, amountOut, si.fees);
    }

    function extExecutionBasis(bool isToken0Out)
        external
        view
        returns (
            uint256 rawReserve0_,
            uint256 rawReserve1_,
            uint256 basisReserve0_,
            uint256 basisReserve1_,
            uint256 gasUsed_
        )
    {
        SwapLib.SwapInfo memory si = SwapLib._getSwapInfoFromStorage(isToken0Out);
        uint256 gasBefore = gasleft();
        CryptoSwapMath.CurveState memory basis =
            PriceEma.executionBasis(si.curve, isToken0Out, si.fees.priceBuy, si.fees.priceSell);
        gasUsed_ = gasBefore - gasleft();
        (rawReserve0_, rawReserve1_) = (si.curve.reserve0, si.curve.reserve1);
        (basisReserve0_, basisReserve1_) = (basis.reserve0, basis.reserve1);
    }

    function extSpotLattice() external view returns (uint256 spotFloor_, uint256 spotCeil_) {
        SwapLib.SwapInfo memory si = SwapLib._getSwapInfoFromStorage(true);
        CryptoSwapMath.CurveState memory c = si.curve;
        uint256 value0 = uint256(c.reserve0) * c.precision0;
        uint256 value1 = (uint256(c.reserve1) * c.precision1).fullMulDiv(c.priceScale, WAD);
        uint256 getP = CryptoSwapMath._getP(c.ann, c.gamma, value0, value1, c.d);
        spotFloor_ = PriceEma._spotFromGetP(getP, c.priceScale, false);
        spotCeil_ = PriceEma._spotFromGetP(getP, c.priceScale, true);
    }
}

function deployBandActivationHarness() returns (BandActivationHarness harness_) {
    harness_ =
        BandActivationHarness(deployArtifact("test/harness/BandActivationHarness.t.sol:BandActivationHarness", ""));
}
