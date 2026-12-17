// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { SkimNobodyIsOwedFixture } from "./UniPoolPairSkimTakesOnlyWhatNobodyIsOwed.t.sol";

abstract contract SurplusAdvanceDoorsFixture is SkimNobodyIsOwedFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant DOOR_CANCEL = 0;
    uint256 internal constant DOOR_FILL = 1;
    uint256 internal constant DOOR_UNLEND = 2;
    uint256 internal constant DOOR_UNLEND_COLLATERAL = 3;
    uint256 internal constant DOOR_COLLATERAL_REPAY = 4;
    uint256 internal constant DOOR_BURN = 5;
    uint256 internal constant DOORS = 6;
    uint256 internal constant PHANTOM_WEI = 32;

    address internal constant LENDER = address(0xF4ED);

    LoanId internal carolLoan;

    struct SideRead {
        int256 x;
        uint256 advance;
        int256 front;
        uint256 credit;
    }

    struct DoorTally {
        uint256 ran;
        uint256 advanced;
        uint256 largestAdvance;
        uint256 largestPhantomAfterRepays;
        uint256 largestPhantomAfterWindDown;
        uint256 restExits;
    }

    function _readSide(bool isT0) internal view returns (SideRead memory s_) {
        s_.x = _X(isT0);
        s_.advance = _views().getSurplusAdvance(isT0);
        s_.front = _views().getFrontedYield(isT0);
        s_.credit = _credit(isT0);
    }

    function _lendAs(address who, uint256 amount) internal {
        _side().mint(who, amount);
        vm.startPrank(who);
        _side().approve(address(pair), type(uint256).max);
        pair.lendAssets(sideIs0, uint128(amount), address(0));
        vm.stopPrank();
    }

    function _carolLends(uint256 amount) internal {
        (bool ok, int24 liqTick) = _liqTick(!sideIs0, 40);
        if (!ok) return;
        uint256 n = debts.length;
        _borrowAt(!sideIs0, amount, liqTick);
        if (debts.length == n) return;
        carolLoan = debts[n];
        vm.startPrank(borrower);
        try pair.lendCollateral(carolLoan, LoanBook.batchOf(address(pair), carolLoan)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch {
            carolLoan = LoanId.wrap(0);
        }
        vm.stopPrank();
    }

    function _buildDoors(uint256 curve, uint16 rate, bool isToken0) internal returns (bool ok_) {
        _open(curve, rate);
        sideIs0 = isToken0;
        int24 spot = _spotTick();
        sharedTick = sideIs0 ? spot - 2 : spot + 2;
        uint256 scale = sideIs0 ? 1 : 2;
        _lendAs(LENDER, 120e18 / scale);
        _join(address(0x5E10), 150e18 / scale);
        _join(address(0x5E11), 90e18 / scale);
        _carolLends(10e18 * scale);
        _borrowToCap(sideIs0);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        pair.stabilize();
        _check("the doors, built");
        ok_ = memberIds.length == 2 && LoanId.unwrap(carolLoan) != 0;
    }

    function _theLenderValue() internal view returns (uint256 value_) {
        (,, value_) = _views().getSupplyPosition(LENDER, sideIs0);
    }

    function _unlendAll() internal returns (bool ok_) {
        (, uint128 shares,) = _views().getSupplyPosition(LENDER, sideIs0);
        if (shares == 0) return false;
        vm.prank(LENDER);
        try pair.unlendShares(sideIs0, shares, address(0)) {
            ok_ = true;
        } catch { }
    }

    function _unlendCollateral() internal returns (bool ok_) {
        vm.prank(borrower);
        try pair.unlendCollateral(carolLoan, LoanBook.batchOf(address(pair), carolLoan)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
    }

    function _collateralRepay() internal returns (bool ok_) {
        LoanInfo memory l = _views().getLoan(LoanBook.batchOf(address(pair), carolLoan), carolLoan);
        MockERC20 debtToken = l.isToken0 ? token0 : token1;
        debtToken.mint(borrower, FUNDS);
        RepayParams memory params;
        params.loanId = carolLoan;
        params.amount = l.amount;
        params.deadline = uint40(vm.getBlockTimestamp() + 1);
        params.requireCash = true;
        vm.startPrank(borrower);
        debtToken.approve(address(pair), type(uint256).max);
        try pair.repay(params, LoanBook.batchOf(address(pair), carolLoan)) returns (bool, uint256, bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _tryBurn(uint256 amount) internal returns (bool ok_) {
        vm.prank(lp);
        try pair.burn(amount, lp) {
            ok_ = true;
        } catch { }
    }

    function _burnSome() internal returns (bool ok_) {
        uint256 hi = lpOf(address(pair)).balanceOf(lp) / 10;
        uint256 lo;
        while (hi - lo > hi / 1e6 + 1) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _tryBurn(mid);
            vm.revertToStateAndDelete(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        if (lo != 0) ok_ = _tryBurn(lo);
    }

    function _door(uint256 door) internal returns (bool ok_) {
        if (door == DOOR_CANCEL) {
            (ok_,) = _tryCancel(0, 0);
        } else if (door == DOOR_FILL) {
            ok_ = _act(WHOLE_OFFER, FILL_ALL);
        } else if (door == DOOR_UNLEND) {
            ok_ = _unlendAll();
        } else if (door == DOOR_UNLEND_COLLATERAL) {
            ok_ = _unlendCollateral();
        } else if (door == DOOR_COLLATERAL_REPAY) {
            ok_ = _collateralRepay();
        } else {
            ok_ = _burnSome();
        }
    }

    function _assertDoorAdvancesWhatTheSurplusPaid(uint256 door, DoorTally memory t) internal returns (bool advanced_) {
        SideRead memory before = _readSide(sideIs0);
        if (!_door(door)) {
            emit log_string("  the door refused");
            return false;
        }
        ++t.ran;
        _check("after the door at the envelope");
        SideRead memory afterDoor = _readSide(sideIs0);
        assertEq(
            afterDoor.x + int256(afterDoor.advance),
            before.x + int256(before.advance),
            "the door moved the surplus by other than the advance it booked"
        );
        assertGe(afterDoor.front, before.front, "an exit lowered the front");
        emit log_named_uint("  surplus advance the door left", afterDoor.advance - before.advance);
        emit log_named_int("  front the door booked", afterDoor.front - before.front);
        advanced_ = afterDoor.advance > before.advance;
        if (advanced_) {
            ++t.advanced;
            if (afterDoor.advance > t.largestAdvance) t.largestAdvance = afterDoor.advance;
        }
    }

    function _windDown(DoorTally memory t, SkimCensus memory sc) internal {
        _repayEveryDebt();
        assertEq(_views().getSurplusAdvance(sideIs0), 0, "every repay left a surplus advance");
        uint256 phantom = _phantom();
        if (phantom > t.largestPhantomAfterRepays) t.largestPhantomAfterRepays = phantom;
        assertLe(phantom, PHANTOM_WEI, "every repay left a phantom credit past the rounding");
        _judgedSkim(sideIs0, type(uint256).max, sc);
        uint256 owed = _theLenderValue();
        uint256 received = _side().balanceOf(LENDER);
        if (owed != 0) {
            assertTrue(_unlendAll(), "the supplier could not exit past the skim");
            assertApproxEqAbs(_side().balanceOf(LENDER) - received, owed, 2, "the supplier exited short");
            _check("after the supplier exits past the skim");
        }
        Tally memory tally;
        _exitsAndBurns(sc, tally);
        t.restExits += tally.restExits;
        uint256 left = _phantom();
        if (left > t.largestPhantomAfterWindDown) t.largestPhantomAfterWindDown = left;
        assertLe(left, PHANTOM_WEI, "the wind-down left a phantom credit past the rounding");
    }

    function _runDoor(uint256 curve, uint16 rate, bool isToken0, uint256 door, DoorTally memory t) internal {
        if (!_buildDoors(curve, rate, isToken0)) return;
        Members memory m = _members();
        _fundTo(10_000);
        uint256 growth = m.growth + _theLenderValue();
        if (growth != 0) _side().mint(address(pair), growth / 2);
        _check("after the doors' funding");
        _assertDoorAdvancesWhatTheSurplusPaid(door, t);
        SkimCensus memory sc = _freshSkimCensus();
        _windDown(t, sc);
    }

    function _logDoorTally(DoorTally memory t) internal {
        emit log_named_uint("doors that ran", t.ran);
        emit log_named_uint("  that paid growth past the booking", t.advanced);
        emit log_named_uint("  largest surplus advance", t.largestAdvance);
        emit log_named_uint("  largest phantom after every repay (wei)", t.largestPhantomAfterRepays);
        emit log_named_uint("  largest phantom after the wind-down (wei)", t.largestPhantomAfterWindDown);
        emit log_named_uint("  rests that exited past a skim", t.restExits);
    }

    function _clearDoors() internal {
        delete memberIds;
        delete memberOwners;
        delete debts;
        nonLentId = 0;
        carolLoan = LoanId.wrap(0);
    }

    function _everyDoorOn(uint256 curve, uint16 rate, bool isToken0) internal returns (DoorTally memory t_) {
        for (uint256 door; door < DOORS; ++door) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            emit log_named_uint("door", door);
            _runDoor(curve, rate, isToken0, door, t_);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearDoors();
        }
        _logDoorTally(t_);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSurplusAdvanceDoorsTest is SurplusAdvanceDoorsFixture {
    function test_surplusAdvance_everyLentDoorAtTheEnvelopeToken0_advancesWhatTheSurplusPaid() public {
        DoorTally memory t = _everyDoorOn(4, 100, true);
        assertGe(t.advanced, 4, "too few doors paid growth past the booking");
    }

    function test_surplusAdvance_everyLentDoorAtTheEnvelopeToken1_advancesWhatTheSurplusPaid() public {
        DoorTally memory t = _everyDoorOn(4, 100, false);
        assertGe(t.advanced, 4, "too few doors paid growth past the booking");
    }

    function test_surplusAdvance_everyLentDoorAtTheEnvelopeAtAZeroLendBorrowRate_advancesWhatTheSurplusPaid() public {
        DoorTally memory t = _everyDoorOn(0, 0, true);
        assertGe(t.advanced, 3, "too few doors paid growth past the booking");
    }

    function test_surplusAdvance_everyLentDoorAtTheEnvelopeAtTheFullLendBorrowRate_advancesWhatTheSurplusPaid() public {
        _everyDoorOn(7, 10_000, false);
    }

    function _loneMemberExit(bool isToken0, uint256 curve, bool fill)
        internal
        returns (uint256 advance_, int256 free_)
    {
        Case memory c = _case(2);
        c.curve = curve;
        c.isToken0 = isToken0;
        c.members = 1;
        c.withNonLent = false;
        _build(c);
        _fundTo(5000);
        SideRead memory before = _readSide(sideIs0);
        if (fill) assertTrue(_act(WHOLE_OFFER, FILL_ALL), "the fill of the lone member did not land");
        else _handTake(0, _handMax(0));
        SideRead memory afterExit = _readSide(sideIs0);
        free_ = afterExit.x + int256(afterExit.advance) - before.x - int256(before.advance);
        advance_ = afterExit.advance - before.advance;
        _check("after the lone member's exit");
    }

    function test_surplusAdvance_aLoneMembersFillAndItsHandCancel_advanceWhatTheSurplusPaidAlike() public {
        uint256[3] memory curves = [uint256(0), 4, 7];
        uint256 advanced;
        for (uint256 k; k < 6; ++k) {
            bool isToken0 = k % 2 == 0;
            uint256 root = vm.snapshotState();
            (uint256 byHand, int256 freeByHand) = _loneMemberExit(isToken0, curves[k / 2], false);
            vm.revertToState(root);
            _clearDoors();
            (uint256 byFill, int256 freeByFill) = _loneMemberExit(isToken0, curves[k / 2], true);
            vm.revertToStateAndDelete(root);
            _clearDoors();
            emit log_named_uint("advance by the hand cancel", byHand);
            emit log_named_uint("advance by the fill", byFill);
            assertEq(freeByHand, 0, "the hand cancel moved the surplus by other than its advance");
            assertEq(freeByFill, 0, "the fill moved the surplus by other than its advance");
            assertApproxEqAbs(byFill, byHand, 4 * SLICE + DUST, "the fill and the hand cancel advanced apart");
            if (byHand != 0) ++advanced;
        }
        assertGe(advanced, 4, "too few lone members paid growth past their booking");
    }

    function test_surplusAdvance_everyLentDoorOnEveryCurveTokenAndRate_advancesWhatTheSurplusPaid() public {
        DoorTally memory total;
        uint16[4] memory rates = [uint16(0), 1, 100, 10_000];
        for (uint256 index; index < 40; ++index) {
            uint256 freePointer = FrameMemory.mark();
            DoorTally memory t = _everyDoorOn(index % 10, rates[index % 4], index % 3 != 1);
            FrameMemory.release(freePointer);
            total.ran += t.ran;
            total.advanced += t.advanced;
            total.restExits += t.restExits;
            if (t.largestAdvance > total.largestAdvance) total.largestAdvance = t.largestAdvance;
            if (t.largestPhantomAfterRepays > total.largestPhantomAfterRepays) {
                total.largestPhantomAfterRepays = t.largestPhantomAfterRepays;
            }
            if (t.largestPhantomAfterWindDown > total.largestPhantomAfterWindDown) {
                total.largestPhantomAfterWindDown = t.largestPhantomAfterWindDown;
            }
        }
        emit log_string("every curve, token and rate");
        _logDoorTally(total);
        assertGt(total.advanced, 60, "too few doors paid growth past the booking");
    }
}

