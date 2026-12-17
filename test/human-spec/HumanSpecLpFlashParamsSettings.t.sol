// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { InterestParams, LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { HumanSpecLpFlashParamsFixture, HumanSpecLpFlashParamsInvariantBase } from "./HumanSpecLpFlashParams.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

abstract contract HumanSpecLpFlashParamsSettingsFixture is HumanSpecLpFlashParamsFixture {
    uint256 internal constant RATE_ROWS = 7;
    uint256 internal constant DRAWS = 48;
    uint8 internal constant R_FEE = 0;
    uint8 internal constant R_LAST_LP = 1;
    uint8 internal constant R_JIT = 2;
    uint8 internal constant R_WHALE_TICK = 3;
    uint8 internal constant R_WHALE_GLOBAL = 4;
    uint8 internal constant R_BURN_RULE = 5;
    uint8 internal constant R_FIRST = 6;
    uint8 internal constant R_FLASH = 7;
    uint8 internal constant R_FLASH_LEND = 8;
    uint8 internal constant R_INTEREST = 9;
    uint8 internal constant R_BUDGET = 10;
    uint8 internal constant R_CAPACITY_FRESH = 11;
    uint8 internal constant R_CAPACITY_SEASONED = 12;
    uint8 internal constant R_THREE_FORMS = 13;
    uint8 internal constant R_SATELLITE = 14;
    uint8 internal constant R_PAUSE_ENTRIES = 15;
    uint8 internal constant R_ONE_DOOR = 16;
    uint8 internal constant R_IMMEDIATE = 17;
    uint8 internal constant R_AT_ONCE = 18;
    uint8 internal constant R_CAPPED = 19;
    uint8 internal constant R_FEE_CHANGE = 20;
    uint8 internal constant R_ONE_ORDER = 21;

    bool internal knobBurnFee;
    uint24 internal burnFeeKnob;
    bool internal knobSwapFee;
    uint24 internal lpSwapFeeKnob;
    uint24 internal protocolSwapFeeKnob;
    bool internal knobRates;
    bool internal knobRatesLate;
    InterestParams internal ratesKnob;
    bool internal knobOrderFactor;
    uint32 internal orderFactorKnob;
    bool internal knobTickCaps;
    uint32 internal perTickKnob;
    uint32 internal perRangeKnob;
    bool internal knobLoanFee;
    uint24 internal loanFeeKnob;
    bool internal knobCapacity;
    uint16 internal capacityLendKnob;
    uint32 internal capacityFactorKnob;
    uint24 internal feeFromKnob;
    uint24 internal feeToKnob;
    string internal knobLabel;

    function _afterOpen() internal override {
        if (knobBurnFee || knobSwapFee) {
            (uint24 lpFee, uint24 protocolFee, uint24 burnFee) = _p().getFeesPips();
            if (knobSwapFee) (lpFee, protocolFee) = (lpSwapFeeKnob, protocolSwapFeeKnob);
            if (knobBurnFee) burnFee = burnFeeKnob;
            factory.setFees(lpFee, protocolFee, burnFee, 0, 0, 0, 0, _pairList());
        }
        if (knobRates && !knobRatesLate) factory.setInterestRates(ratesKnob, _sides(_p()));
        if (knobOrderFactor) factory.setLentOrderFactor(orderFactorKnob, _pairList());
        if (knobTickCaps) factory.setMaxBorrowPerTickAndRange(perTickKnob, perRangeKnob, _pairList());
        if (knobLoanFee) factory.setProtocolLoanFeePips(loanFeeKnob, _sides(_p()));
    }

    function _widen() internal override {
        super._widen();
        if (knobOrderFactor) factory.setLentOrderFactor(orderFactorKnob, _pairList());
        if (knobTickCaps) factory.setMaxBorrowPerTickAndRange(perTickKnob, perRangeKnob, _pairList());
    }

    function _capacitySettings() internal override {
        if (!knobCapacity) {
            super._capacitySettings();
            return;
        }
        factory.setLendBorrowBps(capacityLendKnob, _pairList());
        _setLendFactor(true, capacityFactorKnob);
    }

    function _interestWait() internal view override returns (uint256 secs_) {
        if (!knobRates) return 30 days;
        uint256 rate = FixedPointMathLib.max(_p().calcVariableInterestRate0(), _p().calcVariableInterestRate1());
        if (rate == 0) return 30 days;
        secs_ = FixedPointMathLib.min(30 days, 365 days * 5e24 / rate);
    }

    function _interestGuard() internal override returns (bool skip_) {
        if (!knobRates) return false;
        uint256 snap = vm.snapshotState();
        pair.updateState();
        uint256 borrowed0 = _borrowed(true);
        uint256 borrowed1 = _borrowed(false);
        try pair.liquidate() { } catch { }
        skip_ = _borrowed(true) < borrowed0 || _borrowed(false) < borrowed1;
        vm.revertToStateAndDelete(snap);
    }

    function _clearKnobs() internal {
        knobBurnFee = false;
        knobSwapFee = false;
        knobRates = false;
        knobOrderFactor = false;
        knobTickCaps = false;
        knobLoanFee = false;
        knobLabel = "base values";
    }

    function _knobBurnFee(uint24 fee) internal {
        knobBurnFee = true;
        burnFeeKnob = fee;
        knobLabel = string.concat("burn fee ", vm.toString(uint256(fee)));
    }

    function _knobRates(InterestParams memory p) internal {
        knobRates = true;
        ratesKnob = p;
        knobLabel = string.concat(
            "protocol share ",
            vm.toString(uint256(p.protocolInterestFeePips)),
            ", optimal point ",
            vm.toString(uint256(p.optimalPointBps)),
            ", rates ",
            vm.toString(uint256(p.interestRateBaseBps)),
            "/",
            vm.toString(uint256(p.interestRateOptimalBps)),
            "/",
            vm.toString(uint256(p.interestRateAddBps))
        );
    }

    function _knobCaps(uint32 orderFactor, uint32 perTick, uint32 perRange) internal {
        knobOrderFactor = true;
        orderFactorKnob = orderFactor;
        knobTickCaps = true;
        perTickKnob = perTick;
        perRangeKnob = perRange;
        knobLabel = string.concat(
            "lent order factor ",
            vm.toString(uint256(orderFactor)),
            ", per tick ",
            vm.toString(uint256(perTick)),
            ", per group ",
            vm.toString(uint256(perRange))
        );
    }

    function _knobCheapest() internal {
        knobBurnFee = true;
        burnFeeKnob = 0;
        knobSwapFee = true;
        lpSwapFeeKnob = 1;
        protocolSwapFeeKnob = 0;
        knobLoanFee = true;
        loanFeeKnob = 0;
        knobLabel = "every fee at its minimum";
    }

    function _knobDearest() internal {
        knobBurnFee = true;
        burnFeeKnob = 200_000;
        knobSwapFee = false;
        knobLoanFee = true;
        loanFeeKnob = 100_000;
        knobLabel = "burn fee and loan fee at their maximum";
    }

    function _ratesRow(uint256 i) internal pure returns (InterestParams memory p_) {
        p_ = InterestParams({
            protocolInterestFeePips: 150_000,
            optimalPointBps: 9000,
            interestRateBaseBps: 0,
            interestRateOptimalBps: 1500,
            interestRateAddBps: 18_500
        });
        if (i == 1) p_.protocolInterestFeePips = 0;
        else if (i == 2) p_.protocolInterestFeePips = 900_000;
        else if (i == 3) (p_.interestRateBaseBps, p_.interestRateOptimalBps, p_.interestRateAddBps) = (100_000, 0, 0);
        else if (i == 4) (p_.interestRateOptimalBps, p_.interestRateAddBps) = (0, 0);
        else if (i == 5) p_.optimalPointBps = 1;
        else if (i == 6) p_.optimalPointBps = 9999;
    }

    function _drawRates(uint256 seed) internal pure returns (InterestParams memory p_) {
        uint256 mode = seed % 6;
        p_.protocolInterestFeePips = uint24(mode == 0 ? 0 : mode == 1 ? 900_000 : (seed >> 8) % 900_001);
        p_.optimalPointBps = uint16(1 + (seed >> 40) % 9999);
        uint256 base = (seed >> 72) % 100_001;
        if ((seed >> 4) % 4 == 0) base = 0;
        uint256 optimal = (seed >> 104) % (100_001 - base);
        uint256 add = (seed >> 136) % (100_001 - base - optimal);
        (p_.interestRateBaseBps, p_.interestRateOptimalBps, p_.interestRateAddBps) =
        (uint32(base), uint32(optimal), uint32(add));
    }

    function _jitAt(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _fund(dina);
        (bool ok,, uint256 free0,, uint256 free1) = _jit(0);
        if (!ok) {
            why = "the mint, the swaps or the burn did not land";
            return false;
        }
        (bool paidOk,, uint256 paid0,, uint256 paid1) = _jit(burnFeeKnob);
        assertTrue(paidOk, "the same sequence lands at the fee under test");
        assertApproxEqAbs(
            (free0 - paid0) * 1e6 / free0, burnFeeKnob, 1, "the burn fee takes its share of what leaves (token0)"
        );
        assertApproxEqAbs(
            (free1 - paid1) * 1e6 / free1, burnFeeKnob, 1, "the burn fee takes its share of what leaves (token1)"
        );
        console2.log("JIT|back at fee 0, back at the fee under test, fee in pips", free0, paid0, uint256(burnFeeKnob));
        exercised_ = true;
    }

    function _feeChangeAt(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _fund(dina);
        _setBurnFee(feeFromKnob);
        (uint256 minted,,) = _mintShare(dina, 1, 10);
        if (minted == 0) {
            why = "the mint did not land";
            return false;
        }
        (uint256 basisBefore,) = _p().previewMintBasis();
        (bool ok, uint256 before0,,) = _probeBurn(dina, minted);
        _setBurnFee(feeToKnob);
        (bool okAfter, uint256 after0,,) = _burn(dina, minted);
        if (!ok || !okAfter) {
            why = "the burn did not land";
            return false;
        }
        assertApproxEqRel(
            after0 * (1e6 - feeFromKnob),
            before0 * (1e6 - feeToKnob),
            1e12,
            "an LP already in the pool pays the new burn fee from the next transaction"
        );
        (uint256 basisAfter,) = _p().previewMintBasis();
        assertApproxEqAbs(
            basisBefore - basisAfter, after0, 4, "what the fee kept stays in the basis of the LPs who remain"
        );
        console2.log("FEE-CHANGE|out at the old fee, out at the new fee", before0, after0);
        _check("burn fee changed after the mint");
        exercised_ = true;
    }

    function _ratesAreZero() internal view returns (bool zero_) {
        zero_ = _p().calcVariableInterestRate0() == 0;
    }

    function _readThree() internal view returns (Earned memory y_) {
        (y_.lp,) = _p().previewMintBasis();
        (,, y_.simple) = _p().getSupplyPosition(theLender, true);
        (y_.protocol,) = _p().getAccumulatedProtocolFees();
    }

    function _sharesUnderTheCeilingAt(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 1000, 500);
        _widen();
        ladderStart = 12;
        uint256 unit = _unit(true);
        _setLendFactor(true, 100_000);
        if (_lend(theLender, true, 3000 * unit) != 3000 * unit) {
            why = "the lend of 3000 did not land";
            return false;
        }
        if (!_borrowUpTo(true, 500 * unit)) {
            why = "500 could not be borrowed";
            return false;
        }
        if (knobRates && knobRatesLate) factory.setInterestRates(ratesKnob, _sides(_p()));
        uint256 reserve = _reserve(true);
        uint256 lent = _lent(true);
        assertLe(lent, reserve * _p().getLendFactor(true) / BPS, "the lent total sits under the deposit ceiling");
        uint256 borrowed = _borrowed(true);
        Earned memory y0 = _readThree();
        _nextBlock(_interestWait());
        pair.updateState();
        if (_borrowed(true) < borrowed) {
            why = "a loan was liquidated during the wait";
            return false;
        }
        Earned memory y1 = _readThree();
        _assertShares(y0, y1, reserve, lent);
        _check("interest shares under the ceiling");
        exercised_ = true;
    }

    function _assertShares(Earned memory y0, Earned memory y1, uint256 reserve, uint256 lent) internal view {
        assertGe(y1.lp, y0.lp, "the LP basis never falls while interest accrues");
        assertGe(y1.simple, y0.simple, "a lend never loses value while interest accrues");
        uint256 lpGain = FixedPointMathLib.zeroFloorSub(y1.lp, y0.lp);
        uint256 lendGain = FixedPointMathLib.zeroFloorSub(y1.simple, y0.simple);
        uint256 protocolGain = FixedPointMathLib.zeroFloorSub(y1.protocol, y0.protocol);
        console2.log(
            "SHARES|gain of the LPs (1000), of the lenders (3000), of the protocol (millionths)",
            lpGain * 1e6 / _unit(true),
            lendGain * 1e6 / _unit(true),
            protocolGain * 1e6 / _unit(true)
        );
        if (_ratesAreZero()) {
            assertEq(lpGain + lendGain + protocolGain, 0, "rates at 0: nobody earns interest");
            return;
        }
        assertGt(lpGain, 0, "the LPs earn interest");
        assertGt(lendGain, 0, "the lenders earn interest");
        assertApproxEqAbs(
            lpGain * lent,
            lendGain * reserve,
            4 * (lent + reserve) + lendGain * reserve / 1e5,
            "under the ceiling an LP token and a lent token earn the same"
        );
        (InterestParams memory rates,) = _p().getInterestParams();
        assertApproxEqAbs(
            protocolGain * 1e6,
            (lpGain + lendGain + protocolGain) * rates.protocolInterestFeePips,
            4e6 + protocolGain * 10,
            "the protocol takes its share of the interest"
        );
    }

    function _atOnceScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _setLendFactor(true, 30_000);
        uint256 reached = _swapFeeAtOnce();
        reached += _loanFeeAtOnce();
        reached += _penaltyAtOnce();
        reached += _tickCapsAtOnce();
        reached += _lentOrderFactorAtOnce();
        reached += _minimumAtOnce();
        reached += _toleranceAtOnce();
        console2.log("AT-ONCE|checks that reached their state, of 7", reached);
        _check("settings at once");
        exercised_ = reached >= 4;
        if (!exercised_) why = "fewer than four settings reached their state";
    }

    function _swapFeeAtOnce() internal returns (uint256 reached_) {
        uint256 snap = vm.snapshotState();
        uint128 amountIn = uint128(_reserveIn(true) / 200);
        (bool ok, uint128 before) = _quotedOut(true, amountIn);
        (uint24 lpFee, uint24 protocolFee, uint24 burnFee) = _p().getFeesPips();
        if (ok && lpFee >= 2000) {
            factory.setFees(lpFee / 2, protocolFee, burnFee, 0, 0, 0, 0, _pairList());
            (bool okAfter, uint128 afterOut) = _quotedOut(true, amountIn);
            assertTrue(okAfter, "the same swap still quotes");
            assertGt(afterOut, before, "a halved swap fee prices the next swap in the same block");
            console2.log("AT-ONCE|swap fee halved: output before, after", before, afterOut);
            reached_ = 1;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _loanFeeOf(uint256 amount) internal returns (bool ok_, uint256 fee_) {
        uint256 snap = vm.snapshotState();
        (, uint256 before) = _p().getAccumulatedProtocolFees();
        (ok_,) = _borrowExact(theBorrower, true, amount);
        (, uint256 now1) = _p().getAccumulatedProtocolFees();
        fee_ = now1 - before;
        vm.revertToStateAndDelete(snap);
    }

    function _loanFeeAtOnce() internal returns (uint256 reached_) {
        uint256 snap = vm.snapshotState();
        uint256 amount = _reserve(true) / 1000;
        (bool ok, uint256 base) = _loanFeeOf(amount);
        factory.setProtocolLoanFeePips(0, _sides(_p()));
        (bool okFree, uint256 free) = _loanFeeOf(amount);
        factory.setProtocolLoanFeePips(100_000, _sides(_p()));
        (bool okMax, uint256 most) = _loanFeeOf(amount);
        vm.revertToStateAndDelete(snap);
        console2.log("AT-ONCE|opening fee of the same loan at the base value, at 0, at the maximum", base, free, most);
        if (!ok || !okFree || !okMax) return 0;
        assertEq(free, 0, "opening fee at 0: the next loan pays none");
        assertGt(most, base, "opening fee at its maximum: the next loan pays more than at the base value");
        reached_ = 1;
    }

    function _penaltyAtOnce() internal returns (uint256 reached_) {
        uint256 snap = vm.snapshotState();
        uint256 amount = _reserve(true) / 1000;
        (bool ok, LoanId first) = _borrowExact(theBorrower, true, amount);
        uint16 penalty = _p().getLiquidationPenaltyBps();
        if (ok && penalty <= 3000) {
            LoanInfo memory open = _p().getLoan(first);
            factory.setLiquidationPenaltyBps(penalty + 1000, _pairList());
            (bool again, LoanId second) = _borrowAt(theBorrower, true, amount, open.tick);
            if (again) {
                assertGt(
                    _p().getLoan(second).collateral,
                    open.collateral,
                    "a higher liquidation penalty asks more collateral from the next loan on the same tick"
                );
                assertEq(_p().getLoan(first).collateral, open.collateral, "the open loan keeps its collateral");
                console2.log(
                    "AT-ONCE|collateral of the same loan before, after the penalty rose",
                    open.collateral,
                    _p().getLoan(second).collateral
                );
                reached_ = 1;
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _tickCapsAtOnce() internal returns (uint256 reached_) {
        uint256 snap = vm.snapshotState();
        (bool ok, LoanId first) = _borrowExact(theBorrower, true, _reserve(true) / 1000);
        if (ok) {
            int24 tick = _p().getLoan(first).tick;
            uint256 room = _availableBorrow(tick, true);
            factory.setMaxBorrowPerTickAndRange(0, 0, _pairList());
            assertEq(_availableBorrow(tick, true), 0, "tick ceilings at 0: the tick admits nothing in the same block");
            (bool repaid,,) = _repayLoan(theBorrower, first);
            assertTrue(repaid, "the loan opened before still repays");
            console2.log("AT-ONCE|tick room before the ceilings went to 0", room);
            reached_ = room != 0 ? 1 : 0;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _lentOrderFactorAtOnce() internal returns (uint256 reached_) {
        uint256 snap = vm.snapshotState();
        uint256 size = 10 * _minAmount(true);
        int24 tick = _orderTick(true, 3);
        if (_availableLentOrder(tick, true) >= 3 * size) {
            (uint256 escrowed,) = _placeAt(bob, true, size, tick, true);
            if (escrowed != 0) {
                uint256 id = bobOrders[bobOrders.length - 1];
                factory.setLentOrderFactor(0, _pairList());
                assertEq(_availableLentOrder(tick, true), 0, "lent order factor 0: no lent order in the same block");
                (uint256 again,) = _placeAt(bob, true, size, tick, true);
                assertEq(again, 0, "a new lent order is refused");
                (uint256 plain,) = _placeAt(bob, true, size, tick, false);
                assertGt(plain, 0, "an order that is not lent is not concerned");
                (bool left, uint256 paid,) = _cancel(bob, id, 0, true);
                assertTrue(left, "the lent order placed before still leaves in tokens");
                assertGt(paid, 0, "and is paid");
                console2.log("AT-ONCE|lent order factor to 0: reached");
                reached_ = 1;
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _minimumAtOnce() internal returns (uint256 reached_) {
        uint256 snap = vm.snapshotState();
        uint256 min = _minAmount(true);
        (uint256 escrowed,) = _placeAt(bob, true, 10 * min, _orderTick(true, 4), false);
        if (escrowed != 0) {
            uint256 id = bobOrders[bobOrders.length - 1];
            factory.setMinTokenAmount(true, uint128(20 * min), _pairList());
            (uint256 small,) = _placeAt(bob, true, 10 * min, _orderTick(true, 5), false);
            assertEq(small, 0, "a higher minimum refuses the next small order in the same block");
            (bool slice,, bytes4 err) = _cancel(bob, id, 2 * min, false);
            assertFalse(slice, "the order placed before can no longer be cut under the new minimum");
            assertEq(err, IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector, "refused by the minimum");
            (bool whole,,) = _cancel(bob, id, 0, false);
            assertTrue(whole, "it still leaves whole");
            console2.log("AT-ONCE|order minimum doubled: reached");
            reached_ = 1;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _toleranceAtOnce() internal returns (uint256 reached_) {
        uint256 snap = vm.snapshotState();
        uint128 amountIn = uint128(_reserveIn(true) / 4);
        uint256 inner = vm.snapshotState();
        bool before = _otherSwap(amountIn, true);
        vm.revertToStateAndDelete(inner);
        if (before) {
            try factory.setSwapPriceToleranceBps(1000, _pairList()) {
                assertFalse(_otherSwap(amountIn, true), "a 10 % price tolerance refuses at once the swap that passed");
                console2.log("AT-ONCE|price tolerance to 10 %: reached");
                reached_ = 1;
            } catch { }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _replay(uint8 kind, Shape memory s) internal returns (bool exercised_) {
        if (kind == R_FEE) return _feeScenario(s);
        if (kind == R_LAST_LP) return _lastLpScenario(s);
        if (kind == R_JIT) return _jitAt(s);
        if (kind == R_WHALE_TICK) return _whaleTick(s, burnFeeKnob);
        if (kind == R_WHALE_GLOBAL) return _whaleGlobal(s, burnFeeKnob);
        if (kind == R_BURN_RULE) return _burnRuleScenario(s);
        if (kind == R_FIRST) return _firstComeScenario(s);
        if (kind == R_FLASH) return _flashScenario(s);
        if (kind == R_FLASH_LEND) return _flashFundedLendScenario(s);
        if (kind == R_INTEREST) return _interestScenario(s);
        if (kind == R_BUDGET) return _budgetScenario(s);
        if (kind == R_CAPACITY_FRESH) return _capacityFresh(s);
        if (kind == R_CAPACITY_SEASONED) return _capacitySeasoned(s);
        if (kind == R_THREE_FORMS) return _threeFormsExitScenario(s);
        if (kind == R_SATELLITE) return _satelliteScenario(s);
        if (kind == R_PAUSE_ENTRIES) return _entryPauseScenario(s);
        if (kind == R_ONE_DOOR) return _oneDoorScenario(s);
        if (kind == R_IMMEDIATE) return _immediateScenario(s);
        if (kind == R_AT_ONCE) return _atOnceScenario(s);
        if (kind == R_CAPPED) return _sharesUnderTheCeilingAt(s);
        if (kind == R_ONE_ORDER) return _lentOrderCeilingsScenario(s);
        return _feeChangeAt(s);
    }

    function _replayOne(uint8 kind, Shape memory s, string memory label) internal returns (bool ok_) {
        why = "";
        uint256 snap = vm.snapshotState();
        ok_ = _replay(kind, s);
        string memory reason = ok_ ? "" : string.concat("|", why);
        vm.revertToStateAndDelete(snap);
        console2.log(string.concat(ok_ ? "EXERCISED|" : "SKIPPED|", label, reason));
    }

    function _curves(uint8 kind, string memory name, bool three) internal returns (uint256 hit_) {
        for (uint256 i; i < CURVES; ++i) {
            if (three && i != 0 && i != 4 && i != 9) continue;
            if (_replayOne(kind, _loopShape(i), string.concat(name, "|", knobLabel, "|curve ", vm.toString(i)))) {
                ++hit_;
            }
        }
        console2.log(
            string.concat("TABLE|", name, "|", knobLabel, "|curves exercised, curves"), hit_, three ? 3 : CURVES
        );
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLpFlashParamsSettingsTest is HumanSpecLpFlashParamsSettingsFixture {
    function _fees() internal pure returns (uint24[4] memory fees_) {
        fees_ = [uint24(0), 1000, 77_777, 200_000];
    }

    function test_burnFee_staysInThePool_atEachFee_tenCurves() public {
        uint24[4] memory fees = _fees();
        for (uint256 k; k < fees.length; ++k) {
            _knobBurnFee(fees[k]);
            assertGt(_curves(R_FEE, "burn fee stays in the pool", false), 0, "no curve at this burn fee");
        }
    }

    function test_burnFee_lastLpPaysNone_atEachFee_tenCurves() public {
        uint24[4] memory fees = _fees();
        for (uint256 k; k < fees.length; ++k) {
            _knobBurnFee(fees[k]);
            assertEq(_curves(R_LAST_LP, "last LP pays no burn fee", false), CURVES, "every curve at this burn fee");
        }
    }

    function test_burnFee_takesItsShareOfLiquidityThatCameForTwoSwaps_atEachFee_tenCurves() public {
        uint24[4] memory fees = _fees();
        for (uint256 k; k < fees.length; ++k) {
            _knobBurnFee(fees[k]);
            assertGt(_curves(R_JIT, "liquidity for two swaps", false), 0, "no curve at this burn fee");
        }
    }

    function test_burnFee_whaleMint_atEachFee_tenCurves() public {
        uint24[4] memory fees = _fees();
        for (uint256 k; k < fees.length; ++k) {
            _knobBurnFee(fees[k]);
            assertGt(_curves(R_WHALE_TICK, "whale, tick", false), 0, "no curve at this burn fee (tick)");
            assertGt(_curves(R_WHALE_GLOBAL, "whale, global", false), 0, "no curve at this burn fee (global)");
        }
    }

    function test_burnFee_lpExitRuleAndFirstCome_atEachFee_threeCurves() public {
        uint24[4] memory fees = _fees();
        for (uint256 k; k < fees.length; ++k) {
            _knobBurnFee(fees[k]);
            _curves(R_BURN_RULE, "burn, common exit rule", false);
            _curves(R_FIRST, "first come first served", true);
        }
    }

    function test_burnFee_changedAfterTheLpEntered_table_tenCurves() public {
        uint24[5] memory from = [uint24(1000), 200_000, 0, 1000, 0];
        uint24[5] memory to = [uint24(200_000), 0, 200_000, 0, 1000];
        _clearKnobs();
        for (uint256 k; k < from.length; ++k) {
            (feeFromKnob, feeToKnob) = (from[k], to[k]);
            knobLabel = string.concat("burn fee ", vm.toString(uint256(from[k])), " -> ", vm.toString(uint256(to[k])));
            assertGt(_curves(R_FEE_CHANGE, "burn fee changed after", false), 0, "no curve for this change");
        }
    }

    function testFuzz_burnFee_anyFee(uint256 seed, uint24 fee, uint24 feeAfter) public {
        _knobBurnFee(uint24(bound(fee, 0, 200_000)));
        Shape memory s = _seededShape(seed);
        uint256 snap = vm.snapshotState();
        _feeScenario(s);
        vm.revertToState(snap);
        _lastLpScenario(s);
        vm.revertToState(snap);
        _jitAt(s);
        vm.revertToState(snap);
        (feeFromKnob, feeToKnob) = (burnFeeKnob, uint24(bound(feeAfter, 0, 200_000)));
        _feeChangeAt(s);
    }

    function test_burnFee_seededDraws_counts() public {
        uint256[4] memory hit;
        for (uint256 i; i < DRAWS; ++i) {
            uint256 seed = uint256(keccak256(abi.encode("burn fee", i)));
            uint256 mode = seed % 5;
            _knobBurnFee(uint24(mode == 0 ? 0 : mode == 1 ? 200_000 : (seed >> 8) % 200_001));
            (feeFromKnob, feeToKnob) = (burnFeeKnob, uint24((seed >> 40) % 200_001));
            Shape memory s = _seededShape(seed);
            string memory label = string.concat(knobLabel, "|", _shapeName(s));
            if (_replayOne(R_FEE, s, string.concat("drawn burn fee, stays in the pool|", label))) ++hit[0];
            if (_replayOne(R_LAST_LP, s, string.concat("drawn burn fee, last LP|", label))) ++hit[1];
            if (_replayOne(R_JIT, s, string.concat("drawn burn fee, two swaps|", label))) ++hit[2];
            if (_replayOne(R_FEE_CHANGE, s, string.concat("drawn burn fee, changed after|", label))) ++hit[3];
        }
        console2.log("SWEEP|burn fee|stays in the pool, last LP, two swaps (of 48)", hit[0], hit[1], hit[2]);
        console2.log("SWEEP|burn fee|changed after (of 48)", hit[3]);
    }

    function test_interest_sameRatePerToken_atEachRateSetting_tenCurves() public {
        for (uint256 k; k < RATE_ROWS; ++k) {
            _knobRates(_ratesRow(k));
            assertGt(_curves(R_INTEREST, "interest, same rate per token", false), 0, "no curve at this rate setting");
        }
    }

    function test_interest_underTheCeiling_sameGainPerToken_protocolTakesItsShare_atEachRateSetting_tenCurves() public {
        for (uint256 k; k < RATE_ROWS; ++k) {
            _knobRates(_ratesRow(k));
            assertGt(_curves(R_CAPPED, "interest shares under the ceiling", false), 0, "no curve at this setting");
        }
        knobRatesLate = true;
        for (uint256 k = 1; k < RATE_ROWS; ++k) {
            _knobRates(_ratesRow(k));
            knobLabel = string.concat("set after the loans, ", knobLabel);
            assertGt(_curves(R_CAPPED, "interest shares, rates changed after", false), 0, "no curve after the change");
        }
    }

    function testFuzz_interest_anyRates(uint256 seed, uint256 settings) public {
        _knobRates(_drawRates(settings));
        Shape memory s = _seededShape(seed);
        uint256 snap = vm.snapshotState();
        _interestScenario(s);
        vm.revertToState(snap);
        knobRatesLate = (settings >> 250) % 2 == 0;
        _sharesUnderTheCeilingAt(s);
    }

    function test_interest_quasiZeroRateOnSixDecimals_aLentCollateralGainingUnderOneUnitReadsUnchanged() public {
        testFuzz_interest_anyRates(
            45_432_705_423_752_670_481_993_002_402_102_211_999_781_250_457_584_627_483_971_848_671_739_524_444_013,
            40_564_819_207_303_340_847_894_502_572_289
        );
    }

    function test_interest_seededDraws_counts() public {
        uint256[2] memory hit;
        for (uint256 i; i < DRAWS; ++i) {
            uint256 seed = uint256(keccak256(abi.encode("interest", i)));
            _knobRates(_drawRates(seed));
            Shape memory s = _seededShape(seed);
            string memory label = string.concat(knobLabel, "|", _shapeName(s));
            if (_replayOne(R_INTEREST, s, string.concat("drawn rates, same rate per token|", label))) ++hit[0];
            if (_replayOne(R_CAPPED, s, string.concat("drawn rates, shares under the ceiling|", label))) ++hit[1];
        }
        console2.log("SWEEP|interest|same rate per token, shares under the ceiling (of 48)", hit[0], hit[1]);
    }

    function test_deposits_commonCeilingAndThreeLevels_atEachOrderFactorAndTickCeiling_tenCurves() public {
        uint32[5] memory factor = [uint32(100_000), 10_000, 0, 100_000, 100_000];
        uint32[5] memory perTick = [uint32(200_000), 20_000, 200_000, 0, 5250];
        uint32[5] memory perRange = [uint32(100_000), 5250, 100_000, 0, 20_000];
        for (uint256 k; k < 5; ++k) {
            _knobCaps(factor[k], perTick[k], perRange[k]);
            _curves(R_BUDGET, "deposit ceiling", false);
            _curves(R_CAPACITY_FRESH, "borrowable raised, fresh pool", false);
            _curves(R_CAPACITY_SEASONED, "borrowable raised, seasoned pool", false);
            _curves(R_THREE_FORMS, "exit rule, three forms", false);
        }
    }

    function test_lentOrder_limitedByItsTickAndItsGroup_atEachOrderFactorAndTickCeiling_tenCurves() public {
        uint32[5] memory factor = [uint32(100_000), 10_000, 0, 100_000, 100_000];
        uint32[5] memory perTick = [uint32(200_000), 20_000, 200_000, 0, 5250];
        uint32[5] memory perRange = [uint32(100_000), 5250, 100_000, 0, 20_000];
        uint256[5] memory pinned = [uint256(2), CURVES, CURVES, CURVES, 6];
        uint256[5] memory limited;
        for (uint256 k; k < 5; ++k) {
            _knobCaps(factor[k], perTick[k], perRange[k]);
            limited[k] = _curves(R_ONE_ORDER, "one lent order under its tick, its group, the common ceiling", false);
        }
        for (uint256 k; k < 5; ++k) {
            assertEq(limited[k], pinned[k], "curves where its tick or its group holds one lent order under the ceiling");
        }
    }

    function test_lendRaisesBorrowable_threeLevels_atEachLendRatioAndLendFactor_tenCurves() public {
        uint16[6] memory lend = [uint16(5000), 0, 10_000, 9000, 9000, 1];
        uint32[6] memory factor = [uint32(50_000), 50_000, 50_000, 10_000, 1_000_000, 50_000];
        knobCapacity = true;
        for (uint256 k; k < 6; ++k) {
            (capacityLendKnob, capacityFactorKnob) = (lend[k], factor[k]);
            knobLabel = string.concat(
                "lends ", vm.toString(uint256(lend[k])), ", lend factor ", vm.toString(uint256(factor[k]))
            );
            _curves(R_CAPACITY_FRESH, "borrowable raised, fresh pool", false);
            _curves(R_CAPACITY_SEASONED, "borrowable raised, seasoned pool", false);
        }
    }

    function testFuzz_lendRaisesBorrowable_threeLevels_anyLendRatioAndLendFactor(uint256 seed, uint256 settings)
        public
    {
        knobCapacity = true;
        capacityLendKnob = uint16(settings % 4 == 0 ? 0 : (settings >> 8) % 10_001);
        capacityFactorKnob = uint32((settings >> 32) % 1_000_001);
        _capacityScenario(_seededShape(seed), (seed >> 200) % 2 == 0);
    }

    function testFuzz_deposits_anyOrderFactorAndTickCeiling(uint256 seed, uint256 settings) public {
        _knobCaps(uint32(settings % 100_001), uint32((settings >> 32) % 200_001), uint32((settings >> 64) % 100_001));
        Shape memory s = _seededShape(seed);
        uint256 snap = vm.snapshotState();
        _budgetScenario(s);
        vm.revertToState(snap);
        _capacityScenario(s, (seed >> 200) % 2 == 0);
        vm.revertToState(snap);
        _lentOrderCeilingsScenario(s);
    }

    function test_deposits_seededDraws_counts() public {
        uint256[2] memory hit;
        for (uint256 i; i < DRAWS; ++i) {
            uint256 seed = uint256(keccak256(abi.encode("deposits", i)));
            _knobCaps(uint32(seed % 100_001), uint32((seed >> 32) % 200_001), uint32((seed >> 64) % 100_001));
            Shape memory s = _seededShape(seed);
            string memory label = string.concat(knobLabel, "|", _shapeName(s));
            if (_replayOne(R_BUDGET, s, string.concat("drawn ceilings, deposit ceiling|", label))) ++hit[0];
            if (_replayOne(R_CAPACITY_SEASONED, s, string.concat("drawn ceilings, three levels|", label))) ++hit[1];
        }
        console2.log("SWEEP|deposits|deposit ceiling, three levels (of 48)", hit[0], hit[1]);
    }

    function test_flash_neverPaysTheBorrower_atTheFeeBounds_tenCurves() public {
        _knobCheapest();
        assertGt(_curves(R_FLASH, "flash", false), 0, "no curve with every fee at its minimum");
        assertGt(_curves(R_FLASH_LEND, "flash-funded lend", false), 0, "no curve refused it, fees at their minimum");
        _knobDearest();
        assertGt(_curves(R_FLASH, "flash", false), 0, "no curve with the fees at their maximum");
        assertGt(_curves(R_FLASH_LEND, "flash-funded lend", false), 0, "no curve refused it, fees at their maximum");
    }

    function testFuzz_flash_neverPaysTheBorrower_anyFees(uint256 seed, uint256 settings) public {
        knobBurnFee = true;
        burnFeeKnob = uint24(settings % 200_001);
        knobLoanFee = true;
        loanFeeKnob = uint24((settings >> 32) % 100_001);
        knobSwapFee = (settings >> 64) % 2 == 0;
        (lpSwapFeeKnob, protocolSwapFeeKnob) = (uint24(1 + (settings >> 72) % 1000), 0);
        _flashScenario(_seededShape(seed));
    }

    function test_pause_andOtherRules_doNotLeanOnTheBaseFees_tenCurves() public {
        _knobCheapest();
        _curves(R_PAUSE_ENTRIES, "entries paused", false);
        assertEq(_curves(R_ONE_DOOR, "one door paused", false), CURVES, "every curve, fees at their minimum");
        _curves(R_SATELLITE, "pair and supply token", false);
        _curves(R_IMMEDIATE, "parameter change at once", false);
        _knobDearest();
        _curves(R_PAUSE_ENTRIES, "entries paused", false);
        assertEq(_curves(R_ONE_DOOR, "one door paused", false), CURVES, "every curve, fees at their maximum");
        _curves(R_SATELLITE, "pair and supply token", false);
        _curves(R_IMMEDIATE, "parameter change at once", false);
    }

    function test_param_theOtherSettingsApplyAtOnce_tenCurves() public {
        _clearKnobs();
        assertGt(_curves(R_AT_ONCE, "other settings at once", false), 0, "no curve reached four settings");
    }

    function testFuzz_param_theOtherSettingsApplyAtOnce(uint256 seed) public {
        _atOnceScenario(_seededShape(seed));
    }
}

contract HumanSpecSettingsAdminHandler {
    HumanSpecLpFlashParamsSettingsInvariantBase internal immutable suite;

    constructor(HumanSpecLpFlashParamsSettingsInvariantBase suite_) {
        suite = suite_;
    }

    function setSettings(uint256 seed) external {
        suite.actSetSettings(seed);
    }
}

abstract contract HumanSpecLpFlashParamsSettingsInvariantBase is HumanSpecLpFlashParamsInvariantBase {
    HumanSpecSettingsAdminHandler internal admin;
    uint256 public settingChanges;

    function setUp() public override {
        super.setUp();
        admin = new HumanSpecSettingsAdminHandler(this);
        targetContract(address(admin));
    }

    function actSetSettings(uint256 seed) external {
        uint256 pick = seed % 5;
        uint256 mode = (seed >> 4) % 4;
        uint256 value = seed >> 8;
        if (pick == 0) {
            _setBurnFee(uint24(mode == 0 ? 0 : mode == 1 ? 200_000 : value % 200_001));
        } else if (pick == 1) {
            factory.setBorrowLimitBps(uint16(mode == 0 ? 0 : mode == 1 ? 9999 : value % 10_000), _pairList());
        } else if (pick == 2) {
            factory.setLendBorrowBps(uint16(mode == 0 ? 0 : mode == 1 ? 10_000 : value % 10_001), _pairList());
        } else if (pick == 3) {
            _setLendFactor(true, uint32(mode == 0 ? 0 : mode == 1 ? 1_000_000 : value % 1_000_001));
        } else {
            factory.setProtocolLoanFeePips(uint24(mode == 0 ? 0 : mode == 1 ? 100_000 : value % 100_001), _sides(_p()));
        }
        ++settingChanges;
    }

    function afterInvariant() public view override {
        super.afterInvariant();
        console2.log("INVARIANT|changes of a setting in the run", settingChanges);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLpFlashParamsSettingsInvariantFlattestCurveModel is HumanSpecLpFlashParamsSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLpFlashParamsSettingsInvariantDefaultCurveModel is HumanSpecLpFlashParamsSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 4, fee: UTILIZATION_FEE, decimals0: 6, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLpFlashParamsSettingsInvariantSteepestCurveModel is HumanSpecLpFlashParamsSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 9, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 6 });
    }
}
