// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { InterestParams, LiquidationResult, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairAccrualTest is UniPoolPairAvailabilityFixture {
    function testFuzz_previewInterestMultiplier_zeroDebtSide_matchesCanonicalCalc(uint32 warpSecs) public {
        warpSecs = uint32(bound(warpSecs, 0, 400 days));
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        _assertParity(false);
    }

    function testFuzz_previewInterestMultiplier_liveDebtSide_matchesCanonicalCalc(uint32 borrowWarp, uint32 previewWarp)
        public
    {
        _tryBorrowToken0(8e18, 8);
        vm.warp(vm.getBlockTimestamp() + bound(borrowWarp, 1, 400 days));
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + bound(previewWarp, 0, 400 days));
        _assertParity(true);
    }

    function test_previewInterestMultiplier_sameBlock_zeroDebtSide_matchesCanonicalCalc() public view {
        _assertParity(false);
    }

    function test_previewInterestMultiplier_sameBlockAfterAccrual_liveDebtSide_matchesCanonicalCalc() public {
        _tryBorrowToken0(8e18, 8);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        assertGt(IUniPoolPair(address(pair)).getInterestMultiplier0(), RAY, "the multiplier must have moved");
        _assertParity(true);
    }

    function _assertParity(bool isToken0) internal view {
        IUniPoolPair p = IUniPoolPair(address(pair));
        uint256 timestamp = vm.getBlockTimestamp();
        uint256 elapsed = timestamp - p.getLastUpdateTimestamp();

        uint256 totalBorrowed = isToken0 ? p.getTotalBorrowed0() : p.getTotalBorrowed1();
        uint256 interestMultiplier = isToken0 ? p.getInterestMultiplier0() : p.getInterestMultiplier1();
        uint256 sideCap = p.getSideCap(isToken0);
        int128 frontedYield = p.getFrontedYield(isToken0);
        uint256 posFront = frontedYield > 0 ? uint256(uint128(frontedYield)) : 0;
        (InterestParams memory params0, InterestParams memory params1) = p.getInterestParams();
        InterestParams memory params = isToken0 ? params0 : params1;

        uint256 expected = State._calcInterestMultiplier(
            elapsed, uint128(totalBorrowed), totalBorrowed + posFront, sideCap, params, interestMultiplier
        );
        uint256 actual = isToken0 ? p.previewInterestMultiplier0(timestamp) : p.previewInterestMultiplier1(timestamp);
        assertEq(actual, expected, "previewInterestMultiplier must match the canonical calc");
    }

    /// @notice The permissionless accrual-brick: accrual-only advancement (`updateState()` never liquidates) compounds
    /// the interest multiplier, and three downstream consumers have finite domains. A hard revert in any of them would
    /// brick every entry point whose preamble runs accrual + `liquidateUntilStable`:
    ///  - the uint128 protocol-fee pot (`_accrueSupplyIndex`'s checked `toUint128` on an unbounded `protocolCut`;
    ///    with the default 15% interest fee this is the FIRST boundary, ~27 doubling-steps in on this fixture);
    ///  - the multiplier's own uint256 product (`calcInterestMultiplier`'s `fullMulDiv` result overflow, ~72 steps);
    ///  - `TickMath.calcTickAtPrice`'s `MAX_PRICE` revert once `price·M/RAY` exits the tick domain (the ~262-day
    ///    shape on a high-price pair; unit-pinned in test/unit/UniPoolPairTicks/UniPoolPairTicks.t.sol).
    /// The multiplier saturates at {State.MAX_INTEREST_MULTIPLIER}, the fee pot saturates at uint128.max
    /// (a claim on uint128-bounded physical cash — growth past it is phantom interest that can never realize), and
    /// the price→tick conversion returns saturating sentinels instead of reverting. Accrual cannot enter an
    /// unrecoverable state: liquidation stays live, sweeps the defaulted side, and the multiplier resets.
    /// @custom:scenario The accrual-brick attack path, end to end on the reference fixture: borrow to the cap, then
    /// keep
    /// calling the public `updateState()` with 730-day warps and never liquidate (each step multiplies the debt
    /// x5 at the capped 200% APR). Without the saturations the ladder would revert at the first crossed boundary (the
    /// fee-pot cast, step ~27) and brick every entry point, `liquidate()` included. The ladder never reverts: the
    /// multiplier pins at the domain cap, the fee pot pins at uint128.max, the read-only preview stays live,
    /// liquidation sweeps every (long-defaulted) loan, and the next update resets
    /// the multiplier — the pool recovers in-protocol, no upgrade or storage surgery.
    function test_accrualOnlyAdvancementNeverBricksAndLiquidationRecovers() public {
        _scenarioSetup();
        uint256 debtBefore = pair.ledger0().totalBorrowed;

        for (uint256 i; i < 45; ++i) {
            vm.warp(vm.getBlockTimestamp() + 730 days);
            pair.updateState();
        }

        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            State.MAX_INTEREST_MULTIPLIER,
            "the multiplier saturates at the domain cap instead of overflowing"
        );
        Ledger memory l0 = pair.ledger0();
        assertEq(
            l0.protocolFeesAccumulated,
            type(uint128).max,
            "the fee pot saturates at uint128.max instead of reverting the accrual"
        );
        assertEq(l0.totalBorrowed, debtBefore, "no liquidation ran yet: accrual-only advancement kept the debt open");

        IUniPoolPair(address(pair)).previewReserves();
        LiquidationResult memory iter;
        uint256 guard;
        do {
            iter = pair.liquidate(type(uint256).max);
            guard++;
        } while (iter.liquidatedTicks0 + iter.liquidatedTicks1 > 0 && guard < 40);
        assertLt(guard, 40, "liquidation stays live at the capped state and reaches its fixpoint");
        assertTrue(iter.parked0, "the capped-clock spill parks instead of writing off");
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(totalLoans0, 0, "the parked loans stay alive");
        assertEq(
            IUniPoolPair(address(pair)).getInterestMultiplier0(),
            State.MAX_INTEREST_MULTIPLIER,
            "the multiplier holds at the cap while debt stays open"
        );
        IUniPoolPair(address(pair)).previewReserves();
        _assertWedgeBoth();
    }

    /// @custom:scenario The same ladder driven through a real entry-point preamble instead of the standalone
    /// `liquidate()`: a repay of a long-defaulted loan. Without the saturations the preamble would revert before any
    /// repay logic ran (the loan could neither be liquidated nor repaid). The preamble's cascade liquidates the loan
    /// and repay reports it (`success == false`) instead of reverting.
    function test_repayPreambleLiveAtCappedMultiplier() public {
        _scenarioSetup();
        for (uint256 i; i < 45; ++i) {
            vm.warp(vm.getBlockTimestamp() + 730 days);
            pair.updateState();
        }
        pair.liquidate(type(uint256).max);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loans[0]);
        (uint256 loansBefore,) = LiveLoans.count(IUniPoolPair(address(pair)));
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool success, uint256 remaining) = pair.repay(
            RepayParams({
                loanId: loans[0],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(success, "the parked loan repays live at the saturated multiplier");
        assertEq(remaining, 0, "nothing left to repay");
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, loansBefore - 1, "only the repaid loan left the parked backlog");
        IUniPoolPair(address(pair)).previewReserves();
    }
}
