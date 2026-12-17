// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolBitmap } from "../../src/libraries/UniPoolBitmap.sol";
import { PIPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairClaim as ClaimLib } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract FeeWriteoffHarness is UniPoolPairFillHarness {
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    function seedDustTicksToken0(uint256 n, uint24 feePips, uint256 m, uint128 protocolFee) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.token0.protocolInterestFeePips = feePips;
        s.token0.interestMultiplier = uint184(m);
        s.token0.protocolFeesAccumulated = protocolFee;
        s.token0.pricingReserve = 0;
        s.token0.lowestTick = 1;
        s.lastUpdateTimestamp = uint64(block.timestamp);
        for (uint256 i; i < n; ++i) {
            int16 tick = int16(int256(i + 1));
            TickData storage td = s.token0.tick[Ticks._calcTickId(tick, uint232(0))];
            td.loans = 1;
            td.amount = 1;
            td.scaledDebt = 1;
            s.token0.tickBitmap.set(Utils._calcBitmapIndex(tick));
        }
        s.token0.totalBorrowed = uint128(n);
        s.token0.scaledBorrow = n;
        uint256 unpaid = FixedPointMathLib.fullMulDivUp(n, m, RAY) - n;
        s.token0.unrealizedInterestCut = uint128(FixedPointMathLib.fullMulDivUp(unpaid, feePips, PIPS));
    }

    function realizedFeeReserve0() external view returns (uint256) {
        return ClaimLib._realizedFeeReserve(Utils._getMainStorage().token0);
    }
}

function deployFeeWriteoffHarness() returns (FeeWriteoffHarness harness_) {
    harness_ = FeeWriteoffHarness(deployArtifact("test/harness/FeeWriteoffHarness.t.sol:FeeWriteoffHarness", ""));
}
