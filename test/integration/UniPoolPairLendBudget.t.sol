// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { FillTickParams, LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLendBudgetFixture } from "./UniPoolPairLendBudgetFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLendBudgetTest is UniPoolPairLendBudgetFixture {
    using FixedPointMathLib for uint256;

    address internal lp2 = address(0xA11CE2);

    struct Preview {
        uint256 index;
        uint256 cut;
        uint256 cutFraction;
        uint256 credit;
        uint256 creditFraction;
        uint256 yieldAccumulator;
        uint256 supplyValue;
        uint256 basis0;
        uint256 basis1;
    }

    struct LentOrder {
        uint256 id;
        int24 tick;
        uint256 amount;
    }

    LentOrder[] internal lentOrders;

    function _mintLp(address who, uint256 amount0, uint256 amount1) internal returns (uint256 liquidity_) {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        liquidity_ = pair.mint(uint128(amount0), uint128(amount1), who, "");
        vm.stopPrank();
    }

    function _burnAll(address who) internal {
        uint256 balance = lpOf(address(pair)).balanceOf(who);
        vm.prank(who);
        pair.burn(balance, who);
    }

    function _lendThousandTimesTheReserve(bool isToken0) internal {
        (uint256 r0, uint256 r1) = _p().getReserves();
        _mintLp(lp2, r0 * 9, r1 * 9);
        _setFactor(isToken0, MAX_FACTOR);
        Ledger memory l = _ledger(isToken0);
        assertTrue(_lendAs(supplier, isToken0, _budget(isToken0, l) - 1e18), "the widest budget admits the lend");
        _burnAll(lp2);
    }

    function _debtTo(bool isToken0, uint256 target) internal returns (uint256 gross_) {
        gross_ = _ladder(isToken0, target, 40);
        assertGt(gross_, 0, "the side carries debt");
    }

    function _assertConserved(Step memory s, string memory what) internal pure {
        assertLe(s.reserveGain + s.lentGain, s.supplierStep + 3, string.concat(what, ": no interest is created"));
        assertGe(s.reserveGain + s.lentGain + 16, s.supplierStep, string.concat(what, ": none is lost"));
    }

    function _countedShares(bool isToken0, Ledger memory l) internal view returns (uint256 counted_) {
        counted_ = _lentShares(l).fullMulDivUp(_budget(isToken0, l), _lentTotal(l));
    }

    function _assertBudgetedSplit(bool isToken0, Step memory s, string memory what) internal view {
        assertGt(s.post.reserveShares, s.before.reserveShares, string.concat(what, ": the reserve took a credit"));
        uint256 whole = s.before.reserveShares + _countedShares(isToken0, s.before);
        uint256 lpPart = (s.reserveGain + s.lentGain) * s.before.reserveShares;
        assertApproxEqAbs(
            s.reserveGain * whole,
            lpPart,
            FixedPointMathLib.max(lpPart / 1e12, 2 * whole),
            string.concat(what, ": the LP part is reserve / (reserve + counted lent)")
        );
        _assertConserved(s, what);
    }

    function _ownerExample(uint32 factor) internal returns (Step memory s_) {
        _lendThousandTimesTheReserve(true);
        _setFactor(true, factor);
        Ledger memory l = pair.ledger0();
        assertGe(_lentTotal(l), 990 * uint256(l.pricingReserve), "about a thousand times the reserve is lent");
        _debtTo(true, uint256(l.pricingReserve));
        uint256 oneYear =
            _supplierStep(pair.ledger0(), _p().previewInterestMultiplier0(vm.getBlockTimestamp() + 365 days));
        uint256 dt = uint256(365 days).fullMulDiv(1000e18, oneYear);
        vm.warp(vm.getBlockTimestamp() + dt);
        s_ = _accrue(true);
        assertApproxEqRel(s_.supplierStep, 1000e18, 1e15, "about 1,000 of interest after the protocol cut");
        _check("owner example");
    }

    function test_split_ownerExampleFactorOneSplitsTheInterestHalfAndHalf() public {
        Step memory s = _ownerExample(10_000);
        assertApproxEqRel(s.reserveGain, s.supplierStep / 2, 1e6, "the LPs take 500 of 1,000");
        assertApproxEqRel(s.lentGain, s.supplierStep / 2, 1e6, "the lenders take 500 of 1,000");
        _assertBudgetedSplit(true, s, "factor 1");
        emit log_named_decimal_uint("supplier interest", s.supplierStep, 18);
        emit log_named_decimal_uint("LP part", s.reserveGain, 18);
        emit log_named_decimal_uint("lent part", s.lentGain, 18);
    }

    function test_split_ownerExampleFactorTwoGivesTheLpsAThird() public {
        Step memory s = _ownerExample(20_000);
        assertApproxEqRel(s.reserveGain, s.supplierStep / 3, 1e6, "the LPs take a third");
        assertApproxEqRel(s.lentGain, s.supplierStep * 2 / 3, 1e6, "the lenders take two thirds");
        _assertBudgetedSplit(true, s, "factor 2");
        emit log_named_decimal_uint("supplier interest", s.supplierStep, 18);
        emit log_named_decimal_uint("LP part", s.reserveGain, 18);
        emit log_named_decimal_uint("lent part", s.lentGain, 18);
    }

    function test_split_ownerExampleOnTheToken1SideAlike() public {
        _lendThousandTimesTheReserve(false);
        _setFactor(false, 10_000);
        _debtTo(false, uint256(pair.ledger1().pricingReserve) / 2);
        vm.warp(vm.getBlockTimestamp() + 400 days);
        Step memory s = _accrue(false);
        assertApproxEqRel(s.reserveGain, s.lentGain, 1e6, "half and half on token1");
        _assertBudgetedSplit(false, s, "token1");
        _check("token1");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_split_withinTheBudgetPaysAnLpAndALentTokenTheSameRate(
        uint256 seed,
        uint256 lent,
        uint256 debtBps,
        uint256 elapsed
    ) public {
        Combo memory c = _seededCombo(seed);
        _configure(c);
        uint32 factor = uint32(bound(seed >> 40, 2000, MAX_FACTOR));
        lent = bound(lent, 1e18, uint256(factor) * 1000e18 / BPS);
        _lendPast(supplier, true, lent, factor);
        _ladder(true, _p().getSideCap(true).fullMulDiv(bound(debtBps, 100, BPS), BPS), 30);
        vm.assume(_gross(true) != 0);
        assertLe(_lentTotal(pair.ledger0()), _budget(true, pair.ledger0()), "within the budget");
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 1 hours, 120 days));
        Step memory s = _accrue(true);
        assertEq(s.post.reserveShares, s.before.reserveShares, "no reserve credit");
        assertEq(s.post.reserveDust, s.before.reserveDust, "no banked credit");
        assertEq(s.post.reserveDustFraction, s.before.reserveDustFraction, "no sub-unit credit");
        assertEq(s.post.totalSupplyShares, s.before.totalSupplyShares, "no share minted");
        assertApproxEqAbs(
            s.reserveGain * _lentShares(s.before),
            s.lentGain * s.before.reserveShares,
            s.before.totalSupplyShares * 2,
            "an LP share and a lent share earn alike"
        );
        _assertConserved(s, "within the budget");
        _check("within the budget");
    }

    function _pushPastTheBudget(uint256 how, uint256 size) internal {
        if (how == 0) {
            _setFactor(true, uint32(bound(size, 0, 9000)));
        } else if (how == 1) {
            (bool ok,) = _burnLp(bound(size, 3000, 9000));
            assertTrue(ok, "the burn passes");
        } else {
            uint256 amount = bound(size, 150e18, 1200e18);
            for (uint256 i; i < 6 && !_trySwap(amount, true); ++i) {
                amount = amount * 2 / 3;
            }
        }
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_split_pastTheBudgetGivesTheLpsReserveOverReservePlusBudget(
        uint256 seed,
        uint256 size,
        uint256 debtBps,
        uint256 elapsed
    ) public {
        Combo memory c = _seededCombo(seed);
        _configure(c);
        _lendPast(supplier, true, 1000e18, 10_000);
        _pushPastTheBudget((seed >> 40) % 3, size);
        _ladder(true, _p().getSideCap(true).fullMulDiv(bound(debtBps, 100, BPS), BPS), 30);
        Ledger memory l = pair.ledger0();
        vm.assume(_gross(true) != 0 && _lentTotal(l) > _budget(true, l));
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 1 hours, 120 days));
        Step memory s = _accrue(true);
        vm.assume(s.supplierStep > 1e9);
        _assertBudgetedSplit(true, s, _name(c));
        _check(_name(c));
    }

    function _twoLenderStates(uint256 extra) internal returns (Step memory one_, Step memory two_) {
        _setFactor(true, MAX_FACTOR);
        assertTrue(_lendAs(supplier, true, 3000e18), "the first lender");
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < 2; ++i) {
            if (i == 1) assertTrue(_lendAs(supplier2, true, extra), "the second lender");
            _setFactor(true, 10_000);
            _debtTo(true, 800e18);
            vm.warp(vm.getBlockTimestamp() + 30 days);
            if (i == 0) one_ = _accrue(true);
            else two_ = _accrue(true);
            _check("dilution");
            vm.revertToState(snap);
        }
        vm.deleteStateSnapshot(snap);
    }

    function test_split_moreLendersDiluteOnlyTheLenders() public {
        (Step memory one, Step memory two) = _twoLenderStates(5000e18);
        assertEq(one.supplierStep, two.supplierStep, "the same debt pays the same interest");
        assertApproxEqAbs(one.reserveGain, two.reserveGain, 4, "the LPs take the same part");
        assertApproxEqAbs(one.lentGain, two.lentGain, 4, "the lenders share the same part");
        uint256 perTokenOne = one.lentGain.fullMulDiv(WAD, _lentTotal(one.before));
        uint256 perTokenTwo = two.lentGain.fullMulDiv(WAD, _lentTotal(two.before));
        assertLt(perTokenTwo, perTokenOne, "each lent token earns less");
        assertApproxEqRel(perTokenTwo * 8, perTokenOne * 3, 1e9, "in the ratio of the lent totals");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_split_moreLendersDiluteOnlyTheLenders(uint256 extra) public {
        (Step memory one, Step memory two) = _twoLenderStates(bound(extra, 1e15, 90_000e18));
        assertEq(one.supplierStep, two.supplierStep, "the same debt pays the same interest");
        assertApproxEqAbs(one.reserveGain, two.reserveGain, 4, "the LPs take the same part");
        assertLe(
            two.lentGain.fullMulDiv(WAD, _lentTotal(two.before)),
            one.lentGain.fullMulDiv(WAD, _lentTotal(one.before)),
            "each lent token earns no more"
        );
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_split_zeroFactorPaysTheLentNothingAndKeepsItsPrincipal(
        uint256 seed,
        uint256 lent,
        uint256 debt,
        uint256 elapsed
    ) public {
        Combo memory c = _seededCombo(seed);
        _configure(c);
        lent = bound(lent, 1e18, 50_000e18);
        _lendPast(supplier, true, lent, MAX_FACTOR);
        _ladder(true, bound(debt, 1e18, 600e18), 30);
        vm.assume(_gross(true) != 0);
        _setFactor(true, 0);
        (uint128 raw,,) = _p().getSupplyPosition(supplier, true);
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 1 hours, 365 days));
        Step memory s = _accrue(true);
        assertEq(s.post.supplyIndex, s.before.supplyIndex, "the lent shares earn nothing");
        assertEq(s.lentGain, 0, "no lent gain");
        assertLe(s.reserveGain, s.supplierStep + 3, "the reserve takes no more than the step");
        assertGe(s.reserveGain + 16, s.supplierStep, "and all of it");
        (uint128 rawAfter, uint128 held, uint256 value) = _p().getSupplyPosition(supplier, true);
        assertEq(rawAfter, raw, "the principal stays");
        assertGe(value, raw, "worth its principal");
        if (_gross(true) <= _p().getSideCap(true)) {
            uint256 before = token0.balanceOf(supplier);
            vm.prank(supplier);
            pair.unlendShares(true, held, address(0));
            assertGe(token0.balanceOf(supplier) - before, raw, "the whole principal exits");
        }
        _check(_name(c));
    }

    function _crossMidWindow(uint256 how) internal {
        _lendPast(supplier, true, 800e18, 10_000);
        _debtTo(true, 300e18);
        Ledger memory l = pair.ledger0();
        assertLe(_lentTotal(l), _budget(true, l), "within the budget before");
        vm.warp(vm.getBlockTimestamp() + 10 days);
        uint256 previewed = _h().previewSupplyIndex(true);
        uint256 mNew = _p().previewInterestMultiplier0(vm.getBlockTimestamp());
        (uint256 uncapped,,) = _uncappedIndex(pair.ledger0(), mNew);
        assertEq(previewed, uncapped, "the open window previews uncapped");
        if (how == 0) _setFactor(true, 5000);
        else if (how == 1) assertTrue(_burnOk(3500), "the burn passes");
        else _swap(400e18, true);
        l = pair.ledger0();
        assertEq(l.supplyIndex, previewed, "the action settled the window within the budget");
        assertGt(_lentTotal(l), _budget(true, l), "and left the lent past the budget");
        vm.warp(vm.getBlockTimestamp() + 10 days);
        Step memory s = _accrue(true);
        _assertBudgetedSplit(true, s, "after the crossing");
        _check("crossing");
    }

    function _burnOk(uint256 bps) internal returns (bool ok_) {
        (ok_,) = _burnLp(bps);
    }

    function test_split_crossingTheBudgetByAFactorCutSettlesTheWindowUncapped() public {
        _crossMidWindow(0);
    }

    function test_split_crossingTheBudgetByABurnSettlesTheWindowUncapped() public {
        _crossMidWindow(1);
    }

    function test_split_crossingTheBudgetByASwapSettlesTheWindowUncapped() public {
        _crossMidWindow(2);
    }

    function _farPastTheBudget(uint32 factor, uint256 burnBps) internal {
        _setFactor(true, MAX_FACTOR);
        assertTrue(_lendAs(supplier, true, 99_000e18), "a hundred times the reserve is lent");
        assertTrue(_burnOk(burnBps), "the debt-free burn passes");
        _setFactor(true, factor);
    }

    function test_split_aThousandTimesTheReserveAtFactorOneNeverPaysMoreThanTheStep() public {
        _farPastTheBudget(10_000, 9000);
        Ledger memory l = pair.ledger0();
        assertGe(_lentTotal(l), 900 * uint256(l.pricingReserve), "about a thousand times the reserve");
        _debtTo(true, uint256(l.pricingReserve));
        vm.warp(vm.getBlockTimestamp() + 90 days);
        Step memory s = _accrue(true);
        _assertBudgetedSplit(true, s, "x1000 lent, factor 1");
        _check("x1000");
    }

    function test_split_aThousandTimesTheReserveAtFactorHundredNeverPaysMoreThanTheStep() public {
        _farPastTheBudget(MAX_FACTOR, 9000);
        Ledger memory l = pair.ledger0();
        assertGt(_lentTotal(l), _budget(true, l), "past the hundredfold budget");
        _debtTo(true, uint256(l.pricingReserve) * 20);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        Step memory s = _accrue(true);
        _assertBudgetedSplit(true, s, "x1000 lent, factor 100");
        _check("x100");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_split_farPastTheBudgetNeverPaysMoreThanTheStep(
        uint256 factor,
        uint256 burnBps,
        uint256 debtBps,
        uint256 elapsed
    ) public {
        _farPastTheBudget(uint32(bound(factor, 0, MAX_FACTOR)), bound(burnBps, 100, 9900));
        _ladder(true, _p().getSideCap(true).fullMulDiv(bound(debtBps, 100, BPS), BPS), 30);
        vm.assume(_gross(true) != 0);
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 1, 365 days));
        Step memory s = _accrue(true);
        _assertConserved(s, "far past the budget");
        (uint256 uncapped,,) = _uncappedIndex(s.before, s.post.interestMultiplier);
        assertLe(s.post.supplyIndex, uncapped, "a lent share never takes more than its uncapped step");
        _check("far past the budget");
    }

    function _preview(bool isToken0) internal view returns (Preview memory p_) {
        (p_.index, p_.cut, p_.cutFraction, p_.credit, p_.creditFraction) = _h().previewSupplyAccrual(isToken0);
        p_.yieldAccumulator = _p().previewYieldAccumulator(!isToken0);
        (,, p_.supplyValue) = _p().getSupplyPosition(supplier, isToken0);
        (p_.basis0, p_.basis1) = _p().previewMintBasis();
    }

    function _assertPreviewIsTheAccrual(bool isToken0, Preview memory p, Step memory s) internal view {
        assertEq(p.index, s.post.supplyIndex, "the accrual preview's index");
        assertEq(p.yieldAccumulator, s.post.supplyIndex, "the supply index preview");
        assertEq(p.cut, s.post.unrealizedInterestCut, "the unrealized cut");
        assertEq(p.cutFraction, s.post.interestCutFraction, "the carried cut fraction");
        (uint256 shares, uint256 dust, uint256 fraction) = SupplyIndex._foldReserveInflow(
            p.credit, p.creditFraction, s.before.reserveDust, s.before.reserveDustFraction, p.index
        );
        if (p.credit | p.creditFraction == 0) {
            (shares, dust, fraction) = (0, s.before.reserveDust, s.before.reserveDustFraction);
        }
        assertEq(s.post.reserveShares, s.before.reserveShares + shares, "the reserve credit's shares");
        assertEq(s.post.totalSupplyShares, s.before.totalSupplyShares + shares, "the minted shares");
        assertEq(s.post.reserveDust, dust, "the banked credit");
        assertEq(s.post.reserveDustFraction, fraction, "the banked sub-unit credit");
        (,, uint256 value) = _p().getSupplyPosition(supplier, isToken0);
        assertEq(value, p.supplyValue, "the supply position's value preview");
    }

    /// forge-config: default.fuzz.runs = 1024
    /// forge-config: ci.fuzz.runs = 1024
    function testFuzz_previews_equalTheExecutedAccrualToTheWei(
        uint256 seed,
        uint256 lent,
        uint256 debtBps,
        uint256 elapsed
    ) public {
        bool isToken0 = (seed >> 48) % 2 == 0;
        Combo memory c = _seededCombo(seed);
        _configure(c);
        _setFactor(isToken0, MAX_FACTOR);
        assertTrue(_lendAs(supplier, isToken0, bound(lent, 1e15, 50_000e18)), "the lend lands");
        _setFactor(isToken0, c.factor);
        if ((seed >> 56) % 2 == 0) assertTrue(_burnOk(bound(seed >> 64, 1, 9500)), "the debt-free burn passes");
        _ladder(isToken0, _p().getSideCap(isToken0).fullMulDiv(bound(debtBps, 0, BPS), BPS), 30);
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 1, 30 days));
        Preview memory p = _preview(isToken0);
        uint256 snap = vm.snapshotState();
        Step memory s = _accrue(isToken0);
        _assertPreviewIsTheAccrual(isToken0, p, s);
        _check(_name(c));
        vm.revertToStateAndDelete(snap);
        pair.stabilize();
        (uint256 basis0, uint256 basis1) = _p().getMintBasis();
        assertEq(basis0, p.basis0, "the token0 mint basis preview is the preamble's");
        assertEq(basis1, p.basis1, "the token1 mint basis preview is the preamble's");
        _check(_name(c));
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_previews_mintBasisMatchesTheStabilizedBasisPastTheBudget(
        uint256 seed,
        uint256 debtBps,
        uint256 elapsed
    ) public {
        Combo memory c = _seededCombo(seed);
        _configure(c);
        _lendPast(supplier, true, 1500e18, c.factor);
        _ladder(true, _p().getSideCap(true).fullMulDiv(bound(debtBps, 100, BPS), BPS), 30);
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 1 days, 240 days));
        (uint256 previewed0, uint256 previewed1) = _p().previewMintBasis();
        pair.stabilize();
        (uint256 basis0, uint256 basis1) = _p().getMintBasis();
        assertEq(basis0, previewed0, string.concat(_name(c), ": the token0 preview is the preamble's"));
        assertEq(basis1, previewed1, string.concat(_name(c), ": the token1 preview is the preamble's"));
        _check(_name(c));
    }

    /// forge-config: default.fuzz.runs = 4096
    /// forge-config: ci.fuzz.runs = 4096
    function testFuzz_capLentAccrual_neverTopsTheStepAtAnyLentToReserveRatio(
        uint256 reserveShares,
        uint256 ratio,
        uint256 budgetBps,
        uint256 interest,
        uint256 index
    ) public pure {
        reserveShares = bound(reserveShares, 1, 1e30);
        uint256 lentTotal = reserveShares.fullMulDiv(bound(ratio, 1, 1e7), 1);
        index = bound(index, RAY, 100 * RAY);
        uint256 lentShares = lentTotal.fullMulDiv(RAY, index);
        uint256 total = reserveShares + lentShares;
        uint256 budget = reserveShares.fullMulDiv(bound(budgetBps, 0, MAX_FACTOR), BPS);
        uint256 step = bound(interest, 0, 1e36).fullMulDiv(RAY, total);
        (uint256 lentStep, uint256 credit, uint256 fraction) =
            SupplyIndex._capLentAccrual(step, reserveShares, total, budget, lentTotal);
        assertLe(lentStep, step, "a lent share never takes more than uncapped");
        assertLt(fraction, RAY, "the sub-unit credit stays sub-unit");
        assertLe(
            total.fullMulDiv(lentStep, RAY) + credit, total.fullMulDivUp(step, RAY), "the parts never top the step"
        );
        assertLe(total * lentStep + credit * RAY + fraction, total * step, "nor do they in index units, to the wei");
        if (lentTotal <= budget) {
            assertEq(lentStep, step, "within the budget the step is kept");
            assertEq(credit | fraction, 0, "and nothing is credited");
        }
    }

    /// forge-config: default.fuzz.runs = 4096
    /// forge-config: ci.fuzz.runs = 4096
    function testFuzz_capLentAccrual_moreLentPastTheBudgetLeavesTheReservePartUnchanged(
        uint256 reserveShares,
        uint256 lentA,
        uint256 lentB,
        uint256 budgetBps,
        uint256 interest
    ) public pure {
        reserveShares = bound(reserveShares, 1e18, 1e27);
        uint256 budget = reserveShares.fullMulDiv(bound(budgetBps, 0, MAX_FACTOR), BPS);
        lentA = bound(lentA, budget + 1, budget + 1e30);
        lentB = bound(lentB, lentA, lentA + 1e30);
        uint256 supplied = bound(interest, 1e12, 1e30);
        uint256 reserveA = _reservePart(reserveShares, lentA, budget, supplied);
        uint256 reserveB = _reservePart(reserveShares, lentB, budget, supplied);
        assertApproxEqAbs(
            reserveA,
            reserveB,
            2 + (reserveShares + lentB) / RAY,
            "the reserve's part ignores the lent past the budget, within the index quantum"
        );
    }

    function _reservePart(uint256 reserveShares, uint256 lent, uint256 budget, uint256 supplied)
        internal
        pure
        returns (uint256 part_)
    {
        uint256 total = reserveShares + lent;
        (uint256 lentStep, uint256 credit,) =
            SupplyIndex._capLentAccrual(supplied.fullMulDiv(RAY, total), reserveShares, total, budget, lent);
        part_ = reserveShares.fullMulDiv(lentStep, RAY) + credit;
    }

    function _placeLentOrders(uint256 target) internal returns (uint256 placed_) {
        int24 spot = _spotTick();
        for (int24 k = 2; k < 40 && placed_ < target; ++k) {
            int24 tick = spot - k;
            (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, true);
            uint256 amount = FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), 150e18);
            amount = FixedPointMathLib.min(amount, target - placed_);
            if (amount < 10e18) continue;
            uint256 id = _place(maker, true, uint128(amount), tick, true);
            lentOrders.push(LentOrder({ id: id, tick: tick, amount: amount }));
            placed_ += amount;
        }
    }

    function _toFullCap() internal returns (uint256 cap_) {
        cap_ = _p().getSideCap(true);
        assertEq(_ladder(true, cap_, 40), cap_, "the ladder reached the full counted cap");
    }

    function _excess() internal view returns (uint256 excess_) {
        Ledger memory l = pair.ledger0();
        excess_ = _lentTotal(l) - _counted(true, l);
    }

    function _capWithout(uint256 orderPrincipal, uint256 collatPrincipal, uint256 supplyPrincipal)
        internal
        view
        returns (uint256 cap_)
    {
        Ledger memory l = pair.ledger0();
        cap_ = Availability._calcSideCap(
            l.pricingReserve,
            _p().getBorrowLimitBps(),
            _p().getLendBorrowBps(),
            _p().getLendFactor(true),
            uint256(l.lentOrderTotal) - orderPrincipal,
            uint256(l.lentCollatTotal) - collatPrincipal,
            uint256(l.supplyBalance) - supplyPrincipal,
            false
        );
    }

    function _cancel(LentOrder memory o, bool requireCash) internal returns (bool ok_, bytes4 err_, uint256 paid_) {
        bytes memory batch = OrderBook.batchOf(address(pair), o.id);
        vm.prank(maker);
        try pair.cancelOrder(o.id, 0, requireCash, address(0), batch) returns (uint256 cancelled, bytes memory b) {
            OrderBook.keep(OrderBook.BOOK, address(pair), b);
            (ok_, paid_) = (true, cancelled);
        } catch (bytes memory e) {
            err_ = bytes4(e);
        }
    }

    function test_exits_lentCancelAtAFullCapPaysCashExactlyWhileTheCountedCapHolds() public {
        _setFactor(true, MAX_FACTOR);
        uint256 placed = _placeLentOrders(600e18);
        assertGe(lentOrders.length, 4, "several lent orders rest");
        assertTrue(_lendAs(supplier, true, 1500e18 - placed), "the supply fills the lent total to 1,500");
        _setFactor(true, 10_000);
        uint256 cap = _toFullCap();
        assertGt(_excess(), lentOrders[0].amount, "the first order sits inside the lent past the budget");
        uint256 cashed;
        uint256 refused;
        for (uint256 i; i < lentOrders.length; ++i) {
            LentOrder memory o = lentOrders[i];
            bool fits = _gross(true) <= _capWithout(o.amount, 0, 0);
            uint256 snap = vm.snapshotState();
            uint256 before = token0.balanceOf(maker);
            (bool ok, bytes4 err, uint256 paid) = _cancel(o, true);
            if (fits) {
                assertTrue(ok, "a lent cancel that keeps the counted cap pays cash");
                assertEq(paid, o.amount, "the whole resting order");
                assertEq(token0.balanceOf(maker) - before, o.amount, "in cash");
                assertEq(_p().getSideCap(true), cap, "and the cap does not move");
                ++cashed;
                _check("cash cancel");
                vm.deleteStateSnapshot(snap);
                continue;
            }
            assertFalse(ok, "a cash-required lent cancel past the counted cap is refused");
            assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "by the capacity gate");
            vm.revertToStateAndDelete(snap);
            (ok,, paid) = _cancel(o, false);
            assertTrue(ok, "without cash required it re-homes");
            assertEq(paid, 0, "and pays no cash");
            (uint128 raw,,) = _p().getSupplyPosition(maker, true);
            assertGe(uint256(raw) + 1, o.amount, "the resting principal lands in a supply position");
            assertLe(_gross(true), pair.committedSideCap(true), "the re-home keeps the cap");
            ++refused;
            _check("re-home");
        }
        assertGe(cashed, 3, "the lent past the budget paid out in cash");
        assertGe(refused, 1, "the cancel stopped where the counted cap binds");
    }

    function _lentCollateralLoans(uint256 n) internal returns (LoanId[] memory ids_) {
        ids_ = new LoanId[](n);
        uint256 got;
        for (uint256 i; i < 3 * n && got < n; ++i) {
            uint256 before = loans.length;
            _tryBorrow(false, 30e18, _liqTick(false, int16(int256(20 + 2 * i))));
            if (loans.length == before) continue;
            LoanId id = loans[loans.length - 1];
            vm.prank(borrower);
            try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                ids_[got++] = id;
            } catch { }
        }
        assertEq(got, n, "every loan's collateral is lent");
    }

    function test_exits_unlendCollateralAtAFullCapTakesTheExcessAndStopsAtTheCountedCap() public {
        _setFactor(true, MAX_FACTOR);
        LoanId[] memory ids = _lentCollateralLoans(4);
        uint256 collat = pair.ledger0().lentCollatTotal;
        assertTrue(_lendAs(supplier, true, 1500e18 - collat), "the supply fills the lent total to 1,500");
        _setFactor(true, 10_000);
        uint256 cap = _toFullCap();
        uint256 passed;
        uint256 refused;
        for (uint256 i; i < ids.length; ++i) {
            LoanInfo memory loan = _p().getLoan(ids[i]);
            if (i == 2) {
                uint256 rest = _excess();
                if (rest != 0) {
                    vm.prank(supplier);
                    pair.unlendAssets(true, uint128(rest), address(0));
                    assertEq(_p().getSideCap(true), cap, "the supply past the budget leaves at a full cap");
                }
            }
            bool fits = _gross(true) <= _capWithout(0, loan.collateral, 0);
            bytes memory batch = LoanBook.batchOf(address(pair), ids[i]);
            vm.prank(borrower);
            try pair.unlendCollateral(ids[i], batch) returns (bytes memory b) {
                LoanBook.keep(LoanBook.BOOK, address(pair), b);
                assertTrue(fits, "an unlend of collateral passes only while the counted cap holds");
                assertEq(_p().getSideCap(true), cap, "and leaves the cap where it was");
                ++passed;
            } catch (bytes memory e) {
                assertFalse(fits, "an unlend of collateral the counted cap admits passes");
                assertEq(bytes4(e), IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "the capacity gate");
                ++refused;
            }
            _check("unlend collateral");
        }
        assertGe(passed, 2, "the lent collateral past the budget left");
        assertGe(refused, 1, "the exit stopped where the counted cap binds");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_exits_handUnlendAtAFullCapTakesTheExcessAndStopsAtTheCountedCap(uint256 seed, uint256 lent)
        public
    {
        Combo memory c = _seededCombo(seed);
        c.factor = uint32(bound(seed >> 40, 0, 15_000));
        if (c.lendBorrow == 0) c.lendBorrow = 9000;
        _configure(c);
        string memory name = _name(c);
        _lendPast(supplier, true, bound(lent, uint256(c.factor) * 1000e18 / BPS + 100e18, 30_000e18), c.factor);
        uint256 cap = _p().getSideCap(true);
        vm.assume(_ladder(true, cap, 40) == cap);
        uint256 excess = _excess();
        assertGt(excess, 0, string.concat(name, ": the lent sits past the budget"));
        uint256 maxAssets = _p().getMaxUnlendAssets(supplier, true);
        assertGe(maxAssets, excess, string.concat(name, ": the sizer admits the whole excess"));
        assertLe(maxAssets, excess + BPS / c.lendBorrow + 1, string.concat(name, ": and no more than its floor"));
        uint256 exitCap = _p().getLentExitCapacity(true);
        assertLe(exitCap, maxAssets, string.concat(name, ": the capacity quote never over-quotes"));
        uint256 snap = vm.snapshotState();
        vm.prank(supplier);
        pair.unlendAssets(true, uint128(excess), address(0));
        assertEq(_p().getSideCap(true), cap, string.concat(name, ": the excess exits at a full cap"));
        _check(name);
        vm.revertToState(snap);
        vm.prank(supplier);
        pair.unlendAssets(true, uint128(maxAssets), address(0));
        assertLe(_gross(true), pair.committedSideCap(true), string.concat(name, ": the sized exit keeps the cap"));
        (,, uint256 left) = _p().getSupplyPosition(supplier, true);
        if (left >= 1e15) {
            vm.prank(supplier);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
            pair.unlendAssets(true, 1e15, address(0));
        }
        vm.revertToStateAndDelete(snap);
    }

    function _fillOut(LentOrder memory o) internal returns (uint256 out_) {
        token1.mint(taker, 1_000_000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: o.tick, amountIn: 1_000_000e18, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128
        ) {
            out_ = out;
        } catch { }
        vm.stopPrank();
    }

    function _fillVersusCancel(uint32 factor, uint256 supply) internal returns (uint256 filled_, uint256 paid_) {
        _setFactor(true, MAX_FACTOR);
        _placeLentOrders(150e18);
        assertEq(lentOrders.length, 1, "one lent order rests");
        assertTrue(_lendAs(supplier, true, supply), "the supply lands");
        _setFactor(true, factor);
        _toFullCap();
        LentOrder memory o = lentOrders[0];
        assertLe(o.amount, _excess(), "the order sits inside the lent past the budget");
        uint256 snap = vm.snapshotState();
        filled_ = _fillOut(o);
        _check("fill");
        vm.revertToState(snap);
        bool ok;
        (ok,, paid_) = _cancel(o, true);
        assertTrue(ok, "the cancel pays cash");
        assertEq(paid_, o.amount, "the whole order");
        _check("cancel");
        vm.revertToStateAndDelete(snap);
        assertLe(filled_, paid_, "a fill never exits more than the cancel");
    }

    function test_exits_fillNeverExitsMoreThanTheCancelPastTheBudgetAtAFullCap() public {
        (uint256 filled, uint256 paid) = _fillVersusCancel(10_000, 1500e18);
        emit log_named_decimal_uint("fill exits", filled, 18);
        emit log_named_decimal_uint("cancel pays", paid, 18);
        emit log_named_decimal_uint("gap (cancel - fill)", paid - filled, 18);
    }

    function test_exits_matrix_fillNeverExitsMoreThanTheCancelPastTheBudgetAtAFullCap() public {
        uint256 combos;
        uint256 gapped;
        uint256 gapTotal;
        uint256 paidTotal;
        for (uint256 curve; curve < 8; ++curve) {
            _open(curve);
            for (uint256 k; k < 3 * LEND_BORROWS; ++k) {
                Combo memory c = Combo({ curve: curve, factor: _factorAt(k % 3), lendBorrow: _lendBorrowAt(k / 3) });
                uint256 snap = vm.snapshotState();
                _configure(c);
                (uint256 filled, uint256 paid) = _fillVersusCancel(c.factor, 1500e18);
                vm.revertToStateAndDelete(snap);
                ++combos;
                paidTotal += paid;
                if (paid > filled) {
                    ++gapped;
                    gapTotal += paid - filled;
                }
            }
        }
        assertEq(combos, 8 * 3 * LEND_BORROWS);
        emit log_named_uint("combos (curve x factor x lendBorrow)", combos);
        emit log_named_uint("combos where the fill exits less than the cancel", gapped);
        emit log_named_decimal_uint("cancel pays, summed", paidTotal, 18);
        emit log_named_decimal_uint("gap (cancel - fill), summed", gapTotal, 18);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_exits_fillNeverExitsMoreThanTheCancelPastTheBudgetAtAFullCap(
        uint256 seed,
        uint256 factor,
        uint256 supply
    ) public {
        Combo memory c = _seededCombo(seed);
        c.curve = c.curve % 8;
        _configure(c);
        factor = bound(factor, 0, 12_000);
        supply = bound(supply, uint256(factor) * 1000e18 / BPS + 200e18, 20_000e18);
        _fillVersusCancel(uint32(factor), supply);
    }
}
