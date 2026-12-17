// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepInverse as SweepInverse } from "../../src/libraries/UniPoolPairSweepInverse.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairQuoteHarness } from "./UniPoolPairQuoteHarness.t.sol";

contract QuoteExecDiffHarness is UniPoolPairQuoteHarness {
    function quoteSweepAt(bool isToken0Out, uint128 amountIn, uint256 boundPrice, uint256 cap)
        external
        view
        returns (Sweep.SweepResult memory res)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 net = uint256(amountIn) * (PIPS - (s.lpSwapFeePips + s.protocolSwapFeePips)) / PIPS;
        res = SweepInverse.quoteSweep(s, isToken0Out, net, boundPrice, cap, s.lpSwapFeePips);
    }

    function sweepAt(bool isToken0Out, uint128 amountIn, uint256 boundPrice, uint256 cap)
        external
        returns (Sweep.SweepResult memory res)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 net = uint256(amountIn) * (PIPS - (s.lpSwapFeePips + s.protocolSwapFeePips)) / PIPS;
        res = Sweep.sweep(s, isToken0Out, net, boundPrice, cap, s.lpSwapFeePips, 0);
    }

    function maxFillTicksOf() external view returns (uint256) {
        return Utils._getMainStorage().maxFillTicks;
    }
}

function deployQuoteExecDiffHarness() returns (QuoteExecDiffHarness harness_) {
    harness_ = QuoteExecDiffHarness(deployArtifact("test/harness/QuoteExecDiffHarness.t.sol:QuoteExecDiffHarness", ""));
}
