// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult, LoanId, ProjectedSide } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { CUT_FRACTION_SCALE } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairSurplusHelpers } from "./UniPoolPairSurplusSkim.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairInterestCutCarryTest is UniPoolPairSurplusHelpers {
    function _openLentBook(uint256 pick, uint24 feePips, uint128 amount) internal returns (LoanId id_) {
        _open(_config(pick));
        _fivePercent(true, feePips);
        _season(true);
        _lend(alice, true, uint128(_ledger(true).pricingReserve / 12 + 13));
        id_ = _borrowAt(true, amount, 100);
    }

    function _assertProjectionMatchesTheAccrual(bool isToken0) internal {
        ProjectedSide memory p = pair.projectedSide(isToken0);
        _accrue(isToken0, 0);
        Ledger memory l = _ledger(isToken0);
        assertEq(p.interestCutFraction, l.interestCutFraction, "the projected carry is the accrued carry");
        assertEq(p.unrealizedInterestCut, l.unrealizedInterestCut, "the projected cut is the accrued cut");
        assertEq(p.interestMultiplier, l.interestMultiplier, "the projected multiplier is the accrued one");
        assertEq(p.scaledBorrow, l.scaledBorrow, "the projected scaled debt is the accrued one");
    }

    function test_projectSide_theCarryAndTheCutMatchEveryAccrualTheyPreview() public {
        _openLentBook(1, 150_000, 1000e6 + 1);
        uint256 cutBefore = _ledger(true).unrealizedInterestCut;
        uint256 crossings;
        for (uint256 i; i < 40; ++i) {
            uint256 carryBefore = _ledger(true).interestCutFraction;
            vm.warp(vm.getBlockTimestamp() + 1 + i % 3);
            _assertProjectionMatchesTheAccrual(true);
            if (_ledger(true).interestCutFraction < carryBefore) ++crossings;
        }
        assertGt(crossings, 5, "setup: the carry completed whole units during the run");
        assertGt(_ledger(true).unrealizedInterestCut, cutBefore, "setup: the completed units were booked");
    }

    function test_projectSide_theResetWindowProjectsTheCarryWrittenOff() public {
        LoanId id = _openLentBook(1, 150_000, 1000e6 + 1);
        for (uint256 i; i < 60; ++i) {
            _accrue(true, 1);
        }
        _repayEveryLoan();
        assertGt(_ledger(true).interestCutFraction, 0, "setup: the repaid book left a carried fraction");
        assertFalse(ipair.getIsLoanActive(id), "setup: the loan is closed");
        vm.warp(vm.getBlockTimestamp() + 1);
        _assertProjectionMatchesTheAccrual(true);
        assertEq(_ledger(true).interestCutFraction, 0, "the reset writes the carried fraction off");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_skimSurplus_afterAWindDownTakesOnlyTheOwnerlessDust() public {
        _openLentBook(1, 150_000, 1000e6 + 1);
        for (uint256 i; i < 600; ++i) {
            _accrue(true, 1);
        }
        assertGt(_fee(true), 50, "setup: the protocol booked its share at one-second cadence");
        _repayEveryLoan();
        _unlendAll(alice, true);
        _accrue(true, 1);
        assertEq(_ledger(true).interestCutFraction, 0, "setup: the reset wrote the carry off");

        uint256 skimmed = _skim(true, type(uint256).max);

        assertLe(skimmed, _dust(602, _book(true).tss) + 4, "the skim takes only the rounding dust");
        uint256 realized = ipair.getRealizedFeeReserve(true);
        assertEq(realized, _fee(true), "setup: the repaid cut is realized whole");
        ipair.distributeProtocolFees();
        assertEq(_fee(true), 0, "the protocol is paid its whole booked share after the skim");
        _assertNotShort();
        _burn(lp, _lpBalance(lp));
        _assertNotShort();
        assertGe(_ownerless(true), -1, "the wind-down leaves the side short of nothing it owes");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_skimSurplus_whileACarryIsLiveLeavesTheProtocolItsCompletedUnits() public {
        _openLentBook(1, 150_000, 1000e6 + 1);
        for (uint256 i; i < 37; ++i) {
            _accrue(true, 1);
        }
        assertGt(_ledger(true).interestCutFraction, 0, "setup: a carried fraction is live");
        _skim(true, type(uint256).max);
        uint256 feeAtSkim = _fee(true);

        for (uint256 i; i < 600; ++i) {
            _accrue(true, 1);
        }
        assertGt(_fee(true), feeAtSkim, "the carry kept completing whole units after the skim");
        _repayEveryLoan();
        ipair.distributeProtocolFees();
        _assertNotShort();
        _unlendAll(alice, true);
        _burn(lp, _lpBalance(lp));
        _assertNotShort();
        assertGe(_ownerless(true), -1, "every claim, the protocol's completed units included, was paid");
    }

    function test_liquidation_atTheFeeCapChargesTheJuniorOnlyTheInterestTheIndexCredited() public {
        _open(_config(1));
        _rates(true, 900_000, 100_000, 0, 0);
        _lend(senior, true, 1_000_000e6 + 17);
        Book memory start = _book(true);
        int256 uncreditedStart = _uncredited(true);
        _borrowAt(true, 5e6 + 3, 300);
        _accrue(true, 1 days + 7);
        _borrowAt(true, 5e6 + 1, 10);
        for (uint256 i; i < 600; ++i) {
            _accrue(true, 1);
        }
        for (uint256 i; i < 30; ++i) {
            (uint256 previewed,) = ipair.previewReserves();
            if (previewed != _ledger(true).pricingReserve) break;
            _accrue(true, 1 days);
        }
        Book memory pre = _book(true);
        uint256 credited = SupplyIndex._toUnderlying(pre.tss, pre.supplyIndex)
            - SupplyIndex._toUnderlying(start.tss, start.supplyIndex);
        uint256 juniorBefore = _lpBasis(true);

        LiquidationResult memory res = ipair.liquidate(type(uint256).max);

        _assertBacked(true);
        assertEq(res.liquidatedTicks0, 1, "the near loan is liquidated");
        assertGt(_ledger(true).totalBorrowed, 0, "the far loan survives");
        uint256 charged = juniorBefore - _lpBasis(true) - res.totalAmount0;
        assertApproxEqAbs(
            charged + _receivable(true), credited, 6, "the junior pays the dead interest the index credited, no more"
        );
        assertLe(_uncredited(true) - uncreditedStart, 6, "the pass leaves no uncredited value behind");
        assertLt(_ledger(true).interestCutFraction, CUT_FRACTION_SCALE, "the carry stays under a unit");
    }
}
