// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TokenStorage } from "../../src/UniPoolTypes.sol";
import { UniPoolPairClaim as Claim } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

struct LedgerSeed {
    int128 frontedYield;
    uint128 totalBorrowed;
    uint256 scaledBorrow;
    uint256 interestMultiplier;
    uint128 unrealizedInterestCut;
}

contract BookInterestLegHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function seed(LedgerSeed memory st) external {
        TokenStorage storage t = Utils._getMainStorage().token0;
        t.frontedYield = st.frontedYield;
        t.totalBorrowed = st.totalBorrowed;
        t.scaledBorrow = st.scaledBorrow;
        t.interestMultiplier = uint184(st.interestMultiplier);
        t.unrealizedInterestCut = st.unrealizedInterestCut;
    }

    function book(uint256 leg) external returns (uint128 legBooked_, int128 frontedAfter_) {
        (legBooked_, frontedAfter_) = Claim._bookInterestLeg(Utils._getMainStorage().token0, leg, leg);
    }

    function read0TotalBorrowed() external view returns (uint128) {
        return Utils._getMainStorage().token0.totalBorrowed;
    }

    function receivable() external view returns (uint256) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        return SupplyIndex._supplierUnpaidInterest(
            t.scaledBorrow, t.interestMultiplier, t.totalBorrowed, t.unrealizedInterestCut, t.interestCutFraction
        );
    }
}

function deployBookInterestLegHarness() returns (BookInterestLegHarness harness_) {
    harness_ =
        BookInterestLegHarness(deployArtifact("test/harness/BookInterestLegHarness.t.sol:BookInterestLegHarness", ""));
}
