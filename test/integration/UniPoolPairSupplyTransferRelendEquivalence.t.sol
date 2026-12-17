// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairSupplyTransferRelendEquivalenceTest is UniPoolPairSupplyExitDriver {
    using FixedPointMathLib for uint256;

    struct Outcome {
        bool ok;
        bytes4 err;
        uint128 raw;
        uint128 shares;
        uint128 senderRaw;
        uint128 senderShares;
        int128 front;
        uint256 supplyBalance;
        uint128 maxUnlend;
        uint128 advance;
    }

    address internal recipient = address(0x7EC1);
    address internal recipient2 = address(0x7EC2);
    address internal holder = address(0x401D);
    address internal mallory2 = address(0x3A11);
    address internal spender = address(0x5BE7);
    address internal late = address(0x1A7E);

    UniPoolSupplyToken internal supply0;

    function setUp() public override {
        super.setUp();
        (address s0,) = _v().getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
        _lend0(lender, 400_000e18);
        _lend0(lender2, 400_000e18);
        _lend0(holder, 100_000e18);
        _ladderBorrowT0(borrower, 5000);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_aRecipientWithNoPositionHoldsWhatItsOwnDepositWouldHold() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 2;
        (Outcome memory t, Outcome memory s) = _both(lender, recipient, moved);
        assertTrue(s.ok, "setup: the exit then the deposit pass");
        assertTrue(t.ok, "the transfer passes");
        _assertSameLedger(t, s);
        assertApproxEqAbs(t.raw, _image(moved), 1, "the recipient's principal is the slice's value, as a deposit's is");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_aRecipientWithAPositionHoldsWhatItsOwnSecondDepositWouldHold() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        (Outcome memory t, Outcome memory s) = _both(lender, holder, held / 2);
        assertTrue(s.ok, "setup: the exit then the deposit pass");
        assertTrue(t.ok, "the transfer passes");
        _assertSameLedger(t, s);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_theRecipientStillWithdrawsWhatItsOldPositionAllowed() public {
        _repayLadderT0(borrower);
        uint128 before = _v().getMaxUnlendAssets(holder, true);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        vm.prank(lender);
        supply0.transfer(holder, held / 2);
        assertGe(_v().getMaxUnlendAssets(holder, true), before, "the recipient withdraws at least what it could");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_nearTheCapTheRecipientStillWithdrawsWhatItsOldPositionAllowed() public {
        _repayLadderT0(borrower);
        _lend0(late, 200_000e18);
        _ladderBorrowT0(borrower, 9990);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        uint128 before = _v().getMaxUnlendAssets(holder, true);
        (uint128 holderValue,) = _valueOf(holder);
        assertLt(before, holderValue, "setup: the side's capacity bounds the recipient's exit");
        (, uint128 held,) = _v().getSupplyPosition(late, true);
        uint128 moved = uint128(FixedPointMathLib.min(held / 2, _v().getMaxUnlendShares(late, true)));
        assertGt(moved, 0, "setup: the side's capacity admits the sender's exit of a slice");
        (Outcome memory t, Outcome memory s) = _both(late, holder, moved);
        assertTrue(s.ok, "setup: the exit then the deposit pass");
        assertTrue(t.ok, "the transfer passes");
        assertGe(t.maxUnlend, before, "the recipient withdraws at least what it could");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_bothSlicesEarnAfterwardsAsTheRecipientsTwoOwnDepositsWould() public {
        _repayLadderT0(borrower);
        _ladderBorrowT0(borrower, 5000);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 2;
        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        supply0.transfer(holder, moved);
        Outcome memory t = _later();
        vm.revertToState(snap);
        _twoStepIn(lender, moved, holder);
        Outcome memory s = _later();
        assertApproxEqAbs(t.raw, s.raw, 2, "the recipient's principal is what its own deposits book");
        assertApproxEqAbs(t.shares, s.shares, 1, "the recipient's shares are what its own deposits mint");
        assertApproxEqAbs(t.maxUnlend, s.maxUnlend, 3, "the recipient later withdraws what its own deposits allow");
        assertEq(t.front, s.front, "the side's front is the same");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_passesWithoutPaidInterestWhereTheExitThenTheDepositPass() public {
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        assertGt(_growthOf(lender, held / 2), _credit(), "setup: the growth tops the paid-in interest");
        (Outcome memory t, Outcome memory s) = _both(lender, recipient, held / 2);
        assertTrue(s.ok, "setup: the exit then the deposit pass");
        assertTrue(t.ok, "the transfer passes where the exit then the deposit pass");
        _assertSameLedger(t, s);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_passesBehindAPositiveFrontWhereTheExitThenTheDepositPass() public {
        (, uint128 held2,) = _v().getSupplyPosition(lender2, true);
        vm.prank(lender2);
        pair.unlendShares(true, held2 / 4, address(0));
        assertGt(_v().getFrontedYield(true), 0, "setup: an earlier exit left a positive front");
        (Outcome memory t, Outcome memory s) = _both(lender, recipient, 1e15);
        assertTrue(s.ok, "setup: the exit then the deposit pass");
        assertTrue(t.ok, "the transfer passes where the exit then the deposit pass");
        _assertSameLedger(t, s);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_aThirdPartysEarlierMoveLeavesItAdmittedWhereTheExitThenTheDepositPass() public {
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 2;
        uint256 growth = _growthOf(lender, moved);
        for (uint256 k = t0Loans.length; k > 0 && _credit() < growth; --k) {
            _repayToken0Full(t0Loans[k - 1], borrower);
        }
        uint256 credit = _credit();
        assertGe(credit, growth, "setup: alone, the transfer fits the paid-in interest");
        uint128 eaten = _sliceEating(lender2, credit - growth + 1, credit);
        vm.prank(lender2);
        supply0.transfer(mallory2, eaten);
        assertLt(_credit(), growth, "setup: the third party's move left less than the growth");
        (Outcome memory t, Outcome memory s) = _both(lender, recipient, moved);
        assertTrue(s.ok, "setup: the exit then the deposit pass");
        assertTrue(t.ok, "the transfer passes where the exit then the deposit pass");
        _assertSameLedger(t, s);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_transfer_admitsExactlyWhereTheExitThenTheDepositAdmit(uint256 seed, uint8 repaid, uint16 exitBps)
        public
    {
        uint256 loans = t0Loans.length;
        for (uint256 k = bound(repaid, 0, loans); k > 0; --k) {
            _repayToken0Full(t0Loans[loans - k], borrower);
        }
        (, uint128 held2,) = _v().getSupplyPosition(lender2, true);
        uint128 out = uint128(uint256(held2).fullMulDiv(bound(exitBps, 0, 9000), 10_000));
        if (out != 0) {
            vm.prank(lender2);
            pair.unlendShares(true, out, address(0));
        }
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        (Outcome memory t, Outcome memory s) = _both(lender, recipient, uint128(bound(seed, 1e12, held)));
        assertEq(t.ok, s.ok, "the transfer admits exactly where the exit then the deposit admit");
        if (t.ok) _assertSameLedger(t, s);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_atDebtEqualToTheCapRelendsTheWholeGrowthOrReverts() public {
        _borrowToTheCap();
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        (Outcome memory t,) = _both(lender, recipient, held / 2);
        if (t.ok) assertApproxEqAbs(t.raw, _image(held / 2), 1, "a passing transfer re-lends the whole growth");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_atDebtEqualToTheCapBooksNoSurplusAdvance() public {
        _borrowToTheCap();
        uint128 advance = _v().getSurplusAdvance(true);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        (Outcome memory t,) = _both(lender, recipient, held / 2);
        assertEq(t.advance, advance, "a transfer pays out no growth, so it books no surplus advance");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_atDebtEqualToTheCapLeavesTheLendersTheCreditARepayBrings() public {
        _borrowToTheCap();
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        (bool ok,) = address(supply0).call(abi.encodeCall(supply0.transfer, (recipient, held / 2)));
        _repayLadderT0(borrower);
        uint256 creditWith = _credit();
        vm.revertToState(snap);
        _repayLadderT0(borrower);
        if (ok) assertEq(creditWith, _credit(), "the repay's interest becomes the same lenders' credit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_atDebtEqualToTheCapWithSomeCreditRelendsTheWholeGrowthOrReverts() public {
        uint256 seasoned = t0Loans.length;
        _borrowToTheCap();
        _repayQuarter(_smallestLoan(seasoned));
        _ladderBorrowT0(borrower, 10_000);
        pair.updateState();
        assertEq(_envelope(), 0, "setup: the debt is back at the cap");
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint256 credit = _credit();
        assertGt(credit, 0, "setup: some interest is paid in");
        assertGt(_growthOf(lender, held), credit, "setup: the growth tops the paid-in interest");
        (Outcome memory t,) = _both(lender, recipient, held);
        if (t.ok) assertApproxEqAbs(t.raw, _image(held), 1, "a passing transfer re-lends the whole growth");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_revertsOnAFullLendBudgetExactlyWhereTheRecipientsDepositReverts() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 2;
        uint256 growth = _growthOf(lender, moved);
        uint256 lent =
            uint256(pair.ledger0().lentOrderTotal) + pair.ledger0().lentCollatTotal + pair.ledger0().supplyBalance;
        uint256 reserve = pair.ledger0().pricingReserve;

        vm.prank(address(factory));
        pair.setLendFactor(true, uint32((lent + growth - 1).fullMulDiv(10_000, reserve)));
        (Outcome memory t, Outcome memory s) = _both(lender, recipient, moved);
        assertFalse(s.ok, "setup: the deposit cannot take the growth");
        assertFalse(t.ok, "the transfer cannot either");
        assertEq(t.err, s.err, "for the same reason");

        vm.prank(address(factory));
        pair.setLendFactor(true, uint32((lent + growth + 2).fullMulDivUp(10_000, reserve)));
        (t, s) = _both(lender, recipient, moved);
        assertTrue(s.ok, "setup: the deposit takes the growth");
        assertTrue(t.ok, "the transfer passes");
        _assertSameLedger(t, s);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_aRelentSliceMovesOnWithoutPaidInterest() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        vm.prank(lender);
        supply0.transfer(recipient, held / 2);
        (uint128 raw, uint128 shares,) = _v().getSupplyPosition(recipient, true);
        int128 front = _v().getFrontedYield(true);
        uint256 supplyBalance = pair.ledger0().supplyBalance;
        vm.prank(recipient);
        supply0.transfer(recipient2, shares);
        (uint128 raw2, uint128 shares2,) = _v().getSupplyPosition(recipient2, true);
        assertEq(raw2, raw, "the slice's principal moves on whole");
        assertEq(shares2, shares, "the slice's shares move on whole");
        assertEq(_v().getFrontedYield(true), front, "the move spends no paid-in interest");
        assertEq(pair.ledger0().supplyBalance, supplyBalance, "the side's principal is unchanged");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transferFrom_relendsAsTheTransferDoes() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 3;
        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        supply0.transfer(recipient, moved);
        Outcome memory t = _read(lender, recipient);
        vm.revertToState(snap);
        vm.prank(lender);
        supply0.approve(spender, moved);
        vm.prank(spender);
        supply0.transferFrom(lender, recipient, moved);
        Outcome memory f = _read(lender, recipient);
        assertEq(f.raw, t.raw, "the recipient's principal is the transfer's");
        assertEq(f.shares, t.shares, "the recipient's shares are the transfer's");
        assertEq(f.front, t.front, "the front is the transfer's");
        assertEq(f.supplyBalance, t.supplyBalance, "the side's principal is the transfer's");
        assertEq(supply0.allowance(lender, spender), 0, "the allowance is spent");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_transfer_twoChunksRelendWhatOneMoveRelends(uint256 seed) public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 2;
        uint128 first = uint128(bound(seed, 1, moved - 1));
        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        supply0.transfer(recipient, moved);
        Outcome memory one = _read(lender, recipient);
        vm.revertToState(snap);
        vm.prank(lender);
        supply0.transfer(recipient, first);
        vm.prank(lender);
        supply0.transfer(recipient, moved - first);
        Outcome memory two = _read(lender, recipient);
        assertApproxEqAbs(two.raw, one.raw, 2, "the recipient's principal is the one move's");
        assertEq(two.shares, one.shares, "the recipient's shares are the one move's");
        assertApproxEqAbs(two.senderRaw, one.senderRaw, 2, "the sender keeps the one move's principal");
        assertApproxEqAbs(int256(two.front), int256(one.front), 2, "the credit spent is the one move's");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_keepsThePositionsSummingToTheSidesPrincipal() public {
        _repayLadderT0(borrower);
        assertEq(_rawSum(), pair.ledger0().supplyBalance, "setup: the positions sum to the side's principal");
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        vm.prank(lender);
        supply0.transfer(recipient, held / 2);
        vm.prank(lender2);
        supply0.transfer(holder, held / 5);
        assertEq(_rawSum(), pair.ledger0().supplyBalance, "the positions still sum to the side's principal");
        assertEq(_sharesSum(), _v().getSupplyPositionShares(true), "the positions still sum to the side's shares");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_thenAFullUnwindPaysEveryHolderItsValue() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        vm.prank(lender);
        supply0.transfer(recipient, held / 2);
        vm.prank(lender2);
        supply0.transfer(holder, held / 5);
        _exitWhole(lender);
        _exitWhole(lender2);
        _exitWhole(holder);
        _exitWhole(recipient);
        assertEq(pair.ledger0().supplyBalance, 0, "no principal is left behind");
        assertEq(_v().getSupplyPositionShares(true), 0, "no position shares are left behind");
        assertLe(_v().getFrontedYield(true), 0, "no front is left behind");
    }

    function twoStep(address from, uint128 shares, address to) external {
        require(msg.sender == address(this), "self");
        _twoStepIn(from, shares, to);
    }

    function _both(address from, address to, uint128 shares) internal returns (Outcome memory t_, Outcome memory s_) {
        uint256 snap = vm.snapshotState();
        vm.prank(from);
        (bool ok, bytes memory ret) = address(supply0).call(abi.encodeCall(supply0.transfer, (to, shares)));
        t_ = _read(from, to);
        t_.ok = ok;
        if (!ok) t_.err = bytes4(ret);
        vm.revertToState(snap);
        try this.twoStep(from, shares, to) {
            s_ = _read(from, to);
            s_.ok = true;
        } catch (bytes memory err) {
            s_ = _read(from, to);
            s_.err = bytes4(err);
        }
        vm.revertToState(snap);
    }

    function _twoStepIn(address from, uint128 shares, address to) internal {
        vm.prank(from);
        (uint256 paid,) = pair.unlendShares(true, shares, to);
        vm.prank(to);
        token0.approve(address(pair), paid);
        vm.prank(to);
        pair.lendAssets(true, uint128(paid), address(0));
    }

    function _read(address from, address to) internal view returns (Outcome memory o_) {
        (o_.raw, o_.shares,) = _v().getSupplyPosition(to, true);
        (o_.senderRaw, o_.senderShares,) = _v().getSupplyPosition(from, true);
        o_.front = _v().getFrontedYield(true);
        o_.supplyBalance = pair.ledger0().supplyBalance;
        o_.maxUnlend = _v().getMaxUnlendAssets(to, true);
        o_.advance = _v().getSurplusAdvance(true);
    }

    function _later() internal returns (Outcome memory o_) {
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        o_ = _read(lender, holder);
    }

    function _assertSameLedger(Outcome memory t, Outcome memory s) internal pure {
        assertGe(t.raw, s.raw, "the recipient's principal is at least what its deposit books");
        assertApproxEqAbs(t.raw, s.raw, 2, "the recipient's principal is what its deposit books");
        assertApproxEqAbs(t.shares, s.shares, 1, "the recipient's shares are what its deposit mints");
        assertEq(t.senderRaw, s.senderRaw, "the sender loses the principal its exit takes");
        assertEq(t.senderShares, s.senderShares, "the sender keeps the shares its exit keeps");
        assertEq(t.front, s.front, "the growth books as the exit books it");
        assertApproxEqAbs(t.supplyBalance, s.supplyBalance, 2, "the side's principal is the same");
        assertApproxEqAbs(t.maxUnlend, s.maxUnlend, 3, "the recipient withdraws what its deposit allows");
        assertEq(t.advance, s.advance, "the surplus advance is the same");
    }

    function _borrowToTheCap() internal {
        _ladderBorrowT0(borrower, 10_000);
        pair.updateState();
        assertEq(_envelope(), 0, "setup: the debt is at the cap");
        assertEq(_credit(), 0, "setup: no interest is paid in");
    }

    function _sliceEating(address who, uint256 atLeast, uint256 atMost) internal view returns (uint128 shares_) {
        (, uint128 held,) = _v().getSupplyPosition(who, true);
        uint256 all = _growthOf(who, held);
        assertGe(all, atLeast, "setup: the third party holds enough growth");
        shares_ = uint128(atLeast.fullMulDivUp(held, all));
        while (_growthOf(who, shares_) > atMost) --shares_;
        assertGe(_growthOf(who, shares_), atLeast, "setup: the slice eats enough credit");
    }

    function _smallestLoan(uint256 count) internal view returns (LoanId id_) {
        uint256 least = type(uint256).max;
        for (uint256 k; k < count; ++k) {
            uint256 amount = _v().getLoan(t0Loans[k]).amount;
            if (amount < least) (least, id_) = (amount, t0Loans[k]);
        }
    }

    function _repayQuarter(LoanId id) internal {
        LoanInfo memory loan = _v().getLoan(id);
        uint128 amount = loan.amount / 4;
        uint256 owed = Repay._calcAmountToRepay(
            uint256(loan.scaledDebt).fullMulDiv(amount, loan.amount), _v().getInterestMultiplier0()
        );
        token0.mint(borrower, owed + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _exitWhole(address who) internal {
        (, uint128 shares,) = _v().getSupplyPosition(who, true);
        uint256 value = _image(shares);
        vm.prank(who);
        (uint256 paid,) = pair.unlendShares(true, shares, address(0));
        assertEq(paid, value, "the holder is paid its value");
    }

    function _rawSum() internal view returns (uint256 sum_) {
        address[7] memory who = [lender, lender2, holder, recipient, recipient2, mallory2, late];
        for (uint256 i; i < who.length; ++i) {
            (uint128 raw,,) = _v().getSupplyPosition(who[i], true);
            sum_ += raw;
        }
    }

    function _sharesSum() internal view returns (uint256 sum_) {
        address[7] memory who = [lender, lender2, holder, recipient, recipient2, mallory2, late];
        for (uint256 i; i < who.length; ++i) {
            (, uint128 shares,) = _v().getSupplyPosition(who[i], true);
            sum_ += shares;
        }
    }

    function _valueOf(address who) internal view returns (uint128 value_, uint128 shares_) {
        (, shares_,) = _v().getSupplyPosition(who, true);
        value_ = uint128(_image(shares_));
    }

    function _image(uint128 shares) internal view returns (uint256 value_) {
        value_ = uint256(shares).fullMulDiv(pair.ledger0().supplyIndex, RAY);
    }

    function _envelope() internal view returns (uint256 envelope_) {
        envelope_ = _v().getSideCap(true).zeroFloorSub(pair.ledger0().totalBorrowed);
    }

    function _credit() internal view returns (uint256 credit_) {
        int256 front = _v().getFrontedYield(true);
        if (front < 0) credit_ = uint256(-front);
    }

    function _growthOf(address who, uint128 shares) internal view returns (uint256 growth_) {
        (uint128 raw, uint128 held,) = _v().getSupplyPosition(who, true);
        uint256 principal = shares == held ? raw : uint256(shares).fullMulDivUp(raw, held);
        growth_ = _image(shares).zeroFloorSub(principal);
    }
}
