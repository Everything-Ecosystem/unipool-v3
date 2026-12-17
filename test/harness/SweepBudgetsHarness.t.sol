// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { FrontReason, TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairClaim as Claim } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairSweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";

struct BudgetSeed {
    uint128 pricingReserve;
    uint128 totalBorrowed;
    int128 frontedYield;
    uint128 scaledBorrow;
    uint128 interestMultiplier;
    uint72 interestCutFraction;
    uint128 unrealizedInterestCut;
    uint128 protocolFeesAccumulated;
    uint128 fillClaimsOwed;
    uint128 orderBalance;
    uint128 lentOrderTotal;
    uint128 collateralBalance;
    uint128 lentCollatTotal;
    uint128 supplyBalance;
}

contract SweepBudgetsHarness is UniPoolPair {
    using FixedPointMathLib for uint256;

    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    function seed(BudgetSeed memory st) external {
        TokenStorage storage t = Utils._getMainStorage().token0;
        t.pricingReserve = st.pricingReserve;
        t.totalBorrowed = st.totalBorrowed;
        t.frontedYield = st.frontedYield;
        t.scaledBorrow = st.scaledBorrow;
        t.interestMultiplier = st.interestMultiplier;
        t.interestCutFraction = st.interestCutFraction;
        t.unrealizedInterestCut = st.unrealizedInterestCut;
        t.protocolFeesAccumulated = st.protocolFeesAccumulated;
        t.fillClaimsOwed = st.fillClaimsOwed;
        t.orderBalance = st.orderBalance;
        t.lentOrderTotal = st.lentOrderTotal;
        t.collateralBalance = st.collateralBalance;
        t.lentCollatTotal = st.lentCollatTotal;
        t.supplyBalance = st.supplyBalance;
    }

    function sweepBudgets()
        external
        view
        returns (uint256 dead_, uint256 lent_, uint256 surplus_, uint256 frontable_, uint256 headroom_)
    {
        (dead_, lent_, surplus_, frontable_, headroom_,) = Claim.sweepBudgets(Utils._getMainStorage().token0);
    }

    function sweepReceivableRoom() external view returns (uint256 room_) {
        (,,,,, room_) = Claim.sweepBudgets(Utils._getMainStorage().token0);
    }

    function projectedRise(uint256 leg) external view returns (uint256 rise_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        int256 booked = Claim._projectedFrontAfter(t, leg);
        rise_ = (booked > 0 ? uint256(booked) : 0).zeroFloorSub(Availability._posFront(t));
    }

    function passBookingAfter(uint128 principal, uint256 growth)
        external
        returns (uint256 booked_, uint256 rise_, int256 ledgerBooked_, uint256 ledgerRise_)
    {
        TokenStorage storage t = Utils._getMainStorage().token0;
        (,,,,, uint256 room) = Claim.sweepBudgets(t);
        UniPoolPairSweep.Pass memory p;
        p.receivableRoom = room;
        int256 front = t.frontedYield;
        if (front < 0) p.frontCredit = uint256(-front);
        t.orderBalance -= principal;
        t.lentOrderTotal -= principal;
        uint256 pos = Availability._posFront(t);
        uint256 headroomLeft = Availability._sideCap(t, false).zeroFloorSub(uint256(t.totalBorrowed) + pos);
        (booked_, rise_) = UniPoolPairSweep._bookedGrowth(p, growth, headroomLeft);
        int256 frontAfter = Claim._projectedFrontAfter(t, growth);
        ledgerBooked_ = frontAfter - front;
        ledgerRise_ = (frontAfter > 0 ? uint256(frontAfter) : 0).zeroFloorSub(pos);
    }

    function separateBudgets() external view returns (uint256 escrowBase_, uint256 frontable_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        (escrowBase_, frontable_) = (Claim.orderEscrowPayoutBase(t), Claim.frontableCeiling(t));
    }

    function nonLentCancelAdmits(uint256 paid) external view returns (bool admitted_) {
        admitted_ = Claim.orderEscrowPayoutBase(Utils._getMainStorage().token0) >= paid;
    }

    function capacityGateAdmitsExtraDebt(uint128 extra) external returns (bool admitted_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        uint128 debt = t.totalBorrowed;
        t.totalBorrowed = debt + extra;
        admitted_ = Availability._withinSideCap(t);
        t.totalBorrowed = debt;
    }

    function lentCashCancel(uint128 principal, uint256 owed) external {
        TokenStorage storage t = Utils._getMainStorage().token0;
        t.orderBalance -= principal;
        t.lentOrderTotal -= principal;
        Claim._admitFrontOrRevert(t, owed, Claim._escrowExitPayoutBase(t), owed - principal, FrontReason.CANCEL);
    }

    function frontCeilingAfterDebit(uint128 principal) external returns (uint256 ceiling_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        t.orderBalance -= principal;
        t.lentOrderTotal -= principal;
        ceiling_ = Claim.frontableCeiling(t);
        t.orderBalance += principal;
        t.lentOrderTotal += principal;
    }

    function setRates(uint16 lendBorrowBps, uint16 borrowLimitBps, uint32 lendFactorBps) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.lendBorrowBps, s.borrowLimitBps, s.token0.lendFactorBps) = (lendBorrowBps, borrowLimitBps, lendFactorBps);
    }

    function passExitRoom() external view returns (uint256 room_, uint256 counted_, uint256 uncounted_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        UniPoolPairSweep.Pass memory p = _exitState(t);
        room_ = UniPoolPairSweep._exitRoom(p.countedLent, p.headroom, p.lendBorrowBps);
        (counted_, uncounted_) = (p.countedLent, _lent(t) - p.countedLent);
    }

    function passHeadroomAfter(uint128 principal) external returns (uint256 pass_, uint256 cap_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        UniPoolPairSweep.Pass memory p = _exitState(t);
        pass_ = UniPoolPairSweep._headroomAfter(p, uint256(principal).zeroFloorSub(_lent(t) - p.countedLent));
        uint256 gross = uint256(t.totalBorrowed) + Availability._posFront(t);
        t.lentOrderTotal -= principal;
        cap_ = Availability._sideCap(t, false).zeroFloorSub(gross);
        t.lentOrderTotal += principal;
    }

    function withinCapAfter(uint256 principal) external returns (bool within_) {
        TokenStorage storage t = Utils._getMainStorage().token0;
        (uint128 order, uint128 collat, uint128 supply) = (t.lentOrderTotal, t.lentCollatTotal, t.supplyBalance);
        uint256 fromOrder = principal.min(order);
        uint256 fromCollat = (principal - fromOrder).min(collat);
        t.lentOrderTotal = uint128(order - fromOrder);
        t.lentCollatTotal = uint128(collat - fromCollat);
        t.supplyBalance = uint128(supply - (principal - fromOrder - fromCollat));
        within_ = Availability._withinSideCap(t);
        (t.lentOrderTotal, t.lentCollatTotal, t.supplyBalance) = (order, collat, supply);
    }

    function sideCap() external view returns (uint256 cap_) {
        cap_ = Availability._sideCap(Utils._getMainStorage().token0, false);
    }

    function _exitState(TokenStorage storage t) internal view returns (UniPoolPairSweep.Pass memory p_) {
        p_.lendBorrowBps = Utils._getMainStorage().lendBorrowBps;
        p_.countedLent = Availability._calcCountedLent(t.pricingReserve, t.lendFactorBps, _lent(t));
        p_.headroom = Availability._sideCap(t, false).zeroFloorSub(uint256(t.totalBorrowed) + Availability._posFront(t));
    }

    function _lent(TokenStorage storage t) internal view returns (uint256 lent_) {
        lent_ = uint256(t.lentOrderTotal) + t.lentCollatTotal + t.supplyBalance;
    }
}

function deploySweepBudgetsHarness() returns (SweepBudgetsHarness harness_) {
    harness_ = SweepBudgetsHarness(deployArtifact("test/harness/SweepBudgetsHarness.t.sol:SweepBudgetsHarness", ""));
}
