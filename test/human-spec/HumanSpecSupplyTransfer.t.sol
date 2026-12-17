// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { HumanSpecResult, IHumanSpecSingleLoanDoor } from "./HumanSpecLend.t.sol";
import { HumanSpecLentExitsFixture } from "./HumanSpecLentExits.t.sol";

abstract contract HumanSpecSupplyTransferFixture is HumanSpecLentExitsFixture {
    using FixedPointMathLib for uint256;

    struct Holding {
        uint128 raw;
        uint128 shares;
        uint256 value;
        uint256 max;
        uint256 cash;
    }

    struct Move {
        bool ok;
        bytes4 err;
        Holding sender;
        Holding receiver;
        int256 front;
        uint256 lent;
        uint256 pairCash;
    }

    struct Setting {
        uint16 lendBps;
        uint32 factorBps;
        bool budgetFull;
    }

    uint256 internal constant SENDER_PER_MILLE = 30;
    uint256 internal constant RECEIVER_PER_MILLE = 195;
    uint256 internal constant SEASON = 180 days;
    uint256 internal constant EXAMPLE_LENT = 60_000;
    uint256 internal constant EXAMPLE_WORTH = 60_011;
    uint256 internal constant EXAMPLE_FRESH = 391_007;

    Setting internal setting;
    bool internal settingOn;
    uint256 internal movedBps = BPS;

    function _supplyToken() internal view returns (address token_) {
        (address s0, address s1) = _p().getSupplyTokens();
        token_ = side ? s0 : s1;
    }

    function _holding(address who) internal view returns (Holding memory h_) {
        (h_.raw, h_.shares, h_.value) = _p().getSupplyPosition(who, side);
        h_.max = _p().getMaxUnlendAssets(who, side);
        h_.cash = _tokenOut(side).balanceOf(who);
    }

    function _read(address from, address to) internal view returns (Move memory m_) {
        m_.sender = _holding(from);
        m_.receiver = _holding(to);
        m_.front = _p().getFrontedYield(side);
        m_.lent = _lent(side);
        m_.pairCash = _tokenOut(side).balanceOf(address(pair));
    }

    function _image(uint256 shares) internal view returns (uint256 value_) {
        value_ = IERC4626(_supplyToken()).previewRedeem(shares);
    }

    function _transferShares(address from, address to, uint256 shares) internal returns (bool ok_, bytes4 err_) {
        address token = _supplyToken();
        vm.startPrank(from);
        try IERC20(token).transfer(to, shares) returns (bool) {
            ok_ = true;
        } catch (bytes memory reason) {
            if (reason.length >= 4) err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _unlendShares(address who, uint256 shares, address to) internal returns (bool ok_, bytes4 err_) {
        vm.startPrank(who);
        try pair.unlendShares(side, uint128(shares), to) returns (uint256, uint128) {
            ok_ = true;
        } catch (bytes memory reason) {
            if (reason.length >= 4) err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _lendShares(address who, uint256 shares) internal returns (bool ok_, bytes4 err_) {
        vm.startPrank(who);
        try pair.lendShares(side, uint128(shares), address(0)) returns (uint128, uint128) {
            ok_ = true;
        } catch (bytes memory reason) {
            if (reason.length >= 4) err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _byTransfer(address from, address to, uint256 shares) internal returns (Move memory m_) {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _transferShares(from, to, shares);
        m_ = _read(from, to);
        (m_.ok, m_.err) = (ok, err);
        vm.revertToStateAndDelete(snap);
    }

    function _byUnlendThenLend(address from, address to, uint256 shares) internal returns (Move memory m_) {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _unlendShares(from, shares, to);
        if (ok) (ok, err) = _lendShares(to, shares);
        m_ = _read(from, to);
        (m_.ok, m_.err) = (ok, err);
        vm.revertToStateAndDelete(snap);
    }

    function _exitOf(address who, uint256 shares) internal returns (bool ok_, bytes4 err_) {
        uint256 snap = vm.snapshotState();
        (ok_, err_) = _unlendShares(who, shares, who);
        vm.revertToStateAndDelete(snap);
    }

    function _sharesOf(address who) internal view returns (uint256 shares_) {
        (, shares_,) = _p().getSupplyPosition(who, side);
    }

    function _applySetting() internal {
        if (!settingOn) return;
        factory.setLendBorrowBps(setting.lendBps, _pairList());
        _setLendFactor(side, setting.factorBps);
    }

    function _fillTheBudget() internal returns (bool full_) {
        uint256 lent = _lent(side);
        uint256 factor = lent.fullMulDivUp(BPS, _reserve(side));
        if (factor > PairConstants.MAX_LEND_FACTOR_BPS) return false;
        _setLendFactor(side, uint32(factor));
        full_ = _p().getMaxLendAssets(side) < _minAmount(side);
    }

    function _transferOpen(Shape memory s) internal returns (bool ok_) {
        _openSeasoned(s);
        _widen();
        _setLendFactor(side, 100_000);
        _fund(alice);
        uint256 reserve = _reserve(side);
        if (_lend(alice, side, reserve * SENDER_PER_MILLE / 1000) == 0) {
            why = "Alice's lend did not land";
            return false;
        }
        if (!_borrowFarFromLiquidation(_cap(side) / 2)) {
            why = "half of the borrowable could not be borrowed far from liquidation";
            return false;
        }
        _nextBlock(SEASON);
        pair.updateState();
        (uint128 raw,, uint256 value) = _p().getSupplyPosition(alice, side);
        if (value <= raw) {
            why = "Alice's lend did not grow";
            return false;
        }
        if (_lend(bob, side, reserve * RECEIVER_PER_MILLE / 1000) == 0) {
            why = "Bob's lend did not land";
            return false;
        }
        _applySetting();
        _covered("Alice's lend grown, Bob's fresh");
        ok_ = true;
    }

    function _assertLikeUnlendThenLend(Move memory t, Move memory u, string memory where) internal pure {
        assertEq(t.ok, u.ok, string.concat("the transfer passes exactly where the unlend then the lend pass @", where));
        if (!t.ok) {
            assertEq(t.err, u.err, string.concat("and is refused with the same error @", where));
            return;
        }
        assertEq(t.receiver.shares, u.receiver.shares, string.concat("the receiver holds what its lend mints @", where));
        assertGe(
            t.receiver.raw, u.receiver.raw, string.concat("its principal is at least what its lend books @", where)
        );
        assertApproxEqAbs(
            t.receiver.raw, u.receiver.raw, 1, string.concat("its principal is what its lend books @", where)
        );
        assertEq(t.sender.raw, u.sender.raw, string.concat("the sender loses the principal its unlend takes @", where));
        assertEq(t.sender.shares, u.sender.shares, string.concat("the sender keeps what its unlend keeps @", where));
        assertEq(
            t.front, u.front, string.concat("the sender's interest is advanced as its unlend advances it @", where)
        );
        assertApproxEqAbs(t.lent, u.lent, 1, string.concat("the side's lent total is the same @", where));
        assertApproxEqAbs(
            t.receiver.max, u.receiver.max, 3, string.concat("the receiver withdraws what its own lend allows @", where)
        );
    }

    function _assertNoTokenMoved(Move memory before, Move memory t, string memory where) internal pure {
        assertEq(t.sender.cash, before.sender.cash, string.concat("no token reaches the sender @", where));
        assertEq(t.receiver.cash, before.receiver.cash, string.concat("no token reaches the receiver @", where));
        assertEq(t.pairCash, before.pairCash, string.concat("no token leaves the pool @", where));
    }

    function _assertReceivedAtValue(Move memory before, Move memory t, uint256 shares, string memory where)
        internal
        view
    {
        uint256 sent = _image(shares);
        assertEq(t.receiver.shares - before.receiver.shares, shares, string.concat("the shares reach Bob @", where));
        assertEq(
            t.receiver.raw - before.receiver.raw,
            FixedPointMathLib.max(sent, before.sender.raw - t.sender.raw),
            string.concat("Bob's principal grows by the shares' value, as if he had just lent them @", where)
        );
        assertApproxEqAbs(
            t.receiver.value,
            before.receiver.value + sent,
            1,
            string.concat("Bob's position gains their value @", where)
        );
        assertGe(
            t.receiver.raw + 1, t.receiver.value, string.concat("Bob's position carries no unpaid interest @", where)
        );
    }

    function _receivesScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_transferOpen(s)) return false;
        Move memory before = _read(alice, bob);
        uint256 shares = FixedPointMathLib.max(1, uint256(before.sender.shares) * movedBps / BPS);
        uint256 sent = _image(shares);
        if (sent <= before.sender.raw - before.sender.raw * (BPS - movedBps) / BPS) {
            why = "the moved shares carry no unpaid interest";
            return false;
        }
        Move memory t = _byTransfer(alice, bob, shares);
        Move memory u = _byUnlendThenLend(alice, bob, shares);
        assertTrue(t.ok, "the transfer passes where Alice's unlend and Bob's lend pass");
        _assertLikeUnlendThenLend(t, u, "a grown slice to a fresh lender");
        _assertNoTokenMoved(before, t, "a grown slice to a fresh lender");
        _assertReceivedAtValue(before, t, shares, "a grown slice to a fresh lender");
        assertGe(t.receiver.max, before.receiver.max, "Bob can still withdraw what he could");
        assertEq(t.receiver.max, t.receiver.value, "with room under the ceiling Bob can withdraw everything");
        (bool moved,) = _transferShares(alice, bob, shares);
        assertTrue(moved, "the transfer lands");
        _covered("after the transfer");
        uint256 cash = _tokenOut(side).balanceOf(bob);
        (bool out,) = _unlendAssets(bob, side, t.receiver.max);
        assertTrue(out, "Bob withdraws what he had and what he received");
        assertEq(_tokenOut(side).balanceOf(bob) - cash, t.receiver.max, "paid in tokens");
        _covered("after Bob's exit");
        console2.log(string.concat("RECEIVED|", _tag(s)));
        console2.log("RECEIVED|shares moved, their value, the principal they left", shares, sent, before.sender.raw);
        console2.log("RECEIVED|Bob's max before, after", before.receiver.max, t.receiver.max);
        exercised_ = true;
    }

    function _roomBoundScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_transferOpen(s)) return false;
        Move memory before = _read(alice, bob);
        uint256 growth = _image(before.sender.shares) - before.sender.raw;
        if (!_setHeadroom(before.receiver.value * _p().getLendBorrowBps() / BPS / 2)) return false;
        before = _read(alice, bob);
        if (before.receiver.max >= before.receiver.value) {
            why = "the room does not bind Bob";
            return false;
        }
        Move memory t = _byTransfer(alice, bob, before.sender.shares);
        Move memory u = _byUnlendThenLend(alice, bob, before.sender.shares);
        _assertLikeUnlendThenLend(t, u, "the room binds Bob");
        assertTrue(t.ok, "the room left admits Alice's unlend and her transfer");
        _assertReceivedAtValue(before, t, before.sender.shares, "the room binds Bob");
        assertLt(t.receiver.max, before.receiver.max, "Alice's advanced interest takes a little of the room");
        assertLe(before.receiver.max - t.receiver.max, growth, "never more than that interest");
        console2.log(string.concat("ROOM-BOUND|", _tag(s)));
        console2.log("ROOM-BOUND|Alice's growth, Bob's max before, after", growth, before.receiver.max, t.receiver.max);
        console2.log("ROOM-BOUND|front before", before.front);
        console2.log("ROOM-BOUND|front after", t.front);
        exercised_ = true;
    }

    function _refusedLikeItsUnlend(address from, address to, string memory where)
        internal
        returns (bool refused_, bytes4 err_)
    {
        uint256 shares = _sharesOf(from);
        Move memory before = _read(from, to);
        (bool exits, bytes4 exitErr) = _exitOf(from, shares);
        Move memory u = _byUnlendThenLend(from, to, shares);
        Move memory t = _byTransfer(from, to, shares);
        assertEq(t.ok, u.ok, string.concat("refused exactly where the unlend then the lend are @", where));
        if (t.ok) return (false, 0);
        assertEq(t.err, exits ? u.err : exitErr, string.concat("with the unlend's error, else the lend's @", where));
        assertEq(t.receiver.raw, before.receiver.raw, string.concat("the receiver's principal is untouched @", where));
        assertEq(t.receiver.shares, before.receiver.shares, string.concat("and its shares @", where));
        assertEq(t.sender.shares, before.sender.shares, string.concat("the sender keeps its shares @", where));
        _assertNoTokenMoved(before, t, where);
        (refused_, err_) = (true, t.err);
    }

    function _fullUseScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_transferOpen(s)) return false;
        if (!_borrowUpTo(side, _cap(side))) {
            why = "the side could not be borrowed to its cap";
            return false;
        }
        _covered("the side borrowed to its cap");
        (bool grown, bytes4 grownErr) = _refusedLikeItsUnlend(alice, carol, "full use, a grown sender");
        (bool fresh, bytes4 freshErr) = _refusedLikeItsUnlend(bob, carol, "full use, a fresh sender");
        assertTrue(grown, "at full use a grown sender's transfer is refused");
        assertTrue(fresh, "at full use a fresh sender's transfer is refused too");
        console2.log(string.concat("FULL-USE|", _tag(s)));
        console2.log("FULL-USE|grown, fresh sender's error", uint256(uint32(grownErr)), uint256(uint32(freshErr)));
        exercised_ = true;
    }

    function _zeroCeilingScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_transferOpen(s)) return false;
        factory.setLendBorrowBps(0, _pairList());
        if (!_borrowUpTo(side, _cap(side)) || pair.frontableCeilingOf(side) != 0) {
            why = "the side's advance ceiling could not be brought to zero";
            return false;
        }
        _covered("the side's advance ceiling at zero");
        (bool grown, bytes4 err) = _refusedLikeItsUnlend(alice, carol, "zero ceiling, a grown sender");
        assertTrue(grown, "with no room to advance its interest a grown sender's transfer is refused");
        assertEq(err, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "as its unlend is");
        Move memory before = _read(bob, carol);
        uint256 shares = before.sender.shares;
        (bool fresh,) = _refusedLikeItsUnlend(bob, carol, "zero ceiling, a fresh sender");
        assertFalse(fresh, "a fresh sender's transfer passes, as its unlend does");
        Move memory t = _byTransfer(bob, carol, shares);
        _assertReceivedAtValue(before, t, shares, "zero ceiling, a fresh sender");
        assertGe(t.receiver.max, before.receiver.max, "Carol can still withdraw what she could");
        assertEq(t.receiver.max, t.receiver.value, "Carol can withdraw everything she received");
        exercised_ = true;
    }

    function _parkedTransferScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok,) = _parkedOpen(s);
        if (!ok) return false;
        uint256 shares = _sharesOf(theLender);
        (bool exits, bytes4 exitErr) = _exitOf(theLender, shares);
        (bool refused, bytes4 err) = _refusedLikeItsUnlend(theLender, carol, "a liquidation waiting");
        assertTrue(refused, "while a liquidation waits the transfer is refused");
        assertEq(
            err,
            exits ? IUniPoolPairCore.UniPoolPairLiquidationParked.selector : exitErr,
            "with the sender's unlend error, else by the waiting liquidation, as a lend is"
        );
        console2.log(string.concat("PARKED-TRANSFER|", _tag(s)));
        console2.log(
            "PARKED-TRANSFER|the sender's unlend passes, the transfer's error", exits ? 1 : 0, uint256(uint32(err))
        );
        exercised_ = true;
    }

    function _pauseRefusal(uint64 flags, bool lendDoor) internal returns (bool doorRefused_, bytes4 err_) {
        uint256 shares = _sharesOf(alice);
        uint256 snap = vm.snapshotState();
        factory.pause(flags, _pairList());
        uint256 paused = vm.snapshotState();
        (bool doorOk, bytes4 doorErr) = lendDoor ? _lendShares(bob, shares) : _unlendShares(alice, shares, alice);
        vm.revertToStateAndDelete(paused);
        (bool ok, bytes4 err) = _transferShares(alice, bob, shares);
        vm.revertToStateAndDelete(snap);
        doorRefused_ = !doorOk;
        if (!doorOk) assertEq(doorErr, IUniPoolPairCore.UniPoolPairPaused.selector, "the paused door is refused");
        if (!ok) err_ = err;
    }

    function _pauseScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_transferOpen(s)) return false;
        bytes4 paused = IUniPoolPairCore.UniPoolPairPaused.selector;
        (bool door, bytes4 err) = _pauseRefusal(PairConstants.PAUSE_UNLEND_SHARES, false);
        assertTrue(door, "a paused unlend door refuses Alice's unlend");
        assertEq(err, paused, "and refuses her transfer");
        (door, err) = _pauseRefusal(PairConstants.PAUSE_LEND_SHARES, true);
        assertTrue(door, "a paused lend door refuses Bob's lend");
        assertEq(err, paused, "and refuses the transfer to him");
        (door, err) = _pauseRefusal(PairConstants.PAUSE_UNLEND_ASSETS | PairConstants.PAUSE_LEND_ASSETS, false);
        assertFalse(door, "the asset doors paused, Alice's unlend of shares passes");
        assertEq(err, bytes4(0), "and so does her transfer");
        exercised_ = true;
    }

    function _sameTransactionScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_transferOpen(s)) return false;
        (bool found, BorrowParams memory loan) = _loanWithRoom(theBorrower, side, _reserve(side) / 1000);
        (bool otherFound, BorrowParams memory otherLoan) = _loanWithRoom(theBorrower, !side, _reserve(!side) / 1000);
        if (!found || !otherFound) {
            why = "no tick admits the loans";
            return false;
        }
        uint256 shares = _sharesOf(alice);
        bytes memory transfer = abi.encodeCall(IERC20.transfer, (bob, shares));
        bytes4 held = IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector;
        uint256 snap = vm.snapshotState();
        _queuePair(theBorrower, abi.encodeCall(IHumanSpecSingleLoanDoor.borrow, (loan)));
        _queuePair(alice, abi.encodeCall(IUniPoolPairCore.unlendShares, (side, uint128(shares), alice)));
        _queue(alice, _supplyToken(), transfer);
        HumanSpecResult[] memory r = _runQueued();
        assertTrue(r[0].ok, "the loan of the side's token lands");
        assertEq(_refusal(r[1]), held, "after it, in the same transaction, Alice's unlend is refused");
        assertEq(_refusal(r[2]), held, "and so is her transfer");
        vm.revertToState(snap);
        _queuePair(theBorrower, abi.encodeCall(IHumanSpecSingleLoanDoor.borrow, (otherLoan)));
        _queue(alice, _supplyToken(), transfer);
        r = _runQueued();
        assertTrue(r[0].ok, "a loan of the other token lands");
        assertTrue(r[1].ok, "after it, in the same transaction, the transfer passes");
        vm.revertToState(snap);
        _queuePair(theBorrower, abi.encodeCall(IHumanSpecSingleLoanDoor.borrow, (loan)));
        r = _runQueued();
        assertTrue(r[0].ok, "the loan of the side's token lands alone");
        (bool next,) = _transferShares(alice, bob, shares);
        assertTrue(next, "in the next transaction the transfer passes");
        vm.revertToStateAndDelete(snap);
        exercised_ = true;
    }

    function _settingScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_transferOpen(s)) return false;
        if (setting.budgetFull && !_fillTheBudget()) {
            why = "the lend budget could not be filled";
            return false;
        }
        uint256 shares = _sharesOf(alice);
        Move memory before = _read(alice, bob);
        Move memory t = _byTransfer(alice, bob, shares);
        Move memory u = _byUnlendThenLend(alice, bob, shares);
        _assertLikeUnlendThenLend(t, u, _settingName());
        if (setting.budgetFull) {
            assertFalse(t.ok, "a full budget refuses the transfer of a grown slice, as it refuses Bob's lend");
            assertEq(t.err, IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector, "by the budget");
        }
        if (t.ok) {
            _assertNoTokenMoved(before, t, _settingName());
            _assertReceivedAtValue(before, t, shares, _settingName());
            assertGe(
                t.receiver.max, before.receiver.max, "with room under the ceiling Bob can still withdraw what he could"
            );
        }
        console2.log(string.concat("SETTING|", _settingName(), "|", _tag(s)), t.ok ? 1 : 0, uint256(uint32(t.err)));
        exercised_ = true;
    }

    function _settingName() internal view returns (string memory name_) {
        name_ = string.concat(
            "lend ratio ",
            vm.toString(uint256(setting.lendBps)),
            ", lend factor ",
            vm.toString(uint256(setting.factorBps)),
            setting.budgetFull ? ", budget full" : ""
        );
    }

    function _settingRow(uint256 i) internal pure returns (Setting memory r_) {
        uint16[6] memory lend = [uint16(9000), 0, 1, 10_000, 9000, 0];
        uint32[6] memory factor = [uint32(100_000), 100_000, 100_000, 1_000_000, 100_000, 100_000];
        r_ = Setting({ lendBps: lend[i], factorBps: factor[i], budgetFull: i >= 4 });
    }

    function _growLendTo(address who, uint256 value) internal returns (bool grown_) {
        uint256 lo;
        uint256 hi = 4 * 365 days;
        for (uint256 i; i < 48 && hi - lo > 1; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            _nextBlock(mid);
            pair.updateState();
            (,, uint256 v) = _p().getSupplyPosition(who, side);
            vm.revertToStateAndDelete(snap);
            if (v >= value) hi = mid;
            else lo = mid;
        }
        _nextBlock(hi);
        pair.updateState();
        (,, uint256 reached) = _p().getSupplyPosition(who, side);
        grown_ = reached >= value;
    }

    function _exampleOpen(Shape memory s) internal returns (bool ok_) {
        _openSeasoned(s);
        _widen();
        _setLendFactor(side, 100_000);
        _fund(alice);
        uint256 unit = _unit(side);
        if (_lend(alice, side, EXAMPLE_LENT * unit) + 1 < EXAMPLE_LENT * unit) {
            why = "Alice's 60,000 did not land";
            return false;
        }
        if (!_borrowFarFromLiquidation(_borrowed(side) + _reserve(side) / 20)) {
            why = "the side could not be borrowed";
            return false;
        }
        uint256 lentAt = vm.getBlockTimestamp();
        if (!_growLendTo(alice, EXAMPLE_WORTH * unit)) {
            why = "Alice's 60,000 did not grow to 60,011";
            return false;
        }
        if (_lend(bob, side, EXAMPLE_FRESH * unit) + 1 < EXAMPLE_FRESH * unit) {
            why = "Bob's 391,007 did not land";
            return false;
        }
        console2.log("EXAMPLE|days for 60,000 to be worth 60,011", (vm.getBlockTimestamp() - lentAt) / 1 days);
        _covered("the example opened");
        ok_ = true;
    }

    function _exampleScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_exampleOpen(s)) return false;
        uint256 unit = _unit(side);
        Move memory before = _read(alice, bob);
        assertApproxEqAbs(before.sender.raw, EXAMPLE_LENT * unit, 1, "Alice lent 60,000");
        assertGe(before.sender.value, EXAMPLE_WORTH * unit, "they are worth 60,011");
        assertLt(before.sender.value, (EXAMPLE_WORTH + 1) * unit, "to the unit");
        assertApproxEqAbs(before.receiver.max, EXAMPLE_FRESH * unit, 1, "Bob can withdraw his 391,007");
        uint256 root = vm.snapshotState();
        (bool moved,) = _transferShares(alice, bob, before.sender.shares);
        assertTrue(moved, "Alice's transfer lands");
        Move memory t = _read(alice, bob);
        assertEq(t.receiver.raw, before.receiver.raw + before.sender.value, "Bob receives them at 60,011");
        assertEq(t.receiver.max, t.receiver.value, "and can still withdraw everything");
        assertGe(t.receiver.max, before.receiver.max + before.sender.value - 1, "his 391,007 and the 60,011");
        _assertNoTokenMoved(before, t, "the example");
        _covered("after the example's transfer");
        uint256 cash = _tokenOut(side).balanceOf(bob);
        (bool out,) = _unlendAssets(bob, side, t.receiver.max);
        assertTrue(out, "Bob withdraws everything");
        assertEq(_tokenOut(side).balanceOf(bob) - cash, t.receiver.max, "paid in tokens");
        vm.revertToState(root);
        if (!_borrowUpTo(side, _cap(side))) {
            why = "the side could not be borrowed to its cap";
            return false;
        }
        (bool fullUse, bytes4 fullUseErr) = _refusedLikeItsUnlend(alice, bob, "the example at full use");
        assertTrue(fullUse, "at full use Alice cannot unlend, and her transfer is refused");
        vm.revertToState(root);
        factory.setLendBorrowBps(0, _pairList());
        if (!_borrowUpTo(side, _cap(side)) || pair.frontableCeilingOf(side) != 0) {
            why = "the advance ceiling could not be brought to zero";
            return false;
        }
        uint256 bobMax = _holding(bob).max;
        (bool zero, bytes4 zeroErr) = _refusedLikeItsUnlend(alice, bob, "the example at a zero advance ceiling");
        assertTrue(zero, "with no room to advance her interest Alice cannot unlend, and her transfer is refused");
        assertEq(bobMax, before.receiver.max, "Bob still withdraws his 391,007");
        vm.revertToStateAndDelete(root);
        console2.log(string.concat("EXAMPLE|", _tag(s)));
        console2.log("EXAMPLE|Alice's principal, value", before.sender.raw, before.sender.value);
        console2.log("EXAMPLE|Bob's principal, value, max after", t.receiver.raw, t.receiver.value, t.receiver.max);
        console2.log("EXAMPLE|the front's rise", t.front - before.front);
        console2.log(
            "EXAMPLE|errors at full use, at a zero ceiling", uint256(uint32(fullUseErr)), uint256(uint32(zeroErr))
        );
        exercised_ = true;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSupplyTransferTest is HumanSpecSupplyTransferFixture {
    uint256 internal constant SEASONED_SHAPES = 17;

    function test_supplyTransfer_receiverHoldsTheSharesAtTheirValue_likeTheSendersUnlendThenItsOwnLend_everyCurve()
        public
    {
        assertEq(
            _sideCensus(_receivesScenario, "transfer of a grown slice", 0),
            SEASONED_SHAPES,
            "reached on the nine curves that borrow half the cap far from liquidation on token0, eight on token1"
        );
    }

    function testFuzz_supplyTransfer_receiverHoldsTheSharesAtTheirValue_likeTheSendersUnlendThenItsOwnLend(uint256 seed)
        public
    {
        side = (seed >> 100) % 2 == 0;
        movedBps = bound(seed >> 104, 1, BPS);
        _receivesScenario(_seededShape(seed));
    }

    function test_supplyTransfer_roomBoundReceiver_losesOnlyTheRoomTheSendersAdvancedInterestTakes_everyCurve() public {
        assertEq(
            _sideCensus(_roomBoundScenario, "transfer to a room-bound receiver", 0),
            SEASONED_SHAPES,
            "the room binds Bob on every seasoned shape, both tokens"
        );
    }

    function test_supplyTransfer_refusedAtFullUse_asTheSendersUnlend_everyCurve() public {
        assertEq(
            _sideCensus(_fullUseScenario, "transfer at full use", 0),
            SEASONED_SHAPES,
            "full use on every seasoned shape"
        );
    }

    function test_supplyTransfer_refusedAtAZeroAdvanceCeiling_onlyForAGrownSender_asItsUnlend_everyCurve() public {
        assertEq(
            _sideCensus(_zeroCeilingScenario, "transfer at a zero ceiling", 0),
            SEASONED_SHAPES,
            "a zero advance ceiling on every seasoned shape"
        );
    }

    function test_supplyTransfer_refusedWhileALiquidationWaits_withTheSendersUnlendError_everyCurve() public {
        assertEq(
            _sideCensus(_parkedTransferScenario, "transfer while a liquidation waits", 0),
            14,
            "a liquidation waits on seven curves, both tokens"
        );
    }

    function test_supplyTransfer_refusedWhenTheUnlendOrTheLendDoorIsPaused_everyCurve() public {
        assertEq(_sideCensus(_pauseScenario, "transfer with a door paused", 0), SEASONED_SHAPES, "every seasoned shape");
    }

    function test_supplyTransfer_refusedAfterALoanOfItsTokenInTheSameTransaction_passesInTheNext_everyCurve() public {
        assertEq(
            _sideCensus(_sameTransactionScenario, "transfer after a loan", 0), SEASONED_SHAPES, "every seasoned shape"
        );
    }

    function test_supplyTransfer_example_alice60000Worth60011_bob391007_receivesThemAt60011_everyCurve() public {
        assertEq(
            _sideCensus(_exampleScenario, "the example", 0), 18, "the example is reached on nine curves, both tokens"
        );
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSupplyTransferSettingsTest is HumanSpecSupplyTransferFixture {
    function test_supplyTransfer_likeTheUnlendThenTheLend_atTheLendRatioBoundsAndAFullBudget_everyCurve() public {
        settingOn = true;
        uint256 exercised;
        for (uint256 i; i < 6; ++i) {
            setting = _settingRow(i);
            exercised += _sideCensus(_settingScenario, string.concat("setting ", _settingName()), 0);
        }
        assertEq(exercised, 6 * 17, "six settings, each on the seventeen seasoned shapes");
    }

    function testFuzz_supplyTransfer_likeTheUnlendThenTheLend_anyLendRatioAndLendFactor(uint256 seed) public {
        settingOn = true;
        side = (seed >> 100) % 2 == 0;
        setting = Setting({
            lendBps: uint16(bound(seed >> 104, 0, BPS)),
            factorBps: uint32(bound(seed >> 120, 0, PairConstants.MAX_LEND_FACTOR_BPS)),
            budgetFull: (seed >> 160) % 4 == 0
        });
        _settingScenario(_seededShape(seed));
    }
}
