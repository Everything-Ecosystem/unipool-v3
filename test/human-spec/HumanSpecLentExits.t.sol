// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    OrderCancelledData,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { IUniPoolSupplyToken } from "../../src/interfaces/IUniPoolSupplyToken.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { Ledger, UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { HumanSpecLendFixture } from "./HumanSpecLend.t.sol";

abstract contract HumanSpecLentExitsFixture is HumanSpecLendFixture {
    using FixedPointMathLib for uint256;

    struct Shared {
        int24 tick;
        uint256 aliceId;
        uint256 bobId;
        uint256 carolId;
        OrderValue alice;
        OrderValue bob;
        uint256 carolValue;
        uint256 res;
        uint256 minimum;
    }

    struct Exit {
        bool ok;
        uint256 paid;
        uint256 principal;
        uint256 growth;
        uint256 fronted;
        int256 frontDelta;
    }

    struct Sequence {
        uint256 roomBefore;
        uint256 aliceAlone;
        uint256 bobAlone;
        Exit alice;
        uint256 roomAfterAlice;
        uint256 bobAfter;
        uint256 bobRest;
        Exit bob;
        uint256 bobFirst;
        uint256 aliceAfterBob;
        uint256 fillAlice;
        uint256 fillBob;
        uint256 fillOut;
        uint256 carolFilled;
        uint256 carolHand;
        uint256 fillAliceRest;
        uint256 fillBobRest;
        uint256 debtRise;
        uint256 headroomAfterAlice;
    }

    struct TwoTicks {
        int24 near;
        int24 far;
        uint256 aliceId;
        uint256 bobId;
        OrderValue alice;
        OrderValue bob;
        uint256 nearAlone;
        uint256 farAlone;
        uint256 farAfterNear;
        uint256 swapNear;
        uint256 swapFar;
    }

    struct Wall {
        int24 tick;
        uint256 id;
        OrderValue v;
        uint256 headroom;
        uint256 out;
        uint256 custody;
        int256 surplusMove;
        int256 frontRise;
        uint256 posFrontRise;
        bool whole;
    }

    struct Doors {
        int24 tick;
        uint256 id;
        OrderValue v;
        uint256 quoted;
        uint256 filled;
        uint256 cancelled;
        uint256 lenderValue;
        uint256 lenderMax;
        uint256 unlent;
    }

    struct Empty {
        int24 tick;
        uint256 id;
        uint256 size;
        uint128 swapIn;
        uint256 reserve0;
        uint256 reserve1;
        bool fillRefused;
        bool swapRefused;
        uint8 status;
        uint8 strandedStatus;
    }

    struct OneExit {
        int24 tick;
        uint256 aId;
        uint256 bId;
        OrderValue a;
        OrderValue b;
        uint256 unit;
    }

    struct OneExitRun {
        uint256 unit;
        uint256 fill;
        uint256 aThenB;
        uint256 bRest;
        uint256 byHand;
    }

    struct Tally {
        uint256 shapes;
        uint256 exercised;
        uint256 fillRefusals;
        uint256 swapRefusals;
        uint256 grown;
        uint256 whole;
        uint256 dust;
    }

    uint128 internal constant FILL_ALL = 1e30;
    uint256 internal constant DUST = 64;
    uint256 internal constant ONE_EXIT_PRECISION = 1e13;
    uint256 internal constant DAVE_KEY = 0xDA7E;
    uint256 internal constant CREDIT_SEED = 2_575_866_024_833_094_562_421_673_199_717_437;
    uint256 internal constant ROUNDING_SEED =
        12_259_964_326_927_121_757_231_745_643_404_139_069_506_313_684_091_244_433;
    uint256 internal constant GATE_RATIO_WAD = 3e13;
    address internal constant DAVE_WALLET = address(0xDA7E0);

    address internal alice = address(0xA71CE);
    bool internal side = true;
    uint16 internal lendRatio = 9000;
    bool internal staggered;
    bool internal costlyGenesis;
    uint24 internal tierOverride;

    function _dave() internal pure returns (address dave_) {
        dave_ = vm.addr(DAVE_KEY);
    }

    function _ratioAt(uint256 i) internal pure returns (uint16 bps_) {
        uint16[4] memory ratios = [uint16(1), 100, 9000, 10_000];
        bps_ = ratios[i % 4];
    }

    function _receivable(bool isT0) internal view returns (uint256 receivable_) {
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        receivable_ = SupplyIndex._supplierUnpaidInterest(
            l.scaledBorrow, l.interestMultiplier, l.totalBorrowed, l.unrealizedInterestCut, l.interestCutFraction
        );
    }

    function _fronted(bool isT0) internal view returns (uint256 fronted_) {
        int128 f = _p().getFrontedYield(isT0);
        if (f > 0) fronted_ = uint256(uint128(f));
    }

    function _covered(string memory where) internal {
        _check(where);
        assertLe(
            _fronted(true),
            _receivable(true),
            string.concat("token0: the interest fronted to lenders tops what the borrowers still owe them @", where)
        );
        assertLe(
            _fronted(false),
            _receivable(false),
            string.concat("token1: the interest fronted to lenders tops what the borrowers still owe them @", where)
        );
        assertGe(
            _X(true), int256(_credit(true)), string.concat("token0: the prepaid interest credit is uncovered @", where)
        );
        assertGe(
            _X(false),
            int256(_credit(false)),
            string.concat("token1: the prepaid interest credit is uncovered @", where)
        );
    }

    function _assertWithinCeiling(string memory where) internal view {
        assertGe(_cap(side), _debt(side), string.concat("the side ends past its ceiling @", where));
    }

    function _value(uint256 id) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(_p(), id);
    }

    function _placeAs(address who, uint256 size, int24 tick, bool lent) internal returns (bool ok_, uint256 id_) {
        vm.startPrank(who);
        try pair.placeOrder(side, tick, uint128(size), lent, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            (ok_, id_) = (true, id);
        } catch { }
        vm.stopPrank();
    }

    function _lentTickIndex(uint256 from, uint256 need) internal view returns (bool found_, uint256 i_) {
        for (i_ = from; i_ < 40; ++i_) {
            if (_availableLentOrder(_orderTick(side, i_), side) >= need) return (true, i_);
        }
    }

    function _fillAs(int24 tick, uint128 amountIn) internal returns (bool ok_, uint256 out_, bytes4 err_) {
        _tokenIn(side).mint(taker, amountIn);
        vm.startPrank(taker);
        _tokenIn(side).approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: side, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128
        ) {
            (ok_, out_) = (true, out);
        } catch (bytes memory reason) {
            if (reason.length >= 4) err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _swapAs(uint128 amountIn) internal returns (bool ok_, uint256 out_, bytes4 err_) {
        _tokenIn(side).mint(taker, amountIn);
        uint256 before = _tokenOut(side).balanceOf(taker);
        vm.startPrank(taker);
        _tokenIn(side).approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: side, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch (bytes memory reason) {
            if (reason.length >= 4) err_ = bytes4(reason);
        }
        vm.stopPrank();
        out_ = _tokenOut(side).balanceOf(taker) - before;
    }

    function _quotedUse(int24 tick) internal view returns (bool ok_, uint256 out_, uint256 used_) {
        try _p().quoteFillTick(side, tick, FILL_ALL) returns (uint128 out, uint128 used) {
            (ok_, out_, used_) = (true, out, used);
        } catch { }
    }

    function _exit(address who, uint256 id, uint256 amount) internal returns (Exit memory e_) {
        uint256 value = _value(id).value;
        int256 frontBefore = _p().getFrontedYield(side);
        vm.recordLogs();
        (e_.ok, e_.paid,) = _cancel(who, id, amount >= value ? 0 : amount, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        e_.frontDelta = int256(_p().getFrontedYield(side)) - frontBefore;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderCancelled.selector) continue;
            OrderCancelledData memory d = abi.decode(logs[i].data, (OrderCancelledData));
            (e_.principal, e_.growth, e_.fronted) = (d.principalReturned, d.yieldPaid, d.fronted);
        }
    }

    function _handMax(address who, uint256 id, uint256 res) internal returns (uint256 max_) {
        uint256 value = _value(id).value;
        if (value == 0) return 0;
        uint256 snap = vm.snapshotState();
        (bool whole,,) = _cancel(who, id, 0, true);
        vm.revertToState(snap);
        if (whole) {
            vm.deleteStateSnapshot(snap);
            return value;
        }
        uint256 hi = value;
        while (hi - max_ > res) {
            uint256 mid = max_ + (hi - max_) / 2;
            (bool ok,,) = _cancel(who, id, mid, true);
            vm.revertToState(snap);
            if (ok) max_ = mid;
            else hi = mid;
        }
        vm.deleteStateSnapshot(snap);
    }

    function _repayTheBorrower() internal {
        for (uint256 i; i < theBorrowerLoans.length; ++i) {
            LoanInfo memory loan = LoanBook.getLoan(_p(), theBorrowerLoans[i]);
            if (loan.owner != theBorrower || loan.amount == 0) continue;
            vm.startPrank(theBorrower);
            LoanBook.repay(
                _p(),
                RepayParams({
                    loanId: theBorrowerLoans[i],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
            vm.stopPrank();
        }
    }

    function _headroom() internal view returns (uint256 headroom_) {
        headroom_ = _cap(side).zeroFloorSub(_debt(side));
    }

    function _setHeadroom(uint256 target) internal returns (bool ok_) {
        for (uint256 i; i < 4; ++i) {
            uint256 h = _headroom();
            if (h == target) return true;
            if (h < target) return false;
            _borrowUpTo(side, _borrowed(side) + h - target);
        }
        ok_ = _headroom() == target;
    }

    function _unlendOneShare() internal returns (bool ok_, bytes4 err_) {
        uint256 snap = vm.snapshotState();
        vm.prank(theLender);
        try pair.unlendShares(side, 1, theLender) {
            ok_ = true;
        } catch (bytes memory reason) {
            if (reason.length >= 4) err_ = bytes4(reason);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _orderBalance() internal view returns (uint256 balance_) {
        (balance_,,,,,) = _p().getSideLedger(side);
    }

    function _sideName() internal view returns (string memory name_) {
        name_ = side ? "token0" : "token1";
    }

    function _tag(Shape memory s) internal view returns (string memory tag_) {
        tag_ = string.concat(_shapeName(s), ", ", _sideName(), ", lend ratio ", vm.toString(uint256(lendRatio)));
    }

    function _sharedOpen(Shape memory s) internal returns (bool ok_, Shared memory sh_) {
        _openSeasoned(s);
        _widen();
        factory.setLendBorrowBps(lendRatio, _pairList());
        _setLendFactor(side, 100_000);
        _fund(alice);
        uint256 size = _reserve(side) / 400;
        sh_.minimum = _minAmount(side);
        (bool found, uint256 i) = _lentTickIndex(2, 3 * size);
        if (!found) {
            why = "no tick admits the two lent orders";
            return (false, sh_);
        }
        sh_.tick = _orderTick(side, i);
        bool a;
        bool b;
        bool c;
        (a, sh_.aliceId) = _placeAs(alice, size, sh_.tick, true);
        if (staggered) {
            _borrowUpTo(side, _cap(side) * 7 / 10);
            _nextBlock(30 days);
            pair.updateState();
        }
        (b, sh_.bobId) = _placeAs(bob, size, sh_.tick, true);
        (c, sh_.carolId) = _placeAs(carol, size, sh_.tick, false);
        if (!a || !b || !c) {
            why = "the orders could not be placed";
            return (false, sh_);
        }
        _borrowUpTo(side, _cap(side) * 7 / 10);
        if (_borrowed(side) * 2 < _cap(side)) {
            why = "less than half of the borrowable could be borrowed";
            return (false, sh_);
        }
        _nextBlock(20 days);
        pair.updateState();
        ok_ = _readShared(sh_);
    }

    function _readShared(Shared memory sh) internal returns (bool ok_) {
        sh.alice = _value(sh.aliceId);
        sh.bob = _value(sh.bobId);
        sh.carolValue = _value(sh.carolId).value;
        if (sh.alice.value <= sh.alice.principal || sh.bob.value <= sh.bob.principal) {
            why = "the lent orders did not grow";
            return false;
        }
        sh.res = 1;
        _covered("two lent orders grown on one tick");
        ok_ = true;
    }

    function _need(OrderValue memory a, OrderValue memory b) internal view returns (uint256 need_) {
        uint256 growth = a.value - a.principal + b.value - b.principal;
        need_ = (a.principal + b.principal) * _p().getLendBorrowBps() / BPS + growth;
    }

    function _tighten(OrderValue memory a, OrderValue memory b, uint256 keepBps) internal returns (bool ok_) {
        ok_ = _setHeadroom(_need(a, b) * keepBps / BPS);
        if (!ok_) why = "the room under the ceiling could not be set";
    }

    function _aliceThenBob(Shared memory sh, Sequence memory q) internal {
        if (q.aliceAlone == 0) return;
        uint256 debt = _debt(side);
        q.alice = _exit(alice, sh.aliceId, q.aliceAlone);
        assertTrue(q.alice.ok, "Alice's exit lands");
        q.debtRise = _debt(side) - debt;
        q.headroomAfterAlice = _headroom();
        _covered("after Alice's exit");
        _assertWithinCeiling("after Alice's exit");
        q.roomAfterAlice = _p().getLentExitCapacity(side);
        uint256 asked = _handMax(bob, sh.bobId, sh.res);
        if (asked != 0) {
            Exit memory b = _exit(bob, sh.bobId, asked);
            assertTrue(b.ok, "Bob's largest exit after Alice lands");
            q.bobAfter = b.paid;
            _covered("after Bob's exit");
            _assertWithinCeiling("after Bob's exit");
        }
        q.bobRest = _value(sh.bobId).value;
        assertApproxEqAbs(q.bobRest + q.bobAfter, sh.bob.value, 2, "what Bob could not take stays in his order");
        if (q.bobRest == 0) return;
        _repayTheBorrower();
        _covered("after the loans are repaid");
        (bool ok, uint256 paid,) = _cancel(bob, sh.bobId, 0, true);
        assertTrue(ok, "once the loans are repaid, Bob's rest leaves in tokens");
        assertApproxEqAbs(paid, q.bobRest, 2, "Bob's rest leaves in full");
        _covered("after Bob's rest left");
    }

    function _bobThenAlice(Shared memory sh, Sequence memory q) internal {
        if (q.bobAlone != 0) {
            q.bob = _exit(bob, sh.bobId, q.bobAlone);
            assertTrue(q.bob.ok, "Bob's exit lands when he goes first");
            q.bobFirst = q.bob.paid;
            _covered("after Bob's exit first");
        }
        q.aliceAfterBob = _handMax(alice, sh.aliceId, sh.res);
    }

    function _groupedFill(Shared memory sh, Sequence memory q) internal {
        (bool ok, uint256 out,) = _fillAs(sh.tick, FILL_ALL);
        assertTrue(ok, "the fill of the shared tick lands");
        q.fillOut = out;
        OrderValue memory a = _value(sh.aliceId);
        OrderValue memory b = _value(sh.bobId);
        q.fillAlice = sh.alice.value - a.value;
        q.fillBob = sh.bob.value - b.value;
        q.carolFilled = sh.carolValue - _value(sh.carolId).value;
        _covered("after the fill of the shared tick");
        _assertWithinCeiling("after the fill of the shared tick");
        assertEq(q.carolFilled, sh.carolValue, "the plain order on the tick is filled whole: the room never limits it");
        assertApproxEqAbs(q.fillAlice + q.fillBob + q.carolFilled, out, DUST, "the fill delivers what the orders lost");
        uint256 lent = q.fillAlice + q.fillBob;
        uint256 total = sh.alice.value + sh.bob.value;
        assertApproxEqAbs(q.fillAlice, sh.alice.value.fullMulDiv(lent, total), DUST, "the fill serves Alice pro rata");
        assertApproxEqAbs(q.fillBob, sh.bob.value.fullMulDiv(lent, total), DUST, "the fill serves Bob pro rata");
        (q.fillAliceRest, q.fillBobRest) = (a.value, b.value);
        if (a.value == 0 || b.value == 0) return;
        _repayTheBorrower();
        (bool okA, uint256 paidA,) = _cancel(alice, sh.aliceId, 0, true);
        (bool okB, uint256 paidB,) = _cancel(bob, sh.bobId, 0, true);
        assertTrue(okA && okB, "once the loans are repaid, the rests the fill left leave in tokens");
        assertApproxEqAbs(paidA, a.value, 2, "Alice's rest leaves in full");
        assertApproxEqAbs(paidB, b.value, 2, "Bob's rest leaves in full");
        _covered("after the rests the fill left");
    }

    function _plainHand(Shared memory sh, Sequence memory q) internal {
        (bool ok, uint256 paid,) = _cancel(carol, sh.carolId, 0, true);
        assertTrue(ok, "the plain order leaves by hand on the short room");
        q.carolHand = paid;
        assertEq(paid, sh.carolValue, "the plain order leaves whole: the room never limits it");
        _covered("after the plain order left");
    }

    function _sharedMeasure(Shared memory sh) internal returns (Sequence memory q_) {
        q_.roomBefore = _p().getLentExitCapacity(side);
        uint256 root = vm.snapshotState();
        q_.aliceAlone = _handMax(alice, sh.aliceId, sh.res);
        q_.bobAlone = _handMax(bob, sh.bobId, sh.res);
        _aliceThenBob(sh, q_);
        vm.revertToState(root);
        _bobThenAlice(sh, q_);
        vm.revertToState(root);
        _groupedFill(sh, q_);
        vm.revertToState(root);
        _plainHand(sh, q_);
        vm.revertToStateAndDelete(root);
    }

    function _logShared(Shape memory s, Shared memory sh, Sequence memory q) internal view {
        console2.log(string.concat("ROOM|", _tag(s)));
        int256 front = _p().getFrontedYield(side);
        console2.log("ROOM|prepaid interest credit before the exits", front < 0 ? uint256(-front) : 0);
        console2.log("ROOM|values alice, bob; minimum", sh.alice.value, sh.bob.value, sh.minimum);
        console2.log("ROOM|alice out, growth, fronted", q.alice.paid, q.alice.growth, q.alice.fronted);
        console2.log("ROOM|bob alone, bob after alice, alice after bob", q.bobAlone, q.bobAfter, q.aliceAfterBob);
        console2.log(
            "ROOM|fill alice, fill bob, hand alice then bob", q.fillAlice, q.fillBob, q.alice.paid + q.bobAfter
        );
        console2.log(
            "ROOM|hand bob then alice, room before, room after alice",
            q.bobFirst + q.aliceAfterBob,
            q.roomBefore,
            q.roomAfterAlice
        );
        console2.log(
            "ROOM|alice principal out, debt rise, headroom after alice",
            q.alice.principal,
            q.debtRise,
            q.headroomAfterAlice
        );
        int256 gap = int256(q.alice.paid + q.bobAfter) - int256(q.fillAlice + q.fillBob);
        console2.log(
            "ROOM|hand alice then bob minus fill (abs, negative)", uint256(gap >= 0 ? gap : -gap), gap < 0 ? 1 : 0
        );
    }

    function _assertRoomRule(Shared memory sh, Sequence memory q) internal view {
        assertEq(q.aliceAlone, sh.alice.value, "regime: Alice alone leaves whole");
        assertLt(q.bobAfter, sh.bob.value, "regime: the room is short for both");
        assertGt(q.bobRest, 0, "what Bob could not take stays in his order");
        assertGt(q.fillAliceRest, 0, "what the fill could not pay stays in Alice's order");
        assertGt(q.fillBobRest, 0, "what the fill could not pay stays in Bob's order");
        assertGt(q.alice.growth, 0, "Alice's exit carries interest");
        assertGt(q.alice.fronted, 0, "the pool fronts part of Alice's interest");
        assertEq(int256(q.alice.fronted), q.alice.frontDelta, "the fronted interest is what the pool books");
        assertEq(q.alice.fronted, q.alice.growth, "the pool fronts the whole of Alice's interest");
        assertLt(q.bobAfter, q.bobAlone, "Alice's exit, fronted interest included, leaves Bob less than alone");
    }

    function _assertHandAgainstFill(Shared memory sh, Sequence memory q) internal pure {
        uint256 lentFill = q.fillAlice + q.fillBob;
        uint256 aliceFirst = q.alice.paid + q.bobAfter;
        uint256 bobFirst = q.bobFirst + q.aliceAfterBob;
        assertGe(
            aliceFirst + 2,
            lentFill,
            "equal interest: hand exits in a row take the fill to 1 wei per exit, each rounding against its receiver"
        );
        assertGe(bobFirst + 2, lentFill, "in the other order too");
        assertLe(aliceFirst, lentFill + 2 * sh.minimum, "and at most two order minimums more");
        assertLe(bobFirst, lentFill + 2 * sh.minimum, "in the other order too");
    }

    function _assertOwnerlessCovered(string memory where) internal view {
        (int256 ownerless,) = _p().getRoundingSurplus(side);
        assertGe(ownerless, 0, string.concat("the pool's ownerless surplus stays at or above zero @", where));
    }

    function _shortForBoth(Shared memory sh, Sequence memory q) internal returns (bool short_) {
        short_ = q.aliceAlone == sh.alice.value && q.bobAfter < sh.bob.value;
        if (!short_) why = "the room is not short for both: a prepaid interest credit covered the exit";
    }

    function _roomScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Shared memory sh) = _sharedOpen(s);
        if (!ok) return false;
        if (!_tighten(sh.alice, sh.bob, 6000)) return false;
        _covered("the room set short for both");
        Sequence memory q = _sharedMeasure(sh);
        _logShared(s, sh, q);
        if (!_shortForBoth(sh, q)) return false;
        _assertRoomRule(sh, q);
        _assertHandAgainstFill(sh, q);
        exercised_ = true;
    }

    function _roomAtRatioZeroScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Shared memory sh) = _sharedOpen(s);
        if (!ok) return false;
        if (!_tighten(sh.alice, sh.bob, 6000)) return false;
        Sequence memory q = _sharedMeasure(sh);
        _logShared(s, sh, q);
        if (!_shortForBoth(sh, q)) return false;
        _assertRoomRule(sh, q);
        _assertHandAgainstFill(sh, q);
        exercised_ = true;
    }

    function _staggeredScenario(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _staggeredRun(s, true);
    }

    function _staggeredRun(Shape memory s, bool olderFirstLess) internal returns (bool exercised_) {
        staggered = true;
        (bool ok, Shared memory sh) = _sharedOpen(s);
        staggered = false;
        if (!ok) return false;
        if (!_tighten(sh.alice, sh.bob, 6000)) return false;
        Sequence memory q = _sharedMeasure(sh);
        _logShared(s, sh, q);
        if (q.bobAfter >= q.bobAlone) {
            why = "the room is not short for both: a prepaid interest credit covered the exit";
            return false;
        }
        uint256 aliceFirst = q.alice.paid + q.bobAfter;
        uint256 bobFirst = q.bobFirst + q.aliceAfterBob;
        uint256 lentFill = q.fillAlice + q.fillBob;
        console2.log("STAGGERED|alice first, bob first, fill", aliceFirst, bobFirst, lentFill);
        assertGt(
            sh.alice.value - sh.alice.principal, sh.bob.value - sh.bob.principal, "regime: Alice's order grew more"
        );
        assertLt(q.bobAfter, q.bobAlone, "Alice's exit leaves Bob less than alone");
        assertLe(FixedPointMathLib.min(aliceFirst, bobFirst), lentFill, "the fill takes at least the lower hand total");
        if (olderFirstLess) {
            assertLt(aliceFirst, bobFirst, "the order that carries more interest, first, leaves less out in all");
        }
        assertGt(q.fillAliceRest, 0, "what the fill could not pay stays in Alice's order");
        assertGt(q.fillBobRest, 0, "what the fill could not pay stays in Bob's order");
        exercised_ = true;
    }

    function _twoTicksOpen(Shape memory s) internal returns (bool ok_, TwoTicks memory w_) {
        if (tierOverride != 0) s.tier = tierOverride;
        _openSeasoned(s);
        _widen();
        factory.setLendBorrowBps(lendRatio, _pairList());
        _setLendFactor(side, 100_000);
        _fund(alice);
        uint256 size = _reserve(side) / 400;
        (bool foundNear, uint256 i) = _lentTickIndex(0, 2 * size);
        (bool foundFar, uint256 j) = _lentTickIndex(i + 1, 2 * size);
        if (!foundNear || !foundFar) {
            why = "no two ticks admit the lent orders";
            return (false, w_);
        }
        (w_.near, w_.far) = (_orderTick(side, i), _orderTick(side, j));
        (bool a, uint256 aliceId) = _placeAs(alice, size, w_.near, true);
        (bool b, uint256 bobId) = _placeAs(bob, size, w_.far, true);
        if (!a || !b) {
            why = "the lent orders could not be placed";
            return (false, w_);
        }
        (w_.aliceId, w_.bobId) = (aliceId, bobId);
        _borrowUpTo(side, _cap(side) * 7 / 10);
        _nextBlock(20 days);
        pair.updateState();
        w_.alice = _value(aliceId);
        w_.bob = _value(bobId);
        if (w_.alice.value <= w_.alice.principal || w_.bob.value <= w_.bob.principal) {
            why = "the lent orders did not grow";
            return (false, w_);
        }
        ok_ = _tighten(w_.alice, w_.bob, 6000);
    }

    function _swapThroughBoth(TwoTicks memory w) internal returns (uint256 amountIn_) {
        uint256 reserveIn = _reserveIn(side);
        uint256 reach;
        for (uint256 a = reserveIn / 10_000; a <= 64 * reserveIn && reach == 0; a *= 2) {
            uint256 snap = vm.snapshotState();
            (bool ok,,) = _swapAs(uint128(a));
            if (ok && _value(w.bobId).value < w.bob.value && _value(w.aliceId).value < w.alice.value) reach = a;
            vm.revertToStateAndDelete(snap);
        }
        for (uint256 k = 16; k >= 1 && reach != 0 && amountIn_ == 0; k /= 2) {
            uint256 snap = vm.snapshotState();
            (bool ok,,) = _swapAs(uint128(reach * k));
            if (ok) amountIn_ = reach * k;
            vm.revertToStateAndDelete(snap);
        }
    }

    function _twoTicksScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, TwoTicks memory w) = _twoTicksOpen(s);
        if (!ok) return false;
        uint256 amountIn = _swapThroughBoth(w);
        if (amountIn == 0) {
            why = "no swap reaches the two ticks";
            return false;
        }
        uint256 root = vm.snapshotState();
        (bool okNear,,) = _fillAs(w.near, FILL_ALL);
        assertTrue(okNear, "the fill of the near tick lands");
        w.nearAlone = w.alice.value - _value(w.aliceId).value;
        (bool okFar,,) = _fillAs(w.far, FILL_ALL);
        assertTrue(okFar, "the fill of the far tick lands after the near one");
        w.farAfterNear = w.bob.value - _value(w.bobId).value;
        _covered("after the two fills one after the other");
        vm.revertToState(root);
        (okFar,,) = _fillAs(w.far, FILL_ALL);
        assertTrue(okFar, "the fill of the far tick lands alone");
        w.farAlone = w.bob.value - _value(w.bobId).value;
        vm.revertToState(root);
        (bool swapped,,) = _swapAs(uint128(amountIn));
        assertTrue(swapped, "the swap through the two ticks lands");
        w.swapNear = w.alice.value - _value(w.aliceId).value;
        w.swapFar = w.bob.value - _value(w.bobId).value;
        _covered("after the swap through the two ticks");
        vm.revertToStateAndDelete(root);
        console2.log(string.concat("TWO-TICKS|", _tag(s)));
        console2.log("TWO-TICKS|near alone, far alone, far after near", w.nearAlone, w.farAlone, w.farAfterNear);
        console2.log("TWO-TICKS|swap near, swap far", w.swapNear, w.swapFar);
        if (w.farAfterNear >= w.farAlone) {
            why = "the room is not short for both: a prepaid interest credit covered the exit";
            return false;
        }
        assertEq(w.swapNear, w.nearAlone, "the swap fills the near tick as its fill alone does");
        assertEq(
            w.swapFar, w.farAfterNear, "the swap fills the far tick with what the near one left, two fills in a row"
        );
        exercised_ = true;
    }

    function _wallOpen(Shape memory s, bool grown) internal returns (bool ok_, Wall memory w_) {
        _openSeasoned(s);
        _widen();
        factory.setLendBorrowBps(lendRatio, _pairList());
        _setLendFactor(side, 100_000);
        if (_lend(theLender, side, _reserve(side) / 100) == 0) {
            why = "the lender's lend did not land";
            return (false, w_);
        }
        uint256 size = _reserve(side) / 400;
        (bool found, uint256 i) = _lentTickIndex(2, 2 * size);
        if (!found) {
            why = "no tick admits the lent order";
            return (false, w_);
        }
        w_.tick = _orderTick(side, i);
        _borrowUpTo(side, _cap(side) * 6 / 10);
        bool placed;
        if (grown) (placed, w_.id) = _placeAs(bob, size, w_.tick, true);
        _nextBlock(20 days);
        pair.updateState();
        if (!grown) (placed, w_.id) = _placeAs(bob, size, w_.tick, true);
        if (!placed) {
            why = "the lent order could not be placed";
            return (false, w_);
        }
        w_.v = _value(w_.id);
        if (grown != (w_.v.value > w_.v.principal)) {
            why = grown ? "the lent order did not grow" : "the fresh lent order grew";
            return (false, w_);
        }
        _covered("one lent order");
        ok_ = true;
    }

    function _wholeFill(Wall memory w) internal {
        uint256 balance = _orderBalance();
        int256 surplus = _X(side);
        int256 front = _p().getFrontedYield(side);
        uint256 posFront = _fronted(side);
        (bool ok, uint256 out,) = _fillAs(w.tick, FILL_ALL);
        assertTrue(ok, "the fill with room to spare lands");
        w.out = out;
        w.whole = _value(w.id).value == 0;
        w.custody = balance - _orderBalance();
        w.surplusMove = _X(side) - surplus;
        w.frontRise = int256(_p().getFrontedYield(side)) - front;
        w.posFrontRise = _fronted(side) - posFront;
        _covered("after the whole fill");
        _assertWithinCeiling("after the whole fill");
    }

    function _wholeFillScenario(Shape memory s, bool grown, Tally memory t) internal returns (bool exercised_) {
        (bool ok, Wall memory w) = _wallOpen(s, grown);
        if (!ok) return false;
        _wholeFill(w);
        assertTrue(w.whole, "with room to spare the fill takes the lent order whole");
        assertEq(w.out, w.v.value, "the whole fill pays the order's value");
        assertEq(
            w.surplusMove,
            int256(w.custody + w.posFrontRise) - int256(w.out),
            "only the order's own legs move the side's surplus"
        );
        console2.log(string.concat("WHOLE|", _tag(s), grown ? ", grown" : ", growth-free"));
        console2.log("WHOLE|value, principal, custody released", w.v.value, w.v.principal, w.custody);
        console2.log(
            "WHOLE|fronted, surplus move",
            uint256(w.frontRise),
            w.surplusMove >= 0 ? uint256(w.surplusMove) : 0,
            w.surplusMove < 0 ? 1 : 0
        );
        if (!grown) {
            assertEq(w.frontRise, 0, "a growth-free order fronts no interest");
            assertGe(w.custody, w.out, "the whole fill releases at least what it pays");
            if (w.custody > w.out) ++t.dust;
            return true;
        }
        uint256 growth = w.v.value - w.v.principal;
        assertLe(uint256(w.frontRise), growth, "the pool fronts at most the order's interest");
        assertGe(w.frontRise + 1, int256(growth), "the pool fronts the order's interest, to one wei");
        assertGe(
            int256(w.custody + w.posFrontRise) + 1,
            int256(w.out),
            "the whole fill takes at most one wei of rounding from the pool's surplus"
        );
        if (w.surplusMove > 0) ++t.dust;
        exercised_ = true;
    }

    function _partialFillScenario(Shape memory s, bool grown) internal returns (bool exercised_) {
        (bool ok, Wall memory w) = _wallOpen(s, grown);
        if (!ok) return false;
        uint256 need = w.v.principal * _p().getLendBorrowBps() / BPS + w.v.value.zeroFloorSub(w.v.principal);
        w.headroom = need / 2;
        if (!_setHeadroom(w.headroom)) {
            why = "the room under the ceiling could not be set";
            return false;
        }
        (bool openBefore,) = _unlendOneShare();
        assertTrue(openBefore, "before the fill one lent share can still leave");
        uint256 root = vm.snapshotState();
        _partialFill(w, grown);
        vm.revertToState(root);
        (bool cancelled, uint256 paid,) = _cancel(bob, w.id, w.out, true);
        assertTrue(cancelled, "the hand cancel of the fill's slice lands");
        assertLe(paid, w.out, "the hand cancel of the same slice never pays more than the fill paid");
        assertGe(paid + 2, w.out, "and at most two wei less, the slice's own rounding");
        vm.revertToStateAndDelete(root);
        console2.log(string.concat("PARTIAL|", _tag(s), grown ? ", grown" : ", growth-free"));
        console2.log("PARTIAL|value, headroom, fill out", w.v.value, w.headroom, w.out);
        exercised_ = true;
    }

    function _partialFill(Wall memory w, bool grown) internal {
        int256 surplus = _X(side);
        (bool filled, uint256 out,) = _fillAs(w.tick, FILL_ALL);
        assertTrue(filled, "the fill on the short room lands");
        w.out = out;
        uint256 rest = _value(w.id).value;
        assertGt(rest, 0, "on the short room the fill takes the lent order in part");
        assertApproxEqAbs(rest + out, w.v.value, 2, "what the fill did not take stays in the order");
        _covered("after the partial fill");
        _assertWithinCeiling("after the partial fill");
        console2.log("PARTIAL|headroom left after the fill", _headroom());
        if (grown) {
            assertLe(_headroom(), 3, "the partial fill of a grown order leaves at most three wei of room");
            return;
        }
        (bool openAfter, bytes4 err) = _unlendOneShare();
        assertFalse(openAfter, "the partial fill took the whole room: not one more lent share can leave");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "the last share is refused for room");
        assertEq(_X(side), surplus, "a partial fill keeps no rounding dust back");
        if (!grown && lendRatio == BPS) {
            assertEq(out, w.headroom, "at a lend ratio of 1 the fill takes the room to the wei");
        }
    }

    function _partialGrownScenario(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _partialFillScenario(s, true);
    }

    function _partialFreshScenario(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _partialFillScenario(s, false);
    }

    function _cutToADust(Wall memory w) internal returns (bool cut_) {
        (bool ok,, uint256 used) = _quotedUse(w.tick);
        if (!ok) return false;
        for (uint256 i = 3; i < 40 && !cut_; ++i) {
            uint256 snap = vm.snapshotState();
            (bool filled,,) = _fillAs(w.tick, uint128(used / i + i));
            if (filled) {
                uint256 inner = vm.snapshotState();
                w.v = _value(w.id);
                _wholeFill(w);
                vm.revertToStateAndDelete(inner);
                cut_ = w.whole && w.custody > w.out;
            }
            if (cut_) vm.deleteStateSnapshot(snap);
            else vm.revertToStateAndDelete(snap);
        }
        w.v = _value(w.id);
    }

    function _dustEdgeScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Wall memory w) = _wallOpen(s, false);
        if (!ok) return false;
        if (!_cutToADust(w)) {
            why = "no fill left a custody past the order's value";
            return false;
        }
        uint256 custody = w.custody;
        uint256 value = w.v.value;
        uint256 root = vm.snapshotState();
        if (!_setHeadroom(custody - 1)) {
            why = "the room could not be set one unit under the custody";
            vm.deleteStateSnapshot(root);
            return false;
        }
        (bool filled, uint256 out,) = _fillAs(w.tick, FILL_ALL);
        assertTrue(filled, "the fill one unit short of the custody lands");
        assertLt(out, value, "one unit short of the custody the fill does not take the order whole");
        assertEq(
            value - out, _minAmount(side), "one unit short of the custody the fill leaves one order minimum resting"
        );
        _covered("after the fill one unit short of the custody");
        _assertWithinCeiling("after the fill one unit short of the custody");
        vm.revertToState(root);
        assertTrue(_setHeadroom(custody), "the room could be set at the custody");
        int256 surplus = _X(side);
        (filled, out,) = _fillAs(w.tick, FILL_ALL);
        assertTrue(filled, "the fill at the custody lands");
        assertEq(out, value, "at the custody the fill takes the order whole");
        assertEq(_X(side) - surplus, int256(custody - value), "the rounding dust stays in the pool");
        _covered("after the fill at the custody");
        _assertWithinCeiling("after the fill at the custody");
        vm.revertToStateAndDelete(root);
        console2.log(string.concat("EDGE|", _tag(s)));
        console2.log("EDGE|value, custody, dust", value, custody, custody - value);
        exercised_ = true;
    }

    function _oneTickLoan() internal returns (bool opened_) {
        for (int24 m = 1; m < 24 && !opened_; ++m) {
            int24 tick = _borrowBase(side) + m;
            uint256 amount = FixedPointMathLib.min(_reserve(side) * 3 / 10, _availableBorrow(tick, side));
            if (amount < 1000 * _minAmount(side)) continue;
            (opened_,) = _borrowAt(theBorrower, side, amount, tick);
        }
    }

    function _postWalkRatioWad() internal view returns (uint256 ratio_) {
        (,, uint256 priceScale,, uint64 p0, uint64 p1) = _p().getCurveParams();
        Ledger memory l = side ? pair.ledger0() : pair.ledger1();
        Ledger memory o = side ? pair.ledger1() : pair.ledger0();
        uint256 residual = uint256(l.pricingReserve).zeroFloorSub(l.totalBorrowed);
        uint256 v0 = (side ? residual : o.pricingReserve) * p0;
        uint256 v1 = ((side ? o.pricingReserve : residual) * p1).fullMulDiv(priceScale, WAD);
        if (v0 == 0 || v1 == 0) return 0;
        ratio_ = side ? v0.fullMulDiv(WAD, v1) : v1.fullMulDiv(WAD, v0);
    }

    function _drainToRatio(uint256 target) internal returns (bool drained_) {
        uint256 lo;
        uint256 hi = _reserveIn(side) * 1000;
        for (uint256 i; i < 96 && hi - lo > 1; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            (bool ok,,) = _swapAs(uint128(mid));
            uint256 ratio = ok ? _postWalkRatioWad() : 0;
            vm.revertToStateAndDelete(snap);
            if (ok && ratio >= target) lo = mid;
            else hi = mid;
        }
        if (lo == 0) return false;
        (drained_,,) = _swapAs(uint128(lo));
    }

    function _parks() internal returns (bool parks_) {
        uint256 snap = vm.snapshotState();
        uint256 borrowed = _borrowed(side);
        (uint256 r0, uint256 r1) = _p().getReserves();
        pair.stabilize();
        (uint256 a0, uint256 a1) = _p().getReserves();
        bool settledNothing = _borrowed(side) == borrowed && a0 == r0 && a1 == r1;
        (bool ok,, bytes4 err) = _swapAs(uint128(_unit(!side) / 1000 + 1));
        parks_ = settledNothing && !ok && err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        vm.revertToStateAndDelete(snap);
    }

    function _parkedOpen(Shape memory s) internal returns (bool ok_, Doors memory d_) {
        _openFresh(s, 1000, 500);
        _leaveGenesis();
        _widen();
        _setLendFactor(true, 20_000);
        _setLendFactor(false, 20_000);
        if (!_oneTickLoan()) {
            why = "no one-tick loan opened on the side";
            return (false, d_);
        }
        if (!_drainToRatio(GATE_RATIO_WAD)) {
            why = "the side could not be drained";
            return (false, d_);
        }
        factory.setBorrowLimitBps(9999, _pairList());
        d_.tick = side ? _spotTick() - 3 : _spotTick() + 3;
        uint256 size = FixedPointMathLib.min(_availableLentOrder(d_.tick, side) / 2, _reserve(side) / 4);
        if (size < 1000 * _minAmount(side) || _lend(theLender, side, size) == 0) {
            why = "the lender and the lent order do not fit";
            return (false, d_);
        }
        bool placed;
        (placed, d_.id) = _placeAs(bob, size, d_.tick, true);
        if (!placed) {
            why = "the lent order could not be placed";
            return (false, d_);
        }
        _nextBlock(7 days);
        pair.updateState();
        if (!_parks()) {
            why = "the liquidation walk does not park the side";
            return (false, d_);
        }
        _covered("a liquidation skipped and waiting");
        ok_ = true;
    }

    function _quoteBytes(int24 tick) internal view returns (bytes memory quoted_) {
        try _p().quoteFillTick(side, tick, FILL_ALL) returns (uint128 out, uint128 used) {
            quoted_ = abi.encode(out, used);
        } catch (bytes memory reason) {
            quoted_ = reason;
        }
    }

    function _fillBytes(int24 tick) internal returns (bytes memory filled_) {
        _tokenIn(side).mint(taker, FILL_ALL);
        vm.startPrank(taker);
        _tokenIn(side).approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: side, tick: tick, amountIn: FILL_ALL, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            filled_ = abi.encode(out, used);
        } catch (bytes memory reason) {
            filled_ = reason;
        }
        vm.stopPrank();
    }

    function _donateGrowth(Doors memory d) internal {
        uint256 gift = 2 * (d.v.value - d.v.principal) + 2 * _minAmount(side);
        vm.prank(theLender);
        _tokenOut(side).transfer(address(pair), gift);
    }

    function _parkedDoors(Doors memory d, bool strict) internal {
        d.v = _value(d.id);
        bytes memory quoted = _quoteBytes(d.tick);
        uint256 root = vm.snapshotState();
        bytes memory filled = _fillBytes(d.tick);
        assertEq(filled, quoted, "while a liquidation waits the fill does what its quote announced");
        if (filled.length != 64) {
            console2.log("PARKED|the fill is refused with", vm.toString(filled));
            vm.revertToStateAndDelete(root);
            return;
        }
        (d.filled,) = abi.decode(filled, (uint256, uint256));
        d.quoted = d.filled;
        _covered("after the fill while a liquidation waits");
        vm.revertToState(root);
        if (!strict) {
            vm.revertToStateAndDelete(root);
            return;
        }
        (bool cancelled, uint256 paid,) = _cancel(bob, d.id, 0, true);
        if (!cancelled) {
            uint256 slice = _handMax(bob, d.id, 1);
            (cancelled, paid,) = _cancel(bob, d.id, slice, true);
        }
        assertTrue(cancelled, "while a liquidation waits the hand cancel lands");
        d.cancelled = paid;
        _covered("after the hand cancel while a liquidation waits");
        vm.revertToState(root);
        (,, d.lenderValue) = _p().getSupplyPosition(theLender, side);
        d.lenderMax = _p().getMaxUnlendAssets(theLender, side);
        uint256 before = _tokenOut(side).balanceOf(theLender);
        (bool unlent,) = _unlendAssets(theLender, side, d.filled);
        assertTrue(unlent, "while a liquidation waits the unlend of the same amount lands");
        d.unlent = _tokenOut(side).balanceOf(theLender) - before;
        _covered("after the unlend while a liquidation waits");
        vm.revertToStateAndDelete(root);
    }

    function _parkedScenario(Shape memory s, Tally memory t) internal returns (bool exercised_) {
        (bool ok, Doors memory d) = _parkedOpen(s);
        if (!ok) return false;
        d.v = _value(d.id);
        if (d.v.value <= d.v.principal) {
            why = "the lent order did not grow";
            return false;
        }
        _parkedDoors(d, false);
        uint256 handMax = _handMax(bob, d.id, 1);
        console2.log(string.concat("PARKED|", _tag(s), ", no gift"));
        console2.log("PARKED|quote and fill, largest hand cancel, value", d.filled, handMax, d.v.value);
        console2.log(
            "PARKED|lender's largest unlend, lender value", _p().getMaxUnlendAssets(theLender, side), d.v.value
        );
        uint256 oneWeiOfInterest = d.v.value / (d.v.value - d.v.principal) + 1;
        assertGe(handMax, d.filled, "with no surplus for the interest the hand cancel takes at least the fill");
        assertLe(handMax, d.filled + oneWeiOfInterest, "and at most the value that carries one more wei of interest");
        _donateGrowth(d);
        _covered("after a gift that covers the order's interest");
        d = Doors({
            tick: d.tick, id: d.id, v: d.v, quoted: 0, filled: 0, cancelled: 0, lenderValue: 0, lenderMax: 0, unlent: 0
        });
        _parkedDoors(d, true);
        console2.log(string.concat("PARKED|", _tag(s), ", gift covering the interest"));
        console2.log("PARKED|order value, principal, lender value", d.v.value, d.v.principal, d.lenderValue);
        console2.log("PARKED|quote, fill, hand cancel", d.quoted, d.filled, d.cancelled);
        console2.log("PARKED|unlend of the same amount, lender's largest unlend", d.unlent, d.lenderMax);
        assertEq(d.filled, d.v.value, "while a liquidation waits the fill pays the order's whole value");
        assertEq(d.cancelled, d.filled, "while a liquidation waits the hand cancel pays what the fill pays");
        assertEq(d.unlent, d.filled, "while a liquidation waits the unlend of the same amount pays it");
        assertGe(d.lenderMax, d.filled, "the lender's largest unlend covers the same amount");
        ++t.grown;
        if (d.lenderMax == d.filled) ++t.whole;
        exercised_ = true;
    }

    function _applyFee(Shape memory s) internal {
        if (s.fee == DYNAMIC_FEE) factory.setDynamicFee(140_000, 23e14, _pairList());
        if (s.fee == UTILIZATION_FEE) {
            (, uint16 kink) = _p().getUtilizationFee();
            factory.setUtilizationFee(90_000, kink, _pairList());
        }
        if (s.fee == MAKER_FEE) factory.setMakerFees(300_000, 500_000, _pairList());
    }

    function _openRaw(Shape memory s, uint128 g0, uint128 g1) internal {
        delete cellTicks;
        (token0, token1) = _orderedTokens(s.decimals0, s.decimals1);
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = _matrixCurve(s.curve);
        int256 minBuffer = int256(factory.minTickBuffer(s.tier, config));
        if (minBuffer > config.borrowRisk.tickBuffer) config.borrowRisk.tickBuffer = int16(minBuffer);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), s.tier, g0, g1, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        _resetActors();
    }

    function _emptyOpen(Shape memory s, uint256 sizeBps) internal returns (bool ok_, Empty memory e_) {
        if (costlyGenesis) {
            (s.decimals0, s.decimals1) = (18, 8);
            _openRaw(s, 1200e18, 1_200_000);
        } else {
            _openFresh(s, 2_000_000, 1_000_000);
        }
        _applyFee(s);
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, _pairList());
        _leaveGenesis();
        e_.tick = side ? _spotTick() - 3 : _spotTick() + 3;
        e_.size = _reserve(side) * sizeBps / BPS;
        bool placed;
        (placed, e_.id) = _placeAs(bob, e_.size, e_.tick, false);
        if (!placed) {
            why = "the plain order could not be placed";
            return (false, e_);
        }
        (e_.reserve0, e_.reserve1) = _p().getReserves();
        ok_ = true;
    }

    function _swapPastAs(uint128 amountIn) internal returns (bool ok_) {
        _tokenIn(side).mint(taker, amountIn);
        vm.startPrank(taker);
        _tokenIn(side).approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: side, to: taker, callBackData: "" }), 0
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _ordersOnly(Empty memory e) internal returns (bool only_) {
        (bool quoted,, uint256 used) = _quotedUse(e.tick);
        if (!quoted || used < 10) return false;
        uint256 lo;
        uint256 hi = used;
        for (uint256 tenths = 9; tenths > 0 && lo == 0; --tenths) {
            if (_quotedOrdersOnly(uint128(used * tenths / 10))) lo = used * tenths / 10;
            else hi = used * tenths / 10;
        }
        if (lo == 0) return false;
        while (hi - lo > lo / 1e6 + 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_quotedOrdersOnly(uint128(mid))) lo = mid;
            else hi = mid;
        }
        e.swapIn = uint128(lo);
        uint256 snap = vm.snapshotState();
        (bool swapped,,) = _swapAs(e.swapIn);
        only_ = swapped && _value(e.id).value < e.size;
        vm.revertToStateAndDelete(snap);
    }

    function _quotedOrdersOnly(uint128 amountIn) internal view returns (bool only_) {
        try _p().quoteAmountOut(side, amountIn) returns (
            uint128 out, uint256, uint256 residualNetIn, uint256 residualOut
        ) {
            only_ = out != 0 && residualNetIn == 0 && residualOut == 0;
        } catch { }
    }

    function _strand(Empty memory e) internal returns (bool stranded_) {
        uint256 reserveIn = _reserveIn(side);
        uint256[7] memory parts = [uint256(10_000), 3000, 1000, 300, 100, 30, 10];
        for (uint256 i; i < parts.length && !stranded_; ++i) {
            uint256 snap = vm.snapshotState();
            stranded_ =
                _swapPastAs(uint128(reserveIn * 100 / parts[i])) && _value(e.id).value == e.size && _ordersOnly(e);
            if (stranded_) vm.deleteStateSnapshot(snap);
            else vm.revertToStateAndDelete(snap);
        }
    }

    function _everyLpLeaves() internal returns (bool left_) {
        IERC20 lpToken = lpOf(address(pair));
        uint256 held = lpToken.balanceOf(lp2);
        if (held != 0) {
            vm.prank(lp2);
            lpToken.transfer(lp, held);
        }
        held = lpToken.balanceOf(lp);
        vm.prank(lp);
        try pair.burn(held, lp) {
            left_ = true;
        } catch { }
        if (left_) left_ = lpToken.totalSupply() == _p().getLockedLiquidity();
    }

    function _redeposit(Empty memory e) internal returns (bool ok_) {
        (uint256 b0, uint256 b1) = _p().previewMintBasis();
        if (b0 == 0 || b1 == 0) return false;
        uint256 scale = FixedPointMathLib.max(e.reserve0 / b0, e.reserve1 / b1) + 1;
        _fund(lp);
        vm.prank(lp);
        try pair.mint(uint128(b0 * scale), uint128(b1 * scale), lp, "") {
            ok_ = true;
        } catch { }
    }

    function _assertHandCancelPasses(Empty memory e, string memory where) internal {
        uint256 snap = vm.snapshotState();
        (bool cancelled, uint256 paid,) = _cancel(bob, e.id, 0, true);
        assertTrue(cancelled, string.concat("the order is still cancelled by hand @", where));
        assertEq(paid, e.size, string.concat("the hand cancel pays the order whole @", where));
        _covered(where);
        vm.revertToStateAndDelete(snap);
    }

    function _emptyFill(Empty memory e) internal {
        uint256 snap = vm.snapshotState();
        (bool filled,, bytes4 err) = _fillAs(e.tick, FILL_ALL);
        if (!filled) {
            assertEq(
                err,
                IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector,
                "on a nearly empty pool a fill is refused only for the fee that would make the pool unpriceable"
            );
            assertEq(e.status, 0, "only a leftover that still prices refuses a fill");
            e.fillRefused = true;
        } else {
            _covered("after the fill on the nearly empty pool");
        }
        vm.revertToStateAndDelete(snap);
        _assertHandCancelPasses(e, "after the hand cancel on the nearly empty pool");
        if (!e.fillRefused) return;
        assertTrue(_redeposit(e), "an LP deposits again");
        (filled,, err) = _fillAs(e.tick, FILL_ALL);
        assertTrue(filled, string.concat("once an LP deposits again the fill lands: ", vm.toString(err)));
        _covered("after the fill once an LP deposited again");
    }

    function _emptyHarvest(Empty memory e) internal {
        uint256 snap = vm.snapshotState();
        (bool swapped,, bytes4 err) = _swapAs(e.swapIn);
        if (!swapped && e.strandedStatus != 0) {
            assertEq(
                err,
                IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector,
                "on a leftover out of the curve's domain the swap skips the orders and finds no curve to trade"
            );
            vm.revertToStateAndDelete(snap);
            _assertHandCancelPasses(e, "after the hand cancel of the stranded order on the unpriced leftover");
            return;
        }
        if (!swapped) {
            assertEq(
                err,
                IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector,
                "on a nearly empty pool a swap that takes orders only is refused only for the same fee"
            );
            e.swapRefused = true;
        } else {
            _covered("after the orders-only swap on the nearly empty pool");
        }
        vm.revertToStateAndDelete(snap);
        _assertHandCancelPasses(e, "after the hand cancel of the stranded order on the nearly empty pool");
        if (!e.swapRefused) return;
        assertTrue(_redeposit(e), "an LP deposits again");
        (swapped,, err) = _swapAs(e.swapIn);
        assertTrue(swapped, string.concat("once an LP deposits again the orders-only swap lands: ", vm.toString(err)));
        _covered("after the orders-only swap once an LP deposited again");
    }

    function _emptyScenario(Shape memory s, uint256 sizeBps, Tally memory t) internal returns (bool exercised_) {
        (bool ok, Empty memory e) = _emptyOpen(s, sizeBps);
        if (!ok) return false;
        uint256 root = vm.snapshotState();
        (bool filled,, bytes4 err) = _fillAs(e.tick, FILL_ALL);
        assertTrue(filled, string.concat("on a full pool the fill is refused: ", vm.toString(err)));
        _covered("after the fill on the full pool");
        vm.revertToState(root);
        if (!_everyLpLeaves()) {
            why = "the LPs could not all leave";
            vm.deleteStateSnapshot(root);
            return false;
        }
        _covered("nearly empty pool");
        e.status = _p().getCurveStatus();
        _emptyFill(e);
        vm.revertToState(root);
        bool stranded = _strand(e);
        if (stranded) {
            (bool swapped,, bytes4 swapErr) = _swapAs(e.swapIn);
            assertTrue(swapped, string.concat("on a full pool the orders-only swap is refused: ", vm.toString(swapErr)));
            vm.revertToState(root);
            assertTrue(_strand(e), "the order strands again");
            assertTrue(_everyLpLeaves(), "the LPs leave after the order is stranded");
            _covered("nearly empty pool, order stranded");
            e.strandedStatus = _p().getCurveStatus();
            _emptyHarvest(e);
            ++t.grown;
        }
        vm.revertToStateAndDelete(root);
        if (e.fillRefused) ++t.fillRefusals;
        if (e.swapRefused) ++t.swapRefusals;
        console2.log(string.concat("EMPTY|", _tag(s), ", order bps ", vm.toString(sizeBps)));
        console2.log(
            "EMPTY|fill refused, orders-only swap reached, swap refused",
            e.fillRefused ? 1 : 0,
            stranded ? 1 : 0,
            e.swapRefused ? 1 : 0
        );
        console2.log("EMPTY|curve status of the leftover, with the order stranded", e.status, e.strandedStatus);
        if (e.status == 0) ++t.whole;
        exercised_ = true;
    }

    function _borrowInput(LoanParams memory loan) internal view returns (bytes memory input_) {
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = loan;
        input_ = abi.encode(
            address(pair),
            BorrowMultipleParams({
                isToken0: side,
                loanParams: loans,
                owner: ActionConstants.MSG_SENDER,
                to: ActionConstants.MSG_SENDER,
                callbackData: ""
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _unlendAction(bool t, uint256 assets) internal pure returns (Action memory action_) {
        action_ = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_ASSETS), data: abi.encode(t, uint128(assets), DAVE_WALLET)
        });
    }

    function _delegation(Action[] memory actions, address executor, uint256 nonce)
        internal
        view
        returns (Delegation memory d_)
    {
        d_ = Delegation({
            actions: actions,
            executor: executor,
            nonce: nonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _signedUnlendInput(bool t, uint256 assets, uint256 nonce) internal view returns (bytes memory input_) {
        Action[] memory actions = new Action[](1);
        actions[0] = _unlendAction(t, assets);
        Delegation memory d = _delegation(actions, address(router), nonce);
        (uint8 v, bytes32 r, bytes32 sg) = vm.sign(DAVE_KEY, _p().hashDelegation(_dave(), d));
        input_ = abi.encode(address(pair), d, abi.encodePacked(r, sg, v), new bytes[](0));
    }

    function _routerRun(bytes memory commands, bytes[] memory inputs) internal returns (bool ok_, bytes memory err_) {
        vm.prank(_dave());
        try router.execute(commands, inputs) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = reason;
        }
    }

    function _routerBatch(LoanParams memory loan, bool t, uint256 assets)
        internal
        returns (bool ok_, bytes memory err_)
    {
        bytes memory commands = abi.encodePacked(
            bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)), bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR))
        );
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _borrowInput(loan);
        inputs[1] = _signedUnlendInput(t, assets, 0);
        (ok_, err_) = _routerRun(commands, inputs);
    }

    function _routerOne(uint256 command, bytes memory input) internal returns (bool ok_, bytes memory err_) {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        (ok_, err_) = _routerRun(abi.encodePacked(bytes1(uint8(command))), inputs);
    }

    function _lotOpen(Shape memory s) internal returns (bool ok_, LoanParams memory loan_, uint256 x_, uint256 y_) {
        _openSeasoned(s);
        address d = _dave();
        _fund(d);
        vm.startPrank(d);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        if (_lend(d, side, _reserve(side) / 200) == 0 || _lend(d, !side, _reserve(!side) / 200) == 0) {
            why = "Dave's two lends did not land";
            return (false, loan_, 0, 0);
        }
        (,, x_) = _p().getSupplyPosition(d, side);
        (,, y_) = _p().getSupplyPosition(d, !side);
        (x_, y_) = (x_ / 2, y_ / 2);
        (bool found, BorrowParams memory params) = _loanWithRoom(d, side, _reserve(side) / 1000);
        if (!found) {
            why = "no tick admits Dave's loan";
            return (false, loan_, 0, 0);
        }
        loan_ = params.loanParams;
        ok_ = true;
    }

    function _assertRouterBatchRefused(LoanParams memory loan, uint256 x) internal {
        uint256 borrowed = _borrowed(side);
        (,, uint256 position) = _p().getSupplyPosition(_dave(), side);
        (bool ok, bytes memory err) = _routerBatch(loan, side, x);
        assertFalse(ok, "a Router batch that borrows a token then takes out lent capital of it is refused");
        assertEq(
            err,
            abi.encodeWithSelector(
                IUniPoolRouter.RouterExecutionFailed.selector,
                uint256(1),
                abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector)
            ),
            "the lent exit of the borrowed token is refused by the borrow-transaction rule"
        );
        assertEq(_borrowed(side), borrowed, "the refused batch opened no loan");
        (,, uint256 kept) = _p().getSupplyPosition(_dave(), side);
        assertEq(kept, position, "the refused batch left Dave's lend whole");
    }

    function _assertRouterTwoTransactionsPass(LoanParams memory loan, uint256 x) internal {
        uint256 borrowed = _borrowed(side);
        (bool ok,) = _routerOne(Commands.UNIPOOL_BORROW_MULTIPLE, _borrowInput(loan));
        assertTrue(ok, "the borrow alone lands through the Router");
        assertEq(_borrowed(side), borrowed + loan.amountOut, "the borrow opened the loan");
        uint256 before = _tokenOut(side).balanceOf(DAVE_WALLET);
        (ok,) = _routerOne(Commands.UNIPOOL_EXECUTE_FOR, _signedUnlendInput(side, x, 1));
        assertTrue(ok, "in the next transaction the lent exit lands through the Router");
        assertEq(_tokenOut(side).balanceOf(DAVE_WALLET) - before, x, "Dave is paid in tokens");
        _covered("after the borrow and the lent exit in two transactions");
    }

    function _assertRouterOtherTokenPasses(LoanParams memory loan, uint256 y) internal {
        uint256 before = _tokenOut(!side).balanceOf(DAVE_WALLET);
        uint256 borrowed = _borrowed(side);
        (bool ok, bytes memory err) = _routerBatch(loan, !side, y);
        assertTrue(ok, string.concat("the other token's lent exit lands in the same batch: ", vm.toString(err)));
        assertEq(_tokenOut(!side).balanceOf(DAVE_WALLET) - before, y, "Dave is paid the other token");
        assertEq(_borrowed(side), borrowed + loan.amountOut, "the batch opened the loan");
        _covered("after the batch with the other token");
    }

    function _directLoan(LoanParams memory loan) internal returns (bool ok_, LoanId id_, int24 to_) {
        (ok_, id_) = _borrowAt(_dave(), side, loan.amountOut, loan.liquidationTick);
        if (!ok_) return (false, id_, 0);
        for (int24 k = 1; k < 30; ++k) {
            to_ = loan.liquidationTick + k;
            if (_availableBorrow(to_, side) >= loan.amountOut) return (true, id_, to_);
        }
        ok_ = false;
    }

    function _moveAction(LoanId id, int24 to) internal pure returns (Action memory action_) {
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: id, tick: to, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
        action_ = Action({ kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(params) });
    }

    function _pairLot(LoanId id, int24 to, bool t, uint256 assets) internal returns (bool ok_, bytes memory err_) {
        Action[] memory actions = new Action[](2);
        actions[0] = _moveAction(id, to);
        actions[1] = _unlendAction(t, assets);
        bytes[] memory batches = new bytes[](1);
        batches[0] = LoanBook.batchOf(address(pair), id);
        vm.prank(_dave());
        try _p().executeFor(_dave(), _delegation(actions, address(0), 7), "", batches) returns (bytes[] memory kept) {
            LoanBook.keepAll(address(pair), kept);
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = reason;
        }
    }

    function _assertPairLots(LoanParams memory loan, uint256 x, uint256 y) internal returns (bool exercised_) {
        (bool opened, LoanId id, int24 to) = _directLoan(loan);
        if (!opened) {
            why = "Dave's loan could not be opened and moved";
            return false;
        }
        uint256 root = vm.snapshotState();
        (bool ok, bytes memory err) = _pairLot(id, to, side, x);
        assertFalse(ok, "a lot that moves a loan of a token then takes out lent capital of it is refused");
        assertEq(err, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector), "by the rule");
        vm.prank(_dave());
        LoanBook.moveLoanTick(
            _p(),
            MoveLoanTickParams({
                loanId: id, tick: to, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
            })
        );
        uint256 before = _tokenOut(side).balanceOf(_dave());
        (bool unlent,) = _unlendAssets(_dave(), side, x);
        assertTrue(unlent, "the same two actions in two transactions pass");
        assertEq(_tokenOut(side).balanceOf(_dave()) - before, x, "Dave is paid in tokens");
        _covered("after the move and the lent exit in two transactions");
        vm.revertToState(root);
        before = _tokenOut(!side).balanceOf(DAVE_WALLET);
        (ok, err) = _pairLot(id, to, !side, y);
        assertTrue(ok, string.concat("the other token's lent exit lands in the lot: ", vm.toString(err)));
        assertEq(_tokenOut(!side).balanceOf(DAVE_WALLET) - before, y, "Dave is paid the other token");
        _covered("after the lot with the other token");
        vm.revertToStateAndDelete(root);
        exercised_ = true;
    }

    function _lotScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, LoanParams memory loan, uint256 x, uint256 y) = _lotOpen(s);
        if (!ok) return false;
        uint256 root = vm.snapshotState();
        _assertRouterBatchRefused(loan, x);
        vm.revertToState(root);
        _assertRouterTwoTransactionsPass(loan, x);
        vm.revertToState(root);
        _assertRouterOtherTokenPasses(loan, y);
        vm.revertToState(root);
        factory.setLendBorrowBps(0, _pairList());
        uint256 before = _tokenOut(side).balanceOf(DAVE_WALLET);
        (bool passes, bytes memory err) = _routerBatch(loan, side, x);
        assertTrue(passes, string.concat("at a lend ratio of 0 the same batch lands: ", vm.toString(err)));
        assertEq(_tokenOut(side).balanceOf(DAVE_WALLET) - before, x, "at a lend ratio of 0 Dave is paid in tokens");
        _covered("after the batch at a lend ratio of 0");
        vm.revertToState(root);
        exercised_ = _assertPairLots(loan, x, y);
        vm.revertToStateAndDelete(root);
    }

    function _bobAloneAndAfterAlice(Shape memory s)
        internal
        returns (uint256 bobAlone_, uint256 bobAfter_, uint256 fronted_)
    {
        (bool ok, Shared memory sh) = _sharedOpen(s);
        assertTrue(ok, "the default shape opens two grown lent orders");
        assertTrue(_tighten(sh.alice, sh.bob, 6000), "the room is set short for both");
        uint256 root = vm.snapshotState();
        bobAlone_ = _handMax(bob, sh.bobId, 1);
        Exit memory a = _exit(alice, sh.aliceId, 0);
        assertTrue(a.ok, "Alice leaves whole");
        fronted_ = a.fronted;
        bobAfter_ = _handMax(bob, sh.bobId, 1);
        vm.revertToStateAndDelete(root);
    }

    function _unequalTotals(uint16 ratio) internal returns (uint256 olderFirst_, uint256 fill_, uint256 newerFirst_) {
        lendRatio = ratio;
        side = true;
        staggered = true;
        (bool ok, Shared memory sh) = _sharedOpen(_loopShape(0));
        staggered = false;
        assertTrue(ok, "the default shape opens an older and a newer lent order");
        assertTrue(_tighten(sh.alice, sh.bob, 6000), "the room is set short for both");
        Sequence memory q = _sharedMeasure(sh);
        olderFirst_ = q.alice.paid + q.bobAfter;
        fill_ = q.fillAlice + q.fillBob;
        newerFirst_ = q.bobFirst + q.aliceAfterBob;
    }

    function _lpDeposits(uint256 divisor) internal returns (bool ok_) {
        (uint256 b0, uint256 b1) = _p().previewMintBasis();
        _fund(lp2);
        vm.prank(lp2);
        try pair.mint(uint128(b0 / divisor), uint128(b1 / divisor), lp2, "") {
            ok_ = true;
        } catch { }
    }

    function _principalNeed(Shared memory sh) internal view returns (uint256 need_) {
        need_ = (sh.alice.principal + sh.bob.principal) * _p().getLendBorrowBps() / BPS;
    }

    function _creditRun(Shared memory sh, bool deposit) internal returns (bool ok_, Exit memory a_, uint256 bobAfter_) {
        if (deposit && !_lpDeposits(50)) {
            why = "the LP deposit did not land";
            return (false, a_, 0);
        }
        _covered(deposit ? "after the LP deposit that leaves a prepaid credit" : "no deposit");
        uint256 growth = sh.alice.value - sh.alice.principal + sh.bob.value - sh.bob.principal;
        if (deposit && _credit(side) < growth) {
            why = "the deposit left a prepaid credit smaller than the two orders' interest";
            return (false, a_, 0);
        }
        if (!_setHeadroom(_principalNeed(sh) + growth / 2)) {
            why = "the room under the ceiling could not be set";
            return (false, a_, 0);
        }
        uint256 credit = _credit(side);
        uint256 debt = _debt(side);
        a_ = _exit(alice, sh.aliceId, 0);
        assertTrue(a_.ok, "Alice leaves whole");
        assertEq(a_.frontDelta, int256(a_.growth), "Alice's whole interest is booked on the interest ledger");
        _covered("after Alice's exit");
        if (deposit) {
            assertEq(_credit(side), credit - a_.growth, "Alice's interest consumes the prepaid credit first");
            assertEq(_fronted(side), 0, "with a prepaid credit nothing is advanced to Alice");
            assertEq(_debt(side), debt, "with a prepaid credit Alice's interest takes no room under the ceiling");
        } else {
            assertGt(_debt(side), debt, "with no prepaid credit Alice's interest is advanced and takes room");
        }
        bobAfter_ = _handMax(bob, sh.bobId, 1);
        ok_ = true;
    }

    function _creditScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Shared memory sh) = _sharedOpen(s);
        if (!ok) return false;
        uint256 root = vm.snapshotState();
        (bool contrast, Exit memory plain, uint256 bobAfterPlain) = _creditRun(sh, false);
        vm.revertToState(root);
        (bool credited, Exit memory a, uint256 bobAfter) = _creditRun(sh, true);
        uint256 credit = _credit(side) + a.growth;
        vm.revertToStateAndDelete(root);
        if (!contrast || !credited) return false;
        console2.log(string.concat("CREDIT|", _tag(s)));
        console2.log("CREDIT|prepaid credit, alice's interest, bob's value", credit, a.growth, sh.bob.value);
        console2.log("CREDIT|bob after alice: with the credit, without it", bobAfter, bobAfterPlain);
        assertEq(bobAfter, sh.bob.value, "with a prepaid credit Bob still leaves whole after Alice");
        assertLt(bobAfterPlain, sh.bob.value, "without it Alice's advanced interest leaves Bob short");
        assertEq(plain.growth, a.growth, "the same interest in both runs");
        exercised_ = true;
    }

    function _quickRates() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _p(), isToken0: side });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _borrowFarFromLiquidation(uint256 target) internal returns (bool reached_) {
        _borrowFarBand(target, _ticksFor(0.3e18));
        _borrowFarBand(target, _ticksFor(0.15e18));
        reached_ = _borrowed(side) * 2 >= target;
    }

    function _borrowFarBand(uint256 target, int24 offset) internal {
        uint256 end = uint256(int256(offset)) + LADDER_RUNGS * uint256(int256(rung));
        for (uint256 start = uint256(int256(offset)); start < end && _borrowed(side) < target; start += LADDER_RUNGS) {
            ladderStart = start;
            _borrowLadder(side, target, 1);
        }
        ladderStart = 1;
    }

    function _growTo(uint256 id, uint256 value) internal returns (bool grown_) {
        uint256 lo;
        uint256 hi = 400 days;
        for (uint256 i; i < 48 && hi - lo > 1; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            _nextBlock(mid);
            pair.updateState();
            bool reached = _value(id).value >= value;
            vm.revertToStateAndDelete(snap);
            if (reached) hi = mid;
            else lo = mid;
        }
        _nextBlock(hi);
        pair.updateState();
        grown_ = _value(id).value >= value;
    }

    function _oneExitOpen(Shape memory s, bool single) internal returns (bool ok_, OneExit memory e_) {
        _openSeasoned(s);
        _widen();
        factory.setLendBorrowBps(10_000, _pairList());
        _setLendFactor(side, 100_000);
        _quickRates();
        _fund(alice);
        e_.unit = _unit(side);
        (bool found, uint256 i) = _lentTickIndex(2, 200 * e_.unit);
        if (!found) {
            why = "no tick admits the lent orders";
            return (false, e_);
        }
        e_.tick = _orderTick(side, i);
        bool placed;
        bool placedB = true;
        if (single) {
            (placed, e_.aId) = _placeAs(carol, 100 * e_.unit, e_.tick, true);
        } else {
            (placed, e_.aId) = _placeAs(alice, 60 * e_.unit, e_.tick, true);
            (placedB, e_.bId) = _placeAs(bob, 40 * e_.unit, e_.tick, true);
        }
        if (!placed || !placedB) {
            why = "the lent orders could not be placed";
            return (false, e_);
        }
        if (!_borrowFarFromLiquidation(_cap(side) * 9 / 10)) {
            why = "the side could not be borrowed far from liquidation";
            return (false, e_);
        }
        uint256 borrowed = _borrowed(side);
        if (!_growTo(e_.aId, (single ? 110 : 66) * e_.unit)) {
            why = "the lent orders did not grow by a tenth";
            return (false, e_);
        }
        if (_borrowed(side) < borrowed) {
            why = "a loan was liquidated while the orders grew";
            return (false, e_);
        }
        if (!_setHeadroom(100 * e_.unit)) {
            why = "the room under the ceiling could not be set to the two principals";
            return (false, e_);
        }
        _tokenOut(side).mint(address(pair), 50 * e_.unit);
        e_.a = _value(e_.aId);
        if (!single) e_.b = _value(e_.bId);
        _covered("two lent orders of 60 and 40 grown by a tenth, 100 of room and 50 of free surplus");
        assertLe(_credit(side), 1, "regime: no prepaid interest credit past one wei of rounding");
        assertEq(_fronted(side), 0, "regime: nothing advanced yet");
        assertGe(_X(side), int256(50 * e_.unit), "regime: 50 of free surplus");
        ok_ = true;
    }

    function _oneExitFill(OneExit memory e) internal returns (uint256 out_) {
        uint256 advance = _p().getSurplusAdvance(side);
        (bool ok, uint256 out,) = _fillAs(e.tick, FILL_ALL);
        assertTrue(ok, "the fill of the tick lands");
        assertEq(_value(e.aId).value, 0, "the fill takes A whole");
        assertEq(_value(e.bId).value, 0, "the fill takes B whole");
        assertApproxEqAbs(out, e.a.value + e.b.value, 2, "the fill pays both orders whole");
        assertLe(_fronted(side), 3, "the principal fills the room: the fill advances only its rounding in it");
        assertApproxEqAbs(
            _p().getSurplusAdvance(side) - advance,
            e.a.value - e.a.principal + e.b.value - e.b.principal,
            4,
            "the surplus advances the interest of both orders"
        );
        _covered("after the fill of the tick");
        _assertWithinCeiling("after the fill of the tick");
        out_ = out;
    }

    function _aThenB(OneExit memory e) internal returns (uint256 total_, uint256 bRest_) {
        Exit memory a = _exit(alice, e.aId, 0);
        assertTrue(a.ok, "A leaves whole by hand");
        assertEq(a.paid, e.a.value, "A's hand cancel pays its whole value");
        assertGt(a.growth, 0, "A's exit carries interest");
        assertApproxEqAbs(a.fronted, a.growth, 1, "A's interest is advanced in the room its principal leaves");
        assertEq(int256(a.fronted), a.frontDelta, "the advanced interest is what the pool books");
        _covered("after A's hand cancel");
        _assertWithinCeiling("after A's hand cancel");
        uint256 room = _headroom();
        uint256 slice = _handMax(bob, e.bId, 1);
        Exit memory b = _exit(bob, e.bId, slice);
        assertTrue(b.ok, "B's largest hand cancel after A lands");
        assertApproxEqAbs(b.principal, room, 2, "B's principal takes the room A left");
        assertLe(b.frontDelta, 3, "B's principal fills the room: the surplus advances its interest");
        bRest_ = _value(e.bId).value;
        assertGt(bRest_, 0, "the rest of B waits in its order");
        assertApproxEqAbs(bRest_ + b.paid, e.b.value, 2, "what B could not take stays in its order");
        _covered("after B's largest hand cancel");
        _assertWithinCeiling("after B's largest hand cancel");
        total_ = a.paid + b.paid;
        console2.log("ONE EXIT|A out, room left after A, B out", a.paid, room, b.paid);
    }

    function _singleByHand(OneExit memory e) internal returns (uint256 paid_) {
        uint256 advance = _p().getSurplusAdvance(side);
        Exit memory c = _exit(carol, e.aId, 0);
        assertTrue(c.ok, "the single order of the whole tick leaves whole by hand");
        assertEq(c.paid, e.a.value, "its hand cancel pays its whole value");
        assertLe(_fronted(side), 3, "its principal fills the room: its hand cancel advances only rounding in it");
        assertApproxEqAbs(
            _p().getSurplusAdvance(side) - advance, e.a.value - e.a.principal, 4, "the surplus advances its interest"
        );
        _covered("after the hand cancel of the single order");
        _assertWithinCeiling("after the hand cancel of the single order");
        paid_ = c.paid;
    }

    function _oneExitTwoOrders(Shape memory s, OneExitRun memory r) internal returns (bool ok_) {
        OneExit memory e;
        (ok_, e) = _oneExitOpen(s, false);
        if (!ok_) return false;
        r.unit = e.unit;
        uint256 built = vm.snapshotState();
        r.fill = _oneExitFill(e);
        vm.revertToState(built);
        (r.aThenB, r.bRest) = _aThenB(e);
        vm.revertToStateAndDelete(built);
    }

    function _oneExitSingleOrder(Shape memory s, OneExitRun memory r) internal returns (bool ok_) {
        OneExit memory e;
        (ok_, e) = _oneExitOpen(s, true);
        if (ok_) r.byHand = _singleByHand(e);
    }

    function _oneExitScenario(Shape memory s) internal returns (bool exercised_) {
        OneExitRun memory r;
        uint256 root = vm.snapshotState();
        if (!_oneExitTwoOrders(s, r)) return false;
        vm.revertToState(root);
        if (!_oneExitSingleOrder(s, r)) return false;
        vm.revertToStateAndDelete(root);
        console2.log(string.concat("ONE EXIT|", _tag(s)));
        console2.log("ONE EXIT|fill of the tick, single order by hand, A then B", r.fill, r.byHand, r.aThenB);
        console2.log("ONE EXIT|rest of B", r.bRest);
        assertApproxEqRel(r.fill, 110 * r.unit, ONE_EXIT_PRECISION, "one exit of the whole tick pays 110");
        assertApproxEqAbs(r.byHand, r.fill, 4, "the single order of 100 + 10 by hand pays what the tick's fill pays");
        assertApproxEqRel(r.aThenB, 1034 * r.unit / 10, ONE_EXIT_PRECISION, "A then B by hand pays 103.4");
        assertApproxEqRel(r.bRest, 66 * r.unit / 10, ONE_EXIT_PRECISION, "6.6 of B wait in its order");
        assertApproxEqAbs(r.aThenB + r.bRest, r.fill, 4, "nobody loses: what A then B leave out stays in B's order");
        exercised_ = true;
    }

    function _capEdgeOpen(Shape memory s) internal returns (bool ok_, OneExit memory e_) {
        _openSeasoned(s);
        _widen();
        factory.setLendBorrowBps(lendRatio, _pairList());
        _setLendFactor(side, 100_000);
        uint256 size = _reserve(side) / 400;
        (bool found, uint256 i) = _lentTickIndex(2, 2 * size);
        if (!found) {
            why = "no tick admits the lent order";
            return (false, e_);
        }
        e_.tick = _orderTick(side, i);
        _borrowUpTo(side, _cap(side) * 6 / 10);
        bool placed;
        (placed, e_.aId) = _placeAs(bob, size, e_.tick, true);
        if (!placed) {
            why = "the lent order could not be placed";
            return (false, e_);
        }
        _nextBlock(20 days);
        pair.updateState();
        e_.a = _value(e_.aId);
        if (e_.a.value <= e_.a.principal) {
            why = "the lent order did not grow";
            return (false, e_);
        }
        _tokenOut(side).mint(address(pair), 2 * (e_.a.value - e_.a.principal) + 2 * _minAmount(side));
        ok_ = true;
    }

    function _wholeExitCapDrop(OneExit memory e) internal returns (bool ok_, uint256 drop_) {
        uint256 snap = vm.snapshotState();
        uint256 cap = _cap(side);
        (ok_,,) = _cancel(bob, e.aId, 0, true);
        drop_ = cap - _cap(side);
        vm.revertToStateAndDelete(snap);
    }

    function _capEdgeScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, OneExit memory e) = _capEdgeOpen(s);
        if (!ok) return false;
        (bool whole, uint256 drop) = _wholeExitCapDrop(e);
        if (!whole || drop == 0 || !_setHeadroom(drop - 1)) {
            why = "the room could not be set one wei short of the whole exit";
            return false;
        }
        _covered("one lent order, the room one wei short of its whole exit, a surplus that covers its interest");
        uint256 snap = vm.snapshotState();
        (bool wholeAtEdge,, bytes4 err) = _cancel(bob, e.aId, 0, true);
        vm.revertToState(snap);
        assertFalse(wholeAtEdge, "one wei short of room, the whole hand cancel is refused");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "it is refused for room");
        uint256 hand = _handMax(bob, e.aId, 1);
        (bool filled,,) = _fillAs(e.tick, FILL_ALL);
        assertTrue(filled, "the fill of the tick lands one wei short of room");
        uint256 rest = _value(e.aId).value;
        _covered("after the fill one wei short of room");
        _assertWithinCeiling("after the fill one wei short of room");
        vm.revertToStateAndDelete(snap);
        uint256 sharePrice = e.a.value.divUp(e.a.shares);
        console2.log(string.concat("CAP EDGE|", _tag(s)));
        console2.log("CAP EDGE|value, largest hand cancel, fill", e.a.value, hand, e.a.value - rest);
        console2.log("CAP EDGE|rest after the fill, minimum, one share price", rest, _minAmount(side), sharePrice);
        assertGt(rest, 0, "the fill does not take the order whole either");
        assertLe(e.a.value - rest, hand + sharePrice + 2, "the fill takes at most one share price and 2 wei more");
        exercised_ = true;
    }

    function _parkedOneExitOpen(Shape memory s) internal returns (bool ok_, OneExit memory e_) {
        _openFresh(s, 1000, 500);
        _leaveGenesis();
        _widen();
        _setLendFactor(true, 20_000);
        _setLendFactor(false, 20_000);
        if (!_oneTickLoan()) {
            why = "no one-tick loan opened on the side";
            return (false, e_);
        }
        if (!_drainToRatio(GATE_RATIO_WAD)) {
            why = "the side could not be drained";
            return (false, e_);
        }
        factory.setBorrowLimitBps(9999, _pairList());
        e_.tick = side ? _spotTick() - 3 : _spotTick() + 3;
        uint256 size = FixedPointMathLib.min(_availableLentOrder(e_.tick, side) / 2, _reserve(side) / 4);
        if (size < 1000 * _minAmount(side) || _lend(theLender, side, size) == 0) {
            why = "the lender and the lent orders do not fit";
            return (false, e_);
        }
        _fund(alice);
        (bool placedA, uint256 aId) = _placeAs(alice, size * 3 / 5, e_.tick, true);
        (bool placedB, uint256 bId) = _placeAs(bob, size * 2 / 5, e_.tick, true);
        if (!placedA || !placedB) {
            why = "the lent orders could not be placed";
            return (false, e_);
        }
        (e_.aId, e_.bId) = (aId, bId);
        _nextBlock(7 days);
        pair.updateState();
        if (!_parks()) {
            why = "the liquidation walk does not park the side";
            return (false, e_);
        }
        e_.a = _value(e_.aId);
        e_.b = _value(e_.bId);
        if (e_.a.value <= e_.a.principal || e_.b.value <= e_.b.principal) {
            why = "the lent orders did not grow";
            return (false, e_);
        }
        uint256 growth = e_.a.value - e_.a.principal + e_.b.value - e_.b.principal;
        _tokenOut(side).mint(address(pair), 2 * growth + 2 * _minAmount(side));
        _covered("two lent orders of 60 and 40 on a parked side, a surplus that covers their interest");
        ok_ = true;
    }

    function _parkedHandExit(address who, uint256 id) internal returns (uint256 paid_) {
        Exit memory x = _exit(who, id, _handMax(who, id, 1));
        assertTrue(x.ok, "a lent order leaves by hand while a liquidation waits");
        assertEq(x.frontDelta, 0, "while a liquidation waits a hand cancel advances nothing: no room is taken");
        _covered("after a hand cancel while a liquidation waits");
        paid_ = x.paid;
    }

    function _parkedOneExitScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, OneExit memory e) = _parkedOneExitOpen(s);
        if (!ok) return false;
        uint256 root = vm.snapshotState();
        int128 front = _p().getFrontedYield(side);
        (bool filled, uint256 fill,) = _fillAs(e.tick, FILL_ALL);
        assertTrue(filled, "the fill of the tick lands while a liquidation waits");
        assertEq(_p().getFrontedYield(side), front, "while a liquidation waits the fill advances nothing");
        _covered("after the fill of the tick while a liquidation waits");
        vm.revertToState(root);
        uint256 aThenB = _parkedHandExit(alice, e.aId) + _parkedHandExit(bob, e.bId);
        vm.revertToStateAndDelete(root);
        console2.log(string.concat("ONE EXIT PARKED|", _tag(s)));
        console2.log("ONE EXIT PARKED|fill of the tick, A then B by hand", fill, aThenB);
        assertApproxEqAbs(fill, e.a.value + e.b.value, 2, "while a liquidation waits the fill pays both orders whole");
        assertApproxEqAbs(aThenB, fill, 2, "while a liquidation waits A then B by hand pay what the tick's fill pays");
        exercised_ = true;
    }

    function _sideCensus(function(Shape memory) internal returns (bool) scenario, string memory name, uint256 extra)
        internal
        returns (uint256 exercised_)
    {
        side = true;
        exercised_ = _census(scenario, string.concat(name, ", token0"), extra);
        side = false;
        exercised_ += _census(scenario, string.concat(name, ", token1"), extra);
        side = true;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLentExitsTest is HumanSpecLentExitsFixture {
    using FixedPointMathLib for uint256;

    struct Cut {
        uint256 asked;
        uint256 paid;
        uint256 lost;
        uint256 burned;
    }

    struct Slices {
        bool afterFill;
        uint256 exercised;
        uint256 exits;
        uint256 pastOneWei;
        uint256 mostUnderAsk;
        uint256 mostLostPastPaid;
        uint256 mostUnderBurned;
        uint256 aboveAsk;
        uint256 aboveLost;
    }

    uint256 internal constant SLICE_SHAPES = 8 * CURVES;

    uint256 internal constant SLICES_PER_ORDER = 16;

    function test_lentExitOrder_oneExitPays110_aThenBByHandPays103point4_theRestOfBWaits_everyCurve() public {
        assertEq(
            _sideCensus(_oneExitScenario, "one exit against A then B", 0),
            16,
            "the example is reached on the eight curves whose loans carry a tenth of interest, both tokens"
        );
    }

    function test_lentExit_oneWeiShortOfRoom_theFillTakesAtMostOneSharePriceAndTwoWeiPastTheHand_everyCurve() public {
        uint256 exercised;
        for (uint256 r; r < 2; ++r) {
            lendRatio = _ratioAt(r);
            exercised += _sideCensus(
                _capEdgeScenario, string.concat("cap edge, lend ratio ", vm.toString(lendRatio)), 0
            );
        }
        assertEq(exercised, 36, "the edge is reached on nine curves, both tokens, lend ratios 1 and 100");
    }

    function test_lentExitOrder_whileALiquidationWaits_aThenBByHandPayWhatTheFillPays_everyCurve() public {
        assertEq(
            _sideCensus(_parkedOneExitScenario, "one exit against A then B, a liquidation waiting", 0),
            14,
            "a liquidation waits on seven curves, both tokens"
        );
    }

    function test_lentExitRoom_handExitsFirstCome_frontedInterestShrinksTheNext_fillProRata_defaultRatio_everyCurve()
        public
    {
        lendRatio = 9000;
        assertEq(
            _sideCensus(_roomScenario, "room, default lend ratio", 0),
            18,
            "the short room is reached on the nine curves that admit lent orders, both tokens"
        );
    }

    function test_lentExitRoom_handExitsFirstCome_frontedInterestShrinksTheNext_fillProRata_ratioBounds_everyCurve()
        public
    {
        uint256 exercised;
        for (uint256 r; r < 4; ++r) {
            if (r == 2) continue;
            lendRatio = _ratioAt(r);
            exercised += _sideCensus(_roomScenario, string.concat("room, lend ratio ", vm.toString(lendRatio)), 0);
        }
        assertEq(exercised, 54, "the short room is reached on nine curves, both tokens, three ratios");
    }

    function testFuzz_lentExitRoom_handExitsFirstCome_frontedInterestShrinksTheNext_fillProRata(uint256 seed) public {
        side = (seed >> 100) % 2 == 0;
        lendRatio = _ratioAt(seed >> 104);
        _roomScenario(_seededShape(seed));
    }

    function test_lentExitRoom_equalInterest_handExitsUnderTheFillByOneWeiPerExit_poolNeverShort_pinnedShape() public {
        side = (ROUNDING_SEED >> 100) % 2 == 0;
        lendRatio = _ratioAt(ROUNDING_SEED >> 104);
        (bool ok, Shared memory sh) = _sharedOpen(_seededShape(ROUNDING_SEED));
        assertTrue(ok, "the shape opens two lent orders of equal interest on one tick");
        assertTrue(_tighten(sh.alice, sh.bob, 6000), "the room is set short for both");
        _assertOwnerlessCovered("before the exits");
        uint256 root = vm.snapshotState();
        uint256 hand = _exit(alice, sh.aliceId, sh.alice.value).paid;
        _assertOwnerlessCovered("after Alice's exit");
        hand += _exit(bob, sh.bobId, _handMax(bob, sh.bobId, 1)).paid;
        _assertOwnerlessCovered("after Bob's exit");
        _covered("after the two hand exits");
        vm.revertToState(root);
        (bool filled, uint256 out,) = _fillAs(sh.tick, FILL_ALL);
        assertTrue(filled, "the fill of the shared tick lands");
        uint256 fillView = sh.alice.value - _value(sh.aliceId).value + sh.bob.value - _value(sh.bobId).value;
        _assertOwnerlessCovered("after the fill");
        _covered("after the fill");
        vm.revertToStateAndDelete(root);
        assertEq(hand, 3_111_299_878, "the two hand exits pay 3,111.299878");
        assertEq(fillView, 3_111_299_880, "the fill takes 3,111.299880 off the two orders' values");
        assertEq(out - sh.carolValue, 3_111_299_876, "and delivers 3,111.299876 for them");
        assertEq(hand + 2, fillView, "the hand exits stay one wei per exit under the fill");
    }

    function test_lentExitRoom_atLendRatioZero_frontedInterestStillShrinksTheNext_fillEqualsHand_everyCurve() public {
        lendRatio = 0;
        assertEq(
            _sideCensus(_roomAtRatioZeroScenario, "room, lend ratio 0", 0),
            18,
            "at a lend ratio of 0 Alice weighs on Bob on the nine curves that admit lent orders, both tokens"
        );
        lendRatio = 0;
        side = true;
        (uint256 bobAlone, uint256 bobAfter, uint256 fronted) = _bobAloneAndAfterAlice(_loopShape(0));
        uint256 unit = _unit(true);
        console2.log(
            "ROOM|lend ratio 0, default shape: bob alone, bob after alice, alice's interest",
            bobAlone,
            bobAfter,
            fronted
        );
        assertEq(bobAlone * 1000 / unit, 5_361_130, "Bob alone takes 5,361.13");
        assertEq(bobAfter * 1000 / unit, 1_072_226, "after Alice, Bob takes 1,072.23");
        assertEq(fronted * 1000 / unit, 17_191, "the pool advances Alice 17.19 of interest");
        assertLt(bobAfter, bobAlone, "Alice's exit weighs on Bob's");
    }

    function test_lentOrders_roomBound_unequalInterest_handTotalDependsOnWhoLeavesFirst_fillInBetween_defaultShape()
        public
    {
        uint256 snap = vm.snapshotState();
        (uint256 olderFirst, uint256 fill, uint256 newerFirst) = _unequalTotals(9000);
        uint256 unit = _unit(true);
        vm.revertToState(snap);
        console2.log("STAGGERED|lend ratio 9000: older first, fill, newer first", olderFirst, fill, newerFirst);
        assertLt(olderFirst, fill, "lend ratio 0.9: the fill takes more than the hand exits with the older order first");
        assertLt(fill, newerFirst, "lend ratio 0.9: and less than with the newer order first");
        assertEq(olderFirst * 1000 / unit, 6_448_014, "lend ratio 0.9: 6,448.01 with the older order first");
        assertEq(fill * 1000 / unit, 6_449_165, "lend ratio 0.9: 6,449.17 by the fill");
        assertEq(newerFirst * 1000 / unit, 6_450_311, "lend ratio 0.9: 6,450.31 with the newer order first");
        (olderFirst, fill, newerFirst) = _unequalTotals(0);
        vm.revertToStateAndDelete(snap);
        console2.log("STAGGERED|lend ratio 0: older first, fill, newer first", olderFirst, fill, newerFirst);
        assertLt(olderFirst, fill, "lend ratio 0: the fill takes more than the hand exits with the older order first");
        assertLt(fill, newerFirst, "lend ratio 0: and less than with the newer order first");
        assertEq(olderFirst * 1000 / unit, 4_524_436, "lend ratio 0: 4,524.44 with the older order first");
        assertEq(fill * 1000 / unit, 6_449_015, "lend ratio 0: 6,449.02 by the fill");
        assertEq(newerFirst * 1000 / unit, 7_732_067, "lend ratio 0: 7,732.07 with the newer order first");
    }

    function testFuzz_lentOrders_roomBound_unequalInterest_fillTakesAtLeastTheLowerHandTotal(uint256 seed) public {
        side = (seed >> 100) % 2 == 0;
        uint16[4] memory ratios = [uint16(0), 1, 100, 9000];
        lendRatio = ratios[(seed >> 104) % 4];
        _staggeredRun(_seededShape(seed), false);
    }

    function _handPairAtTheCeiling(Shared memory sh, bool aliceFirst) internal returns (uint256 total_) {
        (address first, uint256 firstId, address second, uint256 secondId) =
            aliceFirst ? (alice, sh.aliceId, bob, sh.bobId) : (bob, sh.bobId, alice, sh.aliceId);
        Exit memory a = _exit(first, firstId, _handMax(first, firstId, sh.res));
        Exit memory b = _exit(second, secondId, _handMax(second, secondId, sh.res));
        assertTrue(a.ok && b.ok, "both hand exits land");
        _covered("after both hand exits");
        _assertOwnerlessCovered("after both hand exits");
        assertEq(_cap(side), _debt(side), "the hand exits leave the side exactly at its ceiling");
        total_ = a.paid + b.paid;
    }

    function _lentFillAtTheCeiling(Shared memory sh) internal returns (uint256 total_) {
        (bool ok,,) = _fillAs(sh.tick, FILL_ALL);
        assertTrue(ok, "the fill of the shared tick lands");
        _covered("after the fill of the shared tick");
        _assertOwnerlessCovered("after the fill of the shared tick");
        assertEq(_cap(side), _debt(side), "the fill leaves the side exactly at its ceiling");
        total_ = sh.alice.value - _value(sh.aliceId).value + sh.bob.value - _value(sh.bobId).value;
    }

    function test_lentOrders_roomBound_creditBetweenTheHandOrdersInterest_fillTakesMoreThanEither_sameCeiling() public {
        uint256 seed = 5_905_752_796_908_453_796_860_705_711_696_847_308_760_710_504_569_333_429_268_843_107_156;
        side = (seed >> 100) % 2 == 0;
        uint16[4] memory ratios = [uint16(0), 1, 100, 9000];
        lendRatio = ratios[(seed >> 104) % 4];
        staggered = true;
        (bool ok, Shared memory sh) = _sharedOpen(_seededShape(seed));
        staggered = false;
        assertTrue(ok, "two lent orders grow unequally on one tick");
        assertTrue(_tighten(sh.alice, sh.bob, 6000), "the room is set short for both");
        uint256 root = vm.snapshotState();
        uint256 aliceFirst = _handPairAtTheCeiling(sh, true);
        vm.revertToState(root);
        uint256 bobFirst = _handPairAtTheCeiling(sh, false);
        vm.revertToState(root);
        uint256 fill = _lentFillAtTheCeiling(sh);
        vm.revertToStateAndDelete(root);
        assertEq(aliceFirst, 3_137_960_011_879_653_239_613, "Alice then Bob by hand take out 3,137.96");
        assertEq(bobFirst, 3_134_669_940_942_458_691_369, "Bob then Alice by hand take out 3,134.67");
        assertEq(fill, 3_138_512_153_525_113_582_930, "the fill takes out 3,138.51");
        assertGt(fill, aliceFirst, "the fill takes out more than the better hand order");
    }

    function test_lentOrders_roomBound_unequalInterest_creditCoversBoth_theNewerOrderFirstLeavesLessOut() public {
        lendRatio = 9000;
        Shape memory s = _seededShape(CREDIT_SEED);
        staggered = true;
        (bool ok, Shared memory sh) = _sharedOpen(s);
        staggered = false;
        assertTrue(ok, "the shape opens an older and a newer lent order");
        assertTrue(_tighten(sh.alice, sh.bob, 6000), "the room is set short for both");
        Sequence memory q = _sharedMeasure(sh);
        _logShared(s, sh, q);
        int256 front = _p().getFrontedYield(side);
        assertLe(front + q.alice.frontDelta, 0, "the prepaid credit pays all of Alice's interest when she goes first");
        assertLe(front + q.bob.frontDelta, 0, "and all of Bob's when he goes first");
        assertEq(q.debtRise, 0, "Alice's first exit fronts no interest into the room");
        uint256 olderFirst = q.alice.paid + q.bobAfter;
        uint256 fill = q.fillAlice + q.fillBob;
        uint256 newerFirst = q.bobFirst + q.aliceAfterBob;
        uint256 unit = _unit(side);
        console2.log("STAGGERED|credit covers both: older first, fill, newer first", olderFirst, fill, newerFirst);
        assertLt(newerFirst, fill, "the fill takes more than the hand exits with the newer order first");
        assertLt(fill, olderFirst, "and less than with the older order first");
        assertEq(olderFirst * 1000 / unit, 6_499_497, "6,499.50 with the older order first");
        assertEq(fill * 1000 / unit, 6_489_194, "6,489.19 by the fill");
        assertEq(newerFirst * 1000 / unit, 6_478_892, "6,478.89 with the newer order first");
    }

    function test_lentExitRoom_prepaidInterestCredit_aliceConsumesItFirst_takesNoRoom_everyCurve() public {
        lendRatio = 9000;
        assertGt(_sideCensus(_creditScenario, "prepaid interest credit", 0), 0, "no shape held a prepaid credit");
    }

    function testFuzz_lentExitRoom_prepaidInterestCredit_aliceConsumesItFirst_takesNoRoom(uint256 seed) public {
        side = (seed >> 100) % 2 == 0;
        lendRatio = _ratioAt(seed >> 104);
        _creditScenario(_seededShape(seed));
    }

    function test_lentExitRoom_olderOrderFirst_leavesLessOut_fillTakesAtLeastTheLowerHandTotal_everyCurve() public {
        uint256 exercised;
        uint16[3] memory ratios = [uint16(0), 1, 9000];
        for (uint256 r; r < 3; ++r) {
            lendRatio = ratios[r];
            exercised += _sideCensus(
                _staggeredScenario, string.concat("room, older order first, lend ratio ", vm.toString(lendRatio)), 0
            );
        }
        assertEq(exercised, 54, "the short room is reached on nine curves, both tokens, three ratios");
    }

    function test_lentExitRoom_swapThroughTwoTicks_theFirstTickWeighsOnTheSecond_everyCurve() public {
        lendRatio = 9000;
        uint256 exercised = _sideCensus(_twoTicksScenario, "two ticks in one swap, 1 % ticks", 0);
        tierOverride = 100;
        exercised += _sideCensus(_twoTicksScenario, "two ticks in one swap, 0.01 % ticks", 0);
        tierOverride = 0;
        assertGt(exercised, 0, "no shape reached the two ticks");
    }

    function testFuzz_lentExitRoom_swapThroughTwoTicks_theFirstTickWeighsOnTheSecond(uint256 seed) public {
        side = (seed >> 100) % 2 == 0;
        lendRatio = _ratioAt(seed >> 104);
        _twoTicksScenario(_seededShape(seed));
    }

    function test_lentFill_partialTakesTheWholeRoomToTheWei_growthFreeAndGrown_everyCurve() public {
        uint256 exercised;
        for (uint256 r = 1; r < 4; ++r) {
            lendRatio = _ratioAt(r);
            exercised += _sideCensus(_partialFreshScenario, "partial fill, growth-free", 0);
            exercised += _sideCensus(_partialGrownScenario, "partial fill, grown", 0);
        }
        assertGt(exercised, 0, "no shape reached a room-bound partial fill");
    }

    function testFuzz_lentFill_partialTakesTheWholeRoomToTheWei(uint256 seed) public {
        side = (seed >> 100) % 2 == 0;
        lendRatio = _ratioAt(1 + (seed >> 104) % 3);
        _partialFillScenario(_seededShape(seed), (seed >> 108) % 2 == 0);
    }

    function test_lentFill_wholeKeepsTheRoundingDustInThePool_sideNeverPastItsCeiling_everyCurve() public {
        Tally memory t;
        for (uint256 i; i < 2 * CURVES; ++i) {
            side = i < CURVES;
            lendRatio = _ratioAt(1 + i % 3);
            Shape memory s = _loopShape(i % CURVES);
            uint256 snap = vm.snapshotState();
            why = "";
            bool ok = _wholeFillScenario(s, i % 2 == 0, t);
            string memory reason = why;
            vm.revertToState(snap);
            console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", "whole fill|", _tag(s), "|", reason));
            if (ok) ++t.exercised;
        }
        console2.log("WHOLE|exercised, with dust", t.exercised, t.dust);
        assertGt(t.exercised, 0, "no shape reached a whole fill");
    }

    function test_lentFill_atTheCustodyEdge_takesWholeOnlyWithRoomForTheDust_ratioOne_everyCurve() public {
        lendRatio = 10_000;
        assertGt(_sideCensus(_dustEdgeScenario, "custody edge", 0), 0, "no shape reached the custody edge");
    }

    function test_lentExit_whileALiquidationIsSkipped_fillCancelUnlendAndQuoteTakeTheSameAmount_everyCurve() public {
        Tally memory t;
        for (uint256 i; i < 2 * CURVES; ++i) {
            side = i < CURVES;
            Shape memory s = _loopShape(i % CURVES);
            uint256 snap = vm.snapshotState();
            why = "";
            bool ok = _parkedScenario(s, t);
            string memory reason = why;
            vm.revertToState(snap);
            console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", "parked doors|", _tag(s), "|", reason));
            if (ok) ++t.exercised;
        }
        console2.log("PARKED|exercised, grown orders, paid whole", t.exercised, t.grown, t.whole);
        assertGt(t.exercised, 0, "no shape parked");
    }

    function testFuzz_lentExit_whileALiquidationIsSkipped_fillCancelUnlendAndQuoteTakeTheSameAmount(uint256 seed)
        public
    {
        Tally memory t;
        side = (seed >> 100) % 2 == 0;
        _parkedScenario(_seededShape(seed), t);
    }

    function test_fillTick_nearlyEmptyPool_refusedOnlyForTheFeeThatWouldUnpriceIt_everyCurve() public {
        Tally memory t;
        uint256[4] memory sizes = [uint256(500), 500, 2000, 10_000];
        for (uint256 i; i < 8 * CURVES; ++i) {
            side = (i / CURVES) % 2 == 0;
            costlyGenesis = i >= 2 * CURVES;
            Shape memory s = _loopShape(i % CURVES);
            uint256 snap = vm.snapshotState();
            why = "";
            bool ok = _emptyScenario(s, sizes[i / (2 * CURVES)], t);
            string memory reason = why;
            vm.revertToState(snap);
            console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", "nearly empty|", _tag(s), "|", reason));
            if (ok) ++t.exercised;
        }
        console2.log("EMPTY|exercised, fills refused, swaps refused", t.exercised, t.fillRefusals, t.swapRefusals);
        console2.log("EMPTY|shapes where an orders-only swap was reached, leftovers that still price", t.grown, t.whole);
        assertGt(t.exercised, 0, "no shape emptied");
        assertGt(t.fillRefusals + t.swapRefusals, 0, "no fill met the fee that would make the pool unpriceable");
    }

    function testFuzz_fillTick_nearlyEmptyPool_refusedOnlyForTheFeeThatWouldUnpriceIt(uint256 seed) public {
        Tally memory t;
        side = (seed >> 100) % 2 == 0;
        costlyGenesis = (seed >> 120) % 2 == 0;
        _emptyScenario(_seededShape(seed), bound(seed >> 104, 100, 10_000), t);
    }

    function test_fillTick_nearlyEmptyPool_ordersOnlySwapKeepsTheOrderMinimum_followsTheFeeRule() public {
        uint256 seed =
            80_433_487_057_844_903_220_098_900_740_984_534_558_941_968_197_838_997_353_612_973_659_090_747_117_241;
        Tally memory t;
        side = (seed >> 100) % 2 == 0;
        costlyGenesis = (seed >> 120) % 2 == 0;
        assertTrue(_emptyScenario(_seededShape(seed), bound(seed >> 104, 100, 10_000), t), "every LP leaves");
        assertEq(t.grown, 1, "an orders-only swap that keeps the order minimum is reached");
    }

    function test_routerLot_borrowThenLentExitOfThatToken_refused_twoTransactionsPass_otherTokenPasses_everyCurve()
        public
    {
        assertGt(_sideCensus(_lotScenario, "borrow then lent exit in one batch", 0), 0, "no shape reached the batch");
    }

    function testFuzz_routerLot_borrowThenLentExitOfThatToken_refused_twoTransactionsPass_otherTokenPasses(uint256 seed)
        public
    {
        side = (seed >> 100) % 2 == 0;
        _lotScenario(_seededShape(seed));
    }

    function _ledger() internal view returns (Ledger memory l_) {
        l_ = side ? pair.ledger0() : pair.ledger1();
    }

    function _sharesValue(uint256 shares) internal view returns (uint256 value_) {
        (address s0, address s1) = _p().getSupplyTokens();
        value_ = IUniPoolSupplyToken(side ? s0 : s1).convertToAssets(shares);
    }

    function _sliceShape(uint256 i) internal pure returns (Shape memory s_) {
        uint8 decimals = (i / (4 * CURVES)) % 2 == 0 ? 6 : 18;
        s_ = Shape({ tier: 10_000, curve: i % CURVES, fee: uint8(i % 4), decimals0: decimals, decimals1: decimals });
    }

    function _settled() internal returns (bool settled_) {
        for (uint256 i; i < 8 && !settled_; ++i) {
            bytes32 before = keccak256(abi.encode(pair.ledger0(), pair.ledger1()));
            try pair.stabilize() { }
            catch {
                break;
            }
            settled_ = keccak256(abi.encode(pair.ledger0(), pair.ledger1())) == before;
        }
        if (!settled_) why = "the liquidations the exits would run first do not settle";
    }

    function _fillPart(Shared memory sh) internal returns (bool filled_) {
        (,, uint256 used) = _quotedUse(sh.tick);
        (filled_,,) = _fillAs(sh.tick, uint128(used * 2 / 3));
        uint256 left = _value(sh.bobId).value;
        filled_ = filled_ && left != 0 && left < sh.bob.value;
        if (!filled_) why = "the fill did not take part of the lent orders";
    }

    function _slice(address who, uint256 id, uint256 asked) internal returns (Cut memory c_) {
        int24 tick = OrderBook.getOrder(_p(), id).tick;
        c_.asked = asked;
        c_.lost = _value(id).value;
        c_.burned = _p().getExecBucket(tick, side).restingShares;
        uint256 total = _ledger().totalSupplyShares;
        uint256 held = _tokenOut(side).balanceOf(who);
        (bool ok, uint256 paid,) = _cancel(who, id, asked, true);
        assertTrue(ok, "a partial lent exit under the largest the hand admits was refused");
        c_.paid = _tokenOut(side).balanceOf(who) - held;
        assertEq(c_.paid, paid, "a partial lent exit pays the maker what it returns");
        c_.lost -= _value(id).value;
        c_.burned -= _p().getExecBucket(tick, side).restingShares;
        assertEq(total - _ledger().totalSupplyShares, c_.burned, "a partial lent exit burned more than its own shares");
        c_.burned = _sharesValue(c_.burned);
        _check("after a partial lent exit");
    }

    function _judge(Slices memory t, Cut memory c) internal pure {
        uint256 underAsk = c.asked.zeroFloorSub(c.paid);
        uint256 lostPastPaid = c.lost.zeroFloorSub(c.paid);
        assertLe(c.paid, c.burned, "a partial lent exit paid past the value of the shares it burned");
        assertLe(underAsk, t.afterFill ? 3 : 2, "a partial lent exit paid more than its roundings under its ask");
        assertLe(lostPastPaid, t.afterFill ? 3 : 2, "a partial lent exit cost its order more than its roundings");
        ++t.exits;
        if (underAsk > 1 || lostPastPaid > 1) ++t.pastOneWei;
        if (underAsk > t.mostUnderAsk) t.mostUnderAsk = underAsk;
        if (lostPastPaid > t.mostLostPastPaid) t.mostLostPastPaid = lostPastPaid;
        if (c.burned - c.paid > t.mostUnderBurned) t.mostUnderBurned = c.burned - c.paid;
        if (c.paid > c.asked) ++t.aboveAsk;
        if (c.paid > c.lost) ++t.aboveLost;
    }

    function _sliceGrid(Slices memory t, address who, uint256 id, uint256 n, uint256 salt) internal {
        uint256 lo = _minAmount(side);
        uint256 value = _value(id).value;
        if (value <= 3 * lo) return;
        uint256 hi = FixedPointMathLib.min(_handMax(who, id, 1), value - 2 * lo);
        if (hi <= lo + 1) return;
        for (uint256 i; i < n; ++i) {
            uint256 snap = vm.snapshotState();
            _judge(t, _slice(who, id, lo + uint256(keccak256(abi.encode(salt, i))) % (hi - lo)));
            vm.revertToStateAndDelete(snap);
        }
    }

    function _sliceScenario(Shape memory s, uint256 n, uint256 salt, Slices memory t)
        internal
        returns (bool exercised_)
    {
        (bool ok, Shared memory sh) = _sharedOpen(s);
        if (!ok || (t.afterFill && !_fillPart(sh)) || !_settled()) return false;
        uint256 exits = t.exits;
        uint256 root = vm.snapshotState();
        _sliceGrid(t, bob, sh.bobId, n, salt);
        vm.revertToState(root);
        uint256 aliceSalt;
        unchecked {
            aliceSalt = salt + 1;
        }
        _sliceGrid(t, alice, sh.aliceId, n / 2, aliceSalt);
        vm.revertToStateAndDelete(root);
        exercised_ = t.exits > exits;
        if (!exercised_) why = "no partial exit fits between the order minimum and the order's value";
    }

    function _sliceCase(uint256 i, Slices memory t) internal {
        side = (i / (2 * CURVES)) % 2 == 0;
        lendRatio = _ratioAt(i);
        why = "";
        Shape memory s = _sliceShape(i);
        uint256 freePointer = FrameMemory.mark();
        uint256 snap = vm.snapshotState();
        bool ok = _sliceScenario(s, SLICES_PER_ORDER, uint256(keccak256(abi.encode(i, t.afterFill, staggered))), t);
        string memory reason = ok ? "" : string.concat("|", why);
        vm.revertToStateAndDelete(snap);
        console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", "partial lent exits|", _tag(s), reason));
        if (ok) ++t.exercised;
        FrameMemory.release(freePointer);
    }

    function _sliceMatrix(Slices memory t, string memory name) internal {
        for (uint256 i; i < SLICE_SHAPES; ++i) {
            _sliceCase(i, t);
        }
        console2.log(string.concat("SLICES|", name));
        console2.log("SLICES|shapes exercised, partial exits, past one wei", t.exercised, t.exits, t.pastOneWei);
        console2.log(
            "SLICES|most under the ask, most lost past the payment, most under the burned shares",
            t.mostUnderAsk,
            t.mostLostPastPaid,
            t.mostUnderBurned
        );
        console2.log("SLICES|paid above the ask, paid above the value lost", t.aboveAsk, t.aboveLost);
        assertGt(t.pastOneWei, 0, "no partial lent exit went past one wei: a second rounding is never exercised");
    }

    function _pinSlices(Slices memory t, uint256 lostPastPaid) internal pure {
        assertEq(t.exercised, 72, "partial lent exits reach nine curves, both tokens, 6 and 18 decimals");
        assertEq(t.exits, 1728, "the partial lent exits judged moved");
        assertEq(t.mostUnderAsk, 2, "the largest shortfall under the ask moved");
        assertEq(t.mostLostPastPaid, lostPastPaid, "the largest value an order lost past its payment moved");
        assertEq(t.mostUnderBurned, 2, "the largest shortfall under the value of the burned shares moved");
        assertEq(t.aboveAsk, 0, "the partial lent exits paid above their ask moved");
        assertEq(t.aboveLost, 0, "the partial lent exits paid above the value their order lost moved");
    }

    function test_lentPartialExit_oneUnitPerRounding_atMostTwoWeiUnderTheAsk_neverPastTheBurnedShares_everyCurve()
        public
    {
        Slices memory t;
        _sliceMatrix(t, "no fill before");
        _pinSlices(t, 2);
    }

    function test_lentPartialExit_oneUnitPerRounding_afterAPartialFill_theOrderLosesAtMostThreeWeiMore_everyCurve()
        public
    {
        Slices memory t;
        t.afterFill = true;
        _sliceMatrix(t, "after a partial fill");
        _pinSlices(t, 3);
    }

    function test_lentPartialExit_oneUnitPerRounding_staggeredOrders_withAndWithoutAPartialFill_everyCurve() public {
        staggered = true;
        Slices memory t;
        _sliceMatrix(t, "staggered orders, no fill before");
        _pinSlices(t, 2);
        Slices memory f;
        f.afterFill = true;
        _sliceMatrix(f, "staggered orders, after a partial fill");
        _pinSlices(f, 3);
    }

    function testFuzz_lentPartialExit_oneUnitPerRounding_neverPastTheBurnedShares_twoWeiUnderTheAsk_threeAfterAFill(uint256 seed)
        public
    {
        side = (seed >> 100) % 2 == 0;
        lendRatio = _ratioAt(seed >> 104);
        staggered = (seed >> 108) % 2 == 0;
        Slices memory t;
        t.afterFill = (seed >> 112) % 2 == 0;
        _sliceScenario(_seededShape(seed), 4, seed, t);
    }

    function test_lentPartialExit_seedAtTheTopOfTheRange_slicesBothMakersWithinTwoWeiOfTheAsk() public {
        uint256 seed = type(uint256).max;
        side = (seed >> 100) % 2 == 0;
        lendRatio = _ratioAt(seed >> 104);
        staggered = (seed >> 108) % 2 == 0;
        Slices memory t;
        t.afterFill = (seed >> 112) % 2 == 0;
        assertTrue(_sliceScenario(_seededShape(seed), 4, seed, t), "the top of the seed range opened no partial exit");
        assertEq(t.exits, 6, "the top of the seed range judged other than four slices of bob and two of alice");
    }
}

contract HumanSpecLentExitsHandler {
    HumanSpecLentExitsInvariantBase internal immutable suite;

    constructor(HumanSpecLentExitsInvariantBase suite_) {
        suite = suite_;
    }

    function lend(uint256 seed) external {
        _run(abi.encodeCall(suite.actLend, (seed)));
    }

    function unlend(uint256 seed) external {
        _run(abi.encodeCall(suite.actUnlend, (seed)));
    }

    function place(uint256 seed) external {
        _run(abi.encodeCall(suite.actPlace, (seed)));
    }

    function cancel(uint256 seed) external {
        _run(abi.encodeCall(suite.actCancel, (seed)));
    }

    function fill(uint256 seed) external {
        _run(abi.encodeCall(suite.actFill, (seed)));
    }

    function swap(uint256 seed) external {
        _run(abi.encodeCall(suite.actSwap, (seed)));
    }

    function borrow(uint256 seed) external {
        _run(abi.encodeCall(suite.actBorrow, (seed)));
    }

    function repay(uint256 seed) external {
        _run(abi.encodeCall(suite.actRepay, (seed)));
    }

    function wait(uint256 seed) external {
        _run(abi.encodeCall(suite.actWait, (seed)));
    }

    function deposit(uint256 seed) external {
        _run(abi.encodeCall(suite.actDeposit, (seed)));
    }

    function withdraw(uint256 seed) external {
        _run(abi.encodeCall(suite.actWithdraw, (seed)));
    }

    function _run(bytes memory data) internal {
        (bool ok, bytes memory err) = address(suite).call(data);
        if (!ok && err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }
}

abstract contract HumanSpecLentExitsInvariantBase is HumanSpecLentExitsFixture {
    HumanSpecLentExitsHandler internal handler;
    uint256 public frontsBooked;
    uint256 public exitsInCash;
    uint256 public creditsSeen;
    uint256[] internal ids;
    address[] internal owners;
    int24[] internal ticks;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public virtual override {
        super.setUp();
        side = true;
        _openSeasoned(_invariantShape());
        _widen();
        _setLendFactor(true, 100_000);
        _fund(alice);
        _lend(theLender, true, _reserve(true) / 50);
        for (uint256 i = 2; i < 5; ++i) {
            ticks.push(_orderTick(true, i));
            _track(alice, _reserve(true) / 400, ticks[ticks.length - 1]);
            _track(bob, _reserve(true) / 400, ticks[ticks.length - 1]);
        }
        _borrowUpTo(true, _cap(true) * 9 / 10);
        _fund(lp2);
        _nextBlock(10 days);
        pair.updateState();
        handler = new HumanSpecLentExitsHandler(this);
        targetContract(address(handler));
    }

    function _track(address who, uint256 size, int24 tick) internal {
        if (_availableLentOrder(tick, true) < size) return;
        (bool ok, uint256 id) = _placeAs(who, size, tick, true);
        if (!ok) return;
        ids.push(id);
        owners.push(who);
    }

    function _noteFront(uint256 before) internal {
        if (_fronted(true) > before) ++frontsBooked;
        if (_credit(true) != 0 || _credit(false) != 0) ++creditsSeen;
    }

    function actLend(uint256 seed) external {
        uint256 room = _p().getMaxLendAssets(true);
        if (room < 2) return;
        _lend(theLender, true, bound(seed, 1, FixedPointMathLib.min(room, _reserve(true) / 20)));
    }

    function actUnlend(uint256 seed) external {
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        if (value == 0) return;
        uint256 quoted = _p().getMaxUnlendAssets(theLender, true);
        uint256 assets = seed % 2 == 0 && quoted != 0 ? quoted : bound(seed >> 8, 1, value);
        uint256 before = _fronted(true);
        (bool ok,) = _unlendAssets(theLender, true, assets);
        if (ok) ++exitsInCash;
        _noteFront(before);
    }

    function actPlace(uint256 seed) external {
        _track(
            seed % 2 == 0 ? alice : bob,
            bound(seed >> 8, 2 * _minAmount(true), _reserve(true) / 200),
            ticks[(seed >> 4) % ticks.length]
        );
    }

    function actCancel(uint256 seed) external {
        if (ids.length == 0) return;
        uint256 k = seed % ids.length;
        OrderValue memory v = _value(ids[k]);
        if (v.closed || v.value == 0) return;
        uint256 amount = (seed >> 8) % 2 == 0 ? 0 : bound(seed >> 16, 1, v.value);
        uint256 before = _fronted(true);
        (bool ok, uint256 paid,) = _cancel(owners[k], ids[k], amount, (seed >> 4) % 2 == 0);
        if (ok && paid != 0) ++exitsInCash;
        _noteFront(before);
    }

    function actFill(uint256 seed) external {
        int24 tick = ticks[seed % ticks.length];
        (bool quoted,, uint256 used) = _quotedUse(tick);
        if (!quoted || used == 0) return;
        uint256 before = _fronted(true);
        _fillAs(tick, (seed >> 8) % 3 == 0 ? FILL_ALL : uint128(bound(seed >> 16, 1, used)));
        _noteFront(before);
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        uint256 before = _fronted(true);
        _otherSwap(uint128(bound(seed >> 8, 1, _reserveIn(isToken0Out) / 40 + 1)), isToken0Out);
        _noteFront(before);
    }

    function actBorrow(uint256 seed) external {
        uint256 headroom = _cap(true) > _debt(true) ? _cap(true) - _debt(true) : 0;
        if (headroom < _minAmount(true)) return;
        _borrowUpTo(true, _borrowed(true) + bound(seed, _minAmount(true), headroom));
    }

    function actRepay(uint256 seed) external {
        if (theBorrowerLoans.length == 0) return;
        LoanId id = theBorrowerLoans[seed % theBorrowerLoans.length];
        LoanInfo memory loan = LoanBook.getLoan(_p(), id);
        if (loan.owner != theBorrower || loan.amount == 0) return;
        vm.startPrank(theBorrower);
        LoanBook.repay(
            _p(),
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 3 days));
    }

    function actDeposit(uint256 seed) external {
        _lpDeposits(bound(seed, 20, 400));
        _noteFront(_fronted(true));
    }

    function actWithdraw(uint256 seed) external {
        uint256 held = lpOf(address(pair)).balanceOf(lp2);
        if (held == 0) return;
        uint256 before = _fronted(true);
        vm.prank(lp2);
        try pair.burn(bound(seed, 1, held), lp2) { } catch { }
        _noteFront(before);
    }

    function afterInvariant() public view virtual {
        console2.log(
            "INVARIANT|fronts booked, exits in cash, steps with a prepaid credit",
            frontsBooked,
            exitsInCash,
            creditsSeen
        );
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_frontedInterestStaysCoveredByWhatTheBorrowersStillOwe() public view {
        assertLe(_fronted(true), _receivable(true), "token0: the fronted interest tops what the borrowers owe");
        assertLe(_fronted(false), _receivable(false), "token1: the fronted interest tops what the borrowers owe");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_prepaidInterestCreditStaysCoveredByTheBackingSurplus() public view {
        assertGe(_X(true), int256(_credit(true)), "token0: the backing surplus is under the prepaid interest credit");
        assertGe(_X(false), int256(_credit(false)), "token1: the backing surplus is under the prepaid interest credit");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_neverShortOfBacking() public {
        _check("invariant");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLentExitsInvariantFlattestCurveModel is HumanSpecLentExitsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLentExitsInvariantDefaultCurveModel is HumanSpecLentExitsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 4, fee: UTILIZATION_FEE, decimals0: 6, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLentExitsInvariantSteepestCurveModel is HumanSpecLentExitsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 9, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 6 });
    }
}
