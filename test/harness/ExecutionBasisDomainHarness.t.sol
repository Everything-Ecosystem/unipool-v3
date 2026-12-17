// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract ExecutionBasisDomainHarness is UniPoolPairFillHarness {
    function forcePricingReserve(bool isToken0, uint128 reserve) external {
        TokenStorage storage t = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        t.pricingReserve = reserve;
    }

    function committedStatus() external view returns (uint8 status_) {
        status_ = uint8(PriceEma.committedStatus(Utils._getMainStorage()));
    }
}

function deployExecutionBasisDomainHarness() returns (ExecutionBasisDomainHarness harness_) {
    harness_ = ExecutionBasisDomainHarness(
        deployArtifact("test/harness/ExecutionBasisDomainHarness.t.sol:ExecutionBasisDomainHarness", "")
    );
}
