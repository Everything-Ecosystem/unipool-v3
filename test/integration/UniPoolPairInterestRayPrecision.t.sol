// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    PairToken,
    ProjectedSide,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { CUT_FRACTION_SCALE, PIPS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
using LoanBook for IUniPoolPair;

abstract contract UniPoolPairInterestRayPrecisionFixture is UniPoolPairActorRoundingFixture {
    using FixedPointMathLib for uint256;

    struct Book {
        uint256 debt;
        uint256 claims;
        uint256 fees;
        uint256 tss;
        uint256 supplyIndex;
        uint256 scaledBorrow;
        uint256 multiplier;
        uint256 carry;
    }

    struct Horizon {
        uint256 owed;
        uint256 credited;
        uint256 cut;
        uint256 steps;
        uint256 dust;
        int256 uncreditedGrowth;
        uint256 owedRay;
        uint256 booked;
    }

    uint256 internal constant CARRY_UNIT = RAY / CUT_FRACTION_SCALE;

    address internal senior = address(0x5E7108);

    function _rates(bool isToken0, uint24 feePips, uint32 baseBps, uint32 optimalBps, uint32 addBps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: ipair, isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: feePips,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: optimalBps,
                interestRateAddBps: addBps
            }),
            tokens
        );
    }

    function _fivePercent(bool isToken0, uint24 feePips) internal {
        _rates(isToken0, feePips, 500, 1500, 18_500);
    }

    function _open(Config memory c) internal {
        _deploy(c);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
    }

    function _loanTick(bool isToken0, int16 offset) internal view returns (int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = ipair.getPriceBand();
        tick_ = isToken0
            ? ipair.calcTickAtPrice(WAD * WAD / priceSell, ipair.getInterestMultiplier0(), RAY, true)
            : ipair.calcTickAtPrice(priceBuy, ipair.getInterestMultiplier1(), RAY, true);
        tick_ += ipair.getTickBuffer() + offset;
    }

    function _borrowAt(bool isToken0, uint128 amountOut, int16 offset) internal returns (LoanId id_) {
        int24 tick = _loanTick(isToken0, offset);
        DecimalMockERC20 collateral = _token(!isToken0);
        collateral.mint(borrower, type(uint128).max / 8);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        (id_,) = ipair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
        _assertBacked(isToken0);
    }

    function _lend(address who, bool isToken0, uint128 assets) internal {
        _token(isToken0).mint(who, assets);
        vm.startPrank(who);
        _token(isToken0).approve(address(pair), type(uint256).max);
        ipair.lendAssets(isToken0, assets, address(0));
        vm.stopPrank();
        _assertBacked(isToken0);
    }

    function _unlendAll(address who, bool isToken0) internal returns (uint256 paid_) {
        (, uint128 shares,) = ipair.getSupplyPosition(who, isToken0);
        vm.prank(who);
        (paid_,) = ipair.unlendShares(isToken0, shares, address(0));
        _assertBacked(isToken0);
    }

    function accrueStep(bool isToken0, uint256 step) external {
        vm.warp(vm.getBlockTimestamp() + step);
        ipair.updateState();
        _assertSideBacked(isToken0);
    }

    function _accrue(bool isToken0, uint256 step) internal {
        this.accrueStep(isToken0, step);
    }

    function _season(bool isToken0) internal {
        _borrowAt(isToken0, _minOrder(isToken0) * 10 + 7, 300);
        _accrue(isToken0, 7 days + 13);
    }

    function _book(bool isToken0) internal view returns (Book memory b_) {
        Ledger memory l = _ledger(isToken0);
        b_.debt = SupplyIndex._aggregateDebt(l.scaledBorrow, l.interestMultiplier);
        b_.claims = SupplyIndex._toUnderlying(l.totalSupplyShares, l.supplyIndex) + l.reserveDust;
        b_.fees = l.protocolFeesAccumulated;
        b_.tss = l.totalSupplyShares;
        b_.supplyIndex = l.supplyIndex;
        b_.scaledBorrow = l.scaledBorrow;
        b_.multiplier = l.interestMultiplier;
        b_.carry = l.interestCutFraction;
    }

    function _uncredited(bool isToken0) internal view returns (int256 uncredited_) {
        Ledger memory l = _ledger(isToken0);
        Book memory b = _book(isToken0);
        uncredited_ = int256(_token(isToken0).balanceOf(address(pair)) + b.debt)
            - int256(b.fees + b.claims + l.collateralBalance + l.orderBalance + l.fillClaimsOwed);
    }

    function _receivable(bool isToken0) internal view returns (uint256 receivable_) {
        Ledger memory l = _ledger(isToken0);
        receivable_ = SupplyIndex._supplierUnpaidInterest(
            l.scaledBorrow, l.interestMultiplier, l.totalBorrowed, l.unrealizedInterestCut, l.interestCutFraction
        );
    }

    function _assertBacked(bool isToken0) internal view {
        _assertSideBacked(!isToken0);
        _assertSideBacked(isToken0);
    }

    function _assertSideBacked(bool isToken0) internal view {
        _slack(isToken0);
        assertGe(_uncredited(isToken0), 0, "the claims and the fee pot never exceed the cash and the receivable");
        assertLe(_ledger(isToken0).frontedYield, _receivable(isToken0), "the front never exceeds the receivable");
    }

    function _dust(uint256 steps, uint256 tss) internal pure returns (uint256 dust_) {
        dust_ = 2 + (2 * steps * tss).divUp(RAY);
    }

    function _horizon(bool isToken0, uint128 amount, uint256 step, uint256 span) internal returns (Horizon memory h_) {
        int256 before = _uncredited(isToken0);
        LoanId id = _borrowAt(isToken0, amount, 100);
        Book memory start = _book(isToken0);
        for (uint256 t = step; t <= span; t += step) {
            _accrue(isToken0, step);
            ++h_.steps;
        }
        Book memory end = _book(isToken0);
        h_.owed = end.debt - start.debt;
        h_.credited = end.claims - start.claims;
        h_.cut = end.fees - start.fees;
        h_.dust = _dust(h_.steps, end.tss);
        _assertProtocolShare(h_, start, end, _ledger(isToken0).protocolInterestFeePips);
        _assertStepSplit(h_.owed, h_.credited, start, end, h_.dust);
        _repayLoan(isToken0, id);
        _assertBacked(isToken0);
        h_.uncreditedGrowth = _uncredited(isToken0) - before;
        assertLe(h_.uncreditedGrowth, int256(h_.dust + 2), "a full repay leaves no uncredited cash past the dust");
    }

    function _assertStepSplit(uint256 owed, uint256 credited, Book memory start, Book memory end, uint256 dust)
        internal
        pure
    {
        uint256 bookedRay = (end.fees - start.fees) * RAY + end.carry * CARRY_UNIT - start.carry * CARRY_UNIT;
        assertLt(
            credited * RAY + bookedRay,
            (owed + 2) * RAY,
            "credited + booked + carried tops the owed by the two measures' floor and ceiling only"
        );
        assertLe(owed * RAY, credited * RAY + bookedRay + dust * RAY, "credited + booked falls short by the dust only");
    }

    function _assertProtocolShare(Horizon memory h, Book memory start, Book memory end, uint256 feePips) internal pure {
        assertEq(end.scaledBorrow, start.scaledBorrow, "setup: the horizon only accrues");
        h.owedRay = start.scaledBorrow * (end.multiplier - start.multiplier);
        h.booked = h.cut * CUT_FRACTION_SCALE + end.carry - start.carry;
        assertLe(h.booked * CARRY_UNIT * PIPS, h.owedRay * feePips, "the protocol never books past its exact share");
        assertGt(
            (h.booked + h.steps) * CARRY_UNIT * PIPS,
            h.owedRay * feePips,
            "the protocol is short of its exact share by under one carry unit per step"
        );
        assertApproxEqAbs(
            h.cut, h.owedRay * feePips / (RAY * PIPS), 1, "the protocol books the whole units of its share, to one"
        );
    }

    function _cadences(bool isToken0, uint128 amount, uint256[4] memory steps, uint256 span)
        internal
        returns (Horizon[4] memory h_)
    {
        for (uint256 i; i < 4; ++i) {
            uint256 snap = vm.snapshotState();
            h_[i] = _horizon(isToken0, amount, steps[i], span);
            vm.revertToState(snap);
        }
        for (uint256 i; i < 3; ++i) {
            uint256 owedGap = h_[i].owed > h_[3].owed ? h_[i].owed - h_[3].owed : h_[3].owed - h_[i].owed;
            assertApproxEqAbs(
                h_[i].credited + h_[i].cut,
                h_[3].credited + h_[3].cut,
                owedGap + h_[i].dust + h_[3].dust,
                "every cadence credits the same horizon the same, to the owed gap and the dust"
            );
        }
    }

    function _hourCadences() internal pure returns (uint256[4] memory steps_) {
        steps_ = [uint256(1), 12, 60, 3600];
    }

    function _scenario(uint256 pick, bool isToken0, uint128 amount) internal returns (Horizon[4] memory h_) {
        h_ = _scenarioAt(pick, isToken0, amount, 150_000);
    }

    function _scenarioAt(uint256 pick, bool isToken0, uint128 amount, uint24 feePips)
        internal
        returns (Horizon[4] memory h_)
    {
        _open(_config(pick));
        _fivePercent(isToken0, feePips);
        _season(isToken0);
        h_ = _cadences(isToken0, amount, _hourCadences(), 3600);
    }

    function _assertCadenceFreeCut(Horizon[4] memory h, uint24 feePips) internal pure {
        for (uint256 j; j < 3; ++j) {
            uint256 owedGap = h[j].owed > h[3].owed ? h[j].owed - h[3].owed : h[3].owed - h[j].owed;
            assertApproxEqAbs(
                h[j].cut,
                h[3].cut,
                owedGap * feePips / PIPS + 2,
                "every cadence books the protocol the same whole units, to the owed gap"
            );
        }
    }
}

