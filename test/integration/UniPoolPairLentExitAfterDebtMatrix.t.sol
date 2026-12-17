// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import {
    Act,
    ExitBook,
    LentExitAfterDebtActs,
    Outcome,
    Step,
    UniPoolPairLentExitAfterDebtDoorFixture,
    defaultCurve,
    extremeCurve,
    flatCurve,
    gammaKneeCurve,
    veryConcentratedCurve
} from "./UniPoolPairLentExitAfterDebtFixture.t.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

using LoanBook for IUniPoolPair;

abstract contract UniPoolPairLentExitAfterDebtMatrixTest is UniPoolPairLentExitAfterDebtDoorFixture {
    using LentExitAfterDebtActs for Act;

    function test_unlendShares_refusedAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.UNLEND_SHARES, false);
    }

    function test_unlendShares_sizedByGetMaxUnlendShares_agreesWithTheDoorOnEveryPath() public {
        _door(Act.UNLEND_SHARES, true);
    }

    function test_unlendAssets_refusedAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.UNLEND_ASSETS, false);
    }

    function test_unlendAssets_sizedByGetMaxUnlendAssets_agreesWithTheDoorOnEveryPath() public {
        _door(Act.UNLEND_ASSETS, true);
    }

    function test_redeem_refusedAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.REDEEM, false);
    }

    function test_redeem_sizedByMaxRedeem_agreesWithTheDoorOnEveryPath() public {
        _door(Act.REDEEM, true);
    }

    function test_withdraw_refusedAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.WITHDRAW, false);
    }

    function test_withdraw_sizedByMaxWithdraw_agreesWithTheDoorOnEveryPath() public {
        _door(Act.WITHDRAW, true);
    }

    function test_deallocate_refusedAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.DEALLOCATE, false);
    }

    function test_deallocate_sizedByDeliverableAssets_agreesWithTheDoorOnEveryPath() public {
        _door(Act.DEALLOCATE, true);
    }

    function test_unlendCollateral_refusedAfterItsTokensDebtOnEveryPath_unlendsOtherwise() public {
        _door(Act.UNLEND_COLLATERAL, false);
    }

    function test_executeFor_unlendCollateralsRefusedAfterItsTokensDebtOnEveryPath_unlendsOtherwise() public {
        _door(Act.UNLEND_COLLATERALS, false);
    }

    function test_cancelOrder_reHomesAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.CANCEL, false);
    }

    function test_cancelOrder_requiringCashRefusedAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.CANCEL_FOR_CASH, false);
    }

    function test_exitOrders_reHomesAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.EXIT_ORDERS, false);
    }

    function test_repay_fullReHomesTheLentCollateralAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.REPAY_FULL, false);
    }

    function test_repay_fullRequiringCashRefusedAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.REPAY_FULL_FOR_CASH, false);
    }

    function test_repay_partialReHomesTheReleasedSliceAfterItsTokensDebtOnEveryPath_paysOtherwise() public {
        _door(Act.REPAY_PARTIAL, false);
    }

    function test_swap_goesPastTheLentWallAfterItsTokensDebtOnEveryPath_fillsItOtherwise() public {
        _door(Act.SWAP, false);
    }

    function test_fillTick_fillsNothingOnTheLentWallAfterItsTokensDebtOnEveryPath_fillsItOtherwise() public {
        _door(Act.FILL_TICK, false);
    }

    function test_fillTicks_fillsNothingOnTheLentWallAfterItsTokensDebtOnEveryPath_fillsItOtherwise() public {
        _door(Act.FILL_TICKS, false);
    }

    function test_burn_refusedAfterEitherTokensDebtOnEveryPath_atEveryLendBorrowBps() public {
        _door(Act.BURN, false);
    }

    function test_routerLeverageOpen_fillsTheOtherTokensLentOrdersAndHoldsItsOwn() public {
        for (uint256 xi; xi < 2; ++xi) {
            bool x = xi == 0;
            for (uint256 b; b < 4; ++b) {
                uint16 bps = _bps(b);
                string memory at = string.concat("leverage open / ", _token(x), " / bps ", vm.toString(bps));
                uint256 snapshot = vm.snapshotState();
                _setLendBorrowBps(bps);
                bundler.run(_two(_step(Act.ROUTER_LEVERAGE, x, false, 0), _step(Act.CANCEL, x, false, 0)));
                Outcome memory open = bundler.outcome(0);
                Outcome memory cancel = bundler.outcome(1);
                assertTrue(open.ok, string.concat(at, ": the leverage opens"));
                assertGt(open.post.debt, open.pre.debt, string.concat(at, ": the loan is booked"));
                assertLt(
                    open.post.otherLentOrder,
                    open.pre.otherLentOrder,
                    string.concat(at, ": the swap fills the other token's lent orders")
                );
                assertTrue(cancel.ok, string.concat(at, ": the borrowed token's lent cancel goes through"));
                if (bps == 0) {
                    assertEq(cancel.post.cash - cancel.pre.cash, orderValue[x].value, string.concat(at, ": cash"));
                } else {
                    assertEq(cancel.post.cash, cancel.pre.cash, string.concat(at, ": no cash after the leverage"));
                    assertEq(
                        cancel.post.shares - cancel.pre.shares,
                        orderValue[x].shares,
                        string.concat(at, ": the order's shares are re-homed")
                    );
                }
                _check(at);
                vm.revertToStateAndDelete(snapshot);
            }
        }
    }

    function test_executeFor_marginFlowUnlendMoveLend_passesUnlessTheCollateralTokenWasBorrowedFirst() public {
        vm.skip(_pastBudget());
        for (uint256 xi; xi < 2; ++xi) {
            bool x = xi == 0;
            for (uint256 b; b < 4; ++b) {
                uint16 bps = _bps(b);
                string memory at = string.concat("margin flow / ", _token(x), " / bps ", vm.toString(bps));
                _setLendBorrowBps(bps);
                _marginFlow(x, at);
                _marginFlowInSteps(x, at);
                _marginFlowAfterABorrow(x, true, bps != 0, at);
                _marginFlowAfterABorrow(x, false, false, at);
                _marginFlowThenTheLoanTokensCancel(x, bps, at);
            }
        }
    }

    function test_executeFor_marginFlowPastTheLendBudget_refusedByTheBudgetUnlessTheGuardRefusesFirst() public {
        vm.skip(!_pastBudget());
        for (uint256 xi; xi < 2; ++xi) {
            bool x = xi == 0;
            for (uint256 b; b < 4; ++b) {
                uint16 bps = _bps(b);
                string memory at =
                    string.concat("margin flow past the budget / ", _token(x), " / bps ", vm.toString(bps));
                _setLendBorrowBps(bps);
                uint256 snapshot = vm.snapshotState();
                Step[] memory steps = new Step[](3);
                steps[0] = _step(Act.UNLEND_COLLATERAL, x, false, 0);
                steps[1] = _step(Act.MOVE_COLLATERAL_LOAN, x, false, 0);
                steps[2] = _step(Act.LEND_COLLATERAL, x, false, 0);
                bundler.run(steps);
                assertTrue(bundler.outcome(0).ok, string.concat(at, ": the unlend"));
                assertTrue(bundler.outcome(1).ok, string.concat(at, ": the move"));
                assertFalse(bundler.outcome(2).ok, string.concat(at, ": the lend"));
                assertEq(bundler.outcome(2).selector, IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector, at);
                _check(at);
                vm.revertToStateAndDelete(snapshot);
                _marginFlowPastTheBudget(x, Act.NONE, IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector, at);
                _marginFlowPastTheBudget(
                    x,
                    Act.BORROW,
                    bps == 0
                        ? IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                        : IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector,
                    at
                );
            }
        }
    }

    function _marginFlowPastTheBudget(bool x, Act before, bytes4 refusal, string memory at) internal {
        uint256 snapshot = vm.snapshotState();
        if (before == Act.NONE) bundler.run(_one(_step(Act.MARGIN_FLOW, x, false, 0)));
        else bundler.run(_two(_step(before, x, false, 0), _step(Act.MARGIN_FLOW, x, false, 0)));
        Outcome memory flow = bundler.outcome(before == Act.NONE ? 0 : 1);
        string memory where = string.concat(at, before == Act.NONE ? "" : " after a collateral-token borrow");
        assertFalse(flow.ok, where);
        assertEq(flow.selector, refusal, where);
        _check(where);
        vm.revertToStateAndDelete(snapshot);
    }

    function _marginFlow(bool x, string memory at) internal {
        uint256 snapshot = vm.snapshotState();
        ExitBook memory book = bundler.exitBook(x);
        bundler.run(_one(_step(Act.MARGIN_FLOW, x, false, 0)));
        assertTrue(bundler.outcome(0).ok, string.concat(at, ": unlend, move and lend in one executeFor"));
        book = bundler.exitBook(x);
        LoanInfo memory loan = _p().getLoan(book.collateralBatch, book.collateralLoan);
        assertTrue(loan.isLent, string.concat(at, ": the collateral is lent again"));
        assertEq(loan.tick, book.collateralMoveTick, string.concat(at, ": the loan moved"));
        _check(at);
        vm.revertToStateAndDelete(snapshot);
    }

    function _marginFlowInSteps(bool x, string memory at) internal {
        uint256 snapshot = vm.snapshotState();
        Step[] memory steps = new Step[](3);
        steps[0] = _step(Act.UNLEND_COLLATERAL, x, false, 0);
        steps[1] = _step(Act.MOVE_COLLATERAL_LOAN, x, false, 0);
        steps[2] = _step(Act.LEND_COLLATERAL, x, false, 0);
        bundler.run(steps);
        for (uint256 i; i < 3; ++i) {
            assertTrue(bundler.outcome(i).ok, string.concat(at, ": step ", vm.toString(i), " of the margin flow"));
        }
        _check(at);
        vm.revertToStateAndDelete(snapshot);
    }

    function _marginFlowAfterABorrow(bool x, bool ofTheCollateralToken, bool refused, string memory at) internal {
        uint256 snapshot = vm.snapshotState();
        bundler.run(
            _two(_step(Act.BORROW, ofTheCollateralToken ? x : !x, false, 0), _step(Act.MARGIN_FLOW, x, false, 0))
        );
        string memory where =
            string.concat(at, ofTheCollateralToken ? " after a collateral-token borrow" : " after a loan-token borrow");
        assertTrue(bundler.outcome(0).ok, string.concat(where, ": the borrow"));
        Outcome memory flow = bundler.outcome(1);
        assertEq(flow.ok, !refused, string.concat(where, ": the margin flow"));
        if (refused) {
            assertEq(flow.selector, IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector, where);
        }
        _check(where);
        vm.revertToStateAndDelete(snapshot);
    }

    function _marginFlowThenTheLoanTokensCancel(bool x, uint16 bps, string memory at) internal {
        uint256 snapshot = vm.snapshotState();
        bundler.run(_two(_step(Act.MARGIN_FLOW, x, false, 0), _step(Act.CANCEL, !x, false, 0)));
        string memory where = string.concat(at, ": the loan token's lent cancel after the flow's move");
        Outcome memory cancel = bundler.outcome(1);
        assertTrue(cancel.ok, where);
        if (bps == 0) {
            assertEq(cancel.post.cash - cancel.pre.cash, orderValue[!x].value, where);
        } else {
            assertEq(cancel.post.cash, cancel.pre.cash, where);
            assertEq(cancel.post.shares - cancel.pre.shares, orderValue[!x].shares, where);
        }
        _check(where);
        vm.revertToStateAndDelete(snapshot);
    }

    function _door(Act door, bool sized) internal {
        for (uint256 xi; xi < 2; ++xi) {
            bool x = xi == 0;
            for (uint256 b; b < 4; ++b) {
                uint16 bps = _bps(b);
                Outcome memory base = _cell(door, sized, x, Act.NONE, false, bps, _none());
                for (uint256 p = uint256(Act.BORROW); p <= uint256(Act.FLASH_BORROW); ++p) {
                    _cell(door, sized, x, Act(p), true, bps, base);
                    _cell(door, sized, x, Act(p), false, bps, base);
                }
            }
        }
    }

    function _cell(Act door, bool sized, bool x, Act path, bool same, uint16 bps, Outcome memory base)
        internal
        returns (Outcome memory o_)
    {
        string memory at = _label(door, sized, x, path, same, bps);
        uint256 snapshot = vm.snapshotState();
        _setLendBorrowBps(bps);
        bundler.run(_steps(door, sized, x, path, same));
        uint256 index = path == Act.NONE ? 0 : 1;
        assertEq(bundler.count(), index + 1, string.concat(at, ": every step ran"));
        if (path != Act.NONE) assertTrue(bundler.outcome(0).ok, string.concat(at, ": the debt is booked"));
        o_ = bundler.outcome(index);
        bool fenced = path != Act.NONE && same && bps != 0;
        bool closed = door == Act.BURN ? path != Act.NONE : fenced;
        _assertViews(o_, fenced, at);
        if (closed) _assertClosed(o_, sized, at);
        else _assertOpen(o_, sized, path == Act.NONE ? o_ : base, at);
        _check(at);
        if (closed) _assertNextTransaction(o_, sized, base, string.concat(at, " / next transaction"));
        vm.revertToStateAndDelete(snapshot);
    }

    function _assertViews(Outcome memory o, bool fenced, string memory at) internal pure {
        if (fenced) {
            assertEq(o.views.capacity, 0, string.concat(at, ": getLentExitCapacity"));
            assertEq(o.views.maxShares, 0, string.concat(at, ": getMaxUnlendShares"));
            assertEq(o.views.maxAssets, 0, string.concat(at, ": getMaxUnlendAssets"));
            assertEq(o.views.maxRedeem, 0, string.concat(at, ": maxRedeem"));
            assertEq(o.views.maxWithdraw, 0, string.concat(at, ": maxWithdraw"));
            assertEq(o.views.deliverable, 0, string.concat(at, ": deliverableAssets"));
        } else {
            assertGt(o.views.capacity, 0, string.concat(at, ": getLentExitCapacity"));
            assertGt(o.views.maxShares, 0, string.concat(at, ": getMaxUnlendShares"));
            assertGt(o.views.maxAssets, 0, string.concat(at, ": getMaxUnlendAssets"));
            assertEq(o.views.maxRedeem, o.views.maxShares, string.concat(at, ": maxRedeem"));
            assertEq(o.views.maxWithdraw, o.views.maxAssets, string.concat(at, ": maxWithdraw"));
            assertGt(o.views.deliverable, 0, string.concat(at, ": deliverableAssets"));
        }
    }

    function _assertClosed(Outcome memory o, bool sized, string memory at) internal view {
        Act d = o.act;
        if (d == Act.SWAP) {
            assertTrue(o.ok, string.concat(at, ": the swap goes on"));
            assertEq(o.post.lentOrder, o.pre.lentOrder, string.concat(at, ": no lent order fills"));
            _assertQuoted(o, at);
        } else if (d == Act.FILL_TICK || d == Act.FILL_TICKS) {
            assertFalse(o.ok, string.concat(at, ": the fill is refused"));
            assertEq(o.selector, IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, at);
        } else if (d == Act.DEALLOCATE && sized) {
            assertTrue(o.ok, string.concat(at, ": a zero deallocation goes through"));
            assertEq(o.post.cash, o.pre.cash, string.concat(at, ": nothing leaves"));
        } else if (d == Act.CANCEL || d == Act.EXIT_ORDERS) {
            assertTrue(o.ok, string.concat(at, ": the cancel goes through"));
            assertEq(o.out, 0, string.concat(at, ": the cancel pays no cash"));
            assertEq(o.post.cash, o.pre.cash, string.concat(at, ": no cash leaves"));
            assertEq(o.post.shares - o.pre.shares, orderValue[o.isToken0].shares, string.concat(at, ": shares"));
            assertEq(o.post.raw - o.pre.raw, orderValue[o.isToken0].principal, string.concat(at, ": principal"));
            assertEq(o.pre.lentOrder - o.post.lentOrder, orderValue[o.isToken0].principal, at);
        } else if (d == Act.REPAY_FULL || d == Act.REPAY_PARTIAL) {
            assertTrue(o.ok, string.concat(at, ": the repay goes through"));
            assertEq(o.post.cash, o.pre.cash, string.concat(at, ": the collateral pays no cash"));
            assertGt(o.pre.loanShares, o.post.loanShares, string.concat(at, ": the loan releases shares"));
            assertEq(o.post.shares - o.pre.shares, o.pre.loanShares - o.post.loanShares, string.concat(at, ": shares"));
            assertEq(o.post.raw - o.pre.raw, o.pre.lentCollat - o.post.lentCollat, string.concat(at, ": principal"));
            if (d == Act.REPAY_FULL) assertEq(o.post.loanShares, 0, string.concat(at, ": the whole collateral"));
        } else if (d == Act.BURN) {
            assertFalse(o.ok, string.concat(at, ": the burn is refused"));
            assertEq(o.selector, IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector, at);
        } else {
            assertFalse(o.ok, string.concat(at, ": the exit is refused"));
            assertEq(o.selector, IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector, at);
            assertEq(o.post.cash, o.pre.cash, string.concat(at, ": no cash leaves"));
            assertEq(o.post.shares, o.pre.shares, string.concat(at, ": the position stays"));
            assertEq(o.post.lentCollat, o.pre.lentCollat, string.concat(at, ": the lent collateral stays"));
            assertEq(o.post.lentOrder, o.pre.lentOrder, string.concat(at, ": the lent orders stay"));
        }
    }

    function _assertOpen(Outcome memory o, bool sized, Outcome memory base, string memory at) internal view {
        Act d = o.act;
        if (_pastBudget() && !sized && d >= Act.UNLEND_SHARES && d <= Act.REPAY_PARTIAL && o.ok) {
            assertEq(
                o.post.sideCap, o.pre.sideCap, string.concat(at, ": the exit takes lent principal past the budget")
            );
        }
        assertTrue(o.ok, string.concat(at, ": the door goes through, not ", vm.toString(abi.encodePacked(o.selector))));
        if (d == Act.SWAP) {
            assertLt(o.post.lentOrder, o.pre.lentOrder, string.concat(at, ": the lent orders fill"));
            _assertQuoted(o, at);
        } else if (d == Act.FILL_TICK || d == Act.FILL_TICKS) {
            assertLt(o.post.lentOrder, o.pre.lentOrder, string.concat(at, ": the lent orders fill"));
            assertEq(o.out, base.out, string.concat(at, ": the fill delivers what it does without debt"));
        } else if (d == Act.CANCEL || d == Act.CANCEL_FOR_CASH || d == Act.EXIT_ORDERS) {
            assertEq(o.post.cash - o.pre.cash, orderValue[o.isToken0].value, string.concat(at, ": the cash"));
            assertEq(o.post.shares, o.pre.shares, string.concat(at, ": nothing re-homed"));
            assertEq(o.pre.lentOrder - o.post.lentOrder, orderValue[o.isToken0].principal, at);
        } else if (d >= Act.REPAY_FULL && d <= Act.REPAY_PARTIAL) {
            assertGt(o.post.cash, o.pre.cash, string.concat(at, ": the collateral pays cash"));
            assertEq(o.post.cash - o.pre.cash, base.post.cash - base.pre.cash, string.concat(at, ": the cash"));
            assertEq(o.post.shares, o.pre.shares, string.concat(at, ": nothing re-homed"));
        } else if (d == Act.UNLEND_COLLATERAL || d == Act.UNLEND_COLLATERALS) {
            assertGt(o.pre.lentCollat, o.post.lentCollat, string.concat(at, ": the collateral leaves the lent bucket"));
            assertEq(o.pre.lentCollat - o.post.lentCollat, base.pre.lentCollat - base.post.lentCollat, at);
        } else if (d == Act.BURN) {
            assertGt(o.out, 0, string.concat(at, ": the burn pays"));
            assertEq(o.out, base.out, at);
        } else {
            _assertSupplyExitPaid(o, sized, base, at);
        }
    }

    function _assertSupplyExitPaid(Outcome memory o, bool sized, Outcome memory base, string memory at) internal pure {
        Act d = o.act;
        uint256 paid = o.post.cash - o.pre.cash;
        assertGt(paid, 0, string.concat(at, ": the exit pays"));
        if (d == Act.UNLEND_SHARES || d == Act.REDEEM) {
            assertEq(paid, o.out, string.concat(at, ": the door returns what it pays"));
            if (sized) {
                assertEq(o.pre.shares - o.post.shares, o.views.maxShares, string.concat(at, ": the quoted shares burn"));
            } else {
                assertEq(paid, base.post.cash - base.pre.cash, string.concat(at, ": what it pays without debt"));
            }
        } else {
            assertEq(paid, o.out, string.concat(at, ": the asked assets are paid exactly"));
            if (sized) {
                uint256 quoted = d == Act.DEALLOCATE ? o.views.deliverable : o.views.maxAssets;
                assertEq(paid, quoted, string.concat(at, ": the quoted assets are paid"));
            } else {
                assertEq(paid, base.post.cash - base.pre.cash, string.concat(at, ": what it pays without debt"));
            }
        }
    }

    function _assertNextTransaction(Outcome memory o, bool sized, Outcome memory base, string memory at) internal {
        Act d = o.act;
        bool x = o.isToken0;
        if (d == Act.CANCEL || d == Act.EXIT_ORDERS || d == Act.REPAY_FULL || d == Act.REPAY_PARTIAL) {
            uint128 rehomed = uint128(o.post.shares - o.pre.shares);
            bundler.run(_one(_step(Act.UNLEND_SHARES, x, false, rehomed)));
            Outcome memory next = bundler.outcome(0);
            assertTrue(next.ok, string.concat(at, ": the re-homed shares unlend"));
            uint256 owed =
                d == Act.CANCEL || d == Act.EXIT_ORDERS ? orderValue[x].value : base.post.cash - base.pre.cash;
            assertEq(next.post.cash - next.pre.cash, owed, string.concat(at, ": for the cash the exit owed"));
        } else if (d == Act.SWAP) {
            bundler.run(_one(_step(d, x, false, uint128(orderValue[x].principal))));
            Outcome memory next = bundler.outcome(0);
            _assertViews(next, false, at);
            _assertOpen(next, sized, base, at);
        } else if (d == Act.FILL_TICK || d == Act.FILL_TICKS) {
            bundler.run(_one(_step(d, x, sized, 0)));
            Outcome memory next = bundler.outcome(0);
            _assertViews(next, false, at);
            assertTrue(next.ok, string.concat(at, ": the fill goes through"));
            assertGt(next.out, 0, string.concat(at, ": the fill delivers"));
            assertLt(next.post.lentOrder, next.pre.lentOrder, string.concat(at, ": the lent orders fill"));
        } else {
            bundler.run(_one(_step(d, x, sized, 0)));
            Outcome memory next = bundler.outcome(0);
            _assertViews(next, false, at);
            _assertOpen(next, sized, base, at);
        }
        _check(at);
    }

    function _assertQuoted(Outcome memory o, string memory at) internal pure {
        uint256 received = o.post.cash - o.pre.cash;
        assertGt(received, 0, string.concat(at, ": the swap delivers"));
        assertEq(received, o.views.quote, string.concat(at, ": quoteAmountOut in the same transaction"));
        assertEq(received, o.views.quoterQuote, string.concat(at, ": the quoter in the same transaction"));
        assertEq(received, o.views.simulated, string.concat(at, ": simulateAmountOut in the same transaction"));
    }

    function _steps(Act door, bool sized, bool x, Act path, bool same) internal pure returns (Step[] memory steps_) {
        if (path == Act.NONE) return _one(_step(door, x, sized, 0));
        steps_ = _two(_step(path, same ? x : !x, false, 0), _step(door, x, sized, 0));
    }

    function _step(Act act, bool isToken0, bool sizedByView, uint128 amount) internal pure returns (Step memory step_) {
        step_ = Step({ act: act, isToken0: isToken0, sizedByView: sizedByView, amount: amount });
    }

    function _one(Step memory step) internal pure returns (Step[] memory steps_) {
        steps_ = new Step[](1);
        steps_[0] = step;
    }

    function _two(Step memory first, Step memory second) internal pure returns (Step[] memory steps_) {
        steps_ = new Step[](2);
        (steps_[0], steps_[1]) = (first, second);
    }

    function _none() internal pure returns (Outcome memory none_) { }

    function _bps(uint256 i) internal pure returns (uint16 bps_) {
        bps_ = [uint16(0), 5000, 9000, 10_000][i];
    }

    function _token(bool x) internal pure returns (string memory token_) {
        token_ = x ? "token0" : "token1";
    }

    function _label(Act door, bool sized, bool x, Act path, bool same, uint16 bps)
        internal
        pure
        returns (string memory label_)
    {
        label_ = string.concat(
            door.name(),
            sized ? " by view" : "",
            " / ",
            path.name(),
            path == Act.NONE ? "" : same ? " of the same token" : " of the other token",
            " / ",
            _token(x),
            " / bps ",
            vm.toString(bps)
        );
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitAfterDebtMatrixFlatCurveCurveModelTest is UniPoolPairLentExitAfterDebtMatrixTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = flatCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitAfterDebtMatrixDefaultCurveCurveModelTest is UniPoolPairLentExitAfterDebtMatrixTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitAfterDebtMatrixGammaKneeCurveCurveModelTest is UniPoolPairLentExitAfterDebtMatrixTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = gammaKneeCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitAfterDebtMatrixExtremeCurveCurveModelTest is UniPoolPairLentExitAfterDebtMatrixTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = extremeCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitAfterDebtMatrixVeryConcentratedCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtMatrixTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = veryConcentratedCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitAfterDebtMatrixPastBudgetDefaultCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtMatrixTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }

    function _pastBudget() internal pure override returns (bool pastBudget_) {
        pastBudget_ = true;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitAfterDebtMatrixPastBudgetExtremeCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtMatrixTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = extremeCurve();
    }

    function _pastBudget() internal pure override returns (bool pastBudget_) {
        pastBudget_ = true;
    }
}

/// forge-config: default.isolate = false
contract UniPoolPairLentExitAfterDebtFrontOrderTest is UniPoolPairSupplyExitDriver {
    function test_unlendCollateral_ofGrownCollateralAfterABorrowToTheSideCap_reverts() public {
        _setToken0BaseRate(20_000);
        (LoanId loanId,) = _openToken1Loan(borrower, 50_000e18, 40, true);
        _borrowToken0(indexer, 200_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        _ladderBorrowT0(lender2, 10_000);
        pair.updateState();
        IUniPoolPair p = IUniPoolPair(address(pair));
        LoanInfo memory loan = p.getLoan(loanId);
        uint256 grown = SupplyIndex._toUnderlying(loan.collateralShares, p.previewYieldAccumulator(false));
        assertGt(
            grown - (loan.collateral - loan.collateralWedge),
            pair.frontableCeilingOf(true),
            "the collateral's growth is past what the side can front"
        );

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        p.unlendCollateral(loanId, LoanBook.batchOf(address(pair), loanId));
        _check("unlendCollateral after a borrow to the side cap");
    }
}
