// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { SkimNobodyIsOwedFixture } from "./UniPoolPairSkimTakesOnlyWhatNobodyIsOwed.t.sol";

abstract contract SurplusAdvanceFixture is SkimNobodyIsOwedFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant PHANTOM_WEI = 32;

    struct Matrix {
        uint256 cases;
        uint256 largestPhantomAfterTheWindDown;
    }

    function _free() internal view returns (int256 free_) {
        free_ = _creditCover(sideIs0) + int256(_advance());
    }

    function _envelope(bool isToken0) internal returns (int256 freeBefore_) {
        Case memory c = _case(2);
        c.isToken0 = isToken0;
        _build(c);
        _fundTo(c.fundingBps);
        freeBefore_ = _free();
        assertEq(_advance(), 0, "a surplus advance stood before any exit at the envelope");
    }

    function _assertConserved(int256 freeBefore, string memory where) internal view {
        int256 drift = _free() - freeBefore;
        assertLe(drift < 0 ? -drift : drift, int256(PHANTOM_WEI), where);
    }

    function _assertReleased(int256 freeBefore) internal {
        assertEq(_advance(), 0, "every repay left a surplus advance");
        uint256 phantom = _phantom();
        emit log_named_uint("phantom credit after every repay (wei)", phantom);
        assertLe(phantom, PHANTOM_WEI, "every repay left a phantom credit past the rounding");
        _assertConserved(freeBefore, "the repays released other than the advance");
    }

    function _windDownAndAssert() internal {
        _windDownAndAssert(PHANTOM_WEI);
    }

    function _windDownAndAssert(uint256 rounding) internal {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        SkimRead memory r = _judgedSkim(sideIs0, type(uint256).max, sc);
        assertGe(r.skimmed + rounding, uint256(r.ownerless), "the skim left an ownerless surplus behind");
        _exitsAndBurns(sc, t);
        uint256 left = _phantom();
        emit log_named_uint("phantom credit after the wind-down (wei)", left);
        assertLe(left, rounding, "the wind-down left a phantom credit past the rounding");
        _logSkimCensus(sc);
    }

    function _crash(bool wholeBook) internal returns (uint256 liquidated_) {
        for (uint256 step; step < 120; ++step) {
            if (liquidated_ != 0 && (!wholeBook || _ledger(sideIs0).totalBorrowed == 0)) break;
            vm.warp(vm.getBlockTimestamp() + 90 days);
            pair.updateState();
            for (uint256 k; k < 8; ++k) {
                LiquidationResult memory r = pair.liquidate(type(uint256).max);
                uint256 ticks = sideIs0 ? r.liquidatedTicks0 : r.liquidatedTicks1;
                if (ticks == 0) break;
                liquidated_ += ticks;
            }
        }
        pair.stabilize();
    }

    function _assertAdvanceInsideTheReceivable(string memory where) internal view {
        int256 front = _views().getFrontedYield(sideIs0);
        uint256 room = pair.supplierReceivableOf(sideIs0).zeroFloorSub(front > 0 ? uint256(front) : 0);
        if (_gross(sideIs0) == 0) room = 0;
        assertLe(_advance(), room, where);
    }

    function _runAdvanceCase(Case memory c, Plan memory p, SkimCensus memory sc, Tally memory t, Matrix memory m)
        internal
    {
        uint256 casesBefore = t.cases;
        _runSkimCase(c, p, sc, t);
        if (t.cases == casesBefore) return;
        ++m.cases;
        uint256 phantom = _phantom();
        if (phantom > m.largestPhantomAfterTheWindDown) m.largestPhantomAfterTheWindDown = phantom;
        assertLe(phantom, PHANTOM_WEI, "the wind-down left a phantom credit past the rounding");
        assertEq(_advance(), 0, "the wind-down left a surplus advance");
    }

    function _logMatrix(Matrix memory m) internal {
        emit log_named_uint("cases", m.cases);
        emit log_named_uint("largest phantom credit after the wind-down (wei)", m.largestPhantomAfterTheWindDown);
    }
}

