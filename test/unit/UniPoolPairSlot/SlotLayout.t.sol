// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { stdError } from "forge-std/StdError.sol";
import { Test } from "forge-std/Test.sol";

import {
    ExecBucket,
    ExecBucketData,
    ExecBucketRescaledData,
    OrderPlacedData,
    TokenStorage
} from "../../../src/UniPoolTypes.sol";
import { UniPoolPairExecMath as ExecMath } from "../../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "../../../src/libraries/UniPoolPairExecVersions.sol";
import { UniPoolPairSlot as Slot } from "../../../src/libraries/UniPoolPairSlot.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";

contract UniPoolPairSlotLayoutTest is Test {
    uint256 internal constant GOLD_DEAD_POT = 285_714_285_714_285_715_571_428_653_061_229;
    uint256 internal constant GOLD_DEAD_PLAIN = 25_064_516_129_032_258_064_929_824_141_519_250_780;
    uint256 internal constant GOLD_DEAD_POT_ONLY = 41;
    uint256 internal constant GOLD_DEAD_DUST = 1_571_428_571_428_571_428_571_428_571_428_571_428_574;

    struct Case {
        bool isLent;
        uint64 count;
        uint256 norm;
        uint256 potNorm;
        uint256 custody;
        uint256 pot;
        uint256 acc;
        uint256 kept;
        uint256 custodyDebit;
        uint256 orderBalance;
        uint256 claims;
    }

    ExecBucket internal parked;
    ExecBucket internal booked;
    TokenStorage internal parkedInput;
    TokenStorage internal parkedOutput;
    TokenStorage internal bookedInput;
    TokenStorage internal bookedOutput;

    function _case(uint256 seed, uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (Case memory k_) {
        k_.isLent = seed & 1 == 1;
        k_.count = uint64(k_.isLent ? 1 + (seed >> 1) % 7 : (seed >> 1) % 7);
        k_.norm = bound(a, 1e15, type(uint160).max);
        uint256 plainNorm = k_.isLent ? k_.norm : bound(b, 0, k_.norm);
        if (plainNorm < 1e15) plainNorm = 0;
        k_.potNorm = k_.norm - plainNorm;
        k_.custody = bound(c, 0, type(uint120).max);
        k_.pot = bound(uint256(keccak256(abi.encode(seed, "pot"))), 0, type(uint160).max);
        k_.acc = bound(uint256(keccak256(abi.encode(seed, "acc"))), 0, type(uint200).max);
        k_.kept = bound(d, 0, type(uint128).max);
        uint256 debit = uint256(keccak256(abi.encode(seed, "debit")));
        k_.custodyDebit = k_.isLent ? k_.custody + debit % 1e24 : bound(debit, 0, k_.custody);
        k_.orderBalance = k_.custody + k_.custodyDebit + bound(uint256(keccak256(abi.encode(seed, "ob"))), 0, 1e30);
        k_.claims = k_.pot + k_.kept + bound(uint256(keccak256(abi.encode(seed, "claims"))), 0, 1e30);
    }

    function _seed(ExecBucket storage bucket, TokenStorage storage input, TokenStorage storage output, Case memory k)
        internal
    {
        bucket.count = k.count;
        bucket.remainingFactor = 1e18 + 7;
        bucket.outputOwed = k.pot;
        bucket.yieldFillAcc = k.acc;
        bucket.filledYieldValue = k.custody;
        bucket.potNorm = k.potNorm;
        if (k.isLent) bucket.orderNormShares = k.norm;
        else bucket.orderFixedNorm = k.norm - k.potNorm;
        input.orderBalance = uint128(k.orderBalance);
        input.lentOrderTotal = uint128(k.isLent ? k.orderBalance : 0);
        output.fillClaimsOwed = k.claims;
    }

    function _closeBothWays(Case memory k) internal {
        _seed(parked, parkedInput, parkedOutput, k);
        _seed(booked, bookedInput, bookedOutput, k);
        Slot._close(parkedInput, parkedOutput, parked, k.kept, k.custodyDebit, k.isLent);
        Slot._bookFill(booked, k.kept, k.custodyDebit, k.isLent);
        if (!k.isLent) Slot._releaseResidue(bookedInput, bookedOutput, booked, false);
    }

    function _assertSameSlot(bool isLent, string memory where) internal view {
        (uint256 potA, uint256 custodyA, uint256 accA) = Slot._words(parked, isLent);
        (uint256 potB, uint256 custodyB, uint256 accB) = Slot._words(booked, isLent);
        assertEq(potA, potB, string.concat("pot @", where));
        assertEq(accA, accB, string.concat("accumulator @", where));
        assertEq(custodyA, custodyB, string.concat("custody @", where));
        assertEq(Slot._pot(parked), potB, string.concat("_pot @", where));
        assertEq(Slot._acc(parked, isLent), accB, string.concat("_acc @", where));
        assertEq(Slot._custody(parked), custodyB, string.concat("_custody @", where));
        ExecBucket memory a = Slot._viewForTest(parked, isLent);
        ExecBucket memory b = Slot._viewForTest(booked, isLent);
        assertEq(a.outputOwed, b.outputOwed, string.concat("view pot @", where));
        assertEq(a.yieldFillAcc, b.yieldFillAcc, string.concat("view accumulator @", where));
        assertEq(a.filledYieldValue, b.filledYieldValue, string.concat("view custody @", where));
        assertEq(parkedInput.orderBalance, bookedInput.orderBalance, string.concat("orderBalance @", where));
        assertEq(parkedInput.lentOrderTotal, bookedInput.lentOrderTotal, string.concat("lentOrderTotal @", where));
        assertEq(parkedOutput.fillClaimsOwed, bookedOutput.fillClaimsOwed, string.concat("fillClaimsOwed @", where));
    }

    function testFuzz_close_parksWhatTheInPlaceCloseLeaves(
        uint256 seed,
        uint256 norm,
        uint256 potNorm,
        uint256 custody,
        uint256 kept,
        uint256 draw
    ) public {
        Case memory k = _case(seed, norm, potNorm, custody, kept);
        _closeBothWays(k);
        assertEq(booked.filledYieldValue & Slot.PARKED, 0, "the in-place close carries no tag");
        if (k.isLent || k.count != 0) {
            assertEq(parked.filledYieldValue & Slot.PARKED, Slot.PARKED, "the close tags the slot");
            assertEq(parked.outputOwed, 0, "the parked slot clears its live pot");
            assertEq(parked.yieldFillAcc, 0, "the parked slot clears its live accumulator");
        } else {
            assertEq(parked.filledYieldValue, 0, "a memberless close parks nothing");
        }
        _assertSameSlot(k.isLent, "close");
        uint256 amount = bound(draw, 0, Slot._pot(booked));
        Slot._drawPot(parked, amount);
        Slot._drawPot(booked, amount);
        _assertSameSlot(k.isLent, "draw");
        parked.count = 0;
        booked.count = 0;
        Slot._releaseResidue(parkedInput, parkedOutput, parked, k.isLent);
        Slot._releaseResidue(bookedInput, bookedOutput, booked, k.isLent);
        assertEq(parked.filledYieldValue, 0, "the last claimant releases the tagged word");
        assertEq(Slot._pot(parked), Slot._pot(booked), "the last claimant releases the pot");
        assertEq(Slot._custody(parked), Slot._custody(booked), "and leaves no custody");
        assertEq(parkedInput.orderBalance, bookedInput.orderBalance, "orderBalance @last claimant");
        assertEq(parkedInput.lentOrderTotal, bookedInput.lentOrderTotal, "lentOrderTotal @last claimant");
        assertEq(parkedOutput.fillClaimsOwed, bookedOutput.fillClaimsOwed, "fillClaimsOwed @last claimant");
    }

    function testFuzz_slot_readsAClosedSlotMainLeftAsMainReadsIt(
        uint256 seed,
        uint256 norm,
        uint256 potNorm,
        uint256 custody,
        uint256 kept,
        uint256 draw
    ) public {
        Case memory k = _case(seed, norm, potNorm, custody, kept);
        _seed(booked, bookedInput, bookedOutput, k);
        Slot._bookFill(booked, k.kept, k.custodyDebit, k.isLent);
        if (!k.isLent) Slot._releaseResidue(bookedInput, bookedOutput, booked, false);
        assertEq(Slot._pot(booked), booked.outputOwed, "an untagged closed slot's pot is its live word");
        assertEq(Slot._acc(booked, k.isLent), booked.yieldFillAcc, "an untagged closed slot's acc is its live word");
        assertEq(Slot._custody(booked), booked.filledYieldValue, "an untagged slot's custody is its mirror");
        uint256 amount = bound(draw, 0, booked.outputOwed);
        uint256 potBefore = booked.outputOwed;
        Slot._drawPot(booked, amount);
        assertEq(booked.outputOwed, potBefore - amount, "an untagged draw debits the live pot");
        booked.count = 0;
        uint256 claims = bookedOutput.fillClaimsOwed;
        Slot._releaseResidue(bookedInput, bookedOutput, booked, k.isLent);
        assertEq(booked.outputOwed, 0, "the last claimant of an untagged slot releases its live pot");
        assertEq(bookedOutput.fillClaimsOwed, claims - (potBefore - amount), "and its reservation");
    }

    function test_close_keepsAPotAboveTheTagInTheLiveWord() public {
        Case memory k;
        k.isLent = true;
        k.count = 2;
        k.norm = 3e27 + 11;
        k.custody = 5e18 + 3;
        k.custodyDebit = k.custody;
        k.pot = Slot.PARKED + 9;
        k.acc = 41;
        k.kept = 7e18 + 5;
        k.orderBalance = 1e30;
        k.claims = type(uint256).max - 1;
        _closeBothWays(k);
        assertEq(parked.filledYieldValue, 0, "a pot at the tag is not parked");
        assertEq(parked.outputOwed, k.pot + k.kept, "it stays in the live word");
        _assertSameSlot(true, "oversized pot");
    }

    function test_close_parksAMemberlessPotOnlySlotAtZero() public {
        Case memory k;
        k.count = 0;
        k.norm = 9e24 + 1;
        k.potNorm = k.norm;
        k.custody = 4e18 + 1;
        k.custodyDebit = 4e18;
        k.pot = 3e18 + 7;
        k.acc = 1e30 + 3;
        k.kept = 2e18 + 9;
        k.orderBalance = 1e21;
        k.claims = 1e22;
        _closeBothWays(k);
        assertEq(parked.filledYieldValue, 0, "the memberless close releases its pot and parks nothing");
        _assertSameSlot(false, "memberless");
    }

    function _parkCurrentSlot() internal {
        Case memory k;
        k.count = 2;
        k.norm = 9e24 + 1;
        k.custody = 4e18 + 1;
        k.custodyDebit = 4e18;
        k.pot = 3e18 + 7;
        k.acc = 1e30 + 3;
        k.kept = 2e18 + 9;
        k.orderBalance = 1e21 + 1;
        k.claims = 1e22 + 1;
        _seed(parked, parkedInput, parkedOutput, k);
        Slot._close(parkedInput, parkedOutput, parked, k.kept, k.custodyDebit, false);
        assertEq(parked.filledYieldValue & Slot.PARKED, Slot.PARKED, "the slot is parked");
        ExecBucket storage current = parkedInput.execTickDead[Ticks._calcTickId(0, 0)];
        current.filledYieldValue = parked.filledYieldValue;
        current.orderFixedNorm = parked.orderFixedNorm;
    }

    function bookFillOnParked() external {
        Slot._bookFill(parked, 1, 0, false);
    }

    function closeOnParked() external {
        Slot._close(parkedInput, parkedOutput, parked, 1, 0, false);
    }

    function joinOnParked() external {
        Slot._join(parked, false, false, 1, 1);
    }

    function drainOnParked(bool fresh) external {
        Slot._drain(parkedInput, parkedOutput, parked, 1, 0, fresh);
    }

    function writeFreshCustodyOnParked() external {
        Slot._writeFreshCustody(parked, 0);
    }

    function assertLiveSlotOnParked() external view {
        Slot._assertLiveSlot(parked);
    }

    function leaveOnParked() external {
        Slot._leave(parked, false, 1, 1);
    }

    function clearNormOnParked() external {
        Slot._clearNorm(parked, false);
    }

    function rescaleNormsOnParked() external {
        ExecBucketRescaledData memory d;
        Slot._rescaleNorms(parked, false, d);
    }

    function bucketDataOnParked() external view {
        ExecBucketData memory d;
        Slot._bucketData(parked, false, d);
    }

    function placedDataOnParked() external view {
        OrderPlacedData memory d;
        Slot._placedData(parked, false, false, d);
    }

    function currentViewOnParked() external view {
        Slot._currentView(parkedInput, 0, false);
    }

    function test_bookFill_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.bookFillOnParked();
    }

    function test_close_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.closeOnParked();
    }

    function test_join_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.joinOnParked();
    }

    function test_drain_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.drainOnParked(false);
    }

    function test_drain_revertsOnAParkedFreshSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.drainOnParked(true);
    }

    function test_writeFreshCustody_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.writeFreshCustodyOnParked();
    }

    function test_assertLiveSlot_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.assertLiveSlotOnParked();
    }

    function test_currentView_revertsOnAParkedFreshSlot() public {
        _parkCurrentSlot();
        ExecVersions._setTag(parkedInput, 0, false, ExecMath.SLOT_OPEN | ExecMath.SLOT_POT | ExecMath.SLOT_FRESH);
        vm.expectRevert(stdError.assertionError);
        this.currentViewOnParked();
    }

    function test_leave_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.leaveOnParked();
    }

    function test_clearNorm_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.clearNormOnParked();
    }

    function test_rescaleNorms_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.rescaleNormsOnParked();
    }

    function test_bucketData_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.bucketDataOnParked();
    }

    function test_placedData_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.placedDataOnParked();
    }

    function test_currentView_revertsOnAParkedSlot() public {
        _parkCurrentSlot();
        vm.expectRevert(stdError.assertionError);
        this.currentViewOnParked();
    }

    function _drainBothWays(Case memory k, uint256 stale, bool fresh) internal {
        k.count = 0;
        k.isLent = false;
        k.custodyDebit = bound(k.custodyDebit, 0, k.custody);
        _seed(parked, parkedInput, parkedOutput, k);
        _seed(booked, bookedInput, bookedOutput, k);
        if (fresh) parked.filledYieldValue = stale;
        Slot._drain(parkedInput, parkedOutput, parked, k.kept, k.custodyDebit, fresh);
        Slot._bookFill(booked, k.kept, k.custodyDebit, false);
        Slot._releaseResidue(bookedInput, bookedOutput, booked, false);
    }

    function _assertSameDrain(uint256 custodyWord, string memory where) internal view {
        assertEq(parked.filledYieldValue, custodyWord, string.concat("the drain leaves the custody word @", where));
        assertEq(booked.filledYieldValue, 0, string.concat("the release zeroes the custody word @", where));
        assertEq(parked.outputOwed, booked.outputOwed, string.concat("pot @", where));
        assertEq(parked.yieldFillAcc, booked.yieldFillAcc, string.concat("accumulator @", where));
        assertEq(parked.orderFixedNorm, booked.orderFixedNorm, string.concat("plain norm @", where));
        assertEq(parked.potNorm, booked.potNorm, string.concat("pot norm @", where));
        assertEq(parkedInput.orderBalance, bookedInput.orderBalance, string.concat("orderBalance @", where));
        assertEq(parkedOutput.fillClaimsOwed, bookedOutput.fillClaimsOwed, string.concat("fillClaimsOwed @", where));
    }

    function testFuzz_drain_releasesWhatBookFillThenReleaseResidueRelease(
        uint256 seed,
        uint256 norm,
        uint256 potNorm,
        uint256 custody,
        uint256 kept
    ) public {
        Case memory k = _case(seed, norm, potNorm, custody, kept);
        _drainBothWays(k, 0, false);
        _assertSameDrain(k.custody, "drain");
    }

    function testFuzz_drain_ofAFreshSlotReleasesWhatItsPotNormStandsFor(
        uint256 seed,
        uint256 norm,
        uint256 stale,
        uint256 debit
    ) public {
        Case memory k = _case(seed, norm, 0, 0, 0);
        k.potNorm = k.norm;
        k.custody = k.norm;
        (k.pot, k.acc, k.kept) = (0, 0, 0);
        k.custodyDebit = debit;
        stale = bound(stale, 0, type(uint128).max);
        _drainBothWays(k, stale, true);
        _assertSameDrain(stale, "FRESH drain");
    }

    function testFuzz_writeFreshCustody_writesWhatBookFillWritesOnItsPotNorm(
        uint256 potNorm,
        uint256 stale,
        uint256 debit
    ) public {
        potNorm = bound(potNorm, 0, type(uint160).max);
        debit = bound(debit, 0, potNorm);
        parked.filledYieldValue = bound(stale, 0, type(uint128).max);
        parked.potNorm = potNorm;
        booked.filledYieldValue = potNorm;
        booked.potNorm = potNorm;
        Slot._writeFreshCustody(parked, debit);
        Slot._bookFill(booked, 0, debit, false);
        assertEq(parked.filledYieldValue, booked.filledYieldValue, "the FRESH fill's custody");
        assertEq(parked.outputOwed, booked.outputOwed, "the FRESH fill keeps no pot");
        assertEq(parked.yieldFillAcc, booked.yieldFillAcc, "the FRESH fill advances no accumulator");
    }

    function testFuzz_close_ofAFreshSlotClosesAsItsPotNormStandsFor(
        uint256 seed,
        uint256 norm,
        uint256 stale,
        uint256 debit
    ) public {
        Case memory k = _case(seed, norm, 0, 0, 0);
        (k.isLent, k.count, k.potNorm, k.custody) = (false, 0, k.norm, k.norm);
        (k.pot, k.acc, k.kept) = (0, 0, 0);
        k.custodyDebit = bound(debit, 0, k.custody);
        _seed(parked, parkedInput, parkedOutput, k);
        _seed(booked, bookedInput, bookedOutput, k);
        parked.filledYieldValue = bound(stale, 0, type(uint128).max);
        Slot._writeFreshCustody(parked, 0);
        Slot._close(parkedInput, parkedOutput, parked, 0, k.custodyDebit, false);
        Slot._close(bookedInput, bookedOutput, booked, 0, k.custodyDebit, false);
        _assertSameSlot(false, "FRESH close");
        assertEq(parked.filledYieldValue, booked.filledYieldValue, "the FRESH close leaves the custody word");
    }

    function testFuzz_join_replacesADrainedSlotsStaleCustodyAndAddsToAFreshOnesPotNorm(
        uint256 stale,
        uint256 potNorm,
        uint256 custody,
        uint256 norm
    ) public {
        stale = bound(stale, 0, type(uint128).max);
        potNorm = bound(potNorm, 0, type(uint160).max);
        custody = bound(custody, 0, type(uint128).max);
        norm = bound(norm, 0, type(uint160).max);
        parked.filledYieldValue = stale;
        parked.orderFixedNorm = stale;
        parked.yieldFillAcc = stale;
        Slot._join(parked, false, true, custody, norm);
        assertEq(parked.filledYieldValue, custody, "a drained slot's custody is the join's alone");
        assertEq(parked.orderFixedNorm, norm, "a drained slot's norm is the join's alone");
        assertEq(parked.yieldFillAcc, 0, "a drained slot's accumulator restarts");
        booked.filledYieldValue = stale;
        booked.potNorm = potNorm;
        Slot._writeFreshCustody(booked, 0);
        Slot._join(booked, false, false, custody, norm);
        assertEq(booked.filledYieldValue, potNorm + custody, "a FRESH slot's custody is its pot norm plus the join's");
        assertEq(booked.orderFixedNorm, norm, "a FRESH slot's plain norm is the join's alone");
    }

    function _bookDead(uint256 norm, uint256 potNorm, uint256 acc, uint256 kept) internal returns (uint256 acc_) {
        booked.orderFixedNorm = norm - potNorm;
        booked.potNorm = potNorm;
        booked.yieldFillAcc = acc;
        booked.filledYieldValue = 0;
        Slot._bookFill(booked, kept, 0, false);
        acc_ = booked.yieldFillAcc;
    }

    function test_bookFill_accruesTheDeadLegAsMainDoes() public {
        assertEq(_bookDead(9e24 + 1, 2e24 + 3, 5, 2e18 + 9), GOLD_DEAD_POT, "a pot-sharing slot");
        assertEq(_bookDead(31e21 + 7, 0, 0, 777e18 + 13), GOLD_DEAD_PLAIN, "a plain slot");
        assertEq(_bookDead(1e27 + 17, 1e27 + 17, 41, 3e18 + 1), GOLD_DEAD_POT_ONLY, "a pot-only slot");
        assertEq(_bookDead(7, 0, 3, 11), GOLD_DEAD_DUST, "a dust slot");
    }
}
