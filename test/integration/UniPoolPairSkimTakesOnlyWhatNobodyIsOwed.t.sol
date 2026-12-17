// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { SurplusSkimJudge } from "./SurplusSkimJudge.t.sol";
import { SharedLentTickFixture } from "./UniPoolPairSharedLentTickFillsProRata.t.sol";

abstract contract SkimNobodyIsOwedFixture is SharedLentTickFixture, SurplusSkimJudge {
    using FixedPointMathLib for uint256;

    uint256 internal constant ACT_FILL = 0;
    uint256 internal constant ACT_HANDS = 1;
    uint256 internal constant ACT_SWAP = 2;
    uint256 internal constant ACT_PART = 3;
    uint256 internal constant ACT_NONE = 4;
    uint256 internal constant REPAY_NONE = 0;
    uint256 internal constant REPAY_HALF = 1;
    uint256 internal constant REPAY_ALL = 2;
    uint256 internal constant BURN_STEPS = 40;

    struct Plan {
        uint256 act;
        uint256 repay;
        uint256 donation;
        bool partialSkim;
    }

    struct Tally {
        uint256 cases;
        uint256 token1Cases;
        uint256 pastBudgetCases;
        uint256 nonLentCases;
        uint256 creditCases;
        uint256 donatedCases;
        uint256 burnSteps;
        uint256 fullBurns;
        uint256 restExits;
        uint256 largestPhantom;
    }

    function _skimVia(bool isT0, uint256 maxAmount) internal override returns (uint256 skimmed_) {
        skimmed_ = factory.skimSurplus(_views(), isT0, SKIM_TO, maxAmount);
    }

    function _advance() internal view returns (uint256 advance_) {
        advance_ = _views().getSurplusAdvance(sideIs0);
    }

    function _phantom() internal view returns (uint256 phantom_) {
        (int256 ownerless,) = _views().getRoundingSurplus(sideIs0);
        int256 gap = ownerless - _creditCover(sideIs0);
        if (gap > 0) phantom_ = uint256(gap);
    }

    function _handCancels(bool lone) internal {
        uint256[] memory order = _ratioOrder(_members(), true);
        uint256 n = lone ? 1 : order.length;
        for (uint256 i; i < n; ++i) {
            _handTake(order[i], _handMax(order[i]));
        }
        _check("after the hand cancels at the envelope");
    }

    function _perform(uint256 act, uint256 seed) internal {
        if (act == ACT_FILL) {
            _act(WHOLE_OFFER, FILL_ALL);
        } else if (act == ACT_HANDS) {
            _handCancels(false);
        } else if (act == ACT_SWAP || act == ACT_PART) {
            uint256 mode = act == ACT_SWAP ? SWAP : PART_OFFER;
            uint128 amountIn = _offer(mode, seed);
            if (amountIn != 0) _act(mode, amountIn);
        }
        _check("after the envelope act");
    }

    function _repayPart(uint256 repay) internal {
        if (repay == REPAY_NONE) return;
        uint256 n = repay == REPAY_ALL ? debts.length : debts.length / 2;
        for (uint256 i; i < n; ++i) {
            _repayWhole(debts[i]);
        }
        _check("after the repays");
    }

    function _donate(uint256 donation) internal {
        if (donation == 0) return;
        token0.mint(address(pair), donation);
        token1.mint(address(pair), donation / 2 + 1);
        _check("after the donations");
    }

    function _skimBoth(bool partialSkim, uint256 seed, SkimCensus memory c) internal returns (SkimRead memory r_) {
        uint256 maxAmount = type(uint256).max;
        if (partialSkim) {
            (, uint256 skimmable) = _views().getRoundingSurplus(sideIs0);
            maxAmount = skimmable / 3 + seed % 7;
        }
        r_ = _judgedSkim(sideIs0, maxAmount, c);
        _judgedSkim(!sideIs0, type(uint256).max, c);
    }

    function _exitsAndBurns(SkimCensus memory c, Tally memory t) internal {
        for (uint256 k; k < memberIds.length; ++k) {
            if (_value(memberIds[k]).value == 0) continue;
            _tryCancel(k, 0);
            _check("after a member's rest tried to exit past the skim");
        }
        uint256 step = lpOf(address(pair)).balanceOf(lp) / BURN_STEPS;
        for (uint256 j; j < BURN_STEPS && step != 0; ++j) {
            vm.prank(lp);
            try pair.burn(step, lp) {
                ++t.burnSteps;
            } catch {
                break;
            }
            _check("after a burn step past the skim");
        }
        t.restExits += _restExitsInFull(false);
        _judgedSkim(sideIs0, type(uint256).max, c);
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        if (held != 0) {
            vm.prank(lp);
            try pair.burn(held, lp) {
                ++t.fullBurns;
            } catch { }
        }
        _check("after the last LP burn");
        _judgedSkim(true, type(uint256).max, c);
        _judgedSkim(false, type(uint256).max, c);
    }

    function _runSkimCase(Case memory c, Plan memory p, SkimCensus memory sc, Tally memory t) internal {
        emit log_named_uint("case lendBorrowBps", c.lendBorrowBps);
        emit log_named_uint("case token0 side", c.isToken0 ? 1 : 0);
        emit log_named_uint("case act", p.act);
        emit log_named_uint("case repay", p.repay);
        _build(c);
        if (memberIds.length == 0) return;
        ++t.cases;
        if (!c.isToken0) ++t.token1Cases;
        if (c.pastBudget) ++t.pastBudgetCases;
        if (c.withNonLent) ++t.nonLentCases;
        _fundTo(c.fundingBps);
        _perform(p.act, c.seed);
        if (c.timeBeforeRepay) {
            vm.warp(vm.getBlockTimestamp() + 3 days);
            pair.updateState();
        }
        _repayPart(p.repay);
        _donate(p.donation);
        if (p.donation != 0) ++t.donatedCases;
        if (_credit(sideIs0) != 0) ++t.creditCases;
        uint256 phantom = _phantom();
        if (phantom > t.largestPhantom) t.largestPhantom = phantom;
        _skimBoth(p.partialSkim, c.seed, sc);
        _exitsAndBurns(sc, t);
    }

    function _plan(uint256 index) internal pure returns (Plan memory p_) {
        p_.act = index % 5;
        p_.repay = (index / 5) % 3;
        p_.donation = index % 4 == 3 ? 7e18 + index : 0;
        p_.partialSkim = index % 6 == 5;
    }

    function _clearCase() internal {
        delete memberIds;
        delete memberOwners;
        delete debts;
        nonLentId = 0;
    }

    function _logTally(Tally memory t) internal {
        emit log_named_uint("cases", t.cases);
        emit log_named_uint("token1 cases", t.token1Cases);
        emit log_named_uint("cases lent past the lend budget", t.pastBudgetCases);
        emit log_named_uint("cases with non-lent walls", t.nonLentCases);
        emit log_named_uint("cases with a prepaid credit at the skim", t.creditCases);
        emit log_named_uint("cases with donations", t.donatedCases);
        emit log_named_uint("burn steps past a skim", t.burnSteps);
        emit log_named_uint("last LP burns", t.fullBurns);
        emit log_named_uint("rests that exited in full past a skim", t.restExits);
        emit log_named_uint("largest ownerless surplus over X - credit at a skim (wei)", t.largestPhantom);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSkimTakesOnlyWhatNobodyIsOwedTest is SkimNobodyIsOwedFixture {
    using FixedPointMathLib for uint256;

    struct Point {
        int256 front;
        int256 x;
        uint256 credit;
        uint256 receivable;
        uint256 envelope;
        uint256 memberGrowth;
        uint256 memberPrincipal;
        uint256 memberValue;
        uint256 advance;
    }

    struct Trace {
        uint256 paidGrowth;
        uint256 booked;
        uint256 unbooked;
        int256 xDrop;
    }

    uint256 internal constant PHANTOM_WEI = 32;

    function _envelopeCase(bool isToken0) internal pure returns (Case memory c_) {
        c_ = _case(2);
        c_.isToken0 = isToken0;
    }

    function _assertTakenToTheCredit(SkimRead memory r) internal view {
        assertTrue(r.ran, "the skim did not run");
        assertGt(r.credit, 0, "no prepaid credit stood at the skim");
        assertEq(int256(r.skimmed), r.x - int256(r.credit), "the skim took other than X - credit");
        assertEq(_creditCover(sideIs0), 0, "the skim left other than the prepaid credit behind");
        assertLt(int256(r.skimmed), r.ownerless, "the skim took the whole ownerless surplus");
    }

    function test_skimSurplus_afterAFillAtTheEnvelopeAndEveryRepay_takesOnlyWhatNobodyIsOwed() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        Case memory c = _envelopeCase(true);
        _build(c);
        _fundTo(c.fundingBps);
        int256 xBefore = _X(sideIs0);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        assertEq(
            int256(_advance()), xBefore - _X(sideIs0), "the advance is other than the unbooked growth the fill paid"
        );
        assertGt(_advance(), 1.9e18, "the fill at the envelope paid no growth past its booking");
        _repayEveryDebt();
        assertEq(_advance(), 0, "every repay left a surplus advance");
        uint256 phantom = _phantom();
        emit log_named_uint("ownerless surplus over X - credit (wei)", phantom);
        assertLe(phantom, 16, "every repay left a phantom credit past the rounding");
        _assertTakenToTheCredit(_judgedSkim(sideIs0, type(uint256).max, sc));
        _exitsAndBurns(sc, t);
        (int256 ownerless,) = _views().getRoundingSurplus(sideIs0);
        emit log_named_uint("prepaid credit left after the wind-down", _credit(sideIs0));
        emit log_named_int("ownerless surplus left after the wind-down", ownerless);
        emit log_named_int("X left after the wind-down", _X(sideIs0));
        _logSkimCensus(sc);
    }

    function test_skimSurplus_afterHandCancelsAtTheEnvelopeAndEveryRepay_takesOnlyWhatNobodyIsOwed() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        Case memory c = _envelopeCase(true);
        _build(c);
        _fundTo(c.fundingBps);
        int256 xBefore = _X(sideIs0);
        _handCancels(false);
        assertEq(int256(_advance()), xBefore - _X(sideIs0), "the advance is other than the unbooked growth paid");
        assertGt(_advance(), 0.8e18, "the hand cancels at the envelope paid no growth past their booking");
        _repayEveryDebt();
        assertEq(_advance(), 0, "every repay left a surplus advance");
        uint256 phantom = _phantom();
        emit log_named_uint("ownerless surplus over X - credit (wei)", phantom);
        assertLe(phantom, 16, "every repay left a phantom credit past the rounding");
        _assertTakenToTheCredit(_judgedSkim(sideIs0, type(uint256).max, sc));
        _exitsAndBurns(sc, t);
        _logSkimCensus(sc);
    }

    function test_skimSurplus_afterABookedHandCancelAndEveryRepay_leavesTheCreditItsRoundingWei() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        Case memory c = _envelopeCase(true);
        _build(c);
        _fundTo(c.fundingBps);
        _handCancels(true);
        _repayEveryDebt();
        uint256 phantom = _phantom();
        emit log_named_uint("ownerless surplus over X - credit (wei)", phantom);
        assertGt(phantom, 0, "the rounding left the ownerless surplus at X - credit");
        assertLe(phantom, 16, "a booked cancel left more than rounding between the two surpluses");
        _assertTakenToTheCredit(_judgedSkim(sideIs0, type(uint256).max, sc));
        _exitsAndBurns(sc, t);
        _logSkimCensus(sc);
    }

    function test_skimSurplus_afterAFillAtTheEnvelopeAndHalfTheRepays_leavesEveryExitAndBurnPaid() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        Case memory c = _envelopeCase(true);
        _build(c);
        _fundTo(c.fundingBps);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        assertGt(_advance(), 1.9e18, "the fill at the envelope paid no growth past its booking");
        _repayPart(REPAY_HALF);
        assertEq(_advance(), 0, "half the repays left a surplus advance their interest refills");
        assertLe(_phantom(), 16, "half the repays left a phantom credit past the rounding");
        _assertTakenToTheCredit(_judgedSkim(sideIs0, type(uint256).max, sc));
        _exitsAndBurns(sc, t);
        assertGt(t.burnSteps, 20, "the burns stopped before the step the hole shorted the pool at");
        _logTally(t);
        _logSkimCensus(sc);
    }

    function test_skimSurplus_afterALoneHandCancelAndHalfTheRepays_leavesEveryExitAndBurnPaid() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        Case memory c = _envelopeCase(true);
        _build(c);
        _fundTo(c.fundingBps);
        _handCancels(true);
        _repayPart(REPAY_HALF);
        _judgedSkim(sideIs0, type(uint256).max, sc);
        _exitsAndBurns(sc, t);
        _logTally(t);
        _logSkimCensus(sc);
    }

    function test_skimSurplus_token1SideAfterAFillAtTheEnvelopeAndEveryRepay_takesOnlyWhatNobodyIsOwed() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        Case memory c = _envelopeCase(false);
        _build(c);
        _fundTo(c.fundingBps);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        _repayEveryDebt();
        emit log_named_uint("ownerless surplus over X - credit", _phantom());
        SkimRead memory r = _judgedSkim(sideIs0, type(uint256).max, sc);
        assertGt(r.credit, 0, "no prepaid credit stood at the skim");
        _exitsAndBurns(sc, t);
        _logSkimCensus(sc);
    }

    function test_skimSurplus_lentPastTheBudgetAtTheFullRate_takesOnlyWhatNobodyIsOwed() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        Case memory c = _envelopeCase(true);
        c.pastBudget = true;
        c.lendBorrowBps = 10_000;
        c.members = 4;
        _runSkimCase(c, Plan({ act: ACT_FILL, repay: REPAY_ALL, donation: 3e18, partialSkim: false }), sc, t);
        _logTally(t);
        _logSkimCensus(sc);
    }

    function test_skimSurplus_aDonationWithNoCreditStanding_isTakenWhole() public {
        SkimCensus memory sc = _freshSkimCensus();
        Case memory c = _envelopeCase(true);
        _build(c);
        _fundTo(c.fundingBps);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        assertEq(_credit(sideIs0), 0, "a prepaid credit stood before any repay");
        uint256 donation = 5e18 + 3;
        _side().mint(address(pair), donation);
        SkimRead memory r = _judgedSkim(sideIs0, type(uint256).max, sc);
        assertGe(r.skimmed, donation, "the skim left part of a donation nobody is owed");
        assertEq(int256(r.skimmed), r.x, "with no credit the skim took other than the backing surplus");
    }

    function test_skimSurplus_partialCapsUnderACredit_takeOnlyWhatNobodyIsOwedInTotal() public {
        SkimCensus memory sc = _freshSkimCensus();
        Case memory c = _envelopeCase(true);
        _build(c);
        _fundTo(c.fundingBps);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        _repayEveryDebt();
        int256 cover = _creditCover(sideIs0);
        uint256 total;
        for (uint256 i; i < 4; ++i) {
            total += _judgedSkim(sideIs0, uint256(cover) / 3 + 1, sc).skimmed;
        }
        assertEq(int256(total), cover, "the capped skims took other than X - credit in total");
        assertEq(_judgedSkim(sideIs0, type(uint256).max, sc).skimmed, 0, "a skim took from the prepaid credit");
    }

    function test_skimSurplus_everyCurveTokenAndLendBorrowRate_takesOnlyWhatNobodyIsOwed() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        for (uint256 index; index < 80; ++index) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            _runSkimCase(_case(index), _plan(index), sc, t);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearCase();
        }
        _logTally(t);
        _logSkimCensus(sc);
        assertGe(t.cases, 72, "too few cases built a shared lent tick");
        assertGt(t.token1Cases, 20, "too few token1 cases");
        assertGt(t.creditCases, 30, "too few cases skimmed under a prepaid credit");
        assertGt(sc.heldBackByTheCredit, 10, "the credit held the skim back too rarely to measure");
        assertGt(sc.takenToTheCredit, 5, "too few skims took exactly X - credit");
        assertGe(sc.deepestCoverAfter, 0, "a skim left X under the prepaid credit");
    }

    /// forge-config: default.fuzz.runs = 32
    /// forge-config: ci.fuzz.runs = 32
    function testFuzz_skimSurplus_takesOnlyWhatNobodyIsOwed(
        uint256 curve,
        uint256 seed,
        uint256 members,
        uint256 fundingBps,
        uint256 knobs
    ) public {
        Case memory c;
        c.curve = curve % CurvePresets.every().length;
        c.lendBorrowBps = _rate(knobs >> 1);
        c.isToken0 = (knobs >> 3) & 1 == 0;
        c.members = bound(members, 1, 5);
        c.seed = seed;
        c.withNonLent = (knobs >> 4) & 1 == 0;
        c.pastBudget = (knobs >> 5) & 1 == 1;
        c.fundingBps = bound(fundingBps, 500, 9500);
        c.timeBeforeRepay = (knobs >> 6) & 1 == 1;
        Plan memory p = Plan({
            act: (knobs >> 7) % 5,
            repay: (knobs >> 10) % 3,
            donation: (knobs >> 12) & 1 == 1 ? bound(seed, 1, 50e18) : 0,
            partialSkim: (knobs >> 13) & 1 == 1
        });
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        _runSkimCase(c, p, sc, t);
        _logSkimCensus(sc);
    }

    function _point() internal view returns (Point memory p_) {
        p_.front = _views().getFrontedYield(sideIs0);
        p_.x = _X(sideIs0);
        p_.credit = _credit(sideIs0);
        p_.advance = _views().getSurplusAdvance(sideIs0);
        p_.receivable = pair.supplierReceivableOf(sideIs0);
        uint256 gross = _gross(sideIs0);
        p_.envelope = pair.committedSideCap(sideIs0).zeroFloorSub(gross);
        Members memory m = _members();
        p_.memberGrowth = m.growth;
        p_.memberValue = m.total;
        for (uint256 k; k < m.principal.length; ++k) {
            p_.memberPrincipal += m.principal[k];
        }
    }

    function _logPoint(string memory tag, Point memory p) internal {
        emit log_string(tag);
        emit log_named_int("  front", p.front);
        emit log_named_int("  X", p.x);
        emit log_named_uint("  credit", p.credit);
        emit log_named_uint("  surplus advance", p.advance);
        emit log_named_uint("  receivable", p.receivable);
        emit log_named_uint("  envelope", p.envelope);
        emit log_named_uint("  member growth", p.memberGrowth);
    }

    function _step(Point memory before, Point memory afterStep, Trace memory t) internal pure {
        uint256 delivered = before.memberValue - afterStep.memberValue;
        uint256 principalOut = before.memberPrincipal - afterStep.memberPrincipal;
        uint256 growth = delivered.zeroFloorSub(principalOut);
        uint256 booked = uint256(afterStep.front - before.front);
        t.paidGrowth += growth;
        t.booked += booked;
        t.unbooked += growth.zeroFloorSub(booked);
        t.xDrop += before.x - afterStep.x;
    }

    function _logTrace(Trace memory t) internal {
        emit log_named_uint("growth paid by the exits", t.paidGrowth);
        emit log_named_uint("growth booked onto the front", t.booked);
        emit log_named_uint("growth paid unbooked", t.unbooked);
        emit log_named_int("X drop over the exits", t.xDrop);
    }

    function _windDownAndLog() internal returns (uint256 phantomAfterRepays_) {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory tally;
        _repayEveryDebt();
        _logPoint("after every repay", _point());
        phantomAfterRepays_ = _phantom();
        emit log_named_uint("phantom credit after every repay (ownerless - (X - credit))", phantomAfterRepays_);
        assertEq(_views().getSurplusAdvance(sideIs0), 0, "every repay left a surplus advance");
        assertLe(phantomAfterRepays_, PHANTOM_WEI, "every repay left a phantom credit past the rounding");
        _judgedSkim(sideIs0, type(uint256).max, sc);
        _exitsAndBurns(sc, tally);
        (int256 ownerless, uint256 skimmable) = _views().getRoundingSurplus(sideIs0);
        emit log_named_uint("credit left after the wind-down", _credit(sideIs0));
        emit log_named_int("ownerless left after the wind-down", ownerless);
        emit log_named_uint("skimmable left after the wind-down", skimmable);
        emit log_named_uint("phantom left after the wind-down", _phantom());
        assertLe(_phantom(), PHANTOM_WEI, "the wind-down left a phantom credit past the rounding");
        emit log_named_uint("reserve shares left after the wind-down", _ledger(sideIs0).reserveShares);
        emit log_named_uint("supply shares left after the wind-down", _ledger(sideIs0).totalSupplyShares);
        emit log_named_uint("genesis-locked LP", _views().getLockedLiquidity());
        emit log_named_uint("LP supply left", lpOf(address(pair)).totalSupply());
        _logSkimCensus(sc);
    }

    function _traceFill(bool isToken0) internal {
        Case memory c = _case(2);
        c.isToken0 = isToken0;
        _build(c);
        _fundTo(c.fundingBps);
        Point memory before = _point();
        _logPoint("before the fill", before);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        Point memory afterFill = _point();
        _logPoint("after the fill", afterFill);
        Trace memory t;
        _step(before, afterFill, t);
        _logTrace(t);
        assertEq(afterFill.advance, t.unbooked, "the fill advanced other than the growth it paid unbooked");
        assertEq(int256(t.unbooked), t.xDrop, "the surplus fell by other than the growth paid unbooked");
        uint256 phantom = _windDownAndLog();
        emit log_named_int("phantom - unbooked (wei)", int256(phantom) - int256(t.unbooked));
    }

    function _traceHands(bool lone) internal {
        Case memory c = _case(2);
        _build(c);
        _fundTo(c.fundingBps);
        Trace memory t;
        uint256[] memory order = _ratioOrder(_members(), true);
        uint256 n = lone ? 1 : order.length;
        for (uint256 i; i < n; ++i) {
            Point memory before = _point();
            _handTake(order[i], _handMax(order[i]));
            Point memory afterCancel = _point();
            _logPoint("after a hand cancel", afterCancel);
            _step(before, afterCancel, t);
        }
        _logTrace(t);
        assertEq(_views().getSurplusAdvance(sideIs0), t.unbooked, "the cancels advanced other than the growth unbooked");
        assertEq(int256(t.unbooked), t.xDrop, "the surplus fell by other than the growth paid unbooked");
        if (lone) assertEq(t.unbooked, 0, "a booked cancel paid growth unbooked");
        uint256 phantom = _windDownAndLog();
        emit log_named_int("phantom - unbooked (wei)", int256(phantom) - int256(t.unbooked));
    }

    function test_trace_fillAtTheEnvelopeToken0_advancesTheGrowthItPaysUnbookedAndLeavesNoPhantom() public {
        _traceFill(true);
    }

    function test_trace_fillAtTheEnvelopeToken1_advancesTheGrowthItPaysUnbookedAndLeavesNoPhantom() public {
        _traceFill(false);
    }

    function test_trace_handCancelsAtTheEnvelope_advanceTheGrowthTheyPayUnbookedAndLeaveNoPhantom() public {
        _traceHands(false);
    }

    function test_trace_loneBookedHandCancel_advancesNothingAndLeavesNoPhantom() public {
        _traceHands(true);
    }
}

