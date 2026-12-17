// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecVersions as ExecVersions } from "../../src/libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairFees as Fees } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSlot as Slot } from "../../src/libraries/UniPoolPairSlot.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepInverse as SweepInverse } from "../../src/libraries/UniPoolPairSweepInverse.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract LentMirrorHarness is UniPoolPairFillHarness {
    function lentBucketAt(int24 tick, uint64 version) external view returns (ExecBucket memory bucket_) {
        bucket_ = Slot._viewForTest(Utils._getMainStorage().token0.execTick[Ticks._calcTickId(tick, version)], true);
    }

    function zeroLentMirror(int24 tick) external {
        TokenStorage storage t = Utils._getMainStorage().token0;
        (uint232 version,) = ExecVersions._read(t, tick, true);
        t.execTick[Ticks._calcTickId(tick, version)].filledYieldValue = 0;
    }

    function quoteSwapLedger(uint128 amountIn)
        external
        view
        returns (uint256 takerOut_, uint256 custodyDebit_, uint256 lentPrincipalFilled_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 net = uint256(amountIn) * (PIPS - Fees.swapFeePips(s, true, amountIn)) / PIPS;
        Sweep.SweepResult memory sw = SweepInverse.quoteSweep(s, true, net, 0, s.maxFillTicks, s.lpSwapFeePips);
        takerOut_ = sw.takerOut;
        custodyDebit_ = sw.custodyDebit;
        lentPrincipalFilled_ = sw.lentPrincipalFilled;
    }
}

function deployLentMirrorHarness() returns (LentMirrorHarness harness_) {
    harness_ = LentMirrorHarness(deployArtifact("test/harness/LentMirrorHarness.t.sol:LentMirrorHarness", ""));
}
