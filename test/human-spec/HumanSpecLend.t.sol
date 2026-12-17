// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { UniPoolPairWallSwapMatrixFixture } from "../integration/UniPoolPairWallSwapMatrixFixture.t.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

struct HumanSpecCall {
    address who;
    address target;
    bytes data;
}

struct HumanSpecResult {
    bool ok;
    bytes ret;
}

interface IHumanSpecSingleLoanDoor {
    function borrow(BorrowParams calldata params)
        external
        returns (LoanId loanId_, uint128 collateral_, bytes memory batch_);
}

contract HumanSpecOneTransaction {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run(HumanSpecCall[] calldata calls) external returns (HumanSpecResult[] memory results_) {
        results_ = new HumanSpecResult[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            VM.prank(calls[i].who);
            (bool ok, bytes memory ret) = calls[i].target.call(calls[i].data);
            results_[i] = HumanSpecResult({ ok: ok, ret: ret });
        }
    }
}

abstract contract HumanSpecLendFixture is UniPoolPairWallSwapMatrixFixture {
    struct Forms {
        uint256 x;
        uint256 capFull;
        uint256 capAfter;
        uint256 step;
        uint256 orderId;
    }

    struct Held {
        uint256 lendValue;
        uint256 otherQuoted;
        uint256 orderId;
        uint256 orderValue;
        uint256 collateralLent;
        uint256 lent;
        uint256 cap;
        uint256 theLender0;
        uint256 theLender1;
        uint256 bob0;
        uint256 carol0;
        BorrowParams loan;
    }

    struct Levels {
        uint256 cap;
        uint256 onTick;
        uint256 inRange;
    }

    struct Earned {
        uint256 lp;
        uint256 simple;
        uint256 order;
        uint256 collateral;
        uint256 protocol;
    }

    struct Ceilings {
        int24 tick;
        uint256 common;
        uint256 onTick;
        uint256 inGroup;
        uint256 room;
        uint256 resting;
        bool byTick;
        bool byGroup;
        bool byCommon;
    }

    uint256 internal constant HELD_LOAN = 0;
    uint256 internal constant HELD_MAX_ASSETS = 1;
    uint256 internal constant HELD_MAX_SHARES = 2;
    uint256 internal constant HELD_SIDE_VIEW = 3;
    uint256 internal constant HELD_TOKEN_VIEW = 4;
    uint256 internal constant HELD_OTHER_VIEW = 5;
    uint256 internal constant HELD_OTHER_UNLEND = 6;
    uint256 internal constant HELD_UNLEND_ASSETS = 7;
    uint256 internal constant HELD_UNLEND_SHARES = 8;
    uint256 internal constant HELD_CANCEL_CASH = 9;
    uint256 internal constant HELD_CANCEL = 10;
    uint256 internal constant HELD_UNLEND_COLLATERAL = 11;
    uint256 internal constant HELD_REPAY_CASH = 12;
    uint256 internal constant HELD_REPAY = 13;
    uint256 internal constant FREE_LOAN = 0;
    uint256 internal constant FREE_MAX_ASSETS = 1;
    uint256 internal constant FREE_SIDE_VIEW = 2;
    uint256 internal constant FREE_UNLEND_ASSETS = 3;
    uint256 internal constant FREE_CANCEL_CASH = 4;
    uint256 internal constant FREE_REPAY_CASH = 5;
    uint256 internal constant LADDER_RUNGS = 200;

    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0B2);
    address internal carol = address(0xCA201);
    address internal theBorrower = address(0xADA);

    uint256[] internal bobOrders;
    LoanId[] internal theBorrowerLoans;
    LoanId internal carolLoan;
    uint256 internal ladderStart = 1;
    bool internal carolHasLoan;
    string internal why;
    int24 internal rung = 1;
    HumanSpecOneTransaction internal oneTransaction;
    HumanSpecCall[] internal queued;

    function _loopShape(uint256 i) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        s_ = Shape({
            tier: 10_000,
            curve: i % CURVES,
            fee: uint8(i % 4),
            decimals0: decimals[i % 5][0],
            decimals1: decimals[i % 5][1]
        });
    }

    function _censusShape(string memory name, uint256 i) internal pure returns (Shape memory s_) {
        s_ = i < CURVES ? _loopShape(i) : _seededShape(uint256(keccak256(abi.encode(name, i))));
    }

    function _census(function(Shape memory) internal returns (bool) scenario, string memory name, uint256 extra)
        internal
        returns (uint256 exercised_)
    {
        for (uint256 i; i < CURVES + extra; ++i) {
            Shape memory s = _censusShape(name, i);
            why = "";
            uint256 snap = vm.snapshotState();
            bool ok = scenario(s);
            string memory reason = ok ? "" : string.concat("|", why);
            vm.revertToState(snap);
            console2.log(string.concat(ok ? "EXERCISED|" : "SKIPPED|", name, "|", _shapeName(s), reason));
            if (ok) ++exercised_;
        }
        console2.log(string.concat("CENSUS|", name), exercised_, CURVES + extra);
    }

    function _resetActors() internal {
        delete bobOrders;
        delete theBorrowerLoans;
        carolHasLoan = false;
        rung = _ticksFor(0.002e18);
        _fund(theLender);
        _fund(bob);
        _fund(carol);
        _fund(theBorrower);
        _afterOpen();
    }

    function _afterOpen() internal virtual { }

    function _interestWait() internal view virtual returns (uint256 secs_) {
        secs_ = 30 days;
    }

    function _interestGuard() internal virtual returns (bool skip_) { }

    function _fund(address who) internal {
        token0.mint(who, 1e12 * _unit(true));
        token1.mint(who, 1e12 * _unit(false));
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _openFresh(Shape memory s, uint256 units0, uint256 units1) internal {
        delete cellTicks;
        (token0, token1) = _orderedTokens(s.decimals0, s.decimals1);
        uint128 g0 = uint128(units0 * _unit(true));
        uint128 g1 = uint128(units1 * _unit(false));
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

    function _openSeasoned(Shape memory s) internal {
        _openShape(s);
        _nextBlock(5 days);
        pair.updateState();
        _resetActors();
    }

    function _widen() internal virtual {
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, _pairList());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairList());
    }

    function _setLendFactor(bool isToken0, uint32 bps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setLendFactor(bps, tokens);
    }

    function _cap(bool isToken0) internal view returns (uint256 cap_) {
        cap_ = _p().getSideCap(isToken0);
    }

    function _borrowed(bool isToken0) internal view returns (uint256 borrowed_) {
        borrowed_ = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
    }

    function _debt(bool isToken0) internal view returns (uint256 debt_) {
        int128 fronted = _p().getFrontedYield(isToken0);
        debt_ = _borrowed(isToken0) + (fronted > 0 ? uint256(uint128(fronted)) : 0);
    }

    function _lent(bool isToken0) internal view returns (uint256 lent_) {
        (,, uint128 supply, uint128 orders, uint128 collateral,) = _p().getSideLedger(isToken0);
        lent_ = uint256(supply) + orders + collateral;
    }

    function _reserve(bool isToken0) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        reserve_ = isToken0 ? r0 : r1;
    }

    function _minAmount(bool isToken0) internal view returns (uint256 min_) {
        (uint128 m0, uint128 m1) = _p().getMinTokenAmounts();
        min_ = isToken0 ? m0 : m1;
    }

    function _chunk(uint256 need, uint256 room, uint256 minAmount) internal pure returns (uint256 amount_) {
        amount_ = FixedPointMathLib.min(need, room);
        if (amount_ < minAmount || amount_ == 0) return 0;
        if (need != amount_ && need - amount_ < minAmount) {
            if (amount_ < 2 * minAmount) return 0;
            amount_ -= minAmount;
        }
    }

    function _availableBorrow(int24 tick, bool isToken0) internal view returns (uint256 room_) {
        try _p().getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _availableLentOrder(int24 tick, bool inputIsToken0) internal view returns (uint256 room_) {
        try _p().getAvailableLentOrder(tick, inputIsToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _borrowBase(bool isToken0) internal returns (int24 base_) {
        base_ = _lendTick(isToken0) + _p().getTickBuffer();
    }

    function _borrowAt(address who, bool isToken0, uint256 amount, int24 tick) internal returns (bool ok_, LoanId id_) {
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
        vm.startPrank(who);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            (ok_, id_) = (true, id);
        } catch { }
        vm.stopPrank();
        if (ok_ && who == theBorrower) theBorrowerLoans.push(id_);
    }

    function _borrowUpTo(bool isToken0, uint256 target) internal returns (bool reached_) {
        _borrowLadder(isToken0, target, rung);
        if (rung != 1 && ladderStart == 1) _borrowLadder(isToken0, target, 1);
        reached_ = _borrowed(isToken0) == target;
    }

    function _borrowLadder(bool isToken0, uint256 target, int24 step) internal {
        uint256 minAmount = _minAmount(isToken0);
        int24 base = _borrowBase(isToken0);
        for (uint256 j = ladderStart; j < ladderStart + LADDER_RUNGS; ++j) {
            uint256 have = _borrowed(isToken0);
            if (have >= target) break;
            int24 tick = base + int24(int256(j)) * step;
            uint256 amount = _chunk(target - have, _availableBorrow(tick, isToken0), minAmount);
            if (amount != 0) _borrowAt(theBorrower, isToken0, amount, tick);
        }
    }

    function _borrowExact(address who, bool isToken0, uint256 amount) internal returns (bool ok_, LoanId id_) {
        int24 base = _borrowBase(isToken0);
        for (uint256 j = 1; j < 60 && !ok_; ++j) {
            int24 tick = base + int24(int256(j)) * rung;
            if (_availableBorrow(tick, isToken0) >= amount) (ok_, id_) = _borrowAt(who, isToken0, amount, tick);
        }
    }

    function _lend(address who, bool isToken0, uint256 assets) internal returns (uint256 booked_) {
        vm.startPrank(who);
        try pair.lendAssets(isToken0, uint128(assets), address(0)) returns (uint128, uint128 amount) {
            booked_ = amount;
        } catch { }
        vm.stopPrank();
    }

    function _lendError(address who, bool isToken0, uint256 assets) internal returns (bytes4 err_) {
        vm.startPrank(who);
        try pair.lendAssets(isToken0, uint128(assets), address(0)) { }
        catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _unlendAssets(address who, bool isToken0, uint256 assets) internal returns (bool ok_, bytes4 err_) {
        vm.startPrank(who);
        try pair.unlendAssets(isToken0, uint128(assets), address(0)) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _placeAt(address who, bool inputIsToken0, uint256 amount, int24 tick, bool lent)
        internal
        returns (uint256 escrowed_, bytes4 err_)
    {
        vm.startPrank(who);
        try pair.placeOrder(inputIsToken0, tick, uint128(amount), lent, address(0)) returns (
            uint256 id, uint128 escrowed, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            bobOrders.push(id);
            escrowed_ = escrowed;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _orderTick(bool inputIsToken0, uint256 i) internal view returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = inputIsToken0 ? st - int24(int256(i)) : st + 1 + int24(int256(i));
    }

    function _placeLent(address who, bool inputIsToken0, uint256 amount) internal returns (uint256 placed_) {
        uint256 minAmount = _minAmount(inputIsToken0);
        for (uint256 i; i < 260 && placed_ < amount; ++i) {
            int24 tick = _orderTick(inputIsToken0, i);
            uint256 size = _chunk(amount - placed_, _availableLentOrder(tick, inputIsToken0), minAmount);
            if (size == 0) continue;
            (uint256 escrowed,) = _placeAt(who, inputIsToken0, size, tick, true);
            placed_ += escrowed;
        }
    }

    function _placeOneLent(address who, uint256 amount) internal returns (bool placed_) {
        for (uint256 i; i < 80 && !placed_; ++i) {
            int24 tick = _orderTick(true, i);
            if (_availableLentOrder(tick, true) < amount) continue;
            (uint256 escrowed,) = _placeAt(who, true, amount, tick, true);
            placed_ = escrowed != 0;
        }
    }

    function _loanParams(address who, bool isToken0, uint256 amount, int24 tick)
        internal
        pure
        returns (BorrowParams memory params_)
    {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
    }

    function _loanWithRoom(address who, bool isToken0, uint256 wanted)
        internal
        returns (bool found_, BorrowParams memory params_)
    {
        int24 base = _borrowBase(isToken0);
        uint256 minAmount = _minAmount(isToken0);
        for (uint256 j = 1; j < 60 && !found_; ++j) {
            int24 tick = base + int24(int256(j)) * rung;
            uint256 room = _availableBorrow(tick, isToken0);
            if (room < 2 * minAmount) continue;
            params_ = _loanParams(
                who, isToken0, FixedPointMathLib.max(minAmount, FixedPointMathLib.min(wanted, room / 2)), tick
            );
            found_ = true;
        }
    }

    function _loanLands(int24 tick, uint256 amount) internal returns (bool lands_) {
        uint256 snap = vm.snapshotState();
        (lands_,) = _borrowAt(theBorrower, true, amount, tick);
        vm.revertToStateAndDelete(snap);
    }

    function _queue(address who, address target, bytes memory data) internal {
        queued.push(HumanSpecCall({ who: who, target: target, data: data }));
    }

    function _queuePair(address who, bytes memory data) internal {
        _queue(who, address(pair), data);
    }

    function _runQueued() internal returns (HumanSpecResult[] memory results_) {
        HumanSpecCall[] memory calls = queued;
        delete queued;
        if (address(oneTransaction) == address(0)) oneTransaction = new HumanSpecOneTransaction();
        results_ = oneTransaction.run(calls);
    }

    function _refusal(HumanSpecResult memory r) internal pure returns (bytes4 err_) {
        if (!r.ok) err_ = bytes4(r.ret);
    }

    function _word(HumanSpecResult memory r) internal pure returns (uint256 word_) {
        assertTrue(r.ok, "a view read inside the transaction reverted");
        word_ = abi.decode(r.ret, (uint256));
    }

    function _keepLoan(HumanSpecResult memory r) internal {
        (LoanId id,, bytes memory batch) = abi.decode(r.ret, (LoanId, uint128, bytes));
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        theBorrowerLoans.push(id);
    }

    function _cancelCall(uint256 id, bool requireCash) internal view returns (bytes memory data_) {
        data_ = abi.encodeCall(
            IUniPoolPairCore.cancelOrder, (id, 0, requireCash, address(0), OrderBook.batchOf(address(pair), id))
        );
    }

    function _repayCall(LoanId id, bool requireCash) internal view returns (bytes memory data_) {
        data_ = abi.encodeCall(
            IUniPoolPairCore.repay,
            (
                RepayParams({
                    loanId: id,
                    amount: _p().getLoan(id).amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: requireCash,
                    callbackData: ""
                }),
                LoanBook.batchOf(address(pair), id)
            )
        );
    }

    function _cancel(address who, uint256 id, uint256 amountOut, bool requireCash)
        internal
        returns (bool ok_, uint256 paid_, bytes4 err_)
    {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.startPrank(who);
        try pair.cancelOrder(id, amountOut, requireCash, address(0), batch) returns (uint256 paid, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            (ok_, paid_) = (true, paid);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _cancelAllBob(bool requireCash) internal returns (bool allOk_, uint256 paid_) {
        allOk_ = true;
        for (uint256 i; i < bobOrders.length; ++i) {
            (bool ok, uint256 paid,) = _cancel(bob, bobOrders[i], 0, requireCash);
            allOk_ = allOk_ && ok;
            paid_ += paid;
        }
    }

    function _toggleCollateral(address who, LoanId id, bool lend) internal returns (bool ok_, bytes4 err_) {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(who);
        if (lend) {
            try pair.lendCollateral(id, batch) returns (bytes memory kept) {
                LoanBook.keep(LoanBook.BOOK, address(pair), kept);
                ok_ = true;
            } catch (bytes memory reason) {
                err_ = bytes4(reason);
            }
        } else {
            try pair.unlendCollateral(id, batch) returns (bytes memory kept) {
                LoanBook.keep(LoanBook.BOOK, address(pair), kept);
                ok_ = true;
            } catch (bytes memory reason) {
                err_ = bytes4(reason);
            }
        }
        vm.stopPrank();
    }

    function _carolBorrows(bool isToken0, uint256 amount) internal returns (bool ok_) {
        LoanId id;
        (ok_, id) = _borrowExact(carol, isToken0, amount);
        if (ok_) {
            carolLoan = id;
            carolHasLoan = true;
        }
    }

    function _burnShare(uint256 numerator, uint256 denominator) internal returns (bool ok_) {
        uint256 amount = lpOf(address(pair)).balanceOf(lp) * numerator / denominator;
        vm.startPrank(lp);
        try pair.burn(amount, lp) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _ruleBorrowable(bool isToken0) internal view returns (uint256 borrowable_) {
        uint256 reserve = _reserve(isToken0);
        uint256 ceiling = reserve * _p().getLendFactor(isToken0) / BPS;
        borrowable_ = reserve * _p().getBorrowLimitBps() / BPS + FixedPointMathLib.min(ceiling, _lent(isToken0))
            * _p().getLendBorrowBps() / BPS;
    }

    function _workedExitExample(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 500, 250);
        _widen();
        _setLendFactor(true, 20_000);
        uint256 unit = _unit(true);
        assertEq(_reserve(true), 500 * unit, "Alice's reserve is 500");
        assertEq(_p().getBorrowLimitBps(), 8500, "reserve ratio 0.85");
        assertEq(_p().getLendBorrowBps(), 9000, "lend ratio 0.90");
        if (_lend(theLender, true, 500 * unit) != 500 * unit) {
            why = "the simple lend of 500 did not land";
            return false;
        }
        if (_placeLent(bob, true, 500 * unit) != 500 * unit) {
            why = "500 of lent orders could not be placed";
            return false;
        }
        assertEq(_cap(true), 1325 * unit, "before: 425 + 900 = 1325");
        if (!_borrowUpTo(true, 800 * unit)) {
            why = "800 could not be borrowed";
            return false;
        }
        _check("worked example, 800 borrowed");
        _workedExitExampleExits(unit);
        exercised_ = true;
    }

    function _workedExitExampleExits(uint256 unit) internal {
        uint256 before = token0.balanceOf(bob);
        (bool allOk,) = _cancelAllBob(true);
        assertTrue(allOk, "Bob cancels his 500");
        assertEq(token0.balanceOf(bob) - before, 500 * unit, "Bob's 500 leave in cash");
        assertEq(_cap(true), 875 * unit, "after Bob: 425 + 450 = 875");
        assertEq(_cap(true) - _borrowed(true), 75 * unit, "75 left");
        uint256 exitable = 250 * unit / 3;
        assertEq(_p().getMaxUnlendAssets(theLender, true), exitable, "the lender can still leave 75 / 0.90 = 83.33");
        assertEq(_p().getLentExitCapacity(true), exitable, "the side-level view says 83.33 too");
        (bool over, bytes4 err) = _unlendAssets(theLender, true, exitable + 1);
        assertFalse(over, "83.33 plus one wei is refused");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "refused by the common rule");
        before = token0.balanceOf(theLender);
        (bool ok,) = _unlendAssets(theLender, true, exitable);
        assertTrue(ok, "83.33 leave");
        assertEq(token0.balanceOf(theLender) - before, exitable, "paid in cash");
        assertGe(_cap(true), _debt(true), "after the exit: borrowed <= borrowable");
        assertLt(_cap(true) - _debt(true), 2, "the exit stops on the limit");
        assertEq(_p().getMaxUnlendAssets(theLender, true), 0, "nothing more can leave");
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        assertEq(value, 500 * unit - exitable, "416.67 stay lent");
        _check("worked example, after the exits");
    }

    function _capAfterEachExit(Forms memory f) internal returns (uint256 capAfter_) {
        uint256 snap = vm.snapshotState();
        (bool ok,) = _unlendAssets(theLender, true, f.x);
        assertTrue(ok, "simple lend leaves with no debt");
        capAfter_ = _cap(true);
        vm.revertToState(snap);
        (ok,,) = _cancel(bob, f.orderId, 0, true);
        assertTrue(ok, "lent order leaves with no debt");
        assertEq(_cap(true), capAfter_, "a lent order takes away what a simple lend takes away");
        vm.revertToState(snap);
        (ok,) = _toggleCollateral(carol, carolLoan, false);
        assertTrue(ok, "lent collateral leaves with no debt");
        assertEq(_cap(true), capAfter_, "a lent collateral takes away what a simple lend takes away");
        vm.revertToState(snap);
        assertApproxEqAbs(
            f.capFull - capAfter_,
            f.x * _p().getLendBorrowBps() / BPS,
            1,
            "an exit lowers the borrowable by its principal times the lend ratio"
        );
    }

    function _threeFormsSetup(Shape memory s) internal returns (bool ok_, Forms memory f_) {
        _openFresh(s, 100_000, 50_000);
        _widen();
        factory.setBorrowLimitBps(100, _pairList());
        _setLendFactor(true, 100_000);
        if (!_carolBorrows(false, 50 * _unit(false))) {
            why = "Carol could not borrow";
            return (false, f_);
        }
        (bool lentOk,) = _toggleCollateral(carol, carolLoan, true);
        if (!lentOk) {
            why = "Carol's collateral could not be lent";
            return (false, f_);
        }
        f_.x = _lent(true);
        if (_lend(theLender, true, f_.x) != f_.x) {
            why = "the simple lend did not land";
            return (false, f_);
        }
        if (_placeLent(bob, true, f_.x) != f_.x || bobOrders.length != 1) {
            why = "one lent order of the same size could not be placed";
            return (false, f_);
        }
        f_.orderId = bobOrders[0];
        f_.capFull = _cap(true);
        f_.capAfter = _capAfterEachExit(f_);
        f_.step = FixedPointMathLib.max(10 * _minAmount(true), f_.x / 50);
        ok_ = f_.capAfter > f_.step && _borrowUpTo(true, f_.capAfter - f_.step);
    }

    function _assertEachFormLeavesInCash(Forms memory f) internal {
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(theLender);
        (bool ok,) = _unlendAssets(theLender, true, f.x);
        assertTrue(ok, "simple lend leaves on the limit");
        assertEq(token0.balanceOf(theLender) - before, f.x, "simple lend paid in cash");
        assertGe(_cap(true), _debt(true), "simple lend: borrowed <= borrowable after");
        vm.revertToState(snap);
        before = token0.balanceOf(bob);
        (ok,,) = _cancel(bob, f.orderId, 0, true);
        assertTrue(ok, "lent order leaves on the limit");
        assertEq(token0.balanceOf(bob) - before, f.x, "lent order paid in cash");
        assertGe(_cap(true), _debt(true), "lent order: borrowed <= borrowable after");
        vm.revertToState(snap);
        (ok,) = _toggleCollateral(carol, carolLoan, false);
        assertTrue(ok, "lent collateral leaves on the limit");
        assertFalse(_p().getLoan(carolLoan).isLent, "the collateral is no longer lent");
        assertGe(_cap(true), _debt(true), "lent collateral: borrowed <= borrowable after");
        vm.revertToState(snap);
    }

    function _assertSimpleLendIsHeld(Forms memory f) internal {
        (bool ok, bytes4 err) = _unlendAssets(theLender, true, f.x);
        assertFalse(ok, "simple lend cannot leave whole one wei past the limit");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "simple lend: the common rule");
        uint256 part = _p().getMaxUnlendAssets(theLender, true);
        assertGt(part, 0, "simple lend: a part can leave");
        assertLt(part, f.x, "simple lend: not the whole");
        uint256 snap = vm.snapshotState();
        (ok,) = _unlendAssets(theLender, true, part + 1);
        assertFalse(ok, "simple lend: one wei more than the quoted part is refused");
        (ok,) = _unlendAssets(theLender, true, part);
        assertTrue(ok, "simple lend: the quoted part leaves");
        assertGe(_cap(true), _debt(true), "simple lend: borrowed <= borrowable after the part");
        vm.revertToState(snap);
    }

    function _assertLentOrderIsHeld(Forms memory f) internal {
        (bool ok,, bytes4 err) = _cancel(bob, f.orderId, 0, true);
        assertFalse(ok, "lent order cannot leave whole in cash one wei past the limit");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "lent order: the common rule");
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(bob);
        uint256 paid;
        (ok, paid,) = _cancel(bob, f.orderId, f.x / 2, true);
        assertTrue(ok, "lent order: a tranche leaves in cash");
        assertGt(paid, 0, "lent order: the tranche pays");
        assertEq(token0.balanceOf(bob) - before, paid, "lent order: the tranche is paid in cash");
        assertGe(_cap(true), _debt(true), "lent order: borrowed <= borrowable after the tranche");
        vm.revertToState(snap);
        uint256 capBefore = _cap(true);
        (ok, paid,) = _cancel(bob, f.orderId, 0, false);
        assertTrue(ok, "lent order: a cancel without the cash flag is never refused");
        assertEq(paid, 0, "lent order: no cash");
        assertEq(token0.balanceOf(bob), before, "lent order: no token moved");
        (uint128 raw,,) = _p().getSupplyPosition(bob, true);
        assertEq(raw, f.x, "lent order: Bob holds a simple lend of the same principal");
        assertEq(_cap(true), capBefore, "lent order: nothing left the borrowable");
        vm.revertToState(snap);
    }

    function _threeFormsExitScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Forms memory f) = _threeFormsSetup(s);
        if (!ok) {
            why = "the debt could not be laid just under the limit";
            return false;
        }
        uint256 snap = vm.snapshotState();
        (ok,) = _borrowExact(theBorrower, true, f.step);
        if (!ok) {
            why = "the last loan to the limit did not land";
            return false;
        }
        assertEq(_borrowed(true), f.capAfter, "borrowed sits on what stays borrowable after one exit");
        _assertEachFormLeavesInCash(f);
        vm.revertToState(snap);
        (ok,) = _borrowExact(theBorrower, true, f.step + 1);
        if (!ok) {
            why = "the last loan past the limit did not land";
            return false;
        }
        _assertSimpleLendIsHeld(f);
        _assertLentOrderIsHeld(f);
        bytes4 err;
        (ok, err) = _toggleCollateral(carol, carolLoan, false);
        assertFalse(ok, "lent collateral cannot leave one wei past the limit");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "lent collateral: the common rule");
        _check("three forms");
        exercised_ = true;
    }

    function _isExitRefusal(bytes4 err) internal pure returns (bool known_) {
        known_ = err == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
            || err == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector;
    }

    function _seasonedSimpleExit() internal returns (uint256 held_) {
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        uint256 quoted = _p().getMaxUnlendAssets(theLender, true);
        uint256 snap = vm.snapshotState();
        if (quoted < value) {
            (bool over, bytes4 err) = _unlendAssets(theLender, true, quoted + 1);
            assertFalse(over, "seasoned simple lend: one wei past the quote is refused");
            assertTrue(_isExitRefusal(err), "seasoned simple lend: refused by the exit rule or the interest cash");
            held_ = 1;
        }
        if (quoted != 0) {
            (bool ok,) = _unlendAssets(theLender, true, quoted);
            assertTrue(ok, "seasoned simple lend: the quoted amount leaves");
            assertGe(_cap(true), _debt(true), "seasoned simple lend: borrowed <= borrowable after");
        }
        vm.revertToState(snap);
    }

    function _seasonedOrderExits() internal returns (uint256 held_) {
        for (uint256 i; i < bobOrders.length; ++i) {
            uint256 snap = vm.snapshotState();
            (bool ok,, bytes4 err) = _cancel(bob, bobOrders[i], 0, true);
            if (ok) {
                assertGe(_cap(true), _debt(true), "seasoned lent order: borrowed <= borrowable after a cash cancel");
            } else {
                assertTrue(_isExitRefusal(err), "seasoned lent order: refused by the exit rule or the interest cash");
                ++held_;
                uint256 capBefore = _cap(true);
                uint256 paid;
                (ok, paid,) = _cancel(bob, bobOrders[i], 0, false);
                assertTrue(ok, "seasoned lent order: a cancel without the cash flag always lands");
                assertEq(paid, 0, "seasoned lent order: it lands in shares");
                assertApproxEqAbs(_cap(true), capBefore, 2, "seasoned lent order: the borrowable does not move");
            }
            vm.revertToState(snap);
        }
    }

    function _seasonedCollateralExit() internal returns (uint256 held_) {
        if (!carolHasLoan) return 0;
        LoanInfo memory loan = _p().getLoan(carolLoan);
        if (loan.owner != carol || !loan.isLent) return 0;
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 err) = _toggleCollateral(carol, carolLoan, false);
        if (ok) {
            assertGe(_cap(true), _debt(true), "seasoned lent collateral: borrowed <= borrowable after");
        } else if (err != IUniPoolPairCore.UniPoolPairLoanLiquidated.selector) {
            console2.log("SEASONED|lent collateral refused with selector", uint256(uint32(err)));
            assertTrue(_isExitRefusal(err), "seasoned lent collateral: refused by the exit rule or the interest cash");
            held_ = 1;
        }
        vm.revertToState(snap);
    }

    function _seasonedSettings() internal virtual {
        factory.setBorrowLimitBps(50, _pairList());
        _setLendFactor(true, 30_000);
    }

    function _seasonedExitScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _widen();
        _seasonedSettings();
        if (_carolBorrows(false, _reserve(false) / 400)) _toggleCollateral(carol, carolLoan, true);
        if (_lend(theLender, true, _reserve(true) / 100) == 0) {
            why = "the simple lend did not land";
            return false;
        }
        _placeLent(bob, true, _reserve(true) / 100);
        _borrowUpTo(true, _cap(true) * 95 / 100);
        if (_borrowed(true) * 2 < _cap(true)) {
            why = "less than half of the borrowable could be borrowed";
            return false;
        }
        _nextBlock(20 days);
        pair.updateState();
        uint256 held = _seasonedSimpleExit();
        held += _seasonedOrderExits();
        held += _seasonedCollateralExit();
        _check("seasoned exits");
        exercised_ = held != 0;
        if (!exercised_) why = "every exit left in cash: the rule held nobody";
    }

    function _budgetScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        uint256 reserve = _reserve(true);
        assertEq(_p().getLendFactor(true), 10_000, "the lend factor starts at 100 %");
        assertEq(_p().getMaxLendAssets(true), reserve, "100 %: the reserve can be lent once");
        _setLendFactor(true, 20_000);
        assertEq(_p().getMaxLendAssets(true), 2 * reserve, "200 %: the reserve can be lent twice");
        _setLendFactor(true, 10_000);
        uint256 room = _p().getMaxLendAssets(true);
        uint256 lent = _lent(true);
        uint256 booked = _lend(theLender, true, reserve / 4);
        assertGt(booked, 0, "the simple lend lands");
        assertEq(_lent(true) - lent, booked, "the simple lend counts for its principal");
        assertEq(room - _p().getMaxLendAssets(true), booked, "the simple lend takes its principal off the ceiling");
        room -= booked;
        lent += booked;
        uint256 placed = _placeLent(bob, true, reserve / 4);
        assertEq(_lent(true) - lent, placed, "the lent orders count for their principal");
        assertEq(room - _p().getMaxLendAssets(true), placed, "the lent orders take their principal off it too");
        room -= placed;
        lent += placed;
        if (!_carolBorrows(false, _reserve(false) / 400)) {
            why = "Carol could not borrow";
            return false;
        }
        (bool ok,) = _toggleCollateral(carol, carolLoan, true);
        if (!ok) {
            why = "Carol's collateral could not be lent";
            return false;
        }
        uint256 collateral = _lent(true) - lent;
        assertGt(collateral, 0, "the lent collateral counts");
        assertEq(room - _p().getMaxLendAssets(true), collateral, "the lent collateral takes its principal off it too");
        _budgetScenarioAtTheCeiling();
        exercised_ = placed != 0;
    }

    function _budgetScenarioAtTheCeiling() internal {
        uint256 probe = 20 * _minAmount(true);
        int24 freeTick = _orderTick(true, bobOrders.length + 3);
        uint256 tickRoom = _availableLentOrder(freeTick, true);
        _lend(theLender, true, _p().getMaxLendAssets(true));
        assertEq(_p().getMaxLendAssets(true), 0, "the ceiling is reached");
        assertEq(
            _lendError(theLender, true, probe),
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
            "a simple lend past the ceiling is refused"
        );
        if (tickRoom >= probe) {
            (uint256 escrowed, bytes4 err) = _placeAt(bob, true, probe, freeTick, true);
            assertEq(escrowed, 0, "a lent order past the ceiling does not land");
            assertEq(
                err,
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
                "a lent order past the ceiling is refused by the same ceiling"
            );
            (escrowed,) = _placeAt(bob, true, probe, freeTick, false);
            assertGt(escrowed, 0, "a non-lent order is not concerned by the ceiling");
        }
        LoanId first = carolLoan;
        if (_carolBorrows(false, _reserve(false) / 400)) {
            (bool ok, bytes4 err) = _toggleCollateral(carol, carolLoan, true);
            assertFalse(ok, "a collateral cannot be lent past the ceiling");
            assertEq(
                err,
                IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
                "a lent collateral past the ceiling is refused by the same ceiling"
            );
        }
        carolLoan = first;
        uint256 lent = _lent(true);
        if (_burnShare(3, 10)) {
            assertEq(_lent(true), lent, "a falling reserve pushes nothing out");
            assertEq(_p().getMaxLendAssets(true), 0, "and nothing more can be lent");
            assertGt(lent, _reserve(true) * _p().getLendFactor(true) / BPS, "the lent total now sits above the ceiling");
        }
        _check("budget");
    }

    function _lentOrderLegs(int24 tick) internal view returns (uint256 onTick_, uint256 inGroup_) {
        try _p().getAvailableLentOrder(tick, true) returns (uint256 onTick, uint256 inGroup) {
            (onTick_, inGroup_) = (onTick, inGroup);
        } catch { }
    }

    function _widestLentTick() internal view returns (Ceilings memory c_) {
        c_.common = _p().getMaxLendAssets(true);
        for (uint256 i; i < 12; ++i) {
            int24 tick = _orderTick(true, i);
            (uint256 onTick, uint256 inGroup) = _lentOrderLegs(tick);
            uint256 room = FixedPointMathLib.min(onTick, inGroup);
            if (i == 0 || room > c_.room) (c_.tick, c_.onTick, c_.inGroup, c_.room) = (tick, onTick, inGroup, room);
        }
    }

    function _lentOrderRefusal(int24 tick, uint256 amount) internal returns (bytes memory refusal_) {
        vm.startPrank(bob);
        try pair.placeOrder(true, tick, uint128(amount), true, address(0)) { }
        catch (bytes memory reason) {
            refusal_ = reason;
        }
        vm.stopPrank();
    }

    function _overTheLentRoom(int24 tick, uint256 amount, uint256 room) internal pure returns (bytes memory error_) {
        error_ =
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, tick, amount, room);
    }

    function _assertASimpleLendTakesTheWholeCeiling(Ceilings memory c) internal {
        uint256 snap = vm.snapshotState();
        assertEq(_lend(theLender, true, c.common), c.common, "a simple lend of the whole common ceiling lands at once");
        assertEq(_p().getMaxLendAssets(true), 0, "and nothing more can be lent");
        if (c.room >= _minAmount(true)) {
            assertEq(
                _lentOrderRefusal(c.tick, _minAmount(true)),
                abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector),
                "its tick and its group have room, the common ceiling is full: the common ceiling refuses the order"
            );
            c.byCommon = true;
        }
        _check("lent order ceilings, a simple lend of the whole ceiling");
        vm.revertToStateAndDelete(snap);
    }

    function _assertRefusedOverItsTickAndItsGroup(Ceilings memory c) internal {
        uint256 min = _minAmount(true);
        assertEq(
            _lentOrderRefusal(c.tick, c.common),
            _overTheLentRoom(c.tick, c.common, c.onTick < c.common ? c.onTick : c.inGroup),
            "one lent order of the whole common ceiling is refused"
        );
        if (c.onTick < c.common) {
            uint256 over = FixedPointMathLib.max(c.onTick + 1, min);
            assertEq(
                _lentOrderRefusal(c.tick, over),
                _overTheLentRoom(c.tick, over, c.onTick),
                "one wei over what its tick admits, a lent order is refused by its tick"
            );
            c.byTick = true;
        }
        uint256 overGroup = FixedPointMathLib.max(c.inGroup + 1, min);
        if (overGroup <= c.onTick) {
            assertEq(
                _lentOrderRefusal(c.tick, overGroup),
                _overTheLentRoom(c.tick, overGroup, c.inGroup),
                "within its tick, one wei over what its group admits, a lent order is refused by its group"
            );
            c.byGroup = true;
        }
    }

    function _restWhatItsTickAdmits(Ceilings memory c, int24 tick) internal returns (uint256 size_) {
        (uint256 onTick, uint256 inGroup) = _lentOrderLegs(tick);
        size_ = FixedPointMathLib.min(onTick, inGroup);
        if (size_ < _minAmount(true)) return 0;
        (uint256 escrowed,) = _placeAt(bob, true, size_, tick, true);
        assertEq(escrowed, size_, "a lent order of exactly what its tick and its group admit lands whole");
        c.resting += size_;
        (uint256 onTickLeft, uint256 inGroupLeft) = _lentOrderLegs(tick);
        assertEq(onTickLeft, onTick - size_, "it takes its principal off the room of its tick");
        assertEq(inGroupLeft, inGroup - size_, "off the room of its group of ticks");
        assertEq(_p().getMaxLendAssets(true), c.common - c.resting, "and off the common ceiling of deposits");
        assertEq(_lent(true), c.resting, "it counts as lent for its principal");
    }

    function _restOnItsTick(Ceilings memory c) internal {
        if (_restWhatItsTickAdmits(c, c.tick) == 0) return;
        uint256 min = _minAmount(true);
        (uint256 onTick, uint256 inGroup) = _lentOrderLegs(c.tick);
        assertEq(
            _lentOrderRefusal(c.tick, min),
            _overTheLentRoom(c.tick, min, min > onTick ? onTick : inGroup),
            "once that room is taken, one more lent order of the minimum size is refused there"
        );
        if (min > onTick) c.byTick = true;
        else c.byGroup = true;
    }

    function _fillItsGroup(Ceilings memory c) internal {
        uint256 min = _minAmount(true);
        (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(c.tick, grid);
        for (int24 tick = upper - 1; tick >= lower; --tick) {
            _restWhatItsTickAdmits(c, tick);
        }
        for (int24 tick = upper - 1; tick >= lower; --tick) {
            (uint256 onTick, uint256 inGroup) = _lentOrderLegs(tick);
            if (onTick < min || inGroup >= min) continue;
            assertEq(
                _lentOrderRefusal(tick, min),
                _overTheLentRoom(tick, min, inGroup),
                "its tick has room, its group is full: a lent order is refused by its group"
            );
            c.byGroup = true;
            break;
        }
    }

    function _assertTheRestGoesToASimpleLend(Ceilings memory c) internal {
        uint256 rest = c.common - c.resting;
        if (rest != 0) {
            assertEq(_lend(theLender, true, rest), rest, "a simple lend takes the rest of the common ceiling at once");
        }
        assertEq(_lent(true), c.common, "lent orders and simple lend together fill the common ceiling");
        assertEq(_p().getMaxLendAssets(true), 0, "the common ceiling is reached");
        assertEq(
            _lendError(theLender, true, 20 * _minAmount(true)),
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
            "past it a simple lend is refused by the common ceiling"
        );
    }

    function _lentOrderCeilingsRun(Shape memory s) internal returns (Ceilings memory c_) {
        _openFresh(s, 1000, 500);
        c_ = _widestLentTick();
        assertEq(_reserve(true), 1000 * _unit(true), "the reserve is 1000");
        assertEq(_p().getLendFactor(true), 10_000, "the lend factor is 100 %");
        assertEq(c_.common, _reserve(true), "reserve 1000, lend factor 100 %: 1000 can be lent in all");
        _assertASimpleLendTakesTheWholeCeiling(c_);
        if (c_.room == c_.common) {
            (uint256 escrowed,) = _placeAt(bob, true, c_.common, c_.tick, true);
            assertEq(escrowed, c_.common, "its tick and its group admit it: one lent order of the whole ceiling lands");
            c_.resting = c_.common;
        } else {
            _assertRefusedOverItsTickAndItsGroup(c_);
            _restOnItsTick(c_);
            _fillItsGroup(c_);
        }
        _assertTheRestGoesToASimpleLend(c_);
        _check("lent order ceilings");
    }

    function _lentOrderCeilingsScenario(Shape memory s) internal returns (bool exercised_) {
        Ceilings memory c = _lentOrderCeilingsRun(s);
        console2.log(
            "LENT-ORDER|common ceiling, room on its tick, room in its group (thousandths)",
            c.common * 1000 / _unit(true),
            c.onTick * 1000 / _unit(true),
            c.inGroup * 1000 / _unit(true)
        );
        exercised_ = c.room < c.common;
        if (!exercised_) why = "its tick and its group admit the whole common ceiling";
    }

    function _levels(int24 tick) internal view returns (Levels memory l_) {
        l_.cap = _cap(true);
        (l_.onTick, l_.inRange) = _p().getAvailableBorrow(tick, true);
    }

    function _boundTick() internal returns (bool found_, int24 tick_) {
        int24 base = _borrowBase(true);
        for (uint256 j = 1; j < 40 && !found_; ++j) {
            tick_ = base + int24(int256(j)) * rung;
            (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick_, true);
            uint256 headroom = _cap(true) - _debt(true);
            found_ = onTick != 0 && inRange != 0 && onTick < headroom && inRange < headroom;
        }
    }

    function _assertRaised(Levels memory before, Levels memory afterLend, uint256 principal, string memory what)
        internal
        view
    {
        assertEq(
            afterLend.cap - before.cap,
            principal * _p().getLendBorrowBps() / BPS,
            string.concat(what, ": the borrowable rises by the lent principal times the lend ratio")
        );
        if (afterLend.cap > before.cap) {
            assertGt(afterLend.onTick, before.onTick, string.concat(what, ": the tick admits more"));
            assertGt(afterLend.inRange, before.inRange, string.concat(what, ": the group of ticks admits more"));
        } else {
            assertEq(
                afterLend.onTick, before.onTick, string.concat(what, ": no borrowable added, the tick admits the same")
            );
            assertEq(
                afterLend.inRange,
                before.inRange,
                string.concat(what, ": no borrowable added, the group admits the same")
            );
        }
    }

    function _capacitySettings() internal virtual {
        factory.setLendBorrowBps(5000, _pairList());
        _setLendFactor(true, 50_000);
    }

    function _capacityScenario(Shape memory s, bool seasoned) internal returns (bool exercised_) {
        if (seasoned) {
            _openSeasoned(s);
        } else {
            _openFresh(s, 100_000, 50_000);
            _widen();
        }
        _capacitySettings();
        if (!_carolBorrows(false, _reserve(false) / 400)) {
            why = "Carol could not borrow";
            return false;
        }
        (bool found, int24 tick) = _boundTick();
        if (!found) {
            why = "no tick is bound by its own ceiling";
            return false;
        }
        Levels memory before = _levels(tick);
        uint256 lent = _lent(true);
        uint256 snap = vm.snapshotState();
        (bool ok,) = _toggleCollateral(carol, carolLoan, true);
        if (!ok) {
            why = "Carol's collateral could not be lent";
            return false;
        }
        uint256 x = _lent(true) - lent;
        Levels memory collateral = _levels(tick);
        _assertRaised(before, collateral, x, "lent collateral");
        vm.revertToState(snap);
        uint256 booked = _lend(theLender, true, x);
        Levels memory simple = _levels(tick);
        _assertRaised(before, simple, booked, "simple lend");
        vm.revertToState(snap);
        uint256 placed = _placeLent(bob, true, x);
        if (placed == 0) {
            why = "no lent order could be placed";
            return false;
        }
        Levels memory order = _levels(tick);
        _assertRaised(before, order, placed, "lent order");
        vm.revertToState(snap);
        if (booked == x && placed == x) {
            assertEq(simple.cap, collateral.cap, "same principal, same borrowable: simple lend and lent collateral");
            assertEq(order.cap, collateral.cap, "same principal, same borrowable: lent order and lent collateral");
            assertEq(simple.onTick, collateral.onTick, "same principal, same tick ceiling: simple and collateral");
            assertEq(order.onTick, collateral.onTick, "same principal, same tick ceiling: order and collateral");
            assertEq(simple.inRange, collateral.inRange, "same principal, same group ceiling: simple and collateral");
            assertEq(order.inRange, collateral.inRange, "same principal, same group ceiling: order and collateral");
        }
        _check("capacity");
        exercised_ = true;
    }

    function _capacityFresh(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _capacityScenario(s, false);
    }

    function _capacitySeasoned(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _capacityScenario(s, true);
    }

    function _orderValue() internal view returns (uint256 value_) {
        for (uint256 i; i < bobOrders.length; ++i) {
            OrderValue memory v = _p().getOrderValue(bobOrders[i]);
            value_ += v.value;
        }
    }

    function _collateralValue() internal returns (uint256 value_) {
        uint256 snap = vm.snapshotState();
        (bool ok,) = _toggleCollateral(carol, carolLoan, false);
        if (ok) value_ = _p().getLoan(carolLoan).collateral;
        vm.revertToState(snap);
    }

    function _readYield() internal returns (Earned memory y_) {
        (y_.lp,) = _p().previewMintBasis();
        (,, y_.simple) = _p().getSupplyPosition(theLender, true);
        y_.order = _orderValue();
        y_.collateral = _collateralValue();
        uint256 snap = vm.snapshotState();
        pair.updateState();
        (y_.protocol,) = _p().getAccumulatedProtocolFees();
        vm.revertToState(snap);
    }

    function _assertSameGrowth(uint256 a0, uint256 a1, uint256 b0, uint256 b1, string memory what) internal pure {
        assertGt(a1, a0, string.concat(what, ": the first one earned"));
        if (b0 * (a1 - a0 - 1) >= a0 + 1) assertGt(b1, b0, string.concat(what, ": the second one earned"));
        else assertGe(b1, b0, string.concat(what, ": the second one, under one unit of gain, lost nothing"));
        assertApproxEqRel(
            FixedPointMathLib.fullMulDiv(a1, 1e27, a0), FixedPointMathLib.fullMulDiv(b1, 1e27, b0), 1e10, what
        );
    }

    function _interestScenario(Shape memory s) internal returns (bool exercised_) {
        _openShape(s);
        _resetActors();
        _setLendFactor(true, 50_000);
        uint256 x = _reserve(true) / 50;
        if (!_carolBorrows(false, _reserve(false) / 400)) {
            why = "Carol could not borrow";
            return false;
        }
        (bool ok,) = _toggleCollateral(carol, carolLoan, true);
        if (!ok) {
            why = "Carol's collateral could not be lent";
            return false;
        }
        if (_lend(theLender, true, x) == 0) {
            why = "the simple lend did not land";
            return false;
        }
        if (_placeLent(bob, true, x) == 0) {
            why = "no lent order could be placed";
            return false;
        }
        _borrowUpTo(true, _borrowed(true) + _reserve(true) / 200);
        if (_borrowed(true) == 0) {
            why = "nothing could be borrowed on the side";
            return false;
        }
        Earned memory y0 = _readYield();
        _nextBlock(_interestWait());
        if (_interestGuard()) {
            why = "a loan fell due during the wait";
            return false;
        }
        Earned memory y1 = _readYield();
        (InterestParams memory rates,) = _p().getInterestParams();
        if (_p().calcVariableInterestRate0() == 0) {
            assertEq(y1.simple, y0.simple, "rates at 0: a simple lend earns nothing");
            assertEq(y1.order, y0.order, "rates at 0: a lent order earns nothing");
            assertEq(y1.lp, y0.lp, "rates at 0: the LP reserve earns nothing");
            assertEq(y1.protocol, y0.protocol, "rates at 0: the protocol takes nothing");
            pair.updateState();
            _check("interest at rate 0");
            return true;
        }
        _assertSameGrowth(
            y0.simple, y1.simple, y0.lp, y1.lp, "a simple lend and the LP reserve earn the same per token"
        );
        _assertSameGrowth(y0.simple, y1.simple, y0.order, y1.order, "a simple lend and a lent order earn the same");
        if (y1.collateral != 0 && y0.collateral != 0) {
            _assertSameGrowth(
                y0.simple, y1.simple, y0.collateral, y1.collateral, "a simple lend and a lent collateral earn the same"
            );
        }
        if (rates.protocolInterestFeePips == 0) {
            assertEq(y1.protocol, y0.protocol, "protocol share at 0: the protocol takes nothing of the interest");
        } else {
            assertGt(y1.protocol, y0.protocol, "the protocol takes its share of the interest");
        }
        pair.updateState();
        _check("interest");
        exercised_ = true;
    }

    function _oneYear(uint256 lendUnits, uint256 borrowUnits, uint32 lendFactorBps, Shape memory s)
        internal
        returns (bool ok_, Earned memory gain_)
    {
        _openFresh(s, 1000, 500);
        _widen();
        ladderStart = 12;
        _setLendFactor(true, lendFactorBps);
        uint256 unit = _unit(true);
        if (_lend(theLender, true, lendUnits * unit) != lendUnits * unit) return (false, gain_);
        if (!_borrowUpTo(true, borrowUnits * unit)) return (false, gain_);
        console2.log(
            string.concat(
                "ATTRIBUTION|",
                vm.toString(lendUnits),
                " lent, ",
                vm.toString(borrowUnits),
                " borrowed|reserve not lent out, simple lends not lent out, yearly rate (millionths)"
            ),
            _p().getFreeReserve(true) * 1e6 / unit,
            _p().getAvailableSupplyEscrow(true) * 1e6 / unit,
            _p().calcVariableInterestRate0() / 1e21
        );
        Earned memory y0;
        (y0.lp,) = _p().previewMintBasis();
        (,, y0.simple) = _p().getSupplyPosition(theLender, true);
        (y0.protocol,) = _p().getAccumulatedProtocolFees();
        _nextBlock(365 days);
        pair.updateState();
        Earned memory y1;
        (y1.lp,) = _p().previewMintBasis();
        (,, y1.simple) = _p().getSupplyPosition(theLender, true);
        (y1.protocol,) = _p().getAccumulatedProtocolFees();
        gain_.lp = y1.lp - y0.lp;
        gain_.simple = y1.simple - y0.simple;
        gain_.protocol = y1.protocol - y0.protocol;
        _check("one year");
        ok_ = true;
    }

    function _logYear(string memory label, Earned memory g, uint256 unit) internal pure {
        console2.log(
            string.concat("INTEREST|", label, "|LP, lenders, protocol (millionths of a token)"),
            g.lp * 1e6 / unit,
            g.simple * 1e6 / unit,
            g.protocol * 1e6 / unit
        );
    }

    function _satelliteScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        (address supply0,) = _p().getSupplyTokens();
        uint256 assets = _reserve(true) / 30;
        vm.startPrank(theLender);
        token0.approve(supply0, type(uint256).max);
        vm.stopPrank();
        uint256 snap = vm.snapshotState();
        uint256 booked = _lend(theLender, true, assets);
        if (booked == 0) {
            why = "the simple lend did not land";
            return false;
        }
        (uint128 rawPair, uint128 sharesPair,) = _p().getSupplyPosition(theLender, true);
        uint256 capPair = _cap(true);
        uint256 heldPair = token0.balanceOf(address(pair));
        vm.revertToState(snap);
        vm.startPrank(theLender);
        uint256 minted = IERC4626(supply0).deposit(assets, theLender);
        vm.stopPrank();
        (uint128 rawToken, uint128 sharesToken,) = _p().getSupplyPosition(theLender, true);
        assertEq(minted, sharesPair, "the supply token mints the shares the pair mints");
        assertEq(sharesToken, sharesPair, "same position shares");
        assertEq(rawToken, rawPair, "same principal");
        assertEq(_cap(true), capPair, "same borrowable");
        assertEq(token0.balanceOf(address(pair)), heldPair, "same tokens in the pool");
        assertEq(IERC4626(supply0).balanceOf(theLender), sharesToken, "the supply token shows the position");
        assertEq(
            IERC4626(supply0).maxWithdraw(theLender),
            _p().getMaxUnlendAssets(theLender, true),
            "the supply token quotes the pair's exit"
        );
        _satelliteExit(supply0, assets / 3);
        _check("satellite");
        exercised_ = true;
    }

    function _satelliteExit(address supply0, uint256 assets) internal {
        uint256 snap = vm.snapshotState();
        uint256 before = token0.balanceOf(theLender);
        (bool ok,) = _unlendAssets(theLender, true, assets);
        assertTrue(ok, "the pair's exit lands");
        uint256 paidPair = token0.balanceOf(theLender) - before;
        (uint128 rawPair, uint128 sharesPair,) = _p().getSupplyPosition(theLender, true);
        uint256 capPair = _cap(true);
        vm.revertToState(snap);
        vm.startPrank(theLender);
        IERC4626(supply0).withdraw(assets, theLender, theLender);
        vm.stopPrank();
        (uint128 rawToken, uint128 sharesToken,) = _p().getSupplyPosition(theLender, true);
        assertEq(token0.balanceOf(theLender) - before, paidPair, "same payout");
        assertEq(sharesToken, sharesPair, "same shares left");
        assertEq(rawToken, rawPair, "same principal left");
        assertEq(_cap(true), capPair, "same borrowable after");
    }

    function _heldSetup(Shape memory s) internal returns (bool ok_, Held memory h_) {
        _openSeasoned(s);
        _setLendFactor(true, 100_000);
        uint256 x = _reserve(true) / 200;
        if (_lend(theLender, true, x) == 0 || _lend(theLender, false, _reserve(false) / 200) == 0) {
            why = "the two simple lends did not land";
            return (false, h_);
        }
        if (!_placeOneLent(bob, x) || bobOrders.length != 1) {
            why = "one lent order could not be placed";
            return (false, h_);
        }
        uint256 lent = _lent(true);
        if (!_carolBorrows(false, _reserve(false) / 400)) {
            why = "Carol could not borrow";
            return (false, h_);
        }
        (bool lentOk,) = _toggleCollateral(carol, carolLoan, true);
        if (!lentOk) {
            why = "Carol's collateral could not be lent";
            return (false, h_);
        }
        h_.collateralLent = _lent(true) - lent;
        h_.orderId = bobOrders[0];
        ok_ = _heldRead(h_);
    }

    function _heldRead(Held memory h) internal returns (bool ok_) {
        bool found;
        (found, h.loan) = _loanWithRoom(theBorrower, true, _reserve(true) / 1000);
        if (!found) {
            why = "no tick admits the loan";
            return false;
        }
        (,, h.lendValue) = _p().getSupplyPosition(theLender, true);
        h.otherQuoted = _p().getMaxUnlendAssets(theLender, false);
        h.orderValue = _p().getOrderValue(h.orderId).value;
        h.lent = _lent(true);
        h.cap = _cap(true);
        h.theLender0 = token0.balanceOf(theLender);
        h.theLender1 = token1.balanceOf(theLender);
        h.bob0 = token0.balanceOf(bob);
        h.carol0 = token0.balanceOf(carol);
        if (h.otherQuoted == 0 || h.lendValue == 0 || h.orderValue == 0 || h.collateralLent == 0) {
            why = "a position of the scenario is empty";
            return false;
        }
        ok_ = true;
    }

    function _queueHeldDoors(Held memory h) internal {
        (address supply0,) = _p().getSupplyTokens();
        (, uint128 shares,) = _p().getSupplyPosition(theLender, true);
        _queuePair(theBorrower, abi.encodeCall(IHumanSpecSingleLoanDoor.borrow, (h.loan)));
        _queuePair(theLender, abi.encodeCall(IUniPoolPairViews.getMaxUnlendAssets, (theLender, true)));
        _queuePair(theLender, abi.encodeCall(IUniPoolPairViews.getMaxUnlendShares, (theLender, true)));
        _queuePair(theLender, abi.encodeCall(IUniPoolPairViews.getLentExitCapacity, (true)));
        _queue(theLender, supply0, abi.encodeCall(IERC4626.maxWithdraw, (theLender)));
        _queuePair(theLender, abi.encodeCall(IUniPoolPairViews.getMaxUnlendAssets, (theLender, false)));
        _queuePair(
            theLender, abi.encodeCall(IUniPoolPairCore.unlendAssets, (false, uint128(h.otherQuoted), address(0)))
        );
        _queuePair(
            theLender, abi.encodeCall(IUniPoolPairCore.unlendAssets, (true, uint128(h.lendValue / 2), address(0)))
        );
        _queuePair(theLender, abi.encodeCall(IUniPoolPairCore.unlendShares, (true, shares / 2, address(0))));
        _queuePair(bob, _cancelCall(h.orderId, true));
        _queuePair(bob, _cancelCall(h.orderId, false));
        _queuePair(
            carol,
            abi.encodeCall(IUniPoolPairCore.unlendCollateral, (carolLoan, LoanBook.batchOf(address(pair), carolLoan)))
        );
        _queuePair(carol, _repayCall(carolLoan, true));
        _queuePair(carol, _repayCall(carolLoan, false));
    }

    function _assertHeldViews(Held memory h, HumanSpecResult[] memory r) internal view {
        assertEq(_word(r[HELD_MAX_ASSETS]), 0, "in the loan's transaction the lender's largest exit reads 0");
        assertEq(_word(r[HELD_MAX_SHARES]), 0, "in the loan's transaction it reads 0 in shares too");
        assertEq(_word(r[HELD_SIDE_VIEW]), 0, "in the loan's transaction the side-level view reads 0");
        assertEq(_word(r[HELD_TOKEN_VIEW]), 0, "in the loan's transaction the supply token announces no withdrawal");
        assertEq(
            _word(r[HELD_OTHER_VIEW]), h.otherQuoted, "other token: the largest exit reads what it read before the loan"
        );
        assertTrue(r[HELD_OTHER_UNLEND].ok, "other token: the lend leaves in the loan's transaction");
        assertEq(token1.balanceOf(theLender) - h.theLender1, h.otherQuoted, "other token: paid in tokens");
    }

    function _assertHeldLend(Held memory h, HumanSpecResult[] memory r) internal view {
        bytes4 held = IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector;
        assertEq(_refusal(r[HELD_UNLEND_ASSETS]), held, "simple lend: refused by assets in the loan's transaction");
        assertEq(_refusal(r[HELD_UNLEND_SHARES]), held, "simple lend: refused by shares in the loan's transaction");
        assertEq(token0.balanceOf(theLender), h.theLender0, "simple lend: no token left the pool");
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        assertEq(value, h.lendValue, "simple lend: the position is whole");
    }

    function _assertHeldOrder(Held memory h, HumanSpecResult[] memory r) internal {
        assertEq(
            _refusal(r[HELD_CANCEL_CASH]),
            IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector,
            "lent order: a cancel that demands tokens is refused in the loan's transaction"
        );
        assertTrue(r[HELD_CANCEL].ok, "lent order: a cancel without the cash flag still lands");
        (uint256 paid, bytes memory kept) = abi.decode(r[HELD_CANCEL].ret, (uint256, bytes));
        OrderBook.keep(OrderBook.BOOK, address(pair), kept);
        assertEq(paid, 0, "lent order: it pays no token");
        assertEq(token0.balanceOf(bob), h.bob0, "lent order: no token left the pool");
        (,, uint256 value) = _p().getSupplyPosition(bob, true);
        assertApproxEqAbs(value, h.orderValue, 2, "lent order: Bob holds lend shares of the same value");
    }

    function _assertHeldCollateral(Held memory h, HumanSpecResult[] memory r) internal {
        bytes4 held = IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector;
        assertEq(_refusal(r[HELD_UNLEND_COLLATERAL]), held, "lent collateral: it cannot be unlent in that transaction");
        assertEq(_refusal(r[HELD_REPAY_CASH]), held, "lent collateral: a repay that demands tokens is refused");
        assertTrue(r[HELD_REPAY].ok, "lent collateral: a repay that accepts shares still lands");
        (bool repaid,, bytes memory kept) = abi.decode(r[HELD_REPAY].ret, (bool, uint256, bytes));
        LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        assertTrue(repaid, "lent collateral: the loan is repaid");
        assertEq(token0.balanceOf(carol), h.carol0, "lent collateral: no token left the pool");
        (uint128 raw,,) = _p().getSupplyPosition(carol, true);
        assertApproxEqAbs(raw, h.collateralLent, 2, "lent collateral: Carol holds a simple lend of the same principal");
    }

    function _leavesInTheNextTransaction(address who, string memory what) internal returns (uint256 out_) {
        (,, uint256 value) = _p().getSupplyPosition(who, true);
        assertEq(
            _p().getMaxUnlendAssets(who, true),
            value,
            string.concat(what, ": in the next transaction the whole position can leave")
        );
        uint256 before = token0.balanceOf(who);
        (bool ok,) = _unlendAssets(who, true, value);
        assertTrue(ok, string.concat(what, ": in the next transaction it leaves"));
        out_ = token0.balanceOf(who) - before;
        assertEq(out_, value, string.concat(what, ": paid in tokens"));
        assertGe(_cap(true), _debt(true), string.concat(what, ": borrowed <= borrowable after the exit"));
    }

    function _heldScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Held memory h) = _heldSetup(s);
        if (!ok) return false;
        _queueHeldDoors(h);
        HumanSpecResult[] memory r = _runQueued();
        if (!r[HELD_LOAN].ok) {
            why = "the loan did not land";
            return false;
        }
        _keepLoan(r[HELD_LOAN]);
        _assertHeldViews(h, r);
        _assertHeldLend(h, r);
        _assertHeldOrder(h, r);
        _assertHeldCollateral(h, r);
        assertApproxEqAbs(_lent(true), h.lent, 4, "the lent capital of the borrowed token is still in the pool");
        assertApproxEqAbs(_cap(true), h.cap, 4, "the borrowable did not fall in the loan's transaction");
        _check("lent capital held in the loan's transaction");
        assertEq(_leavesInTheNextTransaction(theLender, "simple lend"), h.lendValue, "simple lend: it leaves whole");
        assertApproxEqAbs(
            _leavesInTheNextTransaction(bob, "lent order"),
            h.orderValue,
            2,
            "lent order: its shares leave for the tokens the cancel owed"
        );
        assertApproxEqAbs(
            _leavesInTheNextTransaction(carol, "lent collateral"),
            h.collateralLent,
            2,
            "lent collateral: its shares leave for the collateral the repay owed"
        );
        _check("lent capital out in the next transaction");
        console2.log(
            "HELD|loan booked, then held in its transaction: simple lend, lent order",
            h.loan.loanParams.amountOut,
            h.lendValue,
            h.orderValue
        );
        console2.log("HELD|lent collateral held in the same transaction", h.collateralLent);
        exercised_ = true;
    }

    function _notHeldAtLendRatioZeroScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, Held memory h) = _heldSetup(s);
        if (!ok) return false;
        factory.setLendBorrowBps(0, _pairList());
        if (!_heldRead(h)) return false;
        _queuePair(theBorrower, abi.encodeCall(IHumanSpecSingleLoanDoor.borrow, (h.loan)));
        _queuePair(theLender, abi.encodeCall(IUniPoolPairViews.getMaxUnlendAssets, (theLender, true)));
        _queuePair(theLender, abi.encodeCall(IUniPoolPairViews.getLentExitCapacity, (true)));
        _queuePair(theLender, abi.encodeCall(IUniPoolPairCore.unlendAssets, (true, uint128(h.lendValue), address(0))));
        _queuePair(bob, _cancelCall(h.orderId, true));
        _queuePair(carol, _repayCall(carolLoan, true));
        HumanSpecResult[] memory r = _runQueued();
        if (!r[FREE_LOAN].ok) {
            why = "the loan did not land";
            return false;
        }
        _keepLoan(r[FREE_LOAN]);
        assertEq(_word(r[FREE_MAX_ASSETS]), h.lendValue, "lend ratio 0: after the loan the whole lend can still leave");
        assertGt(_word(r[FREE_SIDE_VIEW]), 0, "lend ratio 0: the side-level view stays open");
        assertTrue(r[FREE_UNLEND_ASSETS].ok, "lend ratio 0: the simple lend leaves in the loan's transaction");
        assertEq(
            token0.balanceOf(theLender) - h.theLender0, h.lendValue, "lend ratio 0: the simple lend is paid in tokens"
        );
        _assertOrderAndCollateralPaid(h, r);
        _check("lend ratio 0, nothing held in the loan's transaction");
        exercised_ = true;
    }

    function _assertOrderAndCollateralPaid(Held memory h, HumanSpecResult[] memory r) internal {
        assertTrue(r[FREE_CANCEL_CASH].ok, "lend ratio 0: the lent order leaves in tokens in the loan's transaction");
        (uint256 paid, bytes memory kept) = abi.decode(r[FREE_CANCEL_CASH].ret, (uint256, bytes));
        OrderBook.keep(OrderBook.BOOK, address(pair), kept);
        assertEq(token0.balanceOf(bob) - h.bob0, paid, "lend ratio 0: the lent order is paid in tokens");
        assertApproxEqAbs(paid, h.orderValue, 2, "lend ratio 0: the lent order is paid its value");
        assertTrue(r[FREE_REPAY_CASH].ok, "lend ratio 0: the repay that demands tokens lands");
        bool repaid;
        (repaid,, kept) = abi.decode(r[FREE_REPAY_CASH].ret, (bool, uint256, bytes));
        LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        assertTrue(repaid, "lend ratio 0: the loan is repaid");
        assertGe(
            token0.balanceOf(carol) - h.carol0 + 2, h.collateralLent, "lend ratio 0: the collateral is paid in tokens"
        );
    }

    function _widenedLoan(int24 tick, Levels memory before) internal returns (uint256 amount_) {
        Levels memory widened = _levels(tick);
        uint256 honest = FixedPointMathLib.min(before.onTick, before.inRange);
        amount_ = FixedPointMathLib.min(widened.onTick, widened.inRange);
        if (amount_ <= honest) {
            why = "the lend did not widen the tick";
            return 0;
        }
        if (_loanLands(tick, amount_)) return amount_;
        amount_ = FixedPointMathLib.min(amount_, 2 * honest);
        if (!_loanLands(tick, amount_)) {
            why = "the loan on the widened tick did not land";
            amount_ = 0;
        }
    }

    function _nextTransactionScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _setLendFactor(true, 100_000);
        (bool found, int24 tick) = _boundTick();
        if (!found) {
            why = "no tick is bound by its own ceiling";
            return false;
        }
        Levels memory before = _levels(tick);
        if (_lend(theLender, true, 5 * _reserve(true)) == 0) {
            why = "the simple lend did not land";
            return false;
        }
        uint256 amount = _widenedLoan(tick, before);
        if (amount == 0) return false;
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        _queuePair(
            theBorrower, abi.encodeCall(IHumanSpecSingleLoanDoor.borrow, (_loanParams(theBorrower, true, amount, tick)))
        );
        _queuePair(theLender, abi.encodeCall(IUniPoolPairViews.getMaxUnlendAssets, (theLender, true)));
        _queuePair(theLender, abi.encodeCall(IUniPoolPairCore.unlendAssets, (true, uint128(value), address(0))));
        HumanSpecResult[] memory r = _runQueued();
        if (!r[0].ok) {
            why = "the loan on the widened tick did not land";
            return false;
        }
        _keepLoan(r[0]);
        assertEq(_word(r[1]), 0, "in the loan's transaction the lender's largest exit reads 0");
        assertEq(
            _refusal(r[2]),
            IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector,
            "in the loan's transaction the lend cannot leave"
        );
        if (_p().getMaxUnlendAssets(theLender, true) != value) {
            why = "the lend cannot leave whole";
            return false;
        }
        (bool ok,) = _unlendAssets(theLender, true, value);
        assertTrue(ok, "main: the lend leaves whole in the transaction after the loan");
        assertGe(_cap(true), _debt(true), "main: the common exit rule holds");
        assertEq(_levels(tick).onTick, 0, "main: the tick is full once the lend is gone");
        assertGt(amount, before.onTick, "main: the loan is larger than the tick admitted without the lend");
        console2.log("NEXT-TX|tick admitted before the lend, loan it carries once the lend left", before.onTick, amount);
        _check("lend out in the transaction after the loan");
        exercised_ = true;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLendTest is HumanSpecLendFixture {
    function test_exitRule_workedExample_tenCurves() public {
        assertGt(_census(_workedExitExample, "exit rule, the worked example", 6), 0, "no shape reached the example");
    }

    function testFuzz_exitRule_workedExample(uint256 seed) public {
        _workedExitExample(_seededShape(seed));
    }

    function test_exitRule_sameForTheThreeForms_tenCurves() public {
        assertGt(_census(_threeFormsExitScenario, "exit rule, three forms", 6), 0, "no shape reached the limit");
    }

    function testFuzz_exitRule_sameForTheThreeForms(uint256 seed) public {
        _threeFormsExitScenario(_seededShape(seed));
    }

    function test_exitRule_seasonedPool_cashExitsKeepBorrowedWithinBorrowable_tenCurves() public {
        assertGt(_census(_seasonedExitScenario, "exit rule, seasoned pool", 6), 0, "no shape held an exit");
    }

    function testFuzz_exitRule_seasonedPool_cashExitsKeepBorrowedWithinBorrowable(uint256 seed) public {
        _seasonedExitScenario(_seededShape(seed));
    }

    function test_depositCeiling_sharedByTheThreeForms_tenCurves() public {
        assertGt(_census(_budgetScenario, "deposit ceiling", 6), 0, "no shape exercised the ceiling");
    }

    function testFuzz_depositCeiling_sharedByTheThreeForms(uint256 seed) public {
        _budgetScenario(_seededShape(seed));
    }

    function _lentRoomAtTheDefaultSettings(uint256 curve) internal pure returns (uint256[3] memory thousandths_) {
        uint256[3][CURVES] memory table = [
            [uint256(9965), 25_527, 25_527],
            [uint256(11_287), 25_783, 25_783],
            [uint256(11_925), 30_568, 30_568],
            [uint256(78_264), 46_304, 46_304],
            [uint256(346_021), 146_955, 146_955],
            [uint256(816_171), 308_525, 308_525],
            [uint256(816_171), 308_525, 308_525],
            [uint256(1_000_000), 514_521, 514_521],
            [uint256(1_000_000), 727_101, 727_101],
            [uint256(0), 0, 0]
        ];
        thousandths_ = table[curve];
    }

    function _lentRoomOnCurve(uint256 i) internal returns (Ceilings memory c_) {
        Shape memory s = _loopShape(i);
        uint256 unit = 10 ** uint256(s.decimals0);
        uint256 snap = vm.snapshotState();
        c_ = _lentOrderCeilingsRun(s);
        vm.revertToState(snap);
        console2.log(
            string.concat("LENT-ORDER|", _shapeName(s), "|room on its tick, in its group, resting at the end"),
            c_.onTick * 1000 / unit,
            c_.inGroup * 1000 / unit,
            c_.resting * 1000 / unit
        );
        console2.log(
            string.concat("LENT-ORDER|", _shapeName(s), "|refused by its tick, its group, the common ceiling"),
            c_.byTick ? 1 : 0,
            c_.byGroup ? 1 : 0,
            c_.byCommon ? 1 : 0
        );
    }

    function test_lentOrder_limitedByItsTickAndItsGroup_commonDepositCeilingStaysGlobal_tenCurves() public {
        Ceilings[] memory measured = new Ceilings[](CURVES);
        for (uint256 i; i < CURVES; ++i) {
            measured[i] = _lentRoomOnCurve(i);
        }
        uint256[3] memory refusedBy;
        for (uint256 i; i < CURVES; ++i) {
            Ceilings memory c = measured[i];
            uint256[3] memory pinned = _lentRoomAtTheDefaultSettings(i);
            uint256 unit = 10 ** uint256(_loopShape(i).decimals0);
            assertEq(c.common, 1000 * unit, "the common ceiling of deposits is 1000");
            assertLt(c.room, c.common, "one lent order cannot take the whole common ceiling");
            assertEq(c.onTick * 1000 / unit, pinned[0], "what its tick admits, in thousandths of a token");
            assertEq(c.inGroup * 1000 / unit, pinned[1], "what its group of ticks admits, in thousandths");
            assertEq(c.resting * 1000 / unit, pinned[2], "what rests in its group at the end, in thousandths");
            if (c.byTick) ++refusedBy[0];
            if (c.byGroup) ++refusedBy[1];
            if (c.byCommon) ++refusedBy[2];
        }
        assertEq(refusedBy[0], 8, "curves where a lent order was refused by its tick");
        assertEq(refusedBy[1], 9, "curves where a lent order was refused by its group of ticks");
        assertEq(refusedBy[2], 9, "curves where a lent order was refused by the common ceiling");
    }

    function testFuzz_lentOrder_limitedByItsTickAndItsGroup_commonDepositCeilingStaysGlobal(uint256 seed) public {
        Ceilings memory c = _lentOrderCeilingsRun(_seededShape(seed));
        assertLt(c.room, c.common, "at the default settings one lent order never takes the whole common ceiling");
    }

    function test_lendRaisesBorrowable_threeForms_threeLevels_tenCurves() public {
        assertGt(_census(_capacityFresh, "borrowable raised, fresh pool", 6), 0, "no fresh shape exercised");
        assertGt(_census(_capacitySeasoned, "borrowable raised, seasoned pool", 6), 0, "no seasoned shape exercised");
    }

    function testFuzz_lendRaisesBorrowable_threeForms_threeLevels(uint256 seed) public {
        _capacityScenario(_seededShape(seed), (seed >> 200) % 2 == 0);
    }

    function test_interest_sameRatePerToken_lpAndTheThreeForms_tenCurves() public {
        assertGt(_census(_interestScenario, "interest", 6), 0, "no shape accrued interest");
    }

    function testFuzz_interest_sameRatePerToken_lpAndTheThreeForms(uint256 seed) public {
        _interestScenario(_seededShape(seed));
    }

    function test_interest_workedExamples_numbers_tenCurves() public {
        uint256 exercised;
        for (uint256 i; i < CURVES; ++i) {
            Shape memory s = _loopShape(i);
            uint256 snap = vm.snapshotState();
            (bool okHalf, Earned memory half) = _oneYear(1000, 500, 10_000, s);
            uint256 unit = okHalf ? _unit(true) : 1;
            vm.revertToState(snap);
            (bool okFull, Earned memory full) = _oneYear(1000, 1000, 10_000, s);
            vm.revertToState(snap);
            (bool okCrowd, Earned memory crowd) = _oneYear(100_000, 500, 1_000_000, s);
            vm.revertToState(snap);
            if (!okHalf || !okFull || !okCrowd) {
                console2.log(string.concat("SKIPPED|interest numbers|", _shapeName(s)));
                continue;
            }
            ++exercised;
            console2.log(string.concat("EXERCISED|interest numbers|", _shapeName(s)));
            _logYear("LP 1000, lenders 1000, 500 borrowed, one year", half, unit);
            _logYear("LP 1000, lenders 1000, 1000 borrowed, one year", full, unit);
            _logYear("LP 1000, lenders 100000, 500 borrowed, one year", crowd, unit);
            assertApproxEqRel(half.lp, half.simple, 1e13, "500 borrowed: LP 1000 and lenders 1000 earn the same");
            assertApproxEqRel(full.lp, full.simple, 1e13, "1000 borrowed: LP 1000 and lenders 1000 earn the same");
            assertGt(full.lp, half.lp, "more borrowed, more interest");
            assertApproxEqRel(crowd.lp * 100, crowd.simple, 1e15, "lenders 100 times larger earn 100 times the LP");
            assertLt(crowd.lp, half.lp, "more lenders, less interest for the same LP reserve");
        }
        assertGt(exercised, 0, "no shape reached the examples");
    }

    function test_lendByThePair_equalsLendByTheSupplyToken_tenCurves() public {
        assertGt(_census(_satelliteScenario, "pair and supply token", 6), 0, "no shape exercised");
    }

    function testFuzz_lendByThePair_equalsLendByTheSupplyToken(uint256 seed) public {
        _satelliteScenario(_seededShape(seed));
    }

    function test_lentExit_refusedInTheTransactionThatBorrowedItsToken_openInTheNext_tenCurves() public {
        assertGt(_census(_heldScenario, "lent capital held in the loan's transaction", 6), 0, "no shape");
    }

    function testFuzz_lentExit_refusedInTheTransactionThatBorrowedItsToken_openInTheNext(uint256 seed) public {
        _heldScenario(_seededShape(seed));
    }

    function test_lentExit_notHeldInTheLoanTransaction_whenLendsAddNoBorrowable_tenCurves() public {
        assertGt(_census(_notHeldAtLendRatioZeroScenario, "lend ratio 0, nothing held", 6), 0, "no shape");
    }

    function testFuzz_lentExit_notHeldInTheLoanTransaction_whenLendsAddNoBorrowable(uint256 seed) public {
        _notHeldAtLendRatioZeroScenario(_seededShape(seed));
    }

    function test_main_lendLeavesInTheNextTransaction_tickKeepsALoanLargerThanItAdmitted_tenCurves() public {
        assertGt(_census(_nextTransactionScenario, "lend out in the transaction after the loan", 6), 0, "no shape");
    }

    function testFuzz_main_lendLeavesInTheNextTransaction_tickKeepsALoanLargerThanItAdmitted(uint256 seed) public {
        _nextTransactionScenario(_seededShape(seed));
    }

    function _reserveFalls(Shape memory s) internal returns (bool exercised_, uint256 expected_, uint256 got_) {
        _openFresh(s, 1000, 500);
        uint256 unit = _unit(true);
        assertEq(_p().getLendFactor(true), 10_000, "lend factor 100 %");
        if (_lend(theLender, true, 1000 * unit) != 1000 * unit) return (false, 0, 0);
        if (!_burnShare(1, 2)) return (false, 0, 0);
        (exercised_, expected_, got_) = (true, _ruleBorrowable(true), _cap(true));
        console2.log(
            string.concat(
                "RULE|reserve falls|", _shapeName(s), "|reserve, expected, measured (thousandths of a token)"
            ),
            _reserve(true) * 1000 / unit,
            expected_ * 1000 / unit,
            got_ * 1000 / unit
        );
    }

    function test_borrowable_lentCountsOnlyUpToReserveTimesLendFactor_workedExample_tenCurves() public {
        uint256 exercised;
        uint256 conform;
        for (uint256 i; i < CURVES; ++i) {
            uint256 snap = vm.snapshotState();
            (bool ok, uint256 expected, uint256 got) = _reserveFalls(_loopShape(i));
            vm.revertToState(snap);
            if (!ok) continue;
            ++exercised;
            if (got == expected) ++conform;
        }
        assertGt(exercised, 0, "no shape reached the example");
        assertEq(conform, exercised, "the lent counted in the borrowable is capped at reserve times lend factor");
    }

    function testFuzz_borrowable_lentCountsOnlyUpToReserveTimesLendFactor(uint256 seed) public {
        _openSeasoned(_seededShape(seed));
        uint256 room = _p().getMaxLendAssets(true);
        vm.assume(room != 0);
        vm.assume(_lend(theLender, true, room) != 0);
        vm.assume(_burnShare(2, 5));
        assertEq(_cap(true), _ruleBorrowable(true), "the lent counted is capped at reserve times lend factor");
    }
}

