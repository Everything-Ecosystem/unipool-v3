// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairLentCollateralExitFixture } from "./UniPoolPairUnlendCollateralLiquidityRefusal.t.sol";

using LoanBook for IUniPoolPair;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairRepayRequireCashEnvelopeGridTest is UniPoolPairLentCollateralExitFixture {
    uint256 internal constant GRID = 16;

    struct Point {
        bool defaultReverted;
        bool defaultRehomed;
        bool requiredReverted;
        bytes4 requiredSel;
        bool unlendReverted;
        bytes4 unlendSel;
    }

    function test_repay_requireCash_gridOfEnvelopes_refusesExactlyWhereUnlendCollateralDoes() public {
        (LoanInfo memory loan, uint256 growth) = _agedLentCollateralLoan();
        _assertGrid(loan, growth);
    }

    function test_repay_requireCash_seasonedOptIn_gridOfEnvelopes_refusesExactlyWhereUnlendCollateralDoes() public {
        (LoanInfo memory loan, uint256 growth) = _seasonedAgedLentCollateralLoan();
        _assertGrid(loan, growth);
    }

    function test_repay_requireCash_pastTheCapWithCashPresent_refusesWithTheSameErrorAsUnlendCollateral() public {
        (LoanInfo memory loan,) = _agedLentCollateralLoan();
        _forcePastCap();
        token1.mint(address(pair), uint256(loan.collateral) * 4);

        Point memory p = _probe(loan);

        assertFalse(p.defaultReverted, "the default repay never reverts");
        assertTrue(p.defaultRehomed, "it re-homes past the cap");
        assertTrue(p.requiredReverted, "cash required past the cap refuses");
        assertEq(p.requiredSel, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "on the capacity gate");
        assertTrue(p.unlendReverted, "so does the opt-out");
        assertEq(p.unlendSel, p.requiredSel, "with the same error");
    }

    function test_repay_requireCash_pastTheCapAndShortOfCash_refusesOnTheSameFirstGateAsUnlendCollateral() public {
        (LoanInfo memory loan,) = _agedLentCollateralLoan();
        _forcePastCap();

        Point memory p = _probe(loan);

        assertFalse(p.defaultReverted, "the default repay never reverts");
        assertTrue(p.defaultRehomed, "it re-homes");
        assertTrue(p.requiredReverted, "cash required refuses");
        assertEq(
            p.requiredSel, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "the front admission runs first"
        );
        assertTrue(p.unlendReverted, "so does the opt-out");
        assertEq(p.unlendSel, p.requiredSel, "on the same first gate");
    }

    function _assertGrid(LoanInfo memory loan, uint256 growth) internal {
        uint256 aged = vm.snapshotState();
        uint256 firstAdmitted = _sweep(loan, aged, 0, growth, 0);
        assertGt(firstAdmitted, 0, "the grid reaches the refusal regime");
        assertLt(firstAdmitted, GRID, "the grid reaches the cash regime");
        _sweep(loan, aged, (growth * (firstAdmitted - 1)) / (GRID - 1), (growth * firstAdmitted) / (GRID - 1), GRID);
    }

    function _sweep(LoanInfo memory loan, uint256 aged, uint256 lo, uint256 hi, uint256 label)
        internal
        returns (uint256 firstAdmitted_)
    {
        firstAdmitted_ = GRID;
        for (uint256 i; i < GRID; ++i) {
            vm.revertToState(aged);
            _ladderToPostDebitEnvelope(loan, lo + ((hi - lo) * i) / (GRID - 1));
            Point memory p = _probe(loan);

            string memory at = string.concat(" at grid point ", vm.toString(label + i));
            assertFalse(p.defaultReverted, string.concat("the default repay never reverts", at));
            assertEq(p.requiredReverted, p.unlendReverted, string.concat("same verdict", at));
            assertEq(p.requiredSel, p.unlendSel, string.concat("same error", at));
            assertEq(p.defaultRehomed, p.requiredReverted, string.concat("the default re-homes exactly there", at));
            if (p.requiredReverted) {
                assertTrue(
                    p.requiredSel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                        || p.requiredSel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                    string.concat("a liquidity or capacity refusal", at)
                );
                assertEq(firstAdmitted_, GRID, string.concat("a wider envelope never refuses again", at));
            } else if (firstAdmitted_ == GRID) {
                firstAdmitted_ = i;
            }
        }
    }

    function _probe(LoanInfo memory loan) internal returns (Point memory p_) {
        uint256 laddered = vm.snapshotState();
        (p_.defaultReverted,) = _repay(loan, false);
        p_.defaultRehomed = _rehomedRaw() != 0;
        vm.revertToState(laddered);
        (p_.requiredReverted, p_.requiredSel) = _repay(loan, true);
        vm.revertToState(laddered);
        (p_.unlendReverted, p_.unlendSel) = _unlendCollateral();
        vm.revertToState(laddered);
    }

    function _seasonedAgedLentCollateralLoan() internal returns (LoanInfo memory loan, uint256 growth) {
        _openRegime();
        LoanId seasonId = this.extBorrowT1(25e18 + 7, 12);
        t1Loans.push(seasonId);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayLadder();
        assertGt(pair.ledger1().supplyIndex, RAY, "setup: the collateral index grew before the opt-in");
        _tryBorrowToken0(50e18 + 7, 8, true);
        loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        assertGt(
            loan.collateral - loan.collateralWedge,
            SupplyIndex._toUnderlying(loan.collateralShares, pair.ledger1().supplyIndex),
            "setup: the opt-in booked the shares' price above their image"
        );
        _ladderT1Toward((IUniPoolPair(address(pair)).getSideCap(false) * 70) / 100);
        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();
        growth = SupplyIndex._toUnderlying(loan.collateralShares, pair.ledger1().supplyIndex) + loan.collateralWedge
            - loan.collateral;
        assertGt(growth, 0, "setup: the lent collateral accrued yield");
    }

    function _forcePastCap() internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        for (uint16 bps = 8500; bps >= 600; bps -= 300) {
            vm.prank(factory.owner());
            try factory.setBorrowLimitBps(bps, ps) { } catch { }
            Ledger memory l = pair.ledger1();
            if (uint256(l.totalBorrowed) + l.frontedYield > IUniPoolPair(address(pair)).getSideCap(false)) return;
        }
        revert("setup: the collateral side never went past its cap");
    }
}
