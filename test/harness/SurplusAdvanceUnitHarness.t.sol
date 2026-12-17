// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { TickGrid, TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairClaim as Claim } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

struct AdvanceSeed {
    int128 frontedYield;
    uint128 totalBorrowed;
    uint256 scaledBorrow;
    uint128 advance;
}

contract SurplusAdvanceUnitHarness is UniPoolPair {
    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function seed(AdvanceSeed memory st) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage t = s.token0;
        t.frontedYield = st.frontedYield;
        t.totalBorrowed = st.totalBorrowed;
        t.scaledBorrow = st.scaledBorrow;
        t.interestMultiplier = uint184(1e27);
        t.unrealizedInterestCut = 0;
        s.surplusAdvance0 = st.advance;
        t.surplusAdvanced = st.advance != 0;
    }

    function book(uint256 leg, uint256 paid, bool parked) external returns (uint128 legBooked_, int128 frontedAfter_) {
        Utils._setParked(parked, false);
        (legBooked_, frontedAfter_) = Claim._bookInterestLeg(Utils._getMainStorage().token0, leg, paid);
        Utils._setParked(false, false);
    }

    function refill(uint256 supplierCash) external returns (uint256 refilled_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        refilled_ = Claim.refillSurplusAdvance(t, supplierCash, t.frontedYield, t.interestMultiplier);
    }

    function clamp(uint256 room) external returns (uint256 dropped_) {
        dropped_ = Claim.clampSurplusAdvance(Utils._getMainStorage().token0, room);
    }

    function advance() external view returns (uint256 advance_, bool flagged_, bool otherFlagged_, uint256 other_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (advance_, flagged_, otherFlagged_, other_) =
        (s.surplusAdvance0, s.token0.surplusAdvanced, s.token1.surplusAdvanced, s.surplusAdvance1);
    }

    function front() external view returns (int128 frontedYield_) {
        frontedYield_ = Utils._getMainStorage().token0.frontedYield;
    }

    function grid() external view returns (TickGrid grid_) {
        grid_ = Utils._getMainStorage().tickGrid;
    }

    function receivable() external view returns (uint256 receivable_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        receivable_ = SupplyIndex._supplierUnpaidInterest(
            t.scaledBorrow, t.interestMultiplier, t.totalBorrowed, t.unrealizedInterestCut, t.interestCutFraction
        );
    }
}

function deploySurplusAdvanceUnitHarness() returns (SurplusAdvanceUnitHarness harness_) {
    harness_ = SurplusAdvanceUnitHarness(
        deployArtifact("test/harness/SurplusAdvanceUnitHarness.t.sol:SurplusAdvanceUnitHarness", "")
    );
}
