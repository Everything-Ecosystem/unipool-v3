// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { HumanSpecLendInvariantBase } from "./HumanSpecLend.t.sol";
import { HumanSpecLpFlashParamsFixture } from "./HumanSpecLpFlashParams.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

abstract contract HumanSpecLendSettingsFixture is HumanSpecLpFlashParamsFixture {
    struct Ratios {
        uint16 reserveBps;
        uint16 lendBps;
        uint32 factorBps;
    }

    struct LpOut {
        uint256 reserveOut;
        bool held;
        bool byRule;
        bool roomLeft;
    }

    uint256 internal constant ROWS = 9;
    uint256 internal constant PAIRS = 20;
    uint256 internal constant DRAWS = 48;
    uint8 internal constant K_BORROWABLE = 0;
    uint8 internal constant K_FORMS = 1;
    uint8 internal constant K_MARGIN = 2;
    uint8 internal constant K_FIRST = 3;
    uint8 internal constant K_EXAMPLE = 4;
    uint8 internal constant K_CHANGED = 5;
    uint8 internal constant K_SEASONED = 6;
    uint8 internal constant K_SEASONED_DRAWN = 7;

    bool internal seasonedOn;
    Ratios internal seasonedRatios;

    function _seasonedSettings() internal override {
        if (!seasonedOn) {
            super._seasonedSettings();
            return;
        }
        _apply(seasonedRatios);
    }

    function _seasonedRow(uint256 i) internal pure returns (Ratios memory r_) {
        uint16[12] memory reserve = [uint16(50), 50, 50, 50, 0, 1000, 1000, 300, 50, 8500, 9999, 8500];
        uint16[12] memory lend = [uint16(9000), 0, 10_000, 1000, 9000, 1000, 9000, 9000, 9000, 9000, 10_000, 9000];
        uint32[12] memory factor =
            [uint32(30_000), 30_000, 30_000, 30_000, 30_000, 30_000, 30_000, 5000, 1_000_000, 30_000, 30_000, 10_000];
        r_ = Ratios({ reserveBps: reserve[i], lendBps: lend[i], factorBps: factor[i] });
    }

    function _seasonedRows(uint256 from, uint256 to) internal returns (uint256 total_) {
        for (uint256 k = from; k < to; ++k) {
            Ratios memory r = _seasonedRow(k);
            uint256 hit;
            for (uint256 i; i < CURVES; ++i) {
                string memory label =
                    string.concat("exit rule with accrued interest|", _ratiosName(r), "|curve ", vm.toString(i));
                if (_one(K_SEASONED, _loopShape(i), r, r, true, label)) ++hit;
            }
            console2.log(
                string.concat("TABLE|exit rule with accrued interest|", _ratiosName(r), "|curves exercised"),
                hit,
                CURVES
            );
            total_ += hit;
        }
    }

    function _seasonedAt(Shape memory s, Ratios memory r) internal returns (bool exercised_) {
        seasonedOn = true;
        seasonedRatios = r;
        console2.log(string.concat("SEASONED|settings really applied|", _ratiosName(r)));
        exercised_ = _seasonedExitScenario(s);
    }

    function _row(uint256 i) internal pure returns (Ratios memory r_) {
        uint16[ROWS] memory reserve = [uint16(8500), 9000, 5000, 9500, 8500, 3000, 8500, 0, 9999];
        uint16[ROWS] memory lend = [uint16(9000), 8500, 10_000, 1000, 0, 9000, 9000, 10_000, 10_000];
        uint32[ROWS] memory factor = [uint32(10_000), 10_000, 20_000, 10_000, 10_000, 100_000, 5000, 20_000, 1_000_000];
        r_ = Ratios({ reserveBps: reserve[i], lendBps: lend[i], factorBps: factor[i] });
    }

    function _pair(uint256 i) internal pure returns (Ratios memory from_, Ratios memory to_, bool tight_) {
        from_ = Ratios({ reserveBps: 8500, lendBps: 9000, factorBps: 10_000 });
        to_ = Ratios({ reserveBps: 8500, lendBps: 9000, factorBps: 10_000 });
        tight_ = i != 1 && i != 3 && i != 8;
        if (i == 0 || i == 1) to_.lendBps = 0;
        else if (i == 2 || i == 3) to_.factorBps = 0;
        else if (i == 4) to_.factorBps = 1_000_000;
        else if (i == 5) (to_.reserveBps, to_.lendBps) = (9000, 8500);
        else if (i == 6) to_.reserveBps = 3000;
        else if (i == 7) from_.lendBps = 0;
        else if (i == 8) to_.factorBps = 2000;
        else if (i == 9) to_.reserveBps = 0;
        else if (i == 10) to_.factorBps = 2200;
        else (from_, to_) = (_row(i - 11), _row(i - 11));
        if (i > 10) to_.factorBps = 2200;
    }

    function _draw(uint256 seed, uint256 max, uint256 base) internal pure returns (uint256 value_) {
        uint256 mode = seed % 8;
        if (mode == 0) return 0;
        if (mode == 1) return max;
        if (mode == 2) return base;
        if (mode == 3) return (seed >> 8) % (max / 100 + 1);
        return (seed >> 8) % (max + 1);
    }

    function _drawRatios(uint256 seed) internal pure returns (Ratios memory r_) {
        r_.reserveBps = uint16(_draw(uint256(keccak256(abi.encode(seed, 0))), 9999, 8500));
        r_.lendBps = uint16(_draw(uint256(keccak256(abi.encode(seed, 1))), 10_000, 9000));
        r_.factorBps = uint32(_draw(uint256(keccak256(abi.encode(seed, 2))), 1_000_000, 10_000));
    }

    function _ratiosName(Ratios memory r) internal view returns (string memory name_) {
        name_ = string.concat(
            "reserves ",
            vm.toString(uint256(r.reserveBps)),
            ", lends ",
            vm.toString(uint256(r.lendBps)),
            ", lend factor ",
            vm.toString(uint256(r.factorBps))
        );
    }

    function _apply(Ratios memory r) internal {
        factory.setBorrowLimitBps(r.reserveBps, _pairList());
        factory.setLendBorrowBps(r.lendBps, _pairList());
        _setLendFactor(true, r.factorBps);
    }

    function _milli(uint256 amount) internal view returns (uint256 thousandths_) {
        thousandths_ = amount * 1000 / _unit(true);
    }

    function _ruleWithLent(uint256 lent) internal view returns (uint256 borrowable_) {
        uint256 reserve = _reserve(true);
        borrowable_ = reserve * _p().getBorrowLimitBps() / BPS
            + FixedPointMathLib.min(reserve * _p().getLendFactor(true) / BPS, lent) * _p().getLendBorrowBps() / BPS;
    }

    function _ruleRoom() internal view returns (uint256 room_) {
        room_ = FixedPointMathLib.zeroFloorSub(_reserve(true) * _p().getLendFactor(true) / BPS, _lent(true));
    }

    function _pastTheCeiling() internal view returns (bool past_) {
        past_ = _lent(true) > _reserve(true) * _p().getLendFactor(true) / BPS;
    }

    function _assertRule(string memory stage) internal view {
        assertEq(
            _cap(true),
            _ruleBorrowable(true),
            string.concat(
                stage, ": borrowable = reserve x reserve ratio + min(reserve x lend factor, lent) x lend ratio"
            )
        );
        assertEq(
            _p().getMaxLendAssets(true),
            _ruleRoom(),
            string.concat(stage, ": what can still be lent = reserve x lend factor - lent")
        );
    }

    function _repayWhole(address who, LoanId id, bool requireCash) internal returns (bool ok_, bytes4 err_) {
        LoanInfo memory info = _p().getLoan(id);
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(who);
        try pair.repay(
            RepayParams({
                loanId: id,
                amount: info.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: requireCash,
                callbackData: ""
            }),
            batch
        ) returns (
            bool success, uint256, bytes memory kept
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ok_ = success;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _lenderExit(address who) internal returns (uint256 out_, bool held_) {
        (,, uint256 value) = _p().getSupplyPosition(who, true);
        uint256 quoted = _p().getMaxUnlendAssets(who, true);
        held_ = quoted < value;
        if (held_) {
            (bool over, bytes4 err) = _unlendAssets(who, true, quoted + 1);
            assertFalse(over, "lender: one wei past the largest exit is refused");
            assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "lender: refused by the exit rule");
        }
        if (quoted != 0) {
            uint256 before = token0.balanceOf(who);
            (bool ok,) = _unlendAssets(who, true, quoted);
            assertTrue(ok, "lender: the largest exit lands");
            out_ = token0.balanceOf(who) - before;
            assertEq(out_, quoted, "lender: paid in tokens");
            assertGe(_cap(true), _debt(true), "lender: borrowed <= borrowable after the exit");
            if (held_ && _cap(true) >= _debt(true)) {
                assertLe(_cap(true) - _debt(true), 1, "lender: the largest exit stops on the limit");
            }
        }
        assertEq(_cap(true), _ruleBorrowable(true), "lender: the borrowable follows the rule after the exit");
    }

    function _lpExit(address who) internal returns (LpOut memory o_) {
        uint256 all = _lpOf(who);
        (uint256 best, bytes4 errAbove) = _maxBurn(who);
        o_.held = best < all;
        o_.byRule = errAbove == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector;
        if (o_.held && !o_.byRule) {
            assertTrue(_isBurnRefusal(errAbove), "LP: a held burn is held by a known limit");
            console2.log("LP|held by another limit than the exit rule, selector", uint256(uint32(errAbove)));
        }
        if (best == 0) return o_;
        uint256 reserveBefore = _reserve(true);
        (bool ok,,,) = _burn(who, best);
        assertTrue(ok, "LP: the largest burn lands");
        o_.reserveOut = reserveBefore - _reserve(true);
        assertGe(_cap(true), _debt(true), "LP: borrowed <= borrowable after the burn");
        assertEq(_cap(true), _ruleBorrowable(true), "LP: the borrowable follows the rule after the burn");
        o_.roomLeft = _p().getMaxLendAssets(true) > reserveBefore / 1e6;
    }

    function _borrowableAt(Shape memory s, Ratios memory r, Ratios memory next) internal returns (bool exercised_) {
        _openFresh(s, 1000, 500);
        _widen();
        _fund(hugo);
        bool carolIn = r.reserveBps >= 1000 && _carolBorrows(false, _reserve(false) / 1000);
        _apply(r);
        _assertRule("pool only");
        uint256 size = FixedPointMathLib.min(_p().getMaxLendAssets(true) / 4, 100 * _unit(true));
        if (size < 20 * _minAmount(true)) {
            assertEq(
                _lendError(theLender, true, 100 * _unit(true)),
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
                "past the deposit ceiling a lend is refused"
            );
            why = "the deposit ceiling holds no lend at this lend factor";
            return false;
        }
        if (_lend(theLender, true, size) != size) {
            why = "the simple lend did not land";
            return false;
        }
        _assertRule("after a simple lend");
        uint256 placed = _placeLent(bob, true, size);
        _assertRule("after lent orders");
        bool collateral;
        if (carolIn) (collateral,) = _toggleCollateral(carol, carolLoan, true);
        _assertRule("after a lent collateral");
        _borrowUpTo(true, _cap(true) / 2);
        _assertRule("after a debt");
        bool past = _borrowablePastTheCeiling();
        console2.log(
            "BORROWABLE|lent orders placed, collateral lent (1 = yes), lent past the ceiling (1 = yes)",
            _milli(placed),
            collateral ? 1 : 0,
            past ? 1 : 0
        );
        console2.log(
            "BORROWABLE|reserve, lent, borrowable (thousandths)",
            _milli(_reserve(true)),
            _milli(_lent(true)),
            _milli(_cap(true))
        );
        _apply(next);
        _assertRule("after the settings changed");
        console2.log("BORROWABLE|borrowable once the settings changed (thousandths)", _milli(_cap(true)));
        _check("borrowable at a setting");
        exercised_ = placed != 0 || collateral;
        if (!exercised_) why = "only the simple lend landed";
    }

    function _borrowablePastTheCeiling() internal returns (bool past_) {
        uint256 room = _p().getMaxLendAssets(true);
        if (room != 0 && room <= 2 * _reserve(true)) _lend(hugo, true, room);
        _assertRule("after the ceiling was filled");
        if (!_burnShare(1, 3)) return false;
        _assertRule("after a third of the liquidity left");
        past_ = _pastTheCeiling();
        if (past_) assertEq(_p().getMaxLendAssets(true), 0, "past the ceiling nothing more can be lent");
    }

    function _formsAt(Shape memory s, Ratios memory r) internal returns (bool exercised_) {
        _openFresh(s, 1000, 500);
        _widen();
        if (!_carolBorrows(false, _reserve(false) / 1000)) {
            why = "Carol could not borrow";
            return false;
        }
        _apply(r);
        (bool ok, Forms memory f) = _formsLaid();
        if (!ok) return false;
        if (f.capAfter <= f.step || !_borrowUpTo(true, f.capAfter - f.step)) {
            why = "the debt could not be laid just under the limit";
            return false;
        }
        uint256 under = vm.snapshotState();
        if (!_borrowUpTo(true, f.capAfter)) {
            why = "the last loan to the limit did not land";
            return false;
        }
        _assertEachFormLeavesInCash(f);
        _assertRepayLeavesInCash(f);
        _check("three forms on the limit");
        vm.revertToState(under);
        console2.log(
            "FORMS|size, borrowable with the three, after one left (thousandths)",
            _milli(f.x),
            _milli(f.capFull),
            _milli(f.capAfter)
        );
        if (!_borrowUpTo(true, f.capAfter + 1)) {
            if (f.capAfter == f.capFull) {
                console2.log("FORMS|an exit takes no margin at this setting: no debt can sit past the limit");
                return true;
            }
            why = "the last loan past the limit did not land";
            return false;
        }
        _assertSimpleLendIsHeld(f);
        _assertLentOrderIsHeld(f);
        _assertCollateralIsHeld();
        _check("three forms past the limit");
        exercised_ = true;
    }

    function _formsLaid() internal returns (bool ok_, Forms memory f_) {
        (bool lentOk,) = _toggleCollateral(carol, carolLoan, true);
        if (!lentOk) {
            why = "Carol's collateral could not be lent";
            return (false, f_);
        }
        f_.x = _lent(true);
        if (_lend(theLender, true, f_.x) != f_.x) {
            why = "the simple lend of the same size did not land";
            return (false, f_);
        }
        if (!_placeOneLent(bob, f_.x) || bobOrders.length != 1 || _lent(true) != 3 * f_.x) {
            why = "one lent order of the same size could not be placed";
            return (false, f_);
        }
        f_.orderId = bobOrders[0];
        f_.capFull = _cap(true);
        _assertRule("the three forms laid");
        f_.capAfter = _capAfterEachExit(f_);
        f_.step = FixedPointMathLib.max(10 * _minAmount(true), f_.x / 50);
        ok_ = true;
    }

    function _assertRepayLeavesInCash(Forms memory f) internal {
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(carol);
        (bool ok,) = _repayWhole(carol, carolLoan, true);
        assertTrue(ok, "lent collateral: a repay that demands tokens passes on the limit");
        assertGe(token0.balanceOf(carol) - before, f.x, "lent collateral: the repay pays the collateral in tokens");
        assertGe(_cap(true), _debt(true), "lent collateral: borrowed <= borrowable after the repay");
        vm.revertToStateAndDelete(snap);
    }

    function _assertCollateralIsHeld() internal {
        (bool ok, bytes4 err) = _toggleCollateral(carol, carolLoan, false);
        assertFalse(ok, "lent collateral cannot leave one wei past the limit");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "lent collateral: the common rule");
        (ok, err) = _repayWhole(carol, carolLoan, true);
        assertFalse(ok, "lent collateral: a repay that demands tokens is refused one wei past the limit");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "repay in tokens: the common rule");
        uint256 snap = vm.snapshotState();
        uint256 capBefore = _cap(true);
        uint256 before = token0.balanceOf(carol);
        (ok,) = _repayWhole(carol, carolLoan, false);
        assertTrue(ok, "lent collateral: a repay that accepts shares is never refused");
        assertEq(token0.balanceOf(carol), before, "lent collateral: no token is paid past the limit");
        (uint128 raw,,) = _p().getSupplyPosition(carol, true);
        assertGt(raw, 0, "lent collateral: Carol holds a simple lend instead");
        assertApproxEqAbs(_cap(true), capBefore, 2, "lent collateral: nothing left the borrowable");
        vm.revertToStateAndDelete(snap);
    }

    function _marginState(Shape memory s, Ratios memory r, bool tight) internal returns (bool ok_, uint256 margin_) {
        _openFresh(s, 1000, 500);
        _widen();
        _fund(felix);
        _fund(hugo);
        _apply(r);
        uint256 unit = _unit(true);
        if (_p().getMaxLendAssets(true) < 240 * unit) {
            why = "the deposit ceiling holds less than the 240 lent";
            return (false, 0);
        }
        if (_lend(theLender, true, 100 * unit) != 100 * unit || _lend(felix, true, 100 * unit) != 100 * unit) {
            why = "the two simple lends did not land";
            return (false, 0);
        }
        _placeOneLent(bob, 40 * unit);
        (ok_, margin_) = _layMargin(tight);
    }

    function _layMargin(bool tight) internal returns (bool ok_, uint256 margin_) {
        uint256 cap = _cap(true);
        uint256 lendBps = _p().getLendBorrowBps();
        margin_ = lendBps != 0 ? 20 * _unit(true) * lendBps / BPS : _reserve(true) * _p().getBorrowLimitBps() / BPS / 50;
        if (!tight) margin_ = cap / 2;
        if (margin_ == 0 || cap <= margin_ + 10 * _minAmount(true)) {
            why = "nothing is borrowable at this setting";
            return (false, 0);
        }
        if (!_borrowUpTo(true, cap - margin_)) {
            why = "the debt could not be laid on the margin";
            return (false, 0);
        }
        ok_ = true;
    }

    function _sameMarginAt(Shape memory s, Ratios memory r) internal returns (bool exercised_) {
        (bool ok, uint256 margin) = _marginState(s, r, true);
        if (!ok) return false;
        _sameMarginNow(margin, "lend room left");
        _check("same margin");
        exercised_ = true;
        uint256 room = _p().getMaxLendAssets(true);
        if (room == 0 || room > 2 * _reserve(true) || _lend(hugo, true, room) != room) {
            console2.log("MARGIN|lent on the ceiling|not reached: the ceiling is too far to fill");
            return true;
        }
        if (!_borrowUpTo(true, _cap(true) - margin)) {
            console2.log("MARGIN|lent on the ceiling|not reached: the debt could not follow");
            return true;
        }
        _sameMarginNow(margin, "lent on the ceiling");
        _check("same margin, lent on the ceiling");
    }

    function _sameMarginNow(uint256 margin, string memory label) internal {
        uint256 lendBps = _p().getLendBorrowBps();
        uint256 reserveBps = _p().getBorrowLimitBps();
        uint256 tolerance = _reserve(true) / 100 + 2 * BPS;
        assertEq(_cap(true), _debt(true) + margin, "the margin is laid");
        uint256 snap = vm.snapshotState();
        (uint256 out, bool held) = _lenderExit(theLender);
        vm.revertToState(snap);
        if (lendBps != 0) {
            assertTrue(held, "lender: held by the margin");
            assertApproxEqAbs(out * lendBps, margin * BPS, BPS, "lender: largest exit x lend ratio = the margin");
        } else {
            assertFalse(held, "lend ratio 0: the lender leaves whole, his exit takes no margin");
        }
        LpOut memory o = _lpExit(lp);
        vm.revertToStateAndDelete(snap);
        if (o.held && o.byRule) {
            if (o.roomLeft) {
                assertApproxEqAbs(
                    o.reserveOut * reserveBps,
                    margin * BPS,
                    tolerance,
                    "LP: reserve out x reserve ratio = the margin while lend room is left"
                );
                if (lendBps != 0 && reserveBps > lendBps + 10) {
                    assertLt(o.reserveOut, out, "reserve ratio above lend ratio: the LP takes out less than the lender");
                }
                if (lendBps != 0 && reserveBps + 10 < lendBps) {
                    assertGt(o.reserveOut, out, "reserve ratio under lend ratio: the LP takes out more than the lender");
                }
            } else {
                assertLe(
                    o.reserveOut * reserveBps,
                    margin * BPS + tolerance,
                    "LP: reserve out x reserve ratio <= the margin once the lend ceiling binds"
                );
            }
        }
        console2.log(
            string.concat("MARGIN|", label, "|margin, lender out, LP reserve out (thousandths)"),
            _milli(margin),
            _milli(out),
            _milli(o.reserveOut)
        );
        console2.log(
            string.concat(
                "MARGIN|", label, "|LP held (1 = yes), by the exit rule (1 = yes), lend room left after (1 = yes)"
            ),
            o.held ? 1 : 0,
            o.byRule ? 1 : 0,
            o.roomLeft ? 1 : 0
        );
    }

    function _firstComeAt(Shape memory s, Ratios memory r) internal returns (bool exercised_) {
        (bool ok, uint256 margin) = _marginState(s, r, true);
        if (!ok) return false;
        _lendersCompeteAt(margin);
        _lenderAndLpCompeteAt();
        if (bobOrders.length == 1) _lenderAndOrderCompeteAt();
        else console2.log("FIRST|lend-order|not reached: no single lent order of 40 could be placed");
        _check("first come at a setting");
        exercised_ = true;
    }

    function _lendersCompeteAt(uint256 margin) internal {
        uint256 lendBps = _p().getLendBorrowBps();
        uint256 snap = vm.snapshotState();
        (uint256 a1, bool heldA) = _lenderExit(theLender);
        (uint256 a2,) = _lenderExit(felix);
        vm.revertToState(snap);
        (uint256 b1,) = _lenderExit(felix);
        (uint256 b2,) = _lenderExit(theLender);
        vm.revertToStateAndDelete(snap);
        assertEq(a1, b1, "lend / lend: whoever comes first takes the same");
        assertEq(a2, b2, "lend / lend: whoever comes second is left the same");
        if (lendBps != 0) {
            assertTrue(heldA, "lend / lend: the first is held by the margin");
            assertApproxEqAbs(a1 * lendBps, margin * BPS, BPS, "lend / lend: the first takes the whole margin");
            assertLe(a2 * lendBps, 2 * BPS, "lend / lend: nothing is kept aside for the second");
        } else {
            assertEq(a1 + a2, 200 * _unit(true), "lend ratio 0: both lenders leave whole, in either order");
        }
        console2.log(
            "FIRST|lend-lend|first out, second out, same in the other order (thousandths)",
            _milli(a1),
            _milli(a2),
            _milli(b1 + b2)
        );
    }

    function _lenderAndLpCompeteAt() internal {
        uint256 lendBps = _p().getLendBorrowBps();
        uint256 reserveBps = _p().getBorrowLimitBps();
        uint256 tolerance = _reserve(true) / 100 + 2 * BPS;
        uint256 snap = vm.snapshotState();
        (uint256 l1,) = _lenderExit(theLender);
        LpOut memory p2 = _lpExit(lp);
        vm.revertToState(snap);
        LpOut memory p1 = _lpExit(lp);
        (uint256 l2,) = _lenderExit(theLender);
        vm.revertToStateAndDelete(snap);
        console2.log(
            "FIRST|lend-lp|lender first then LP: lender out, LP reserve out (thousandths)",
            _milli(l1),
            _milli(p2.reserveOut)
        );
        console2.log(
            "FIRST|lend-lp|LP first then lender: LP reserve out, lender out (thousandths)",
            _milli(p1.reserveOut),
            _milli(l2)
        );
        if (lendBps == 0) {
            assertEq(l1, l2, "lend ratio 0: the lender leaves whole before or after the LP");
            assertApproxEqAbs(
                p1.reserveOut * reserveBps, p2.reserveOut * reserveBps, tolerance, "lend ratio 0: the LP takes the same"
            );
            return;
        }
        if (!p1.held || !p1.byRule) {
            console2.log("FIRST|lend-lp|not reached: the LP is not held by the exit rule");
            return;
        }
        if (p1.roomLeft) {
            assertApproxEqAbs(
                p1.reserveOut * reserveBps,
                l1 * lendBps,
                tolerance,
                "lend / LP: whoever comes first takes the same margin, each at its own ratio"
            );
            assertLe(
                p2.reserveOut * reserveBps, tolerance, "lend / LP: nothing is kept aside for the LP who comes second"
            );
            assertLe(l2 * lendBps, tolerance, "lend / LP: nothing is kept aside for the lender who comes second");
        } else {
            console2.log("FIRST|lend-lp|the LP's burn brings the lent total on the lend ceiling");
            assertLe(
                p1.reserveOut * reserveBps,
                l1 * lendBps + tolerance,
                "lend / LP: past the lend ceiling the LP's reserve token costs more margin than its ratio"
            );
        }
    }

    function _lenderAndOrderCompeteAt() internal {
        uint256 lendBps = _p().getLendBorrowBps();
        if (lendBps == 0) return;
        uint256 id = bobOrders[0];
        uint256 value = _p().getOrderValue(id).value;
        uint256 quoted = _p().getMaxUnlendAssets(theLender, true);
        if (value < quoted + 2 * _minAmount(true) + 3 || quoted < 2 * _minAmount(true)) {
            console2.log("FIRST|lend-order|not reached: the margin is not a slice of the order");
            return;
        }
        uint256 snap = vm.snapshotState();
        uint256 l1 = _lenderFirstThenOrder(id, value);
        vm.revertToState(snap);
        uint256 got = _orderSliceFirst(id, quoted);
        (uint256 l2,) = _lenderExit(theLender);
        assertLe(l2 * lendBps, 4 * BPS, "lend / order: nothing is kept aside for the lender who comes second");
        vm.revertToStateAndDelete(snap);
        assertApproxEqAbs(l1, got + l2, 6, "lend / order: the same tokens leave whoever comes first");
        console2.log(
            "FIRST|lend-order|lender first out, order first out, lender left after the order (thousandths)",
            _milli(l1),
            _milli(got),
            _milli(l2)
        );
    }

    function _lenderFirstThenOrder(uint256 id, uint256 value) internal returns (uint256 out_) {
        (out_,) = _lenderExit(theLender);
        (bool cash,, bytes4 err) = _cancel(bob, id, 0, true);
        assertFalse(cash, "lend / order: the order that comes second gets no tokens");
        assertTrue(_isExitRefusal(err), "lend / order: by the common rule, or by the cash the pool no longer holds");
        (bool rehomed, uint256 paid,) = _cancel(bob, id, 0, false);
        assertTrue(rehomed, "lend / order: cancelled without the cash flag, it lands");
        assertEq(paid, 0, "lend / order: in shares, not in tokens");
        (,, uint256 shareValue) = _p().getSupplyPosition(bob, true);
        assertApproxEqAbs(shareValue, value, 2, "lend / order: shares of the same value");
    }

    function _orderSliceFirst(uint256 id, uint256 quoted) internal returns (uint256 got_) {
        (bool over,, bytes4 err) = _cancel(bob, id, quoted + 3, true);
        assertFalse(over, "lend / order: a slice 3 wei past the lender's largest exit is refused");
        assertTrue(_isExitRefusal(err), "lend / order: slice refused by the rule, or by the cash the pool lacks");
        uint256 before = token0.balanceOf(bob);
        bool ok;
        (ok, got_,) = _cancel(bob, id, quoted, true);
        assertTrue(ok, "lend / order: the order that comes first takes the margin as a slice in tokens");
        assertEq(token0.balanceOf(bob) - before, got_, "lend / order: the slice is paid in tokens");
        assertApproxEqAbs(got_, quoted, 2, "lend / order: the slice pays what the lender could take");
        assertGe(_cap(true), _debt(true), "lend / order: borrowed <= borrowable after the slice");
    }

    function _exampleAt(Shape memory s, Ratios memory r) internal returns (bool exercised_) {
        _openFresh(s, 500, 250);
        _widen();
        _apply(Ratios({ reserveBps: r.reserveBps, lendBps: r.lendBps, factorBps: 20_000 }));
        uint256 unit = _unit(true);
        if (_lend(theLender, true, 500 * unit) != 500 * unit) {
            why = "the simple lend of 500 did not land";
            return false;
        }
        if (_placeLent(bob, true, 500 * unit) != 500 * unit) {
            why = "500 of lent orders could not be placed";
            return false;
        }
        _assertRule("example, before");
        uint256 capBefore = _cap(true);
        uint256 debt = capBefore >= 800 * unit ? 800 * unit : capBefore * 6 / 10;
        if (debt < 20 * _minAmount(true)) {
            why = "nothing is borrowable at this setting";
            return false;
        }
        if (!_borrowUpTo(true, debt)) {
            why = "the debt of the example could not be borrowed";
            return false;
        }
        (bool inCash, uint256 bobCash) = _exampleBobLeaves(unit, debt);
        uint256 capAfterBob = _cap(true);
        (uint256 out,) = _lenderExit(theLender);
        (,, uint256 stays) = _p().getSupplyPosition(theLender, true);
        console2.log(
            "EXAMPLE|borrowable before, borrowed, borrowable after Bob (thousandths)",
            _milli(capBefore),
            _milli(debt),
            _milli(capAfterBob)
        );
        console2.log(
            "EXAMPLE|Bob whole in tokens (1 = yes), Bob's tokens, the lender takes out (thousandths)",
            inCash ? 1 : 0,
            _milli(bobCash),
            _milli(out)
        );
        console2.log("EXAMPLE|the lender keeps lent (thousandths)", _milli(stays));
        console2.log("EXAMPLE|borrowable at the end, borrowed (thousandths)", _milli(_cap(true)), _milli(_debt(true)));
        _check("example at a setting");
        exercised_ = true;
    }

    function _exampleBobLeaves(uint256 unit, uint256 debt) internal returns (bool inCash_, uint256 cash_) {
        bool ruleAllows = _ruleWithLent(_lent(true) - 500 * unit) >= debt;
        uint256 capBefore = _cap(true);
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(bob);
        (inCash_,) = _cancelAllBob(true);
        assertEq(inCash_, ruleAllows, "Bob's 500 leave in tokens exactly when borrowed <= borrowable after them");
        if (inCash_) {
            assertEq(token0.balanceOf(bob) - before, 500 * unit, "Bob's 500 leave in cash");
            assertEq(_cap(true), _ruleBorrowable(true), "after Bob: the borrowable follows the rule");
            assertGe(_cap(true), _debt(true), "after Bob: borrowed <= borrowable");
            return (true, 500 * unit);
        }
        vm.revertToStateAndDelete(snap);
        bool landed;
        (landed, cash_) = _cancelAllBob(false);
        assertTrue(landed, "Bob's cancel without the cash flag is never refused");
        assertEq(token0.balanceOf(bob) - before, cash_, "Bob's tokens are what his orders were paid");
        assertLt(cash_, 500 * unit, "Bob's 500 could not all leave in tokens");
        (,, uint256 value) = _p().getSupplyPosition(bob, true);
        assertApproxEqAbs(
            cash_ + value,
            500 * unit,
            bobOrders.length + 2,
            "Bob's 500 stay whole: tokens for the orders the margin lets out, lend shares for the others"
        );
        assertLe(_cap(true), capBefore, "the borrowable only falls by what left in tokens");
        assertEq(_cap(true), _ruleBorrowable(true), "after Bob: the borrowable follows the rule");
        assertGe(_cap(true), _debt(true), "after Bob: borrowed <= borrowable");
    }

    function _changedAt(Shape memory s, Ratios memory from, Ratios memory to, bool tight)
        internal
        returns (bool exercised_)
    {
        (bool ok,) = _marginState(s, from, tight);
        if (!ok) return false;
        uint256 capBefore = _cap(true);
        _apply(to);
        _assertRule("at once after the change");
        console2.log(
            "CHANGED|borrowable before, after the change, borrowed (thousandths)",
            _milli(capBefore),
            _milli(_cap(true)),
            _milli(_debt(true))
        );
        if (_cap(true) < _debt(true)) _aboveTheLimit();
        else _withinTheLimit();
        _check("setting changed after");
        exercised_ = true;
    }

    function _withinTheLimit() internal {
        uint256 margin = _cap(true) - _debt(true);
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        uint256 sideView = FixedPointMathLib.min(_p().getLentExitCapacity(true), value);
        uint256 ownView = _p().getMaxUnlendAssets(theLender, true);
        uint256 snap = vm.snapshotState();
        (uint256 out, bool held) = _lenderExit(theLender);
        vm.revertToState(snap);
        assertApproxEqAbs(sideView, out, 2, "the side view announces what a lender really takes out");
        if (_pastTheCeiling()) {
            console2.log(
                "VIEW|lent past the ceiling: side view, the lender's own view, real exit (thousandths)",
                _milli(sideView),
                _milli(ownView),
                _milli(out)
            );
        }
        if (held && !_pastTheCeiling() && _p().getLendBorrowBps() != 0) {
            assertApproxEqAbs(
                out * _p().getLendBorrowBps(), margin * BPS, BPS, "new values: largest exit x lend ratio = the margin"
            );
        }
        if (_p().getLendBorrowBps() == 0 || _p().getLendFactor(true) == 0) {
            assertEq(out, value, "lends that add no borrowable leave whole while borrowed <= borrowable");
        }
        LpOut memory o = _lpExit(lp);
        vm.revertToStateAndDelete(snap);
        console2.log(
            "CHANGED|within: margin, lender out, LP reserve out (thousandths)",
            _milli(margin),
            _milli(out),
            _milli(o.reserveOut)
        );
        console2.log(
            "CHANGED|within: lender held (1 = yes), lent past the ceiling (1 = yes)",
            held ? 1 : 0,
            _pastTheCeiling() ? 1 : 0
        );
        if (_p().getLendFactor(true) == 0) {
            assertEq(
                _lendError(hugo, true, _unit(true)),
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
                "lend factor 0: no new lend"
            );
        }
    }

    function _aboveTheLimit() internal {
        uint256 excess = _debt(true) - _cap(true);
        assertEq(_p().getMaxUnlendAssets(theLender, true), 0, "above the limit: the lender can take nothing out");
        assertEq(_p().getLentExitCapacity(true), 0, "above the limit: the side view says nothing can leave");
        (bool ok, bytes4 err) = _unlendAssets(theLender, true, _unit(true));
        assertFalse(ok, "above the limit: an unlend of one token is refused");
        assertTrue(_isExitRefusal(err), "above the limit: by the exit rule, or by the cash the pool lacks");
        uint256 snap = vm.snapshotState();
        if (bobOrders.length == 1) {
            (bool cash,, bytes4 errC) = _cancel(bob, bobOrders[0], 0, true);
            assertFalse(cash, "above the limit: a lent order cannot leave in tokens");
            assertTrue(_isExitRefusal(errC), "order: by the exit rule, or by the cash the pool lacks");
            (bool rehomed, uint256 paid,) = _cancel(bob, bobOrders[0], 0, false);
            assertTrue(rehomed, "above the limit: a cancel without the cash flag still lands");
            assertEq(paid, 0, "above the limit: in shares");
            vm.revertToState(snap);
        }
        (bool burned,,, bytes4 errB) = _probeBurn(lp, _lpOf(lp) / 10);
        assertFalse(burned, "above the limit: the LP cannot withdraw a tenth");
        assertEq(errB, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, "LP: by the same rule");
        assertFalse(_oneMoreLoan(20 * _minAmount(true)), "above the limit: no new loan");
        assertGe(_repaySome(excess), excess, "above the limit: a borrower can still repay");
        assertGe(_cap(true), _debt(true), "once repaid, borrowed <= borrowable again");
        (uint256 out,) = _lenderExit(theLender);
        vm.revertToStateAndDelete(snap);
        console2.log(
            "CHANGED|above: borrowed over borrowable by, lender out once repaid (thousandths)",
            _milli(excess),
            _milli(out)
        );
    }

    function _oneMoreLoan(uint256 amount) internal returns (bool ok_) {
        int24 base = _borrowBase(true);
        for (uint256 j = 1; j < 400; ++j) {
            int24 tick = base + int24(int256(j));
            if (_availableBorrow(tick, true) < amount) continue;
            (ok_,) = _borrowAt(theBorrower, true, amount, tick);
            return ok_;
        }
    }

    function _dispatch(uint8 kind, Shape memory s, Ratios memory a, Ratios memory b, bool tight)
        internal
        returns (bool exercised_)
    {
        if (kind == K_BORROWABLE) return _borrowableAt(s, a, b);
        if (kind == K_FORMS) return _formsAt(s, a);
        if (kind == K_MARGIN) return _sameMarginAt(s, a);
        if (kind == K_FIRST) return _firstComeAt(s, a);
        if (kind == K_EXAMPLE) return _exampleAt(s, a);
        if (kind == K_SEASONED) return _seasonedAt(s, a);
        if (kind == K_SEASONED_DRAWN) {
            return
                _seasonedAt(s, Ratios({ reserveBps: a.reserveBps % 1001, lendBps: a.lendBps, factorBps: a.factorBps }));
        }
        return _changedAt(s, a, b, tight);
    }

    function _one(uint8 kind, Shape memory s, Ratios memory a, Ratios memory b, bool tight, string memory label)
        internal
        returns (bool ok_)
    {
        why = "";
        uint256 snap = vm.snapshotState();
        ok_ = _dispatch(kind, s, a, b, tight);
        string memory reason = ok_ ? "" : string.concat("|", why);
        vm.revertToStateAndDelete(snap);
        console2.log(string.concat(ok_ ? "EXERCISED|" : "SKIPPED|", label, reason));
    }

    function _table(uint8 kind, string memory name) internal {
        uint256 empty;
        for (uint256 k; k < ROWS; ++k) {
            Ratios memory r = _row(k);
            uint256 hit;
            for (uint256 i; i < CURVES; ++i) {
                string memory label = string.concat(name, "|", _ratiosName(r), "|curve ", vm.toString(i));
                if (_one(kind, _loopShape(i), r, _row((k + 1) % ROWS), true, label)) ++hit;
            }
            console2.log(string.concat("TABLE|", name, "|", _ratiosName(r), "|curves exercised"), hit, CURVES);
            if (hit == 0) ++empty;
        }
        assertEq(empty, 0, string.concat(name, ": a setting of the table exercised no curve"));
    }

    function _pairs(string memory name) internal {
        uint256 empty;
        for (uint256 k; k < PAIRS; ++k) {
            (Ratios memory from, Ratios memory to, bool tight) = _pair(k);
            uint256 hit;
            for (uint256 i; i < CURVES; ++i) {
                string memory label = string.concat(
                    name,
                    "|",
                    _ratiosName(from),
                    " -> ",
                    _ratiosName(to),
                    tight ? "|tight" : "|loose",
                    "|curve ",
                    vm.toString(i)
                );
                if (_one(K_CHANGED, _loopShape(i), from, to, tight, label)) ++hit;
            }
            console2.log(string.concat("TABLE|", name, "|change ", vm.toString(k), "|curves exercised"), hit, CURVES);
            if (hit == 0) ++empty;
        }
        assertEq(empty, 0, string.concat(name, ": a change of the table exercised no curve"));
    }

    function _sweep(uint8 kind, string memory name) internal {
        _sweep(kind, name, DRAWS);
    }

    function _sweep(uint8 kind, string memory name, uint256 draws) internal {
        uint256 hit;
        for (uint256 i; i < draws; ++i) {
            uint256 seed = uint256(keccak256(abi.encode(name, i)));
            Ratios memory a = _drawRatios(seed);
            Ratios memory b = _drawRatios(seed >> 1);
            Shape memory s = _seededShape(seed);
            string memory label = string.concat(name, "|", _ratiosName(a), "|", _shapeName(s));
            if (_one(kind, s, a, b, seed % 3 != 0, label)) ++hit;
        }
        console2.log(string.concat("SWEEP|", name, "|draws exercised, draws"), hit, draws);
        assertGt(hit, 0, string.concat(name, ": no draw exercised"));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLendSettingsTest is HumanSpecLendSettingsFixture {
    function test_borrowable_followsTheRuleAtEveryStage_settingsTable_tenCurves() public {
        _table(K_BORROWABLE, "borrowable");
    }

    function testFuzz_borrowable_followsTheRuleAtEveryStage_anySettings(uint256 seed, uint256 settings) public {
        _dispatch(K_BORROWABLE, _seededShape(seed), _drawRatios(settings), _drawRatios(settings >> 1), true);
    }

    function test_borrowable_seededDraws_counts() public {
        _sweep(K_BORROWABLE, "borrowable, drawn settings");
    }

    function test_exitRule_threeFormsAndTheRepay_onTheLimitAndOneWeiPast_settingsTable_tenCurves() public {
        _table(K_FORMS, "three forms on the limit");
    }

    function testFuzz_exitRule_threeFormsAndTheRepay_onTheLimitAndOneWeiPast_anySettings(uint256 seed, uint256 settings)
        public
    {
        _dispatch(K_FORMS, _seededShape(seed), _drawRatios(settings), _drawRatios(settings >> 1), true);
    }

    function test_exitRule_threeForms_seededDraws_counts() public {
        _sweep(K_FORMS, "three forms, drawn settings");
    }

    function test_sameMargin_lenderAndLp_eachAtItsOwnRatio_settingsTable_tenCurves() public {
        _table(K_MARGIN, "same margin");
    }

    function testFuzz_sameMargin_lenderAndLp_eachAtItsOwnRatio_anySettings(uint256 seed, uint256 settings) public {
        _dispatch(K_MARGIN, _seededShape(seed), _drawRatios(settings), _drawRatios(settings >> 1), true);
    }

    function test_sameMargin_seededDraws_counts() public {
        _sweep(K_MARGIN, "same margin, drawn settings");
    }

    function test_firstCome_sameTotalInBothOrders_settingsTable_tenCurves() public {
        _table(K_FIRST, "first come");
    }

    function testFuzz_firstCome_sameTotalInBothOrders_anySettings(uint256 seed, uint256 settings) public {
        _dispatch(K_FIRST, _seededShape(seed), _drawRatios(settings), _drawRatios(settings >> 1), true);
    }

    function test_firstCome_seededDraws_counts() public {
        _sweep(K_FIRST, "first come, drawn settings");
    }

    function test_workedExample_recomputedAtOtherRatios_settingsTable_tenCurves() public {
        _table(K_EXAMPLE, "the worked example");
    }

    function testFuzz_workedExample_recomputedAtAnyRatios(uint256 seed, uint256 settings) public {
        _dispatch(K_EXAMPLE, _seededShape(seed), _drawRatios(settings), _drawRatios(settings >> 1), true);
    }

    function test_workedExample_seededDraws_counts() public {
        _sweep(K_EXAMPLE, "the worked example, drawn ratios");
    }

    function test_settingChangedAfter_theRuleHoldsWithTheNewValuesAtOnce_tenCurves() public {
        _pairs("setting changed after");
    }

    function testFuzz_settingChangedAfter_theRuleHoldsWithTheNewValuesAtOnce(uint256 seed, uint256 settings) public {
        _dispatch(K_CHANGED, _seededShape(seed), _drawRatios(settings), _drawRatios(settings >> 1), settings % 3 != 0);
    }

    function test_settingChangedAfter_seededDraws_counts() public {
        _sweep(K_CHANGED, "setting changed after, drawn settings");
    }

    function test_exitRule_poolWithAccruedInterest_atEachRatioSetting_tenCurves() public {
        assertGt(_seasonedRows(0, 9), 0, "no setting held an exit in a pool with accrued interest");
    }

    function test_exitRule_poolWithAccruedInterest_atHighReserveRatios_tenCurves() public {
        _seasonedRows(9, 12);
    }

    function testFuzz_exitRule_poolWithAccruedInterest_anySettings(uint256 seed, uint256 settings) public {
        _dispatch(K_SEASONED_DRAWN, _seededShape(seed), _drawRatios(settings), _drawRatios(settings >> 1), true);
    }

    function test_exitRule_poolWithAccruedInterest_seededDraws_counts() public {
        _sweep(K_SEASONED_DRAWN, "exit rule with accrued interest, drawn settings", 2 * DRAWS);
    }
}

contract HumanSpecRatiosHandler {
    HumanSpecLendSettingsInvariantBase internal immutable suite;

    constructor(HumanSpecLendSettingsInvariantBase suite_) {
        suite = suite_;
    }

    function setRatios(uint256 seed) external {
        suite.actSetRatios(seed);
    }
}

abstract contract HumanSpecLendSettingsInvariantBase is HumanSpecLendInvariantBase {
    HumanSpecRatiosHandler internal admin;
    uint256 public ratioChanges;

    function setUp() public override {
        super.setUp();
        admin = new HumanSpecRatiosHandler(this);
        targetContract(address(admin));
    }

    function _pick(uint256 seed, uint256 max, uint256 base) internal pure returns (uint256 value_) {
        uint256 mode = seed % 8;
        if (mode == 0) return 0;
        if (mode == 1) return max;
        if (mode == 2) return base;
        if (mode == 3) return (seed >> 8) % (max / 100 + 1);
        return (seed >> 8) % (max + 1);
    }

    function actSetRatios(uint256 seed) external {
        factory.setBorrowLimitBps(uint16(_pick(uint256(keccak256(abi.encode(seed, 0))), 9999, 8500)), _pairList());
        factory.setLendBorrowBps(uint16(_pick(uint256(keccak256(abi.encode(seed, 1))), 10_000, 9000)), _pairList());
        _setLendFactor(true, uint32(_pick(uint256(keccak256(abi.encode(seed, 2))), 1_000_000, 10_000)));
        ++ratioChanges;
    }

    function afterInvariant() public view override {
        super.afterInvariant();
        console2.log("INVARIANT|changes of the three settings in the run", ratioChanges);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLendSettingsInvariantFlattestCurveModel is HumanSpecLendSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLendSettingsInvariantDefaultCurveModel is HumanSpecLendSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 4, fee: UTILIZATION_FEE, decimals0: 6, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLendSettingsInvariantSteepestCurveModel is HumanSpecLendSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 9, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 6 });
    }
}
