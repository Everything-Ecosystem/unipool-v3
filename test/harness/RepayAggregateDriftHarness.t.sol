// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairFillHarness.t.sol";

contract RepayAggregateDriftHarness is UniPoolPairFillHarness {
    function forceTotalBorrowed(bool isToken0, uint128 totalBorrowed) external {
        _side(isToken0).totalBorrowed = totalBorrowed;
    }

    function forceScaledBorrow(bool isToken0, uint256 scaledBorrow) external {
        _side(isToken0).scaledBorrow = scaledBorrow;
    }

    function forceCollateralBalance(bool isToken0, uint128 collateralBalance) external {
        _side(isToken0).collateralBalance = collateralBalance;
    }

    function forceLentCollatTotal(bool isToken0, uint128 lentCollatTotal) external {
        _side(isToken0).lentCollatTotal = lentCollatTotal;
    }

    function _side(bool isToken0) private view returns (TokenStorage storage side_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        side_ = isToken0 ? s.token0 : s.token1;
    }
}

function deployRepayAggregateDriftHarness() returns (RepayAggregateDriftHarness harness_) {
    harness_ = RepayAggregateDriftHarness(
        deployArtifact("test/harness/RepayAggregateDriftHarness.t.sol:RepayAggregateDriftHarness", "")
    );
}
