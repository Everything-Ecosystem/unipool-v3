// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { InterestParams, LiquidationResult, LoanInfo, PairToken, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

library PastLendBudgetMath {
    using FixedPointMathLib for uint256;

    uint256 internal constant RAY = 1e27;

    function _lentTotal(Ledger memory l) internal pure returns (uint256 total_) {
        total_ = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
    }

    function _uncappedReserveCredit(Ledger memory l, uint256 mNew, uint256 lendBudget)
        internal
        pure
        returns (uint256 credit_)
    {
        (uint256 uncappedL,,) = SupplyIndex._accrueSupplyIndex(
            l.supplyIndex,
            l.interestMultiplier,
            mNew,
            l.scaledBorrow,
            l.totalSupplyShares,
            l.protocolInterestFeePips,
            l.interestCutFraction
        );
        uint256 lent = _lentTotal(l);
        uint256 counted = (l.totalSupplyShares - l.reserveShares).fullMulDivUp(lendBudget, lent);
        uint256 countedStep = (uncappedL - l.supplyIndex).fullMulDiv(l.totalSupplyShares, l.reserveShares + counted);
        uint256 reserveStep = countedStep - countedStep.fullMulDiv(lendBudget, lent);
        credit_ = uint256(l.reserveShares).fullMulDiv(reserveStep, RAY);
    }
}

contract UniPoolPairAccrualBrickPastLendBudgetTest is UniPoolPairAvailabilityFixture {
    struct LadderRun {
        uint256 creditedSteps;
        uint256 clampedSteps;
    }

    function _cutLendFactorSoTheLentIsAMultipleOfTheBudget(uint256 multiple) internal {
        Ledger memory l = pair.ledger0();
        uint256 lent = PastLendBudgetMath._lentTotal(l);
        vm.prank(address(factory));
        pair.setLendFactor(true, uint32(lent * BPS / (multiple * l.pricingReserve)));
        uint256 budget = uint256(IUniPoolPair(address(pair)).getLendFactor(true)) * l.pricingReserve / BPS;
        assertGe(lent, budget * multiple, "setup: the lent total is past the budget by the multiple");
    }

    function _ladder() internal returns (LadderRun memory run_) {
        IUniPoolPair p = IUniPoolPair(address(pair));
        for (uint256 i; i < 45; ++i) {
            vm.warp(vm.getBlockTimestamp() + 730 days);
            Ledger memory before = pair.ledger0();
            uint256 mNew = p.previewInterestMultiplier0(vm.getBlockTimestamp());
            if (mNew > before.interestMultiplier) {
                uint256 budget = uint256(p.getLendFactor(true)) * before.pricingReserve / BPS;
                if (PastLendBudgetMath._uncappedReserveCredit(before, mNew, budget) > type(uint128).max) {
                    ++run_.clampedSteps;
                }
            }
            pair.updateState();
            if (pair.ledger0().reserveShares > before.reserveShares) ++run_.creditedSteps;
        }
    }

    function _assertLadderNeverBricksAndLiquidationRecovers(uint256 multiple) internal {
        _scenarioSetup();
        _cutLendFactorSoTheLentIsAMultipleOfTheBudget(multiple);
        uint256 debtBefore = pair.ledger0().totalBorrowed;

        LadderRun memory run = _ladder();

        IUniPoolPair p = IUniPoolPair(address(pair));
        Ledger memory l0 = pair.ledger0();
        assertGt(run.creditedSteps, 0, "the lend-budget cap path credited the reserve");
        assertGt(run.clampedSteps, 0, "a step's reserve credit hit the uint128 clamp");
        assertEq(p.getInterestMultiplier0(), State.MAX_INTEREST_MULTIPLIER, "the multiplier saturates at the cap");
        assertEq(l0.protocolFeesAccumulated, type(uint128).max, "the fee pot saturates");
        assertEq(l0.totalBorrowed, debtBefore, "accrual alone liquidated nothing");

        p.previewReserves();
        LiquidationResult memory r = pair.liquidate(type(uint256).max);
        assertTrue(r.parked0, "liquidation stays live past the budget: the saturated side parks");
        assertEq(r.liquidatedTicks0 + r.liquidatedTicks1, 0, "and writes nothing off");
        assertEq(pair.ledger0().totalBorrowed, debtBefore, "the parked loans stay open");
        p.previewReserves();
        _assertWedgeBoth();

        (uint256 loansBefore,) = LiveLoans.count(p);
        LoanInfo memory loan = p.getLoan(loans[0]);
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, p.getInterestMultiplier0());
        token0.mint(borrower, owed + 1e18);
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
        assertTrue(success, "a parked loan repays live past the budget");
        assertEq(remaining, 0);
        (uint256 loansAfter,) = LiveLoans.count(p);
        assertEq(loansAfter, loansBefore - 1, "only the repaid loan left the book");
    }

    function test_updateState_ladderWithTheLentTwiceTheBudgetNeverBricksAndLiquidationRecovers() public {
        _assertLadderNeverBricksAndLiquidationRecovers(2);
    }

    function test_updateState_ladderWithTheLentTenTimesTheBudgetNeverBricksAndLiquidationRecovers() public {
        _assertLadderNeverBricksAndLiquidationRecovers(10);
    }
}

contract UniPoolPairAccrualSupplyPastLendBudgetTest is UniPoolPairFillFixture {
    address internal supplier = address(0x5099);

    function _setMaxRatesOnToken1() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 1,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _lendToken1(uint128 amount) internal {
        token1.mint(supplier, amount);
        vm.startPrank(supplier);
        token1.approve(address(pair), type(uint256).max);
        pair.lendAssets(false, amount, address(0));
        vm.stopPrank();
    }

    function test_updateState_saturatingLentSupplyPastTheBudgetNeverBricksAndTheSpillParks() public {
        _lendToken1(400_000e18);
        _openToken1Loan(borrower, 2000e18, 2);
        Ledger memory l = pair.ledger1();
        vm.prank(address(factory));
        pair.setLendFactor(false, uint32(PastLendBudgetMath._lentTotal(l) * BPS / (2 * uint256(l.pricingReserve))));
        _setMaxRatesOnToken1();
        uint256 sharesBefore = pair.ledger1().reserveShares;

        for (uint256 i; i < 21; ++i) {
            vm.warp(vm.getBlockTimestamp() + 730 days);
            pair.updateState();
        }

        l = pair.ledger1();
        assertEq(l.interestMultiplier, State.MAX_INTEREST_MULTIPLIER, "the multiplier saturates past the budget");
        assertGt(l.reserveShares, sharesBefore, "the cap path credited the reserve");
        assertEq(l.totalBorrowed, 2000e18, "accrual alone liquidated nothing");
        IUniPoolPair(address(pair)).previewReserves();

        LiquidationResult memory r = pair.liquidate(type(uint256).max);
        assertTrue(r.parked1, "the saturated spill parks instead of writing off");
        assertEq(r.liquidatedTicks1, 0);
        assertEq(pair.ledger1().totalBorrowed, 2000e18, "the parked loan stays open");

        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();
        r = pair.liquidate(type(uint256).max);
        assertTrue(r.parked1, "accrual and liquidation stay live on the parked side");
        assertEq(pair.ledger1().interestMultiplier, State.MAX_INTEREST_MULTIPLIER, "the side holds the cap while open");
        IUniPoolPair(address(pair)).previewReserves();
    }
}