contract UniPoolPairInterestRayPrecisionTest is UniPoolPairInterestRayPrecisionFixture {
    using FixedPointMathLib for uint256;

    struct Run {
        bool isToken0;
        uint256 seed;
        uint256 steps;
        uint256 events;
        uint256 count;
        int256 uncreditedStart;
    }

    LoanId[] internal loans;

    function test_sixDecimals_thousandUsdc_everyCadenceCreditsTheOwedInterestNetOfTheCut() public {
        Horizon[4] memory h = _scenario(1, true, 1000e6);

        assertGt(h[0].owed, 5000, "an hour on 1,000 USDC at 5% owes over 5,000 raw");
        assertLt(h[0].owed / h[0].steps, 2, "no one-second step owes the protocol a whole unit");
        assertGt(h[0].cut, 800, "the protocol still books its 15% at one-second cadence");
        assertGt(h[0].credited, 4800, "the suppliers are credited the other 85%");
    }

    function test_sixDecimals_hundredUsdc_everyCadenceCreditsTheOwedInterestNetOfTheCut() public {
        Horizon[4] memory h = _scenario(1, true, 100e6 + 3);

        assertGt(h[0].cut, 80, "100 USDC updated every second books the protocol its share");
        assertGt(h[0].credited, 480, "and credits the suppliers theirs");
    }

    function test_sixDecimals_hundredThousandUsdc_everyCadenceCreditsTheOwedInterestNetOfTheCut() public {
        Horizon[4] memory h = _scenario(1, true, 100_000e6 + 3);

        assertGt(h[0].cut, 0, "a large debt pays a cut at every cadence");
        assertGt(h[0].credited, 480_000, "a large debt is credited its interest");
    }

    function test_sixDecimalsOnToken1_everyCadenceCreditsTheOwedInterestNetOfTheCut() public {
        Horizon[4] memory h = _scenario(3, false, 1000e6 + 11);

        assertGt(h[0].credited, 4800, "the token1 side is credited its interest at one-second cadence");
        assertGt(h[0].cut, 800, "and books the protocol its share");
    }

    function test_eightDecimals_tenthWbtc_everyCadenceCreditsTheOwedInterestNetOfTheCut() public {
        Horizon[4] memory h = _scenario(4, true, 0.1e8 + 1);

        assertGt(h[2].credited, 45, "0.1 WBTC updated every minute is credited its interest");
    }

    function test_eightDecimals_hundredthWbtc_everyCadenceCreditsTheOwedInterestNetOfTheCut() public {
        Horizon[4] memory h = _scenario(4, true, 0.01e8 + 1);

        assertGe(h[0].credited + h[0].cut, 5, "0.01 WBTC updated every second is credited its interest");
    }

    function test_eighteenDecimals_everyCadenceCreditsTheOwedInterestNetOfTheCut() public {
        Horizon[4] memory h = _scenario(0, true, 1000e18 + 7);

        assertGt(h[0].credited, 4.8e15, "an 18-decimal side is credited its interest at one-second cadence");
    }

    function test_sixDecimals_feeAtFifteenPercentBooksTheSameCutAtEveryCadence() public {
        _assertCadenceFreeCut(_scenarioAt(1, true, 1000e6 + 1, 150_000), 150_000);
    }

    function test_eightDecimals_zeroFeeBooksNothingAtEveryCadence() public {
        Horizon[4] memory h = _scenarioAt(4, true, 0.1e8 + 1, 0);
        for (uint256 i; i < 4; ++i) {
            assertEq(h[i].cut + h[i].booked, 0, "a zero fee books and carries nothing");
        }
    }

    function test_eightDecimals_feeAtTheCapBooksItsShareAtEveryCadence() public {
        _assertCadenceFreeCut(_scenarioAt(4, true, 0.1e8 + 1, 900_000), 900_000);
    }

    function test_eighteenDecimals_zeroFeeBooksNothingAtEveryCadence() public {
        Horizon[4] memory h = _scenarioAt(0, true, 1000e18 + 7, 0);
        for (uint256 i; i < 4; ++i) {
            assertEq(h[i].cut + h[i].booked, 0, "a zero fee books and carries nothing");
        }
    }

    function test_eighteenDecimals_feeAtTheCapBooksItsShareAtEveryCadence() public {
        _assertCadenceFreeCut(_scenarioAt(0, true, 1000e18 + 7, 900_000), 900_000);
    }

    function test_longGap_hourlyDailyAndOneUpdateCreditTheSameMonth() public {
        _open(_config(1));
        _fivePercent(true, 150_000);
        _season(true);
        _cadences(true, 1000e6 + 5, [uint256(1 hours), 6 hours, 1 days, 30 days], 30 days);
    }

    function test_zeroFee_everyCadenceCreditsTheSameIndex() public {
        _open(_config(1));
        _fivePercent(true, 0);
        _season(true);
        Horizon[4] memory h = _cadences(true, 1000e6 + 3, _hourCadences(), 3600);

        for (uint256 i; i < 4; ++i) {
            assertEq(h[i].cut, 0, "a zero fee takes no cut");
            assertApproxEqAbs(h[i].credited, h[3].credited, h[i].dust + h[3].dust, "the credit is cadence-free");
        }
    }

    function test_feeAtTheCap_everyCadenceCreditsTheSuppliersTheRest() public {
        _open(_config(1));
        _fivePercent(true, 900_000);
        _season(true);
        Horizon[4] memory h = _cadences(true, 1000e6 + 3, _hourCadences(), 3600);

        assertGt(h[3].cut, h[3].credited, "at the cap the protocol takes most of one update");
        assertGe(h[0].credited * 10 + 10 * h[0].dust, h[0].owed, "the suppliers keep at least their tenth");
    }

    function test_fullRepay_theResetKeepsTheIndexAndLeavesOnlyTheDust() public {
        _open(_config(1));
        _fivePercent(true, 150_000);
        _accrue(true, 1 days);
        LoanId id = _borrowAt(true, 1000e6 + 9, 100);
        for (uint256 i; i < 600; ++i) {
            _accrue(true, 1);
        }
        _repayLoan(true, id);
        Book memory repaid = _book(true);
        int256 uncredited = _uncredited(true);
        assertGt(repaid.carry, 0, "setup: the repaid book left a carried fraction");

        _accrue(true, 1);

        Book memory reset = _book(true);
        assertEq(reset.carry, 0, "the reset writes the carried fraction off with the book");
        assertEq(_ledger(true).interestMultiplier, RAY, "the full unwind resets the multiplier");
        assertEq(reset.supplyIndex, repaid.supplyIndex, "the reset never moves the index");
        assertEq(reset.fees, repaid.fees, "a fully repaid side has no unrealized cut left to write off");
        assertEq(_uncredited(true), uncredited, "the reset moves no value");
        assertLe(uncredited, int256(_dust(600, reset.tss) + 2), "the whole cycle leaves only the dust");
    }

    function test_liquidation_theJuniorIsChargedExactlyWhatTheIndexCredited() public {
        _open(_config(1));
        _rates(true, 150_000, 100_000, 0, 0);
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
        uint256 survivingNet = _receivable(true);
        uint256 charged = juniorBefore - _lpBasis(true) - res.totalAmount0;
        assertApproxEqAbs(
            charged + survivingNet, credited, 6, "the junior pays the dead interest the index credited, no more"
        );
        assertLe(_uncredited(true) - uncreditedStart, 6, "the pass leaves no uncredited value behind");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_frontedExits_reachTheReceivableAndTheRepayUnwindsThemWithoutAWriteOff() public {
        _open(Config({ dec0: 8, dec1: 18, genesis0: 50e8 + 7, genesis1: 3_000_000e18 }));
        _zeroFees();
        _rates(true, 150_000, 100_000, 0, 0);
        _lend(senior, true, 1e8 + 3);
        LoanId id = _borrowAt(true, 0.01e8 + 1, 300);
        for (uint256 i; i < 3600; ++i) {
            _accrue(true, 1);
        }
        uint256 receivable = _receivable(true);
        assertGt(receivable, 950, "an hour at 1,000% on 0.01 WBTC owes the suppliers their 85% of over 1,100 sat");

        assertGt(_unlendAll(senior, true), 1e8 + 3, "the senior is paid its credited interest");
        uint256 lpTokens = _lpBalance(lp);
        _burn(lp, lpTokens - lpTokens / 100);
        _assertBacked(true);

        uint256 front = _ledger(true).frontedYield;
        assertGt(front * 100, receivable * 98, "the exits fronted nearly the whole receivable");
        assertLe(front, _receivable(true), "the front stays inside the receivable");
        uint256 juniorBefore = _lpBasis(true);

        _repayLoan(true, id);

        _assertBacked(true);
        assertEq(_ledger(true).frontedYield, 0, "the repay cash unwinds the whole front");
        assertGe(_lpBasis(true), juniorBefore, "no part of the front is written off the junior");
        (uint128 paid,) = _burn(lp, _lpBalance(lp));
        assertGt(paid, 0, "the last LP exits in cash");
        _assertBacked(true);
        assertLe(_uncredited(true), int256(_dust(3600, _book(true).tss) + 4), "the unwind leaves only the dust");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_preview_supplyIndexAndExitValueMatchExecution() public {
        _open(_config(1));
        _fivePercent(true, 150_000);
        _lend(senior, true, 250_000e6 + 13);
        _borrowAt(true, 1000e6 + 1, 100);
        for (uint256 i; i < 300; ++i) {
            _accrue(true, 1);
        }
        vm.warp(vm.getBlockTimestamp() + 37);
        uint256 previewedIndex = ipair.previewYieldAccumulator(false);
        (,, uint256 previewedValue) = ipair.getSupplyPosition(senior, true);
        uint128 previewedMax = ipair.getMaxUnlendShares(senior, true);
        (, uint128 held,) = ipair.getSupplyPosition(senior, true);

        uint256 paid = _unlendAll(senior, true);

        assertEq(_ledger(true).supplyIndex, previewedIndex, "the previewed index is the executed index");
        assertEq(paid, previewedValue, "the previewed exit value is the executed payout");
        assertEq(previewedMax, held, "the sizer admits the whole position it pays");
    }

    function testFuzz_accrual_randomCadencesCreditTheOwedInterestNetOfTheCut(
        uint256 seed,
        uint8 pick,
        uint128 amount,
        uint24 feePips
    ) public {
        bool isToken0 = _openPick(pick);
        _fivePercent(isToken0, uint24(bound(feePips, 0, 900_000)));
        _season(isToken0);
        amount = uint128(bound(amount, uint256(_minOrder(isToken0)) * 10, _ledger(isToken0).pricingReserve / 50));
        int256 before = _uncredited(isToken0);
        LoanId id = _borrowAt(isToken0, amount, 100);

        uint256 k = 1 + seed % 40;
        for (uint256 i; i < k; ++i) {
            _accrueChecked(isToken0, _cadence(seed, i));
        }
        _repayLoan(isToken0, id);
        _assertBacked(isToken0);

        uint256 dust = _dust(k, _book(isToken0).tss) + 2;
        assertLe(_uncredited(isToken0) - before, int256(dust), "a full repay leaves no uncredited cash past the dust");
    }

    function testFuzz_accrual_randomCadencesBookTheProtocolItsExactShare(
        uint256 seed,
        uint8 pick,
        uint128 amount,
        uint24 feePips
    ) public {
        bool isToken0 = _openPick(pick);
        uint24 fee = uint24(bound(feePips, 0, 900_000));
        _fivePercent(isToken0, fee);
        _season(isToken0);
        amount = uint128(bound(amount, uint256(_minOrder(isToken0)) * 10, _ledger(isToken0).pricingReserve / 50));
        _borrowAt(isToken0, amount, 100);
        Book memory start = _book(isToken0);

        Horizon memory h;
        h.steps = 1 + seed % 40;
        for (uint256 i; i < h.steps; ++i) {
            vm.warp(vm.getBlockTimestamp() + _cadence(seed, i));
            ProjectedSide memory p = pair.projectedSide(isToken0);
            _accrue(isToken0, 0);
            assertEq(p.interestCutFraction, _ledger(isToken0).interestCutFraction, "the previewed carry is accrued");
            assertEq(p.unrealizedInterestCut, _ledger(isToken0).unrealizedInterestCut, "the previewed cut is booked");
        }
        Book memory end = _book(isToken0);
        h.cut = end.fees - start.fees;
        _assertProtocolShare(h, start, end, fee);
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_accrual_highUtilizationRandomCadencesCreditTheOwedAndBookTheProtocolItsExactShare(
        uint256 seed,
        uint8 pick,
        uint256 utilizationSeed,
        uint24 feePips
    ) public {
        bool isToken0 = _openPick(pick);
        uint24 fee = uint24(bound(feePips, 0, 900_000));
        _fivePercent(isToken0, fee);
        _season(isToken0);
        int256 before = _uncredited(isToken0);
        uint256 target = bound(utilizationSeed, 5000, 9800);
        assertGe(_borrowUpTo(isToken0, target) + 100, target, "the book reaches the drawn utilization");
        _assertSteepAccrualIsExact(isToken0, seed, fee, before);
    }

    function test_accrual_atNinetyFivePercentUtilizationEveryCadenceCreditsTheOwedAndBooksTheExactShare() public {
        bool isToken0 = _openPick(0);
        _fivePercent(isToken0, 150_000);
        _season(isToken0);
        int256 before = _uncredited(isToken0);
        assertGe(_borrowUpTo(isToken0, 9500), 9400, "the book sits past the rate curve's kink");
        _assertSteepAccrualIsExact(isToken0, 7, 150_000, before);
    }

    function _assertSteepAccrualIsExact(bool isToken0, uint256 seed, uint24 fee, int256 before) internal {
        Book memory start = _book(isToken0);
        Horizon memory h;
        uint256 elapsed;
        for (uint256 i; i < 1 + seed % 40 && elapsed < 30 days; ++i) {
            uint256 step = _cadence(seed, i);
            _accrueChecked(isToken0, step);
            elapsed += step;
            ++h.steps;
        }
        Book memory end = _book(isToken0);
        h.cut = end.fees - start.fees;
        _assertProtocolShare(h, start, end, fee);
        for (uint256 i; i < loans.length; ++i) {
            _repayInFull(isToken0, loans[i]);
        }
        _assertBacked(isToken0);
        uint256 dust = _dust(h.steps, _book(isToken0).tss) + loans.length
            + FixedPointMathLib.divUp(loans.length * start.multiplier, RAY) - 1;
        assertLe(_uncredited(isToken0) - before, int256(dust), "the unwound steep book leaves no uncredited cash");
    }

    function _borrowUpTo(bool isToken0, uint256 targetBps) internal returns (uint256 utilizationBps_) {
        for (uint256 i; i < 40; ++i) {
            uint256 want = ipair.getSideCap(isToken0) * targetBps / 10_000;
            uint256 borrowed = _ledger(isToken0).totalBorrowed;
            if (borrowed >= want) break;
            int16 offset = int16(int256(40 + 10 * i));
            (uint256 onTick, uint256 inRange) = ipair.getAvailableBorrow(_loanTick(isToken0, offset), isToken0);
            uint256 amount = FixedPointMathLib.min(want - borrowed, FixedPointMathLib.min(onTick, inRange));
            if (amount < uint256(_minOrder(isToken0)) * 10) continue;
            loans.push(_borrowAt(isToken0, uint128(amount), offset));
        }
        utilizationBps_ = _ledger(isToken0).totalBorrowed * 10_000 / ipair.getSideCap(isToken0);
    }

    function _repayInFull(bool isToken0, LoanId id) internal {
        uint128 principal = ipair.getLoan(id).amount;
        _token(isToken0)
            .mint(borrower, SupplyIndex._aggregateDebt(ipair.getLoan(id).scaledDebt, _book(isToken0).multiplier) + 1);
        vm.prank(borrower);
        _token(isToken0).approve(address(pair), type(uint256).max);
        assertTrue(this.repayFor(id, principal), "the full repay settles a live loan");
        assertFalse(ipair.getIsLoanActive(id), "the full repay closes the loan");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lifecycle_repayAndExitSequencesStayBackedAndLeaveOnlyTheDust(uint256 seed, uint8 pick) public {
        Run memory r;
        r.isToken0 = _openPick(pick);
        r.seed = seed;
        _fivePercent(r.isToken0, uint24(seed % 900_001));
        _season(r.isToken0);
        _lend(senior, r.isToken0, uint128(_ledger(r.isToken0).pricingReserve / (2 + (seed >> 16) % 8)));
        r.uncreditedStart = _uncredited(r.isToken0);
        r.count = 8 + (seed >> 24) % 17;
        for (uint256 i; i < r.count; ++i) {
            _op(r, uint256(keccak256(abi.encode(seed, i))));
            _assertBacked(r.isToken0);
        }
        for (uint256 i; i < loans.length; ++i) {
            if (ipair.getIsLoanActive(loans[i])) _repayLoan(r.isToken0, loans[i]);
            ++r.events;
        }
        _accrue(r.isToken0, 1);
        ++r.steps;
        (, uint128 held,) = ipair.getSupplyPosition(senior, r.isToken0);
        if (held != 0) _unlendAll(senior, r.isToken0);
        _assertBacked(r.isToken0);

        uint256 dust = _dust(r.steps, _book(r.isToken0).tss) + 4 * r.events + 2;
        assertLe(
            _uncredited(r.isToken0) - r.uncreditedStart,
            int256(dust),
            "the unwound lifecycle leaves no uncredited cash past the dust"
        );
    }

    function _op(Run memory r, uint256 word) internal {
        uint256 kind = word % 6;
        if (kind == 0) {
            _tryBorrow(r, word);
        } else if (kind == 1) {
            _accrueChecked(r.isToken0, _cadence(word, 0));
            ++r.steps;
        } else if (kind == 2 || kind == 3) {
            _tryRepay(r, word, kind == 3);
        } else if (kind == 4) {
            _exitAtTheSizer(r);
        } else {
            _lend(senior, r.isToken0, uint128(uint256(_minOrder(r.isToken0)) * (10 + (word >> 8) % 1000)));
            ++r.events;
        }
    }

    function _tryBorrow(Run memory r, uint256 word) internal {
        if (loans.length >= 6) return;
        uint256 cap = _ledger(r.isToken0).pricingReserve / 20;
        uint256 floor = uint256(_minOrder(r.isToken0)) * 10;
        if (cap <= floor) return;
        uint128 amount = uint128(floor + (word >> 8) % (cap - floor));
        int24 tick = _loanTick(r.isToken0, int16(uint16(20 + (word >> 72) % 280)));
        _token(!r.isToken0).mint(borrower, type(uint128).max / 8);
        vm.prank(borrower);
        _token(!r.isToken0).approve(address(pair), type(uint256).max);
        try this.borrowFor(r.isToken0, amount, tick) returns (LoanId id) {
            loans.push(id);
            ++r.events;
        } catch { }
    }

    function borrowFor(bool isToken0, uint128 amount, int24 tick) external returns (LoanId id_) {
        vm.prank(borrower);
        (id_,) = ipair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }

    function _tryRepay(Run memory r, uint256 word, bool whole) internal {
        if (loans.length == 0) return;
        uint256 i = (word >> 8) % loans.length;
        if (!ipair.getIsLoanActive(loans[i])) return;
        uint128 principal = ipair.getLoan(loans[i]).amount;
        uint128 amount = whole ? principal : principal / 2;
        _token(r.isToken0).mint(borrower, uint256(principal) * 3 + 1e18);
        vm.prank(borrower);
        _token(r.isToken0).approve(address(pair), type(uint256).max);
        try this.repayFor(loans[i], amount) {
            ++r.events;
        } catch { }
    }

    function repayFor(LoanId id, uint128 amount) external returns (bool success_) {
        vm.prank(borrower);
        (success_,) = ipair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
    }

    function _exitAtTheSizer(Run memory r) internal {
        uint128 shares = ipair.getMaxUnlendShares(senior, r.isToken0);
        if (shares == 0) return;
        uint256 previewedIndex = ipair.previewYieldAccumulator(!r.isToken0);
        vm.prank(senior);
        (uint256 paid,) = ipair.unlendShares(r.isToken0, shares, address(0));
        assertEq(_ledger(r.isToken0).supplyIndex, previewedIndex, "the previewed index is the executed index");
        assertEq(paid, SupplyIndex._toUnderlying(shares, previewedIndex), "the exit pays the previewed share value");
        ++r.events;
    }

    function _accrueChecked(bool isToken0, uint256 step) internal {
        Book memory start = _book(isToken0);
        vm.warp(vm.getBlockTimestamp() + step);
        uint256 previewedIndex = ipair.previewYieldAccumulator(!isToken0);
        _accrue(isToken0, 0);
        Book memory end = _book(isToken0);
        assertEq(end.supplyIndex, previewedIndex, "the previewed index is the accrued index");
        if (end.tss != start.tss || end.debt < start.debt) return;
        uint256 owed = end.debt - start.debt;
        _assertStepSplit(owed, end.claims - start.claims, start, end, _dust(1, end.tss));
    }

    function _cadence(uint256 seed, uint256 i) internal pure returns (uint256 step_) {
        uint256 word = uint256(keccak256(abi.encode(seed, i, "cadence")));
        uint256 kind = word % 5;
        if (kind == 0) return 1;
        if (kind == 1) return 12;
        if (kind == 2) return 60;
        if (kind == 3) return 1 + (word >> 8) % 3600;
        step_ = 1 days + (word >> 8) % 29 days;
    }

    function _openPick(uint8 pick) internal returns (bool isToken0_) {
        uint256 p = pick % 4;
        if (p == 0) {
            _open(_config(1));
            return true;
        }
        if (p == 1) {
            _open(_config(3));
            return false;
        }
        if (p == 2) {
            _open(_config(4));
            return true;
        }
        _open(_config(0));
        isToken0_ = true;
    }
}
