// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { BorrowMultipleParams, BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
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

contract UniPoolPairBorrowGuardToken0CostFloorTest is UniPoolPairFillFixture {
    uint128 internal constant AMOUNT = 120_000e18;
    uint128 internal constant BATCH_AMOUNT = 80_000e18;
    int16 internal constant MAX_OFFSET = 45;

    UniPoolQuoter internal quoter;

    struct Sweep {
        uint256 belowTickFloor;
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
        token1.mint(borrower, 50_000_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _token0BorrowParams(uint128 amount, int16 offset) internal returns (BorrowParams memory bp_) {
        pair.updateState();
        IUniPoolPair p = IUniPoolPair(address(pair));
        (uint256 r0, uint256 r1) = p.getReserves();
        int24 currentTick =
            p.calcTickAtPrice((r1 * WAD) / r0, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true);
        bp_ = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: currentTick + p.getTickBuffer() + offset,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _expectedCollateral(uint128 amount, int24 liqTick) internal view returns (uint128 collateral_) {
        IUniPoolPair p = IUniPoolPair(address(pair));
        collateral_ = UniPoolPairBorrow._calcCollateralAmount(
            amount,
            liqTick,
            p.getInterestMultiplier0(),
            p.previewYieldAccumulator(true),
            p.getLiquidationPenaltyBps(),
            1,
            1,
            OnePercentGrid.GRID
        );
    }

    function _specCollateral(uint128 amount, int24 liqTick) internal view returns (uint256 collateral_) {
        IUniPoolPair p = IUniPoolPair(address(pair));
        uint256 price = p.calcPriceAtTick(liqTick, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true);
        uint256 weighted = (BPS + p.getLiquidationPenaltyBps()) * uint256(amount);
        assertGt(
            mulmod(weighted, price, BPS * WAD), 0, "setup: the product divides evenly, the ceiling is not observed"
        );
        collateral_ = FixedPointMathLib.fullMulDivUp(weighted, price, BPS * WAD);
    }

    function _sweepSingleLoans(uint128 amount) internal returns (Sweep memory sweep_) {
        for (int16 offset = 1; offset <= MAX_OFFSET; ++offset) {
            uint256 snap = vm.snapshotState();
            BorrowParams memory bp = _token0BorrowParams(amount, offset);
            uint128 quote = quoter.getAmountIn(address(pair), address(token1), amount);
            uint128 expected = _expectedCollateral(amount, bp.loanParams.liquidationTick);

            vm.prank(borrower);
            try pair.borrow(bp) returns (LoanId, uint128 collateral, bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                assertEq(collateral, expected, "the token0 loan's collateral is not the formula's");
                assertGe(collateral, quote, "a token0 loan under the public quote was admitted");
                if (sweep_.admitted == 0) sweep_.firstAdmitted = offset;
                sweep_.admitted++;
            } catch (bytes memory err) {
                if (bytes4(err) == IUniPoolPairCore.UniPoolPairInvalidTick.selector) {
                    assertEq(sweep_.admitted + sweep_.refused, 0, "the tick gate refused a tick above an open one");
                    sweep_.belowTickFloor++;
                    vm.revertToState(snap);
                    continue;
                }
                assertEq(
                    bytes4(err),
                    IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector,
                    "a token0 loan was refused by a gate other than the tick floor and the cost floor"
                );
                assertLt(expected, quote, "a token0 loan covering the public quote was refused");
                sweep_.refused++;
                sweep_.lastRefused = offset;
            }
            vm.revertToState(snap);
        }
    }

    function test_borrow_token0CostFloorBindsExactlyAtThePublicQuote() public {
        Sweep memory sweep = _sweepSingleLoans(AMOUNT);
        assertGt(sweep.refused, 0);
        assertGt(sweep.admitted, 0);
        assertLt(sweep.lastRefused, sweep.firstAdmitted);
    }

    function test_borrow_token0CostFloorBindsExactlyAtThePublicQuoteOnAnActiveBasis() public {
        _crashToken0In(100_000e18);
        (, uint256 priceSell) = IUniPoolPair(address(pair)).getPriceBand();
        assertLt(priceSell, pair.spotWad());

        Sweep memory sweep = _sweepSingleLoans(AMOUNT);
        assertGt(sweep.refused, 0);
        assertGt(sweep.admitted, 0);
        assertLt(sweep.lastRefused, sweep.firstAdmitted);
    }

    function test_borrowMultiple_token0CostFloorBindsPerLoanAtThePublicQuote() public {
        Sweep memory sweep = _sweepSingleLoans(BATCH_AMOUNT);
        assertGt(sweep.refused, 0);
        assertGt(sweep.admitted, 0);
        BorrowParams memory admitted = _token0BorrowParams(BATCH_AMOUNT, sweep.firstAdmitted);
        BorrowParams memory refused = _token0BorrowParams(BATCH_AMOUNT, sweep.lastRefused);

        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = admitted.loanParams;
        loans[1] = refused.loanParams;
        BorrowMultipleParams memory batch = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector);
        pair.borrow(batch);

        loans[1].liquidationTick = admitted.loanParams.liquidationTick + 1;
        uint128 quote = quoter.getAmountIn(address(pair), address(token1), BATCH_AMOUNT);
        uint256 expected0 = _expectedCollateral(BATCH_AMOUNT, loans[0].liquidationTick);
        uint256 expected1 = _expectedCollateral(BATCH_AMOUNT, loans[1].liquidationTick);
        vm.prank(borrower);
        (, uint128 collateral) = pair.borrowTracked(batch);
        assertEq(collateral, expected0 + expected1);
        assertGe(expected0, quote);
    }

    function test_borrow_token0CollateralIsTheCeiledPenaltyWeightedTickPrice() public {
        uint128[3] memory amounts = [uint128(1e18 + 1), uint128(12_345_678_901_234_567_891), uint128(77_777e18 + 7)];
        for (uint256 i; i < amounts.length; ++i) {
            uint256 snap = vm.snapshotState();
            BorrowParams memory bp = _token0BorrowParams(amounts[i], MAX_OFFSET + int16(int256(i)));
            uint256 expected = _specCollateral(amounts[i], bp.loanParams.liquidationTick);
            vm.prank(borrower);
            (, uint128 posted) = pair.borrowTracked(bp);
            assertEq(posted, expected, "a token0 loan's collateral is not the ceiled penalty-weighted tick value");
            vm.revertToState(snap);
        }
    }
}
