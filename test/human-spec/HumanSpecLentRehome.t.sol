// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";

import { BorrowParams, LoanId, LoanInfo, OrderValue, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { HumanSpecResult, IHumanSpecSingleLoanDoor } from "./HumanSpecLend.t.sol";
import { HumanSpecSupplyTransferFixture } from "./HumanSpecSupplyTransfer.t.sol";

abstract contract HumanSpecLentRehomeFixture is HumanSpecSupplyTransferFixture {
    struct Stack {
        uint256 orderId;
        LoanId loanId;
        uint256 shares;
        uint256 principal;
        uint256 value;
    }

    struct Outcome {
        bool ok;
        bytes4 err;
        uint256 paid;
    }

    uint8 internal constant AT_A_ZERO_CEILING = 0;
    uint8 internal constant AT_FULL_USE = 1;
    uint8 internal constant AFTER_A_LOAN_IN_THE_TRANSACTION = 2;
    uint8 internal constant IN_CASH = 3;

    bool internal byRepay;
    uint8 internal mode;

    function _modeName() internal view returns (string memory name_) {
        if (mode == AT_A_ZERO_CEILING) name_ = "re-home at a zero advance ceiling";
        else if (mode == AT_FULL_USE) name_ = "re-home at full use";
        else if (mode == AFTER_A_LOAN_IN_THE_TRANSACTION) name_ = "re-home after a loan in the transaction";
        else name_ = "paid in cash";
        name_ = string.concat(byRepay ? "repay of lent collateral, " : "lent cancel, ", name_);
    }

    function _farLoan(address who, bool isToken0, uint256 amount) internal returns (bool ok_, LoanId id_) {
        int24 base = _borrowBase(isToken0) + _ticksFor(0.3e18);
        for (int24 j; j < 40 && !ok_; ++j) {
            int24 tick = base + j * rung;
            if (_availableBorrow(tick, isToken0) >= amount) (ok_, id_) = _borrowAt(who, isToken0, amount, tick);
        }
    }

    function _readStack(Stack memory k) internal view {
        if (byRepay) {
            LoanInfo memory loan = LoanBook.getLoan(_p(), k.loanId);
            k.shares = loan.collateralShares;
            k.principal = loan.collateral - loan.collateralWedge;
            k.value = _image(k.shares);
        } else {
            OrderValue memory v = _value(k.orderId);
            (k.shares, k.principal, k.value) = (v.shares, v.principal, v.value);
        }
    }

    function _openStack(Stack memory k) internal returns (bool ok_) {
        uint256 size = _reserve(side) * SENDER_PER_MILLE / 1000;
        if (!byRepay) {
            (bool found, uint256 i) = _lentTickIndex(2, size);
            if (!found) {
                why = "no tick admits Alice's lent order";
                return false;
            }
            (ok_, k.orderId) = _placeAs(alice, size, _orderTick(side, i), true);
            if (!ok_) why = "Alice's lent order could not be placed";
            return ok_;
        }
        (ok_, k.loanId) = _farLoan(alice, !side, _reserve(!side) * SENDER_PER_MILLE / 4000);
        if (!ok_) {
            why = "Alice's loan could not be opened far from liquidation";
            return false;
        }
        (ok_,) = _toggleCollateral(alice, k.loanId, true);
        if (!ok_) why = "Alice's collateral could not be lent";
    }

    function _rehomeOpen(Shape memory s, bool ownSupply) internal returns (bool ok_, Stack memory k_) {
        _openSeasoned(s);
        _widen();
        _setLendFactor(side, 100_000);
        _setLendFactor(!side, 100_000);
        _fund(alice);
        if (!_openStack(k_)) return (false, k_);
        if (!_borrowFarFromLiquidation(_cap(side) / 2)) {
            why = "half of the borrowable could not be borrowed far from liquidation";
            return (false, k_);
        }
        _nextBlock(SEASON);
        pair.updateState();
        _readStack(k_);
        if (k_.value <= k_.principal) {
            why = "Alice's lent stack did not grow";
            return (false, k_);
        }
        address fresh = ownSupply ? alice : bob;
        if (_lend(fresh, side, _reserve(side) * RECEIVER_PER_MILLE / 1000) == 0) {
            why = "the fresh lend did not land";
            return (false, k_);
        }
        _covered("Alice's lent stack grown, a fresh lend beside it");
        ok_ = true;
    }

    function _force() internal returns (bool ok_) {
        if (mode == AT_A_ZERO_CEILING) {
            factory.setLendBorrowBps(0, _pairList());
            ok_ = _borrowUpTo(side, _cap(side)) && pair.frontableCeilingOf(side) == 0;
            if (!ok_) why = "the side's advance ceiling could not be brought to zero";
        } else if (mode == AT_FULL_USE) {
            ok_ = _borrowUpTo(side, _cap(side));
            if (!ok_) why = "the side could not be borrowed to its cap";
        } else {
            ok_ = true;
        }
        if (ok_) _covered(_modeName());
    }

    function _exitData(Stack memory k, address to, bool requireCash) internal view returns (bytes memory data_) {
        if (byRepay) {
            data_ = abi.encodeCall(
                IUniPoolPairCore.repay,
                (
                    RepayParams({
                        loanId: k.loanId,
                        amount: LoanBook.getLoan(_p(), k.loanId).amount,
                        to: to,
                        deadline: uint40(vm.getBlockTimestamp() + 1),
                        requireCash: requireCash,
                        callbackData: ""
                    }),
                    LoanBook.batchOf(address(pair), k.loanId)
                )
            );
        } else {
            data_ = abi.encodeCall(
                IUniPoolPairCore.cancelOrder,
                (k.orderId, 0, requireCash, to, OrderBook.batchOf(address(pair), k.orderId))
            );
        }
    }

    function _exitNaming(Stack memory k, address to, bool requireCash) internal returns (Outcome memory e_) {
        uint256 cash = _tokenOut(side).balanceOf(to);
        bool ok;
        bytes memory ret;
        if (mode == AFTER_A_LOAN_IN_THE_TRANSACTION) {
            (bool found, BorrowParams memory loan) = _loanWithRoom(theBorrower, side, _reserve(side) / 1000);
            assertTrue(found, "a tick admits the loan of the side's token");
            _queuePair(theBorrower, abi.encodeCall(IHumanSpecSingleLoanDoor.borrow, (loan)));
            _queuePair(alice, _exitData(k, to, requireCash));
            HumanSpecResult[] memory r = _runQueued();
            assertTrue(r[0].ok, "the loan of the side's token lands");
            (ok, ret) = (r[1].ok, r[1].ret);
        } else {
            bytes memory data = _exitData(k, to, requireCash);
            vm.prank(alice);
            (ok, ret) = address(pair).call(data);
        }
        e_.ok = ok;
        if (!ok) {
            if (ret.length >= 4) e_.err = bytes4(ret);
            return e_;
        }
        if (byRepay) {
            (,, bytes memory kept) = abi.decode(ret, (bool, uint256, bytes));
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            e_.paid = _tokenOut(side).balanceOf(to) - cash;
        } else {
            bytes memory kept;
            (e_.paid, kept) = abi.decode(ret, (uint256, bytes));
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
        }
    }

    function _assertUntouched(Holding memory before, Holding memory after_, string memory where) internal pure {
        assertEq(after_.raw, before.raw, string.concat("the named account's principal is unchanged @", where));
        assertEq(after_.shares, before.shares, string.concat("and its shares @", where));
        assertEq(after_.cash, before.cash, string.concat("and it receives no token @", where));
        assertGe(after_.max, before.max, string.concat("and it can still withdraw what it could @", where));
    }

    function _rehomeScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Stack memory k) = _rehomeOpen(s, false);
        if (!ok || !_force()) return false;
        _readStack(k);
        Holding memory owner = _holding(alice);
        Holding memory named = _holding(bob);
        Outcome memory e = _exitNaming(k, bob, false);
        string memory where = string.concat(_modeName(), ", ", _tag(s));
        assertTrue(e.ok, string.concat("Alice's exit naming Bob lands @", where));
        Holding memory ownerAfter = _holding(alice);
        Holding memory namedAfter = _holding(bob);
        _covered(where);
        if (mode == IN_CASH) {
            assertGe(e.paid, k.principal, string.concat("the cash route pays the named account @", where));
            assertEq(namedAfter.cash - named.cash, e.paid, string.concat("in tokens @", where));
            assertEq(namedAfter.shares, named.shares, string.concat("with no shares @", where));
            assertEq(namedAfter.raw, named.raw, string.concat("and no principal @", where));
            assertEq(ownerAfter.shares, owner.shares, string.concat("nothing lands on Alice @", where));
            exercised_ = true;
            return exercised_;
        }
        assertEq(e.paid, 0, string.concat("the side cannot pay: no token leaves @", where));
        _assertUntouched(named, namedAfter, where);
        assertEq(ownerAfter.shares - owner.shares, k.shares, string.concat("the whole stack lands on Alice @", where));
        assertEq(ownerAfter.raw - owner.raw, k.principal, string.concat("with its principal @", where));
        assertEq(ownerAfter.cash, owner.cash, string.concat("and Alice receives no token @", where));
        console2.log(string.concat("RE-HOME|", where));
        console2.log("RE-HOME|stack shares, principal, value", k.shares, k.principal, k.value);
        console2.log("RE-HOME|Bob's value and max, before and after", named.value, named.max, namedAfter.max);
        exercised_ = true;
    }

    function _ownResidueScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Stack memory k) = _rehomeOpen(s, true);
        if (!ok || !_force()) return false;
        _readStack(k);
        Holding memory before = _holding(alice);
        string memory where = string.concat(_modeName(), ", Alice's own fresh supply, ", _tag(s));
        assertApproxEqAbs(
            before.max, before.value, 1, string.concat("setup: Alice's fresh supply leaves whole @", where)
        );
        uint256 snap = vm.snapshotState();
        Outcome memory escape = _exitNaming(k, alice, true);
        assertFalse(escape.ok, string.concat("asking for cash, Alice's exit is refused @", where));
        Holding memory kept = _holding(alice);
        assertEq(kept.shares, before.shares, string.concat("her supply is untouched @", where));
        assertEq(kept.max, before.max, string.concat("and still leaves whole @", where));
        if (byRepay) assertGt(LoanBook.getLoan(_p(), k.loanId).amount, 0, "the loan stays open");
        else assertFalse(_value(k.orderId).closed, "the order stays in the book");
        vm.revertToStateAndDelete(snap);
        Outcome memory e = _exitNaming(k, alice, false);
        assertTrue(e.ok, string.concat("without the cash flag Alice's exit lands @", where));
        Holding memory after_ = _holding(alice);
        assertEq(after_.shares - before.shares, k.shares, string.concat("the stack re-homes onto her @", where));
        assertLt(
            after_.max, _unit(side), string.concat("her own supply now waits behind the stack's interest @", where)
        );
        _covered(where);
        console2.log(string.concat("OWN-RESIDUE|", where));
        console2.log("OWN-RESIDUE|stack principal, value; supply value", k.principal, k.value, before.value);
        console2.log("OWN-RESIDUE|max before, after; escape error", before.max, after_.max, uint256(uint32(escape.err)));
        exercised_ = true;
    }

    function _rehomeAll(function(Shape memory) internal returns (bool) scenario, string memory name, uint8 from)
        internal
        returns (uint256 exercised_)
    {
        for (uint256 r; r < 2; ++r) {
            byRepay = r == 1;
            for (uint8 m = from; m < 4; ++m) {
                mode = m;
                exercised_ += _sideCensus(scenario, string.concat(name, ", ", _modeName()), 0);
            }
        }
        byRepay = false;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLentRehomeTest is HumanSpecLentRehomeFixture {
    function test_lentRehome_namingAThirdParty_theStackStaysWithTheOwner_theThirdPartyGetsOnlyCash_everyCurve() public {
        assertEq(
            _rehomeAll(_rehomeScenario, "naming Bob", 0),
            4 * (17 + 16),
            "four routes, the cancel on seventeen seasoned shapes, the repay on sixteen"
        );
    }

    function testFuzz_lentRehome_namingAThirdParty_theStackStaysWithTheOwner_theThirdPartyGetsOnlyCash(uint256 seed)
        public
    {
        side = (seed >> 100) % 2 == 0;
        byRepay = (seed >> 104) % 2 == 0;
        mode = uint8((seed >> 108) % 4);
        _rehomeScenario(_seededShape(seed));
    }

    function test_lentRehome_ontoTheOwnersFreshSupply_itWaits_askingForCashKeepsItWhole_measured_everyCurve() public {
        uint256 exercised;
        for (uint256 r; r < 2; ++r) {
            byRepay = r == 1;
            mode = AT_A_ZERO_CEILING;
            exercised += _sideCensus(_ownResidueScenario, string.concat("own residue, ", _modeName()), 0);
        }
        byRepay = false;
        assertEq(exercised, 17 + 16, "the cancel on seventeen seasoned shapes, the repay on sixteen");
    }

    function test_lentRehome_example_alice60000Order_bob391007_staysWithAlice_bobWithdrawsAll_everyCurve() public {
        uint256 exercised;
        for (uint256 r; r < 2; ++r) {
            byRepay = r == 1;
            mode = AT_A_ZERO_CEILING;
            exercised += _sideCensus(_exampleRehomeScenario, string.concat("the example, ", _modeName()), 0);
        }
        byRepay = false;
        assertEq(exercised, 17 + 16, "the cancel on seventeen shapes, the repay on sixteen");
    }

    function _exampleRehomeScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _widen();
        _setLendFactor(side, 100_000);
        _setLendFactor(!side, 100_000);
        _fund(alice);
        uint256 unit = _unit(side);
        Stack memory k;
        if (!_openExampleStack(k, unit)) return false;
        if (!_borrowFarFromLiquidation(_cap(side) / 2)) {
            why = "half of the borrowable could not be borrowed far from liquidation";
            return false;
        }
        _nextBlock(SEASON);
        pair.updateState();
        if (_lend(bob, side, EXAMPLE_FRESH * unit) + 1 < EXAMPLE_FRESH * unit) {
            why = "Bob's 391,007 did not land";
            return false;
        }
        if (!_force()) return false;
        _readStack(k);
        Holding memory named = _holding(bob);
        assertApproxEqAbs(named.max, EXAMPLE_FRESH * unit, 1, "Bob can withdraw his 391,007");
        Outcome memory e = _exitNaming(k, bob, false);
        assertTrue(e.ok, "Alice's exit naming Bob lands");
        _assertUntouched(named, _holding(bob), "the example");
        (, uint128 aliceShares,) = _p().getSupplyPosition(alice, side);
        assertEq(aliceShares, k.shares, "the shares go to Alice");
        uint256 cash = _tokenOut(side).balanceOf(bob);
        (bool out,) = _unlendAssets(bob, side, named.max);
        assertTrue(out, "Bob withdraws his 391,007");
        assertEq(_tokenOut(side).balanceOf(bob) - cash, named.max, "paid in tokens");
        _covered("after the example");
        console2.log(string.concat("REHOME-EXAMPLE|", _modeName(), ", ", _tag(s)));
        console2.log("REHOME-EXAMPLE|stack principal, value; Bob's max", k.principal, k.value, named.max);
        exercised_ = true;
    }

    function _openExampleStack(Stack memory k, uint256 unit) internal returns (bool ok_) {
        if (!byRepay) {
            (bool found, uint256 i) = _lentTickIndex(2, EXAMPLE_LENT * unit);
            if (!found) {
                why = "no tick admits a lent order of 60,000";
                return false;
            }
            (ok_, k.orderId) = _placeAs(alice, EXAMPLE_LENT * unit, _orderTick(side, i), true);
            if (!ok_) why = "Alice's lent order of 60,000 could not be placed";
            return ok_;
        }
        (ok_, k.loanId) = _farLoan(alice, !side, 5000 * _unit(!side));
        if (!ok_) {
            why = "Alice's loan of 5,000 could not be opened far from liquidation";
            return false;
        }
        (ok_,) = _toggleCollateral(alice, k.loanId, true);
        if (!ok_) why = "Alice's collateral could not be lent";
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLentRehomeSettingsTest is HumanSpecLentRehomeFixture {
    function test_lentRehome_theStackStaysWithTheOwner_atTheLendRatioBounds_everyCurve() public {
        uint256 exercised;
        for (uint256 i; i < 5; ++i) {
            lendRatio = i == 0 ? 0 : _ratioAt(i - 1);
            exercised += _rehomeAll(_rehomeAtRatio, string.concat("lend ratio ", vm.toString(uint256(lendRatio))), 1);
        }
        lendRatio = 9000;
        assertEq(exercised, 5 * 3 * (17 + 16), "five lend ratios, three routes, the cancel and the repay");
    }

    function testFuzz_lentRehome_theStackStaysWithTheOwner_anyLendRatio(uint256 seed) public {
        side = (seed >> 100) % 2 == 0;
        byRepay = (seed >> 104) % 2 == 0;
        mode = uint8(1 + (seed >> 108) % 3);
        lendRatio = uint16(bound(seed >> 112, 0, BPS));
        _rehomeAtRatio(_seededShape(seed));
    }

    function test_lentRehome_atLendRatioZero_theRepayAfterALoanInTheTransaction_paysBobTheStackInTokens_pinnedShape()
        public
    {
        side = false;
        byRepay = true;
        mode = AFTER_A_LOAN_IN_THE_TRANSACTION;
        lendRatio = 0;
        Shape memory s = Shape({ tier: 3000, curve: 2, fee: UTILIZATION_FEE, decimals0: 8, decimals1: 18 });
        (bool ok, Stack memory k) = _rehomeOpen(s, false);
        assertTrue(ok, "Alice's lent collateral grows beside Bob's fresh lend");
        factory.setLendBorrowBps(lendRatio, _pairList());
        _readStack(k);
        assertEq(LoanBook.getLoan(_p(), k.loanId).collateralWedge, 0, "Alice's lent collateral carries no wedge");
        Holding memory owner = _holding(alice);
        Holding memory named = _holding(bob);
        Outcome memory e = _exitNaming(k, bob, false);
        string memory where = string.concat(_modeName(), ", ", _tag(s));
        assertTrue(e.ok, string.concat("Alice's repay naming Bob lands in the loan's transaction @", where));
        Holding memory ownerAfter = _holding(alice);
        Holding memory namedAfter = _holding(bob);
        assertEq(e.paid, k.value, "lends add no borrowable, nothing holds the stack: Bob is paid its whole value");
        assertEq(e.paid, 12_486_147_473_441_572_173_399, "12,486.15 in tokens");
        assertEq(k.principal, 12_303_366_754_901_735_115_501, "for 12,303.37 of lent principal");
        assertEq(namedAfter.shares, named.shares, "Bob receives no share");
        assertEq(namedAfter.raw, named.raw, "and no principal");
        assertEq(ownerAfter.shares, owner.shares, "nothing lands on Alice's supply");
        assertEq(ownerAfter.raw, owner.raw, "nor on its principal");
        _covered(where);
        console2.log(string.concat("REHOME-RATIO-0|", where));
        console2.log("REHOME-RATIO-0|stack principal, value; paid to Bob", k.principal, k.value, e.paid);
    }

    function _rehomeAtRatio(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Stack memory k) = _rehomeOpen(s, false);
        if (!ok) return false;
        factory.setLendBorrowBps(lendRatio, _pairList());
        if (!_force()) return false;
        _readStack(k);
        Holding memory owner = _holding(alice);
        Holding memory named = _holding(bob);
        Outcome memory e = _exitNaming(k, bob, false);
        string memory where = string.concat(_modeName(), ", ", _tag(s));
        assertTrue(e.ok, string.concat("Alice's exit naming Bob lands @", where));
        Holding memory namedAfter = _holding(bob);
        if (e.paid != 0) {
            assertEq(namedAfter.cash - named.cash, e.paid, string.concat("cash goes to the named account @", where));
            assertEq(namedAfter.shares, named.shares, string.concat("shares never do @", where));
            assertEq(namedAfter.raw, named.raw, string.concat("nor principal @", where));
            assertEq(_holding(alice).shares, owner.shares, string.concat("and nothing lands on Alice @", where));
        } else {
            _assertUntouched(named, namedAfter, where);
            assertEq(_holding(alice).shares - owner.shares, k.shares, string.concat("the stack is Alice's @", where));
        }
        _covered(where);
        exercised_ = true;
    }
}
