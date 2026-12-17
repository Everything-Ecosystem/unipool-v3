// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    RepayParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS_TO_PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairMoveLoanTickFixture } from "./UniPoolPairMoveLoanTickFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairMoveLoanTickFuzzTest is UniPoolPairMoveLoanTickFixture {
    struct Book {
        LoanInfo loan;
        TickData source;
        TickData destination;
        uint256 totalBorrowed;
        uint256 scaledBorrow;
        uint256 loans0;
        uint256 loans1;
        uint256 collateralBalance;
        uint256 wallet;
        uint256 held;
    }

    struct Case {
        bool isToken0;
        uint128 amount;
        int16 offset;
        int16 delta;
        uint256 warp;
        bool neighbours;
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory ledger_) {
        ledger_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _collateralToken(bool isToken0) internal view returns (MockERC20 token_) {
        token_ = isToken0 ? token1 : token0;
    }

    function _book(LoanId id, int24 source, int24 dest) internal view returns (Book memory book_) {
        book_.loan = _v().getLoan(id);
        bool isToken0 = book_.loan.isToken0;
        book_.source = _tickData(isToken0, source);
        book_.destination = _tickData(isToken0, dest);
        book_.totalBorrowed = _ledger(isToken0).totalBorrowed;
        book_.scaledBorrow = _ledger(isToken0).scaledBorrow;
        (book_.loans0, book_.loans1) = LiveLoans.count(_v());
        book_.collateralBalance = _ledger(!isToken0).collateralBalance;
        book_.wallet = _collateralToken(isToken0).balanceOf(alice);
        book_.held = _collateralToken(isToken0).balanceOf(address(pair));
    }

    function _open(Case memory c) internal returns (LoanId id_, uint128 held_) {
        int24 tick = c.isToken0
            ? _token0Base() + c.offset
            : _token1BorrowParams(alice, c.amount, c.offset).loanParams.liquidationTick;
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, c.isToken0);
        uint256 capacity = onTick < inRange ? onTick : inRange;
        if (capacity < c.amount) c.amount = uint128(capacity / 2);
        vm.assume(c.amount >= 1e18);
        (id_, held_) =
            c.isToken0 ? _openToken0Loan(alice, c.amount, c.offset) : _openToken1Loan(alice, c.amount, c.offset);
    }

    function _ticks(int256 basisPointTicks) internal view returns (int16 ticks_) {
        uint256 tier = _tier();
        int256 scale = tier < 100 ? int256((100 + tier - 1) / tier) : int256(1);
        ticks_ = int16(basisPointTicks * scale);
    }

    function _bound(bool isToken0, uint128 amount, uint8 offset, int16 delta, uint16 warpHours, bool neighbours)
        internal
        view
        returns (Case memory c_)
    {
        c_.isToken0 = isToken0;
        c_.amount = uint128(bound(amount, 1e18, 40_000e18));
        c_.offset = _ticks(int256(bound(offset, 2, 60)));
        int256 ticks = bound(delta, -60, 60);
        c_.delta = _ticks(ticks == 0 ? int256(1) : ticks);
        c_.warp = bound(warpHours, 0, 24 * 15) * 1 hours;
        c_.neighbours = neighbours;
    }

    function _isAllowedRefusal(bytes4 selector, bool up) internal pure returns (bool allowed_) {
        allowed_ = selector == IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector
            || selector == IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector
            || (!up
                && (selector == IUniPoolPairCore.UniPoolPairInvalidTick.selector
                    || selector == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector
                    || selector == IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector));
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_moveLoanTick_keepsTheBookExact(
        bool isToken0,
        uint128 amount,
        uint8 offset,
        int16 delta,
        uint16 warpHours,
        bool neighbours
    ) public {
        Case memory c = _bound(isToken0, amount, offset, delta, warpHours, neighbours);
        (LoanId id,) = _open(c);
        int24 source = _v().getLoan(id).tick;
        int24 dest = source + c.delta;
        if (c.neighbours) {
            _tryBorrowAt(c.isToken0, bob, source, c.amount / 3 + 1e18);
            _tryBorrowAt(c.isToken0, bob, dest, c.amount / 5 + 1e18);
        }
        vm.warp(vm.getBlockTimestamp() + c.warp);
        pair.updateState();
        vm.assume(_v().getIsLoanActive(id));
        Book memory before = _book(id, source, dest);
        bool up = c.delta > 0;

        vm.prank(alice);
        MoveLoanTickParams memory lbMove1 = _params(id, dest);
        try pair.moveLoanTick(lbMove1, LoanBook.batchOf(address(pair), lbMove1.loanId)) returns (
            uint128 collateral, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            _assertMoved(before, _book(id, source, dest), id, dest, collateral);
        } catch (bytes memory err) {
            if (bytes4(err) == IUniPoolPairCore.UniPoolPairLoanLiquidated.selector) {
                pair.liquidate(100);
                assertFalse(_v().getIsLoanActive(id), "a move refused as liquidated is a loan the pool liquidates");
                return;
            }
            assertTrue(_isAllowedRefusal(bytes4(err), up), "a refusal is one of the typed gates");
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_moveLoanTick_atGenesis_postsWhatAFreshBorrowAtTheDestinationPosts(
        bool isToken0,
        uint128 amount,
        uint8 offset,
        int16 delta
    ) public {
        Case memory c = _bound(isToken0, amount, offset, delta, 0, false);
        (LoanId id,) = _open(c);
        int24 dest = _v().getLoan(id).tick + c.delta;

        uint256 snap = vm.snapshotState();
        (bool fresh, LoanId freshId) = _tryBorrowAt(c.isToken0, bob, dest, c.amount);
        uint128 freshCollateral = fresh ? _v().getLoan(freshId).collateral : 0;
        vm.revertToState(snap);

        vm.prank(alice);
        MoveLoanTickParams memory lbMove2 = _params(id, dest);
        try pair.moveLoanTick(lbMove2, LoanBook.batchOf(address(pair), lbMove2.loanId)) returns (
            uint128 collateral, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            if (fresh) assertEq(collateral, freshCollateral, "the same collateral as a fresh borrow");
        } catch (bytes memory err) {
            assertFalse(fresh, "a destination a fresh borrow takes never refuses the move");
            assertTrue(_isAllowedRefusal(bytes4(err), c.delta > 0), "a refusal at genesis is one of the typed gates");
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_moveLoanTick_up_handsBackAnExcessExactlyWhereACloseAndReopenIsAdmitted(
        bool isToken0,
        uint128 amount,
        uint8 offset,
        uint8 delta,
        uint16 penaltyBps,
        uint8 tickBuffer,
        bool raiseMinimum
    ) public {
        Case memory c = _bound(isToken0, amount, offset, 1, 0, false);
        (LoanId id, uint128 held) = _open(c);
        int24 dest = _v().getLoan(id).tick + _ticks(int256(bound(delta, 1, 9)));
        uint256 fees = uint256(DefaultPairConfig.LP_SWAP_FEE_PIPS) + DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
        factory.setLiquidationPenaltyBps(
            uint16(bound(penaltyBps, fees / BPS_TO_PIPS + 1, DefaultPairConfig.LIQUIDATION_PENALTY_BPS)), _only()
        );
        factory.setTickBuffer(int16(uint16(bound(tickBuffer, 0, 50))), _only());
        if (raiseMinimum) factory.setMinTokenAmount(c.isToken0, c.amount + 1, _only());
        (bool admitted, uint128 reopened) = _closeAndReopen(c.isToken0, id, dest, c.amount);

        vm.prank(alice);
        MoveLoanTickParams memory lbMove3 = _params(id, dest);
        try pair.moveLoanTick(lbMove3, LoanBook.batchOf(address(pair), lbMove3.loanId)) returns (
            uint128 collateral, bytes memory lbBatch3
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch3);
            if (admitted) {
                assertEq(collateral, reopened, "a destination a reopen takes prices the loan as the reopen");
            } else {
                assertGe(collateral, held, "a destination a reopen is refused hands nothing back");
            }
            _check("fuzzed up with an excess");
        } catch (bytes memory err) {
            assertFalse(admitted, "a destination a reopen takes never refuses the move");
            assertTrue(_isAllowedRefusal(bytes4(err), true), "a higher tick is refused only by capacity or the floor");
        }
    }

    function _closeAndReopen(bool isToken0, LoanId id, int24 dest, uint128 amount)
        internal
        returns (bool admitted_, uint128 collateral_)
    {
        uint256 snap = vm.snapshotState();
        MockERC20 borrowed = isToken0 ? token0 : token1;
        borrowed.mint(alice, 2 * uint256(amount));
        vm.startPrank(alice);
        borrowed.approve(address(pair), type(uint256).max);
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
        try pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: dest, maxCollateralIn: type(uint128).max
                }),
                owner: alice,
                to: alice,
                callbackData: ""
            })
        ) returns (
            LoanId, uint128 collateral, bytes memory lbBatch4
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
            (admitted_, collateral_) = (true, collateral);
        } catch (bytes memory err) {
            assertTrue(
                _isAllowedRefusal(bytes4(err), false)
                    || bytes4(err) == IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector,
                "a reopen is refused only by a typed gate"
            );
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_moveLoanTick_collateralAtATickIsPathIndependent(
        bool isToken0,
        uint128 amount,
        uint8 offset,
        int16 detour,
        uint16 warpHours
    ) public virtual {
        Case memory c = _bound(isToken0, amount, offset, detour, warpHours, false);
        (LoanId id,) = _open(c);
        int24 tick = _v().getLoan(id).tick;
        int24 first = tick + _ticks(30);
        uint128 atFirst;
        vm.prank(alice);
        MoveLoanTickParams memory lbMove5 = _params(id, first);
        try pair.moveLoanTick(lbMove5, LoanBook.batchOf(address(pair), lbMove5.loanId)) returns (
            uint128 collateral, bytes memory lbBatch5
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch5);
            atFirst = collateral;
        } catch (bytes memory err) {
            assertTrue(_isAllowedRefusal(bytes4(err), true), "a first move up is refused only by capacity or the floor");
            return;
        }
        vm.warp(vm.getBlockTimestamp() + c.warp);
        vm.prank(alice);
        MoveLoanTickParams memory lbMove6 = _params(id, first + c.delta);
        try pair.moveLoanTick(lbMove6, LoanBook.batchOf(address(pair), lbMove6.loanId)) returns (
            uint128, bytes memory lbBatch6
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch6);
        } catch (bytes memory err) {
            assertTrue(
                bytes4(err) == IUniPoolPairCore.UniPoolPairLoanLiquidated.selector
                    || _isAllowedRefusal(bytes4(err), c.delta > 0),
                "a detour is refused only as liquidated or by a typed gate"
            );
        }
        vm.warp(vm.getBlockTimestamp() + c.warp);
        pair.updateState();
        vm.assume(_v().getIsLoanActive(id) && _v().getLoan(id).tick != first);

        assertEq(_move(alice, id, first), atFirst, "a tick prices the loan the same whatever the path to it");
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_moveLoanTick_roundTripAtGenesisRestoresTheBook(
        bool isToken0,
        uint128 amount,
        uint8 offset,
        int16 delta
    ) public {
        Case memory c = _bound(isToken0, amount, offset, delta, 0, false);
        if (c.delta < 0) c.delta = -c.delta;
        (LoanId id,) = _open(c);
        int24 source = _v().getLoan(id).tick;
        Book memory before = _book(id, source, source + c.delta);

        vm.prank(alice);
        MoveLoanTickParams memory lbMove7 = _params(id, source + c.delta);
        try pair.moveLoanTick(lbMove7, LoanBook.batchOf(address(pair), lbMove7.loanId)) returns (
            uint128, bytes memory lbBatch7
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch7);
            _move(alice, id, source);
        } catch (bytes memory err) {
            assertTrue(
                _isAllowedRefusal(bytes4(err), true), "a move up at genesis is refused only by capacity or the floor"
            );
            return;
        }

        Book memory afterRoundTrip = _book(id, source, source + c.delta);
        assertEq(afterRoundTrip.loan.collateral, before.loan.collateral, "the loan posts what it posted");
        assertEq(afterRoundTrip.wallet, before.wallet, "the owner's wallet is back");
        assertEq(afterRoundTrip.held, before.held, "the pair's balance is back");
        assertEq(afterRoundTrip.collateralBalance, before.collateralBalance, "the escrow is back");
        _assertTickEq(afterRoundTrip.source, before.source, "source");
        _assertTickEq(afterRoundTrip.destination, before.destination, "detour");
        _check("round trip");
    }

    function _assertMoved(Book memory before, Book memory moved, LoanId id, int24 dest, uint128 collateral) internal {
        LoanInfo memory loan = moved.loan;
        _assertSameLoan(before.loan, loan);
        assertEq(loan.tick, dest, "the loan sits on the destination");
        assertEq(loan.tickVersion, _v().getTickVersion(dest, loan.isToken0), "at its current version");
        assertEq(loan.collateral, collateral, "the returned collateral is the loan's");
        assertApproxEqRel(collateral, _coverage(id), 1e4, "(1 + penalty) x debt at the trigger price");
        assertEq(moved.totalBorrowed, before.totalBorrowed, "principal ledger");
        assertEq(moved.scaledBorrow, before.scaledBorrow, "scaled debt ledger");
        assertEq(moved.loans0, before.loans0, "token0 loan count");
        assertEq(moved.loans1, before.loans1, "token1 loan count");
        assertEq(moved.source.loans + 1, before.source.loans, "source count");
        assertEq(moved.source.amount + loan.amount, before.source.amount, "source principal");
        assertEq(moved.source.collateral + before.loan.collateral, before.source.collateral, "source collateral");
        assertEq(moved.source.scaledDebt + loan.scaledDebt, before.source.scaledDebt, "source scaled debt");
        assertEq(moved.destination.loans, before.destination.loans + 1, "destination count");
        assertEq(moved.destination.amount, before.destination.amount + loan.amount, "destination principal");
        assertEq(moved.destination.collateral, before.destination.collateral + collateral, "destination collateral");
        assertEq(moved.destination.scaledDebt, before.destination.scaledDebt + loan.scaledDebt, "destination debt");
        int256 escrowDelta = int256(moved.collateralBalance) - int256(before.collateralBalance);
        int256 loanDelta = int256(uint256(collateral)) - int256(uint256(before.loan.collateral));
        assertEq(escrowDelta, loanDelta, "the escrow moved by the loan's difference");
        assertEq(int256(moved.held) - int256(before.held), loanDelta, "the pair's balance moved by it");
        assertEq(int256(before.wallet) - int256(moved.wallet), loanDelta, "the owner's wallet moved by it");
        assertLe(int256(loan.isToken0 ? _v().getLowestTick0() : _v().getLowestTick1()), int256(dest), "lowest <= loan");
        _check("fuzzed move");
    }

    function _assertTickEq(TickData memory a, TickData memory b, string memory label) internal pure {
        assertEq(a.loans, b.loans, string.concat(label, " count"));
        assertEq(a.amount, b.amount, string.concat(label, " principal"));
        assertEq(a.collateral, b.collateral, string.concat(label, " collateral"));
        assertEq(a.scaledDebt, b.scaledDebt, string.concat(label, " scaled debt"));
        assertEq(a.lentCollateral, b.lentCollateral, string.concat(label, " lent"));
        assertEq(a.collateralShares, b.collateralShares, string.concat(label, " shares"));
    }
}
