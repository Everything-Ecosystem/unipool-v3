// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { BorrowMultipleParams, BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairBorrow } from "../../src/libraries/UniPoolPairBorrow.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairBorrowCostFloorParityTest is UniPoolPairFillFixture {
    uint128 internal constant AMOUNT = 90_000e18;
    uint128 internal constant BATCH_AMOUNT = 40_000e18;
    int16 internal constant MAX_OFFSET = 45;
    uint128 internal constant SURCHARGE_AMOUNT = 50_000e18;
    uint128 internal constant SURCHARGE_LENT = 500_000e18;
    uint256 internal constant SURCHARGE_LADDER = 1_250_000e18;
    uint24 internal constant SURCHARGE_LP_FEE_PIPS = 290_100;
    uint24 internal constant SURCHARGE_MAX_PIPS = 99_900;
    uint16 internal constant SURCHARGE_KINK_BPS = 10_000;
    uint16 internal constant SURCHARGE_PENALTY_BPS = 4000;

    UniPoolQuoter internal quoter;
    address internal utilizer = address(0xD3B7);

    struct Sweep {
        uint256 admitted;
        uint256 refused;
        int16 firstAdmitted;
        int16 lastRefused;
    }

    function setUp() public override {
        super.setUp();
        quoter = deployQuoter(address(this), address(factory));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setFees(140_000, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, pairs);
        factory.setTickBuffer(0, pairs);
        token0.mint(borrower, 50_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _expectedCollateral(uint128 amount, int24 liqTick) internal view returns (uint128) {
        IUniPoolPair p = IUniPoolPair(address(pair));
        return UniPoolPairBorrow._calcCollateralAmount(
            amount,
            liqTick,
            p.getInterestMultiplier1(),
            p.previewYieldAccumulator(false),
            p.getLiquidationPenaltyBps(),
            1,
            1,
            OnePercentGrid.GRID
        );
    }

    function _sweepSingleLoans(uint128 amount) internal returns (Sweep memory sweep_) {
        for (int16 offset = 1; offset <= MAX_OFFSET; ++offset) {
            uint256 snap = vm.snapshotState();
            BorrowParams memory bp = _token1BorrowParams(borrower, amount, offset);
            uint128 quote = quoter.getAmountIn(address(pair), address(token0), amount);
            uint128 expected = _expectedCollateral(amount, bp.loanParams.liquidationTick);

            vm.prank(borrower);
            try pair.borrow(bp) returns (LoanId, uint128 collateral, bytes memory lbBatch1) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
                assertEq(collateral, expected);
                assertGe(collateral, quote);
                if (sweep_.admitted == 0) sweep_.firstAdmitted = offset;
                sweep_.admitted++;
            } catch (bytes memory err) {
                if (bytes4(err) == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector) {
                    assertLt(expected, quote);
                    sweep_.refused++;
                    sweep_.lastRefused = offset;
                }
            }
            vm.revertToState(snap);
        }
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _raiseToken1UtilizationUnderSurcharge(uint256 ladder) internal {
        factory.setLiquidationPenaltyBps(SURCHARGE_PENALTY_BPS, _pairs());
        factory.setFees(SURCHARGE_LP_FEE_PIPS, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, _pairs());
        factory.setUtilizationFee(SURCHARGE_MAX_PIPS, SURCHARGE_KINK_BPS, _pairs());
        token1.mint(address(this), SURCHARGE_LENT);
        token1.approve(address(pair), type(uint256).max);
        pair.lendAssets(false, SURCHARGE_LENT, address(0));
        IUniPoolPair p = IUniPoolPair(address(pair));
        for (int16 offset = 50; p.getTotalBorrowed1() < ladder; offset += 3) {
            assertLt(offset, 200);
            int24 liqTick = _token1BorrowParams(utilizer, 1, offset).loanParams.liquidationTick;
            (uint256 onTick, uint256 inRange) = p.getAvailableBorrow(liqTick, false);
            uint256 amount =
                FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), ladder - p.getTotalBorrowed1());
            _openToken1Loan(utilizer, uint128(amount), offset);
        }
        assertEq(p.getTotalBorrowed1(), ladder);
    }

    function _surchargeInQuote(uint128 amount) internal returns (uint128 surcharge_) {
        uint128 charged = quoter.getAmountIn(address(pair), address(token0), amount);
        uint256 snap = vm.snapshotState();
        factory.setUtilizationFee(0, SURCHARGE_KINK_BPS, _pairs());
        surcharge_ = charged - quoter.getAmountIn(address(pair), address(token0), amount);
        vm.revertToState(snap);
    }

    function _quoteAfterBooking(uint128 booked, uint128 amount) internal returns (uint128 quote_) {
        uint256 snap = vm.snapshotState();
        _openToken1Loan(utilizer, booked, MAX_OFFSET);
        quote_ = quoter.getAmountIn(address(pair), address(token0), amount);
        vm.revertToState(snap);
    }

    function _token1Batch(LoanParams[] memory loans) internal view returns (BorrowMultipleParams memory) {
        return
            BorrowMultipleParams({
                isToken0: false, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
            });
    }

    function test_borrow_costFloorBindsExactlyAtThePublicQuote() public {
        Sweep memory sweep = _sweepSingleLoans(AMOUNT);
        assertGt(sweep.refused, 0);
        assertGt(sweep.admitted, 0);
        assertLt(sweep.lastRefused, sweep.firstAdmitted);
    }

    function test_borrow_costFloorBindsExactlyAtThePublicQuoteOnAnActiveBasis() public {
        _swapToken0Out(50_000e18);
        (uint256 priceBuy,) = IUniPoolPair(address(pair)).getPriceBand();
        assertGt(priceBuy, pair.spotWadUp());

        Sweep memory sweep = _sweepSingleLoans(AMOUNT);
        assertGt(sweep.refused, 0);
        assertGt(sweep.admitted, 0);
        assertLt(sweep.lastRefused, sweep.firstAdmitted);
    }

    function test_borrowMultiple_costFloorBindsPerLoanAtThePublicQuote() public {
        Sweep memory sweep = _sweepSingleLoans(BATCH_AMOUNT);
        assertGt(sweep.refused, 0);
        assertGt(sweep.admitted, 0);
        BorrowParams memory admitted = _token1BorrowParams(borrower, BATCH_AMOUNT, sweep.firstAdmitted);
        BorrowParams memory refused = _token1BorrowParams(borrower, BATCH_AMOUNT, sweep.lastRefused);

        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = admitted.loanParams;
        loans[1] = refused.loanParams;
        BorrowMultipleParams memory batch = BorrowMultipleParams({
            isToken0: false, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector);
        pair.borrow(batch);

        loans[1].liquidationTick = admitted.loanParams.liquidationTick + 1;
        uint128 quote = quoter.getAmountIn(address(pair), address(token0), BATCH_AMOUNT);
        uint256 expected0 = _expectedCollateral(BATCH_AMOUNT, loans[0].liquidationTick);
        uint256 expected1 = _expectedCollateral(BATCH_AMOUNT, loans[1].liquidationTick);
        vm.prank(borrower);
        (, uint128 collateral) = pair.borrowTracked(batch);
        assertEq(collateral, expected0 + expected1);
        assertGe(expected0, quote);
    }

    function test_borrow_costFloorBindsExactlyAtThePublicQuoteUnderTheUtilizationSurcharge() public {
        _raiseToken1UtilizationUnderSurcharge(SURCHARGE_LADDER);
        assertGt(_surchargeInQuote(SURCHARGE_AMOUNT), 0);
        Sweep memory sweep = _sweepSingleLoans(SURCHARGE_AMOUNT);
        assertGt(sweep.refused, 0);
        assertGt(sweep.admitted, 0);
        assertLt(sweep.lastRefused, sweep.firstAdmitted);

        BorrowParams memory first = _token1BorrowParams(borrower, SURCHARGE_AMOUNT, sweep.firstAdmitted);
        uint128 collateral = _expectedCollateral(SURCHARGE_AMOUNT, first.loanParams.liquidationTick);
        assertLt(collateral, _quoteAfterBooking(SURCHARGE_AMOUNT, SURCHARGE_AMOUNT));
    }

    function test_borrowMultiple_costFloorExcludesEachLoansOwnPrincipalUnderTheUtilizationSurcharge() public {
        _raiseToken1UtilizationUnderSurcharge(SURCHARGE_LADDER);
        Sweep memory sweep = _sweepSingleLoans(SURCHARGE_AMOUNT);
        uint128 quoteWithOwnPrincipal = _quoteAfterBooking(SURCHARGE_AMOUNT, SURCHARGE_AMOUNT);
        BorrowParams memory first = _token1BorrowParams(borrower, SURCHARGE_AMOUNT, sweep.firstAdmitted);
        uint128 expected = _expectedCollateral(SURCHARGE_AMOUNT, first.loanParams.liquidationTick);
        assertLt(expected, quoteWithOwnPrincipal);

        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = first.loanParams;
        vm.prank(borrower);
        (, uint128 collateral) = pair.borrowTracked(_token1Batch(loans));
        assertEq(collateral, expected);
    }

    function test_borrowMultiple_costFloorCountsTheBatchsEarlierLoansUnderTheUtilizationSurcharge() public {
        _raiseToken1UtilizationUnderSurcharge(SURCHARGE_LADDER - SURCHARGE_AMOUNT);
        Sweep memory sweep = _sweepSingleLoans(SURCHARGE_AMOUNT);
        uint128 quoteAfterFirst = _quoteAfterBooking(SURCHARGE_AMOUNT, SURCHARGE_AMOUNT);

        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = _token1BorrowParams(borrower, SURCHARGE_AMOUNT, MAX_OFFSET).loanParams;
        int16 offset = sweep.firstAdmitted;
        loans[1] = _token1BorrowParams(borrower, SURCHARGE_AMOUNT, offset).loanParams;
        assertLt(_expectedCollateral(SURCHARGE_AMOUNT, loans[1].liquidationTick), quoteAfterFirst);
        while (_expectedCollateral(SURCHARGE_AMOUNT, loans[1].liquidationTick) < quoteAfterFirst) {
            vm.prank(borrower);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector);
            pair.borrow(_token1Batch(loans));
            loans[1] = _token1BorrowParams(borrower, SURCHARGE_AMOUNT, ++offset).loanParams;
        }

        vm.prank(borrower);
        (, uint128 collateral) = pair.borrowTracked(_token1Batch(loans));
        assertEq(
            collateral,
            _expectedCollateral(SURCHARGE_AMOUNT, loans[0].liquidationTick)
                + _expectedCollateral(SURCHARGE_AMOUNT, loans[1].liquidationTick)
        );
    }
}
