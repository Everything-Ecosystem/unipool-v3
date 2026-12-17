// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";

import { InterestParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { HumanSpecSupplyTransferFixture } from "./HumanSpecSupplyTransfer.t.sol";

abstract contract HumanSpecSharedExitFixture is HumanSpecSupplyTransferFixture {
    struct Ratios {
        uint16 reserveBps;
        uint16 lendBps;
    }

    uint256 internal constant RESERVE_UNITS = 2_000_000;
    uint256 internal constant OTHER_UNITS = 1_000_000;
    uint256 internal constant BACKLOG = 72;
    uint256 internal constant BACKLOG_UNITS = 100;

    address internal bruno = address(0xB2B2);
    address internal dora = address(0xD4D4);
    address internal chloe = address(0xC3C3);
    address internal backlogBorrower = address(0xBAC1);

    Ratios internal ratios = Ratios({ reserveBps: 8500, lendBps: 9000 });
    bool internal seasoningDebtInFull;

    function _ratiosName() internal view returns (string memory name_) {
        name_ = string.concat(
            "reserve ratio ",
            vm.toString(uint256(ratios.reserveBps)),
            ", lend ratio ",
            vm.toString(uint256(ratios.lendBps))
        );
    }

    function _bookOpen(Shape memory s, uint256 seasonBps) internal returns (bool ok_) {
        _openFresh(s, side ? RESERVE_UNITS : OTHER_UNITS, side ? OTHER_UNITS : RESERVE_UNITS);
        _widen();
        factory.setBorrowLimitBps(ratios.reserveBps, _pairList());
        factory.setLendBorrowBps(ratios.lendBps, _pairList());
        _fund(alice);
        _fund(bruno);
        _fund(dora);
        _fund(chloe);
        _fund(backlogBorrower);
        uint256 unit = _unit(side);
        if (
            _lend(alice, side, 400_000 * unit) == 0 || _lend(bruno, side, 300_000 * unit) == 0
                || _lend(dora, side, 200_000 * unit) == 0
        ) {
            why = "the three older lends did not land";
            return false;
        }
        uint256 seasoningDebt = _cap(side) * seasonBps / BPS;
        if (!_borrowFarFromLiquidation(seasoningDebt)) {
            why = "the seasoning debt could not be borrowed far from liquidation";
            return false;
        }
        seasoningDebtInFull = _borrowed(side) == seasoningDebt;
        _nextBlock(365 days);
        pair.updateState();
        if (_lend(chloe, side, 100_000 * unit) == 0) {
            why = "Chloe's lend did not land";
            return false;
        }
        _covered("three lenders grown for a year, Chloe fresh");
        ok_ = true;
    }

    function _assertWaits(address who, bytes4 expected, string memory where) internal {
        Holding memory h = _holding(who);
        assertLt(h.max, _unit(side), string.concat("less than one token can be withdrawn @", where));
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _unlendAssets(who, side, _unit(side));
        vm.revertToStateAndDelete(snap);
        assertFalse(ok, string.concat("one token is refused @", where));
        assertEq(err, expected, string.concat("by the expected gate @", where));
    }

    function _assertLeavesWhole(address who, string memory where) internal returns (uint256 out_) {
        Holding memory h = _holding(who);
        assertApproxEqAbs(h.max, h.value, 1, string.concat("the whole position can be withdrawn @", where));
        (bool ok,) = _unlendAssets(who, side, h.max);
        assertTrue(ok, string.concat("and it is @", where));
        out_ = _tokenOut(side).balanceOf(who) - h.cash;
        assertEq(out_, h.max, string.concat("paid in tokens @", where));
    }

    function _everyoneAtFullUse(Shape memory s) internal returns (bool exercised_) {
        if (!_bookOpen(s, 5000)) return false;
        if (!_borrowUpTo(side, _cap(side))) {
            why = "the side could not be borrowed to its cap";
            return false;
        }
        _covered("the side borrowed to its cap");
        string memory where = string.concat("full use, ", _ratiosName(), ", ", _tag(s));
        bytes4 room = IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector;
        _assertWaits(alice, room, string.concat("Alice, grown, ", where));
        _assertWaits(bruno, room, string.concat("Bruno, grown, ", where));
        _assertWaits(dora, room, string.concat("Dora, grown, ", where));
        if (ratios.lendBps == 0) {
            _assertLeavesWhole(chloe, string.concat("Chloe, fresh, lends add no capacity, ", where));
        } else {
            _assertWaits(
                chloe, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, string.concat("Chloe, ", where)
            );
        }
        console2.log(string.concat("FULL-USE|", where));
        console2.log("FULL-USE|debt, cap", _debt(side), _cap(side));
        exercised_ = true;
    }

    function _nearlyFullScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_bookOpen(s, 5000)) return false;
        if (!_borrowUpTo(side, _cap(side) * 9900 / BPS)) {
            why = "the side could not be borrowed to 99% of its cap";
            return false;
        }
        _covered("the side borrowed to 99% of its cap");
        string memory where = string.concat("99% use, ", _ratiosName(), ", ", _tag(s));
        Holding memory c = _holding(chloe);
        Holding memory a = _holding(alice);
        assertGt(c.max, 0, string.concat("a part can leave @", where));
        assertLt(c.max, c.value, string.concat("not the whole @", where));
        if (ratios.reserveBps == 8500 && ratios.lendBps == 9000) {
            assertEq(c.max * 100 / _unit(side), 2_888_888, string.concat("28,888.88: 26,000 of room / 0.90 @", where));
        }
        assertGt(a.max, 0, string.concat("Alice too can take a part @", where));
        assertLt(a.max, c.max, string.concat("less, as her interest takes room @", where));
        uint256 snap = vm.snapshotState();
        (bool over, bytes4 err) = _unlendAssets(chloe, side, c.max + 1);
        assertFalse(over, string.concat("one wei more is refused @", where));
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, string.concat("by the cap @", where));
        (bool ok,) = _unlendAssets(chloe, side, c.max);
        assertTrue(ok, string.concat("Chloe's part leaves @", where));
        vm.revertToStateAndDelete(snap);
        console2.log(string.concat("NEARLY-FULL|", where));
        console2.log("NEARLY-FULL|Chloe's max, Alice's max, Alice's value", c.max, a.max, a.value);
        exercised_ = true;
    }

    function _rates(bool isToken0, uint32 baseBps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _openBacklog() internal returns (uint256 opened_) {
        uint256 amount = BACKLOG_UNITS * _unit(!side);
        int24 base = _borrowBase(!side);
        for (uint256 i = 1; i <= 4 * BACKLOG && opened_ < BACKLOG; ++i) {
            (bool ok,) = _borrowAt(backlogBorrower, !side, amount, base + int24(int256(i)));
            if (ok) ++opened_;
        }
    }

    function _liquidationWaitingScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_bookOpen(s, 2600)) return false;
        _rates(side, 0);
        if (_openBacklog() < BACKLOG) {
            why = "72 loans of the other token could not be opened";
            return false;
        }
        _rates(!side, 100_000);
        _nextBlock(60 days);
        pair.updateState();
        string memory where = string.concat("a liquidation waiting, ", _tag(s));
        Holding memory c = _holding(chloe);
        Holding memory a = _holding(alice);
        assertApproxEqAbs(c.max, c.value, 1, string.concat("Chloe, fresh, can withdraw everything @", where));
        assertLt(a.max, _unit(side), string.concat("Alice, grown, waits: less than one token @", where));
        uint256 debtBefore = _borrowed(!side);
        (bool aliceOk, bytes4 err) = _unlendAssets(alice, side, a.value);
        assertFalse(aliceOk, string.concat("Alice's whole exit is refused @", where));
        assertEq(err, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "no room to advance her interest");
        assertEq(_borrowed(!side), debtBefore, "her refused exit liquidated nothing");
        uint256 chloeOut = _assertLeavesWhole(chloe, string.concat("Chloe while the liquidations wait, ", where));
        uint256 liquidated = debtBefore - _borrowed(!side);
        assertGt(liquidated, 0, string.concat("Chloe's exit ran a part of the liquidations @", where));
        uint256 aliceOut = _assertLeavesWhole(alice, string.concat("Alice once they are done, ", where));
        assertEq(aliceOut * 100 / _unit(side), 40_331_550, "Alice leaves with her 403,315.50");
        assertApproxEqAbs(chloeOut, 100_000 * _unit(side), 1, "Chloe leaves with her 100,000");
        _covered(where);
        console2.log(string.concat("PARKED|", where));
        console2.log("PARKED|Alice's quote while waiting, Chloe out, Alice out", a.max, chloeOut, aliceOut);
        console2.log("PARKED|the other token's debt liquidated by Chloe's exit", liquidated);
        exercised_ = true;
    }

    function _allPaidScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_bookOpen(s, 2600)) return false;
        _repayTheBorrower();
        if (_borrowed(side) != 0) {
            why = "the seasoning debt could not be repaid";
            return false;
        }
        if (!_borrowUpTo(side, _cap(side) * 2600 / BPS)) {
            why = "the side could not be borrowed again";
            return false;
        }
        _covered("every interest paid, the side borrowed again");
        string memory where = string.concat("every interest paid, ", _ratiosName(), ", ", _tag(s));
        assertEq(pair.frontableCeilingOf(side), 0, string.concat("the advance ceiling is zero @", where));
        assertGt(_credit(side), 0, string.concat("the paid interest is held as a credit @", where));
        uint256 aliceOut = _assertLeavesWhole(alice, string.concat("Alice, ", where));
        _assertLeavesWhole(bruno, string.concat("Bruno, ", where));
        _assertLeavesWhole(dora, string.concat("Dora, ", where));
        uint256 chloeOut = _assertLeavesWhole(chloe, string.concat("Chloe, ", where));
        if (ratios.reserveBps == 8500 && ratios.lendBps == 9000) {
            if (seasoningDebtInFull) {
                assertEq(aliceOut * 100 / _unit(side), 40_331_550, "Alice leaves with her 403,315.50");
            }
            assertApproxEqAbs(chloeOut, 100_000 * _unit(side), 1, "Chloe leaves with her 100,000");
        }
        _covered(where);
        console2.log(string.concat("ALL-PAID|", where));
        console2.log("ALL-PAID|Alice out, Chloe out", aliceOut, chloeOut);
        exercised_ = true;
    }

    function _allPaidAtTheExampleDebt(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _allPaidScenario(s);
        if (exercised_ && !seasoningDebtInFull) {
            why = "the loans far from liquidation carried less than the example's debt";
            exercised_ = false;
        }
    }

    function _ratiosRow(uint256 i) internal pure returns (Ratios memory r_) {
        uint16[6] memory reserve = [uint16(8500), 8500, 8500, 9999, 5000, 8500];
        uint16[6] memory lend = [uint16(9000), 1, 10_000, 9000, 9000, 0];
        r_ = Ratios({ reserveBps: reserve[i], lendBps: lend[i] });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSharedExitTest is HumanSpecSharedExitFixture {
    function test_sharedExit_example_fullUse_everyoneWaits_theFreshLenderToo_everyCurve() public {
        assertEq(_sideCensus(_everyoneAtFullUse, "full use", 0), 18, "nine curves, both tokens");
    }

    function test_sharedExit_example_99percentUse_theFreshLenderTakesWhatTheRoomAllows_everyCurve() public {
        assertEq(_sideCensus(_nearlyFullScenario, "99% use", 0), 18, "nine curves, both tokens");
    }

    function test_sharedExit_example_aLiquidationWaiting_onlyUnpaidInterestWaits_untilItIsDone_everyCurve() public {
        assertEq(
            _sideCensus(_liquidationWaitingScenario, "a liquidation waiting", 0),
            16,
            "72 loans of the other token open on eight curves, both tokens"
        );
    }

    function test_sharedExit_example_everyInterestPaid_zeroCeiling_nobodyWaits_everyCurve() public {
        assertEq(
            _sideCensus(_allPaidAtTheExampleDebt, "every interest paid", 0),
            18,
            "nine curves, both tokens, each at the example's debt"
        );
    }

    function test_sharedExit_example_everyInterestPaid_zeroCeiling_nobodyWaits_everyTier() public {
        uint256 exercised;
        for (uint256 i; i < 2 * TIERS; ++i) {
            side = i < TIERS;
            Shape memory s = Shape({ tier: _matrixTier(i), curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
            why = "";
            uint256 snap = vm.snapshotState();
            bool ok = _allPaidAtTheExampleDebt(s);
            console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", "every interest paid, ", _tag(s), "|", why));
            vm.revertToStateAndDelete(snap);
            if (ok) ++exercised;
        }
        assertEq(exercised, 2 * TIERS, "six tiers, both tokens, each at the example's debt");
    }

    function test_sharedExit_everyInterestPaid_fiveBasisPointTier_theExampleDebtFarFromLiquidation_nobodyWaits()
        public
    {
        side = false;
        assertTrue(
            _allPaidScenario(Shape({ tier: 500, curve: 7, fee: UTILIZATION_FEE, decimals0: 6, decimals1: 18 })),
            "every interest paid, on the 0.05% tier"
        );
        assertTrue(seasoningDebtInFull, "the loans far from liquidation carry the example's debt");
    }

    function testFuzz_sharedExit_example_fullUseOr99percentOrEveryInterestPaid(uint256 seed) public {
        side = (seed >> 100) % 2 == 0;
        uint256 state = (seed >> 104) % 3;
        Shape memory s = _seededShape(seed);
        if (state == 0) _everyoneAtFullUse(s);
        else if (state == 1) _nearlyFullScenario(s);
        else _allPaidScenario(s);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSharedExitSettingsTest is HumanSpecSharedExitFixture {
    function test_sharedExit_fullUseAndEveryInterestPaid_atTheReserveAndLendRatioBounds_everyCurve() public {
        uint256 exercised;
        for (uint256 i; i < 6; ++i) {
            ratios = _ratiosRow(i);
            exercised += _sideCensus(_everyoneAtFullUse, string.concat("full use, ", _ratiosName()), 0);
            exercised += _sideCensus(_allPaidScenario, string.concat("every interest paid, ", _ratiosName()), 0);
        }
        assertEq(exercised, 6 * 2 * 18, "six settings, two states, nine curves, both tokens");
    }

    function testFuzz_sharedExit_fullUseAndEveryInterestPaid_anyReserveAndLendRatio(uint256 seed) public {
        side = (seed >> 100) % 2 == 0;
        ratios = Ratios({
            reserveBps: uint16(bound(seed >> 104, 2000, BPS - 1)), lendBps: uint16(bound(seed >> 120, 0, BPS))
        });
        if ((seed >> 136) % 2 == 0) _everyoneAtFullUse(_seededShape(seed));
        else _allPaidScenario(_seededShape(seed));
    }
}
