// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowMultipleParams,
    BorrowParams,
    LiquidationResult,
    LoanParams,
    PairToken
} from "../../src/UniPoolTypes.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { Ledger } from "../integration/UniPoolPairSwapFill.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { HumanSpecLendFixture } from "./HumanSpecLend.t.sol";
import { HumanSpecRepayLiquidationFixture } from "./HumanSpecRepayLiquidation.t.sol";

library HumanSpecProtocolRoundingCases {
    uint256 internal constant CASES = 20;
    uint256 internal constant CURVES = 10;

    function decimalsOf(uint256 i) internal pure returns (uint8 decimals0_, uint8 decimals1_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256 pick = (i % CURVES + 2 * (i / CURVES)) % 5;
        (decimals0_, decimals1_) = (decimals[pick][0], decimals[pick][1]);
    }

    function curveOf(uint256 i) internal pure returns (uint256 curve_) {
        curve_ = i % CURVES;
    }

    function isToken0Of(uint256 i) internal pure returns (bool isToken0_) {
        isToken0_ = (i % CURVES / 2 + i / CURVES) % 2 == 0;
    }

    function lendBorrowBpsOf(uint256 i) internal pure returns (uint16 bps_) {
        uint16[4] memory rates = [uint16(0), 1, 100, 10_000];
        bps_ = rates[(i % CURVES + i / CURVES) % 4];
    }

    function loanFeePipsOf(uint256 i) internal pure returns (uint24 pips_) {
        uint24[5] memory fees = [uint24(1), 7, 100, 777, 100_000];
        pips_ = fees[(i % CURVES + 3 * (i / CURVES)) % 5];
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecProtocolRoundingBorrowTest is HumanSpecLendFixture {
    uint256 internal constant SLICES = 12;

    struct Read {
        uint256 fees;
        int256 ownerless;
        uint256 skimmable;
        uint256 balance;
    }

    struct World {
        uint256 ops;
        uint256 inexact;
        uint256 paid;
        uint256 booked;
        int256 kept;
        int256 skimmable;
    }

    struct Tally {
        uint256 cases;
        uint256 token1;
        uint256 ops;
        uint256 inexact;
        uint256 slicesPaidMore;
        uint256 slicesBookedLess;
        uint256 dustSliced;
        uint256 dustBatched;
        uint256[4] rates;
    }

    function _shape(uint256 i) internal pure returns (Shape memory s_) {
        (uint8 d0, uint8 d1) = HumanSpecProtocolRoundingCases.decimalsOf(i);
        s_ = Shape({
            tier: _matrixTier(i % CURVES + 3 * (i / CURVES)),
            curve: HumanSpecProtocolRoundingCases.curveOf(i),
            fee: uint8((i % CURVES + i / CURVES) % 4),
            decimals0: d0,
            decimals1: d1
        });
    }

    function _read(bool collateralIsToken0) internal view returns (Read memory r_) {
        (uint256 f0, uint256 f1) = _p().getAccumulatedProtocolFees();
        r_.fees = collateralIsToken0 ? f0 : f1;
        (r_.ownerless, r_.skimmable) = _p().getRoundingSurplus(collateralIsToken0);
        r_.balance = (collateralIsToken0 ? token0 : token1).balanceOf(theBorrower);
    }

    function _judge(World memory w, Read memory b, Read memory a, uint256 collateral, string memory what) internal {
        uint256 paid = b.balance - a.balance - collateral;
        uint256 booked = a.fees - b.fees;
        int256 kept = a.ownerless - b.ownerless;
        assertLe(booked, paid, string.concat(what, ": the protocol books no more than the borrower pays"));
        assertLe(paid - booked, 1, string.concat(what, ": the fee's two roundings are one unit apart at most"));
        assertEq(
            kept,
            int256(paid - booked),
            string.concat(what, ": the unit the protocol does not book lands in the ownerless surplus")
        );
        assertLe(
            int256(a.skimmable) - int256(b.skimmable), kept, string.concat(what, ": the skim reads no more than it")
        );
        ++w.ops;
        if (paid != booked) ++w.inexact;
        w.paid += paid;
        w.booked += booked;
        w.kept += kept;
        w.skimmable += int256(a.skimmable) - int256(b.skimmable);
        _check(what);
    }

    function _singles(bool isToken0, LoanParams[] memory lps) internal returns (World memory w_) {
        for (uint256 k; k < lps.length; ++k) {
            BorrowParams memory bp = BorrowParams({
                isToken0: isToken0, loanParams: lps[k], owner: theBorrower, to: theBorrower, callbackData: ""
            });
            Read memory b = _read(!isToken0);
            vm.prank(theBorrower);
            (, uint128 collateral, bytes memory batch) = pair.borrow(bp);
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            _judge(w_, b, _read(!isToken0), collateral, "a single borrow");
        }
    }

    function _batch(bool isToken0, LoanParams[] memory lps) internal returns (World memory w_) {
        BorrowMultipleParams memory mp = BorrowMultipleParams({
            isToken0: isToken0, loanParams: lps, owner: theBorrower, to: theBorrower, callbackData: ""
        });
        Read memory b = _read(!isToken0);
        vm.prank(theBorrower);
        (, uint128 collateral, bytes memory batch) = pair.borrow(mp);
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        _judge(w_, b, _read(!isToken0), collateral, "a batch borrow");
    }

    function _slices(bool isToken0, BorrowParams memory bp) internal view returns (LoanParams[] memory lps_) {
        uint256 minAmount = _minAmount(isToken0);
        uint256 n = FixedPointMathLib.min(SLICES, bp.loanParams.amountOut / (minAmount + SLICES * 8));
        if (n < 2) return lps_;
        uint256 slice = bp.loanParams.amountOut / n;
        lps_ = new LoanParams[](n);
        for (uint256 k; k < n; ++k) {
            lps_[k] = LoanParams({
                amountOut: uint128(slice + 7 * k + 1),
                liquidationTick: bp.loanParams.liquidationTick,
                maxCollateralIn: type(uint128).max
            });
        }
    }

    function _feeCase(uint256 i, Tally memory t) internal {
        bool isToken0 = HumanSpecProtocolRoundingCases.isToken0Of(i);
        _openSeasoned(_shape(i));
        factory.setLendBorrowBps(HumanSpecProtocolRoundingCases.lendBorrowBpsOf(i), _pairList());
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setProtocolLoanFeePips(HumanSpecProtocolRoundingCases.loanFeePipsOf(i), tokens);
        pair.stabilize();
        (bool found, BorrowParams memory bp) = _loanWithRoom(theBorrower, isToken0, 400 * _unit(isToken0));
        assertTrue(found, string.concat("no room to borrow on ", _shapeName(_shape(i))));
        LoanParams[] memory lps = _slices(isToken0, bp);
        assertGe(lps.length, 2, string.concat("no room for several loans on ", _shapeName(_shape(i))));
        uint256 snap = vm.snapshotState();
        World memory sliced = _singles(isToken0, lps);
        vm.revertToState(snap);
        World memory batched = _batch(isToken0, lps);
        vm.revertToStateAndDelete(snap);
        assertLe(sliced.booked, batched.booked, "slicing a borrow never books the protocol more than one batch");
        assertLe(batched.paid, sliced.paid, "slicing a borrow never charges the borrower less than one batch");
        assertEq(sliced.kept, int256(sliced.paid - sliced.booked), "the sliced borrows' dust is all in the surplus");
        assertEq(batched.kept, int256(batched.paid - batched.booked), "the batch's dust is all in the surplus");
        _logFeeCase(i, lps.length, sliced, batched);
        _tallyFeeCase(i, t, sliced, batched);
    }

    function _logFeeCase(uint256 i, uint256 n, World memory sliced, World memory batched) internal view {
        console2.log(
            string.concat(
                "LOANFEE|",
                _shapeName(_shape(i)),
                HumanSpecProtocolRoundingCases.isToken0Of(i) ? "|token0 borrowed" : "|token1 borrowed",
                "|lendBorrowBps ",
                vm.toString(uint256(HumanSpecProtocolRoundingCases.lendBorrowBpsOf(i))),
                "|fee pips ",
                vm.toString(uint256(HumanSpecProtocolRoundingCases.loanFeePipsOf(i))),
                "|loans ",
                vm.toString(n)
            )
        );
        console2.log(
            string.concat(
                "LOANFEE|one by one: paid ",
                vm.toString(sliced.paid),
                " booked ",
                vm.toString(sliced.booked),
                " surplus +",
                vm.toString(sliced.kept),
                " skimmable ",
                vm.toString(sliced.skimmable),
                "|one batch: paid ",
                vm.toString(batched.paid),
                " booked ",
                vm.toString(batched.booked),
                " surplus +",
                vm.toString(batched.kept)
            )
        );
    }

    function _tallyFeeCase(uint256 i, Tally memory t, World memory sliced, World memory batched) internal pure {
        ++t.cases;
        if (!HumanSpecProtocolRoundingCases.isToken0Of(i)) ++t.token1;
        t.ops += sliced.ops + batched.ops;
        t.inexact += sliced.inexact + batched.inexact;
        if (sliced.paid > batched.paid) ++t.slicesPaidMore;
        if (sliced.booked < batched.booked) ++t.slicesBookedLess;
        t.dustSliced += uint256(sliced.kept);
        t.dustBatched += uint256(batched.kept);
        uint16 rate = HumanSpecProtocolRoundingCases.lendBorrowBpsOf(i);
        for (uint256 k; k < 4; ++k) {
            if ([uint16(0), 1, 100, 10_000][k] == rate) ++t.rates[k];
        }
    }

    function test_openingFee_protocolBooksItRoundedDown_theUnitGoesToTheSurplus_slicedAndBatched_everyCurve() public {
        Tally memory t;
        for (uint256 i; i < HumanSpecProtocolRoundingCases.CASES; ++i) {
            uint256 root = vm.snapshotState();
            _feeCase(i, t);
            vm.revertToStateAndDelete(root);
        }
        console2.log("LOANFEE|operations", t.ops);
        console2.log("LOANFEE|inexact fees", t.inexact);
        console2.log("LOANFEE|cases where the slices paid more than the batch", t.slicesPaidMore);
        console2.log("LOANFEE|dust to the surplus, one by one", t.dustSliced);
        console2.log("LOANFEE|dust to the surplus, batched", t.dustBatched);
        assertEq(t.cases, HumanSpecProtocolRoundingCases.CASES, "a case was lost");
        assertEq(t.token1, HumanSpecProtocolRoundingCases.CASES / 2, "the token1 cases moved");
        for (uint256 k; k < 4; ++k) {
            assertGt(t.rates[k], 0, "a lendBorrowBps setting lost its cases");
        }
        assertEq(t.inexact, t.ops, "every fee of the matrix is inexact and leaves the protocol one unit short of it");
        assertGt(t.slicesPaidMore, 0, "no case where the old rule booked the protocol more for slicing");
        assertEq(t.dustSliced + t.dustBatched, t.inexact, "every inexact fee leaves exactly one unit in the surplus");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecProtocolRoundingLiquidationTest is HumanSpecRepayLiquidationFixture {
    uint256 internal constant LOANS = 6;
    uint256 internal constant MAX_SLICES = 24;

    struct Side {
        Ledger l;
        uint256 realized;
        uint256 debt;
        uint256 claim;
        int256 ownerless;
    }

    struct Outcome {
        uint256 passes;
        uint256 ticks;
        uint256 pot;
        uint256 scaledBorrow;
        uint256 totalBorrowed;
        uint256 rest;
        uint256 parked;
        uint256 inexact;
        uint256 seniorLess;
        int256 kept;
        uint256[6] example;
    }

    struct Tally {
        uint256 cases;
        uint256 token1;
        uint256 passes;
        uint256 slicedPasses;
        uint256 parkedSlices;
        uint256 inexact;
        uint256 rest;
        uint256 sameEnd;
        uint256 slicesBookedLess;
        uint256 seniorLess;
        uint256[4] rates;
    }

    function _shape(uint256 i) internal pure returns (Shape memory s_) {
        (uint8 d0, uint8 d1) = HumanSpecProtocolRoundingCases.decimalsOf(i);
        s_ = Shape({
            tier: _matrixTier(i % CURVES + 3 * (i / CURVES)),
            curve: HumanSpecProtocolRoundingCases.curveOf(i),
            fee: 0,
            decimals0: d0,
            decimals1: d1
        });
    }

    function _ledgerOf(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _side(bool isToken0) internal view returns (Side memory s_) {
        s_.l = _ledgerOf(isToken0);
        s_.realized = _p().getRealizedFeeReserve(isToken0);
        s_.debt = SupplyIndex._aggregateDebt(s_.l.scaledBorrow, s_.l.interestMultiplier);
        s_.claim = SupplyIndex._lpPricingBasis(
            s_.l.reserveShares, s_.l.supplyIndex, s_.l.reserveDust, s_.l.reserveDustFraction
        );
        (s_.ownerless,) = _p().getRoundingSurplus(isToken0);
    }

    function _unpaid(Side memory s) internal pure returns (uint256 unpaid_) {
        if (s.l.totalBorrowed != 0) unpaid_ = s.debt - FixedPointMathLib.min(s.debt, s.l.totalBorrowed);
    }

    function _judgePass(bool isToken0, Side memory b, Side memory a, uint256 principal, uint256 ticks, Outcome memory o)
        internal
    {
        uint256 cutBefore = b.l.unrealizedInterestCut;
        uint256 unpaidBefore = _unpaid(b);
        uint256 unpaidAfter = _unpaid(a);
        uint256 cutAfter = a.l.unrealizedInterestCut;
        assertEq(a.realized, b.realized, "a liquidation leaves the protocol's realized fees where they were");
        assertEq(a.l.protocolFeesAccumulated, a.realized + cutAfter, "the protocol's pot is its realized fees and cut");
        assertLe(
            cutAfter * unpaidBefore,
            cutBefore * unpaidAfter,
            "the protocol keeps no more than its exact share of the surviving interest"
        );
        uint256 written = b.l.protocolFeesAccumulated - a.l.protocolFeesAccumulated;
        if (b.l.totalSupplyShares > b.l.reserveShares) {
            uint256 netted = principal + (unpaidBefore - unpaidAfter) - (b.claim - a.claim);
            assertLe(
                netted * unpaidBefore,
                cutBefore * (unpaidBefore - unpaidAfter),
                "the LPs' loss nets no more than the exact dead cut: they never keep the protocol's unit"
            );
            assertGe(written, netted, "the pot loses at least what the LPs' loss nets");
            assertLe(written - netted, ticks, "one unit per pass at most is left between the protocol and the LPs");
            o.rest += written - netted;
            if (o.example[1] == 0 && written != netted) {
                o.example = [cutBefore, unpaidBefore, unpaidAfter, cutAfter, netted, written];
            }
        } else {
            ++o.seniorLess;
        }
        if ((cutBefore * unpaidAfter) % FixedPointMathLib.max(unpaidBefore, 1) != 0) ++o.inexact;
        o.kept += a.ownerless - b.ownerless;
        _check(isToken0 ? "after a token0 liquidation" : "after a token1 liquidation");
    }

    function _pass(bool isToken0, uint256 iter, Outcome memory o) internal returns (bool settled_) {
        Side memory b = _side(isToken0);
        vm.prank(dave);
        LiquidationResult memory r = pair.liquidate(iter);
        uint256 ticks = isToken0 ? r.liquidatedTicks0 : r.liquidatedTicks1;
        assertEq(isToken0 ? r.liquidatedTicks1 : r.liquidatedTicks0, 0, "the other side holds no loan");
        if (ticks == 0) return false;
        settled_ = true;
        _judgePass(isToken0, b, _side(isToken0), isToken0 ? r.totalAmount0 : r.totalAmount1, ticks, o);
        ++o.passes;
        o.ticks += ticks;
        if (isToken0 ? r.parked0 : r.parked1) ++o.parked;
        Ledger memory a = _ledgerOf(isToken0);
        (o.pot, o.scaledBorrow, o.totalBorrowed) = (a.protocolFeesAccumulated, a.scaledBorrow, a.totalBorrowed);
    }

    function _book(bool isToken0) internal returns (bool ok_) {
        _setLendFactor(isToken0, 30_000);
        _maxRates(isToken0);
        _lend(theLender, isToken0, _reserve(isToken0) / 10);
        uint256 minAmount = _minAmount(isToken0);
        int24 base = _borrowBase(isToken0);
        uint256 placed;
        for (int24 j = 2; j < 160 && placed < LOANS; j += 2) {
            uint256 room = _availableBorrow(base + j, isToken0);
            uint256 amount = FixedPointMathLib.min(_reserve(isToken0) / 300, room / 2) + 13 * placed + 1;
            if (amount < 2 * minAmount || amount > room) continue;
            (bool ok,) = _borrowAt(theBorrower, isToken0, amount, base + j);
            if (ok) ++placed;
        }
        ok_ = placed >= 2;
    }

    function _ageUntilSeveralDue(bool isToken0) internal returns (uint256 due_) {
        for (uint256 i; i < 160 && due_ < 2; ++i) {
            uint256 step = _ageStep(isToken0);
            if (step == 0) break;
            _nextBlock(step);
            LiquidationResult memory r = _probe();
            due_ = isToken0 ? r.liquidatedTicks0 : r.liquidatedTicks1;
        }
    }

    function _liqCase(uint256 i, Tally memory t) internal {
        bool isToken0 = HumanSpecProtocolRoundingCases.isToken0Of(i);
        _openFresh(_shape(i), 100_000, 50_000);
        factory.setLendBorrowBps(HumanSpecProtocolRoundingCases.lendBorrowBpsOf(i), _pairList());
        assertTrue(_book(isToken0), string.concat("the loans did not land on ", _shapeName(_shape(i))));
        assertGe(_ageUntilSeveralDue(isToken0), 1, string.concat("no loan came due on ", _shapeName(_shape(i))));
        pair.updateState();
        uint256 snap = vm.snapshotState();
        Outcome memory whole;
        assertTrue(_pass(isToken0, 1000, whole), "the whole walk settled nothing");
        vm.revertToState(snap);
        Outcome memory sliced;
        for (uint256 k; k < MAX_SLICES && _pass(isToken0, 1, sliced); ++k) { }
        vm.revertToStateAndDelete(snap);
        if (sliced.scaledBorrow == whole.scaledBorrow && sliced.totalBorrowed == whole.totalBorrowed) {
            ++t.sameEnd;
            assertLe(sliced.pot, whole.pot, "slicing a liquidation never leaves the protocol more than one walk");
            if (sliced.pot < whole.pot) ++t.slicesBookedLess;
        }
        _logLiqCase(i, whole, sliced);
        _logExample(whole);
        _tallyLiqCase(i, t, whole, sliced);
    }

    function _logLiqCase(uint256 i, Outcome memory whole, Outcome memory sliced) internal view {
        console2.log(
            string.concat(
                "LIQCUT|",
                _shapeName(_shape(i)),
                HumanSpecProtocolRoundingCases.isToken0Of(i) ? "|token0 borrowed" : "|token1 borrowed",
                "|lendBorrowBps ",
                vm.toString(uint256(HumanSpecProtocolRoundingCases.lendBorrowBpsOf(i)))
            )
        );
        console2.log(
            string.concat(
                "LIQCUT|whole: ticks ",
                vm.toString(whole.ticks),
                " unit to the surplus ",
                vm.toString(whole.rest),
                " ownerless ",
                vm.toString(whole.kept),
                " pot ",
                vm.toString(whole.pot),
                "|sliced: passes ",
                vm.toString(sliced.passes),
                " units to the surplus ",
                vm.toString(sliced.rest),
                " ownerless ",
                vm.toString(sliced.kept),
                " pot ",
                vm.toString(sliced.pot)
            )
        );
    }

    function _logExample(Outcome memory o) internal pure {
        if (o.example[1] == 0) return;
        console2.log(
            string.concat(
                "LIQCUT|example: cut ",
                vm.toString(o.example[0]),
                " on unpaid ",
                vm.toString(o.example[1]),
                " -> ",
                vm.toString(o.example[2]),
                ": exact surviving cut ",
                vm.toString(o.example[0] * o.example[2] / o.example[1]),
                " + ",
                vm.toString(o.example[0] * o.example[2] % o.example[1]),
                "/",
                vm.toString(o.example[1]),
                ", protocol keeps ",
                vm.toString(o.example[3]),
                ", pot written off ",
                vm.toString(o.example[5]),
                ", LPs' loss nets ",
                vm.toString(o.example[4]),
                ", to the surplus ",
                vm.toString(o.example[5] - o.example[4])
            )
        );
    }

    function _tallyLiqCase(uint256 i, Tally memory t, Outcome memory whole, Outcome memory sliced) internal pure {
        ++t.cases;
        if (!HumanSpecProtocolRoundingCases.isToken0Of(i)) ++t.token1;
        t.passes += whole.passes + sliced.passes;
        t.slicedPasses += sliced.passes;
        t.parkedSlices += sliced.parked;
        t.inexact += whole.inexact + sliced.inexact;
        t.rest += whole.rest + sliced.rest;
        t.seniorLess += whole.seniorLess + sliced.seniorLess;
        uint16 rate = HumanSpecProtocolRoundingCases.lendBorrowBpsOf(i);
        for (uint256 k; k < 4; ++k) {
            if ([uint16(0), 1, 100, 10_000][k] == rate) ++t.rates[k];
        }
    }

    function test_liquidation_protocolKeepsItsSurvivingCutRoundedDown_theLpsNeverItsUnit_slicedAndWhole_everyCurve()
        public
    {
        Tally memory t;
        for (uint256 i; i < HumanSpecProtocolRoundingCases.CASES; ++i) {
            uint256 root = vm.snapshotState();
            _liqCase(i, t);
            vm.revertToStateAndDelete(root);
        }
        console2.log("LIQCUT|passes", t.passes);
        console2.log("LIQCUT|sliced passes", t.slicedPasses);
        console2.log("LIQCUT|sliced passes leaving the side parked", t.parkedSlices);
        console2.log("LIQCUT|inexact splits", t.inexact);
        console2.log("LIQCUT|units left to the surplus", t.rest);
        console2.log("LIQCUT|cases where slicing ended where the walk did", t.sameEnd);
        console2.log("LIQCUT|passes without a senior book", t.seniorLess);
        assertEq(t.cases, HumanSpecProtocolRoundingCases.CASES, "a case was lost");
        assertEq(t.token1, HumanSpecProtocolRoundingCases.CASES / 2, "the token1 cases moved");
        for (uint256 k; k < 4; ++k) {
            assertGt(t.rates[k], 0, "a lendBorrowBps setting lost its cases");
        }
        assertGt(t.slicedPasses, HumanSpecProtocolRoundingCases.CASES, "the liquidations were not sliced");
        assertGt(t.parkedSlices, 0, "no slice left its side parked");
        assertGt(t.inexact, 0, "no split was inexact");
        assertGt(t.rest, 0, "no unit was left to the surplus");
        assertEq(t.rest, t.inexact, "every inexact split leaves exactly one unit between the protocol and the LPs");
        assertGt(t.sameEnd, 0, "no sliced liquidation ended where its walk did");
    }
}
