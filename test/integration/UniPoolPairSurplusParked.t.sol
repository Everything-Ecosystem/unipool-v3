// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanId } from "../../src/UniPoolTypes.sol";
import { CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { SurplusSkimJudge } from "./SurplusSkimJudge.t.sol";
import { SharedLentTickParkedFixture } from "./UniPoolPairSharedLentTickFillsProRataParked.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSurplusParkedTest is SharedLentTickParkedFixture, SurplusSkimJudge {
    using FixedPointMathLib for uint256;

    function _skimVia(bool isT0, uint256 maxAmount) internal override returns (uint256 skimmed_) {
        skimmed_ = factory.skimSurplus(_views(), isT0, SKIM_TO, maxAmount);
    }

    function _advance() internal view returns (uint256 advance_) {
        advance_ = _views().getSurplusAdvance(true);
    }

    function _repayEveryToken0Loan(uint256 first, uint256 last) internal returns (uint256 repaid_) {
        for (uint256 id = first; id < last; ++id) {
            (bool ok,) = address(this).call(abi.encodeWithSignature("repayToken0(uint256)", id));
            if (ok) ++repaid_;
        }
    }

    function repayToken0(uint256 id) external {
        require(msg.sender == address(this));
        _repayToken0(LoanId.wrap(id));
    }

    function _parkedFill(bool pastTheCredit) internal returns (uint256 first_, uint256 last_, uint256 unbooked_) {
        first_ = LoanId.unwrap(_views().getNextLoanId());
        assertTrue(_parkWithMembers(_two(0, LAST_JOIN), _twoSizes(LENT_WALL, LENT_WALL), 0, true), "not parked");
        last_ = LoanId.unwrap(_views().getNextLoanId());
        Members memory m = _members();
        if (pastTheCredit) {
            for (uint256 i; i < 12 && m.growth <= _credit(true); ++i) {
                vm.warp(vm.getBlockTimestamp() + PARKING_ACCRUAL);
                pair.updateState();
                m = _members();
            }
            emit log_named_uint("members' growth at the fill", m.growth);
            emit log_named_uint("prepaid credit at the fill", _credit(true));
            token0.mint(address(pair), 2 * m.growth);
            _check("after the donation that funds the members' growth past the credit");
        } else {
            _drainSurplusTo(m.growth / 3);
        }
        assertTrue(_fencedDoorParked(), "the side was not parked at the fill");
        int256 coverBefore = _creditCover(true);
        uint256 advanceBefore = _advance();
        int256 gapBefore = _phantomGap(true);
        (bool landed,) = _fill(FILL_ALL);
        assertTrue(landed, "the fill of the parked tick did not land");
        _check("after the fill of the parked tick");
        int256 paidUnbooked = coverBefore - _creditCover(true);
        emit log_named_int("growth the parked fill paid past its booking", paidUnbooked);
        assertGe(paidUnbooked, 0, "the parked fill raised X - credit");
        unbooked_ = uint256(paidUnbooked);
        if (pastTheCredit) assertGt(unbooked_, 0, "the parked fill paid no growth past the credit");
        assertEq(
            _advance() - advanceBefore, unbooked_, "the parked fill advanced other than the growth it paid unbooked"
        );
        assertApproxEqAbs(
            _phantomGap(true), gapBefore, 32, "the parked fill moved the ownerless surplus past X - credit + advance"
        );
    }

    function _windDownAndAssert(SkimCensus memory sc) internal {
        assertEq(_views().getTotalBorrowed0(), 0, "a loan is still open");
        assertEq(_advance(), 0, "a surplus advance outlived every loan");
        _judgedSkim(true, type(uint256).max, sc);
        _restExitsInFull("past the skim");
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        if (held != 0) {
            vm.prank(lp);
            try pair.burn(held, lp) { } catch { }
        }
        _check("after the last LP burn");
        _judgedSkim(true, type(uint256).max, sc);
        int256 phantom = _phantomGap(true);
        emit log_named_int("ownerless surplus past X - credit + advance after the wind-down", phantom);
        assertLe(phantom, 32, "the parked fill left a phantom credit past the rounding");
        _logSkimCensus(sc);
    }

    function test_surplusAdvance_aParkedSidesFill_thenItsBacklogRepaidInsteadOfLiquidated_leavesNoPhantom() public {
        SkimCensus memory sc = _freshSkimCensus();
        (uint256 first, uint256 last,) = _parkedFill(false);
        emit log_named_uint("loans repaid instead of liquidated", _repayEveryToken0Loan(first, last));
        _windDownAndAssert(sc);
    }

    function test_surplusAdvance_aParkedSidesFill_thenItsBacklogLiquidatedAndTheHealthyLoanRepaid_leavesNoPhantom()
        public
    {
        SkimCensus memory sc = _freshSkimCensus();
        (uint256 first, uint256 last,) = _parkedFill(false);
        _fundByRepay();
        _repayEveryToken0Loan(first, last);
        _windDownAndAssert(sc);
    }

    function test_surplusAdvance_aParkedSidesFillPastTheCredit_thenTheHealthyLoanRepaysAndTheBacklogHeals_leavesNoPhantom()
        public
    {
        SkimCensus memory sc = _freshSkimCensus();
        (uint256 first, uint256 last,) = _parkedFill(true);
        uint256 patient = LoanId.unwrap(patientLoan);
        assertEq(_repayEveryToken0Loan(patient, patient + 1), 1, "the healthy loan did not repay before the heal");
        _check("after the healthy loan repaid");
        _healBacklog();
        _repayEveryToken0Loan(first, last);
        _windDownAndAssert(sc);
    }

    function test_surplusAdvance_aParkedSidesFillPastTheCredit_thenTheBacklogHealsAndTheHealthyLoanRepays_leavesNoPhantom()
        public
    {
        SkimCensus memory sc = _freshSkimCensus();
        (uint256 first, uint256 last,) = _parkedFill(true);
        _healBacklog();
        emit log_named_uint("surplus advance the heal kept", _advance());
        emit log_named_uint("loans repaid after the heal", _repayEveryToken0Loan(first, last));
        _windDownAndAssert(sc);
    }

    function test_surplusAdvance_aParkedSidesFillPastTheCredit_thenEveryLoanRepaidInsteadOfLiquidated_leavesNoPhantom()
        public
    {
        SkimCensus memory sc = _freshSkimCensus();
        (uint256 first, uint256 last,) = _parkedFill(true);
        emit log_named_uint("loans repaid instead of liquidated", _repayEveryToken0Loan(first, last));
        _windDownAndAssert(sc);
    }

    function _parkedSkimCase(Spec memory spec, SkimCensus memory sc) internal returns (bool parked_) {
        parked_ = _parkSpec(spec);
        if (!parked_) return false;
        Members memory m = _members();
        _drainSurplusTo(m.growth.fullMulDiv(spec.fundingBps, 10_000));
        _judgedSkim(true, type(uint256).max, sc);
        int256 coverBefore = _creditCover(true);
        int256 advanceBefore = int256(uint256(_views().getSurplusAdvance(true)));
        _fill(spec.partialOffer ? _partOfTheWholeOffer(spec.seed) : FILL_ALL);
        _check("after the fill of the parked tick");
        int256 paidUnbooked = coverBefore - _creditCover(true);
        uint256 advanceAfter = _views().getSurplusAdvance(true);
        int256 advanced = int256(advanceAfter) - advanceBefore;
        assertLe(advanced, paidUnbooked, "the parked fill advanced past the growth it paid unbooked");
        if (advanceAfter < _surplusAdvanceRoom(true)) {
            assertEq(advanced, paidUnbooked, "the parked fill advanced less than the growth it paid unbooked");
        }
        _judgedSkim(true, type(uint256).max, sc);
        _fundByRepay();
        _judgedSkim(true, type(uint256).max, sc);
        _judgedSkim(false, type(uint256).max, sc);
        _restExitsInFull("past the skim");
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        if (held != 0) {
            vm.prank(lp);
            try pair.burn(held, lp) { } catch { }
        }
        _check("after the last LP burn");
        _judgedSkim(true, type(uint256).max, sc);
        _judgedSkim(false, type(uint256).max, sc);
        (int256 ownerless,) = _views().getRoundingSurplus(true);
        assertLe(
            ownerless - _creditCover(true) - int256(uint256(_views().getSurplusAdvance(true))),
            32,
            "the parked case left a phantom credit past the rounding"
        );
    }

    function test_skimSurplus_parkedTwoMemberTickFilledThenRepaid_takesOnlyWhatNobodyIsOwed() public {
        SkimCensus memory sc = _freshSkimCensus();
        assertTrue(_parkWithMembers(_two(0, LAST_JOIN), _twoSizes(LENT_WALL, LENT_WALL), 0, true), "not parked");
        Members memory m = _members();
        _drainSurplusTo(m.growth / 3);
        SkimRead memory parkedRead = _judgedSkim(true, type(uint256).max, sc);
        assertTrue(parkedRead.parked, "the skim ran on a parked side");
        (bool landed,) = _fill(FILL_ALL);
        assertTrue(landed, "the fill of the parked tick did not land");
        _check("after the fill of the parked tick");
        _fundByRepay();
        SkimRead memory r = _judgedSkim(true, type(uint256).max, sc);
        assertTrue(r.ran, "the skim did not run once the backlog was liquidated");
        _restExitsInFull("past the skim");
        _logSkimCensus(sc);
    }

    function test_skimSurplus_parkedSharedTickOnEveryCurveAndLendBorrowRate_takesOnlyWhatNobodyIsOwed() public {
        SkimCensus memory sc = _freshSkimCensus();
        uint16[4] memory rates = [uint16(0), 1, 100, 10_000];
        uint256 cases = CurvePresets.every().length * 4;
        uint256 parked;
        for (uint256 index; index < cases; ++index) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            _reopen(index / 4, rates[index % 4]);
            Spec memory spec =
                _spec(index * 7919 + 13, 2 + index % 4, 1000 + (index * 2711) % 8000, index % 3 == 0, index % 5 == 4);
            if (_parkedSkimCase(spec, sc)) ++parked;
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clear();
        }
        emit log_named_uint("parked cases", parked);
        _logSkimCensus(sc);
        assertGe(parked * 4, cases * 3, "fewer than three cases in four parked");
        assertGt(sc.parkedRefusals, parked / 2, "the skim refused too few parked sides");
        assertGe(sc.deepestCoverAfter, 0, "a skim left X under the prepaid credit");
    }
}
