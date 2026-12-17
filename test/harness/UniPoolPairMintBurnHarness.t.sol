// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairInternalsHarness } from "./UniPoolPairInternalsHarness.t.sol";

/// @title The internals harness plus read-only windows into the repeg checkpoint and one side's realized free surplus
/// (the burn interest leg's payout pot), for the mint/burn valuation-basis repeg- and surplus-neutrality regressions.
contract UniPoolPairMintBurnHarness is UniPoolPairInternalsHarness {
    using FixedPointMathLib for uint256;

    function repegView() external view returns (uint256 virtualPrice_, uint256 xcpProfit_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        return (s.virtualPrice, s.xcpProfit);
    }

    function freeSurplus(bool isToken0) external view returns (uint256 surplus_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        surplus_ = t.tokenAddress.balanceOf(address(this))
            .zeroFloorSub(
                uint256(t.pricingReserve) + t.protocolFeesAccumulated + t.collateralBalance + t.orderBalance
                    + t.fillClaimsOwed
            );
    }
}

function deployUniPoolPairMintBurnHarness() returns (UniPoolPairMintBurnHarness harness_) {
    harness_ = UniPoolPairMintBurnHarness(
        deployArtifact("test/harness/UniPoolPairMintBurnHarness.t.sol:UniPoolPairMintBurnHarness", "")
    );
}
