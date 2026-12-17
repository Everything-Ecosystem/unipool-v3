// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairClaim as Claim } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

struct SurplusSeed {
    uint256 reserveShares;
    uint256 reserveDust;
    uint256 reserveDustFraction;
    uint256 supplyIndex;
    uint256 totalSupplyShares;
    uint256 supplyPositionShares;
    uint256 pricingReserve;
    uint256 totalBorrowed;
    uint256 scaledBorrow;
    uint256 interestMultiplier;
    uint256 fillClaimsOwed;
    uint256 interestCutFraction;
}

contract RoundingSurplusHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function seed(SurplusSeed memory st) external {
        TokenStorage storage t = Utils._getMainStorage().token0;
        t.reserveShares = uint128(st.reserveShares);
        t.reserveDust = uint128(st.reserveDust);
        t.reserveDustFraction = uint96(st.reserveDustFraction);
        t.supplyIndex = st.supplyIndex;
        t.totalSupplyShares = uint160(st.totalSupplyShares);
        t.supplyPositionShares = uint128(st.supplyPositionShares);
        t.pricingReserve = uint128(st.pricingReserve);
        t.totalBorrowed = uint128(st.totalBorrowed);
        t.scaledBorrow = st.scaledBorrow;
        t.interestMultiplier = uint184(st.interestMultiplier);
        t.fillClaimsOwed = st.fillClaimsOwed;
        t.interestCutFraction = uint72(st.interestCutFraction);
        t.frontedYield = 0;
        t.protocolFeesAccumulated = 0;
        t.unrealizedInterestCut = 0;
        t.orderBalance = 0;
        t.lentOrderTotal = 0;
        t.collateralBalance = 0;
        t.lentCollatTotal = 0;
        t.supplyBalance = 0;
    }

    function setFront(int128 front) external {
        Utils._getMainStorage().token0.frontedYield = front;
    }

    function surplus() external view returns (int256 ownerless_, uint256 skimmable_) {
        (ownerless_, skimmable_) = Claim.roundingSurplus(Utils._getMainStorage().token0);
    }

    function exitBase() external view returns (uint256 base_) {
        base_ = Claim._escrowExitPayoutBase(Utils._getMainStorage().token0);
    }
}

function deployRoundingSurplusHarness() returns (RoundingSurplusHarness harness_) {
    harness_ =
        RoundingSurplusHarness(deployArtifact("test/harness/RoundingSurplusHarness.t.sol:RoundingSurplusHarness", ""));
}
