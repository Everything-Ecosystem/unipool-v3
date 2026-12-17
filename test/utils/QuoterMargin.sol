// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { FeeParams } from "../../src/UniPoolTypes.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairPriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolQuoterBounds } from "../../src/libraries/UniPoolQuoterBounds.sol";

function amountOutMargin(CryptoSwapMath.CurveState memory curve, bool isToken0Out, FeeParams memory fees)
    pure
    returns (uint256 margin_)
{
    (uint256 i, uint256 j) = isToken0Out ? (uint256(1), uint256(0)) : (uint256(0), uint256(1));
    CryptoSwapMath.CurveState memory basis =
        UniPoolPairPriceEma.executionBasis(curve, isToken0Out, fees.priceBuy, fees.priceSell);
    (uint256 shaved,) = CryptoSwapMath.tryGetDy(basis, i, j, UniPoolQuoterBounds.MAX_WALL_FILLS);
    uint256 noise = (j == 0 ? basis.reserve0 : basis.reserve1) / UniPoolQuoterBounds.SOLVE_NOISE_DIV + 1;
    margin_ = shaved + UniPoolQuoterBounds.MAX_WALL_FILLS + 2 * noise;
}
