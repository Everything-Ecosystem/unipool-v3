// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { BorrowParams, LoanId, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairRepayCallback } from "../../src/interfaces/IUniPoolPairRepayCallback.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";
import { GasBenchGrids } from "./fixtures/GasBenchGrids.sol";

using LoanBook for IUniPoolPair;

contract GasBenchRepayPayer is IUniPoolPairRepayCallback {
    bool internal callback;

    function prepare(MockERC20Flex token, address spender) external {
        token.approve(spender, type(uint256).max);
    }

    function borrow(IUniPoolPair pair, BorrowParams calldata params) external returns (LoanId loanId_) {
        (loanId_,) = pair.borrowTracked(params);
    }

    function repay(IUniPoolPair pair, RepayParams calldata params, bytes calldata batch, bool viaCallback)
        external
        returns (bytes memory batch_)
    {
        callback = viaCallback;
        (,, batch_) = pair.repay(params, batch);
    }

    function uniPoolPairRepayCallback(IERC20 token, uint256 amount, address to, bytes calldata) external {
        token.transfer(to, amount);
    }

    function supportsInterface(bytes4 id) external view returns (bool) {
        return callback && (id == type(IERC165).interfaceId || id == type(IUniPoolPairRepayCallback).interfaceId);
    }
}

contract RepayGasBenchTest is GasBenchFixture {
    uint128 internal constant LOAN = 1000e18;

    function _openOutlivingLoan(State state) internal returns (LoanId loanId_) {
        uint256 fresh = vm.snapshotState();
        loanId_ = _openLoanUpTo(borrower, true, LOAN, 80);
        _enterState(state);
        if (LoanId.unwrap(loanId_) != 0 && !_liquidatedByTheBacklog(loanId_)) return loanId_;
        vm.revertToState(fresh);
        loanId_ = _openLoanUpTo(borrower, true, LOAN, int16(_ticksLike(80)));
        _enterState(state);
        if (LoanId.unwrap(loanId_) != 0 && _liquidatedByTheBacklog(loanId_)) loanId_ = LoanId.wrap(0);
    }

    function _fullOrPartial(State state) internal {
        LoanId loanId = _openOutlivingLoan(state);
        if (LoanId.unwrap(loanId) == 0) {
            string memory reason = "no token0 loan in the curve's range outlives this state";
            _recordSkip("REPAY-01", "full", reason);
            _recordSkip("REPAY-01", "half", reason);
            return;
        }
        uint256 root = vm.snapshotState();
        uint128 debt = pair.getLoan(loanId).amount;
        _measureRepay("REPAY-01", "full", loanId, debt, false);
        assertEq(OwnedLoans.ids(pair, borrower).length, 0, "REPAY-01: the loan is closed");
        vm.revertToState(root);
        _measureRepay("REPAY-01", "half", loanId, debt / 2, false);
    }

    function test_gas_repay_fullOrPartial_empty() public {
        _fullOrPartial(State.Empty);
    }

    function test_gas_repay_fullOrPartial_loans() public {
        _fullOrPartial(State.Loans);
    }

    function test_gas_repay_fullOrPartial_due() public {
        _fullOrPartial(State.Due);
    }

    function test_gas_repay_fullOrPartial_seasoned() public {
        _fullOrPartial(State.Seasoned);
    }

    function test_gas_repay_fullOrPartial_moved() public {
        _fullOrPartial(State.Moved);
    }

    function test_gas_repay_afterThirtyDaysOfInterest_loans() public {
        _onReferenceOnly();
        LoanId loanId = _openLoan(borrower, true, LOAN, 20);
        _enterState(State.Loans);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        stateName = "loans+30d";
        _measureRepay("REPAY-02", "full", loanId, pair.getLoan(loanId).amount, false);
        assertEq(OwnedLoans.ids(pair, borrower).length, 0, "REPAY-02: the loan is closed");
    }

    function _lentLoan() internal returns (LoanId loanId_) {
        loanId_ = _openLoan(borrower, false, LOAN, 40);
        vm.prank(borrower);
        pair.lendCollateral(loanId_);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_repay_requireCash_loans() public {
        LoanId loanId = _lentLoan();
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        uint128 debt = pair.getLoan(loanId).amount;
        _measureRepay("REPAY-03", "lent loan, full, requireCash", loanId, debt, true);
        vm.revertToState(root);
        _measureRepay("REPAY-03", "lent loan, full, shares allowed", loanId, debt, false);
    }

    function test_gas_repay_throughTheRepayCallback_loans() public {
        _onReferenceOnly();
        GasBenchRepayPayer payer = new GasBenchRepayPayer();
        token0.mint(address(payer), ACTOR_BALANCE);
        token1.mint(address(payer), ACTOR_BALANCE);
        payer.prepare(token0, address(pair));
        payer.prepare(token1, address(pair));
        LoanId loanId = payer.borrow(pair, _borrowParams(address(payer), true, LOAN, _liquidationTick(true, 20)));
        _enterState(State.Loans);
        RepayParams memory params = _repayParams(loanId, pair.getLoan(loanId).amount, false);
        bytes memory batch = _batchOf(loanId);
        uint256 root = vm.snapshotState();
        _recordCall(
            "REPAY-04",
            "full, debt paid in the callback",
            address(payer),
            abi.encodeCall(GasBenchRepayPayer.repay, (pair, params, batch, true))
        );
        vm.revertToState(root);
        _recordCall(
            "REPAY-04",
            "full, transferFrom",
            address(payer),
            abi.encodeCall(GasBenchRepayPayer.repay, (pair, params, batch, false))
        );
    }

    function _toTheSideCap() internal {
        (uint128 min0,) = pair.getMinTokenAmounts();
        for (uint256 j; j < 160 && pair.getTotalBorrowed0() < pair.getSideCap(true); ++j) {
            int24 tick = _liquidationTick(true, int16(int256(30 + j)));
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, true);
            uint256 room = onTick < inRange ? onTick : inRange;
            uint256 gap = pair.getSideCap(true) - pair.getTotalBorrowed0();
            if (gap < min0) break;
            if (room > gap) room = gap;
            if (room < 2e6 || room < min0) continue;
            vm.prank(seeder);
            pair.borrowTracked(_borrowParams(seeder, true, uint128(room), tick));
        }
        if (pair.getSideCap(true) - pair.getTotalBorrowed0() >= min0) _moveSideCapTo(pair.getTotalBorrowed0(), true);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_repay_lentLoan_loans() public {
        LoanId loanId = _lentLoan();
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        uint128 debt = pair.getLoan(loanId).amount;
        _measureRepay("REPAY-05", "lent loan, 3/5", loanId, debt * 3 / 5, false);
        vm.revertToState(root);
        _measureRepay("REPAY-05", "lent loan, full cash close", loanId, debt, false);
        vm.revertToState(root);
        _toTheSideCap();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _measureRepay("REPAY-05", "lent loan, re-homed close", loanId, debt, false);
        (uint128 raw,,) = pair.getSupplyPosition(borrower, true);
        assertGt(raw, 0, "REPAY-05: the close re-homed the collateral");
    }
}

contract RepayGasBenchGridsTest is GasBenchGrids {
    uint128 internal constant LOAN = 1000e18;

    function _gridRepay() internal {
        string memory full = _at(string.concat("full, ", CURVE_LOAN_AT));
        (LoanParams[] memory loans, bool fits) = _sizedLoans(true, 1, LOAN, CURVE_LOAN_OFFSET);
        if (!fits) {
            _recordSkip("REPAY-01", full, "no borrow room for a loan of the minimum size");
            return;
        }
        LoanId loanId = _openLoan(borrower, true, loans[0].amountOut, CURVE_LOAN_OFFSET);
        _measureRepay("REPAY-01", full, loanId, pair.getLoan(loanId).amount, false);
        assertEq(OwnedLoans.ids(pair, borrower).length, 0, "REPAY-01: the loan is closed");
    }

    function test_gas_repay_onTheDefaultCurveOnTheFinestGrid_empty() public {
        _onEveryCurveOf(_theDefaultCurve(), FINEST_TIER, _gridRepay);
    }

    function test_gas_repay_onTheDefaultCurveOnTheOneBpGrid_empty() public {
        _onEveryCurveOf(_theDefaultCurve(), BASIS_POINT_TIER, _gridRepay);
    }

    function test_gas_repay_onTheDefaultCurveOnTheFiveBpGrid_empty() public {
        _onEveryCurveOf(_theDefaultCurve(), FIVE_BASIS_POINTS_TIER, _gridRepay);
    }

    function test_gas_repay_onTheDefaultCurveOnTheTenBpGrid_empty() public {
        _onEveryCurveOf(_theDefaultCurve(), TEN_BASIS_POINTS_TIER, _gridRepay);
    }

    function test_gas_repay_onTheDefaultCurveOnTheThirtyBpGrid_empty() public {
        _onEveryCurveOf(_theDefaultCurve(), THIRTY_BASIS_POINTS_TIER, _gridRepay);
    }
}
