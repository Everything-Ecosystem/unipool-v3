// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { SkimNobodyIsOwedFixture } from "./UniPoolPairSkimTakesOnlyWhatNobodyIsOwed.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

abstract contract SurplusAdvanceWriteDownDifferentialFixture is SkimNobodyIsOwedFixture {
    address internal constant FRESH_LP = address(0x1E1E);
    uint256 internal constant FILL_THEN_WHOLE_BOOK = 0;
    uint256 internal constant HANDS_THEN_PART_OF_THE_BOOK = 1;
    uint256 internal constant FILL_THEN_A_LATER_LOAN_OUTLIVES_THE_WRITE_DOWN = 2;
    uint256 internal constant TOKEN0_CASES = 80;

    struct WriteDownCensus {
        uint256 ran;
        uint256 paidUnbooked;
        uint256 advanced;
        uint256 lpBurns;
        uint256 freshLpBurns;
        uint256 memberExits;
    }

    function _advanceOf(bool isT0) internal view returns (uint256 advance_) {
        (bool ok, bytes memory ret) = address(pair).staticcall(abi.encodeWithSignature("getSurplusAdvance(bool)", isT0));
        if (ok && ret.length == 32) advance_ = abi.decode(ret, (uint256));
    }

    function _scenarioName(uint256 scenario) internal pure returns (string memory name_) {
        if (scenario == FILL_THEN_WHOLE_BOOK) return "fillThenWholeBook";
        if (scenario == HANDS_THEN_PART_OF_THE_BOOK) return "handsThenPartOfTheBook";
        name_ = "fillThenALaterLoan";
    }

    function _matrixCase(uint256 index) internal pure returns (Case memory c_) {
        c_ = _case(index);
        c_.isToken0 = index < TOKEN0_CASES;
    }

    function _casesAtRate(uint256 rateIndex) internal pure returns (uint256[] memory indices_) {
        indices_ = new uint256[](TOKEN0_CASES / 2);
        for (uint256 i; i < indices_.length; ++i) {
            indices_[i] = (i / 20) * TOKEN0_CASES + (i % 20) * 4 + rateIndex;
        }
    }

    function _crash(bool wholeBook) internal returns (uint256 liquidated_, bool accrued_) {
        for (uint256 step; step < 120; ++step) {
            if (liquidated_ != 0 && (!wholeBook || _ledger(sideIs0).totalBorrowed == 0)) break;
            vm.warp(vm.getBlockTimestamp() + 90 days);
            try pair.updateState() { }
            catch {
                return (liquidated_, false);
            }
            for (uint256 k; k < 8; ++k) {
                LiquidationResult memory r = pair.liquidate(type(uint256).max);
                uint256 ticks = sideIs0 ? r.liquidatedTicks0 : r.liquidatedTicks1;
                if (ticks == 0) break;
                liquidated_ += ticks;
            }
        }
        pair.stabilize();
        accrued_ = true;
    }

    function _mintFreshLp(uint256 bps) internal {
        pair.stabilize();
        (uint256 b0, uint256 b1) = _views().getMintBasis();
        uint128 a0 = uint128(b0 * bps / 10_000 + 1);
        uint128 a1 = uint128(uint256(a0) * b1 / b0);
        token0.mint(FRESH_LP, a0);
        token1.mint(FRESH_LP, a1);
        vm.startPrank(FRESH_LP);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(a0, a1, FRESH_LP, "");
        vm.stopPrank();
        assertGt(lpOf(address(pair)).balanceOf(FRESH_LP), 0, "the fresh LP's mint minted nothing");
    }

    function _laterLoan() internal {
        (bool ok, int24 farTick) = _liqTick(sideIs0, 600);
        if (!ok) (ok, farTick) = _liqTick(sideIs0, 300);
        if (ok) _borrowAt(sideIs0, _borrowRoom(farTick, sideIs0) / 2, farTick);
    }

    function _burnAll(address who) internal returns (bool burned_) {
        uint256 held = lpOf(address(pair)).balanceOf(who);
        if (held == 0) return false;
        vm.prank(who);
        (uint128 paid0, uint128 paid1) = pair.burn(held, who);
        assertGt(paid0, 0, "an LP burn paid no token0");
        assertGt(paid1, 0, "an LP burn paid no token1");
        assertEq(lpOf(address(pair)).balanceOf(who), 0, "an LP burn left part of the LP it was asked to burn");
        burned_ = true;
    }

    function _memberExits() internal returns (uint256 exited_) {
        for (uint256 k; k < memberIds.length; ++k) {
            if (_value(memberIds[k]).value == 0) continue;
            (bool ok, uint256 paid) = _tryCancel(k, 0);
            if (!ok) _explainRefusal(k);
            assertGt(paid, 0, "a member's rest exited for nothing");
            ++exited_;
        }
        _check("after the members' rests exit");
    }

    function _emit(string memory tag, string memory field, uint256 value) internal {
        emit log_named_uint(string.concat("  ", tag, " ", field), value);
    }

    function _emitBalances(string memory tag, string memory who, address account) internal {
        _emit(tag, string.concat(who, "0"), token0.balanceOf(account));
        _emit(tag, string.concat(who, "1"), token1.balanceOf(account));
    }

    function _emitJunior(string memory tag) internal {
        Ledger memory l = _ledger(sideIs0);
        _emit(tag, "juniorReserve", l.pricingReserve);
        _emit(tag, "juniorShares", l.reserveShares);
        _emit(tag, "supplyShares", l.totalSupplyShares);
        (uint256 b0, uint256 b1) = _views().getMintBasis();
        _emit(tag, "mintBasis0", b0);
        _emit(tag, "mintBasis1", b1);
    }

    function _emitOutcome(string memory tag) internal {
        _emitBalances(tag, "lp", lp);
        _emitBalances(tag, "freshLp", FRESH_LP);
        _emitBalances(tag, "borrower", borrower);
        _emitBalances(tag, "taker", taker);
        uint256 members0;
        uint256 members1;
        for (uint256 k; k < memberOwners.length; ++k) {
            members0 += token0.balanceOf(memberOwners[k]);
            members1 += token1.balanceOf(memberOwners[k]);
        }
        _emit(tag, "members0", members0);
        _emit(tag, "members1", members1);
        _emitBalances(tag, "skim", SKIM_TO);
        _emit(tag, "phantom", _phantom());
        _emit(tag, "advance", _advanceOf(sideIs0));
    }

    function _reachTheWriteDown(Case memory c, uint256 scenario)
        internal
        returns (string memory missed_, uint256 unbookedPaid_, uint256 advance_)
    {
        _build(c);
        _fundTo(c.fundingBps);
        int256 xBefore = _X(sideIs0);
        if (scenario == HANDS_THEN_PART_OF_THE_BOOK) {
            _handCancels(false);
        } else if (!_act(WHOLE_OFFER, FILL_ALL)) {
            return ("the fill at the envelope refused", 0, 0);
        }
        int256 xAfter = _X(sideIs0);
        if (xAfter < xBefore) unbookedPaid_ = uint256(xBefore - xAfter);
        if (scenario == HANDS_THEN_PART_OF_THE_BOOK) _repayPart(REPAY_HALF);
        if (scenario == FILL_THEN_A_LATER_LOAN_OUTLIVES_THE_WRITE_DOWN) {
            _mintFreshLp(20_000);
            _laterLoan();
        }
        advance_ = _advanceOf(sideIs0);
        (uint256 liquidated, bool accrued) = _crash(scenario == FILL_THEN_WHOLE_BOOK);
        if (!accrued) return ("the accrual reverted before the book was written down", unbookedPaid_, advance_);
        _check("after the crash");
        if (liquidated == 0) {
            missed_ = "no loan was written down";
        } else if (scenario == FILL_THEN_WHOLE_BOOK && _ledger(sideIs0).totalBorrowed != 0) {
            missed_ = "the book outlived the crash";
        }
    }

    function _windDown(uint256 scenario, WriteDownCensus memory t) internal {
        t.memberExits += _memberExits();
        assertTrue(_burnAll(lp), "the LP held no LP to burn at the wind-down");
        ++t.lpBurns;
        if (scenario == FILL_THEN_A_LATER_LOAN_OUTLIVES_THE_WRITE_DOWN) {
            assertTrue(_burnAll(FRESH_LP), "the fresh LP held no LP to burn at the wind-down");
            ++t.freshLpBurns;
        }
        _check("after the last LP burns");
    }

    function _runWriteDown(uint256 index, Case memory c, uint256 scenario, WriteDownCensus memory t) internal {
        string memory tag = string.concat("writedown ", vm.toString(index), " ", _scenarioName(scenario));
        (string memory missed, uint256 unbookedPaid, uint256 advance) = _reachTheWriteDown(c, scenario);
        if (bytes(missed).length != 0) {
            emit log_named_string(string.concat("  ", tag, " notReached"), missed);
            return;
        }
        _emit(tag, "unbookedPaidByTheAct", unbookedPaid);
        _emit(tag, "advanceBeforeTheWriteDown", advance);
        _emitJunior(string.concat(tag, " afterTheWriteDown"));
        SkimCensus memory sc = _freshSkimCensus();
        _judgedSkim(sideIs0, type(uint256).max, sc);
        _repayEveryDebt();
        assertEq(_ledger(true).totalBorrowed + _ledger(false).totalBorrowed, 0, "a debt outlived every repay");
        _windDown(scenario, t);
        _judgedSkim(true, type(uint256).max, sc);
        _judgedSkim(false, type(uint256).max, sc);
        _emitOutcome(string.concat(tag, " afterTheWindDown"));
        ++t.ran;
        if (unbookedPaid != 0) ++t.paidUnbooked;
        if (advance != 0) ++t.advanced;
    }

    function _runCases(uint256[] memory indices, bool onTheMatrix) internal returns (WriteDownCensus memory t_) {
        for (uint256 i; i < indices.length; ++i) {
            Case memory c = onTheMatrix ? _matrixCase(indices[i]) : _case(indices[i]);
            for (uint256 scenario; scenario < 3; ++scenario) {
                uint256 freePointer = FrameMemory.mark();
                uint256 snap = vm.snapshotState();
                _runWriteDown(indices[i], c, scenario, t_);
                vm.revertToStateAndDelete(snap);
                FrameMemory.release(freePointer);
                _clearCase();
            }
        }
        emit log_named_uint("write-down scenarios wound down", t_.ran);
        emit log_named_uint("  where the act paid growth past its booking", t_.paidUnbooked);
        emit log_named_uint("  with an advance before the write-down", t_.advanced);
        emit log_named_uint("  LP burns that paid both tokens", t_.lpBurns);
        emit log_named_uint("  fresh LP burns that paid both tokens", t_.freshLpBurns);
        emit log_named_uint("  member rests that exited", t_.memberExits);
    }

    function _assertEveryRunPaid(WriteDownCensus memory t) internal pure {
        assertGt(t.ran, 0, "no write-down scenario wound down");
        assertEq(t.lpBurns, t.ran, "a write-down scenario wound down without an LP burn");
    }

    function _assertTheRateCovered(WriteDownCensus memory t) internal pure {
        _assertEveryRunPaid(t);
        assertGe(t.ran, 60, "too few write-downs wound down at this rate");
        assertGe(t.paidUnbooked, 10, "too few acts paid growth past their booking at this rate");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSurplusAdvanceWriteDownDifferentialTest is SurplusAdvanceWriteDownDifferentialFixture {
    function test_writeDown_atTheEnvelopeOnBothTokens_leavesEveryActorButTheSkimWhereMainLeavesThem() public {
        uint256[] memory indices = new uint256[](2);
        (indices[0], indices[1]) = (2, 3);
        WriteDownCensus memory t = _runCases(indices, false);
        _assertEveryRunPaid(t);
        assertEq(t.ran, 6, "a write-down at the envelope did not wind down");
    }

    function test_writeDown_withNoLendBorrowRate_leavesEveryActorButTheSkimWhereMainLeavesThem() public {
        _assertTheRateCovered(_runCases(_casesAtRate(0), true));
    }

    function test_writeDown_atALendBorrowRateOfOneBps_leavesEveryActorButTheSkimWhereMainLeavesThem() public {
        _assertTheRateCovered(_runCases(_casesAtRate(1), true));
    }

    function test_writeDown_atALendBorrowRateOfOnePercent_leavesEveryActorButTheSkimWhereMainLeavesThem() public {
        _assertTheRateCovered(_runCases(_casesAtRate(2), true));
    }

    function test_writeDown_atTheFullLendBorrowRate_leavesEveryActorButTheSkimWhereMainLeavesThem() public {
        _assertTheRateCovered(_runCases(_casesAtRate(3), true));
    }
}

