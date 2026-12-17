// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepInverse as SweepInverse } from "../../src/libraries/UniPoolPairSweepInverse.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract UniPoolPairBoundSeamHarness is UniPoolPairFillHarness {
    function sweepNetWithBound(bool isToken0Out, uint256 net, uint256 boundPrice)
        external
        returns (Sweep.SweepResult memory res_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        res_ = Sweep.sweep(s, isToken0Out, net, boundPrice, s.maxFillTicks, s.lpSwapFeePips, 0);
    }

    function quoteSweepNetWithBound(bool isToken0Out, uint256 net, uint256 boundPrice)
        external
        view
        returns (Sweep.SweepResult memory res_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        res_ = SweepInverse.quoteSweep(s, isToken0Out, net, boundPrice, s.maxFillTicks, s.lpSwapFeePips);
    }

    function quoteSweepInWithBound(bool isToken0Out, uint256 amountOut, uint256 boundPrice)
        external
        view
        returns (uint256 netIn_, uint256 closingIn_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (netIn_, closingIn_) =
            SweepInverse.quoteSweepIn(s, isToken0Out, amountOut, boundPrice, s.maxFillTicks, s.lpSwapFeePips);
    }
}

function deployUniPoolPairBoundSeamHarness() returns (UniPoolPairBoundSeamHarness harness_) {
    harness_ = UniPoolPairBoundSeamHarness(
        deployArtifact("test/harness/UniPoolPairBoundSeamHarness.t.sol:UniPoolPairBoundSeamHarness", "")
    );
}