contract SurplusAdvanceTrickster {
    IUniPoolPair internal immutable PAIR;
    MockERC20 internal immutable TOKEN0;
    MockERC20 internal immutable TOKEN1;

    constructor(IUniPoolPair pair, MockERC20 token0, MockERC20 token1) {
        (PAIR, TOKEN0, TOKEN1) = (pair, token0, token1);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function place(bool isToken0, int24 tick, uint128 amount) external returns (uint256 id_) {
        bytes memory batch;
        (id_,, batch) = PAIR.placeOrder(isToken0, tick, amount, true, address(0));
        OrderBook.keep(OrderBook.BOOK, address(PAIR), batch);
    }

    function repayInSlices(LoanId id, uint256 slices) external returns (uint256 repaid_) {
        for (uint256 k; k < slices; ++k) {
            bytes memory batch = LoanBook.batchOf(address(PAIR), id);
            LoanInfo memory l = PAIR.getLoan(batch, id);
            if (l.owner == address(0) || l.amount == 0) break;
            RepayParams memory params;
            params.loanId = id;
            params.amount = k + 1 == slices ? l.amount : uint128(uint256(l.amount) / (slices - k));
            params.deadline = uint40(block.timestamp + 1);
            (,, bytes memory kept) = PAIR.repay(params, batch);
            LoanBook.keep(LoanBook.BOOK, address(PAIR), kept);
            ++repaid_;
        }
    }

    function fillThenRepayThenCancel(bool isToken0Out, int24 tick, LoanId id, uint256 orderId)
        external
        returns (bool cancelled_)
    {
        PAIR.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: 1e27, amountOut: 0, to: address(this) })
        );
        this.repayInSlices(id, 3);
        bytes memory batch = OrderBook.batchOf(address(PAIR), orderId);
        try PAIR.cancelOrder(orderId, 0, true, address(this), batch) returns (uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(PAIR), kept);
            cancelled_ = true;
        } catch { }
    }

    function borrowThenCancel(BorrowParams calldata params, uint256 orderId)
        external
        returns (bool cashCancelled_, LoanId id_)
    {
        bytes memory loanBatch;
        (id_,, loanBatch) = PAIR.borrow(params);
        LoanBook.keep(LoanBook.BOOK, address(PAIR), loanBatch);
        bytes memory batch = OrderBook.batchOf(address(PAIR), orderId);
        try PAIR.cancelOrder(orderId, 0, true, address(this), batch) returns (uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(PAIR), kept);
            cashCancelled_ = true;
        } catch { }
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSurplusAdvanceTest is SurplusAdvanceFixture {
    address internal constant FRESH_LP = address(0x1E1E);

    using FixedPointMathLib for uint256;

    address internal constant ATTACKER = address(0xBAD);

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
    }

    function test_surplusAdvance_outlivesAWriteDownOnALaterLoansInterest_thenASkimAndTheWindDownPayEveryone() public {
        _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        uint256 advance = _advance();
        assertGt(advance, 0, "the fill at the envelope paid no growth past its booking");
        _mintFreshLp(20_000);
        (bool ok, int24 farTick) = _liqTick(sideIs0, 600);
        if (!ok) (ok, farTick) = _liqTick(sideIs0, 300);
        assertTrue(ok, "no liquidation tick far from the spot");
        uint256 loansBefore = debts.length;
        _borrowAt(sideIs0, _borrowRoom(farTick, sideIs0) / 2, farTick);
        assertEq(debts.length, loansBefore + 1, "the later loan did not open");
        _check("after the later loan");
        uint256 liquidated = _crash(false);
        emit log_named_uint("ticks liquidated", liquidated);
        assertGt(liquidated, 0, "the crash liquidated nothing");
        assertGt(_ledger(sideIs0).totalBorrowed, 0, "the later loan did not outlive the write-down");
        _check("after the write-down");
        uint256 kept = _advance();
        emit log_named_uint("surplus advance before the write-down", advance);
        emit log_named_uint("surplus advance the later loan's interest kept", kept);
        assertGt(kept, 0, "no advance outlived the write-down");
        _assertAdvanceInsideTheReceivable("the write-down left the advance past the surviving receivable");
        SkimCensus memory sc = _freshSkimCensus();
        _judgedSkim(sideIs0, type(uint256).max, sc);
        _check("after the skim before the later loan's repay");
        _repayEveryDebt();
        assertEq(_advance(), 0, "the later loan's repay left a surplus advance");
        Tally memory t;
        _exitsAndBurns(sc, t);
        uint256 fresh = lpOf(address(pair)).balanceOf(FRESH_LP);
        vm.prank(FRESH_LP);
        pair.burn(fresh, FRESH_LP);
        _check("after the fresh LP's burn");
        _judgedSkim(sideIs0, type(uint256).max, sc);
        assertEq(lpOf(address(pair)).balanceOf(lp), 0, "the first LP could not burn its last share");
        emit log_named_uint("phantom credit after the wind-down (wei)", _phantom());
        assertLe(_phantom(), PHANTOM_WEI, "the wind-down left a phantom credit past the rounding");
        _logSkimCensus(sc);
    }

    function test_surplusAdvance_fillAtTheEnvelope_advancesTheUnbookedGrowthThatEveryRepayRefills() public {
        int256 freeBefore = _envelope(true);
        int256 xBefore = _X(sideIs0);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        uint256 advance = _advance();
        emit log_named_uint("surplus advance after the fill", advance);
        assertEq(int256(advance), xBefore - _X(sideIs0), "the advance is other than the growth the surplus paid");
        assertGt(advance, 1.9e18, "the fill at the envelope paid no growth past its booking");
        _assertConserved(freeBefore, "the fill moved the surplus by other than its advance");
        _repayEveryDebt();
        _assertReleased(freeBefore);
        _windDownAndAssert();
    }

    function _repaySlice(LoanId id, uint256 parts) internal {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        LoanInfo memory l = _views().getLoan(batch, id);
        MockERC20 t = l.isToken0 ? token0 : token1;
        t.mint(borrower, FUNDS);
        RepayParams memory params;
        params.loanId = id;
        params.amount = uint128(uint256(l.amount) / parts);
        params.deadline = uint40(vm.getBlockTimestamp() + 1);
        vm.startPrank(borrower);
        t.approve(address(pair), type(uint256).max);
        (,, bytes memory kept) = pair.repay(params, batch);
        vm.stopPrank();
        LoanBook.keep(LoanBook.BOOK, address(pair), kept);
    }

    function _assertRepayOrder(int256 front, uint256 advance)
        internal
        view
        returns (int256 frontAfter_, uint256 advanceAfter_)
    {
        frontAfter_ = _views().getFrontedYield(sideIs0);
        advanceAfter_ = _advance();
        if (frontAfter_ > 0) {
            assertEq(advanceAfter_, advance, "a repay refilled the advance before it reimbursed the front");
        }
        if (advanceAfter_ < advance) assertLe(frontAfter_, 0, "the advance was refilled while a front stood");
        assertTrue(_credit(sideIs0) == 0 || advanceAfter_ == 0, "a credit was built while an advance stood");
        assertLe(frontAfter_, front, "a repay raised the front");
    }

    function test_surplusAdvance_aRepayReimbursesTheFrontBeforeTheAdvanceAndTheAdvanceBeforeTheCredit() public {
        _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        int256 front = _views().getFrontedYield(sideIs0);
        uint256 advance = _advance();
        assertGt(front, 0, "the fill booked no front");
        assertGt(advance, 0, "the fill advanced nothing");
        uint256 sliced;
        for (uint256 k; k < 400 && front > 0; ++k) {
            _repaySlice(debts[0], 400);
            ++sliced;
            (front, advance) = _assertRepayOrder(front, advance);
        }
        emit log_named_uint("slices that reimbursed the front", sliced);
        assertGt(sliced, 1, "one slice reimbursed the whole front");
        uint256 refills;
        for (uint256 k; k < 400 && advance > 0; ++k) {
            uint256 before = advance;
            _repaySlice(debts[0], 400);
            (front, advance) = _assertRepayOrder(front, advance);
            if (advance < before) ++refills;
        }
        emit log_named_uint("slices that refilled the advance", refills);
        assertGt(refills, 1, "one slice refilled the whole advance");
        _repayEveryDebt();
        assertEq(_advance(), 0, "every repay left a surplus advance");
    }

    function test_surplusAdvance_token1FillAtTheEnvelope_advancesTheUnbookedGrowthThatEveryRepayRefills() public {
        int256 freeBefore = _envelope(false);
        int256 xBefore = _X(sideIs0);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        uint256 advance = _advance();
        emit log_named_uint("surplus advance after the fill", advance);
        assertEq(int256(advance), xBefore - _X(sideIs0), "the advance is other than the growth the surplus paid");
        assertGt(advance, 0.9e18, "the fill at the envelope paid no growth past its booking");
        _repayEveryDebt();
        _assertReleased(freeBefore);
        _windDownAndAssert();
    }

    function test_surplusAdvance_handCancelsAtTheEnvelope_advanceTheUnbookedGrowthThatEveryRepayRefills() public {
        int256 freeBefore = _envelope(true);
        int256 xBefore = _X(sideIs0);
        _handCancels(false);
        uint256 advance = _advance();
        emit log_named_uint("surplus advance after the hand cancels", advance);
        assertEq(int256(advance), xBefore - _X(sideIs0), "the advance is other than the growth the surplus paid");
        assertGt(advance, 0.8e18, "the hand cancels paid no growth past their booking");
        _repayEveryDebt();
        _assertReleased(freeBefore);
        _windDownAndAssert();
    }

    function test_surplusAdvance_aBookedHandCancel_advancesNothing() public {
        int256 freeBefore = _envelope(true);
        _handCancels(true);
        assertEq(_advance(), 0, "a booked cancel advanced growth out of the surplus");
        _repayEveryDebt();
        _assertReleased(freeBefore);
        _windDownAndAssert();
    }

    function test_surplusAdvance_halfTheRepays_refillOnlyWhatTheyBringAndEveryExitIsPaid() public {
        int256 freeBefore = _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        uint256 advance = _advance();
        _repayPart(REPAY_HALF);
        uint256 left = _advance();
        emit log_named_uint("surplus advance after half the repays", left);
        assertLt(left, advance, "half the repays refilled nothing");
        _assertConserved(freeBefore, "half the repays moved the surplus by other than the refill");
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        _judgedSkim(sideIs0, type(uint256).max, sc);
        _exitsAndBurns(sc, t);
        assertGt(t.burnSteps, 20, "the burns stopped before the wind-down");
        assertLe(_phantom(), PHANTOM_WEI, "the wind-down left a phantom credit past the rounding");
        _logTally(t);
        _logSkimCensus(sc);
    }

    function test_surplusAdvance_aSkimBeforeTheRepays_takesOnlyTheCashAndTheRefillReturnsTheRest() public {
        int256 freeBefore = _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        SkimCensus memory sc = _freshSkimCensus();
        SkimRead memory first = _judgedSkim(sideIs0, type(uint256).max, sc);
        uint256 advance = _advance();
        assertEq(int256(first.skimmed), first.x - int256(first.credit), "the skim took other than X - credit");
        _repayEveryDebt();
        assertEq(_advance(), 0, "every repay left a surplus advance");
        SkimRead memory second = _judgedSkim(sideIs0, type(uint256).max, sc);
        assertApproxEqAbs(second.skimmed, advance, PHANTOM_WEI, "the refill returned other than the advance");
        assertLe(
            int256(first.skimmed + second.skimmed),
            freeBefore + int256(PHANTOM_WEI),
            "the skims took more than the surplus nobody is owed"
        );
        Tally memory t;
        _exitsAndBurns(sc, t);
        assertLe(_phantom(), PHANTOM_WEI, "the wind-down left a phantom credit past the rounding");
        _logSkimCensus(sc);
    }

    function test_surplusAdvance_aWriteDownOfTheInterestItWasPaidAgainst_keepsThePoolWholeAndEveryExitPaid() public {
        _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        uint256 advance = _advance();
        assertGt(advance, 0, "the fill at the envelope paid no growth past its booking");
        uint256 liquidated = _crash(true);
        emit log_named_uint("ticks liquidated", liquidated);
        assertGt(liquidated, 0, "the crash liquidated nothing");
        assertEq(_ledger(sideIs0).totalBorrowed, 0, "the crash left debt standing");
        assertEq(_advance(), 0, "a write-down of the whole book left a surplus advance");
        _check("after the write-down");
        emit log_named_uint("surplus advance before the write-down", advance);
        emit log_named_uint("surplus advance after the write-down", _advance());
        _assertAdvanceInsideTheReceivable("the write-down left the advance past the surviving receivable");
        _restExitsInFull(false);
        assertEq(_advance(), 0, "every repay left a surplus advance");
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        _judgedSkim(sideIs0, type(uint256).max, sc);
        _exitsAndBurns(sc, t);
        emit log_named_uint("phantom credit after the write-down and the wind-down (wei)", _phantom());
        assertLe(_phantom(), PHANTOM_WEI, "the write-down left a phantom credit past the rounding");
        _logSkimCensus(sc);
    }

    function test_surplusAdvance_aWriteDownAfterHandCancels_keepsThePoolWholeAndEveryExitPaid() public {
        _envelope(true);
        _handCancels(false);
        uint256 advance = _advance();
        assertGt(advance, 0, "the hand cancels paid no growth past their booking");
        _repayPart(REPAY_HALF);
        uint256 liquidated = _crash(false);
        emit log_named_uint("ticks liquidated", liquidated);
        _check("after the write-down");
        emit log_named_uint("surplus advance before the write-down", advance);
        emit log_named_uint("surplus advance after the write-down", _advance());
        _assertAdvanceInsideTheReceivable("the write-down left the advance past the surviving receivable");
        _restExitsInFull(false);
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        _judgedSkim(sideIs0, type(uint256).max, sc);
        _exitsAndBurns(sc, t);
        emit log_named_uint("phantom credit after the write-down and the wind-down (wei)", _phantom());
        assertLe(_phantom(), PHANTOM_WEI, "the write-down left a phantom credit past the rounding");
        _logSkimCensus(sc);
    }

    function test_surplusAdvance_everyCurveTokenAndLendBorrowRate_leavesNoPhantomCredit() public {
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        Matrix memory m;
        for (uint256 index; index < 80; ++index) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            _runAdvanceCase(_case(index), _plan(index), sc, t, m);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearCase();
        }
        _logTally(t);
        _logSkimCensus(sc);
        _logMatrix(m);
        assertGe(m.cases, 72, "too few cases built a shared lent tick");
        assertGe(sc.deepestCoverAfter, 0, "a skim left X under the prepaid credit");
    }

    /// forge-config: default.fuzz.runs = 32
    /// forge-config: ci.fuzz.runs = 32
    function testFuzz_surplusAdvance_leavesNoPhantomCredit(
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
        Matrix memory m;
        _runAdvanceCase(c, p, sc, t, m);
        _logMatrix(m);
    }

    function _trickster() internal returns (SurplusAdvanceTrickster trickster_) {
        trickster_ = new SurplusAdvanceTrickster(_views(), token0, token1);
        token0.mint(address(trickster_), FUNDS);
        token1.mint(address(trickster_), FUNDS);
    }

    function _handOver(LoanId id, address to) internal {
        vm.prank(borrower);
        (bytes memory kept, bytes memory moved) = pair.transferLoan(id, to, LoanBook.batchOf(address(pair), id));
        LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        LoanBook.keep(LoanBook.BOOK, address(pair), moved);
    }

    function test_surplusAdvance_exitsAtTheEnvelopeOverAndOver_neverAdvancePastTheReceivable() public {
        int256 freeBefore = _envelope(true);
        uint256 rounds;
        for (uint256 k; k < 6; ++k) {
            (bool ok, uint256 id) = _placeAs(ATTACKER, sharedTick, 20e18, true);
            if (!ok) continue;
            _borrowToCap(sideIs0);
            vm.warp(vm.getBlockTimestamp() + 5 days);
            pair.updateState();
            _cashCancel(ATTACKER, id, 0);
            _check("after the attacker's exit at the envelope");
            _assertAdvanceInsideTheReceivable("an exit at the envelope advanced past the receivable");
            ++rounds;
        }
        assertGt(rounds, 2, "too few rounds reached the envelope");
        _handCancels(false);
        _assertAdvanceInsideTheReceivable("the members' exits advanced past the receivable");
        emit log_named_uint("surplus advance after the attacker's rounds", _advance());
        _repayEveryDebt();
        assertEq(_advance(), 0, "every repay left a surplus advance");
        assertLe(_phantom(), PHANTOM_WEI * (rounds + 2), "the rounds left a phantom credit past their rounding");
        assertLe(_free(), freeBefore + int256(PHANTOM_WEI * (rounds + 2)), "the rounds grew the surplus past rounding");
        _windDownAndAssert();
    }

    function test_surplusAdvance_aRepayInManySlicesInOneTransaction_refillsTheAdvanceOnce() public {
        int256 freeBefore = _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        uint256 advance = _advance();
        assertGt(advance, 0, "the fill at the envelope paid no growth past its booking");
        SurplusAdvanceTrickster trickster = _trickster();
        for (uint256 i; i < debts.length; ++i) {
            _handOver(debts[i], address(trickster));
        }
        uint256 slices;
        for (uint256 i; i < debts.length; ++i) {
            slices += trickster.repayInSlices(debts[i], 7);
            assertLe(_advance(), advance, "a slice raised the advance");
            advance = _advance();
            _assertConserved(freeBefore, "the slices moved the surplus by other than one refill");
            _check("after a loan repaid in slices in one transaction");
        }
        assertEq(_advance(), 0, "every repay left a surplus advance");
        uint256 phantom = _phantom();
        emit log_named_uint("repay slices", slices);
        emit log_named_uint("ownerless surplus over X - credit after the slices (wei)", phantom);
        assertLe(phantom, PHANTOM_WEI + slices, "the slices left more than their rounding over X - credit");
        _windDownAndAssert(PHANTOM_WEI + slices);
    }

    function test_surplusAdvance_aSupplierLendingAroundTheRefill_isPaidOnlyItsOwnInterest() public {
        _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        assertGt(_advance(), 0, "the fill at the envelope paid no growth past its booking");
        uint256 amount = sideIs0 ? 50e18 : 25e18;
        _side().mint(ATTACKER, amount);
        vm.startPrank(ATTACKER);
        _side().approve(address(pair), type(uint256).max);
        pair.lendAssets(sideIs0, uint128(amount), address(0));
        vm.stopPrank();
        (,, uint256 valueBefore) = _views().getSupplyPosition(ATTACKER, sideIs0);
        uint256 indexBefore = _ledger(sideIs0).supplyIndex;
        _repayEveryDebt();
        assertEq(_advance(), 0, "every repay left a surplus advance");
        assertEq(_ledger(sideIs0).supplyIndex, indexBefore, "the refill moved the supply index");
        (, uint128 shares, uint256 valueAfter) = _views().getSupplyPosition(ATTACKER, sideIs0);
        assertEq(valueAfter, valueBefore, "the refill credited the supplier who lent around it");
        uint256 received = _side().balanceOf(ATTACKER);
        vm.prank(ATTACKER);
        pair.unlendShares(sideIs0, shares, address(0));
        assertLe(_side().balanceOf(ATTACKER) - received, valueAfter, "the supplier exited past its position's value");
        _check("after the supplier exits");
        _windDownAndAssert();
    }

    function test_surplusAdvance_aPartialWriteDownThenEveryRepay_leavesNoAdvanceStranded() public {
        int256 freeBefore = _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        uint256 advance = _advance();
        assertGt(advance, 0, "the fill at the envelope paid no growth past its booking");
        uint256 liquidated = _crash(false);
        emit log_named_uint("ticks liquidated", liquidated);
        assertGt(liquidated, 0, "the crash liquidated nothing");
        _check("after the partial write-down");
        _assertAdvanceInsideTheReceivable("the partial write-down left the advance past the surviving receivable");
        assertLe(_advance(), advance, "the write-down raised the advance");
        _repayEveryDebt();
        assertEq(_advance(), 0, "the repays after a write-down stranded a surplus advance");
        assertLe(_free(), freeBefore + int256(PHANTOM_WEI), "the write-down grew the surplus nobody is owed");
        _restExitsInFull(false);
        SkimCensus memory sc = _freshSkimCensus();
        Tally memory t;
        _judgedSkim(sideIs0, type(uint256).max, sc);
        _exitsAndBurns(sc, t);
        assertLe(_phantom(), PHANTOM_WEI, "the write-down left a phantom credit past the rounding");
    }

    function test_surplusAdvance_skimsBetweenEveryRepaySlice_neverTakeWhatIsOwed() public {
        int256 freeBefore = _envelope(true);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        _side().mint(address(pair), 2e18 + 11);
        SkimCensus memory sc = _freshSkimCensus();
        uint256 taken = _judgedSkim(sideIs0, type(uint256).max, sc).skimmed;
        SurplusAdvanceTrickster trickster = _trickster();
        for (uint256 i; i < debts.length; ++i) {
            _handOver(debts[i], address(trickster));
            trickster.repayInSlices(debts[i], 3);
            SkimRead memory r = _judgedSkim(sideIs0, type(uint256).max, sc);
            assertTrue(r.ran, "an advance standing blocked the skim");
            taken += r.skimmed;
        }
        assertEq(_advance(), 0, "every repay left a surplus advance");
        assertLe(int256(taken), freeBefore + 2e18 + 11 + int256(PHANTOM_WEI), "the skims took past the surplus");
        Tally memory t;
        _exitsAndBurns(sc, t);
        assertGt(t.burnSteps, 20, "the burns stopped before the wind-down");
        assertLe(_phantom(), PHANTOM_WEI, "the wind-down left a phantom credit past the rounding");
        _logSkimCensus(sc);
    }

    function test_surplusAdvance_aFillARepayAndACancelInOneTransaction_keepTheAdvanceInsideItsRoom() public {
        int256 freeBefore = _envelope(true);
        SurplusAdvanceTrickster trickster = _trickster();
        uint256 orderId = trickster.place(sideIs0, sharedTick, uint128(20e18));
        _borrowToCap(sideIs0);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        pair.updateState();
        LoanId id = debts[0];
        _handOver(id, address(trickster));
        vm.recordLogs();
        trickster.fillThenRepayThenCancel(sideIs0, sharedTick, id, orderId);
        _check("after the fill, the repay and the cancel in one transaction");
        _assertAdvanceInsideTheReceivable("the transaction left the advance past the receivable");
        _repayEveryDebt();
        assertEq(_advance(), 0, "every repay left a surplus advance");
        assertLe(_free(), freeBefore + int256(PHANTOM_WEI * 4), "the transaction grew the surplus past rounding");
        _windDownAndAssert();
    }

    function test_surplusAdvance_aLentExitAfterADebtInTheSameTransaction_isNotPaidInCash() public {
        _envelope(true);
        _repayWhole(debts[0]);
        SurplusAdvanceTrickster trickster = _trickster();
        uint256 orderId = trickster.place(sideIs0, sharedTick, uint128(20e18));
        vm.warp(vm.getBlockTimestamp() + 3 days);
        pair.updateState();
        (bool ok, int24 liqTick) = _liqTick(sideIs0, 60);
        assertTrue(ok, "no liquidation tick to borrow at");
        BorrowParams memory params;
        params.isToken0 = sideIs0;
        params.loanParams =
            LoanParams({ amountOut: uint128(1e18), liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        params.owner = address(trickster);
        params.to = address(trickster);
        uint256 advance = _advance();
        uint256 cashBefore = _side().balanceOf(address(trickster));
        (bool cashCancelled,) = trickster.borrowThenCancel(params, orderId);
        assertFalse(cashCancelled, "a lent exit after a debt in the same transaction paid cash");
        assertEq(_side().balanceOf(address(trickster)) - cashBefore, 1e18, "the transaction paid past the loan");
        assertEq(_advance(), advance, "a refused lent exit moved the surplus advance");
        _check("after the fenced exit");
    }

    function test_surplusAdvance_lentPastTheBudgetAtTheFullRate_advancesTheUnbookedGrowthThatEveryRepayRefills()
        public
    {
        Case memory c = _case(2);
        c.pastBudget = true;
        c.lendBorrowBps = 10_000;
        c.members = 4;
        _build(c);
        _fundTo(c.fundingBps);
        int256 freeBefore = _free();
        int256 xBefore = _X(sideIs0);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        assertEq(int256(_advance()), xBefore - _X(sideIs0), "the advance is other than the growth the surplus paid");
        _repayEveryDebt();
        _assertReleased(freeBefore);
        _windDownAndAssert();
    }

    function test_surplusAdvance_aDonationBeforeTheExit_isNotAdvancedPastTheReceivable() public {
        int256 freeBefore = _envelope(true);
        _side().mint(address(pair), 40e18);
        assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill at the envelope did not land");
        _assertAdvanceInsideTheReceivable("a donation let the exit advance past the receivable");
        _repayEveryDebt();
        assertEq(_advance(), 0, "every repay left a surplus advance");
        assertLe(_free(), freeBefore + 40e18 + int256(PHANTOM_WEI), "the donation grew the surplus past itself");
        assertLe(_phantom(), PHANTOM_WEI, "the donation left a phantom credit past the rounding");
        _windDownAndAssert();
    }
}

