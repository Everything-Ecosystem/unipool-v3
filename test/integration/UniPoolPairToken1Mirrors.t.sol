// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, InterestParams, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairToken1MirrorsTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant WINDOW = 7 days;
    uint128 internal constant LOAN_1 = 90_000e18;
    uint128 internal constant LOAN_0 = 30_000e18;

    IUniPoolPair internal views;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = views;
    }

    function _token1() internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](1);
        tokens_[0] = PairToken({ pair: views, isToken0: false });
    }

    function _steeper() internal pure returns (InterestParams memory params_) {
        params_ = InterestParams({
            protocolInterestFeePips: 200_000,
            optimalPointBps: 8000,
            interestRateBaseBps: 300,
            interestRateOptimalBps: 2500,
            interestRateAddBps: 40_000
        });
    }

    function _defaults() internal pure returns (InterestParams memory params_) {
        params_ = InterestParams({
            protocolInterestFeePips: DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS,
            optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
            interestRateBaseBps: DefaultPairConfig.INTEREST_RATE_BASE_BPS,
            interestRateOptimalBps: DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
            interestRateAddBps: DefaultPairConfig.INTEREST_RATE_ADD_BPS
        });
    }

    function _openToken0Loan(address who, uint128 amount, int16 offset) internal {
        pair.updateState();
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        int24 currentTick = views.calcTickAtPrice(
            (reserve1 * WAD) / reserve0, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        );
        BorrowParams memory params = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: currentTick + views.getTickBuffer() + offset,
                maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(params);
        vm.stopPrank();
    }

    function _debtOnBothSidesUnderUnlikeCurves() internal {
        factory.setInterestRates(_steeper(), _token1());
        _openToken1Loan(borrower, LOAN_1, 4);
        _openToken0Loan(maker, LOAN_0, 4);
        vm.warp(vm.getBlockTimestamp() + WINDOW);
        pair.updateState();
    }

    function _modelRate(Ledger memory l, bool isToken0, InterestParams memory params)
        internal
        view
        returns (uint256 rate_)
    {
        rate_ = State._calcInterestRate(l.totalBorrowed + l.frontedYield, pair.committedSideCap(isToken0), params);
    }

    function _modelMultiplier(uint256 multiplier, uint256 rate, uint256 elapsed)
        internal
        pure
        returns (uint256 multiplier_)
    {
        multiplier_ = multiplier.fullMulDivUp(RAY + rate.mulDivUp(elapsed, 365 days), RAY);
    }

    function test_calcVariableInterestRate1_isTheRateOfTheToken1LedgerUnderTheToken1Curve() public {
        _debtOnBothSidesUnderUnlikeCurves();
        (InterestParams memory params0, InterestParams memory params1) = views.getInterestParams();

        uint256 rate0 = views.calcVariableInterestRate0();
        uint256 rate1 = views.calcVariableInterestRate1();

        assertEq(rate1, _modelRate(pair.ledger1(), false, params1), "token1's debt, capacity and curve");
        assertEq(rate0, _modelRate(pair.ledger0(), true, params0), "token0's debt, capacity and curve");
        assertTrue(rate1 != rate0, "the two sides price apart");
        assertTrue(rate1 != _modelRate(pair.ledger1(), false, params0), "token1's ledger under token0's curve");
        assertTrue(rate1 != _modelRate(pair.ledger0(), true, params1), "token0's ledger under token1's curve");
    }

    function test_previewInterestMultiplier1_isTheMultiplierALaterSettleStoresOnToken1() public {
        _debtOnBothSidesUnderUnlikeCurves();
        uint256 later = vm.getBlockTimestamp() + WINDOW;
        uint256 stored0 = views.getInterestMultiplier0();
        uint256 stored1 = views.getInterestMultiplier1();

        uint256 preview0 = views.previewInterestMultiplier0(later);
        uint256 preview1 = views.previewInterestMultiplier1(later);

        assertEq(
            preview1, _modelMultiplier(stored1, views.calcVariableInterestRate1(), WINDOW), "token1's rate on token1"
        );
        assertEq(
            preview0, _modelMultiplier(stored0, views.calcVariableInterestRate0(), WINDOW), "token0's rate on token0"
        );
        assertTrue(preview1 != preview0, "the two sides compound apart");
        assertGt(preview1, stored1, "token1 accrues over the window");

        vm.warp(later);
        pair.updateState();
        assertEq(views.getInterestMultiplier1(), preview1, "the settle stores the previewed token1 multiplier");
        assertEq(views.getInterestMultiplier0(), preview0, "the settle stores the previewed token0 multiplier");
    }

    function test_setInterestRates_onToken1WritesToken1AloneUnderToken1sAddress() public {
        InterestParams memory params = _steeper();
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.InterestRatesUpdated(
            address(token1),
            params.protocolInterestFeePips,
            params.optimalPointBps,
            params.interestRateBaseBps,
            params.interestRateOptimalBps,
            params.interestRateAddBps
        );
        factory.setInterestRates(params, _token1());

        (InterestParams memory params0, InterestParams memory params1) = views.getInterestParams();
        assertEq(abi.encode(params1), abi.encode(params), "token1 reads the new curve");
        assertEq(abi.encode(params0), abi.encode(_defaults()), "token0 keeps its curve");
    }

    function test_setProtocolLoanFeePips_onToken1WritesToken1AloneUnderToken1sAddress() public {
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.LoanFeeUpdated(address(token1), 250);
        factory.setProtocolLoanFeePips(250, _token1());

        (uint24 fee0, uint24 fee1) = views.getProtocolLoanFeesPips();
        assertEq(fee1, 250, "token1 reads the new fee");
        assertEq(fee0, DefaultPairConfig.PROTOCOL_LOAN_FEE_PIPS, "token0 keeps its fee");
    }

    function test_setProtocolLoanFeePips_aZeroFeeOnToken1FreesToken1LoansAndStillChargesToken0Loans() public {
        factory.setProtocolLoanFeePips(0, _token1());
        (uint256 pot0Before, uint256 pot1Before) = views.getAccumulatedProtocolFees();

        _openToken1Loan(borrower, LOAN_1, 4);
        (uint256 pot0, uint256 pot1) = views.getAccumulatedProtocolFees();
        assertEq(pot0, pot0Before, "a token1 loan books no fee on its token0 collateral");
        assertEq(pot1, pot1Before, "nor on token1");

        _openToken0Loan(maker, LOAN_0, 4);
        (pot0, pot1) = views.getAccumulatedProtocolFees();
        assertGt(pot1, pot1Before, "a token0 loan books its fee on its token1 collateral");
        assertEq(pot0, pot0Before, "and none on token0");
    }

    function test_setMinTokenAmount_onToken1WritesToken1AloneAndAnnouncesTheSide() public {
        (uint128 min0Before, uint128 min1Before) = views.getMinTokenAmounts();
        uint128 next = min1Before * 3 + 7;

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.MinTokenAmountUpdated(false, next);
        factory.setMinTokenAmount(false, next, _pairs());

        (uint128 min0, uint128 min1) = views.getMinTokenAmounts();
        assertEq(min1, next, "token1 reads the new floor");
        assertEq(min0, min0Before, "token0 keeps its floor");
        assertTrue(next != min0Before, "the floors read apart");
    }
}
