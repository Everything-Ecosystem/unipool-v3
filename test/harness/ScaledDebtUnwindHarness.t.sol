// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairClaim as Claim } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { UniPoolPairLedgerHarness } from "./UniPoolPairLedgerHarness.t.sol";

/// @title Harness: ledger reads plus direct forcers for the scaled-debt unwind regressions.
/// @notice Forces a seasoned `M > RAY` state and the `totalBorrowed == 0` reset deterministically, and exposes the
/// per-tick `scaledDebt` slot so an emptied tick's residual is observable.
contract ScaledDebtUnwindHarness is UniPoolPairLedgerHarness {
    function forceInterestMultiplier(bool isToken0, uint256 m) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).interestMultiplier = uint184(m);
    }

    function forceScaledBorrow(bool isToken0, uint256 scaledBorrow) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).scaledBorrow = scaledBorrow;
    }

    function forceTotalBorrowed(bool isToken0, uint128 totalBorrowed) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).totalBorrowed = totalBorrowed;
    }

    function forceProtocolFee(bool isToken0, uint128 protocolFeesAccumulated) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).protocolFeesAccumulated = protocolFeesAccumulated;
    }

    function forceUnrealizedCut(bool isToken0, uint128 unrealizedInterestCut) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (isToken0 ? s.token0 : s.token1).unrealizedInterestCut = unrealizedInterestCut;
    }

    function unrealizedCut(bool isToken0) external view returns (uint128 cut_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        cut_ = (isToken0 ? s.token0 : s.token1).unrealizedInterestCut;
    }

    function tickScaledDebt(bool isToken0, int24 tick) external view returns (uint256 scaledDebt_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        scaledDebt_ = t.tick[Ticks._calcTickId(tick, t.tickVersion[tick])].scaledDebt;
    }

    function tickLoans(bool isToken0, int24 tick) external view returns (uint256 loans_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = isToken0 ? s.token0 : s.token1;
        loans_ = t.tick[Ticks._calcTickId(tick, t.tickVersion[tick])].loans;
    }

    function realizedFeeReserve(bool isToken0) external view returns (uint256 reserved_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        reserved_ = Claim._realizedFeeReserve(isToken0 ? s.token0 : s.token1);
    }
}

function deployScaledDebtUnwindHarness() returns (ScaledDebtUnwindHarness harness_) {
    harness_ = ScaledDebtUnwindHarness(
        deployArtifact("test/harness/ScaledDebtUnwindHarness.t.sol:ScaledDebtUnwindHarness", "")
    );
}
