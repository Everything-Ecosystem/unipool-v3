// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairClaim as ClaimLib } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairSweepInverse as SweepInverse } from "../../src/libraries/UniPoolPairSweepInverse.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

/// @title Quote harness: the fill harness + the wall-aware-quote QUOTE seams.
contract UniPoolPairQuoteHarness is UniPoolPairFillHarness {
    /// @dev VIEW seam: drive {UniPoolPairSweepInverse.quoteSweep} exactly as {sweepWithBound} drives the mutating sweep
    /// (same pre-skimmed net budget), so the tests can assert quote ≡ execution at the raw {SweepResult} level —
    /// free of the fee application, the residual liquidity guard, and the token transfers.
    function quoteSweepRaw(bool isToken0Out, uint128 amountIn, uint256 boundPrice)
        external
        view
        returns (Sweep.SweepResult memory res)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 net = uint256(amountIn) * (PIPS - (s.lpSwapFeePips + s.protocolSwapFeePips)) / PIPS;
        res = SweepInverse.quoteSweep(s, isToken0Out, net, boundPrice, s.maxFillTicks, s.lpSwapFeePips);
    }

    /// @dev The order legs' availability-composed delivery budget ({UniPoolPairClaim.orderEscrowPayoutBase}) — the
    /// cap both sweeps read once per pass; exposed for the spill-cap assertions.
    function orderEscrowBase(bool isToken0) external view returns (uint256) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return ClaimLib.orderEscrowPayoutBase(isToken0 ? s.token0 : s.token1);
    }
}

function deployUniPoolPairQuoteHarness() returns (UniPoolPairQuoteHarness harness_) {
    harness_ = UniPoolPairQuoteHarness(
        deployArtifact("test/harness/UniPoolPairQuoteHarness.t.sol:UniPoolPairQuoteHarness", "")
    );
}