contract HumanSpecLendHandler {
    HumanSpecLendInvariantBase internal immutable suite;

    constructor(HumanSpecLendInvariantBase suite_) {
        suite = suite_;
    }

    function lend(uint256 seed) external {
        _run(abi.encodeCall(suite.actLend, (seed)));
    }

    function unlend(uint256 seed) external {
        _run(abi.encodeCall(suite.actUnlend, (seed)));
    }

    function placeLent(uint256 seed) external {
        _run(abi.encodeCall(suite.actPlaceLent, (seed)));
    }

    function cancelLent(uint256 seed) external {
        _run(abi.encodeCall(suite.actCancelLent, (seed)));
    }

    function toggleCollateral(uint256 seed) external {
        _run(abi.encodeCall(suite.actToggleCollateral, (seed)));
    }

    function borrow(uint256 seed) external {
        _run(abi.encodeCall(suite.actBorrow, (seed)));
    }

    function repay(uint256 seed) external {
        _run(abi.encodeCall(suite.actRepay, (seed)));
    }

    function swap(uint256 seed) external {
        _run(abi.encodeCall(suite.actSwap, (seed)));
    }

    function wait(uint256 seed) external {
        _run(abi.encodeCall(suite.actWait, (seed)));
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

abstract contract HumanSpecLendInvariantBase is HumanSpecLendFixture {
    HumanSpecLendHandler internal handler;
    uint256 public exitsInCash;
    uint256 public exitsRefused;
    uint256 public deposits;
    bool public exitLeftBorrowedAboveBorrowable;
    bool public depositPassedTheCeiling;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public virtual override {
        super.setUp();
        _openSeasoned(_invariantShape());
        _widen();
        factory.setBorrowLimitBps(300, _pairList());
        _setLendFactor(true, 30_000);
        if (_carolBorrows(false, _reserve(false) / 400)) _toggleCollateral(carol, carolLoan, true);
        _lend(theLender, true, _reserve(true) / 20);
        _placeLent(bob, true, _reserve(true) / 20);
        _borrowUpTo(true, _cap(true) * 9 / 10);
        handler = new HumanSpecLendHandler(this);
        targetContract(address(handler));
    }

    function _afterDeposit(uint256 lentBefore) internal {
        if (_lent(true) <= lentBefore) return;
        ++deposits;
        if (_lent(true) > _reserve(true) * _p().getLendFactor(true) / BPS) depositPassedTheCeiling = true;
    }

    function _afterExit(uint256 lentBefore, bool ok, bool cash) internal {
        if (!ok) {
            ++exitsRefused;
            return;
        }
        if (!cash || _lent(true) >= lentBefore) return;
        ++exitsInCash;
        if (_cap(true) < _debt(true)) exitLeftBorrowedAboveBorrowable = true;
    }

    function actLend(uint256 seed) external {
        pair.updateState();
        uint256 lent = _lent(true);
        _lend(theLender, true, bound(seed, 1, _reserve(true) / 5));
        _afterDeposit(lent);
    }

    function actUnlend(uint256 seed) external {
        pair.updateState();
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        if (value == 0) return;
        uint256 lent = _lent(true);
        uint256 quoted = _p().getMaxUnlendAssets(theLender, true);
        uint256 assets = seed % 3 == 0 && quoted != 0 ? quoted : bound(seed >> 8, 1, value);
        (bool ok,) = _unlendAssets(theLender, true, assets);
        if (assets == quoted && !ok) exitLeftBorrowedAboveBorrowable = true;
        _afterExit(lent, ok, true);
    }

    function actPlaceLent(uint256 seed) external {
        pair.updateState();
        uint256 lent = _lent(true);
        _placeLent(bob, true, bound(seed, 1, _reserve(true) / 10));
        _afterDeposit(lent);
    }

    function actCancelLent(uint256 seed) external {
        pair.updateState();
        if (bobOrders.length == 0) return;
        uint256 id = bobOrders[seed % bobOrders.length];
        OrderValue memory v = _p().getOrderValue(id);
        if (v.closed || v.value == 0) return;
        uint256 lent = _lent(true);
        uint256 amountOut = (seed >> 8) % 2 == 0 ? 0 : bound(seed >> 16, 1, v.value);
        (bool ok, uint256 paid,) = _cancel(bob, id, amountOut, (seed >> 4) % 2 == 0);
        _afterExit(lent, ok, paid != 0);
    }

    function actToggleCollateral(uint256) external {
        pair.updateState();
        if (!carolHasLoan) return;
        LoanInfo memory loan = _p().getLoan(carolLoan);
        if (loan.owner != carol) return;
        uint256 lent = _lent(true);
        (bool ok,) = _toggleCollateral(carol, carolLoan, !loan.isLent);
        if (loan.isLent) _afterExit(lent, ok, true);
        else _afterDeposit(lent);
    }

    function actBorrow(uint256 seed) external {
        pair.updateState();
        uint256 headroom = _cap(true) > _debt(true) ? _cap(true) - _debt(true) : 0;
        if (headroom < _minAmount(true)) return;
        _borrowUpTo(true, _borrowed(true) + bound(seed, _minAmount(true), headroom));
    }

    function actRepay(uint256 seed) external {
        pair.updateState();
        if (theBorrowerLoans.length == 0) return;
        LoanId id = theBorrowerLoans[seed % theBorrowerLoans.length];
        LoanInfo memory loan = _p().getLoan(id);
        if (loan.owner != theBorrower) return;
        vm.startPrank(theBorrower);
        pair.repay(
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

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        _otherSwap(uint128(bound(seed >> 8, 1, _reserveIn(isToken0Out) / 40 + 1)), isToken0Out);
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 3 days));
    }

    function afterInvariant() public view virtual {
        console2.log("INVARIANT|deposits, exits in cash, exits refused", deposits, exitsInCash, exitsRefused);
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_afterAnyExit_borrowedStaysWithinBorrowable() public view {
        assertFalse(exitLeftBorrowedAboveBorrowable, "an exit left borrowed above borrowable, or a quoted exit failed");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_afterAnyDeposit_lentStaysUnderTheCommonCeiling() public view {
        assertFalse(depositPassedTheCeiling, "a deposit took the lent total above reserve times lend factor");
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
contract HumanSpecLendInvariantFlattestCurveModel is HumanSpecLendInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLendInvariantDefaultCurveModel is HumanSpecLendInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 4, fee: UTILIZATION_FEE, decimals0: 6, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLendInvariantSteepestCurveModel is HumanSpecLendInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 9, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 6 });
    }
}
