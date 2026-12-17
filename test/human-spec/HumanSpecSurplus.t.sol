// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LiquidationResult, LoanId, LoanInfo, OrderValue, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { MockERC20 } from "../integration/UniPoolPairOrders.t.sol";
import { Ledger } from "../integration/UniPoolPairSwapFill.t.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { HumanSpecLentExitsFixture } from "./HumanSpecLentExits.t.sol";
import { HumanSpecSkimFixture } from "./HumanSpecSkim.t.sol";

abstract contract HumanSpecSurplusFixture is HumanSpecSkimFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant DOOR_FILL_TICK = 0;
    uint256 internal constant DOOR_SWAP = 1;
    uint256 internal constant DOOR_HAND_CANCEL = 2;
    uint256 internal constant DOOR_UNLEND = 3;
    uint256 internal constant DOOR_UNLEND_COLLATERAL = 4;
    uint256 internal constant DOORS = 5;
    uint256 internal constant IN_THE_CREDIT = 0;
    uint256 internal constant IN_THE_ROOM = 1;
    uint256 internal constant PAST_BOTH = 2;
    uint256 internal constant CASES = 3;
    uint256 internal constant SURPLUS_ROUNDING = 32;
    uint256 internal constant CAP_MARGIN = 8;
    uint16 internal constant WIDE_BORROW_LIMIT_BPS = 9999;
    address internal constant ALICE = address(0xA71CE5);

    LoanId internal collateralLoan;
    uint256 internal lentPrincipal;

    struct Shape {
        uint256 curve;
        uint16 lendBorrowBps;
        bool isToken0;
        uint256 borrowed;
        uint256 wait;
    }

    struct Read {
        int256 front;
        int256 free;
        int256 ownerless;
        uint256 room;
        uint256 value;
        uint256 principal;
        uint256 advance;
    }

    struct Split {
        bool ran;
        uint256 growth;
        uint256 creditBefore;
        uint256 creditAfter;
        uint256 consumed;
        uint256 advanced;
        int256 surplusMove;
        uint256 roomBefore;
        uint256 roomAfter;
        int256 ownerlessMove;
        int256 advanceMove;
    }

    struct DoorCensus {
        uint256 shapes;
        uint256 refusedShapes;
        uint256 ran;
        uint256 refused;
        uint256 swapsShortOfTheTick;
        uint256[3] refusedIn;
        uint256[3][5] reached;
        uint256 compared;
        uint256 notComparable;
        uint256 largestParityGap;
        uint256 largestPastBothParityGap;
        uint256 largestGrowth;
        uint256 largestFromSurplus;
        int256 lowestOwnerlessMove;
        int256 highestOwnerlessMove;
        bool casesSet;
    }

    function _doorName(uint256 door) internal pure returns (string memory name_) {
        if (door == DOOR_FILL_TICK) name_ = "fillTick";
        else if (door == DOOR_SWAP) name_ = "swap";
        else if (door == DOOR_HAND_CANCEL) name_ = "hand cancel";
        else if (door == DOOR_UNLEND) name_ = "unlend";
        else name_ = "unlendCollateral";
    }

    function _caseName(uint256 kase) internal pure returns (string memory name_) {
        if (kase == IN_THE_CREDIT) name_ = "within the prepaid credit";
        else if (kase == IN_THE_ROOM) name_ = "past the credit, within the room under the cap";
        else name_ = "past the credit and the room";
    }

    function _creditOf(int256 front) internal pure returns (uint256 credit_) {
        if (front < 0) credit_ = uint256(-front);
    }

    function _frontOf(int256 front) internal pure returns (uint256 front_) {
        if (front > 0) front_ = uint256(front);
    }

    function _absDiff(int256 a, int256 b) internal pure returns (uint256 diff_) {
        diff_ = a > b ? uint256(a - b) : uint256(b - a);
    }

    function _gapOf(uint256 a, uint256 b) internal pure returns (uint256 gap_) {
        gap_ = a > b ? a - b : b - a;
    }

    function _loan(LoanId id) internal view returns (LoanInfo memory l_) {
        l_ = _views().getLoan(LoanBook.batchOf(address(pair), id), id);
    }

    function _repaySome(LoanId id, uint256 amount) internal returns (bool ok_) {
        if (amount == 0) return false;
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        LoanInfo memory l = _views().getLoan(batch, id);
        if (l.owner == address(0)) return false;
        MockERC20 t = l.isToken0 ? token0 : token1;
        t.mint(borrower, FUNDS);
        RepayParams memory params;
        params.loanId = id;
        params.amount = uint128(amount);
        params.deadline = uint40(vm.getBlockTimestamp() + 1);
        vm.startPrank(borrower);
        t.approve(address(pair), type(uint256).max);
        try pair.repay(params, batch) returns (bool, uint256, bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _loanOnTheOtherSide(uint256 amount) internal returns (bool opened_) {
        uint256 n = debts.length;
        uint256 priced;
        uint256 largestRoom;
        for (uint256 j; j < 30 && debts.length == n; ++j) {
            (bool ok, int24 liqTick) = _liqTick(!sideIs0, int16(int256(40 + 20 * j)));
            if (!ok) continue;
            ++priced;
            uint256 room = _borrowRoom(liqTick, !sideIs0);
            if (room > largestRoom) largestRoom = room;
            _borrowAt(!sideIs0, FixedPointMathLib.min(amount, room), liqTick);
        }
        if (debts.length == n) {
            console2.log("SURPLUS|  no loan on the other token: ticks priced, largest room", priced, largestRoom);
            return false;
        }
        collateralLoan = debts[n];
        debts.pop();
        opened_ = true;
    }

    function _collateralLentOnTheSide(uint256 amount) internal returns (uint256 lent_) {
        if (!_loanOnTheOtherSide(amount)) return 0;
        uint256 before = _ledger(sideIs0).lentCollatTotal;
        bytes memory batch = LoanBook.batchOf(address(pair), collateralLoan);
        vm.prank(borrower);
        try pair.lendCollateral(collateralLoan, batch) returns (bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        } catch (bytes memory err) {
            console2.log("SURPLUS|  lending the collateral refused with", vm.toString(bytes32(bytes4(err))));
            return 0;
        }
        lent_ = uint256(_ledger(sideIs0).lentCollatTotal) - before;
    }

    function _supplierLends(uint256 amount) internal returns (bool ok_) {
        _side().mint(theLender, amount);
        vm.startPrank(theLender);
        _side().approve(address(pair), type(uint256).max);
        try pair.lendAssets(sideIs0, uint128(amount), address(0)) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
        (uint256 raw,,) = _views().getSupplyPosition(theLender, sideIs0);
        ok_ = ok_ && raw == amount;
    }

    function _borrowTheRest() internal {
        uint256 lentTerm = uint256(_ledger(sideIs0).lentOrderTotal).fullMulDiv(_views().getLendBorrowBps(), 10_000);
        for (uint256 j; j < 80; ++j) {
            uint256 gap = pair.committedSideCap(sideIs0).zeroFloorSub(lentTerm).zeroFloorSub(_gross(sideIs0));
            if (gap <= CAP_MARGIN) return;
            (bool ok, int24 liqTick) = _liqTick(sideIs0, int16(int256(40 + j)));
            if (!ok) return;
            if (_borrowRoom(liqTick, sideIs0) < gap) continue;
            _borrowAt(sideIs0, gap - CAP_MARGIN, liqTick);
            return;
        }
    }

    function _refusedAt(string memory step) internal pure returns (bool ok_) {
        console2.log(string.concat("SURPLUS|  could not open: ", step));
        ok_ = false;
    }

    function _lentOrderOnANearTick(uint256 amount) internal returns (bool ok_) {
        int24 spot = _spotTick();
        for (int24 offset = 2; offset <= 12; ++offset) {
            sharedTick = sideIs0 ? spot - offset : spot + offset;
            (uint256 onTick, uint256 inRange) = _views().getAvailableLentOrder(sharedTick, sideIs0);
            if (FixedPointMathLib.min(onTick, inRange) < amount) continue;
            return _join(ALICE, amount) && _value(memberIds[0]).principal == amount;
        }
    }

    function _openDoors(Shape memory s) internal returns (bool ok_) {
        _open(s.curve, s.lendBorrowBps);
        sideIs0 = s.isToken0;
        lentPrincipal = _collateralLentOnTheSide(sideIs0 ? s.borrowed / 2 : s.borrowed);
        if (lentPrincipal < 1e18) return _refusedAt("the lent collateral");
        if (!_supplierLends(lentPrincipal)) return _refusedAt("the supply");
        if (!_lentOrderOnANearTick(lentPrincipal)) return _refusedAt("the lent order");
        _borrowToCap(sideIs0);
        if (debts.length == 0) return _refusedAt("the loans");
        vm.warp(vm.getBlockTimestamp() + s.wait);
        pair.updateState();
        pair.stabilize();
        OrderValue memory v = _value(memberIds[0]);
        if (v.value <= v.principal) return _refusedAt("the growth");
        _side().mint(address(pair), 4 * (v.value - v.principal) + 1e18);
        _check("three lent positions of one principal, grown, and a surplus to pay from");
        ok_ = true;
    }

    function _creditTo(uint256 target) internal {
        if (target == 0 || debts.length == 0) return;
        uint256 amount = _loan(debts[0]).amount;
        uint256 probe = amount / 1000;
        uint256 got;
        for (uint256 i; i < 4 && got == 0 && probe != 0; ++i) {
            uint256 snap = vm.snapshotState();
            if (_repaySome(debts[0], probe)) got = _credit(sideIs0);
            vm.revertToStateAndDelete(snap);
            if (got == 0) probe *= 10;
        }
        if (got == 0) return;
        _repaySome(debts[0], FixedPointMathLib.min(probe.fullMulDiv(target, got), amount / 2));
    }

    function _setCase(uint256 kase) internal {
        OrderValue memory v = _value(memberIds[0]);
        uint256 growth = v.value - v.principal;
        if (kase == IN_THE_CREDIT) {
            for (uint256 i; i < debts.length && _credit(sideIs0) < 2 * growth; ++i) {
                _repayWhole(debts[i]);
            }
        } else {
            _creditTo(growth / 4);
            if (kase == IN_THE_ROOM) {
                factory.setBorrowLimitBps(WIDE_BORROW_LIMIT_BPS, _pairs());
            } else {
                _borrowToCap(sideIs0);
                _borrowTheRest();
            }
        }
        pair.stabilize();
        _check(string.concat("the case set: ", _caseName(kase)));
    }

    function _position(uint256 door) internal view returns (uint256 value_, uint256 principal_) {
        if (door == DOOR_UNLEND) {
            (principal_,, value_) = _views().getSupplyPosition(theLender, sideIs0);
        } else if (door == DOOR_UNLEND_COLLATERAL) {
            value_ = _loan(collateralLoan).collateral;
        } else {
            OrderValue memory v = _value(memberIds[0]);
            (value_, principal_) = (v.value, v.principal);
        }
    }

    function _read(uint256 door) internal view returns (Read memory r_) {
        r_.front = _views().getFrontedYield(sideIs0);
        r_.free = _creditCover(sideIs0);
        (r_.ownerless,) = _views().getRoundingSurplus(sideIs0);
        r_.room = pair.frontableCeilingOf(sideIs0);
        r_.advance = _views().getSurplusAdvance(sideIs0);
        (r_.value, r_.principal) = _position(door);
    }

    function _refusedWith(bytes memory err) internal pure {
        console2.log("SURPLUS|  refused with", vm.toString(bytes32(bytes4(err))));
    }

    function _cancelWhole() internal returns (bool ok_) {
        bytes memory batch = OrderBook.batchOf(address(pair), memberIds[0]);
        vm.prank(ALICE);
        try pair.cancelOrder(memberIds[0], 0, true, address(0), batch) returns (uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch (bytes memory err) {
            _refusedWith(err);
        }
    }

    function _unlendWhole() internal returns (bool ok_) {
        (, uint128 shares,) = _views().getSupplyPosition(theLender, sideIs0);
        if (shares == 0) return false;
        vm.prank(theLender);
        try pair.unlendShares(sideIs0, shares, theLender) {
            ok_ = true;
        } catch (bytes memory err) {
            _refusedWith(err);
        }
    }

    function _unlendCollateralWhole() internal returns (bool ok_) {
        bytes memory batch = LoanBook.batchOf(address(pair), collateralLoan);
        vm.prank(borrower);
        try pair.unlendCollateral(collateralLoan, batch) returns (bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch (bytes memory err) {
            _refusedWith(err);
        }
    }

    function _swapAcrossTheTick() internal returns (bool ok_) {
        uint256 used;
        try _views().quoteFillTick(sideIs0, sharedTick, FILL_ALL) returns (uint128, uint128 quoted) {
            used = quoted;
        } catch {
            return false;
        }
        uint256 value = _value(memberIds[0]).value;
        uint256 best;
        uint256 bestFilled;
        for (uint256 k = 1; k <= 256 && used != 0 && bestFilled < value; k *= 2) {
            uint256 snap = vm.snapshotState();
            uint256 filled = _act(SWAP, uint128(used * k)) ? value - _value(memberIds[0]).value : 0;
            vm.revertToStateAndDelete(snap);
            if (filled > bestFilled) (best, bestFilled) = (used * k, filled);
        }
        if (best != 0) ok_ = _act(SWAP, uint128(best));
    }

    function _door(uint256 door) internal returns (bool ok_) {
        if (door == DOOR_FILL_TICK) {
            ok_ = _act(WHOLE_OFFER, FILL_ALL);
        } else if (door == DOOR_SWAP) {
            ok_ = _swapAcrossTheTick();
        } else if (door == DOOR_HAND_CANCEL) {
            ok_ = _cancelWhole();
        } else if (door == DOOR_UNLEND) {
            ok_ = _unlendWhole();
        } else {
            ok_ = _unlendCollateralWhole();
        }
    }

    function _split(uint256 door, Read memory a, Read memory b) internal pure returns (Split memory d_) {
        d_.ran = true;
        if (door == DOOR_UNLEND_COLLATERAL) d_.growth = b.value - a.value;
        else d_.growth = (a.value - b.value) - (a.principal - b.principal);
        d_.creditBefore = _creditOf(a.front);
        d_.creditAfter = _creditOf(b.front);
        d_.consumed = d_.creditBefore - d_.creditAfter;
        d_.advanced = _frontOf(b.front) - _frontOf(a.front);
        d_.surplusMove = a.free - b.free;
        d_.roomBefore = a.room;
        d_.roomAfter = b.room;
        d_.ownerlessMove = b.ownerless - a.ownerless;
        d_.advanceMove = int256(b.advance) - int256(a.advance);
    }

    function _runDoor(uint256 door) internal returns (Split memory d_) {
        Read memory a = _read(door);
        if (!_door(door)) return d_;
        _check(string.concat("after the lent exit through ", _doorName(door)));
        Read memory b = _read(door);
        assertGe(b.front, a.front, string.concat(_doorName(door), ": a lent exit lowered the front ledger"));
        d_ = _split(door, a, b);
    }

    function _assertTheOrder(Split memory d, string memory door) internal pure {
        assertApproxEqAbs(
            d.consumed,
            FixedPointMathLib.min(d.growth, d.creditBefore),
            DUST,
            string.concat(door, ": the interest did not draw on the prepaid credit first")
        );
        if (d.advanced > DUST) {
            assertLe(
                d.creditAfter,
                DUST,
                string.concat(door, ": the collective liquidity advanced interest while a prepaid credit was left")
            );
        }
        assertLe(
            d.advanced,
            d.roomBefore + DUST,
            string.concat(door, ": the collective liquidity advanced more than the room under the cap")
        );
        assertLe(
            _absDiff(int256(d.consumed + d.advanced) + d.surplusMove, int256(d.growth)),
            DUST,
            string.concat(door, ": the surplus paid other than the rest of the interest")
        );
        if (d.surplusMove > int256(DUST)) {
            assertLe(d.creditAfter, DUST, string.concat(door, ": the surplus paid while a prepaid credit was left"));
            assertLe(d.roomAfter, DUST, string.concat(door, ": the surplus paid while room was left under the cap"));
        }
        assertGe(
            d.ownerlessMove,
            0,
            string.concat(
                door, ": the ownerless surplus fell, though the interest it paid is still owed by the borrowers"
            )
        );
        assertLe(
            _absDiff(d.advanceMove, d.surplusMove),
            DUST,
            string.concat(door, ": the surplus advance recorded other than what the surplus paid")
        );
    }

    function _regime(Split memory d) internal pure returns (uint256 regime_) {
        if (d.growth <= d.creditBefore + DUST) regime_ = IN_THE_CREDIT;
        else if (d.surplusMove <= int256(DUST)) regime_ = IN_THE_ROOM;
        else regime_ = PAST_BOTH;
    }

    function _parity(uint256 door, Split memory d, Split memory ref, bool asserted, DoorCensus memory c) internal pure {
        if (door == DOOR_FILL_TICK) return;
        if (!ref.ran || _gapOf(d.growth, ref.growth) > DUST) {
            ++c.notComparable;
            return;
        }
        ++c.compared;
        uint256 gap = FixedPointMathLib.max(
            FixedPointMathLib.max(_gapOf(d.consumed, ref.consumed), _gapOf(d.advanced, ref.advanced)),
            _absDiff(d.surplusMove, ref.surplusMove)
        );
        if (asserted && gap > c.largestParityGap) c.largestParityGap = gap;
        if (!asserted && gap > c.largestPastBothParityGap) c.largestPastBothParityGap = gap;
        if (!asserted) return;
        string memory name = _doorName(door);
        assertApproxEqAbs(
            d.consumed, ref.consumed, DUST, string.concat(name, " drew on the credit other than a fillTick")
        );
        assertApproxEqAbs(
            d.advanced, ref.advanced, DUST, string.concat(name, " took other room under the cap than a fillTick")
        );
        assertLe(
            _absDiff(d.surplusMove, ref.surplusMove),
            DUST,
            string.concat(name, " took other interest from the surplus than a fillTick")
        );
    }

    function _logSplit(uint256 door, uint256 kase, Split memory d) internal pure {
        console2.log(string.concat("SURPLUS|", _caseName(kase), "|", _doorName(door), d.ran ? "" : "|refused"));
        if (!d.ran) return;
        console2.log("SURPLUS|  interest, credit before, room before", d.growth, d.creditBefore, d.roomBefore);
        console2.log("SURPLUS|  from the credit, advanced by the collective", d.consumed, d.advanced);
        console2.log(
            "SURPLUS|  from the surplus (abs, negative), room after",
            _absDiff(d.surplusMove, 0),
            d.surplusMove < 0 ? 1 : 0,
            d.roomAfter
        );
        console2.log(
            "SURPLUS|  ownerless surplus move (abs, negative)",
            _absDiff(d.ownerlessMove, 0),
            d.ownerlessMove < 0 ? 1 : 0
        );
    }

    function _judge(uint256 door, uint256 kase, Split memory d, Split memory ref, DoorCensus memory c, bool strict)
        internal
    {
        _logSplit(door, kase, d);
        if (!d.ran) {
            if (door == DOOR_SWAP) {
                ++c.swapsShortOfTheTick;
                return;
            }
            ++c.refused;
            ++c.refusedIn[kase];
            if (strict) fail(string.concat("the lent exit through ", _doorName(door), " was refused"));
            return;
        }
        ++c.ran;
        _assertTheOrder(d, _doorName(door));
        uint256 regime = _regime(d);
        ++c.reached[door][regime];
        if (c.casesSet && (door != DOOR_SWAP || _gapOf(d.growth, ref.growth) <= DUST)) {
            assertEq(
                regime,
                kase,
                string.concat(_doorName(door), " paid its interest in another case than the one set: ", _caseName(kase))
            );
        }
        _parity(door, d, ref, strict || kase != PAST_BOTH, c);
        if (d.growth > c.largestGrowth) c.largestGrowth = d.growth;
        if (d.surplusMove > 0 && uint256(d.surplusMove) > c.largestFromSurplus) {
            c.largestFromSurplus = uint256(d.surplusMove);
        }
        if (d.ownerlessMove < c.lowestOwnerlessMove) c.lowestOwnerlessMove = d.ownerlessMove;
        if (d.ownerlessMove > c.highestOwnerlessMove) c.highestOwnerlessMove = d.ownerlessMove;
    }

    function _everyDoor(uint256 kase, DoorCensus memory c, bool strict) internal {
        Split[] memory d = new Split[](DOORS);
        for (uint256 door; door < DOORS; ++door) {
            uint256 snap = vm.snapshotState();
            d[door] = _runDoor(door);
            vm.revertToStateAndDelete(snap);
        }
        if (!d[DOOR_HAND_CANCEL].ran) _logLargestHandCancel();
        for (uint256 door; door < DOORS; ++door) {
            _judge(door, kase, d[door], d[DOOR_FILL_TICK], c, strict);
        }
    }

    function _logLargestHandCancel() internal {
        uint256 snap = vm.snapshotState();
        uint256 largest = _handMax(0);
        vm.revertToStateAndDelete(snap);
        console2.log(
            "SURPLUS|  whole hand cancel refused: largest hand cancel, order value", largest, _value(memberIds[0]).value
        );
    }

    function _openEitherToken(Shape memory s, uint256 root) internal returns (bool opened_) {
        console2.log(string.concat("SURPLUS|shape: curve ", vm.toString(s.curve), s.isToken0 ? ", token0" : ", token1"));
        console2.log("SURPLUS|  lendBorrowBps", s.lendBorrowBps);
        if (_openDoors(s)) return true;
        vm.revertToState(root);
        _clearCase();
        s.isToken0 = !s.isToken0;
        console2.log(string.concat("SURPLUS|  played on the other token: ", s.isToken0 ? "token0" : "token1"));
        opened_ = _openDoors(s);
    }

    function _everyCaseOn(Shape memory s, DoorCensus memory c, bool strict) internal {
        uint256 freePointer = FrameMemory.mark();
        uint256 root = vm.snapshotState();
        if (_openEitherToken(s, root)) {
            ++c.shapes;
            uint256 built = vm.snapshotState();
            for (uint256 kase; kase < CASES; ++kase) {
                _setCase(kase);
                _everyDoor(kase, c, strict);
                vm.revertToState(built);
            }
            vm.deleteStateSnapshot(built);
        } else {
            ++c.refusedShapes;
            console2.log("SURPLUS|  the three lent positions of one principal could not be opened");
        }
        vm.revertToStateAndDelete(root);
        FrameMemory.release(freePointer);
        _clearCase();
        collateralLoan = LoanId.wrap(0);
        lentPrincipal = 0;
    }

    function _shapeAt(uint256 i, uint16 lendBorrowBps) internal pure returns (Shape memory s_) {
        s_.curve = i % CurvePresets.every().length;
        s_.lendBorrowBps = lendBorrowBps;
        s_.isToken0 = (i / 2 + i / 10) % 2 == 0;
        s_.borrowed = 20e18;
        s_.wait = 30 days;
    }

    function _freshCensus() internal pure returns (DoorCensus memory c_) {
        c_.lowestOwnerlessMove = type(int256).max;
        c_.highestOwnerlessMove = type(int256).min;
    }

    function _logDoorCensus(DoorCensus memory c) internal pure {
        console2.log("SURPLUS|shapes opened, refused", c.shapes, c.refusedShapes);
        console2.log("SURPLUS|lent exits run, refused", c.ran, c.refused);
        for (uint256 door; door < DOORS; ++door) {
            console2.log(
                string.concat("SURPLUS|", _doorName(door), ": within the credit, within the room, past both"),
                c.reached[door][IN_THE_CREDIT],
                c.reached[door][IN_THE_ROOM],
                c.reached[door][PAST_BOTH]
            );
        }
        console2.log("SURPLUS|splits compared with a fillTick, not comparable", c.compared, c.notComparable);
        console2.log(
            "SURPLUS|largest split gap asserted, past both unasserted (wei)",
            c.largestParityGap,
            c.largestPastBothParityGap
        );
        console2.log("SURPLUS|largest interest, largest taken from the surplus", c.largestGrowth, c.largestFromSurplus);
        console2.log(
            "SURPLUS|lowest ownerless move (abs, negative)",
            _absDiff(c.lowestOwnerlessMove, 0),
            c.lowestOwnerlessMove < 0 ? 1 : 0
        );
        console2.log(
            "SURPLUS|highest ownerless move (abs, negative)",
            _absDiff(c.highestOwnerlessMove, 0),
            c.highestOwnerlessMove < 0 ? 1 : 0
        );
        console2.log("SURPLUS|swaps that could not reach the lent order", c.swapsShortOfTheTick);
    }

    function _assertEveryDoorInEveryCase(DoorCensus memory c, uint256 shapes, bool pastBothRefusable) internal pure {
        assertEq(c.shapes + c.refusedShapes, shapes, "a shape was lost");
        assertEq(
            c.refusedShapes,
            2 * shapes / CurvePresets.every().length,
            "the shapes where no loan opens on either token (curves 8 and 9) moved"
        );
        assertEq(c.refused, c.refusedIn[PAST_BOTH], "a lent exit was refused within the credit or the room");
        if (!pastBothRefusable) assertEq(c.refused, 0, "a lent exit was refused");
        for (uint256 door; door < DOORS; ++door) {
            for (uint256 kase; kase < CASES; ++kase) {
                if (pastBothRefusable && kase == PAST_BOTH && door != DOOR_FILL_TICK) continue;
                if (door == DOOR_SWAP) {
                    assertGt(
                        c.reached[door][kase], 0, string.concat("no swap paid interest in the case: ", _caseName(kase))
                    );
                    continue;
                }
                assertEq(
                    c.reached[door][kase],
                    c.shapes,
                    string.concat(_doorName(door), " missed a curve in the case: ", _caseName(kase))
                );
            }
        }
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSurplusTest is HumanSpecSurplusFixture {
    struct Refill {
        int256 freeBefore;
        uint256 advanced;
        uint256 advanceRecorded;
        uint256 advanceLeft;
        uint256 slices;
        uint256 frontRises;
        uint256 beforeTheFront;
        uint256 beforeTheSurplus;
        uint256 firstCredit;
        int256 largestRoundingStep;
        uint256 phantom;
        int256 shortfall;
    }

    struct Worst {
        uint256 cases;
        uint256 advancedCases;
        uint256 largestAdvance;
        uint256 largestPhantom;
        int256 largestShortfall;
        uint256 largestPhantomAfterRepays;
        uint256 largestPhantomAfterTheExit;
        uint256 largestAdvanceGap;
        uint256 largestAdvanceLeft;
        int256 phantomPastTheRepayRoundings;
        int256 phantomPastTheExitRoundings;
    }

    function test_lentExitInterest_creditThenRoomThenSurplus_sameSplitThroughEveryDoor_threeCases_everyCurve() public {
        DoorCensus memory c = _freshCensus();
        c.casesSet = true;
        for (uint256 i; i < CurvePresets.every().length; ++i) {
            _everyCaseOn(_shapeAt(i, 0), c, true);
        }
        _logDoorCensus(c);
        _assertEveryDoorInEveryCase(c, CurvePresets.every().length, false);
    }

    function test_lentExitInterest_creditThenRoomThenSurplus_everyLendRatio_everyCurve() public {
        DoorCensus memory c = _freshCensus();
        c.casesSet = true;
        uint16[3] memory ratios = [uint16(1), 100, 10_000];
        for (uint256 i; i < 3 * CurvePresets.every().length; ++i) {
            _everyCaseOn(_shapeAt(i, ratios[i % 3]), c, false);
        }
        _logDoorCensus(c);
        console2.log("SURPLUS|lent exits refused past the credit and the room", c.refusedIn[PAST_BOTH]);
        _assertEveryDoorInEveryCase(c, 3 * CurvePresets.every().length, true);
    }

    function testFuzz_lentExitInterest_creditThenRoomThenSurplus_anyCurveRatioAndCase(
        uint256 curve,
        uint256 knobs,
        uint256 borrowed,
        uint256 wait
    ) public {
        uint16[4] memory ratios = [uint16(0), 1, 100, 10_000];
        Shape memory s;
        s.curve = curve % CurvePresets.every().length;
        s.lendBorrowBps = ratios[(knobs >> 1) % 4];
        s.isToken0 = (knobs >> 3) & 1 == 0;
        s.borrowed = bound(borrowed, 6e18, 60e18);
        s.wait = bound(wait, 5 days, 120 days);
        DoorCensus memory c = _freshCensus();
        if (!_openDoors(s)) return;
        uint256 kase = (knobs >> 4) % CASES;
        _setCase(kase);
        _everyDoor(kase, c, false);
        _logDoorCensus(c);
    }

    function _advance() internal view returns (uint256 advance_) {
        advance_ = _views().getSurplusAdvance(sideIs0);
    }

    function _roundingGap() internal view returns (int256 gap_) {
        (int256 ownerless,) = _views().getRoundingSurplus(sideIs0);
        gap_ = ownerless - _creditCover(sideIs0) - int256(_advance());
    }

    function _sliceRepays(Refill memory r) internal {
        for (uint256 k; k < 800 && debts.length != 0; ++k) {
            int256 front = _views().getFrontedYield(sideIs0);
            int256 free = _creditCover(sideIs0);
            if (_credit(sideIs0) != 0) break;
            if (front <= 0 && free + int256(SURPLUS_ROUNDING) >= r.freeBefore) break;
            uint256 amount = _loan(debts[0]).amount;
            int256 gapBefore = _roundingGap();
            if (!_repaySome(debts[0], amount / 400)) break;
            ++r.slices;
            int256 step = _roundingGap() - gapBefore;
            if (step > r.largestRoundingStep) r.largestRoundingStep = step;
            _judgeSlice(r, front, free);
        }
    }

    function _judgeSlice(Refill memory r, int256 front, int256 free) internal view {
        int256 frontAfter = _views().getFrontedYield(sideIs0);
        int256 freeAfter = _creditCover(sideIs0);
        uint256 credit = _credit(sideIs0);
        if (frontAfter > front) ++r.frontRises;
        if (frontAfter > 0 && (freeAfter > free + int256(SURPLUS_ROUNDING) || credit != 0)) ++r.beforeTheFront;
        if (credit != 0 && freeAfter + int256(SURPLUS_ROUNDING) < r.freeBefore) {
            ++r.beforeTheSurplus;
            if (r.firstCredit == 0) r.firstCredit = credit;
        }
    }

    function _refillCase(bool isToken0, uint256 act, Refill memory r) internal {
        Case memory c = _case(2);
        c.isToken0 = isToken0;
        _build(c);
        _fundTo(c.fundingBps);
        r.freeBefore = _creditCover(sideIs0);
        _perform(act, c.seed);
        int256 drop = r.freeBefore - _creditCover(sideIs0);
        if (drop > 0) r.advanced = uint256(drop);
        r.advanceRecorded = _advance();
        _sliceRepays(r);
        _repayEveryDebt();
        r.advanceLeft = _advance();
        r.phantom = _phantom(sideIs0);
        r.shortfall = r.freeBefore - _creditCover(sideIs0);
    }

    function _logRefill(string memory what, Refill memory r) internal pure {
        console2.log(string.concat("REFILL|", what));
        console2.log("REFILL|  interest the surplus paid, repay slices", r.advanced, r.slices);
        console2.log(
            "REFILL|  slices: front rose, refilled before the front, credit before the surplus",
            r.frontRises,
            r.beforeTheFront,
            r.beforeTheSurplus
        );
        console2.log("REFILL|  first credit built while the surplus lacked its advance", r.firstCredit);
        console2.log(
            "REFILL|  advance recorded, advance after every repay, largest rounding of a repay (abs)",
            r.advanceRecorded,
            r.advanceLeft,
            _absDiff(r.largestRoundingStep, 0)
        );
        console2.log(
            "REFILL|  after every repay: phantom credit, surplus shortfall (abs, negative)",
            r.phantom,
            _absDiff(r.shortfall, 0),
            r.shortfall < 0 ? 1 : 0
        );
    }

    function _fold(Worst memory w, Refill memory r) internal pure {
        ++w.cases;
        if (r.advanced > SURPLUS_ROUNDING) ++w.advancedCases;
        if (r.advanced > w.largestAdvance) w.largestAdvance = r.advanced;
        if (r.phantom > w.largestPhantom) w.largestPhantom = r.phantom;
        if (r.shortfall > w.largestShortfall) w.largestShortfall = r.shortfall;
    }

    function _assertRecordedThenRefilled(Refill memory r) internal pure {
        assertGt(r.advanced, SURPLUS_ROUNDING, "regime: the exit at the ceiling paid no interest out of the surplus");
        assertApproxEqAbs(
            r.advanceRecorded, r.advanced, SURPLUS_ROUNDING, "the advance recorded is other than what the surplus paid"
        );
        assertEq(r.advanceLeft, 0, "every repay left a surplus advance");
        assertLe(r.largestRoundingStep, 1, "a repay left more than one wei of rounding outside the surplus's ledger");
        assertLe(
            r.phantom,
            SURPLUS_ROUNDING + r.slices,
            string.concat(
                "after every repay more than each repay's rounding is left as credit: ", vm.toString(r.phantom)
            )
        );
    }

    function test_surplusAdvance_repaysRefillTheFrontThenTheSurplusThenBuildCredit_fillAndHandCancelsBothTokens()
        public
    {
        Worst memory w;
        Refill memory order;
        for (uint256 i; i < 3; ++i) {
            uint256 root = vm.snapshotState();
            Refill memory r;
            _refillCase(i != 1, i == 2 ? ACT_HANDS : ACT_FILL, r);
            _logRefill(
                i == 0
                    ? "token0, fill at the ceiling"
                    : i == 1 ? "token1, fill at the ceiling" : "token0, hand cancels",
                r
            );
            _assertRecordedThenRefilled(r);
            _fold(w, r);
            order.frontRises += r.frontRises;
            order.beforeTheFront += r.beforeTheFront;
            order.beforeTheSurplus += r.beforeTheSurplus;
            if (order.firstCredit == 0) order.firstCredit = r.firstCredit;
            vm.revertToStateAndDelete(root);
            _clearCase();
        }
        assertEq(order.frontRises, 0, "a repay raised the collective liquidity's advance");
        assertEq(
            order.beforeTheFront,
            0,
            "a repay refilled the surplus or built a credit before the collective liquidity's advance was back"
        );
        assertEq(
            order.beforeTheSurplus,
            0,
            string.concat(
                "a repay built a prepaid credit before the surplus had its advance back, first ",
                vm.toString(order.firstCredit)
            )
        );
        assertLe(
            w.largestShortfall,
            int256(SURPLUS_ROUNDING),
            string.concat(
                "after every repay the surplus lacks part of what it advanced: ",
                vm.toString(w.largestShortfall),
                " of ",
                vm.toString(w.largestAdvance)
            )
        );
    }

    function test_surplusAdvance_afterEveryRepay_theSurplusHasItsAdvanceBack_everyCurveTokenAndRatio() public {
        Worst memory w;
        for (uint256 index; index < 80; ++index) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            Case memory c = _case(index);
            _build(c);
            if (memberIds.length != 0) {
                Refill memory r;
                _fundTo(c.fundingBps);
                r.freeBefore = _creditCover(sideIs0);
                _perform(index % 4, c.seed);
                int256 drop = r.freeBefore - _creditCover(sideIs0);
                if (drop > 0) r.advanced = uint256(drop);
                uint256 advanceGap = _gapOf(_advance(), r.advanced);
                if (advanceGap > w.largestAdvanceGap) w.largestAdvanceGap = advanceGap;
                _repayEveryDebt();
                if (_advance() > w.largestAdvanceLeft) w.largestAdvanceLeft = _advance();
                r.phantom = _phantom(sideIs0);
                r.shortfall = r.freeBefore - _creditCover(sideIs0);
                _fold(w, r);
            }
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearCase();
        }
        console2.log("REFILL|cases, cases where the surplus paid interest", w.cases, w.advancedCases);
        console2.log("REFILL|largest interest the surplus paid", w.largestAdvance);
        console2.log("REFILL|largest phantom credit after every repay", w.largestPhantom);
        console2.log("REFILL|largest surplus shortfall after every repay", _absDiff(w.largestShortfall, 0));
        console2.log(
            "REFILL|largest gap between the advance and what the surplus paid, largest advance left",
            w.largestAdvanceGap,
            w.largestAdvanceLeft
        );
        assertGe(w.cases, 72, "too few cases built a shared lent tick");
        assertGt(w.advancedCases, 20, "regime: too few exits at the ceiling paid interest out of the surplus");
        assertLe(w.largestAdvanceGap, SURPLUS_ROUNDING, "an advance recorded other than what the surplus paid");
        assertEq(w.largestAdvanceLeft, 0, "every repay left a surplus advance");
        assertLe(
            w.largestShortfall,
            int256(SURPLUS_ROUNDING),
            string.concat(
                "after every repay the surplus lacks part of what it advanced, up to ", vm.toString(w.largestShortfall)
            )
        );
        assertLe(
            w.largestPhantom,
            SURPLUS_ROUNDING,
            string.concat("after every repay a phantom credit is left, up to ", vm.toString(w.largestPhantom))
        );
    }

    function _phantomBoth() internal view returns (uint256 phantom_) {
        phantom_ = FixedPointMathLib.max(_phantom(true), _phantom(false));
    }

    function _completeExit(Case memory c, uint256 act, Worst memory w) internal {
        Tally memory t;
        _built(c, t);
        if (memberIds.length == 0) return;
        _crowd();
        _fundTo(c.fundingBps);
        int256 freeBefore = _creditCover(sideIs0);
        _perform(act, c.seed);
        int256 drop = freeBefore - _creditCover(sideIs0);
        ++w.cases;
        if (drop > int256(SURPLUS_ROUNDING)) ++w.advancedCases;
        if (drop > 0 && uint256(drop) > w.largestAdvance) w.largestAdvance = uint256(drop);
        uint256 beforeRepays = _phantomBoth();
        uint256 repays = debts.length;
        _repayEveryDebt();
        uint256 afterRepays = _phantomBoth();
        if (afterRepays > w.largestPhantomAfterRepays) w.largestPhantomAfterRepays = afterRepays;
        int256 pastRepays = int256(afterRepays) - int256(beforeRepays + repays);
        if (pastRepays > w.phantomPastTheRepayRoundings) w.phantomPastTheRepayRoundings = pastRepays;
        Receipts memory r = _receipts();
        _windDown(r);
        assertEq(lpOf(address(pair)).balanceOf(lp), 0, "the last LP did not leave");
        assertEq(_openOrders(), 0, "an order did not exit");
        assertEq(_views().getSurplusAdvance(true), 0, "a token0 surplus advance outlived the complete exit");
        assertEq(_views().getSurplusAdvance(false), 0, "a token1 surplus advance outlived the complete exit");
        uint256 afterTheExit = _phantomBoth();
        if (afterTheExit > w.largestPhantomAfterTheExit) w.largestPhantomAfterTheExit = afterTheExit;
        int256 pastExits = int256(afterTheExit) - int256(afterRepays + r.exits);
        if (pastExits > w.phantomPastTheExitRoundings) w.phantomPastTheExitRoundings = pastExits;
        console2.log("PHANTOM|case curve, token0, act", c.curve, c.isToken0 ? 1 : 0, act);
        console2.log("PHANTOM|  phantom after every repay, after the complete exit", afterRepays, afterTheExit);
    }

    function _assertNoPhantom(Worst memory w) internal pure {
        console2.log("PHANTOM|cases, cases where the surplus paid interest", w.cases, w.advancedCases);
        console2.log("PHANTOM|largest interest the surplus paid", w.largestAdvance);
        console2.log(
            "PHANTOM|largest phantom after every repay, after the complete exit",
            w.largestPhantomAfterRepays,
            w.largestPhantomAfterTheExit
        );
        assertLe(
            w.phantomPastTheRepayRoundings,
            0,
            string.concat(
                "the repays left a prepaid credit no interest owed matches past one unit a repay, by ",
                vm.toString(w.phantomPastTheRepayRoundings)
            )
        );
        assertLe(
            w.phantomPastTheExitRoundings,
            0,
            string.concat(
                "the complete exit left a phantom credit past one unit an exit, by ",
                vm.toString(w.phantomPastTheExitRoundings)
            )
        );
    }

    function test_noPhantomCredit_afterACompleteExit_onlyRoundingIsLeft_everyCurveTokenAndRatio() public {
        Worst memory w;
        for (uint256 i; i < MATRIX; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            (Case memory c,) = _matrixCase(i);
            _completeExit(c, (c.curve + i / 10) % 4, w);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clearCase();
        }
        assertGe(w.cases, MATRIX - 2, "too few cases built a shared lent tick");
        assertGt(w.advancedCases, 5, "regime: too few exits at the ceiling paid interest out of the surplus");
        _assertNoPhantom(w);
    }

    function testFuzz_noPhantomCredit_afterACompleteExit_onlyRoundingIsLeft(
        uint256 curve,
        uint256 seed,
        uint256 knobs,
        uint256 fundingBps
    ) public {
        Case memory c;
        c.curve = curve % CurvePresets.every().length;
        c.lendBorrowBps = _rate(knobs >> 1);
        c.isToken0 = (knobs >> 3) & 1 == 0;
        c.members = 1 + (knobs >> 4) % 4;
        c.seed = seed;
        c.withNonLent = (knobs >> 6) & 1 == 0;
        c.pastBudget = (knobs >> 7) & 1 == 1;
        c.fundingBps = bound(fundingBps, 500, 9500);
        Worst memory w;
        _completeExit(c, (knobs >> 8) % 4, w);
        _assertNoPhantom(w);
    }

    function test_noPhantomCredit_fortySevenLoansRepaidThenACompleteExit_onlyOneUnitARepayAndAnExit() public {
        testFuzz_noPhantomCredit_afterACompleteExit_onlyRoundingIsLeft(
            2_695_994_666_715_063_979_466_701_530_316_359_120_291_627_415_523_753_508_029_295_809_970_177,
            3_138_550_867_693_340_381_917_894_711_603_833_208_051_177_722_232_017_431_446,
            43_847_793_206_462_461_008_181_387_471_740_328_091_648_121_497_055_078_074_669_478_266_832_584_314_758,
            0
        );
        assertEq(debts.length, 47, "the pinned case no longer opens forty-seven loans");
        assertEq(_phantomBoth(), 35, "the phantom credit the complete exit leaves moved");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSurplusParkedTest is HumanSpecLentExitsFixture {
    uint256 internal constant SURPLUS_ROUNDING = 32;

    struct Twin {
        uint256 advanced;
        uint256 reserveWithout;
        uint256 reserveWith;
        uint256 basisWithout;
        uint256 basisWith;
        int256 freeWithout;
        int256 freeWith;
        bool settledWithout;
        bool settledWith;
    }

    struct Parked {
        uint256 shapes;
        uint256 advancedShapes;
        uint256 largestAdvance;
        uint256 largestLpGap;
        int256 largestSurplusLoss;
        uint256 largestPhantom;
        uint256 repaid;
    }

    struct Across {
        uint256 senior;
        uint256 advance;
        int256 free;
        int256 ownerless;
    }

    struct Default {
        bool filled;
        bool settled;
        Across pre;
        Across post;
    }

    struct ShareLessRun {
        Default stays;
        Default left;
        Twin twin;
    }

    struct ShareLess {
        uint256 shapes;
        uint256 advancedShapes;
        uint256 largestAdvance;
        uint256 largestSeniorLeft;
        uint256 largestReturnedWithNoSenior;
        uint256 largestOwnerlessGapWithNoSenior;
        uint256 largestReturnGapWithASenior;
        uint256 largestOwnerlessMoveWithASenior;
        uint256 largestTwinSurplusGap;
        uint256 largestLpSparedGap;
    }

    function _gapOf(uint256 a, uint256 b) internal pure returns (uint256 gap_) {
        gap_ = a > b ? a - b : b - a;
    }

    function _signedGapOf(int256 a, int256 b) internal pure returns (uint256 gap_) {
        gap_ = a > b ? uint256(a - b) : uint256(b - a);
    }

    function _phantomOnTheSide() internal view returns (uint256 phantom_) {
        (int256 ownerless,) = _p().getRoundingSurplus(side);
        int256 gap = ownerless - _creditCover(side);
        if (gap > 0) phantom_ = uint256(gap);
    }

    function _grownAndParked(Shape memory s) internal returns (bool ok_, Doors memory d_) {
        (ok_, d_) = _parkedOpen(s);
        if (!ok_) return (false, d_);
        d_.v = _value(d_.id);
        if (d_.v.value <= d_.v.principal) {
            why = "the lent order did not grow";
            return (false, d_);
        }
        _donateGrowth(d_);
        _covered("a gift that covers the order's interest, a liquidation waiting");
    }

    function _fillWhileParked(Doors memory d) internal returns (bool filled_, uint256 advanced_) {
        int256 freeBefore = _creditCover(side);
        uint256 advanceBefore = _p().getSurplusAdvance(side);
        filled_ = _fillBytes(d.tick).length == 64;
        if (!filled_) return (false, 0);
        _covered("after the fill while a liquidation waits");
        int256 drop = freeBefore - _creditCover(side);
        if (drop > 0) advanced_ = uint256(drop);
        assertApproxEqAbs(
            _p().getSurplusAdvance(side) - advanceBefore,
            advanced_,
            SURPLUS_ROUNDING,
            "while a liquidation waits, the fill recorded an advance other than what the surplus paid"
        );
    }

    function _assertNoAdvanceLeft(string memory after_) internal view {
        assertEq(_p().getSurplusAdvance(side), 0, string.concat("a surplus advance was left after ", after_));
    }

    function _settleTheWaitingLiquidation() internal returns (bool settled_) {
        for (uint256 amount = 4 * _reserve(side); amount > _unit(side); amount /= 2) {
            _tokenOut(side).mint(taker, amount);
            vm.startPrank(taker);
            _tokenOut(side).approve(address(pair), type(uint256).max);
            try pair.swap(
                SwapParams({ amountIn: uint128(amount), amountOut: 0, isToken0Out: !side, to: taker, callBackData: "" })
            ) {
                settled_ = true;
            } catch { }
            vm.stopPrank();
            if (settled_) break;
        }
        for (uint256 k; k < 8; ++k) {
            LiquidationResult memory r = pair.liquidate(type(uint256).max);
            if ((side ? r.liquidatedTicks0 : r.liquidatedTicks1) == 0) break;
        }
        pair.stabilize();
        settled_ = settled_ && _borrowed(side) == 0;
        _covered("after the waiting liquidation settled");
    }

    function _juniorAndSurplus(Twin memory t, bool withTheExit) internal view {
        (uint256 r0, uint256 r1) = _p().getReserves();
        (uint256 b0, uint256 b1) = _p().getMintBasis();
        (uint256 reserve, uint256 basis) = side ? (r0, b0) : (r1, b1);
        int256 free = _creditCover(side);
        if (withTheExit) (t.reserveWith, t.basisWith, t.freeWith) = (reserve, basis, free);
        else (t.reserveWithout, t.basisWithout, t.freeWithout) = (reserve, basis, free);
    }

    function _foldTwin(Twin memory t, Parked memory p) internal pure {
        console2.log(
            "DEFAULT|  interest the surplus paid, settled without, with",
            t.advanced,
            t.settledWithout ? 1 : 0,
            t.settledWith ? 1 : 0
        );
        console2.log("DEFAULT|  LP reserve without, with the exit", t.reserveWithout, t.reserveWith);
        console2.log("DEFAULT|  LP basis without, with the exit", t.basisWithout, t.basisWith);
        console2.log(
            "DEFAULT|  surplus without, with the exit",
            t.freeWithout > 0 ? uint256(t.freeWithout) : 0,
            t.freeWith > 0 ? uint256(t.freeWith) : 0
        );
        if (!t.settledWithout || !t.settledWith) return;
        ++p.shapes;
        if (t.advanced > SURPLUS_ROUNDING) ++p.advancedShapes;
        if (t.advanced > p.largestAdvance) p.largestAdvance = t.advanced;
        uint256 lpGap =
            FixedPointMathLib.max(_gapOf(t.reserveWith, t.reserveWithout), _gapOf(t.basisWith, t.basisWithout));
        if (lpGap > p.largestLpGap) p.largestLpGap = lpGap;
        if (t.freeWithout - t.freeWith > p.largestSurplusLoss) p.largestSurplusLoss = t.freeWithout - t.freeWith;
    }

    function _defaultScenario(Shape memory s, Parked memory p) internal returns (bool exercised_) {
        (bool ok, Doors memory d) = _grownAndParked(s);
        if (!ok) return false;
        Twin memory t;
        uint256 root = vm.snapshotState();
        t.settledWithout = _settleTheWaitingLiquidation();
        _juniorAndSurplus(t, false);
        vm.revertToState(root);
        bool filled;
        (filled, t.advanced) = _fillWhileParked(d);
        if (filled) {
            t.settledWith = _settleTheWaitingLiquidation();
            if (t.settledWith) _assertNoAdvanceLeft("the default of the loan it was paid against");
            _juniorAndSurplus(t, true);
        }
        vm.revertToStateAndDelete(root);
        if (!filled) {
            why = "the fill while the liquidation waits was refused";
            return false;
        }
        _foldTwin(t, p);
        exercised_ = true;
    }

    function _everyParkedShape(
        function(Shape memory, Parked memory) internal returns (bool) scenario,
        string memory name
    ) internal returns (Parked memory p_) {
        for (uint256 i; i < 2 * CURVES; ++i) {
            side = i < CURVES;
            Shape memory s = _loopShape(i % CURVES);
            uint256 snap = vm.snapshotState();
            why = "";
            bool ok = scenario(s, p_);
            string memory reason = why;
            vm.revertToStateAndDelete(snap);
            console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", name, "|", _tag(s), "|", reason));
        }
        side = true;
    }

    function test_surplusAdvance_aDefaultWhileItsLiquidationWaited_theLpsBearIt_andTheSurplusGetsItsAdvanceBack_everyCurve()
        public
    {
        Parked memory p = _everyParkedShape(_defaultScenario, "default after a parked fill");
        console2.log("DEFAULT|shapes, shapes where the surplus paid interest", p.shapes, p.advancedShapes);
        console2.log("DEFAULT|largest interest the surplus paid", p.largestAdvance);
        console2.log("DEFAULT|largest LP gap against the default without the exit", p.largestLpGap);
        console2.log(
            "DEFAULT|largest surplus loss against the default without the exit",
            p.largestSurplusLoss > 0 ? uint256(p.largestSurplusLoss) : 0
        );
        assertGe(p.shapes, 6, "too few shapes settled a waiting liquidation after a parked fill");
        assertGe(p.advancedShapes, 6, "regime: too few parked fills paid interest out of the surplus");
        assertLe(
            p.largestLpGap,
            SURPLUS_ROUNDING,
            string.concat(
                "the LPs bore other than the dead interest because the surplus had paid it, by up to ",
                vm.toString(p.largestLpGap)
            )
        );
        assertLe(
            p.largestSurplusLoss,
            int256(SURPLUS_ROUNDING),
            string.concat(
                "the default left the surplus without the interest it had paid, up to ",
                vm.toString(p.largestSurplusLoss)
            )
        );
    }

    function _seniorShares() internal view returns (uint256 senior_) {
        Ledger memory l = side ? pair.ledger0() : pair.ledger1();
        senior_ = FixedPointMathLib.zeroFloorSub(l.totalSupplyShares, l.reserveShares);
    }

    function _across() internal view returns (Across memory a_) {
        a_.senior = _seniorShares();
        a_.advance = _p().getSurplusAdvance(side);
        a_.free = _creditCover(side);
        (a_.ownerless,) = _p().getRoundingSurplus(side);
    }

    function _supplierLeaves() internal returns (bool left_) {
        (, uint128 shares,) = _p().getSupplyPosition(theLender, side);
        vm.prank(theLender);
        try pair.unlendShares(side, shares, theLender) {
            left_ = true;
        } catch (bytes memory err) {
            why = string.concat("the supplier's whole unlend was refused with ", vm.toString(bytes32(bytes4(err))));
        }
        if (left_) _covered("after the supplier left");
    }

    function _exitThenDefault(Doors memory d, Default memory r) internal {
        (r.filled,) = _fillWhileParked(d);
        if (!r.filled) return;
        r.pre = _across();
        r.settled = _settleTheWaitingLiquidation();
        r.post = _across();
        if (r.settled) _assertNoAdvanceLeft("the default of the loan it was paid against");
    }

    function _shareLessScenario(Shape memory s, ShareLess memory p) internal returns (bool exercised_) {
        (bool ok, Doors memory d) = _grownAndParked(s);
        if (!ok) return false;
        _donateGrowth(d);
        ShareLessRun memory run;
        uint256 root = vm.snapshotState();
        _exitThenDefault(d, run.stays);
        vm.revertToState(root);
        bool left = _supplierLeaves();
        if (left) {
            uint256 supplierGone = vm.snapshotState();
            run.twin.settledWithout = _settleTheWaitingLiquidation();
            _juniorAndSurplus(run.twin, false);
            vm.revertToStateAndDelete(supplierGone);
            _exitThenDefault(d, run.left);
            run.twin.settledWith = run.left.settled;
            _juniorAndSurplus(run.twin, true);
        }
        vm.revertToStateAndDelete(root);
        if (!left) return false;
        if (!run.stays.filled || !run.left.filled) {
            why = "the fill while the liquidation waits was refused";
            return false;
        }
        _logShareLess(run);
        _foldShareLess(run, p);
        exercised_ = true;
    }

    function _logShareLess(ShareLessRun memory run) internal pure {
        (Default memory st, Default memory lf) = (run.stays, run.left);
        console2.log(
            "SHARELESS|  a supplier stays: senior shares, advance before the default", st.pre.senior, st.pre.advance
        );
        console2.log(
            string.concat(
                "SHARELESS|  a supplier stays: free surplus move ",
                vm.toString(st.post.free - st.pre.free),
                ", ownerless surplus move ",
                vm.toString(st.post.ownerless - st.pre.ownerless)
            )
        );
        console2.log(
            "SHARELESS|  no senior left: senior shares, advance before the default", lf.pre.senior, lf.pre.advance
        );
        console2.log(
            string.concat(
                "SHARELESS|  no senior left: free surplus move ",
                vm.toString(lf.post.free - lf.pre.free),
                ", ownerless surplus move ",
                vm.toString(lf.post.ownerless - lf.pre.ownerless)
            )
        );
        console2.log(
            "SHARELESS|  no supplier: LP reserve after the default, the last lender stays, leaves",
            run.twin.reserveWithout,
            run.twin.reserveWith
        );
        console2.log(
            "SHARELESS|  no supplier: LP basis after the default, the last lender stays, leaves",
            run.twin.basisWithout,
            run.twin.basisWith
        );
        console2.log(
            string.concat(
                "SHARELESS|  no supplier: free surplus after the default, the last lender stays ",
                vm.toString(run.twin.freeWithout),
                ", leaves ",
                vm.toString(run.twin.freeWith)
            )
        );
    }

    function _foldShareLess(ShareLessRun memory run, ShareLess memory p) internal pure {
        (Default memory st, Default memory lf) = (run.stays, run.left);
        if (!st.settled || !lf.settled || !run.twin.settledWithout) return;
        ++p.shapes;
        uint256 advance = lf.pre.advance;
        if (advance > SURPLUS_ROUNDING) ++p.advancedShapes;
        p.largestAdvance = FixedPointMathLib.max(p.largestAdvance, advance);
        p.largestSeniorLeft = FixedPointMathLib.max(p.largestSeniorLeft, lf.pre.senior);
        if (lf.post.free > lf.pre.free) {
            p.largestReturnedWithNoSenior =
                FixedPointMathLib.max(p.largestReturnedWithNoSenior, uint256(lf.post.free - lf.pre.free));
        }
        p.largestOwnerlessGapWithNoSenior = FixedPointMathLib.max(
            p.largestOwnerlessGapWithNoSenior, _signedGapOf(lf.pre.ownerless - lf.post.ownerless, int256(advance))
        );
        p.largestReturnGapWithASenior = FixedPointMathLib.max(
            p.largestReturnGapWithASenior, _signedGapOf(st.post.free - st.pre.free, int256(st.pre.advance))
        );
        p.largestOwnerlessMoveWithASenior = FixedPointMathLib.max(
            p.largestOwnerlessMoveWithASenior, _signedGapOf(st.post.ownerless, st.pre.ownerless)
        );
        p.largestTwinSurplusGap = FixedPointMathLib.max(
            p.largestTwinSurplusGap, _signedGapOf(run.twin.freeWithout - run.twin.freeWith, int256(advance))
        );
        p.largestLpSparedGap = FixedPointMathLib.max(
            p.largestLpSparedGap,
            _signedGapOf(int256(run.twin.reserveWith) - int256(run.twin.reserveWithout), int256(advance))
        );
    }

    function test_surplusAdvance_aDefaultWithNoSeniorShareLeft_theSurplusBearsTheAbandonedAdvance_everyCurve() public {
        ShareLess memory p;
        for (uint256 i; i < 2 * CURVES; ++i) {
            side = i < CURVES;
            Shape memory s = _loopShape(i % CURVES);
            uint256 snap = vm.snapshotState();
            why = "";
            bool ok = _shareLessScenario(s, p);
            string memory reason = why;
            vm.revertToStateAndDelete(snap);
            console2.log(
                string.concat(
                    ok ? "EXERCISED|" : "SKIPPED|", "default with no senior share left|", _tag(s), "|", reason
                )
            );
        }
        side = true;
        console2.log("SHARELESS|shapes, shapes where the surplus paid interest", p.shapes, p.advancedShapes);
        console2.log(
            "SHARELESS|largest advance standing at a share-less default, largest senior shares left",
            p.largestAdvance,
            p.largestSeniorLeft
        );
        console2.log(
            "SHARELESS|no senior left: largest cash the default returned to the free surplus",
            p.largestReturnedWithNoSenior
        );
        console2.log(
            "SHARELESS|no senior left: largest gap between the ownerless surplus drop and the advance",
            p.largestOwnerlessGapWithNoSenior
        );
        console2.log(
            "SHARELESS|a supplier stays: largest gap between the cash returned and the advance",
            p.largestReturnGapWithASenior
        );
        console2.log("SHARELESS|a supplier stays: largest ownerless surplus move", p.largestOwnerlessMoveWithASenior);
        console2.log(
            "SHARELESS|largest gap between the surplus lost against the twin and the advance", p.largestTwinSurplusGap
        );
        console2.log(
            "SHARELESS|largest gap between the LP reserve spared against the twin and the advance", p.largestLpSparedGap
        );
        assertGe(p.shapes, 6, "too few shapes settled a default with no senior share left");
        assertGe(p.advancedShapes, 6, "regime: too few share-less defaults with an advance standing");
        assertEq(p.largestSeniorLeft, 0, "regime: a senior share was left at the default");
        assertLe(
            p.largestReturnGapWithASenior,
            SURPLUS_ROUNDING,
            "with a supplier left, the default did not return the advance to the surplus"
        );
        assertLe(
            p.largestOwnerlessMoveWithASenior,
            SURPLUS_ROUNDING,
            "with a supplier left, the default moved the ownerless surplus"
        );
        assertLe(
            p.largestReturnedWithNoSenior,
            SURPLUS_ROUNDING,
            "with no senior share left, the default returned cash to the surplus"
        );
        assertLe(
            p.largestOwnerlessGapWithNoSenior,
            SURPLUS_ROUNDING,
            "with no senior share left, the ownerless surplus fell by other than the abandoned advance"
        );
        assertLe(
            p.largestTwinSurplusGap,
            SURPLUS_ROUNDING,
            "against the last lender staying, the surplus lost other than the abandoned advance"
        );
        assertLe(
            p.largestLpSparedGap,
            SURPLUS_ROUNDING,
            "against the last lender staying, the LPs were spared other than the abandoned advance"
        );
    }

    function _repayTheWaitingLoan() internal returns (bool repaid_) {
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            bytes memory batch = LoanBook.batchOf(address(pair), theBorrowerLoans[i]);
            LoanInfo memory loan = _p().getLoan(batch, theBorrowerLoans[i]);
            if (loan.owner != theBorrower || loan.amount == 0) continue;
            RepayParams memory params;
            params.loanId = theBorrowerLoans[i];
            params.amount = loan.amount;
            params.deadline = uint40(vm.getBlockTimestamp() + 1);
            vm.prank(theBorrower);
            try pair.repay(params, batch) returns (bool, uint256, bytes memory kept) {
                LoanBook.keep(LoanBook.BOOK, address(pair), kept);
                repaid_ = true;
            } catch (bytes memory err) {
                console2.log("PARKED|  the repay was refused with", vm.toString(bytes32(bytes4(err))));
            }
        }
    }

    function _refillScenario(Shape memory s, Parked memory p) internal returns (bool exercised_) {
        (bool ok, Doors memory d) = _grownAndParked(s);
        if (!ok) return false;
        int256 freeBefore = _creditCover(side);
        (bool filled, uint256 advanced) = _fillWhileParked(d);
        if (!filled) {
            why = "the fill while the liquidation waits was refused";
            return false;
        }
        if (!_repayTheWaitingLoan()) {
            why = "the waiting loan could not be repaid";
            return false;
        }
        _covered("after the waiting loan was repaid");
        _assertNoAdvanceLeft("the repay of the loan it was paid against");
        ++p.shapes;
        if (advanced > SURPLUS_ROUNDING) ++p.advancedShapes;
        if (advanced > p.largestAdvance) p.largestAdvance = advanced;
        int256 loss = freeBefore - _creditCover(side);
        uint256 phantom = _phantomOnTheSide();
        console2.log("PARKED|  interest the surplus paid, phantom after the repay", advanced, phantom);
        console2.log("PARKED|  surplus loss after the repay", loss > 0 ? uint256(loss) : 0);
        if (loss > p.largestSurplusLoss) p.largestSurplusLoss = loss;
        if (phantom > p.largestPhantom) p.largestPhantom = phantom;
        exercised_ = true;
    }

    function test_surplusAdvance_whileALiquidationIsSkipped_theRepayGivesTheSurplusItsAdvanceBack_everyCurve() public {
        Parked memory p = _everyParkedShape(_refillScenario, "repay after a parked fill");
        console2.log("PARKED|shapes, shapes where the surplus paid interest", p.shapes, p.advancedShapes);
        console2.log("PARKED|largest interest the surplus paid", p.largestAdvance);
        console2.log(
            "PARKED|largest surplus loss, largest phantom after the repay",
            p.largestSurplusLoss > 0 ? uint256(p.largestSurplusLoss) : 0,
            p.largestPhantom
        );
        assertGe(p.shapes, 6, "too few shapes repaid the waiting loan after a parked fill");
        assertGe(p.advancedShapes, 6, "regime: too few parked fills paid interest out of the surplus");
        assertLe(
            p.largestSurplusLoss,
            int256(SURPLUS_ROUNDING),
            string.concat(
                "on a side where a liquidation waits, the repay left the surplus without its advance, up to ",
                vm.toString(p.largestSurplusLoss)
            )
        );
        assertLe(
            p.largestPhantom,
            SURPLUS_ROUNDING,
            string.concat(
                "on a side where a liquidation waits, the repay built a phantom credit, up to ",
                vm.toString(p.largestPhantom)
            )
        );
    }
}

