// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Vm } from "forge-std/Vm.sol";

import {
    Action,
    BorrowParams,
    Delegation,
    LoanId,
    LoanInfo,
    LoanParams,
    LoanTickMovedData,
    MoveLoanTickParams,
    TickData,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairMoveLoanTickFixture } from "./UniPoolPairMoveLoanTickFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairMoveLoanTickPayer is IUniPoolPairBorrowCallback {
    IUniPoolPair internal immutable PAIR;
    uint256 public shortfall;
    uint256 public lastLoanFee;
    uint256 public calls;

    constructor(IUniPoolPair target) {
        PAIR = target;
    }

    function setShortfall(uint256 units) external {
        shortfall = units;
    }

    function borrowOne(BorrowParams calldata params) external returns (LoanId loanId_) {
        (loanId_,) = PAIR.borrowTracked(params);
    }

    function move(MoveLoanTickParams calldata params) external returns (uint128 collateral_) {
        collateral_ = PAIR.moveLoanTick(params);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata
    ) external {
        ++calls;
        lastLoanFee = loanFee;
        token.transfer(to, amount - shortfall);
        if (loanFee != 0) token.transfer(feeTo, loanFee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool supported_) {
        supported_ = id == type(IUniPoolPairBorrowCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract UniPoolPairMoveLoanTickTest is UniPoolPairMoveLoanTickFixture {
    function test_moveLoanTick_up_pullsTheDifferenceAndKeepsTheLoan() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        LoanInfo memory before = _v().getLoan(id);
        Ledger memory borrowedBefore = pair.ledger1();
        Ledger memory collateralBefore = pair.ledger0();
        uint256 wallet = token0.balanceOf(alice);
        uint256 held = token0.balanceOf(address(pair));
        (uint256 loans0, uint256 loans1) = LiveLoans.count(_v());
        int24 dest = before.tick + 7;

        uint128 moved = _move(alice, id, dest);

        LoanInfo memory loan = _v().getLoan(id);
        _assertSameLoan(before, loan);
        assertGt(moved, collateral, "a higher tick needs more collateral");
        assertEq(loan.collateral, moved, "the loan holds what the move returned");
        assertEq(loan.tick, dest, "the loan sits on the destination");
        assertEq(loan.tickVersion, _v().getTickVersion(dest, false), "stamped with the destination's version");
        assertEq(wallet - token0.balanceOf(alice), moved - collateral, "the owner paid the difference only");
        assertEq(token0.balanceOf(address(pair)) - held, moved - collateral, "the pair holds the difference");
        (uint256 loans0After, uint256 loans1After) = LiveLoans.count(_v());
        assertEq(loans0After, loans0, "token0 loan count");
        assertEq(loans1After, loans1, "token1 loan count");
        assertEq(pair.ledger1().totalBorrowed, borrowedBefore.totalBorrowed, "principal ledger untouched");
        assertEq(pair.ledger1().scaledBorrow, borrowedBefore.scaledBorrow, "scaled debt ledger untouched");
        assertEq(
            pair.ledger0().collateralBalance,
            collateralBefore.collateralBalance + moved - collateral,
            "the escrow grew by the difference"
        );
        assertEq(pair.ledger0().protocolFeesAccumulated, collateralBefore.protocolFeesAccumulated, "no loan fee");
        _check("move up");
    }

    function test_moveLoanTick_down_releasesTheDifferenceToTheOwner() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        LoanInfo memory before = _v().getLoan(id);
        uint256 wallet = token0.balanceOf(alice);
        uint256 collateralBalance = pair.ledger0().collateralBalance;
        int24 dest = before.tick - 20;

        uint128 moved = _move(alice, id, dest);

        _assertSameLoan(before, _v().getLoan(id));
        assertLt(moved, collateral, "a lower tick needs less collateral");
        assertEq(token0.balanceOf(alice) - wallet, collateral - moved, "the owner received the difference");
        assertEq(
            collateralBalance - pair.ledger0().collateralBalance, collateral - moved, "the escrow shed the difference"
        );
        _check("move down");
    }

    function test_moveLoanTick_down_paysTheNamedRecipient() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick - 20);
        params.to = carol;

        vm.prank(alice);
        uint128 moved = pair.moveLoanTick(params);

        assertEq(token0.balanceOf(carol), collateral - moved, "the recipient received the difference");
    }

    function test_moveLoanTick_token0Loan_movesBothWays() public {
        (LoanId id, uint128 collateral) = _openToken0Loan(alice, AMOUNT, 20);
        int24 tick = _v().getLoan(id).tick;
        uint256 wallet = token1.balanceOf(alice);

        uint128 up = _move(alice, id, tick + 5);
        uint128 down = _move(alice, id, tick - 10);

        assertGt(up, collateral, "up pulls");
        assertLt(down, collateral, "down releases");
        assertEq(token1.balanceOf(alice), wallet + collateral - down, "the wallet nets the round trip");
        assertEq(_v().getLoan(id).tick, tick - 10, "the loan sits on the last destination");
        _check("token0 round trip");
    }

    function test_moveLoanTick_atGenesis_postsWhatAFreshBorrowAtTheDestinationPosts() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        (LoanId fresh, uint128 freshCollateral) = _openToken1Loan(bob, AMOUNT, 17);
        assertEq(_v().getInterestMultiplier1(), RAY, "precondition: genesis multiplier");

        assertEq(_move(alice, id, _v().getLoan(fresh).tick), freshCollateral, "the same collateral as a fresh borrow");
    }

    function test_moveLoanTick_seasoned_coversThePenaltyAtTheNewLiquidationPrice() public {
        _hotRates(false);
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 40);
        vm.warp(vm.getBlockTimestamp() + 10 days);
        pair.updateState();
        assertGt(_v().getInterestMultiplier1(), (RAY * 11) / 10, "precondition: the multiplier left genesis");

        uint128 down = _move(alice, id, _v().getLoan(id).tick - 9);
        assertApproxEqRel(down, _coverage(id), 1e4, "down: (1 + penalty) x debt at the trigger price");

        uint128 up = _move(alice, id, _v().getLoan(id).tick + 25);
        assertApproxEqRel(up, _coverage(id), 1e4, "up: (1 + penalty) x debt at the trigger price");
    }

    function test_moveLoanTick_collateralAtATickIsTheSameWheneverTheLoanGetsThere() public {
        _hotRates(false);
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        int24 tick = _v().getLoan(id).tick;

        uint128 first = _move(alice, id, tick + 3);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        _move(alice, id, tick + 12);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        uint128 again = _move(alice, id, tick + 3);

        assertEq(again, first, "the collateral at a tick does not depend on the time of the move");
    }

    function test_moveLoanTick_movesTheLoanBetweenTickAggregates() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        _openToken1Loan(bob, AMOUNT / 2, 10);
        _openToken1Loan(bob, AMOUNT / 4, 15);
        LoanInfo memory loan = _v().getLoan(id);
        int24 dest = loan.tick + 5;
        TickData memory srcBefore = _tick1(loan.tick);
        TickData memory destBefore = _tick1(dest);

        uint128 moved = _move(alice, id, dest);

        TickData memory srcAfter = _tick1(loan.tick);
        TickData memory destAfter = _tick1(dest);
        assertEq(srcAfter.loans, srcBefore.loans - 1, "source count");
        assertEq(srcAfter.amount, srcBefore.amount - loan.amount, "source principal");
        assertEq(srcAfter.collateral, srcBefore.collateral - loan.collateral, "source collateral");
        assertEq(srcAfter.scaledDebt, srcBefore.scaledDebt - loan.scaledDebt, "source scaled debt");
        assertEq(destAfter.loans, destBefore.loans + 1, "destination count");
        assertEq(destAfter.amount, destBefore.amount + loan.amount, "destination principal");
        assertEq(destAfter.collateral, destBefore.collateral + moved, "destination collateral");
        assertEq(destAfter.scaledDebt, destBefore.scaledDebt + loan.scaledDebt, "destination scaled debt");
    }

    function test_moveLoanTick_lastLoanOfItsTick_leavesTheSlotEmpty() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        int24 tick = _v().getLoan(id).tick;

        _move(alice, id, tick + 4);

        TickData memory source = _tick1(tick);
        assertEq(source.loans, 0, "no loan left");
        assertEq(source.amount, 0, "no principal left");
        assertEq(source.collateral, 0, "no collateral left");
        assertEq(source.scaledDebt, 0, "no scaled debt left");
    }

    function test_getLowestTick_withoutLoan_returnsTheSentinel() public {
        assertEq(_v().getLowestTick0(), type(int24).max, "no token0 loan was ever opened");
        assertEq(_v().getLowestTick1(), type(int24).max, "no token1 loan was ever opened");

        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        assertEq(_v().getLowestTick1(), _v().getLoan(id).tick, "precondition: the only loan is the lowest");
        _repayToken1InFull(alice, id);

        assertEq(_v().getLowestTick1(), type(int24).max, "the last loan repaid resets the side to the sentinel");
    }

    function test_moveLoanTick_belowTheLowestTick_lowersIt() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        int24 tick = _v().getLoan(id).tick;
        assertEq(_v().getLowestTick1(), tick, "precondition: the only loan is the lowest");

        _move(alice, id, tick - 12);

        assertEq(_v().getLowestTick1(), tick - 12, "the lowest tick follows the loan down");
    }

    function test_moveLoanTick_lowestTickEmptied_resumesAtTheNextLoan() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        (LoanId other,) = _openToken1Loan(bob, AMOUNT, 14);

        _move(alice, id, _v().getLoan(id).tick + 9);

        assertEq(_v().getLowestTick1(), _v().getLoan(other).tick, "the next populated tick is the lowest");
    }

    function test_moveLoanTick_lowestTickEmptied_resumesAtTheMovedLoan() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        _openToken1Loan(bob, AMOUNT, 14);
        int24 dest = _v().getLoan(id).tick + 2;

        _move(alice, id, dest);

        assertEq(_v().getLowestTick1(), dest, "the moved loan is still the lowest");
    }

    function test_moveLoanTick_emitsTheMoveAndBothTickSnapshots() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        LoanInfo memory loan = _v().getLoan(id);
        int24 dest = loan.tick + 3;
        vm.recordLogs();

        uint128 moved = _move(alice, id, dest);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 moves;
        bool sawSource;
        bool sawDestination;
        for (uint256 i; i < logs.length; ++i) {
            bytes32 topic = logs[i].topics[0];
            if (topic == IUniPoolPairCore.LoanTickMoved.selector) {
                ++moves;
                assertEq(logs[i].topics[1], bytes32(uint256(uint160(alice))), "owner topic");
                assertEq(logs[i].topics[2], bytes32(LoanId.unwrap(id)), "loan topic");
                assertEq(logs[i].topics[3], bytes32(uint256(uint160(alice))), "caller topic");
                LoanTickMovedData memory data = abi.decode(logs[i].data, (LoanTickMovedData));
                assertFalse(data.isToken0, "side");
                assertEq(TickId.unwrap(data.fromTickId) & type(uint232).max, loan.tickVersion, "source version");
                assertEq(int24(int256(TickId.unwrap(data.fromTickId) >> 232)), loan.tick, "source tick");
                assertEq(int24(int256(TickId.unwrap(data.toTickId) >> 232)), dest, "destination tick");
                assertEq(data.collateralBefore, collateral, "collateral before");
                assertEq(data.collateralAfter, moved, "collateral after");
            } else if (topic == IUniPoolPairCore.TickDataUpdated.selector) {
                int24 snapshot = _assertSnapshotIsTheBook(logs[i]);
                assertTrue(snapshot == loan.tick || snapshot == dest, "a snapshot of a tick the move touched");
                sawSource = sawSource || snapshot == loan.tick;
                sawDestination = sawDestination || snapshot == dest;
            }
        }
        assertEq(moves, 1, "one move event");
        assertTrue(sawSource && sawDestination, "one snapshot per tick");
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _assertSnapshotIsTheBook(Vm.Log memory log) internal view returns (int24 tick_) {
        uint256 tickId = uint256(log.topics[1]);
        tick_ = int24(int256(tickId >> 232));
        (
            bool isToken0,
            uint256 loans,
            uint128 amount,
            uint128 collateral,
            uint128 lentCollateral,
            uint128 collateralShares,
            uint256 scaledDebt
        ) = abi.decode(log.data, (bool, uint256, uint128, uint128, uint128, uint128, uint256));
        TickData memory book = _v().getTickData1(tick_, uint232(tickId));
        assertFalse(isToken0, "snapshot side");
        assertEq(loans, book.loans, "snapshot count");
        assertEq(amount, book.amount, "snapshot principal");
        assertEq(collateral, book.collateral, "snapshot collateral");
        assertEq(lentCollateral, book.lentCollateral, "snapshot lent collateral");
        assertEq(collateralShares, book.collateralShares, "snapshot shares");
        assertEq(scaledDebt, book.scaledDebt, "snapshot scaled debt");
    }

    function _movedLog(Vm.Log[] memory logs) internal pure returns (Vm.Log memory log_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IUniPoolPairCore.LoanTickMoved.selector) return logs[i];
        }
        revert("no LoanTickMoved");
    }

    function test_moveLoanTick_sameTick_reverts() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        int24 tick = _v().getLoan(id).tick;

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanTickUnchanged.selector);
        pair.moveLoanTick(_params(id, tick));
    }

    function test_moveLoanTick_notTheOwner_reverts() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick + 1);

        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.moveLoanTick(params);
    }

    function test_moveLoanTick_unknownLoan_reverts() public {
        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.moveLoanTick(_params(LoanId.wrap(77), 5));
    }

    function test_moveLoanTick_repaidLoan_reverts() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        int24 tick = _v().getLoan(id).tick;
        _repayToken1InFull(alice, id);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.moveLoanTick(_params(id, tick + 1));
    }

    function test_moveLoanTick_liquidatedLoan_reverts() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 1);
        int24 tick = _v().getLoan(id).tick;
        _crashAndLiquidate();
        assertFalse(_v().getIsLoanActive(id), "precondition: the loan was liquidated");

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.moveLoanTick(_params(id, tick + 3000));
    }

    function test_moveLoanTick_lentCollateral_reverts() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10, true);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick + 1);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanCollateralLent.selector);
        pair.moveLoanTick(params);
    }

    function test_moveLoanTick_outsideTheTickDomain_reverts() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);

        vm.startPrank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.moveLoanTick(_params(id, OnePercentGrid.MAX_TICK));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.moveLoanTick(_params(id, OnePercentGrid.MIN_TICK - 1));
        vm.stopPrank();
    }

    function test_moveLoanTick_down_atTheBufferFrontier_reverts() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        int24 frontier = _strictTick1() + _v().getTickBuffer();

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.moveLoanTick(_params(id, frontier));

        _move(alice, id, frontier + 1);
        assertEq(_v().getLoan(id).tick, frontier + 1, "the first tick past the frontier admits it");
    }

    function test_moveLoanTick_down_atTheFrontier_matchesAFreshBorrow() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        int24 frontier = _strictTick1() + _v().getTickBuffer();
        uint256 snap = vm.snapshotState();

        token0.mint(carol, 5_000_000e18);
        vm.startPrank(carol);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.borrow(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: AMOUNT, liquidationTick: frontier, maxCollateralIn: type(uint128).max
                }),
                owner: carol,
                to: carol,
                callbackData: ""
            })
        );
        vm.stopPrank();
        vm.revertToState(snap);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.moveLoanTick(_params(id, frontier));
    }

    function test_moveLoanTick_up_insideTheBuffer_rescuesTheLoan() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 1);
        int24 tick = _pushTheFrontierPast(id);
        (bool fresh,) = _tryBorrowAt(false, carol, tick + 1, AMOUNT);
        assertFalse(fresh, "precondition: the destination is inside the buffer, where a fresh borrow is refused");

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.moveLoanTick(_params(id, tick - 1));

        _move(alice, id, tick + 1);
        assertEq(_v().getLoan(id).tick, tick + 1, "a higher tick inside the buffer still admits the loan");
        _check("rescue");
    }

    function test_moveLoanTick_up_insideTheBufferAfterAPenaltyCut_keepsTheExcess() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 tick = _v().getLoan(id).tick;
        factory.setLiquidationPenaltyBps(600, _only());
        assertLt(_dryMove(id, tick + 1), collateral, "precondition: outside the buffer the move hands back an excess");
        factory.setTickBuffer(50, _only());
        assertEq(
            _freshBorrowRefusal(false, tick + 1, AMOUNT),
            IUniPoolPairCore.UniPoolPairInvalidTick.selector,
            "precondition: the destination is inside the buffer"
        );

        _assertTheExcessStays(id, collateral, tick + 1, "rescue after a penalty cut");
        assertEq(_tick1(tick + 1).collateral, collateral, "the destination books the kept collateral");
    }

    function _dryMove(LoanId id, int24 tick) internal returns (uint128 collateral_) {
        uint256 snap = vm.snapshotState();
        collateral_ = _move(alice, id, tick);
        vm.revertToState(snap);
    }

    function _assertTheExcessStays(LoanId id, uint128 collateral, int24 tick, string memory label) internal {
        uint256 wallet = token0.balanceOf(alice);
        uint256 escrow = pair.ledger0().collateralBalance;

        uint128 kept = _move(alice, id, tick);

        assertEq(kept, collateral, string.concat(label, ": the loan keeps what it holds"));
        assertEq(_v().getLoan(id).tick, tick, string.concat(label, ": the move still goes through"));
        assertEq(token0.balanceOf(alice), wallet, string.concat(label, ": nothing is handed back"));
        assertEq(pair.ledger0().collateralBalance, escrow, string.concat(label, ": the escrow is unchanged"));
        _check(label);
    }

    function _pushTheFrontierPast(LoanId id) internal returns (int24 tick_) {
        tick_ = _v().getLoan(id).tick;
        while (_strictTick1() + _v().getTickBuffer() <= tick_) {
            _crashToken0In(2000e18);
        }
        pair.updateState();
        assertTrue(_v().getIsLoanActive(id), "precondition: the loan is inside the buffer, not due");
    }

    function test_moveLoanTick_up_pullAboveTheBound_reverts() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick + 6);
        uint256 snap = vm.snapshotState();
        uint128 moved = _move(alice, id, params.tick);
        vm.revertToState(snap);
        params.maxCollateralIn = moved - collateral - 1;

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralSlippageExceeded.selector);
        pair.moveLoanTick(params);

        params.maxCollateralIn = moved - collateral;
        vm.prank(alice);
        pair.moveLoanTick(params);
    }

    function test_moveLoanTick_down_sideOverItsCap_revertsWhileUpStillWorks() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        factory.setBorrowLimitBps(10, _only());
        assertGt(pair.ledger1().totalBorrowed, pair.committedSideCap(false), "precondition: the side is over its cap");
        int24 tick = _v().getLoan(id).tick;

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.moveLoanTick(_params(id, tick - 5));

        _move(alice, id, tick + 5);
        assertEq(_v().getLoan(id).tick, tick + 5, "adding margin is never refused by the side cap");
    }

    function test_moveLoanTick_down_belowARaisedMinimum_revertsWhileUpStillWorks() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        factory.setMinTokenAmount(false, AMOUNT + 1, _only());
        int24 tick = _v().getLoan(id).tick;

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
        pair.moveLoanTick(_params(id, tick - 5));

        _move(alice, id, tick + 5);
        assertEq(_v().getLoan(id).tick, tick + 5, "adding margin is never refused by a raised minimum");
        _check("move under a raised minimum");
    }

    function test_moveLoanTick_down_atTheMinimum_moves() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        factory.setMinTokenAmount(false, AMOUNT, _only());
        int24 tick = _v().getLoan(id).tick;

        _move(alice, id, tick - 5);
        assertEq(_v().getLoan(id).tick, tick - 5, "a principal at the minimum still moves closer");
        _check("move at the minimum");
    }

    function test_moveLoanTick_down_belowTheBorrowCostFloor_revertsAsAFreshBorrowWould() public {
        factory.setFees(140_000, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, _only());
        factory.setTickBuffer(0, _only());
        uint128 amount = 90_000e18;
        int24 refused = type(int24).min;
        int24 admitted = type(int24).min;
        for (int16 offset = 1; offset <= 45 && admitted == type(int24).min; ++offset) {
            BorrowParams memory bp = _token1BorrowParams(carol, amount, offset);
            uint256 snap = vm.snapshotState();
            token0.mint(carol, 50_000_000e18);
            vm.startPrank(carol);
            token0.approve(address(pair), type(uint256).max);
            try pair.borrow(bp) returns (LoanId, uint128, bytes memory lbBatch1) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
                admitted = bp.loanParams.liquidationTick;
            } catch (bytes memory err) {
                if (bytes4(err) == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector) {
                    refused = bp.loanParams.liquidationTick;
                }
            }
            vm.stopPrank();
            vm.revertToState(snap);
        }
        assertTrue(refused != type(int24).min, "precondition: a fresh borrow is refused on a near tick");
        assertGt(admitted, refused, "precondition: a fresh borrow is admitted further out");
        LoanId id = _borrowToken1At(alice, admitted, amount);
        MoveLoanTickParams memory params = _params(id, refused);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector);
        pair.moveLoanTick(params);
    }

    function test_moveLoanTick_withinASaturatedRange_netsTheLoansOwnPrincipal() public {
        factory.setMaxBorrowPerTickAndRange(
            DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, _only()
        );
        int24 lower = _strictTick1() + _v().getTickBuffer() + 30;
        lower -= lower % 10;
        (int24 source, int24 dest) = (lower + 1, lower + 3);
        (uint256 onSource,) = _v().getAvailableBorrow(source, false);
        (uint256 onDest, uint256 range) = _v().getAvailableBorrow(dest, false);
        uint128 amount = uint128(_min(_min(onSource, onDest), range) * 2 / 5);
        LoanId id = _borrowToken1At(alice, source, amount);
        uint256 filler = range - amount - amount / 2;
        for (int24 t = lower; t < lower + 10 && filler != 0; ++t) {
            if (t == source || t == dest) continue;
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(t, false);
            uint256 take = _min(filler, _min(onTick, inRange));
            if (take < 1e18) continue;
            _borrowToken1At(bob, t, uint128(take));
            filler -= take;
        }
        assertEq(filler, 0, "precondition: the range is filled past what a fresh borrow of the loan's size fits");
        (, uint256 left) = _v().getAvailableBorrow(dest, false);
        assertLt(left, amount, "precondition: a fresh borrow of the loan's size does not fit the range");

        _move(alice, id, dest);

        assertEq(_v().getLoan(id).tick, dest, "the move fits: the range already counted this loan");
    }

    function test_moveLoanTick_up_toAFullTick_reverts() public {
        factory.setMaxBorrowPerTickAndRange(
            DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, _only()
        );
        int24 base = _strictTick1() + _v().getTickBuffer() + 20;
        (uint256 onTick,) = _v().getAvailableBorrow(base, false);
        LoanId id = _borrowToken1At(alice, base, uint128(onTick / 4));
        int24 dest = base + 20;
        (uint256 onDest, uint256 inRange) = _v().getAvailableBorrow(dest, false);
        _borrowToken1At(bob, dest, uint128(_min(onDest, inRange)));
        MoveLoanTickParams memory params = _params(id, dest);

        vm.prank(alice);
        vm.expectPartialRevert(IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector);
        pair.moveLoanTick(params);
    }

    function test_moveLoanTick_ontoAPreviouslyLiquidatedTick_takesItsCurrentVersion() public {
        (LoanId dead,) = _openToken1Loan(bob, AMOUNT, 1);
        int24 tick = _v().getLoan(dead).tick;
        uint232 deadVersion = _v().getLoan(dead).tickVersion;
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 300);
        for (uint256 i; i < 400 && _spotTick() < tick + 4; ++i) {
            _crashToken0In(20_000e18);
        }
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);
        assertFalse(_v().getIsLoanActive(dead), "precondition: the tick was liquidated");
        assertEq(_v().getTickVersion(tick, false), deadVersion + 1, "precondition: its version moved on");
        for (uint256 i; i < 400 && _spotTick() > tick - 10; ++i) {
            _swapToken0Out(20_000e18);
        }
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        assertLt(_strictTick1() + _v().getTickBuffer(), tick, "precondition: the tick is admissible again");

        _move(alice, id, tick);

        LoanInfo memory loan = _v().getLoan(id);
        assertEq(loan.tickVersion, deadVersion + 1, "the loan joined the tick's live version");
        assertTrue(_v().getIsLoanActive(id), "and reads as live");
        assertEq(_tick1(tick).loans, 1, "the live slot holds it");
        _check("onto a reused tick");
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256 min_) {
        min_ = a < b ? a : b;
    }

    function test_moveLoanTick_pausedDirection_revertsTheOtherStaysOpen() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 30);
        int24 tick = _v().getLoan(id).tick;
        factory.pause(Constants.PAUSE_MOVE_LOAN_UP, _only());

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_MOVE_LOAN_UP)
        );
        pair.moveLoanTick(_params(id, tick + 1));

        _move(alice, id, tick - 1);
        assertEq(_v().getLoan(id).tick, tick - 1, "the other direction stays open");
    }

    function test_moveLoanTick_down_theLiquidationFollowsTheLoan() public {
        (LoanId mover,) = _openToken1Loan(alice, AMOUNT, 30);
        (LoanId stayer,) = _openToken1Loan(bob, AMOUNT, 30);
        int24 source = _v().getLoan(mover).tick;
        int24 dest = source - 20;
        _move(alice, mover, dest);

        while (_spotTick() < dest + 6) {
            _crashToken0In(5000e18);
        }
        assertLt(_spotTick(), source - 6, "precondition: the push stops short of the source tick");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);

        assertFalse(_v().getIsLoanActive(mover), "the moved loan is liquidated at its new tick");
        assertTrue(_v().getIsLoanActive(stayer), "its old neighbour is not");
        _check("liquidated after a move");
    }

    function test_moveLoanTick_up_escapesALiquidationTheOldTickWouldHaveSuffered() public {
        (LoanId mover,) = _openToken1Loan(alice, AMOUNT, 5);
        (LoanId stayer,) = _openToken1Loan(bob, AMOUNT, 5);
        int24 source = _v().getLoan(mover).tick;
        _move(alice, mover, source + 40);

        while (_spotTick() < source + 6) {
            _crashToken0In(5000e18);
        }
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        pair.liquidate(100);

        assertFalse(_v().getIsLoanActive(stayer), "the old tick was liquidated");
        assertTrue(_v().getIsLoanActive(mover), "the moved loan escaped it");
        _check("escaped");
    }

    function test_moveLoanTick_parkedBacklog_reverts() public {
        (LoanId id,) = _openToken0Loan(alice, AMOUNT, 20);
        int24 base = _strictTick1() + _v().getTickBuffer() + 1;
        for (uint256 i; i < Constants.PREAMBLE_LIQUIDATION_ITER + 6; ++i) {
            _borrowToken1At(bob, base + int16(uint16(i)), 2e18);
        }
        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick + 1);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.moveLoanTick(params);
    }

    function test_moveLoanTick_throughASignedDelegation_theExecutorPaysTheTopUp() public {
        (address signer, uint256 key) = makeAddrAndKey("signer");
        (LoanId id, uint128 collateral) = _openToken1Loan(signer, AMOUNT, 10);
        address executor = address(0xE1EC);
        token0.mint(executor, 1_000_000e18);
        vm.prank(executor);
        token0.approve(address(pair), type(uint256).max);
        uint256 signerWallet = token0.balanceOf(signer);
        uint256 executorWallet = token0.balanceOf(executor);
        Delegation memory delegation = _delegation(_moveAction(_params(id, _v().getLoan(id).tick + 6)), executor);
        bytes memory signature = _sign(key, delegation);
        vm.recordLogs();

        vm.prank(executor);
        pair.executeFor(signer, delegation, signature);

        uint128 moved = _v().getLoan(id).collateral;
        assertEq(executorWallet - token0.balanceOf(executor), moved - collateral, "the executor paid the top-up");
        assertEq(token0.balanceOf(signer), signerWallet, "the signer paid nothing");
        Vm.Log memory log = _movedLog(vm.getRecordedLogs());
        assertEq(log.topics[1], bytes32(uint256(uint160(signer))), "the owner topic names the signer");
        assertEq(log.topics[3], bytes32(uint256(uint160(executor))), "the caller topic names the executor");
    }

    function test_moveLoanTick_delegatedRelease_paysTheOwnerNotTheExecutor() public {
        (address signer, uint256 key) = makeAddrAndKey("signer");
        (LoanId id, uint128 collateral) = _openToken1Loan(signer, AMOUNT, 30);
        address executor = address(0xE1EC);
        uint256 signerWallet = token0.balanceOf(signer);
        Delegation memory delegation = _delegation(_moveAction(_params(id, _v().getLoan(id).tick - 10)), executor);
        bytes memory signature = _sign(key, delegation);

        vm.prank(executor);
        pair.executeFor(signer, delegation, signature);

        assertEq(
            token0.balanceOf(signer) - signerWallet,
            collateral - _v().getLoan(id).collateral,
            "the unnamed recipient is the owner"
        );
        assertEq(token0.balanceOf(executor), 0, "the executor is paid nothing");
    }

    function test_moveLoanTick_unpinnedDelegation_payingAThirdParty_reverts() public {
        (address signer, uint256 key) = makeAddrAndKey("signer");
        (LoanId id,) = _openToken1Loan(signer, AMOUNT, 30);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick - 10);
        params.to = carol;
        Delegation memory delegation = _delegation(_moveAction(params), address(0));
        bytes memory signature = _sign(key, delegation);

        vm.prank(carol);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        pair.executeFor(signer, delegation, signature);
    }

    function test_moveLoanTick_lentLoan_movesInOneBatchThroughUnlendAndLend() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10, true);
        int24 dest = _v().getLoan(id).tick + 8;
        Action[] memory actions = new Action[](3);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(id) });
        actions[1] = _moveAction(_params(id, dest))[0];
        actions[2] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(id) });

        vm.prank(alice);
        pair.executeFor(alice, _delegation(actions, address(0)), "");

        LoanInfo memory loan = _v().getLoan(id);
        assertTrue(loan.isLent, "lent again");
        assertEq(loan.tick, dest, "on the destination tick");
        assertGt(loan.collateralShares, 0, "the new collateral earns");
        TickData memory destination = _tick1(dest);
        assertEq(destination.lentCollateral, loan.collateral, "the tick's lent mirror");
        assertEq(destination.collateralShares, loan.collateralShares, "the tick's share mirror");
        _check("lent batch");
    }

    function test_moveLoanTick_up_afterAPenaltyCut_pullsOnlyPastWhatTheLoanHolds() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick + 20;
        factory.setLiquidationPenaltyBps(600, _only());
        LoanId fresh = _borrowToken1At(bob, dest, AMOUNT);
        uint256 wallet = token0.balanceOf(alice);

        uint128 moved = _move(alice, id, dest);

        assertEq(moved, _v().getLoan(fresh).collateral, "the current penalty prices the destination");
        assertEq(wallet - token0.balanceOf(alice), moved - collateral, "the owner paid only past what the loan held");
        _check("up past a penalty cut");
    }

    function test_moveLoanTick_up_afterAPenaltyCut_handsBackTheExcessAsAFreshBorrowPosts() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick + 1;
        factory.setLiquidationPenaltyBps(600, _only());
        LoanId fresh = _borrowToken1At(bob, dest, AMOUNT);
        uint256 wallet = token0.balanceOf(alice);
        uint256 escrow = pair.ledger0().collateralBalance;

        uint128 moved = _move(alice, id, dest);

        assertEq(moved, _v().getLoan(fresh).collateral, "the current penalty prices the destination");
        assertLt(moved, collateral, "the loan held more than the destination requires");
        assertEq(token0.balanceOf(alice) - wallet, collateral - moved, "the owner received the excess");
        assertEq(escrow - pair.ledger0().collateralBalance, collateral - moved, "the escrow released it");
        _check("up within a penalty cut");
    }

    function test_moveLoanTick_up_handsBackTheExcessToTheNamedRecipient() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick + 1);
        params.to = carol;
        factory.setLiquidationPenaltyBps(600, _only());
        uint256 wallet = token0.balanceOf(alice);
        uint256 carolWallet = token0.balanceOf(carol);

        vm.prank(alice);
        uint128 moved = pair.moveLoanTick(params);

        assertLt(moved, collateral, "the loan handed an excess back");
        assertEq(token0.balanceOf(carol) - carolWallet, collateral - moved, "the recipient received the excess");
        assertEq(token0.balanceOf(alice), wallet, "the owner received nothing");
        _check("hand-back to a named recipient");
    }

    function test_moveLoanTick_delegatedHandBack_paysTheOwnerNotTheExecutor() public {
        (address signer, uint256 key) = makeAddrAndKey("signer");
        (LoanId id, uint128 collateral) = _openToken1Loan(signer, AMOUNT, 30);
        factory.setLiquidationPenaltyBps(600, _only());
        address executor = address(0xE1EC);
        uint256 signerWallet = token0.balanceOf(signer);
        Delegation memory delegation = _delegation(_moveAction(_params(id, _v().getLoan(id).tick + 1)), executor);
        bytes memory signature = _sign(key, delegation);

        vm.prank(executor);
        pair.executeFor(signer, delegation, signature);

        uint128 moved = _v().getLoan(id).collateral;
        assertLt(moved, collateral, "the loan handed an excess back");
        assertEq(token0.balanceOf(signer) - signerWallet, collateral - moved, "the unnamed recipient is the owner");
        assertEq(token0.balanceOf(executor), 0, "the executor is paid nothing");
    }

    function test_moveLoanTick_up_withAnExcess_entriesPaused_keepsItAndMoves() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick + 1;
        factory.setLiquidationPenaltyBps(600, _only());
        assertLt(_dryMove(id, dest), collateral, "precondition: unpaused, the move hands back an excess");
        factory.pause(Constants.PAUSE_MOVE_LOAN_DOWN, _only());

        _assertTheExcessStays(id, collateral, dest, "move down paused");
    }

    function test_moveLoanTick_up_withAnExcess_borrowsPaused_stillHandsItBack() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick + 1;
        factory.setLiquidationPenaltyBps(600, _only());
        factory.pause(Constants.PAUSE_BORROW_GROUP, _only());

        assertLt(_move(alice, id, dest), collateral, "only the move-down bit holds a hand-back back");
        _check("borrows paused");
    }

    function test_moveLoanTick_token0_belowARaisedMinimum_keepsTheExcessUpAndRevertsDown() public {
        (LoanId id, uint128 collateral) = _openToken0Loan(alice, AMOUNT, 30);
        int24 tick = _v().getLoan(id).tick;
        factory.setLiquidationPenaltyBps(600, _only());
        assertLt(_dryMove(id, tick + 1), collateral, "precondition: at the minimum, the move hands back an excess");
        factory.setMinTokenAmount(true, AMOUNT + 1, _only());

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
        pair.moveLoanTick(_params(id, tick - 5));

        uint256 wallet = token1.balanceOf(alice);
        assertEq(_move(alice, id, tick + 1), collateral, "the loan keeps what it holds");
        assertEq(token1.balanceOf(alice), wallet, "nothing is handed back");
        _check("token0 under a raised minimum");
    }

    function test_moveLoanTick_up_withAnExcess_belowARaisedMinimum_keepsItAndMoves() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick + 1;
        factory.setLiquidationPenaltyBps(600, _only());
        assertLt(_dryMove(id, dest), collateral, "precondition: at the minimum, the move hands back an excess");
        factory.setMinTokenAmount(false, AMOUNT + 1, _only());

        _assertTheExcessStays(id, collateral, dest, "under a raised minimum");
    }

    function test_moveLoanTick_up_withAnExcess_sideOverItsCap_keepsItAndMoves() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick + 1;
        factory.setLiquidationPenaltyBps(600, _only());
        assertLt(_dryMove(id, dest), collateral, "precondition: under its cap, the move hands back an excess");
        factory.setBorrowLimitBps(10, _only());
        assertGt(pair.ledger1().totalBorrowed, pair.committedSideCap(false), "precondition: the side is over its cap");

        _assertTheExcessStays(id, collateral, dest, "side over its cap");
    }

    function test_moveLoanTick_up_withAnExcess_belowTheBorrowCostFloor_keepsItAndMoves() public {
        factory.setFees(140_000, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, _only());
        factory.setTickBuffer(0, _only());
        uint128 amount = 90_000e18;
        int24 admitted;
        for (int16 offset = 1; offset <= 45; ++offset) {
            admitted = _token1BorrowParams(carol, amount, offset).loanParams.liquidationTick;
            if (_freshBorrowRefusal(false, admitted, amount) == bytes4(0)) break;
        }
        int24 dest = admitted - 1;
        assertEq(
            _freshBorrowRefusal(false, dest, amount),
            IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector,
            "precondition: the cost floor refuses a fresh borrow at the destination"
        );
        factory.setLiquidationPenaltyBps(2500, _only());
        LoanId id = _borrowToken1At(alice, dest - 1, amount);
        uint128 collateral = _v().getLoan(id).collateral;
        factory.setLiquidationPenaltyBps(DefaultPairConfig.LIQUIDATION_PENALTY_BPS, _only());
        uint256 snap = vm.snapshotState();
        factory.setFees(
            DefaultPairConfig.LP_SWAP_FEE_PIPS,
            DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS,
            DefaultPairConfig.BURN_FEE_PIPS,
            0,
            0,
            0,
            0,
            _only()
        );
        assertLt(_move(alice, id, dest), collateral, "precondition: at default fees the move hands back");
        vm.revertToState(snap);

        _assertTheExcessStays(id, collateral, dest, "under the cost floor");
    }

    function test_moveLoanTick_down_underTheUtilizationSurcharge_postsWhatACloseAndReopenPosts() public {
        _raiseToken1UtilizationUnderSurcharge(4000, 290_100);
        (LoanId id,) = _openToken1Loan(alice, 50_000e18, 100);
        int24 frontier = _strictTick1() + _v().getTickBuffer();
        assertGt(_v().getLoan(id).tick, frontier + 40, "precondition: every scanned tick is a move down");
        uint256 floored;
        uint256 admitted;
        for (int24 dest = frontier + 1; dest <= frontier + 40; ++dest) {
            (uint128 moved, bytes4 refusal) = _tryMoveTo(id, dest);
            assertEq(moved, _closeAndReopenAt(id, dest), "a move down posts what a close and reopen posts");
            if (refusal == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector) ++floored;
            if (moved != 0) ++admitted;
        }
        assertGt(floored, 0, "precondition: the cost floor refuses the nearest ticks");
        assertGt(admitted, 0, "precondition: the farther ticks are admitted");
    }

    function test_moveLoanTick_up_underTheUtilizationSurcharge_handsBackExactlyWhereACloseAndReopenIsAdmitted() public {
        _raiseToken1UtilizationUnderSurcharge(4000, 260_100);
        uint256 snap = vm.snapshotState();
        factory.setLiquidationPenaltyBps(3700, _only());
        int24 source = _strictTick1() + _v().getTickBuffer() + 1;
        while (_freshBorrowRefusal(false, source + 1, 50_000e18) != bytes4(0)) ++source;
        assertEq(
            _freshBorrowRefusal(false, source, 50_000e18),
            IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector,
            "precondition: the cost floor bounds a reopen right below the first destination"
        );
        vm.revertToState(snap);
        LoanId id = _borrowToken1At(alice, source, 50_000e18);
        uint128 held = _v().getLoan(id).collateral;
        factory.setLiquidationPenaltyBps(3700, _only());
        for (int24 dest = source + 1; dest <= source + 2; ++dest) {
            (uint128 moved,) = _tryMoveTo(id, dest);
            uint128 reopened = _closeAndReopenAt(id, dest);
            assertGt(reopened, 0, "precondition: a reopen is admitted at the destination");
            assertLt(reopened, held, "precondition: the loan holds an excess at the destination");
            assertEq(moved, reopened, "a move up hands back where a close and reopen is admitted");
        }
    }

    function _raiseToken1UtilizationUnderSurcharge(uint16 penaltyBps, uint24 lpFeePips) internal {
        factory.setTickBuffer(0, _only());
        factory.setLiquidationPenaltyBps(penaltyBps, _only());
        factory.setFees(lpFeePips, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, _only());
        factory.setUtilizationFee(99_900, 10_000, _only());
        token1.mint(address(this), 500_000e18);
        token1.approve(address(pair), type(uint256).max);
        pair.lendAssets(false, 500_000e18, address(0));
        for (int16 offset = 50; pair.ledger1().totalBorrowed < 1_250_000e18; offset += 3) {
            int24 tick = _token1BorrowParams(bob, 1, offset).loanParams.liquidationTick;
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, false);
            uint256 left = 1_250_000e18 - uint256(pair.ledger1().totalBorrowed);
            _borrowToken1At(bob, tick, uint128(_min(_min(onTick, inRange), left)));
        }
    }

    function _tryMoveTo(LoanId id, int24 dest) internal returns (uint128 collateral_, bytes4 refusal_) {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        MoveLoanTickParams memory lbMove2 = _params(id, dest);
        try pair.moveLoanTick(lbMove2, LoanBook.batchOf(address(pair), lbMove2.loanId)) returns (
            uint128 collateral, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            collateral_ = collateral;
        } catch (bytes memory err) {
            refusal_ = bytes4(err);
        }
        vm.revertToState(snap);
    }

    function _closeAndReopenAt(LoanId id, int24 dest) internal returns (uint128 collateral_) {
        uint128 amount = _v().getLoan(id).amount;
        uint256 snap = vm.snapshotState();
        _repayToken1InFull(alice, id);
        (bool ok, LoanId reopened) = _tryBorrowAt(false, alice, dest, amount);
        if (ok) collateral_ = _v().getLoan(reopened).collateral;
        vm.revertToState(snap);
    }

    function test_moveLoanTick_down_afterAPenaltyCut_releasesToTheCurrentPenalty() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick - 10;
        factory.setLiquidationPenaltyBps(600, _only());
        LoanId fresh = _borrowToken1At(bob, dest, AMOUNT);
        uint256 wallet = token0.balanceOf(alice);

        uint128 moved = _move(alice, id, dest);

        assertEq(moved, _v().getLoan(fresh).collateral, "the current penalty prices the destination");
        assertEq(token0.balanceOf(alice) - wallet, collateral - moved, "the owner received the rest");
        _check("down after a penalty cut");
    }

    function test_moveLoanTick_down_afterAPenaltyRaise_pullsTheNewCushion() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 30);
        int24 dest = _v().getLoan(id).tick - 1;
        factory.setLiquidationPenaltyBps(2500, _only());
        LoanId fresh = _borrowToken1At(bob, dest, AMOUNT);
        uint256 wallet = token0.balanceOf(alice);

        uint128 moved = _move(alice, id, dest);

        assertGt(moved, collateral, "a lower tick at a higher penalty can need more");
        assertEq(moved, _v().getLoan(fresh).collateral, "the current penalty prices the destination");
        assertEq(wallet - token0.balanceOf(alice), moved - collateral, "the owner paid the new cushion");
        _check("down after a penalty raise");
    }

    function test_moveLoanTick_afterAPartialRepay_pricesTheRemainingDebt() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        int24 dest = _v().getLoan(id).tick + 6;
        _repayToken1(alice, id, AMOUNT / 2);
        LoanId fresh = _borrowToken1At(bob, dest, AMOUNT / 2);

        assertEq(_move(alice, id, dest), _v().getLoan(fresh).collateral, "the remaining debt prices the destination");
        _check("after a partial repay");
    }

    function test_moveLoanTick_sourceDueAtTheCall_isLiquidatedByThePreambleFirst() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 1);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick + 60);
        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertTrue(_v().getIsLoanActive(id), "precondition: no call has settled the due tick yet");

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanLiquidated.selector);
        pair.moveLoanTick(params);
    }

    function test_moveLoanTick_down_seasoned_atTheFrontier_matchesAFreshBorrow() public {
        _hotRates(false);
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 60);
        vm.warp(vm.getBlockTimestamp() + 10 days);
        pair.updateState();
        assertGt(_v().getInterestMultiplier1(), (RAY * 11) / 10, "precondition: the multiplier left genesis");
        int24 frontier = _strictTick1() + _v().getTickBuffer();
        bytes4 refusal = _freshBorrowRefusal(false, frontier, AMOUNT);
        assertEq(refusal, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "precondition: the frontier refuses");
        assertEq(_freshBorrowRefusal(false, frontier + 1, AMOUNT), bytes4(0), "precondition: one tick past admits");

        vm.prank(alice);
        vm.expectRevert(refusal);
        pair.moveLoanTick(_params(id, frontier));

        _move(alice, id, frontier + 1);
        assertEq(_v().getLoan(id).tick, frontier + 1, "the seasoned loan takes the first tick a fresh borrow takes");
    }

    function test_moveLoanTick_token0_down_atTheFrontier_matchesAFreshBorrow() public {
        (LoanId id,) = _openToken0Loan(alice, AMOUNT, 30);
        int24 lowest = _lowestAdmitted(true, _v().getLoan(id).tick, AMOUNT);
        bytes4 refusal = _freshBorrowRefusal(true, lowest - 1, AMOUNT);
        assertEq(refusal, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "precondition: the strict tick refuses");

        vm.prank(alice);
        vm.expectRevert(refusal);
        pair.moveLoanTick(_params(id, lowest - 1));

        _move(alice, id, lowest);
        assertEq(_v().getLoan(id).tick, lowest, "the lowest tick a fresh token0 borrow takes admits the move");
        _check("token0 frontier");
    }

    function test_moveLoanTick_down_seasoned_theCostFloorPricesTheCurrentDebt() public {
        factory.setFees(140_000, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, _only());
        factory.setTickBuffer(0, _only());
        _hotRates(false);
        LoanId id =
            _borrowToken1At(alice, _token1BorrowParams(alice, 50_000e18, 45).loanParams.liquidationTick, 50_000e18);
        vm.warp(vm.getBlockTimestamp() + 10 days);
        pair.updateState();
        uint128 debt = uint128((uint256(_v().getLoan(id).scaledDebt) * _v().getInterestMultiplier1() + RAY - 1) / RAY);
        assertGt(debt, (_v().getLoan(id).amount * 11) / 10, "precondition: the debt outgrew the principal");
        (int24 refused, int24 admitted) =
            _costFloorFrontier(false, _token1BorrowParams(carol, debt, 0).loanParams.liquidationTick, debt);
        assertGt(_v().getLoan(id).tick, admitted, "precondition: the loan sits above the frontier");

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector);
        pair.moveLoanTick(_params(id, refused));

        _move(alice, id, admitted);
        assertEq(_v().getLoan(id).tick, admitted, "the tick a fresh borrow of the debt takes admits the move");
    }

    function _costFloorFrontier(bool isToken0, int24 base, uint128 amount)
        internal
        returns (int24 refused_, int24 admitted_)
    {
        (refused_, admitted_) = (type(int24).min, type(int24).min);
        for (int16 offset = 1; offset <= 60 && admitted_ == type(int24).min; ++offset) {
            bytes4 refusal = _freshBorrowRefusal(isToken0, base + offset, amount);
            if (refusal == bytes4(0)) admitted_ = base + offset;
            else if (refusal == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector) refused_ = base + offset;
        }
        assertTrue(refused_ != type(int24).min, "precondition: a fresh borrow of the debt is refused on a near tick");
        assertEq(admitted_, refused_ + 1, "precondition: and admitted on the next one");
    }

    function test_moveLoanTick_toAFullRange_revertsWithWhatTheRangeHasLeft() public {
        factory.setMaxBorrowPerTickAndRange(
            DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, _only()
        );
        int24 lower = _strictTick1() + _v().getTickBuffer() + 60;
        lower -= lower % 10;
        int24 dest = lower + 5;
        uint128 amount = _sizeForBoth(lower - 20, dest);
        LoanId id = _borrowToken1At(alice, lower - 20, amount);
        _fillTheRangeBut(lower, dest, amount / 2);
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(dest, false);
        assertGe(onTick, amount, "precondition: the destination tick itself has room");
        assertLt(inRange, amount, "precondition: its range does not");

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, false, dest, amount, inRange
            )
        );
        pair.moveLoanTick(_params(id, dest));
    }

    function _sizeForBoth(int24 source, int24 dest) internal view returns (uint128 amount_) {
        (uint256 onSource, uint256 sourceRange) = _v().getAvailableBorrow(source, false);
        (uint256 onDest, uint256 destRange) = _v().getAvailableBorrow(dest, false);
        amount_ = uint128(_min(_min(onSource, sourceRange), _min(onDest, destRange)) / 2);
    }

    function _fillTheRangeBut(int24 lower, int24 spared, uint256 left) internal {
        (, uint256 range) = _v().getAvailableBorrow(spared, false);
        uint256 filler = range - left;
        for (int24 t = lower; t < lower + 10 && filler != 0; ++t) {
            if (t == spared) continue;
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(t, false);
            uint256 take = _min(filler, _min(onTick, inRange));
            if (take < 1e18) continue;
            _borrowToken1At(bob, t, uint128(take));
            filler -= take;
        }
        assertEq(filler, 0, "precondition: the range filled on its other ticks");
    }

    function _lowestAdmitted(bool isToken0, int24 from, uint128 amount) internal returns (int24 lowest_) {
        lowest_ = from;
        while (_freshBorrowRefusal(isToken0, lowest_ - 1, amount) == bytes4(0)) {
            --lowest_;
        }
    }

    function test_moveLoanTick_token0_down_seasoned_atTheFrontier_matchesAFreshBorrow() public {
        _hotRates(true);
        (LoanId id,) = _openToken0Loan(alice, AMOUNT, 60);
        vm.warp(vm.getBlockTimestamp() + 10 days);
        pair.updateState();
        assertGt(_v().getInterestMultiplier0(), (RAY * 11) / 10, "precondition: the token0 multiplier left genesis");
        int24 lowest = _lowestAdmitted(true, _v().getLoan(id).tick, AMOUNT);
        bytes4 refusal = _freshBorrowRefusal(true, lowest - 1, AMOUNT);
        assertEq(refusal, IUniPoolPairCore.UniPoolPairInvalidTick.selector, "precondition: the strict tick refuses");

        vm.prank(alice);
        vm.expectRevert(refusal);
        pair.moveLoanTick(_params(id, lowest - 1));

        _move(alice, id, lowest);
        assertEq(_v().getLoan(id).tick, lowest, "the seasoned token0 loan takes the lowest tick a fresh borrow takes");
    }

    function test_moveLoanTick_token0_down_sideOverItsCap_revertsWhileUpStillWorks() public {
        (LoanId id,) = _openToken0Loan(alice, AMOUNT, 30);
        factory.setBorrowLimitBps(10, _only());
        assertGt(
            pair.ledger0().totalBorrowed, pair.committedSideCap(true), "precondition: the token0 side is over its cap"
        );
        assertLe(pair.ledger1().totalBorrowed, pair.committedSideCap(false), "precondition: the other side is not");
        int24 tick = _v().getLoan(id).tick;

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.moveLoanTick(_params(id, tick - 5));

        _move(alice, id, tick + 5);
        assertEq(_v().getLoan(id).tick, tick + 5, "adding margin is never refused by the side cap");
    }

    function test_moveLoanTick_token0_down_belowTheBorrowCostFloor_revertsAsAFreshBorrowWould() public {
        factory.setFees(140_000, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, _only());
        factory.setTickBuffer(0, _only());
        uint128 amount = 180_000e18;
        (int24 refused, int24 admitted) = _costFloorFrontier(true, _token0Base(), amount);
        LoanId id = _borrowToken0At(alice, admitted + 3, amount);

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector);
        pair.moveLoanTick(_params(id, refused));

        _move(alice, id, admitted);
        assertEq(_v().getLoan(id).tick, admitted, "the tick a fresh token0 borrow takes admits the move");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_moveLoanTick_up_afterUnlendingYield_handsBackTheYieldPastTheDestination() public {
        (LoanId id, uint128 posted) = _openToken1Loan(alice, AMOUNT, 30, true);
        _hotRates(true);
        int24 far = _token0Base() + 120;
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(far, true);
        _borrowToken0At(bob, far, uint128(_min(_min(onTick, inRange), 150_000e18)));
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        vm.prank(alice);
        pair.unlendCollateral(id);
        uint128 grown = _v().getLoan(id).collateral;
        assertGt(grown, (uint256(posted) * 102) / 100, "precondition: the yield exceeds what one more tick requires");
        int24 dest = _v().getLoan(id).tick + 1;
        uint256 snap = vm.snapshotState();
        _move(alice, id, dest + 40);
        uint128 need = _move(alice, id, dest);
        vm.revertToState(snap);
        uint256 wallet = token0.balanceOf(alice);

        uint128 moved = _move(alice, id, dest);

        assertEq(moved, need, "the destination prices the loan as it does from above");
        assertEq(token0.balanceOf(alice) - wallet, grown - moved, "the owner received the yield past the need");
        _check("up after unlending yield");
    }

    function test_moveLoanTick_up_throughTheBorrowCallback_pullsTheTopUpWithNoFee() public {
        (UniPoolPairMoveLoanTickPayer payer, LoanId id) = _payerLoan();
        uint128 collateral = _v().getLoan(id).collateral;
        uint256 held = token0.balanceOf(address(payer));

        uint128 moved = payer.move(_params(id, _v().getLoan(id).tick + 9));

        assertEq(payer.calls(), 2, "the move called back once");
        assertEq(payer.lastLoanFee(), 0, "with a zero loan fee");
        assertEq(held - token0.balanceOf(address(payer)), moved - collateral, "the callback paid the top-up");
        _check("callback top-up");
    }

    function test_moveLoanTick_up_aCallbackThatUnderpays_reverts() public {
        (UniPoolPairMoveLoanTickPayer payer, LoanId id) = _payerLoan();
        payer.setShortfall(1);
        MoveLoanTickParams memory params = _params(id, _v().getLoan(id).tick + 9);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        payer.move(params);
    }

    function _payerLoan() internal returns (UniPoolPairMoveLoanTickPayer payer_, LoanId loanId_) {
        payer_ = new UniPoolPairMoveLoanTickPayer(_v());
        token0.mint(address(payer_), 5_000_000e18);
        BorrowParams memory params = _token1BorrowParams(address(payer_), AMOUNT, 10);
        loanId_ = payer_.borrowOne(params);
    }

    function test_moveLoanTick_emptiedSourceAboveTheLowest_clearsItsBit() public {
        (LoanId lowest,) = _openToken1Loan(bob, AMOUNT, 10);
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 15);
        int24 source = _v().getLoan(id).tick;
        _move(alice, id, source + 10);

        _move(bob, lowest, source + 20);

        assertEq(_v().getLowestTick1(), source + 10, "the search from the emptied lowest skips the emptied source");
    }
}
