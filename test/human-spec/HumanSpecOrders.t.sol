// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowParams,
    Delegation,
    ExecBucket,
    FillTickParams,
    FlipCell,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    Order,
    OrderExit,
    OrderFilledData,
    OrderValue,
    PairCreationConfig,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    A_MULTIPLIER,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS, PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { BackingSurplusOracle } from "../integration/BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "../integration/UniPoolPairAvailability.t.sol";
import { MockERC20 } from "../integration/UniPoolPairOrders.t.sol";
import { UniPoolPairParkedExitFrontFixture } from "../integration/UniPoolPairParkedExitFront.t.sol";
import { UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { UniPoolPairSwapWithHintFixture } from "../integration/UniPoolPairSwapWithHintFixture.t.sol";
import { UniPoolPairWallSwapMatrixFixture } from "../integration/UniPoolPairWallSwapMatrixFixture.t.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";

abstract contract HumanSpecOrdersFixture is UniPoolPairWallSwapMatrixFixture {
    using FixedPointMathLib for uint256;

    struct Case {
        bool inputIsToken0;
        uint128 amount;
        int24 away;
        uint256 wait;
        uint256 ladder;
        string name;
    }

    struct Fill {
        uint256 filledInput;
        uint256 makerOutput;
        uint256 makerFee;
        uint256 count;
    }

    struct Holding {
        uint256 balance0;
        uint256 balance1;
        uint256 supplyRaw;
        uint256 supplyShares;
        uint256 supplyValue;
    }

    struct Exits {
        uint256 resting;
        uint256 byHand;
        uint256 filled;
        uint256 orders;
    }

    struct OneTransaction {
        uint256 borrowed;
        uint256 value;
        uint256 shares;
        uint256 filled;
        bool cash;
        uint256 cashPaid;
        bytes4 cashErr;
        bool cancelled;
        uint256 paid;
        uint256 sharesMoved;
        uint256 valueMoved;
    }

    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0BB);
    address internal carol = address(0xCA401);

    uint256[] internal lentIds;
    int24[] internal lentTicks;

    function _curveShape(uint256 i) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256 c = i % CURVES;
        uint256 pass = i / CURVES;
        uint256 pick = (c + 2 * pass) % 5;
        s_ = Shape({
            tier: _matrixTier(c + 3 * pass),
            curve: c,
            fee: uint8((c + pass) % 4),
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1]
        });
    }

    function _case(uint256 i) internal returns (Case memory c_) {
        Shape memory s = _curveShape(i);
        _openShape(s);
        delete lentIds;
        delete lentTicks;
        c_.inputIsToken0 = (i / CURVES) % 2 == 0;
        c_.amount = uint128(5000 * _unit(c_.inputIsToken0) + 12_345);
        c_.away = int24(int256(1 + i % 3));
        c_.wait = 1 hours * (1 + i % 5);
        c_.ladder = 600;
        c_.name = string.concat(_shapeName(s), c_.inputIsToken0 ? ", token0 order" : ", token1 order");
    }

    function _seededCase(uint256 seed) internal returns (Case memory c_) {
        Shape memory s = _seededShape(seed);
        _openShape(s);
        delete lentIds;
        delete lentTicks;
        c_.inputIsToken0 = (seed >> 40) % 2 == 0;
        uint256 unit = _unit(c_.inputIsToken0);
        c_.amount = uint128(bound(seed >> 48, 10 * unit, 40_000 * unit) + (seed >> 200) % 997);
        c_.away = int24(int256(1 + (seed >> 96) % 4));
        c_.wait = bound(seed >> 104, 12, 30 days);
        c_.ladder = 120;
        c_.name = string.concat(_shapeName(s), c_.inputIsToken0 ? ", token0 order" : ", token1 order");
    }

    function _defaultCase(bool inputIsToken0) internal returns (Case memory c_) {
        Shape memory s = Shape({ tier: 10_000, curve: 4, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
        _openShape(s);
        delete lentIds;
        delete lentTicks;
        c_.inputIsToken0 = inputIsToken0;
        c_.amount = uint128(5000 * _unit(inputIsToken0) + 12_345);
        c_.away = 2;
        c_.wait = 1 hours;
        c_.ladder = 600;
        c_.name = string.concat(_shapeName(s), inputIsToken0 ? ", token0 order" : ", token1 order");
    }

    function _token(bool isToken0) internal view returns (MockERC20Flex token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _minOf(bool isToken0) internal view returns (uint128 min_) {
        (uint128 min0, uint128 min1) = _p().getMinTokenAmounts();
        min_ = isToken0 ? min0 : min1;
    }

    function _reserveOf(bool isToken0) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        reserve_ = isToken0 ? r0 : r1;
    }

    function _borrowedOf(bool isToken0) internal view returns (uint256 borrowed_) {
        borrowed_ = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
    }

    function _restTick(bool inputIsToken0, int24 away) internal view returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = inputIsToken0 ? st - away : st + 1 + away;
    }

    function _crossedTick(bool inputIsToken0, int24 away) internal view returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = inputIsToken0 ? st + 1 + away : st - away;
    }

    function _atTickPrice(bool inputIsToken0, uint256 input, int24 tick) internal view returns (uint256 output_) {
        (,,,, uint64 precision0, uint64 precision1) = _p().getCurveParams();
        output_ = Sweep._outToIn(inputIsToken0, input, TickMath._calcPriceAtTick(tick, grid), precision0, precision1);
    }

    function _budget(bool inputIsToken0, uint256 input, int24 tick) internal view returns (uint128 budget_) {
        budget_ = uint128(2 * _atTickPrice(inputIsToken0, input, tick) + 10 * _unit(!inputIsToken0));
    }

    function _holding(address who, bool supplyIsToken0) internal view returns (Holding memory h_) {
        h_.balance0 = token0.balanceOf(who);
        h_.balance1 = token1.balanceOf(who);
        (uint128 raw, uint128 shares, uint256 value) = _p().getSupplyPosition(who, supplyIsToken0);
        (h_.supplyRaw, h_.supplyShares, h_.supplyValue) = (raw, shares, value);
    }

    function _balance(Holding memory h, bool isToken0) internal pure returns (uint256 balance_) {
        balance_ = isToken0 ? h.balance0 : h.balance1;
    }

    function _value(uint256 id) internal view returns (OrderValue memory value_) {
        value_ = OrderBook.getOrderValue(_p(), id);
    }

    function _placeStrict(address who, bool inputIsToken0, uint128 amount, int24 tick, bool lent)
        internal
        returns (bool ok_, uint256 id_, uint128 rested_)
    {
        MockERC20Flex tin = _token(inputIsToken0);
        tin.mint(who, amount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        try pair.placeOrder(inputIsToken0, tick, amount, lent, address(0)) returns (
            uint256 id, uint128 rested, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            (ok_, id_, rested_) = (true, id, rested);
        } catch { }
        vm.stopPrank();
    }

    function _placeError(address who, bool inputIsToken0, uint128 amount, int24 tick, bool lent)
        internal
        returns (bytes4 err_)
    {
        MockERC20Flex tin = _token(inputIsToken0);
        tin.mint(who, amount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        try pair.placeOrder(inputIsToken0, tick, amount, lent, address(0)) returns (uint256, uint128, bytes memory) { }
        catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _placeLentUpTo(address who, bool inputIsToken0, uint256 total) internal returns (uint256 placed_) {
        uint256 floor = 2 * uint256(_minOf(inputIsToken0));
        for (int24 k = 1; k <= 24 && placed_ + floor <= total; ++k) {
            int24 tick = _restTick(inputIsToken0, k);
            uint256 room;
            try _p().getAvailableLentOrder(tick, inputIsToken0) returns (uint256 onTick, uint256 inRange) {
                room = FixedPointMathLib.min(onTick, inRange);
            } catch {
                continue;
            }
            uint256 amount = FixedPointMathLib.min(total - placed_, room);
            if (amount < floor) continue;
            (bool ok, uint256 id, uint128 rested) = _placeStrict(who, inputIsToken0, uint128(amount), tick, true);
            if (!ok) continue;
            lentIds.push(id);
            lentTicks.push(tick);
            placed_ += rested;
        }
    }

    function _tryCancel(address who, uint256 id, uint256 amountOut, bool requireCash)
        internal
        returns (bool ok_, uint256 paid_, bytes4 err_)
    {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(who);
        try pair.cancelOrder(id, amountOut, requireCash, address(0), batch) returns (uint256 paid, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            (ok_, paid_) = (true, paid);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
    }

    function _tryCollect(address who, uint256 id) internal returns (bool ok_, uint256 paid_, bytes4 err_) {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(who);
        try pair.collectOrder(id, address(0), batch) returns (uint256 paid, uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            (ok_, paid_) = (true, paid);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
    }

    function _deposit(address who, bool isToken0, uint128 amount, int24 tick) internal returns (bool ok_) {
        MockERC20Flex tin = _token(isToken0);
        tin.mint(who, amount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        try pair.placeLiquidity(tick, isToken0 ? amount : 0, isToken0 ? 0 : amount, 0, address(0)) returns (
            uint128, uint128, uint128
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _tryClose(address who, int24 tick, uint256 fractionWad)
        internal
        returns (bool ok_, uint256 paid0_, uint256 paid1_)
    {
        vm.prank(who);
        try pair.closeLiquidity(tick, fractionWad, address(0)) returns (uint256 paid0, uint256 paid1) {
            (ok_, paid0_, paid1_) = (true, paid0, paid1);
        } catch { }
    }

    function _legs(address who, int24 tick, bool inputIsToken0) internal view returns (uint256 input_, uint256 other_) {
        (uint256 a0, uint256 a1) = _p().previewLiquidityClose(who, tick, 1e18);
        (input_, other_) = inputIsToken0 ? (a0, a1) : (a1, a0);
    }

    function _lend(address who, bool isToken0, uint256 assets) internal returns (bool ok_, uint128 booked_) {
        if (assets == 0 || assets > type(uint128).max) return (false, 0);
        MockERC20Flex tin = _token(isToken0);
        tin.mint(who, assets);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        try pair.lendAssets(isToken0, uint128(assets), address(0)) returns (uint128, uint128 booked) {
            (ok_, booked_) = (true, booked);
        } catch { }
        vm.stopPrank();
    }

    function _borrowStep(bool isToken0, uint256 want, int24 margin) internal {
        BorrowParams memory bp = _borrowParams(isToken0, 0, margin);
        uint256 room;
        try _p().getAvailableBorrow(bp.loanParams.liquidationTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            room = FixedPointMathLib.min(onTick, inRange);
        } catch {
            return;
        }
        uint256 amount = FixedPointMathLib.min(FixedPointMathLib.min(want, room), _reserveOf(isToken0) / 4);
        if (amount < _unit(isToken0)) return;
        bp.loanParams.amountOut = uint128(amount);
        vm.prank(borrower);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch { }
    }

    function _borrowToward(bool isToken0, uint256 target, uint256 steps) internal returns (uint256 reached_) {
        MockERC20Flex collateral = _token(!isToken0);
        collateral.mint(borrower, _reserveOf(!isToken0) * 60);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        BorrowParams memory bp = _borrowParams(isToken0, 0, 0);
        int24 base = bp.loanParams.liquidationTick;
        uint256 unit = _unit(isToken0);
        uint256 quarter = _reserveOf(isToken0) / 4;
        for (uint256 j; j < steps; ++j) {
            reached_ = _borrowedOf(isToken0);
            if (reached_ >= target) break;
            bp.loanParams.liquidationTick = base + int24(int256(1 + 2 * j));
            uint256 room;
            try _p().getAvailableBorrow(bp.loanParams.liquidationTick, isToken0) returns (
                uint256 onTick, uint256 inRange
            ) {
                room = FixedPointMathLib.min(onTick, inRange);
            } catch {
                break;
            }
            uint256 amount = FixedPointMathLib.min(FixedPointMathLib.min(target - reached_, room), quarter);
            if (amount < unit) continue;
            bp.loanParams.amountOut = uint128(amount);
            vm.prank(borrower);
            try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            } catch { }
        }
        reached_ = _borrowedOf(isToken0);
    }

    function _stress(bool isToken0, uint256 lentWall, uint256 percentOfCap, uint256 steps)
        internal
        returns (uint256 borrowed_, uint256 cap_)
    {
        _lend(theLender, isToken0, _p().getMaxLendAssets(isToken0) / 2);
        if (lentWall != 0) _placeLentUpTo(carol, isToken0, lentWall);
        borrowed_ = _borrowToward(isToken0, _p().getSideCap(isToken0) * percentOfCap / 100, steps);
        cap_ = _p().getSideCap(isToken0);
    }

    function _liquidationsPending() internal returns (bool pending_) {
        uint256 snap = vm.snapshotState();
        LiquidationResult memory r = pair.liquidate();
        pending_ = r.liquidatedTicks0 + r.liquidatedTicks1 != 0 || r.parked0 || r.parked1;
        vm.revertToStateAndDelete(snap);
    }

    function _fills(Vm.Log[] memory logs, bool inputIsToken0)
        internal
        view
        returns (Fill memory dead_, Fill memory lent_)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (d.inputIsToken0 != inputIsToken0) continue;
            Fill memory f = d.isLent ? lent_ : dead_;
            f.filledInput += d.filledInput;
            f.makerOutput += d.makerOutput;
            f.makerFee += d.makerFee;
            ++f.count;
        }
    }

    function _fillTickLogged(bool inputIsToken0, int24 tick, uint128 amountIn)
        internal
        returns (bool ok_, Fill memory dead_, Fill memory lent_)
    {
        vm.recordLogs();
        ok_ = _fillWall(inputIsToken0, tick, amountIn);
        (dead_, lent_) = _fills(vm.getRecordedLogs(), inputIsToken0);
    }

    function _swapUntilClosed(bool inputIsToken0, uint256 id) internal returns (bool closed_) {
        for (uint256 d = 64; d >= 2 && !closed_; d /= 2) {
            uint256 snap = vm.snapshotState();
            _otherSwap(uint128(_reserveIn(inputIsToken0) / d), inputIsToken0);
            closed_ = _value(id).closed;
            if (closed_) vm.deleteStateSnapshot(snap);
            else vm.revertToStateAndDelete(snap);
        }
    }

    function _setPaused(uint64 flags, bool paused) internal {
        if (paused) factory.pause(flags, _pairList());
        else factory.unpause(flags, _pairList());
    }

    function _note(string memory rule, Case memory c, string memory what, uint256 a, uint256 b, uint256 d)
        internal
        view
    {
        console2.log(
            string.concat("HS|", rule, "|", c.name, "|", what, "|", vm.toString(a), "|", vm.toString(b), "|"),
            vm.toString(d)
        );
    }

    function _simpleOrderAlwaysCancels(Case memory c)
        internal
        returns (bool stressed_, bool lentRefused_, bool pending_)
    {
        (bool ok, uint256 id, uint128 rested) =
            _placeStrict(bob, c.inputIsToken0, c.amount, _restTick(c.inputIsToken0, c.away), false);
        assertTrue(ok, string.concat(c.name, ": arrangement, Bob's simple order rests"));
        assertEq(rested, c.amount, string.concat(c.name, ": a simple order rests every token offered"));
        (uint256 borrowed, uint256 cap) = _stress(c.inputIsToken0, uint256(c.amount) * 6, 100, c.ladder);
        _nextBlock(c.wait);
        pair.updateState();
        _check(string.concat(c.name, ": borrowed side"));
        stressed_ = borrowed * 10 >= cap * 9;
        pending_ = _liquidationsPending();
        _note("simple-cancel", c, "borrowed|cap|reserve", borrowed, cap, _reserveOf(c.inputIsToken0));
        assertEq(_value(id).value, c.amount, string.concat(c.name, ": the view owes Bob every token he rested"));
        (uint256 orderBase,) = _p().getEscrowPayoutBase(c.inputIsToken0);
        assertGe(orderBase, c.amount, string.concat(c.name, ": the order payout budget covers Bob's order"));
        if (lentIds.length != 0) {
            uint256 probe = vm.snapshotState();
            (bool lentCash,,) = _tryCancel(carol, lentIds[0], 0, true);
            lentRefused_ = !lentCash;
            vm.revertToStateAndDelete(probe);
        }
        uint256 snap = vm.snapshotState();
        _assertWholeCancelPays(bob, id, c, c.amount);
        vm.revertToStateAndDelete(snap);
        _assertSlicedCancelPays(bob, id, c);
    }

    function _assertWholeCancelPays(address who, uint256 id, Case memory c, uint256 expected) internal {
        uint256 before = _token(c.inputIsToken0).balanceOf(who);
        (bool ok, uint256 paid,) = _tryCancel(who, id, 0, false);
        assertTrue(ok, string.concat(c.name, ": the whole cancel of a simple order is never refused"));
        assertEq(paid, expected, string.concat(c.name, ": the whole cancel pays every resting token"));
        assertEq(
            _token(c.inputIsToken0).balanceOf(who) - before,
            expected,
            string.concat(c.name, ": the whole cancel pays in the token rested")
        );
        _check(string.concat(c.name, ": after the whole cancel"));
    }

    function _assertSlicedCancelPays(address who, uint256 id, Case memory c) internal {
        uint256 before = _token(c.inputIsToken0).balanceOf(who);
        uint256 ask = c.amount / 3;
        (bool ok, uint256 paid,) = _tryCancel(who, id, ask, false);
        assertTrue(ok, string.concat(c.name, ": a partial cancel of a simple order is never refused"));
        assertLe(paid, ask, string.concat(c.name, ": a partial cancel never pays above its ask"));
        assertGe(paid + 2, ask, string.concat(c.name, ": a partial cancel pays its ask, two raw units at most under"));
        (ok,,) = _tryCancel(who, id, 0, false);
        assertTrue(ok, string.concat(c.name, ": the rest of a sliced simple order is never refused"));
        uint256 total = _token(c.inputIsToken0).balanceOf(who) - before;
        assertLe(total, c.amount, string.concat(c.name, ": slices never pay above the order"));
        assertGe(total + 2, c.amount, string.concat(c.name, ": slices pay the order, two raw units at most under"));
        _check(string.concat(c.name, ": after the sliced cancel"));
    }

    function _filledOrderPaysItsTickPrice(Case memory c, bool lent)
        internal
        returns (bool whole_, bool feePaid_, bool pending_)
    {
        int24 tick = _restTick(c.inputIsToken0, c.away);
        (bool ok, uint256 id, uint128 rested) = _placeStrict(bob, c.inputIsToken0, c.amount, tick, lent);
        if (!ok) {
            assertTrue(lent, string.concat(c.name, ": arrangement, a simple order always rests"));
            return (false, false, false);
        }
        uint256 restingBefore = _value(id).value;
        Fill memory f = _fillOfTheWholeTick(c, tick, rested, lent);
        _check(string.concat(c.name, ": after the fill"));
        if (!lent) {
            assertEq(f.filledInput, rested, string.concat(c.name, ": a fill takes the whole simple order"));
        }
        if (f.filledInput == 0) return (false, false, false);
        uint256 owed;
        (owed, whole_) = _assertMakerIsOwedTheFill(c, lent, id, tick, f, restingBefore);
        feePaid_ = f.makerFee != 0;
        _note(
            lent ? "lent-fill" : "simple-fill",
            c,
            "filled|makerOutput|makerFee",
            f.filledInput,
            f.makerOutput,
            f.makerFee
        );
        pending_ = _assertCollectPaysUnderOutputBorrow(id, c, owed);
    }

    function _fillOfTheWholeTick(Case memory c, int24 tick, uint256 resting, bool lent)
        internal
        returns (Fill memory f_)
    {
        (, Fill memory dead, Fill memory lentFill) =
            _fillTickLogged(c.inputIsToken0, tick, _budget(c.inputIsToken0, resting, tick));
        f_ = lent ? lentFill : dead;
    }

    function _assertMakerIsOwedTheFill(
        Case memory c,
        bool lent,
        uint256 id,
        int24 tick,
        Fill memory f,
        uint256 restingBefore
    ) internal view returns (uint256 owed_, bool whole_) {
        assertEq(
            f.makerOutput,
            _atTickPrice(c.inputIsToken0, f.filledInput, tick),
            string.concat(c.name, ": the maker is credited the tick price of what was taken")
        );
        OrderValue memory v = _value(id);
        owed_ = v.fixedOutput + v.yieldOutput;
        assertLe(owed_, f.makerOutput + f.makerFee, string.concat(c.name, ": the maker is owed the fill, no more"));
        assertGe(
            owed_ + 2, f.makerOutput + f.makerFee, string.concat(c.name, ": the maker is owed the fill, price plus fee")
        );
        assertGe(owed_ + 2, f.makerOutput, string.concat(c.name, ": the maker is owed at least the tick price"));
        {
            (uint24 lentPips, uint24 nonLentPips) = _p().getMakerFeesPips();
            if ((lent ? lentPips : nonLentPips) == 0) {
                assertEq(f.makerFee, 0, string.concat(c.name, ": a zero maker share pays nothing above the tick price"));
            }
        }
        whole_ = v.closed;
        if (!v.closed) {
            assertLe(
                v.value + f.filledInput, restingBefore + 2, string.concat(c.name, ": what was not taken still rests")
            );
            assertGe(v.value + f.filledInput + 4, restingBefore, string.concat(c.name, ": nothing else left the order"));
        }
    }

    function _assertCollectPaysUnderOutputBorrow(uint256 id, Case memory c, uint256 owed)
        internal
        returns (bool pending_)
    {
        bool outputIsToken0 = !c.inputIsToken0;
        uint256 borrowed = _borrowToward(outputIsToken0, _p().getSideCap(outputIsToken0), c.ladder);
        _nextBlock(c.wait + 7 days);
        pair.updateState();
        _note("collect", c, "outputBorrowed|outputCap|owed", borrowed, _p().getSideCap(outputIsToken0), owed);
        OrderValue memory v = _value(id);
        assertEq(v.fixedOutput + v.yieldOutput, owed, string.concat(c.name, ": a filled order's output earns nothing"));
        pending_ = _liquidationsPending();
        uint256 before = _token(outputIsToken0).balanceOf(bob);
        (bool ok, uint256 paid,) = _tryCollect(bob, id);
        assertTrue(ok, string.concat(c.name, ": the collect of a filled order is never refused"));
        assertEq(paid, owed, string.concat(c.name, ": the collect pays the whole filled output"));
        assertEq(_token(outputIsToken0).balanceOf(bob) - before, owed, string.concat(c.name, ": in the output token"));
        _check(string.concat(c.name, ": after the collect"));
    }

    function _swapFillPaysWhatFillTickPays(Case memory c) internal returns (bool compared_) {
        int24 tick = _restTick(c.inputIsToken0, c.away);
        (bool ok, uint256 id, uint128 rested) = _placeStrict(bob, c.inputIsToken0, c.amount, tick, false);
        assertTrue(ok, string.concat(c.name, ": arrangement, Bob's simple order rests"));
        uint256 snap = vm.snapshotState();
        _fillTickLogged(c.inputIsToken0, tick, _budget(c.inputIsToken0, rested, tick));
        uint256 byFillTick = _value(id).fixedOutput;
        vm.revertToStateAndDelete(snap);
        compared_ = _swapUntilClosed(c.inputIsToken0, id);
        if (!compared_) return false;
        assertEq(
            _value(id).fixedOutput,
            byFillTick,
            string.concat(c.name, ": a swap fill pays the maker what a tick fill pays")
        );
        _check(string.concat(c.name, ": after the swap fill"));
    }

    function _crossedPlacementIsRefused(Case memory c) internal {
        int24 tick = _crossedTick(c.inputIsToken0, c.away);
        bytes4 crossed = IUniPoolPairCore.UniPoolPairOrderWouldCross.selector;
        assertEq(
            _placeError(bob, c.inputIsToken0, c.amount, tick, false), crossed, string.concat(c.name, ": simple order")
        );
        assertEq(
            _placeError(bob, c.inputIsToken0, c.amount, tick, true), crossed, string.concat(c.name, ": lent order")
        );
        assertFalse(_deposit(bob, c.inputIsToken0, c.amount, tick), string.concat(c.name, ": liquidity order"));
        (bool ok,,) = _placeStrict(bob, c.inputIsToken0, c.amount, _restTick(c.inputIsToken0, c.away), false);
        assertTrue(ok, string.concat(c.name, ": the same order rests on the other side of the price"));
    }

    function _lentFillTakesWhatHandCancelPays(Case memory c) internal returns (Exits memory x_, Exits memory roomed_) {
        if (_placeLentUpTo(bob, c.inputIsToken0, uint256(c.amount) * 4) == 0) return (x_, roomed_);
        uint256[] memory ids = lentIds;
        int24[] memory ticks = lentTicks;
        delete lentIds;
        delete lentTicks;
        _stress(c.inputIsToken0, 0, 100, c.ladder);
        pair.updateState();
        _check(string.concat(c.name, ": borrowed side"));
        (x_, roomed_) = _assertFillsTakeWhatHandCancelsPayBeforeAndAfterALend(c, ids, ticks);
    }

    function _assertFillsTakeWhatHandCancelsPayBeforeAndAfterALend(
        Case memory c,
        uint256[] memory ids,
        int24[] memory ticks
    ) internal returns (Exits memory x_, Exits memory roomed_) {
        uint256 snap = vm.snapshotState();
        x_ = _assertFillsTakeWhatHandCancelsPay(c, ids, ticks, 0);
        vm.revertToStateAndDelete(snap);
        _note("lent-fill-vs-hand", c, "resting|cashByHand|filled", x_.resting, x_.byHand, x_.filled);
        (bool lent,) = _lend(carol, c.inputIsToken0, x_.resting / 2);
        if (!lent) return (x_, roomed_);
        roomed_ = _assertFillsTakeWhatHandCancelsPay(c, ids, ticks, 0);
        _note(
            "lent-fill-vs-hand-after-a-lend",
            c,
            "resting|cashByHand|filled",
            roomed_.resting,
            roomed_.byHand,
            roomed_.filled
        );
    }

    function _assertFillsTakeWhatHandCancelsPay(
        Case memory c,
        uint256[] memory ids,
        int24[] memory ticks,
        uint256 slack
    ) internal returns (Exits memory x_) {
        bool side = c.inputIsToken0;
        x_.orders = ids.length;
        for (uint256 i; i < ids.length; ++i) {
            x_.resting += _value(ids[i]).value;
        }
        uint256[] memory taken = new uint256[](ids.length);
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < ids.length; ++i) {
            (,, Fill memory lentFill) = _fillTickLogged(side, ticks[i], _budget(side, x_.resting, ticks[i]));
            taken[i] = lentFill.filledInput;
            x_.filled += lentFill.filledInput;
            if (lentFill.filledInput != 0) {
                assertEq(
                    lentFill.makerOutput,
                    _atTickPrice(side, lentFill.filledInput, ticks[i]),
                    string.concat(c.name, ": what a fill takes is paid the tick price")
                );
            }
        }
        _check(string.concat(c.name, ": after the fills"));
        uint256 left;
        for (uint256 i; i < ids.length; ++i) {
            left += _value(ids[i]).value;
        }
        assertLe(x_.filled, x_.resting + slack, string.concat(c.name, ": a fill never takes above the lent order"));
        assertLe(
            left + x_.filled,
            x_.resting + ids.length,
            string.concat(c.name, ": the fill and the rest add up to the order")
        );
        assertGe(
            left + x_.filled + 4 * ids.length, x_.resting, string.concat(c.name, ": what the fill left still rests")
        );
        vm.revertToStateAndDelete(snap);
        for (uint256 i; i < ids.length; ++i) {
            x_.byHand += _assertHandCancelPaysWhatTheFillTook(c, ids[i], taken[i]);
        }
        _check(string.concat(c.name, ": after the hand cancels"));
    }

    function _assertHandCancelPaysWhatTheFillTook(Case memory c, uint256 id, uint256 taken)
        internal
        returns (uint256 paid_)
    {
        OrderValue memory v = _value(id);
        uint256 price = v.shares == 0 ? 2 : v.value / v.shares + 2;
        uint256 min = _minOf(c.inputIsToken0);
        uint256 step = FixedPointMathLib.max(v.value / 1e9, 8 * price);
        bool ok;
        if (taken > step) {
            uint256 ask;
            if (taken + price < v.value) {
                ask = FixedPointMathLib.min(taken - 2 * price, v.value.zeroFloorSub(min + price));
            }
            if (ask != 0 || taken + price >= v.value) {
                (ok, paid_,) = _tryCancel(bob, id, ask, true);
                assertTrue(ok, string.concat(c.name, ": a cash-only cancel pays what the fill takes"));
                assertLe(
                    paid_, taken + price, string.concat(c.name, ": the hand cancel pays what the fill takes, no more")
                );
                assertGe(
                    paid_ + 5 * price,
                    taken,
                    string.concat(c.name, ": the hand cancel pays what the fill takes, no less")
                );
            }
        }
        uint256 rest = _value(id).value;
        if (rest == 0) return paid_;
        bytes4 err;
        (ok,, err) = _tryCancel(bob, id, rest >= min + step + price ? step : 0, true);
        assertFalse(ok, string.concat(c.name, ": a cash-only cancel pays no more than the fill takes"));
        assertTrue(
            err == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                || err == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
            string.concat(c.name, ": what the fill leaves is held by one of the two lent exit gates")
        );
    }

    function borrowThenExitALentOrderInOneTransaction(
        bool borrowIsToken0,
        bool side,
        uint256 id,
        int24 tick,
        uint128 fillBudget
    ) external returns (OneTransaction memory t_) {
        require(msg.sender == address(this), "a transaction of the suite itself");
        uint256 before = _borrowedOf(borrowIsToken0);
        _borrowToward(borrowIsToken0, before + _reserveOf(borrowIsToken0) / 200, 60);
        t_.borrowed = _borrowedOf(borrowIsToken0) - before;
        OrderValue memory v = _value(id);
        (t_.value, t_.shares) = (v.value, v.shares);
        if (fillBudget != 0) {
            (,, Fill memory lentFill) = _fillTickLogged(side, tick, fillBudget);
            t_.filled = lentFill.filledInput;
        }
        Holding memory start = _holding(bob, side);
        (t_.cash, t_.cashPaid, t_.cashErr) = _tryCancel(bob, id, 0, true);
        if (t_.cash) return t_;
        (t_.cancelled, t_.paid,) = _tryCancel(bob, id, 0, false);
        Holding memory held = _holding(bob, side);
        t_.sharesMoved = held.supplyShares - start.supplyShares;
        t_.valueMoved = held.supplyValue - start.supplyValue;
    }

    function _lentOrderIsHeldInTheTransactionOfABorrowOfItsToken(Case memory c)
        internal
        returns (bool held_, bool fillHeld_, bool otherTokenFree_)
    {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        (bool ok, uint256 id, uint128 rested) = _placeStrict(bob, side, c.amount, tick, true);
        if (!ok) return (false, false, false);
        uint128 budget = _budget(side, rested, tick);
        uint256 snap = vm.snapshotState();
        (,, Fill memory alone) = _fillTickLogged(side, tick, budget);
        vm.revertToState(snap);
        OneTransaction memory t = this.borrowThenExitALentOrderInOneTransaction(side, side, id, tick, budget);
        if (t.borrowed != 0) {
            _assertHeldInTheBorrowsTransaction(c, t);
            (held_, fillHeld_) = (true, alone.filledInput != 0);
        }
        vm.revertToState(snap);
        t = this.borrowThenExitALentOrderInOneTransaction(!side, side, id, tick, 0);
        if (t.borrowed != 0) {
            assertTrue(t.cash, string.concat(c.name, ": a borrow of the other token holds no lent order of this one"));
            assertEq(t.cashPaid, t.value, string.concat(c.name, ": the cash-only cancel pays the order's value"));
            _check(string.concat(c.name, ": after the cancel in the other token's borrow transaction"));
            otherTokenFree_ = true;
        }
        vm.revertToStateAndDelete(snap);
        if (held_) _assertFreeInTheNextTransactionAndAtAZeroLendRatio(c, id, tick);
    }

    function _assertFreeInTheNextTransactionAndAtAZeroLendRatio(Case memory c, uint256 id, int24 tick) internal {
        bool side = c.inputIsToken0;
        uint256 snap = vm.snapshotState();
        uint256 before = _borrowedOf(side);
        _borrowToward(side, before + _reserveOf(side) / 200, 60);
        assertGt(
            _borrowedOf(side), before, string.concat(c.name, ": arrangement, the same borrow in its own transaction")
        );
        uint256 value = _value(id).value;
        (bool cash, uint256 paid,) = _tryCancel(bob, id, 0, true);
        assertTrue(cash, string.concat(c.name, ": the cash-only cancel is paid in the next transaction"));
        assertEq(paid, value, string.concat(c.name, ": for the order's value"));
        _check(string.concat(c.name, ": after the cancel in the next transaction"));
        vm.revertToStateAndDelete(snap);
        factory.setLendBorrowBps(0, _pairList());
        OneTransaction memory t = this.borrowThenExitALentOrderInOneTransaction(side, side, id, tick, 0);
        if (t.borrowed == 0) return;
        assertTrue(t.cash, string.concat(c.name, ": at a zero lend ratio the borrow's transaction holds no lent order"));
        assertEq(t.cashPaid, t.value, string.concat(c.name, ": the cash-only cancel pays the order's value"));
        _check(string.concat(c.name, ": after the cancel at a zero lend ratio"));
    }

    function _assertHeldInTheBorrowsTransaction(Case memory c, OneTransaction memory t) internal {
        assertEq(
            t.filled,
            0,
            string.concat(c.name, ": no fill takes a lent order in the transaction of a borrow of its token")
        );
        assertFalse(t.cash, string.concat(c.name, ": a cash-only cancel is refused in that transaction"));
        assertEq(
            t.cashErr,
            IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector,
            string.concat(c.name, ": the refusal names the borrow booked in the transaction")
        );
        assertTrue(t.cancelled, string.concat(c.name, ": the cancel itself is never refused"));
        assertEq(t.paid, 0, string.concat(c.name, ": it pays no cash in that transaction"));
        assertEq(t.sharesMoved, t.shares, string.concat(c.name, ": the order's shares move whole"));
        assertLe(t.valueMoved, t.value + 2, string.concat(c.name, ": the shares are worth the order, no more"));
        assertGe(t.valueMoved + 2, t.value, string.concat(c.name, ": the shares are worth the order, no less"));
        _check(string.concat(c.name, ": after the cancel in the borrow's transaction"));
    }

    function _lentCancelPaysCashOrShares(Case memory c, uint256 percentOfCap)
        internal
        returns (bool rehomed_, bool grown_)
    {
        if (_placeLentUpTo(bob, c.inputIsToken0, c.amount) == 0) return (false, false);
        uint256 id = lentIds[0];
        delete lentIds;
        delete lentTicks;
        uint256 snap = vm.snapshotState();
        _assertLentCashCancelPaysTheView(id, c);
        vm.revertToStateAndDelete(snap);
        (uint256 borrowed, uint256 cap) = _stress(c.inputIsToken0, uint256(c.amount) * 2, percentOfCap, c.ladder);
        _nextBlock(c.wait);
        pair.updateState();
        _check(string.concat(c.name, ": borrowed side"));
        OrderValue memory v = _value(id);
        grown_ = v.value > v.principal;
        assertGe(v.value, v.principal, string.concat(c.name, ": a lent order never reads under its principal"));
        snap = vm.snapshotState();
        (bool cash, uint256 cashPaid, bytes4 err) = _tryCancel(bob, id, 0, true);
        vm.revertToStateAndDelete(snap);
        _note("lent-cancel", c, "borrowed|cap|value", borrowed, cap, v.value);
        snap = vm.snapshotState();
        rehomed_ = _assertLentCancelNeverRefused(id, c, v, cash, cashPaid, err);
        vm.revertToStateAndDelete(snap);
        _assertLentSliceNeverRefused(id, c, v, cash);
    }

    function _assertLentCashCancelPaysTheView(uint256 id, Case memory c) internal {
        OrderValue memory v = _value(id);
        uint256 before = _token(c.inputIsToken0).balanceOf(bob);
        (bool ok, uint256 paid,) = _tryCancel(bob, id, 0, true);
        if (!ok) return;
        assertEq(paid, v.value, string.concat(c.name, ": a lent cash cancel pays the view"));
        assertEq(
            _token(c.inputIsToken0).balanceOf(bob) - before, v.value, string.concat(c.name, ": in the token rested")
        );
        _check(string.concat(c.name, ": after the quiet lent cancel"));
    }

    function _assertLentCancelNeverRefused(
        uint256 id,
        Case memory c,
        OrderValue memory v,
        bool cash,
        uint256 cashPaid,
        bytes4 err
    ) internal returns (bool rehomed_) {
        Holding memory before = _holding(bob, c.inputIsToken0);
        (bool ok, uint256 paid,) = _tryCancel(bob, id, 0, false);
        assertTrue(ok, string.concat(c.name, ": a lent cancel is never refused"));
        Holding memory held = _holding(bob, c.inputIsToken0);
        uint256 got = _balance(held, c.inputIsToken0) - _balance(before, c.inputIsToken0);
        assertEq(got, paid, string.concat(c.name, ": the lent cancel pays what it returns"));
        if (cash) {
            assertEq(paid, cashPaid, string.concat(c.name, ": the default route pays the cash a cash-only cancel pays"));
            assertEq(paid, v.value, string.concat(c.name, ": principal and interest are paid as one amount"));
            assertEq(held.supplyShares, before.supplyShares, string.concat(c.name, ": a cash cancel leaves no shares"));
        } else {
            rehomed_ = true;
            assertTrue(
                err == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || err == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                string.concat(c.name, ": a cash-only cancel is refused by one of the two lent exit gates")
            );
            assertEq(paid, 0, string.concat(c.name, ": a cancel paid in shares pays no cash at all"));
            assertEq(
                held.supplyShares - before.supplyShares,
                v.shares,
                string.concat(c.name, ": the order's shares move whole")
            );
            uint256 moved = held.supplyValue - before.supplyValue;
            assertLe(moved, v.value + 2, string.concat(c.name, ": the shares are worth the order, no more"));
            assertGe(moved + 2, v.value, string.concat(c.name, ": the shares are worth the order, interest included"));
        }
        assertEq(OrderBook.getOrder(_p(), id).owner, address(0), string.concat(c.name, ": the order left the book"));
        _check(string.concat(c.name, ": after the lent cancel"));
    }

    function _assertLentSliceNeverRefused(uint256 id, Case memory c, OrderValue memory v, bool cash) internal {
        uint256 ask = v.value / 3;
        if (ask == 0 || v.shares == 0 || v.value - ask < 2 * uint256(_minOf(c.inputIsToken0))) return;
        Holding memory before = _holding(bob, c.inputIsToken0);
        (bool ok, uint256 paid,) = _tryCancel(bob, id, ask, false);
        assertTrue(ok, string.concat(c.name, ": a partial lent cancel is never refused"));
        Holding memory held = _holding(bob, c.inputIsToken0);
        uint256 price = v.value / v.shares + 2;
        if (paid != 0) {
            assertGe(paid + price, ask, string.concat(c.name, ": a cash slice pays its ask, one share at most under"));
            assertLe(paid, ask + price, string.concat(c.name, ": a cash slice pays under one share above its ask"));
            assertEq(held.supplyShares, before.supplyShares, string.concat(c.name, ": a cash slice leaves no shares"));
        } else {
            assertFalse(cash, string.concat(c.name, ": a slice is paid in shares only where the whole cancel is"));
            assertGt(
                held.supplyShares, before.supplyShares, string.concat(c.name, ": a slice paid in shares moves shares")
            );
            uint256 moved = held.supplyValue - before.supplyValue;
            assertGe(moved + price, ask, string.concat(c.name, ": a slice paid in shares is worth its ask"));
            assertLe(
                moved, ask + price, string.concat(c.name, ": a slice paid in shares is worth under one share above")
            );
        }
        uint256 rest = _value(id).value;
        assertLe(
            rest + ask, v.value + 2 * price, string.concat(c.name, ": the rest of the sliced lent order still rests")
        );
        assertGe(rest + ask + 2 * price, v.value, string.concat(c.name, ": the slice took its ask only"));
        _check(string.concat(c.name, ": after the lent slice"));
    }

    function _sharedLendBudget(Case memory c) internal returns (bool exercised_) {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        uint128 size = 4 * _minOf(side) + 3;
        uint256 head = _p().getMaxLendAssets(side);
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, side);
        if (head < 8 * uint256(size) || FixedPointMathLib.min(onTick, inRange) < 3 * uint256(size)) return false;
        assertLe(onTick, head, string.concat(c.name, ": a tick never admits above the shared headroom"));
        assertLe(inRange, head, string.concat(c.name, ": a tick range never admits above the shared headroom"));
        (bool ok, uint128 booked) = _lend(theLender, side, head / 2);
        assertTrue(ok, string.concat(c.name, ": arrangement, the lender's lend is admitted"));
        uint256 afterLend = _p().getMaxLendAssets(side);
        assertApproxEqAbs(
            head - afterLend, booked, 2, string.concat(c.name, ": a plain lend uses the headroom a lent order needs")
        );
        (ok,, booked) = _placeStrict(bob, side, size, tick, true);
        assertTrue(ok, string.concat(c.name, ": arrangement, Bob's lent order rests"));
        uint256 afterOrder = _p().getMaxLendAssets(side);
        assertApproxEqAbs(
            afterLend - afterOrder,
            booked,
            2,
            string.concat(c.name, ": a lent order uses the headroom a plain lend needs")
        );
        (ok,) = _lend(theLender, side, afterOrder);
        assertTrue(ok, string.concat(c.name, ": arrangement, the lender fills the budget"));
        assertLt(_p().getMaxLendAssets(side), size, string.concat(c.name, ": arrangement, the budget is full"));
        assertEq(
            _placeError(carol, side, size, tick, true),
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
            string.concat(c.name, ": a lent order past the shared budget is refused")
        );
        (ok,,) = _placeStrict(carol, side, size, tick, false);
        assertTrue(ok, string.concat(c.name, ": the same order, not lent, still rests"));
        (ok,) = _lend(carol, side, size);
        assertFalse(ok, string.concat(c.name, ": a plain lend past the shared budget is refused too"));
        vm.prank(theLender);
        pair.unlendAssets(side, 2 * size, address(0));
        (ok,,) = _placeStrict(carol, side, size, tick, true);
        assertTrue(ok, string.concat(c.name, ": room freed by an unlend admits the lent order"));
        _check(string.concat(c.name, ": after the shared budget"));
        exercised_ = true;
    }

    function _lentCollateralUsesTheSameBudget(Case memory c) internal returns (bool exercised_) {
        bool side = c.inputIsToken0;
        LoanId id = _p().getNextLoanId();
        _borrowToward(!side, _reserveOf(!side) / 100, 40);
        if (LoanId.unwrap(_p().getNextLoanId()) == LoanId.unwrap(id)) return false;
        uint256 head = _p().getMaxLendAssets(side);
        (,,,, uint128 lentCollatBefore,) = _p().getSideLedger(side);
        vm.startPrank(borrower);
        try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            exercised_ = true;
        } catch { }
        vm.stopPrank();
        if (!exercised_) return false;
        (,,,, uint128 lentCollatAfter,) = _p().getSideLedger(side);
        assertGt(lentCollatAfter, lentCollatBefore, string.concat(c.name, ": arrangement, the collateral is lent"));
        assertApproxEqAbs(
            head - _p().getMaxLendAssets(side),
            lentCollatAfter - lentCollatBefore,
            4 + 4 * uint256(_p().getLendFactor(side)) / BPS,
            string.concat(c.name, ": a lent collateral uses the headroom a lent order needs")
        );
        _check(string.concat(c.name, ": after the lent collateral"));
    }

    function _liquidityOrderFlipsAtTheSamePrice(Case memory c) internal returns (bool feePaid_) {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        assertTrue(
            _deposit(bob, side, c.amount, tick), string.concat(c.name, ": arrangement, Bob's liquidity order rests")
        );
        (uint256 input, uint256 other) = _legs(bob, tick, side);
        assertEq(input, c.amount, string.concat(c.name, ": the position holds every token deposited"));
        assertEq(other, 0, string.concat(c.name, ": and nothing of the other token"));
        uint256 leg = input;
        for (uint256 round; round < 3; ++round) {
            bool sold = round % 2 == 0 ? side : !side;
            (, Fill memory f,) = _fillTickLogged(sold, tick, _budget(sold, leg, tick));
            assertEq(f.filledInput, leg, string.concat(c.name, ": the fill takes the whole leg for sale"));
            assertEq(
                f.makerOutput,
                _atTickPrice(sold, leg, tick),
                string.concat(c.name, ": at the tick's own price, both ways")
            );
            if (f.makerFee != 0) feePaid_ = true;
            (input, other) = _legs(bob, tick, sold);
            assertEq(input, 0, string.concat(c.name, ": nothing of the sold token is left"));
            assertLe(
                other, f.makerOutput + f.makerFee, string.concat(c.name, ": the position holds the proceeds, no more")
            );
            assertGe(
                other + 1, f.makerOutput + f.makerFee, string.concat(c.name, ": the position holds price plus fee")
            );
            FlipCell memory cell = _p().getFlipCell(tick);
            ExecBucket memory resting = _p().getExecBucketDead(tick, !sold);
            if (other >= _minOf(!sold)) {
                assertEq(sold ? cell.idle1 : cell.idle0, 0, string.concat(c.name, ": none of the proceeds sit idle"));
                assertGt(resting.potNorm, 0, string.concat(c.name, ": the proceeds rest for sale on the other side"));
            }
            _note("liquidity-flip", c, "round|sold|received", round, leg, other);
            leg = other;
            _check(string.concat(c.name, ": after a flip"));
        }
        (uint256 preview0, uint256 preview1) = _p().previewLiquidityClose(bob, tick, 1e18);
        (bool ok, uint256 paid0, uint256 paid1) = _tryClose(bob, tick, 1e18);
        assertTrue(ok, string.concat(c.name, ": the close of a liquidity order is never refused"));
        assertEq(paid0, preview0, string.concat(c.name, ": the close pays the token0 its preview read"));
        assertEq(paid1, preview1, string.concat(c.name, ": the close pays the token1 its preview read"));
        _check(string.concat(c.name, ": after the close"));
    }

    function _liquidityOrderAlwaysCloses(Case memory c) internal returns (bool stressed_, bool pending_) {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        assertTrue(
            _deposit(bob, side, c.amount, tick), string.concat(c.name, ": arrangement, Bob's liquidity order rests")
        );
        (uint256 borrowed, uint256 cap) = _stress(side, uint256(c.amount) * 6, 100, c.ladder);
        _nextBlock(c.wait);
        pair.updateState();
        _check(string.concat(c.name, ": borrowed side"));
        stressed_ = borrowed * 10 >= cap * 9;
        pending_ = _liquidationsPending();
        _assertClosesPayEveryTokenDeposited(c, tick);
    }

    function _assertClosesPayEveryTokenDeposited(Case memory c, int24 tick) internal {
        bool side = c.inputIsToken0;
        {
            (uint256 input, uint256 other) = _legs(bob, tick, side);
            assertEq(input, c.amount, string.concat(c.name, ": the position still holds every token deposited"));
            assertEq(other, 0, string.concat(c.name, ": and nothing of the other token"));
        }
        uint256 before = _token(side).balanceOf(bob);
        (bool ok, uint256 paid0, uint256 paid1) = _tryClose(bob, tick, 0.4e18);
        assertTrue(ok, string.concat(c.name, ": a partial close is never refused"));
        uint256 part = side ? paid0 : paid1;
        (ok, paid0, paid1) = _tryClose(bob, tick, 1e18);
        assertTrue(ok, string.concat(c.name, ": the whole close is never refused"));
        assertEq(
            part + (side ? paid0 : paid1), c.amount, string.concat(c.name, ": the closes pay every token deposited")
        );
        assertEq(_token(side).balanceOf(bob) - before, c.amount, string.concat(c.name, ": in the token deposited"));
        _check(string.concat(c.name, ": after the closes"));
    }

    function _liquidityOrderEarnsWhatASimpleOrderEarns(Case memory c) internal {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        (bool ok, uint256 id,) = _placeStrict(bob, side, c.amount, tick, false);
        assertTrue(ok, string.concat(c.name, ": arrangement, Bob's simple order rests"));
        assertTrue(
            _deposit(carol, side, c.amount, tick), string.concat(c.name, ": arrangement, Carol's liquidity order rests")
        );
        uint128 half = uint128(_atTickPrice(side, c.amount, tick));
        (, Fill memory f,) = _fillTickLogged(side, tick, half);
        assertLt(
            f.filledInput, 2 * uint256(c.amount), string.concat(c.name, ": arrangement, the first fill is partial")
        );
        _assertSameAsSimple(id, tick, c, 2, "after a partial fill");
        _fillTickLogged(side, tick, _budget(side, 2 * uint256(c.amount), tick));
        _assertSameAsSimple(id, tick, c, 3, "after the whole fill");
        _check(string.concat(c.name, ": after the shared fills"));
    }

    function _assertSameAsSimple(uint256 id, int24 tick, Case memory c, uint256 slack, string memory when)
        internal
        view
    {
        OrderValue memory v = _value(id);
        (uint256 input, uint256 other) = _legs(carol, tick, c.inputIsToken0);
        assertApproxEqAbs(v.value, input, slack, string.concat(c.name, ": the same input is left unsold, ", when));
        assertApproxEqAbs(v.fixedOutput, other, slack, string.concat(c.name, ": the same output is earned, ", when));
    }

    function _twoDepositorsShareByDeposit(Case memory c) internal {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        assertTrue(_deposit(bob, side, c.amount, tick), string.concat(c.name, ": arrangement, Bob deposits"));
        assertTrue(
            _deposit(carol, side, 2 * c.amount, tick),
            string.concat(c.name, ": arrangement, Carol deposits twice as much")
        );
        _fillTickLogged(side, tick, _budget(side, 3 * uint256(c.amount), tick));
        (uint256 bobInput, uint256 bobOther) = _legs(bob, tick, side);
        (uint256 carolInput, uint256 carolOther) = _legs(carol, tick, side);
        assertEq(bobInput + carolInput, 0, string.concat(c.name, ": the whole cell was sold"));
        assertApproxEqAbs(2 * bobOther, carolOther, 3, string.concat(c.name, ": the proceeds are shared by deposit"));
        (bool ok, uint256 paid0, uint256 paid1) = _tryClose(bob, tick, 1e18);
        assertTrue(ok, string.concat(c.name, ": Bob closes"));
        assertEq(side ? paid1 : paid0, bobOther, string.concat(c.name, ": Bob is paid his share"));
        (ok, paid0, paid1) = _tryClose(carol, tick, 1e18);
        assertTrue(ok, string.concat(c.name, ": Carol closes"));
        assertGe(
            side ? paid1 : paid0, carolOther, string.concat(c.name, ": Carol, last out, is paid at least her share")
        );
        _check(string.concat(c.name, ": after both closes"));
    }

    function _exitOrdersPaysWhatTheSingleDoorsPay(Case memory c) internal {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        (bool ok, uint256 simpleId,) = _placeStrict(bob, side, c.amount, tick, false);
        assertTrue(ok, string.concat(c.name, ": arrangement, Bob's simple order rests"));
        int24 cellTick = _restTick(side, c.away + 2);
        assertTrue(
            _deposit(bob, side, c.amount, cellTick), string.concat(c.name, ": arrangement, Bob's liquidity order rests")
        );
        _fillTickLogged(side, tick, uint128(_atTickPrice(side, c.amount, tick) / 2));
        OrderExit[] memory exits = new OrderExit[](2);
        exits[0] = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            orderId: simpleId,
            amount: 0,
            requireCash: false,
            tick: 0
        });
        exits[1] = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY),
            orderId: 0,
            amount: 1e18,
            requireCash: false,
            tick: cellTick
        });
        Holding memory start = _holding(bob, side);
        uint256 snap = vm.snapshotState();
        (ok,,) = _tryCancel(bob, simpleId, 0, false);
        assertTrue(ok, string.concat(c.name, ": the single cancel"));
        (ok,,) = _tryClose(bob, cellTick, 1e18);
        assertTrue(ok, string.concat(c.name, ": the single close"));
        Holding memory singles = _holding(bob, side);
        vm.revertToStateAndDelete(snap);
        vm.startPrank(bob);
        OrderBook.exitOrders(_p(), exits, address(0));
        vm.stopPrank();
        Holding memory batch = _holding(bob, side);
        assertEq(
            batch.balance0 - start.balance0,
            singles.balance0 - start.balance0,
            string.concat(c.name, ": the same token0")
        );
        assertEq(
            batch.balance1 - start.balance1,
            singles.balance1 - start.balance1,
            string.concat(c.name, ": the same token1")
        );
        _check(string.concat(c.name, ": after the batch exit"));
    }

    function _delegatedCancelPaysWhatTheDirectCancelPays(Case memory c) internal {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        (bool ok, uint256 id,) = _placeStrict(bob, side, c.amount, tick, false);
        assertTrue(ok, string.concat(c.name, ": arrangement, Bob's simple order rests"));
        _fillTickLogged(side, tick, uint128(_atTickPrice(side, c.amount, tick) / 2));
        Holding memory start = _holding(bob, side);
        uint256 snap = vm.snapshotState();
        (ok,,) = _tryCancel(bob, id, 0, false);
        assertTrue(ok, string.concat(c.name, ": the direct cancel"));
        Holding memory direct = _holding(bob, side);
        vm.revertToStateAndDelete(snap);
        Delegation memory delegation;
        delegation.actions = new Action[](1);
        delegation.actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), data: abi.encode(id, uint256(0), false, address(0))
        });
        bytes[] memory batches = OrderBook.batchesFor(address(pair), delegation);
        vm.prank(bob);
        OrderBook.keepAll(address(pair), pair.executeFor(bob, delegation, "", batches));
        Holding memory delegated = _holding(bob, side);
        assertEq(delegated.balance0, direct.balance0, string.concat(c.name, ": the same token0"));
        assertEq(delegated.balance1, direct.balance1, string.concat(c.name, ": the same token1"));
        assertGt(
            direct.balance0 + direct.balance1,
            start.balance0 + start.balance1,
            string.concat(c.name, ": something was paid")
        );
        _check(string.concat(c.name, ": after the delegated cancel"));
    }

    function _routerPlacementRestsWhatTheDirectDoorRests(Case memory c, bool lent) internal returns (bool compared_) {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        uint256 snap = vm.snapshotState();
        (bool ok, uint256 id,) = _placeStrict(bob, side, c.amount, tick, lent);
        if (!ok) {
            vm.revertToStateAndDelete(snap);
            return false;
        }
        OrderValue memory direct = _value(id);
        vm.revertToStateAndDelete(snap);
        id = _p().getNextOrderId();
        MockERC20Flex tin = _token(side);
        tin.mint(bob, c.amount);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            address(pair),
            side,
            tick,
            uint256(c.amount),
            lent,
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        vm.startPrank(bob);
        tin.approve(address(router), type(uint256).max);
        OrderBook.routerExecute(router, abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_ORDER))), inputs);
        vm.stopPrank();
        OrderValue memory routed = _value(id);
        assertEq(OrderBook.getOrder(_p(), id).owner, bob, string.concat(c.name, ": the routed order is Bob's"));
        assertEq(routed.principal, direct.principal, string.concat(c.name, ": the same principal rests"));
        assertEq(routed.shares, direct.shares, string.concat(c.name, ": the same shares rest"));
        assertEq(routed.value, direct.value, string.concat(c.name, ": the same value rests"));
        (ok,,) = _tryCancel(bob, id, 0, false);
        assertTrue(ok, string.concat(c.name, ": Bob cancels the routed order himself"));
        _check(string.concat(c.name, ": after the routed order"));
        compared_ = true;
    }

    struct Aside {
        int24 tick;
        uint256 min;
        uint256 fills;
        uint256 sold;
        uint256 received;
        uint256 aside;
        uint256 rested;
        uint256 unsold;
    }

    struct TickCaps {
        int24 tick;
        uint256 head;
        uint256 onTick;
        uint256 inRange;
        uint256 nearest30;
        uint256 groupRoom;
        uint256 placed;
        uint256 ticksUsed;
        uint256 left;
    }

    function _asideOf(int24 tick, bool isToken0) internal view returns (uint256 aside_) {
        FlipCell memory cell = _p().getFlipCell(tick);
        aside_ = isToken0 ? cell.idle0 : cell.idle1;
    }

    function _potOf(int24 tick, bool isToken0) internal view returns (uint256 pot_) {
        pot_ = _p().getExecBucketDead(tick, isToken0).potNorm;
    }

    function _roomAt(bool side, int24 tick) internal view returns (uint256 room_) {
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, side);
        room_ = FixedPointMathLib.min(onTick, inRange);
    }

    function _fillsUnderTheMinimumWaitAside(Case memory c, uint256 fills, uint256 percentOfMin)
        internal
        returns (Aside memory a_)
    {
        bool side = c.inputIsToken0;
        a_.tick = _restTick(side, c.away);
        assertTrue(
            _deposit(bob, side, c.amount, a_.tick), string.concat(c.name, ": arrangement, Bob's liquidity order rests")
        );
        a_.min = _minOf(!side);
        for (uint256 i; i < fills; ++i) {
            (bool filled, Fill memory f,) = _fillTickLogged(side, a_.tick, uint128(a_.min * percentOfMin / 100));
            assertTrue(filled && f.filledInput != 0, string.concat(c.name, ": arrangement, a small fill lands"));
            a_.sold += f.filledInput;
            a_.received += f.makerOutput + f.makerFee;
            assertLt(
                f.makerOutput + f.makerFee,
                a_.min,
                string.concat(c.name, ": arrangement, the fill is under the minimum order of the token received")
            );
            assertEq(
                _asideOf(a_.tick, !side),
                a_.received,
                string.concat(c.name, ": a fill under the minimum waits aside, whole")
            );
            assertEq(
                _potOf(a_.tick, !side), 0, string.concat(c.name, ": and none of it rests for sale on the other side")
            );
        }
        a_.fills = fills;
        a_.aside = a_.received;
        _check(string.concat(c.name, ": after the fills under the minimum"));
    }

    function _assertATakerFindsNothingOfWhatWaitsAside(Case memory c, Aside memory a) internal {
        bool side = c.inputIsToken0;
        (, Fill memory back,) = _fillTickLogged(!side, a.tick, _budget(!side, a.aside, a.tick));
        assertEq(back.count, 0, string.concat(c.name, ": a taker finds nothing for sale of what waits aside"));
        assertEq(_asideOf(a.tick, !side), a.aside, string.concat(c.name, ": it still waits aside"));
    }

    function _assertAFillOfTheMinimumRestsAndASmallFillJoinsIt(Case memory c, Aside memory a) internal {
        bool side = c.inputIsToken0;
        (bool filled, Fill memory f,) = _fillTickLogged(side, a.tick, uint128(4 * a.min));
        assertTrue(filled && f.filledInput != 0, string.concat(c.name, ": arrangement, a fill of four minimums lands"));
        assertGe(
            f.makerOutput + f.makerFee,
            a.min,
            string.concat(c.name, ": arrangement, the fill is worth the minimum order at least")
        );
        (a.sold, a.rested, a.fills) = (a.sold + f.filledInput, a.rested + f.makerOutput + f.makerFee, a.fills + 1);
        uint256 pot = _potOf(a.tick, !side);
        assertGt(pot, 0, string.concat(c.name, ": a fill of at least the minimum rests for sale on the other side"));
        assertEq(_asideOf(a.tick, !side), a.aside, string.concat(c.name, ": and leaves aside what was waiting there"));
        (filled, f,) = _fillTickLogged(side, a.tick, uint128(a.min / 2));
        assertTrue(filled && f.filledInput != 0, string.concat(c.name, ": arrangement, one more small fill lands"));
        (a.sold, a.rested, a.fills) = (a.sold + f.filledInput, a.rested + f.makerOutput + f.makerFee, a.fills + 1);
        assertGt(
            _potOf(a.tick, !side), pot, string.concat(c.name, ": a small fill joins the proceeds already for sale")
        );
        assertEq(_asideOf(a.tick, !side), a.aside, string.concat(c.name, ": and adds nothing to what waits aside"));
        _check(string.concat(c.name, ": after the fills that rest for sale"));
    }

    function _assertTheCloseReturnsWhatWaitedAside(Case memory c, Aside memory a) internal {
        bool side = c.inputIsToken0;
        (uint256 preview0, uint256 preview1) = _p().previewLiquidityClose(bob, a.tick, 1e18);
        (bool ok, uint256 paid0, uint256 paid1) = _tryClose(bob, a.tick, 1e18);
        assertTrue(ok, string.concat(c.name, ": the close is never refused"));
        assertEq(paid0, preview0, string.concat(c.name, ": the close pays the token0 its preview read"));
        assertEq(paid1, preview1, string.concat(c.name, ": the close pays the token1 its preview read"));
        assertEq(
            side ? paid1 : paid0,
            a.aside + a.rested,
            string.concat(c.name, ": the close pays everything that waited aside, and what rested for sale")
        );
        a.unsold = side ? paid0 : paid1;
        assertLe(a.unsold + a.sold, c.amount, string.concat(c.name, ": and what was not sold, no more"));
        assertGe(
            a.unsold + a.sold + 1, c.amount, string.concat(c.name, ": one raw unit at most under, whatever the fills")
        );
        _check(string.concat(c.name, ": after the close"));
    }

    function _readDefaultTickCaps(Case memory c) internal returns (TickCaps memory t_) {
        bool side = c.inputIsToken0;
        factory.setLentOrderFactor(FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS, _pairList());
        factory.setMaxBorrowPerTickAndRange(
            DefaultPairConfig.MAX_BORROW_PER_TICK_BPS, DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS, _pairList()
        );
        t_.tick = _restTick(side, 1);
        t_.head = _p().getMaxLendAssets(side);
        (t_.onTick, t_.inRange) = _p().getAvailableLentOrder(t_.tick, side);
        for (uint256 k; k < 30; ++k) {
            try _p().getAvailableLentOrder(_restTick(side, int24(int256(1 + 10 * k))), side) returns (
                uint256, uint256 range
            ) {
                t_.nearest30 += range;
            } catch {
                break;
            }
        }
        console2.log("HS|tick-cap|reserve", _reserveOf(side));
        console2.log("HS|tick-cap|lend factor bps", uint256(_p().getLendFactor(side)));
        console2.log("HS|tick-cap|lend budget left", t_.head);
        console2.log("HS|tick-cap|admitted on the tick", t_.onTick);
        console2.log("HS|tick-cap|admitted on its tick group", t_.inRange);
        console2.log("HS|tick-cap|admitted on the 30 nearest tick groups together", t_.nearest30);
    }

    function _assertAPlainLendTakesTheWholeBudget(Case memory c, TickCaps memory t) internal {
        bool side = c.inputIsToken0;
        (bool lent, uint128 booked) = _lend(theLender, side, t.head);
        assertTrue(lent, "a plain lend of the whole lend budget is admitted at once");
        assertEq(booked, t.head, "and books all of it");
        assertEq(_p().getMaxLendAssets(side), 0, "the lend budget is then full");
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(t.tick, side);
        assertEq(onTick, 0, "while the lend budget is full the tick admits no lent order");
        assertEq(inRange, 0, "nor does its group");
        _check("after the plain lend of the whole budget");
        (, uint128 shares,) = _p().getSupplyPosition(theLender, side);
        vm.prank(theLender);
        pair.unlendShares(side, shares, address(0));
        assertEq(_p().getMaxLendAssets(side), t.head, "the unlend frees the whole lend budget again");
        (onTick, inRange) = _p().getAvailableLentOrder(t.tick, side);
        assertEq(onTick, t.onTick, "and the tick's room is what it was, to the raw unit");
        assertEq(inRange, t.inRange, "and its group's room too");
        _check("after the unlend of the whole budget");
    }

    function _assertOneLentOrderIsHeldToItsTick(Case memory c, TickCaps memory t) internal {
        bool side = c.inputIsToken0;
        bytes4 capped = IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector;
        assertEq(
            _placeError(bob, side, uint128(t.head), t.tick, true),
            capped,
            "one lent order of the whole lend budget is refused by its tick"
        );
        assertEq(
            _placeError(bob, side, uint128(t.onTick + 1), t.tick, true),
            capped,
            "a lent order one raw unit above the tick's room is refused"
        );
        (bool ok,, uint128 rested) = _placeStrict(bob, side, uint128(t.onTick), t.tick, true);
        assertTrue(ok, "a lent order of the tick's whole room rests");
        assertEq(rested, t.onTick, "all of it rests");
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(t.tick, side);
        assertEq(onTick, 0, "the tick's room is then used up");
        assertEq(inRange + rested, t.inRange, "and its group's room is down by as much");
        _check("after the lent order of the tick's room");
    }

    function _lentOrdersDownTheGroup(Case memory c, int24 start)
        internal
        returns (uint256 placed_, uint256 ticksUsed_)
    {
        bool side = c.inputIsToken0;
        (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(start, grid);
        for (int24 tick = start; tick >= lower && tick < upper; tick = side ? tick - 1 : tick + 1) {
            uint256 amount = _roomAt(side, tick);
            if (amount < 2 * uint256(_minOf(side))) break;
            (bool ok,, uint128 rested) = _placeStrict(carol, side, uint128(amount), tick, true);
            assertTrue(ok, string.concat(c.name, ": a lent order of the room read on its tick rests"));
            console2.log("HS|tick-cap|next group, tick index and rested", ticksUsed_, uint256(rested));
            placed_ += rested;
            ++ticksUsed_;
        }
    }

    function _assertTheGroupIsHeldToItsOwnCap(Case memory c, TickCaps memory t) internal {
        bool side = c.inputIsToken0;
        int24 start;
        int24 beyond;
        {
            (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(t.tick, grid);
            start = side ? lower - 1 : upper;
            (lower, upper) = Ticks._calcTickRangeBounds(start, grid);
            beyond = side ? lower - 1 : upper;
        }
        (, t.groupRoom) = _p().getAvailableLentOrder(start, side);
        (t.placed, t.ticksUsed) = _lentOrdersDownTheGroup(c, start);
        (, t.left) = _p().getAvailableLentOrder(start, side);
        console2.log("HS|tick-cap|next group, room at the start", t.groupRoom);
        console2.log("HS|tick-cap|next group, lent orders placed and ticks used", t.placed, t.ticksUsed);
        console2.log("HS|tick-cap|next group, room left", t.left);
        assertEq(t.left, 0, "the lent orders used the group's room up");
        assertApproxEqRel(
            t.placed, t.groupRoom, 1e9, "what they rest together is the group's room, to one part in a billion"
        );
        uint128 size = 4 * _minOf(side) + 3;
        int24 next = side ? start - int24(int256(t.ticksUsed)) : start + int24(int256(t.ticksUsed));
        (uint256 onTick,) = _p().getAvailableLentOrder(next, side);
        console2.log("HS|tick-cap|next group, room of its own on the first tick left empty", onTick);
        assertGt(onTick, size, "arrangement: the next tick of the group has room of its own");
        assertEq(
            _placeError(bob, side, size, next, true),
            IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector,
            "a lent order on a tick with room of its own is refused once its group is full"
        );
        (bool ok,,) = _placeStrict(bob, side, size, beyond, true);
        assertTrue(ok, "the same lent order rests on a tick of the group after");
        (ok,,) = _placeStrict(bob, side, size, next, false);
        assertTrue(ok, "and, not lent, on the tick of the full group");
        _check("after the group is full");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersTest is HumanSpecOrdersFixture {
    function test_simpleOrder_cancelPaysEveryToken_whateverIsBorrowed_everyCurve() public {
        uint256 stressed;
        uint256 lentRefused;
        uint256 pending;
        for (uint256 i; i < 2 * CURVES; ++i) {
            (bool wasStressed, bool wasRefused, bool wasPending) = _simpleOrderAlwaysCancels(_case(i));
            if (wasStressed) ++stressed;
            if (wasRefused) ++lentRefused;
            if (wasPending) ++pending;
        }
        console2.log("HS|simple-cancel|shapes borrowed to 90 % of the cap", stressed);
        console2.log("HS|simple-cancel|shapes where a lent order's cash cancel was refused meanwhile", lentRefused);
        console2.log("HS|simple-cancel|shapes where liquidations were pending at the cancel", pending);
        assertGe(stressed, 12, "the rule was measured on a side borrowed to its cap on most shapes");
        assertGe(lentRefused, 11, "a lent order's cash cancel was refused meanwhile on most shapes");
    }

    function test_simpleOrder_cancelPaysEveryToken_whileLiquidationsArePending_everyCurve() public {
        uint256 pending;
        for (uint256 i; i < 2 * CURVES; ++i) {
            Case memory c = _case(i);
            c.wait = 45 days;
            (,, bool wasPending) = _simpleOrderAlwaysCancels(c);
            if (wasPending) ++pending;
        }
        console2.log("HS|simple-cancel-pending|shapes where liquidations were pending at the cancel", pending);
        assertGe(pending, 8, "liquidations were pending at the cancel on several shapes");
    }

    function testFuzz_simpleOrder_cancelPaysEveryToken_whateverIsBorrowed(uint256 seed) public {
        _simpleOrderAlwaysCancels(_seededCase(seed));
    }

    function test_simpleOrder_fillPaysTheTickPricePlusItsFee_thenCollectsInFull_everyCurve() public {
        uint256 feePaid;
        uint256 pending;
        for (uint256 i; i < 2 * CURVES; ++i) {
            (bool whole, bool fee, bool wasPending) = _filledOrderPaysItsTickPrice(_case(i), false);
            assertTrue(whole, "a tick fill takes a simple order whole");
            if (fee) ++feePaid;
            if (wasPending) ++pending;
        }
        console2.log("HS|simple-fill|shapes where the maker was paid a fee part", feePaid);
        console2.log("HS|simple-fill|shapes where liquidations were pending at the collect", pending);
        assertGe(feePaid, 2, "the fee part was paid on the shapes that set a maker fee");
        assertLt(feePaid, 2 * CURVES, "and on no other");
    }

    function testFuzz_simpleOrder_fillPaysTheTickPricePlusItsFee_thenCollectsInFull(uint256 seed) public {
        _filledOrderPaysItsTickPrice(_seededCase(seed), false);
    }

    function test_simpleOrder_swapFillPaysWhatATickFillPays_everyCurve() public {
        uint256 compared;
        for (uint256 i; i < 2 * CURVES; ++i) {
            if (_swapFillPaysWhatFillTickPays(_case(i))) ++compared;
        }
        console2.log("HS|swap-vs-filltick|shapes compared", compared);
        assertGe(compared, 10, "a swap reached the order on at least half the shapes");
    }

    function testFuzz_simpleOrder_swapFillPaysWhatATickFillPays(uint256 seed) public {
        _swapFillPaysWhatFillTickPays(_seededCase(seed));
    }

    function test_orderAtAPriceAlreadyReached_isRefused_everyCurve() public {
        for (uint256 i; i < 2 * CURVES; ++i) {
            _crossedPlacementIsRefused(_case(i));
        }
    }

    function testFuzz_orderAtAPriceAlreadyReached_isRefused(uint256 seed) public {
        _crossedPlacementIsRefused(_seededCase(seed));
    }

    function test_adminPause_entryPauseLeavesEveryOrderExitOpen_exitPauseRefusesThem() public {
        Case memory c = _defaultCase(true);
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        (, uint256 restingId,) = _placeStrict(bob, side, c.amount, tick, false);
        (, uint256 filledId,) = _placeStrict(bob, side, c.amount, _restTick(side, c.away + 1), false);
        _fillTickLogged(side, _restTick(side, c.away + 1), _budget(side, c.amount, _restTick(side, c.away + 1)));
        int24 cellTick = _restTick(side, c.away + 2);
        assertTrue(_deposit(bob, side, c.amount, cellTick), "arrangement: Bob's liquidity order rests");
        _setPaused(PairConstants.PAUSE_ENTRY, true);
        uint256 snap = vm.snapshotState();
        (bool ok, uint256 paid,) = _tryCancel(bob, restingId, 0, false);
        assertTrue(ok && paid == c.amount, "an entry pause leaves the cancel open");
        (ok,,) = _tryCollect(bob, filledId);
        assertTrue(ok, "an entry pause leaves the collect open");
        (ok,,) = _tryClose(bob, cellTick, 1e18);
        assertTrue(ok, "an entry pause leaves the close open");
        vm.revertToStateAndDelete(snap);
        _setPaused(PairConstants.PAUSE_ORDER_EXIT_GROUP, true);
        bytes4 err;
        (ok,, err) = _tryCancel(bob, restingId, 0, false);
        assertTrue(!ok && err == IUniPoolPairCore.UniPoolPairPaused.selector, "an exit pause refuses the cancel");
        (ok,, err) = _tryCollect(bob, filledId);
        assertTrue(!ok && err == IUniPoolPairCore.UniPoolPairPaused.selector, "an exit pause refuses the collect");
        (ok,,) = _tryClose(bob, cellTick, 1e18);
        assertFalse(ok, "an exit pause refuses the close");
        _setPaused(PairConstants.PAUSE_ORDER_EXIT_GROUP, false);
        (ok, paid,) = _tryCancel(bob, restingId, 0, false);
        assertTrue(ok && paid == c.amount, "the cancel pays in full once the pause is lifted");
        _check("after the pause");
    }

    function test_lentOrder_fillPaysTheTickPricePlusItsFee_thenCollectsInFull_everyCurve() public {
        uint256 whole;
        uint256 feePaid;
        uint256 pending;
        for (uint256 i; i < 2 * CURVES; ++i) {
            (bool wasWhole, bool fee, bool wasPending) = _filledOrderPaysItsTickPrice(_case(i), true);
            if (wasWhole) ++whole;
            if (fee) ++feePaid;
            if (wasPending) ++pending;
        }
        console2.log("HS|lent-fill|shapes where liquidations were pending at the collect", pending);
        console2.log("HS|lent-fill|shapes filled whole", whole);
        console2.log("HS|lent-fill|shapes where the maker was paid a fee part", feePaid);
        assertGe(whole + feePaid, 5, "lent orders were filled on several shapes");
    }

    function testFuzz_lentOrder_fillPaysTheTickPricePlusItsFee_thenCollectsInFull(uint256 seed) public {
        _filledOrderPaysItsTickPrice(_seededCase(seed), true);
    }

    function test_lentOrder_fillTakesWhatItsHandCancelPays_whenItsTokensAreBorrowed_everyCurve() public {
        uint256 cut;
        uint256 whole;
        uint256 partAfterALend;
        for (uint256 i; i < 2 * CURVES; ++i) {
            (Exits memory x, Exits memory roomed) = _lentFillTakesWhatHandCancelPays(_case(i));
            if (x.orders == 0) continue;
            if (x.filled < x.resting) ++cut;
            if (x.filled + x.orders >= x.resting) ++whole;
            if (roomed.filled > x.filled && roomed.filled + roomed.orders < roomed.resting) ++partAfterALend;
        }
        console2.log("HS|lent-fill-vs-hand|shapes where the fill and the hand cancel were cut", cut);
        console2.log("HS|lent-fill-vs-hand|shapes where they took the orders whole", whole);
        console2.log("HS|lent-fill-vs-hand|shapes where a lend then let them take a part of the orders", partAfterALend);
        assertGe(cut, 10, "the fill of a lent order was cut on at least half the shapes");
        assertGe(whole, 3, "the fill took the lent orders whole on several shapes");
        assertGe(partAfterALend, CURVES, "a lend made room for a part of the lent orders on at least half the shapes");
    }

    function testFuzz_lentOrder_fillTakesWhatItsHandCancelPays_whenItsTokensAreBorrowed(uint256 seed) public {
        _lentFillTakesWhatHandCancelPays(_seededCase(seed));
    }

    function test_lentOrder_staysInThePoolForTheTransactionOfABorrowOfItsToken_everyCurve() public {
        uint256 held;
        uint256 fillHeld;
        uint256 otherTokenFree;
        for (uint256 i; i < 2 * CURVES; ++i) {
            (bool wasHeld, bool fillWasHeld, bool otherWasFree) =
                _lentOrderIsHeldInTheTransactionOfABorrowOfItsToken(_case(i));
            if (wasHeld) ++held;
            if (fillWasHeld) ++fillHeld;
            if (otherWasFree) ++otherTokenFree;
        }
        console2.log("HS|lent-held-in-borrow-transaction|shapes where the cancel paid shares only", held);
        console2.log("HS|lent-held-in-borrow-transaction|of which a fill alone would have taken the order", fillHeld);
        console2.log(
            "HS|lent-held-in-borrow-transaction|shapes where a borrow of the other token held nothing", otherTokenFree
        );
        assertGe(held, 3 * CURVES / 2, "the hold was exercised on most shapes");
        assertGe(fillHeld, 3 * CURVES / 2, "a fill that would have landed was held on most shapes");
        assertGe(otherTokenFree, 3 * CURVES / 2, "a borrow of the other token was exercised on most shapes");
    }

    function testFuzz_lentOrder_staysInThePoolForTheTransactionOfABorrowOfItsToken(uint256 seed) public {
        _lentOrderIsHeldInTheTransactionOfABorrowOfItsToken(_seededCase(seed));
    }

    function test_lentOrder_cancelPaysCashOrSupplyShares_interestIncluded_everyCurve() public {
        uint256 rehomed;
        uint256 grown;
        for (uint256 i; i < 2 * CURVES; ++i) {
            (bool wasRehomed, bool wasGrown) = _lentCancelPaysCashOrShares(_case(i), 100);
            if (wasRehomed) ++rehomed;
            if (wasGrown) ++grown;
        }
        console2.log("HS|lent-cancel|shapes paid in shares", rehomed);
        console2.log("HS|lent-cancel|shapes where interest had accrued", grown);
        assertGe(rehomed, 11, "the cancel was paid in shares on most shapes");
        assertGe(grown, 18, "interest had accrued on nearly every shape");
    }

    function test_lentOrder_cancelPaysCashWithItsInterest_onAHalfBorrowedSide_everyCurve() public {
        uint256 grown;
        for (uint256 i; i < 2 * CURVES; ++i) {
            (, bool wasGrown) = _lentCancelPaysCashOrShares(_case(i), 50);
            if (wasGrown) ++grown;
        }
        console2.log("HS|lent-cancel-half|shapes where interest had accrued", grown);
        assertGe(grown, 5, "interest had accrued on several shapes");
    }

    function testFuzz_lentOrder_cancelPaysCashOrSupplyShares_interestIncluded(uint256 seed) public {
        _lentCancelPaysCashOrShares(_seededCase(seed), 30 + (seed >> 180) % 71);
    }

    function test_lentOrder_placementSharesOneBudgetWithEveryLend_everyCurve() public {
        uint256 exercised;
        uint256 collateral;
        for (uint256 i; i < 2 * CURVES; ++i) {
            Case memory c = _case(i);
            uint256 snap = vm.snapshotState();
            bool lentCollateral = _lentCollateralUsesTheSameBudget(c);
            vm.revertToStateAndDelete(snap);
            if (lentCollateral) ++collateral;
            if (_sharedLendBudget(c)) ++exercised;
        }
        console2.log("HS|lend-budget|shapes where the shared budget was filled", exercised);
        console2.log("HS|lend-budget|shapes where a lent collateral used it", collateral);
        assertGe(exercised, 10, "the shared budget was filled on at least half the shapes");
        assertGe(collateral, 5, "a lent collateral used the budget on several shapes");
    }

    function testFuzz_lentOrder_placementSharesOneBudgetWithEveryLend(uint256 seed) public {
        _sharedLendBudget(_seededCase(seed));
    }

    function test_liquidityOrder_sellsAtItsTickPriceAndRestsItAllOnTheOtherSide_everyCurve() public {
        uint256 feePaid;
        for (uint256 i; i < 2 * CURVES; ++i) {
            if (_liquidityOrderFlipsAtTheSamePrice(_case(i))) ++feePaid;
        }
        console2.log("HS|liquidity-flip|shapes where the position was paid a fee part", feePaid);
        assertGe(feePaid, 2, "the fee part was paid on the shapes that set a maker fee");
        assertLt(feePaid, 2 * CURVES, "and on no other");
    }

    function testFuzz_liquidityOrder_sellsAtItsTickPriceAndRestsItAllOnTheOtherSide(uint256 seed) public {
        _liquidityOrderFlipsAtTheSamePrice(_seededCase(seed));
    }

    function test_liquidityOrder_closePaysEveryToken_whateverIsBorrowed_everyCurve() public {
        uint256 stressed;
        for (uint256 i; i < 2 * CURVES; ++i) {
            (bool wasStressed,) = _liquidityOrderAlwaysCloses(_case(i));
            if (wasStressed) ++stressed;
        }
        console2.log("HS|liquidity-close|shapes borrowed to 90 % of the cap", stressed);
        assertGe(stressed, 12, "the rule was measured on a side borrowed to its cap on most shapes");
    }

    function test_liquidityOrder_closePaysEveryToken_whileLiquidationsArePending_everyCurve() public {
        uint256 pending;
        for (uint256 i; i < 2 * CURVES; ++i) {
            Case memory c = _case(i);
            c.wait = 45 days;
            (, bool wasPending) = _liquidityOrderAlwaysCloses(c);
            if (wasPending) ++pending;
        }
        console2.log("HS|liquidity-close-pending|shapes where liquidations were pending at the close", pending);
        assertGe(pending, 8, "liquidations were pending at the close on several shapes");
    }

    function testFuzz_liquidityOrder_closePaysEveryToken_whateverIsBorrowed(uint256 seed) public {
        _liquidityOrderAlwaysCloses(_seededCase(seed));
    }

    function test_liquidityOrder_earnsWhatASimpleOrderOfTheSameSizeEarns_everyCurve() public {
        for (uint256 i; i < 2 * CURVES; ++i) {
            _liquidityOrderEarnsWhatASimpleOrderEarns(_case(i));
        }
    }

    function testFuzz_liquidityOrder_earnsWhatASimpleOrderOfTheSameSizeEarns(uint256 seed) public {
        _liquidityOrderEarnsWhatASimpleOrderEarns(_seededCase(seed));
    }

    function test_liquidityOrder_twoDepositorsShareTheCellByDeposit_everyCurve() public {
        for (uint256 i; i < 2 * CURVES; ++i) {
            _twoDepositorsShareByDeposit(_case(i));
        }
    }

    function testFuzz_liquidityOrder_twoDepositorsShareTheCellByDeposit(uint256 seed) public {
        _twoDepositorsShareByDeposit(_seededCase(seed));
    }

    function test_liquidityOrder_aCellSoldAheadOfThePriceTakesNoNewDeposit() public {
        Case memory c = _defaultCase(true);
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        assertTrue(_deposit(bob, side, c.amount, tick), "arrangement: Bob's liquidity order rests");
        _fillTickLogged(side, tick, _budget(side, c.amount, tick));
        (uint256 input, uint256 other) = _legs(bob, tick, side);
        assertEq(input, 0, "arrangement: the cell was sold whole");
        assertFalse(_deposit(carol, side, c.amount, tick), "a sold cell refuses the token it was first opened with");
        assertFalse(_deposit(carol, !side, uint128(other), tick), "and the token it now holds, past the price");
        (bool ok, uint256 paid0, uint256 paid1) = _tryClose(bob, tick, 1e18);
        assertTrue(ok, "Bob still closes");
        assertEq(side ? paid1 : paid0, other, "and is paid what the cell holds");
        _check("after the close");
    }

    function _fillsUnderTheMinimumWaitForTheClose(Case memory c, Aside memory a) internal {
        uint256 snap = vm.snapshotState();
        _assertATakerFindsNothingOfWhatWaitsAside(c, a);
        _assertTheCloseReturnsWhatWaitedAside(c, a);
        vm.revertToStateAndDelete(snap);
        _assertAFillOfTheMinimumRestsAndASmallFillJoinsIt(c, a);
        _assertTheCloseReturnsWhatWaitedAside(c, a);
    }

    function test_liquidityOrder_fillsUnderTheMinimumWaitAside_evenOnceTheirSumIsAboveIt_defaultSettings() public {
        Case memory c = _defaultCase(true);
        Aside memory a = _fillsUnderTheMinimumWaitAside(c, 3, 50);
        console2.log("HS|aside|minimum order of the token received", a.min);
        console2.log("HS|aside|waiting aside after three fills of half the minimum", a.aside);
        console2.log("HS|aside|sold by the three fills", a.sold);
        assertEq(a.min, 1e15, "the minimum order of the token received is 0.001");
        assertEq(a.aside, 1_424_999_999_999_997, "three fills of 0.0005 leave 0.001425 aside, above the minimum");
        _fillsUnderTheMinimumWaitForTheClose(c, a);
        console2.log("HS|aside|resting for sale after a fill of four minimums and one more small fill", a.rested);
        assertEq(a.rested, 4_274_999_999_999_998, "a fill of 0.004 then one of 0.0005 rest 0.004275 for sale");
    }

    function test_liquidityOrder_fillsUnderTheMinimumWaitAside_untilTheClose_everyCurve() public {
        uint256 above;
        for (uint256 i; i < 2 * CURVES; ++i) {
            Case memory c = _case(i);
            Aside memory a = _fillsUnderTheMinimumWaitAside(c, 3, 50);
            if (a.aside > a.min) ++above;
            _fillsUnderTheMinimumWaitForTheClose(c, a);
        }
        console2.log("HS|aside|shapes where three fills of half the minimum are above it together", above);
        assertEq(above, 2 * CURVES, "on every shape the three fills together are above the minimum and still wait");
    }

    function testFuzz_liquidityOrder_fillsUnderTheMinimumWaitAside_untilTheClose(uint256 seed) public {
        Case memory c = _seededCase(seed);
        Aside memory a = _fillsUnderTheMinimumWaitAside(c, 1 + (seed >> 210) % 5, 25 + (seed >> 220) % 71);
        if ((seed >> 230) % 2 == 0) _assertATakerFindsNothingOfWhatWaitsAside(c, a);
        else _assertAFillOfTheMinimumRestsAndASmallFillJoinsIt(c, a);
        _assertTheCloseReturnsWhatWaitedAside(c, a);
    }

    function test_lentOrder_defaultSettings_aTickAdmits57AndItsGroup145PerThousandOfTheLendBudget_aPlainLendAllOfIt()
        public
    {
        Case memory c = _defaultCase(true);
        TickCaps memory t = _readDefaultTickCaps(c);
        console2.log(
            "HS|tick-cap|per million of the lend budget: the tick, its group, the 30 nearest groups",
            t.onTick * 1e6 / t.head,
            t.inRange * 1e6 / t.head,
            t.nearest30 * 1e6 / t.head
        );
        assertEq(_p().getLendFactor(c.inputIsToken0), 10_000, "arrangement: the lend factor is 100 %");
        assertEq(t.head, _reserveOf(c.inputIsToken0), "at a lend factor of 100 % the lend budget is the reserve");
        assertEq(t.onTick * 1e6 / t.head, 56_958, "the tick next to the price admits 57 per thousand of the budget");
        assertEq(t.inRange * 1e6 / t.head, 144_543, "its group of ten ticks admits 145 per thousand");
        assertEq(t.nearest30 * 1e6 / t.head, 469_034, "the thirty nearest groups together admit 469 per thousand");
        _assertAPlainLendTakesTheWholeBudget(c, t);
        _assertOneLentOrderIsHeldToItsTick(c, t);
        _assertTheGroupIsHeldToItsOwnCap(c, t);
        assertEq(t.groupRoom * 1e6 / t.head, 25_780, "the group after admits 26 per thousand of the budget");
        assertEq(t.ticksUsed, 3, "and three ticks of lent orders fill it");
    }

    function test_sameResult_exitOrdersPaysWhatTheSingleDoorsPay_everyCurve() public {
        for (uint256 i; i < 2 * CURVES; ++i) {
            _exitOrdersPaysWhatTheSingleDoorsPay(_case(i));
        }
    }

    function testFuzz_sameResult_exitOrdersPaysWhatTheSingleDoorsPay(uint256 seed) public {
        _exitOrdersPaysWhatTheSingleDoorsPay(_seededCase(seed));
    }

    function test_sameResult_delegatedCancelPaysWhatTheDirectCancelPays_everyCurve() public {
        for (uint256 i; i < 2 * CURVES; ++i) {
            _delegatedCancelPaysWhatTheDirectCancelPays(_case(i));
        }
    }

    function testFuzz_sameResult_delegatedCancelPaysWhatTheDirectCancelPays(uint256 seed) public {
        _delegatedCancelPaysWhatTheDirectCancelPays(_seededCase(seed));
    }

    function test_sameResult_routerPlacementRestsWhatTheDirectDoorRests_everyCurve() public {
        uint256 lent;
        for (uint256 i; i < 2 * CURVES; ++i) {
            Case memory c = _case(i);
            assertTrue(_routerPlacementRestsWhatTheDirectDoorRests(c, false), "a simple order always rests");
            if (_routerPlacementRestsWhatTheDirectDoorRests(c, true)) ++lent;
        }
        console2.log("HS|router-place|shapes where a lent order was compared", lent);
        assertGe(lent, 10, "a lent order was compared on at least half the shapes");
    }

    function testFuzz_sameResult_routerPlacementRestsWhatTheDirectDoorRests(uint256 seed) public {
        Case memory c = _seededCase(seed);
        _routerPlacementRestsWhatTheDirectDoorRests(c, (seed >> 190) % 2 == 0);
    }
}

contract HumanSpecOrdersHandler {
    HumanSpecOrdersInvariantBase internal immutable suite;

    constructor(HumanSpecOrdersInvariantBase suite_) {
        suite = suite_;
    }

    function placeSimple(uint256 seed) external {
        try suite.actPlace(seed, false) { } catch { }
    }

    function placeLent(uint256 seed) external {
        try suite.actPlace(seed, true) { } catch { }
    }

    function deposit(uint256 seed) external {
        try suite.actDeposit(seed) { } catch { }
    }

    function swap(uint256 seed) external {
        try suite.actSwap(seed) { } catch { }
    }

    function fill(uint256 seed) external {
        try suite.actFill(seed) { } catch { }
    }

    function borrow(uint256 seed) external {
        try suite.actBorrow(seed) { } catch { }
    }

    function lend(uint256 seed) external {
        try suite.actLend(seed) { } catch { }
    }

    function slice(uint256 seed) external {
        try suite.actSlice(seed) { } catch { }
    }

    function wait(uint256 seed) external {
        try suite.actWait(seed) { } catch { }
    }
}

abstract contract HumanSpecOrdersInvariantBase is HumanSpecOrdersFixture {
    struct Cell {
        address owner;
        int24 tick;
    }

    HumanSpecOrdersHandler internal handler;
    uint256[] internal ids;
    Cell[] internal cells;
    mapping(address => mapping(int24 => bool)) internal seenCell;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public virtual override {
        super.setUp();
        _openShape(_invariantShape());
        this.actPlace(1, false);
        this.actPlace(2, true);
        this.actDeposit(3);
        this.actPlace(4 + (1 << 8), false);
        this.actDeposit(5 + (1 << 8));
        handler = new HumanSpecOrdersHandler(this);
        targetContract(address(handler));
    }

    function _maker(uint256 seed) internal view returns (address maker_) {
        address[4] memory makers = [bob, carol, maker, maker2];
        maker_ = makers[seed % 4];
    }

    function actPlace(uint256 seed, bool lent) external {
        bool side = seed % 2 == 0;
        uint256 unit = _unit(side);
        uint128 amount = uint128(bound(seed >> 16, 20 * unit, 20_000 * unit) + (seed >> 200) % 997);
        (bool ok, uint256 id,) =
            _placeStrict(_maker(seed >> 4), side, amount, _restTick(side, int24(int256(1 + (seed >> 8) % 6))), lent);
        if (ok) ids.push(id);
    }

    function actDeposit(uint256 seed) external {
        bool side = seed % 2 == 0;
        uint256 unit = _unit(side);
        uint128 amount = uint128(bound(seed >> 16, 20 * unit, 20_000 * unit) + (seed >> 200) % 997);
        address who = _maker(seed >> 4);
        int24 tick = _restTick(side, int24(int256(1 + (seed >> 8) % 6)));
        if (!_deposit(who, side, amount, tick) || seenCell[who][tick]) return;
        seenCell[who][tick] = true;
        cells.push(Cell({ owner: who, tick: tick }));
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        uint256 reserveIn = _reserveIn(isToken0Out);
        _otherSwap(uint128(bound(seed >> 8, reserveIn / 10_000, reserveIn / 20)), isToken0Out);
    }

    function actFill(uint256 seed) external {
        if (ids.length == 0) return;
        Order memory o = OrderBook.getOrder(_p(), ids[seed % ids.length]);
        if (o.owner == address(0)) return;
        uint256 unit = _unit(o.inputIsToken0);
        _fillWall(o.inputIsToken0, o.tick, _budget(o.inputIsToken0, bound(seed >> 8, unit, 30_000 * unit), o.tick));
    }

    function actBorrow(uint256 seed) external {
        bool isToken0 = seed % 2 == 0;
        MockERC20Flex collateral = _token(!isToken0);
        collateral.mint(borrower, _reserveOf(!isToken0) * 4);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        uint256 reserve = _reserveOf(isToken0);
        _borrowStep(
            isToken0, bound(seed >> 8, reserve / 100, reserve / 4), _ticksFor(0.015e18 * (1 + (seed >> 200) % 30))
        );
    }

    function actLend(uint256 seed) external {
        bool isToken0 = seed % 2 == 0;
        uint256 head = _p().getMaxLendAssets(isToken0);
        if (head < 2) return;
        _lend(theLender, isToken0, bound(seed >> 8, 1, head));
    }

    function actSlice(uint256 seed) external {
        if (ids.length == 0) return;
        uint256 id = ids[seed % ids.length];
        Order memory o = OrderBook.getOrder(_p(), id);
        if (o.owner == address(0)) return;
        uint256 value = _value(id).value;
        if (value < 4) return;
        _tryCancel(o.owner, id, bound(seed >> 8, 1, value / 2), false);
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 3 days));
    }

    function _probeOrder(uint256 id) internal {
        Order memory o = OrderBook.getOrder(_p(), id);
        if (o.owner == address(0)) return;
        OrderValue memory v = _value(id);
        uint256 owed = v.fixedOutput + v.yieldOutput;
        uint256 snap = vm.snapshotState();
        if (owed != 0) {
            uint256 before = _token(!o.inputIsToken0).balanceOf(o.owner);
            (bool collected, uint256 paid,) = _tryCollect(o.owner, id);
            assertTrue(collected, "a collect with output owed was refused");
            assertEq(paid, owed, "a collect paid other than the output owed");
            assertEq(_token(!o.inputIsToken0).balanceOf(o.owner) - before, owed, "a collect moved other than it paid");
            vm.revertToState(snap);
        }
        Holding memory start = _holding(o.owner, o.inputIsToken0);
        (bool ok, uint256 cancelled,) = _tryCancel(o.owner, id, 0, false);
        assertTrue(ok, "a whole cancel was refused");
        Holding memory held = _holding(o.owner, o.inputIsToken0);
        _assertProbedCancel(o, v, owed, cancelled, start, held);
        vm.revertToStateAndDelete(snap);
    }

    function _assertProbedCancel(
        Order memory o,
        OrderValue memory v,
        uint256 owed,
        uint256 cancelled,
        Holding memory start,
        Holding memory held
    ) internal pure {
        assertEq(
            _balance(held, !o.inputIsToken0) - _balance(start, !o.inputIsToken0), owed, "a cancel settled other output"
        );
        assertEq(
            _balance(held, o.inputIsToken0) - _balance(start, o.inputIsToken0),
            cancelled,
            "a cancel moved other than it paid"
        );
        if (!o.isLent) {
            assertEq(cancelled, v.value, "a simple order's cancel paid other than every resting token");
            assertEq(v.value, v.principal, "a simple order's value is not its principal");
        } else if (cancelled != 0) {
            assertEq(cancelled, v.value, "a lent order's cash cancel paid other than its value");
        } else {
            assertEq(held.supplyShares - start.supplyShares, v.shares, "a lent order's shares did not move whole");
            assertGe(held.supplyValue - start.supplyValue + 2, v.value, "the shares are worth less than the order");
        }
    }

    function _probeEveryExit() internal {
        pair.updateState();
        for (uint256 i; i < ids.length; ++i) {
            _probeOrder(ids[i]);
        }
        for (uint256 i; i < cells.length; ++i) {
            (uint256 preview0, uint256 preview1) = _p().previewLiquidityClose(cells[i].owner, cells[i].tick, 1e18);
            if (preview0 + preview1 == 0) continue;
            uint256 snap = vm.snapshotState();
            (bool ok, uint256 paid0, uint256 paid1) = _tryClose(cells[i].owner, cells[i].tick, 1e18);
            assertTrue(ok, "a close was refused");
            assertGe(paid0, preview0, "a close paid less token0 than its preview");
            assertGe(paid1, preview1, "a close paid less token1 than its preview");
            vm.revertToStateAndDelete(snap);
        }
        _check("invariant");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersInvariantDefaultCurve is HumanSpecOrdersInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: MAKER_FEE, decimals0: 18, decimals1: 18 });
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_everyOrderExits_simpleInCash_lentInCashOrShares_andThePoolIsNeverShort() public {
        _probeEveryExit();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersInvariantFinestFlattest is HumanSpecOrdersInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 17, curve: 0, fee: STATIC_FEE, decimals0: 6, decimals1: 18 });
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_everyOrderExits_simpleInCash_lentInCashOrShares_andThePoolIsNeverShort() public {
        _probeEveryExit();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersInvariantMostConcentrated is HumanSpecOrdersInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 500, curve: 9, fee: UTILIZATION_FEE, decimals0: 18, decimals1: 6 });
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_everyOrderExits_simpleInCash_lentInCashOrShares_andThePoolIsNeverShort() public {
        _probeEveryExit();
    }
}

abstract contract HumanSpecOrdersHandoffFixture is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0BB);

    uint256[] internal bobOrders;
    int24[] internal bobTicks;

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _view() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _view();
    }

    function _liquidationTick(int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        tick_ = _view()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _view().getInterestMultiplier0(), _view().previewYieldAccumulator(true), true
            ) + _view().getTickBuffer() + margin;
    }

    function _aliceReserve500_lend500_bobLentOrder500_borrowed800() internal {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        token0.mint(theLender, 500e18);
        vm.startPrank(theLender);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 500e18, address(0));
        vm.stopPrank();
        uint256 left = 500e18;
        for (int24 k = 2; k <= 40 && left != 0; ++k) {
            int24 tick = _spotTick() - k;
            (uint256 onTick, uint256 inRange) = _view().getAvailableLentOrder(tick, true);
            uint256 amount = FixedPointMathLib.min(left, FixedPointMathLib.min(onTick, inRange));
            if (amount < 1e18) continue;
            bobOrders.push(_place(bob, true, uint128(amount), tick, true));
            bobTicks.push(tick);
            left -= amount;
        }
        assertEq(left, 0, "arrangement: Bob's 500 rest as lent orders");
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        pair.burn(lpBalance / 2, lp);
        for (uint256 j; j < 400 && pair.ledger0().totalBorrowed < 800e18; ++j) {
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _view().getAvailableBorrow(_liquidationTick(margin), true);
            uint256 amount =
                FixedPointMathLib.min(800e18 - pair.ledger0().totalBorrowed, FixedPointMathLib.min(onTick, inRange));
            if (amount < 1e16) continue;
            _tryBorrowToken0(uint128(amount), margin);
        }
        assertEq(pair.ledger0().totalBorrowed, 800e18, "arrangement: the borrower borrowed 800");
        assertEq(pair.ledger0().supplyBalance, 500e18, "arrangement: the lender lent 500");
        assertEq(pair.ledger0().lentOrderTotal, 500e18, "arrangement: Bob's lent orders hold 500");
        assertApproxEqAbs(pair.ledger0().pricingReserve, 500e18, 1e18, "arrangement: Alice's reserve is 500");
        _check("arrangement");
    }

    function _bobCancelsByHand() internal returns (uint256 paid_) {
        for (uint256 i; i < bobOrders.length; ++i) {
            bytes memory batch = OrderBook.batchOf(address(pair), bobOrders[i]);
            vm.prank(bob);
            try pair.cancelOrder(bobOrders[i], 0, true, address(0), batch) returns (uint256 paid, bytes memory kept) {
                OrderBook.keep(OrderBook.BOOK, address(pair), kept);
                paid_ += paid;
            } catch { }
        }
        _check("after Bob's hand cancel");
    }

    function _takerFillsBobsTicks() internal returns (uint256 filled_) {
        token1.mint(taker, 1_000_000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        for (uint256 i; i < bobTicks.length; ++i) {
            try pair.fillTick(
                FillTickParams({
                    isToken0Out: true, tick: bobTicks[i], amountIn: 1_000_000e18, amountOut: 0, to: taker
                })
            ) { }
                catch { }
        }
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (d.isLent && d.inputIsToken0) filled_ += d.filledInput;
        }
        _check("after the tick fills");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersHandoffTest is HumanSpecOrdersHandoffFixture {
    struct Row {
        uint16 borrowLimit;
        uint16 lendBorrow;
        uint32 lendFactor;
    }

    function test_handoffExample_bobCancels500InCash_andTheLenderCouldUnlendTheSame500() public {
        _aliceReserve500_lend500_bobLentOrder500_borrowed800();
        uint256 theLenderMax = _view().getMaxUnlendAssets(theLender, true);
        uint256 snap = vm.snapshotState();
        assertEq(_bobCancelsByHand(), 500e18, "Bob's hand cancel pays his 500 in cash");
        console2.log(
            "HS|handoff|the lender's max unlend after Bob's cancel", _view().getMaxUnlendAssets(theLender, true)
        );
        vm.revertToStateAndDelete(snap);
        console2.log("HS|handoff|the lender's max unlend before any exit", theLenderMax);
        assertApproxEqAbs(theLenderMax, 500e18, 1e18, "the same rule lets the lender take his 500 instead");
    }

    function test_handoffExample_aTickFillTakesFromALentOrderWhatItsHandCancelPays() public {
        _aliceReserve500_lend500_bobLentOrder500_borrowed800();
        uint256 snap = vm.snapshotState();
        uint256 byHand = _bobCancelsByHand();
        vm.revertToStateAndDelete(snap);
        uint256 filled = _takerFillsBobsTicks();
        console2.log("HS|handoff-lent-fill|hand cancel pays", byHand);
        console2.log("HS|handoff-lent-fill|tick fills take", filled);
        assertEq(byHand, 500e18, "arrangement: the hand cancel pays Bob's 500");
        assertEq(filled, byHand, "a fill takes from a lent order what its hand cancel pays");
    }

    function _row(uint256 r) internal pure returns (Row memory row_) {
        if (r == 0) return Row({ borrowLimit: 8500, lendBorrow: 9000, lendFactor: 10_000 });
        if (r == 1) return Row({ borrowLimit: 8500, lendBorrow: 10_000, lendFactor: 10_000 });
        if (r == 2) return Row({ borrowLimit: 8500, lendBorrow: 0, lendFactor: 10_000 });
        if (r == 3) return Row({ borrowLimit: 9500, lendBorrow: 5000, lendFactor: 10_000 });
        if (r == 4) return Row({ borrowLimit: 9999, lendBorrow: 10_000, lendFactor: 1_000_000 });
        if (r == 5) return Row({ borrowLimit: 8500, lendBorrow: 9000, lendFactor: 20_000 });
        if (r == 6) return Row({ borrowLimit: 8500, lendBorrow: 9000, lendFactor: 0 });
        row_ = Row({ borrowLimit: 0, lendBorrow: 0, lendFactor: 0 });
    }

    function _apply(Row memory row) internal {
        factory.setBorrowLimitBps(row.borrowLimit, _pairs());
        factory.setLendBorrowBps(row.lendBorrow, _pairs());
        PairToken[] memory side = new PairToken[](1);
        side[0] = PairToken({ pair: _view(), isToken0: true });
        factory.setLendFactor(row.lendFactor, side);
    }

    function test_settings_handoffExample_fillTakesWhatTheHandCancelPays_asTheUnlendAllows_whenTheRatiosChangeUnderIt()
        public
    {
        _aliceReserve500_lend500_bobLentOrder500_borrowed800();
        uint256 snap = vm.snapshotState();
        uint256 everything;
        uint256 nothing;
        for (uint256 r; r < 8; ++r) {
            Row memory row = _row(r);
            _apply(row);
            pair.updateState();
            uint256 cap = _view().getSideCap(true);
            uint256 theLenderMax = _view().getMaxUnlendAssets(theLender, true);
            uint256 inner = vm.snapshotState();
            uint256 byHand = _bobCancelsByHand();
            vm.revertToStateAndDelete(inner);
            uint256 filled = _takerFillsBobsTicks();
            console2.log(
                "HS|handoff-ratios|reserve ratio|lend ratio|lend factor",
                row.borrowLimit,
                row.lendBorrow,
                row.lendFactor
            );
            console2.log("HS|handoff-ratios|borrowable|the lender could unlend", cap, theLenderMax);
            console2.log("HS|handoff-ratios|Bob's hand cancel pays|the tick fills take", byHand, filled);
            assertLe(filled, 500e18, "a fill never takes above Bob's lent orders");
            assertLe(byHand, 500e18, "a hand cancel never pays above Bob's lent orders");
            if (theLenderMax >= 500e18) {
                assertEq(byHand, 500e18, "Bob's cancel pays cash where the lender could unlend 500");
            }
            if (theLenderMax == 0) {
                assertEq(byHand, 0, "Bob's cancel pays no cash where the lender could unlend nothing");
            }
            assertEq(filled, byHand, "a fill takes from Bob's lent orders what his hand cancel pays");
            if (filled == 500e18) ++everything;
            if (filled == 0) ++nothing;
            vm.revertToState(snap);
        }
        vm.deleteStateSnapshot(snap);
        assertEq(everything, 4, "the three exits take Bob's whole 500 at the four ratio rows that leave the side room");
        assertEq(nothing, 4, "and nothing at the four rows that leave the side above its borrowable");
    }

    function test_settings_handoffExample_aTickFillTakesFromALentOrderWhatItsHandCancelPays_onceTheLendRatioIsCutToZero()
        public
    {
        _aliceReserve500_lend500_bobLentOrder500_borrowed800();
        factory.setLendBorrowBps(0, _pairs());
        pair.updateState();
        uint256 theLenderMax = _view().getMaxUnlendAssets(theLender, true);
        uint256 snap = vm.snapshotState();
        uint256 byHand = _bobCancelsByHand();
        vm.revertToStateAndDelete(snap);
        uint256 filled = _takerFillsBobsTicks();
        console2.log("HS|handoff-lend-ratio-zero|borrowable", _view().getSideCap(true));
        console2.log("HS|handoff-lend-ratio-zero|borrowed", uint256(pair.ledger0().totalBorrowed));
        console2.log("HS|handoff-lend-ratio-zero|the lender could unlend", theLenderMax);
        console2.log("HS|handoff-lend-ratio-zero|Bob's hand cancel pays", byHand);
        console2.log("HS|handoff-lend-ratio-zero|the tick fills take", filled);
        assertEq(theLenderMax, 0, "arrangement: a lender can unlend nothing");
        assertEq(byHand, 0, "arrangement: the hand cancel pays no cash");
        assertEq(filled, byHand, "a fill takes from a lent order what its hand cancel pays");
    }
}

abstract contract HumanSpecOrdersSettingsFixture is HumanSpecOrdersFixture {
    using FixedPointMathLib for uint256;

    uint8 internal constant SIMPLE = 0;
    uint8 internal constant LENT = 1;
    uint8 internal constant LIQUIDITY = 2;
    uint24 internal constant WIDEST_FEE = 399_999;
    uint24 internal constant WHOLE = 1_000_000;
    uint256 internal constant FEE_ROWS = 5;
    uint256 internal constant SHARE_ROWS = 5;
    uint256 internal constant RATIO_ROWS = 7;
    uint256 internal constant CAP_ROWS = 6;
    uint256 internal constant INTEREST_ROWS = 5;
    uint256 internal constant MIN_ROWS = 5;
    uint256 internal constant FACTOR_ROWS = 5;

    struct FeeRow {
        uint24 lp;
        uint24 protocol;
    }

    struct ShareRow {
        uint24 lent;
        uint24 nonLent;
    }

    struct RatioRow {
        uint16 borrowLimit;
        uint16 lendBorrow;
        uint32 lendFactor;
    }

    struct CapRow {
        uint32 factor;
        uint32 perTick;
        uint32 perRange;
        uint16 rangeSize;
    }

    struct Resting {
        bool ok;
        uint8 kind;
        uint256 id;
        uint128 rested;
        int24 tick;
    }

    struct Take {
        bool ok;
        bytes4 err;
        uint256 filledInput;
        uint256 makerOutput;
        uint256 makerFee;
        uint256 owed;
        uint256 lpKept;
        uint256 paid;
    }

    function _rowCase(uint256 curve, uint256 row) internal returns (Case memory c_) {
        c_ = _case(curve % CURVES + CURVES * (((curve >> 1) + row) % 2));
    }

    function _mix(uint256 seed) internal pure returns (uint256 mixed_) {
        mixed_ = uint256(keccak256(abi.encode(seed)));
    }

    function _edge(uint256 seed, uint256 lo, uint256 hi) internal pure returns (uint256 drawn_) {
        uint256 mode = seed % 4;
        if (mode == 0) return lo;
        if (mode == 1) return hi;
        drawn_ = bound(seed >> 2, lo, hi);
    }

    function _tokens() internal view returns (PairToken[] memory both_) {
        both_ = new PairToken[](2);
        both_[0] = PairToken({ pair: _p(), isToken0: true });
        both_[1] = PairToken({ pair: _p(), isToken0: false });
    }

    function _oneToken(bool isToken0) internal view returns (PairToken[] memory one_) {
        one_ = new PairToken[](1);
        one_[0] = PairToken({ pair: _p(), isToken0: isToken0 });
    }

    function _setShares(ShareRow memory sh) internal {
        factory.setMakerFees(sh.lent, sh.nonLent, _pairList());
        (uint24 lent, uint24 nonLent) = _p().getMakerFeesPips();
        assertEq(lent, sh.lent, "arrangement: the lent maker share is set");
        assertEq(nonLent, sh.nonLent, "arrangement: the non-lent maker share is set");
    }

    function _feeFloors() internal view returns (uint24 dynamicFloor_, uint24 room_) {
        (uint24 utilization,) = _p().getUtilizationFee();
        (uint24 outFee, uint64 gamma) = _p().getDynamicFeeParams();
        dynamicFloor_ = gamma == 0 ? FactoryConstants.MIN_LP_SWAP_FEE_PIPS : outFee;
        room_ = WIDEST_FEE - utilization;
    }

    function _setSwapFees(FeeRow memory fee) internal {
        IUniPoolPair[] memory list = _pairList();
        (uint24 lpNow,, uint24 burn) = _p().getFeesPips();
        (uint24 outFee, uint64 gamma) = _p().getDynamicFeeParams();
        factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, list);
        factory.setFees(lpNow, 0, burn, 0, 0, 0, 0, list);
        if (gamma != 0 && outFee < fee.lp) factory.setDynamicFee(fee.lp, gamma, list);
        factory.setFees(fee.lp, fee.protocol, burn, 0, 0, 0, 0, list);
        (uint24 lp, uint24 protocol,) = _p().getFeesPips();
        assertEq(lp, fee.lp, "arrangement: the LP swap fee is set");
        assertEq(protocol, fee.protocol, "arrangement: the protocol swap fee is set");
    }

    function _setRatios(RatioRow memory row) internal {
        factory.setBorrowLimitBps(row.borrowLimit, _pairList());
        factory.setLendBorrowBps(row.lendBorrow, _pairList());
        factory.setLendFactor(row.lendFactor, _tokens());
        assertEq(_p().getBorrowLimitBps(), row.borrowLimit, "arrangement: the reserve ratio is set");
        assertEq(_p().getLendBorrowBps(), row.lendBorrow, "arrangement: the lend ratio is set");
        assertEq(_p().getLendFactor(true), row.lendFactor, "arrangement: the lend factor is set");
    }

    function _setCaps(CapRow memory row) internal {
        factory.setLentOrderFactor(row.factor, _pairList());
        factory.setMaxBorrowPerTickAndRange(row.perTick, row.perRange, _pairList());
        factory.setTickRangeSize(row.rangeSize, _pairList());
        (uint64 lnBase,,, uint16 rangeSize) = _p().getTickGrid();
        assertEq(rangeSize, row.rangeSize, "arrangement: the tick range size is set");
        assertEq(_p().getLentOrderFactor(), row.factor, "arrangement: the lent order factor is set");
        grid = TickMath._buildGrid(lnBase, rangeSize);
    }

    function _minFloor(bool isToken0) internal view returns (uint128 floor_) {
        (,,,, uint64 precision0, uint64 precision1) = _p().getCurveParams();
        uint256 byValue = FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR / (isToken0 ? precision0 : precision1);
        floor_ = uint128(FixedPointMathLib.max(byValue, FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS));
    }

    function _setMin(bool isToken0, uint128 min) internal {
        factory.setMinTokenAmount(isToken0, min, _pairList());
        assertEq(_minOf(isToken0), min, "arrangement: the minimum order is set");
    }

    function _feeRow(uint256 r) internal view returns (FeeRow memory row_) {
        (uint24 dynamicFloor, uint24 room) = _feeFloors();
        if (r == 0) return FeeRow({ lp: FactoryConstants.MIN_LP_SWAP_FEE_PIPS, protocol: 0 });
        if (r == 1) {
            return
                FeeRow({ lp: DefaultPairConfig.LP_SWAP_FEE_PIPS, protocol: DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS });
        }
        if (r == 2) return FeeRow({ lp: room, protocol: 0 });
        if (r == 3) return FeeRow({ lp: FactoryConstants.MIN_LP_SWAP_FEE_PIPS, protocol: room - dynamicFloor });
        row_ = FeeRow({ lp: 10_000, protocol: 100_000 });
    }

    function _seededFee(uint256 seed) internal view returns (FeeRow memory row_) {
        (uint24 dynamicFloor, uint24 room) = _feeFloors();
        row_.protocol = uint24(_edge(seed, 0, room - dynamicFloor));
        row_.lp = uint24(_edge(seed >> 40, FactoryConstants.MIN_LP_SWAP_FEE_PIPS, room - row_.protocol));
    }

    function _shareRow(uint256 r) internal pure returns (ShareRow memory row_) {
        if (r == 0) return ShareRow({ lent: 0, nonLent: 0 });
        if (r == 1) return ShareRow({ lent: WHOLE, nonLent: WHOLE });
        if (r == 2) return ShareRow({ lent: 100_000, nonLent: 900_000 });
        if (r == 3) return ShareRow({ lent: 900_000, nonLent: 100_000 });
        row_ = ShareRow({ lent: 300_000, nonLent: 500_000 });
    }

    function _ratioRow(uint256 r) internal pure returns (RatioRow memory row_) {
        if (r == 0) return RatioRow({ borrowLimit: 0, lendBorrow: 0, lendFactor: 0 });
        if (r == 1) {
            return RatioRow({
                borrowLimit: DefaultPairConfig.BORROW_LIMIT_BPS,
                lendBorrow: DefaultPairConfig.LEND_BORROW_BPS,
                lendFactor: DefaultPairConfig.LEND_FACTOR_BPS
            });
        }
        if (r == 2) {
            return RatioRow({ borrowLimit: 9999, lendBorrow: 10_000, lendFactor: PairConstants.MAX_LEND_FACTOR_BPS });
        }
        if (r == 3) return RatioRow({ borrowLimit: 9500, lendBorrow: 5000, lendFactor: 10_000 });
        if (r == 4) return RatioRow({ borrowLimit: 0, lendBorrow: 10_000, lendFactor: 25_000 });
        if (r == 5) return RatioRow({ borrowLimit: 9999, lendBorrow: 0, lendFactor: 10_000 });
        row_ = RatioRow({ borrowLimit: 5000, lendBorrow: 9500, lendFactor: 5000 });
    }

    function _seededRatios(uint256 seed) internal pure returns (RatioRow memory row_) {
        row_.borrowLimit = uint16(_edge(seed, 0, 9999));
        row_.lendBorrow = uint16(_edge(seed >> 24, 0, 10_000));
        row_.lendFactor = uint32(_edge(seed >> 48, 0, PairConstants.MAX_LEND_FACTOR_BPS));
    }

    function _capRow(uint256 r) internal pure returns (CapRow memory row_) {
        if (r == 0) return CapRow({ factor: 0, perTick: 200_000, perRange: 100_000, rangeSize: 10 });
        if (r == 1) {
            return CapRow({
                factor: FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS,
                perTick: DefaultPairConfig.MAX_BORROW_PER_TICK_BPS,
                perRange: DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS,
                rangeSize: DefaultPairConfig.TICK_RANGE_SIZE
            });
        }
        if (r == 2) {
            return CapRow({
                factor: FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS,
                perTick: FactoryConstants.MAX_BORROW_PER_TICK_BPS,
                perRange: FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS,
                rangeSize: TickMath.MAX_RANGE_SIZE
            });
        }
        if (r == 3) {
            return CapRow({
                factor: FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS,
                perTick: FactoryConstants.MAX_BORROW_PER_TICK_BPS,
                perRange: FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS,
                rangeSize: 1
            });
        }
        if (r == 4) return CapRow({ factor: 10_000, perTick: 0, perRange: 0, rangeSize: 10 });
        row_ = CapRow({ factor: 5000, perTick: 5000, perRange: 50_000, rangeSize: 10 });
    }

    function _seededCaps(uint256 seed) internal pure returns (CapRow memory row_) {
        row_.factor = uint32(_edge(seed, 0, FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS));
        row_.perTick = uint32(_edge(seed >> 32, 0, FactoryConstants.MAX_BORROW_PER_TICK_BPS));
        row_.perRange = uint32(_edge(seed >> 64, 0, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS));
        row_.rangeSize = uint16(_edge(seed >> 96, 1, TickMath.MAX_RANGE_SIZE));
    }

    function _interestRow(uint256 r) internal pure returns (InterestParams memory p_) {
        if (r == 0) {
            return InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 1,
                interestRateBaseBps: 0,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            });
        }
        if (r == 1) {
            return InterestParams({
                protocolInterestFeePips: DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS,
                optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
                interestRateBaseBps: DefaultPairConfig.INTEREST_RATE_BASE_BPS,
                interestRateOptimalBps: DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
                interestRateAddBps: DefaultPairConfig.INTEREST_RATE_ADD_BPS
            });
        }
        if (r == 2) {
            return InterestParams({
                protocolInterestFeePips: FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS,
                optimalPointBps: 9999,
                interestRateBaseBps: FactoryConstants.MAX_INTEREST_RATE_BPS,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            });
        }
        if (r == 3) {
            return InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 5000,
                interestRateBaseBps: 0,
                interestRateOptimalBps: FactoryConstants.MAX_INTEREST_RATE_BPS,
                interestRateAddBps: 0
            });
        }
        p_ = InterestParams({
            protocolInterestFeePips: 450_000,
            optimalPointBps: 100,
            interestRateBaseBps: 20_000,
            interestRateOptimalBps: 0,
            interestRateAddBps: 80_000
        });
    }

    function _seededInterest(uint256 seed) internal pure returns (InterestParams memory p_) {
        p_.protocolInterestFeePips = uint24(_edge(seed, 0, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS));
        p_.optimalPointBps = uint16(_edge(seed >> 32, 1, 9999));
        p_.interestRateBaseBps = uint32(_edge(seed >> 64, 0, FactoryConstants.MAX_INTEREST_RATE_BPS));
        p_.interestRateOptimalBps =
            uint32(_edge(seed >> 96, 0, FactoryConstants.MAX_INTEREST_RATE_BPS - p_.interestRateBaseBps));
        p_.interestRateAddBps = uint32(
            _edge(
                seed >> 128,
                0,
                FactoryConstants.MAX_INTEREST_RATE_BPS - p_.interestRateBaseBps - p_.interestRateOptimalBps
            )
        );
    }

    function _minRow(uint256 r, bool isToken0, uint256 amount) internal view returns (uint128 min_) {
        if (r == 0) return _minFloor(isToken0);
        if (r == 1) return _minOf(isToken0);
        if (r == 2) return uint128(amount / 4);
        if (r == 3) return uint128(2 * amount);
        min_ = type(uint128).max;
    }

    function _rest(Case memory c, uint8 kind) internal returns (Resting memory r_) {
        r_.kind = kind;
        r_.tick = _restTick(c.inputIsToken0, c.away);
        if (kind == LIQUIDITY) {
            r_.ok = _deposit(bob, c.inputIsToken0, c.amount, r_.tick);
            r_.rested = c.amount;
        } else {
            (r_.ok, r_.id, r_.rested) = _placeStrict(bob, c.inputIsToken0, c.amount, r_.tick, kind == LENT);
        }
    }

    function _owed(Case memory c, Resting memory r) internal view returns (uint256 owed_) {
        if (r.kind == LIQUIDITY) {
            (, owed_) = _legs(bob, r.tick, c.inputIsToken0);
        } else {
            OrderValue memory v = _value(r.id);
            owed_ = v.fixedOutput + v.yieldOutput;
        }
    }

    function _fillStrict(bool isToken0Out, int24 tick, uint128 amountIn)
        internal
        returns (bool ok_, bytes4 err_, Fill memory dead_, Fill memory lent_)
    {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(arb, amountIn);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: arb })
        ) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
        (dead_, lent_) = _fills(vm.getRecordedLogs(), isToken0Out);
    }

    function _fillPicked(bool isToken0Out, int24 tick, uint128 amountIn, bool lent)
        internal
        returns (bool ok_, bytes4 err_, Fill memory f_)
    {
        Fill memory dead;
        Fill memory lentFill;
        (ok_, err_, dead, lentFill) = _fillStrict(isToken0Out, tick, amountIn);
        f_ = lent ? lentFill : dead;
    }

    function _take(Case memory c, Resting memory r, uint128 amountIn) internal returns (Take memory t_) {
        bool side = c.inputIsToken0;
        uint256 reserveBefore = _reserveOf(!side);
        uint256 heldBefore = _token(!side).balanceOf(arb);
        Fill memory dead;
        Fill memory lent;
        (t_.ok, t_.err, dead, lent) = _fillStrict(side, r.tick, amountIn);
        Fill memory f = r.kind == LENT ? lent : dead;
        (t_.filledInput, t_.makerOutput, t_.makerFee) = (f.filledInput, f.makerOutput, f.makerFee);
        uint256 reserveAfter = _reserveOf(!side);
        t_.lpKept = reserveAfter > reserveBefore ? reserveAfter - reserveBefore : 0;
        t_.paid = heldBefore + amountIn - _token(!side).balanceOf(arb);
        t_.owed = _owed(c, r);
    }

    function _assertTake(Case memory c, Resting memory r, Take memory t, uint24 share) internal view {
        if (t.filledInput == 0) return;
        assertEq(
            t.makerOutput,
            _atTickPrice(c.inputIsToken0, t.filledInput, r.tick),
            string.concat(c.name, ": the maker is credited the tick price of what was taken")
        );
        assertLe(t.owed, t.makerOutput + t.makerFee, string.concat(c.name, ": the maker is owed the fill, no more"));
        assertGe(
            t.owed + 2,
            t.makerOutput + t.makerFee,
            string.concat(c.name, ": the maker is owed the tick price plus the fee part")
        );
        if (share == 0) {
            assertEq(t.makerFee, 0, string.concat(c.name, ": a zero share pays the tick price and nothing on top"));
        }
    }

    function _assertShareOfTheBaseFee(Case memory c, Take memory t, Take memory full, Take memory none, uint24 share)
        internal
        pure
    {
        assertEq(
            t.filledInput, none.filledInput, string.concat(c.name, ": the maker share does not change what is taken")
        );
        assertEq(t.paid, none.paid, string.concat(c.name, ": the maker share does not change what the taker pays"));
        assertApproxEqAbs(
            t.makerFee,
            full.makerFee * share / PIPS,
            1,
            string.concat(c.name, ": the fee part is the maker's share of the whole base fee")
        );
        if (none.lpKept == 0) return;
        assertApproxEqAbs(
            t.lpKept + t.makerFee,
            none.lpKept,
            2,
            string.concat(c.name, ": what the maker is paid on top is what the LPs give up")
        );
        assertLe(
            full.makerFee, none.lpKept, string.concat(c.name, ": the whole base fee is within what the taker paid LPs")
        );
    }

    function _assertCollectPays(Case memory c, Resting memory r, uint256 owed) internal {
        if (r.kind == LIQUIDITY || owed == 0) return;
        uint256 before = _token(!c.inputIsToken0).balanceOf(bob);
        (bool ok, uint256 paid,) = _tryCollect(bob, r.id);
        assertTrue(ok, string.concat(c.name, ": the collect of a filled order is never refused"));
        assertEq(paid, owed, string.concat(c.name, ": the collect pays the tick price and the fee part"));
        assertEq(_token(!c.inputIsToken0).balanceOf(bob) - before, owed, string.concat(c.name, ": in the output token"));
    }

    function _referenceTakes(Case memory c, Resting memory r, uint128 budget)
        internal
        returns (Take memory full_, Take memory none_, uint256 snap_)
    {
        snap_ = vm.snapshotState();
        _setShares(ShareRow({ lent: WHOLE, nonLent: WHOLE }));
        full_ = _take(c, r, budget);
        vm.revertToState(snap_);
        _setShares(ShareRow({ lent: 0, nonLent: 0 }));
        none_ = _take(c, r, budget);
        vm.revertToState(snap_);
    }

    function _fillAtEveryShare(Case memory c, uint8 kind, FeeRow memory fee)
        internal
        returns (uint256 wholeFee_, uint256 output_)
    {
        Resting memory r = _rest(c, kind);
        if (!r.ok) {
            assertEq(kind, LENT, string.concat(c.name, ": arrangement, only a lent order can be refused its place"));
            return (0, 0);
        }
        _setSwapFees(fee);
        uint128 budget = _budget(c.inputIsToken0, r.rested, r.tick);
        (Take memory full, Take memory none, uint256 snap) = _referenceTakes(c, r, budget);
        for (uint256 i; i < SHARE_ROWS; ++i) {
            _assertFillAtAShare(c, r, budget, full, none, _shareRow(i));
            vm.revertToState(snap);
        }
        vm.deleteStateSnapshot(snap);
        _note("fee-share", c, "lp|protocol|output", fee.lp, fee.protocol, full.makerOutput);
        _note("fee-share", c, "wholeFee|lpKeptAtNoShare|lpKeptAtWholeShare", full.makerFee, none.lpKept, full.lpKept);
        (wholeFee_, output_) = (full.makerFee, full.makerOutput);
    }

    function _assertFillAtAShare(
        Case memory c,
        Resting memory r,
        uint128 budget,
        Take memory full,
        Take memory none,
        ShareRow memory sh
    ) internal {
        _setShares(sh);
        Take memory t = _take(c, r, budget);
        uint24 share = r.kind == LENT ? sh.lent : sh.nonLent;
        assertTrue(t.ok || r.kind == LENT, string.concat(c.name, ": the fill lands at every fee and share"));
        if (r.kind != LENT) {
            assertEq(t.filledInput, r.rested, string.concat(c.name, ": the fill takes the whole order"));
        }
        _assertTake(c, r, t, share);
        _assertShareOfTheBaseFee(c, t, full, none, share);
        _check(string.concat(c.name, ": after the fill"));
        _assertCollectPays(c, r, t.owed);
        _check(string.concat(c.name, ": after the collect"));
    }

    function _seededFill(uint256 seed) internal returns (bool measured_) {
        Case memory c = _seededCase(seed);
        uint8 kind = uint8((seed >> 120) % 3);
        Resting memory r = _rest(c, kind);
        if (!r.ok) return false;
        _setSwapFees(_seededFee(seed >> 8));
        ShareRow memory sh =
            ShareRow({ lent: uint24(_edge(seed >> 124, 0, WHOLE)), nonLent: uint24(_edge(seed >> 150, 0, WHOLE)) });
        uint256 whole = _budget(c.inputIsToken0, r.rested, r.tick);
        uint128 budget = (seed >> 176) % 3 == 0 ? uint128(whole * bound(seed >> 180, 3, 60) / 100) : uint128(whole);
        Take memory full;
        Take memory none;
        {
            uint256 snap;
            (full, none, snap) = _referenceTakes(c, r, budget);
            vm.deleteStateSnapshot(snap);
        }
        _setShares(sh);
        Take memory t = _take(c, r, budget);
        uint24 share = kind == LENT ? sh.lent : sh.nonLent;
        if (!t.ok) {
            assertEq(
                t.err,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                string.concat(c.name, ": a fill is refused only when it would take nothing")
            );
            return false;
        }
        if (kind != LENT && budget == whole) {
            assertEq(t.filledInput, r.rested, string.concat(c.name, ": the fill takes the whole order"));
        }
        _assertTake(c, r, t, share);
        _assertShareOfTheBaseFee(c, t, full, none, share);
        _check(string.concat(c.name, ": after the fill"));
        _assertCollectPays(c, r, t.owed);
        _check(string.concat(c.name, ": after the collect"));
        measured_ = t.filledInput != 0;
    }

    function _makerFeeIgnoresTheDynamicParts(Case memory c, uint8 kind) internal returns (bool dearer_) {
        Resting memory r = _rest(c, kind);
        if (!r.ok) return false;
        IUniPoolPair[] memory list = _pairList();
        _setShares(ShareRow({ lent: WHOLE, nonLent: WHOLE }));
        uint128 budget = _budget(c.inputIsToken0, r.rested, r.tick);
        factory.setUtilizationFee(0, 10_000, list);
        uint256 snap = vm.snapshotState();
        factory.setDynamicFee(0, 0, list);
        Take memory flat = _take(c, r, budget);
        vm.revertToStateAndDelete(snap);
        factory.setDynamicFee(100_000, 23e14, list);
        factory.setUtilizationFee(40_000, 10_000, list);
        Take memory dear = _take(c, r, budget);
        if (flat.filledInput == 0) return false;
        assertEq(dear.filledInput, flat.filledInput, string.concat(c.name, ": the same order is taken"));
        assertEq(dear.makerOutput, flat.makerOutput, string.concat(c.name, ": at the same tick price"));
        assertEq(dear.makerFee, flat.makerFee, string.concat(c.name, ": the maker's part is on the base fee only"));
        assertGe(dear.paid, flat.paid, string.concat(c.name, ": the taker pays the dynamic parts"));
        if (flat.lpKept != 0) {
            assertGe(dear.lpKept, flat.lpKept, string.concat(c.name, ": and the LPs keep them"));
        }
        _check(string.concat(c.name, ": after the fill"));
        dearer_ = dear.paid > flat.paid;
        _note("fee-base-only", c, "makerFee|paidFlat|paidDynamic", flat.makerFee, flat.paid, dear.paid);
    }

    function _orderUnderARaisedMinimum(Case memory c, bool lent, uint256 row)
        internal
        returns (bool placed_, bool sliceRefused_)
    {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        (bool ok, uint256 id, uint128 rested) = _placeStrict(bob, side, c.amount, tick, lent);
        if (!ok) {
            assertTrue(lent, string.concat(c.name, ": arrangement, a simple order always rests"));
            return (false, false);
        }
        uint128 min = _minRow(row, side, rested);
        _setMin(side, min);
        assertGe(_value(id).value + 1, rested, string.concat(c.name, ": the order still holds every token it rested"));
        uint256 taken;
        (sliceRefused_, taken) = _assertExitsAndFillsUnderTheMinimum(c, id, tick, lent, rested, min);
        _note(lent ? "minimum-lent" : "minimum-simple", c, "min|rested|wholeTickFillTook", min, rested, taken);
        placed_ = true;
    }

    function _assertExitsAndFillsUnderTheMinimum(
        Case memory c,
        uint256 id,
        int24 tick,
        bool lent,
        uint128 rested,
        uint128 min
    ) internal returns (bool sliceRefused_, uint256 taken_) {
        OrderValue memory v = _value(id);
        uint256 snap = vm.snapshotState();
        {
            (bool whole, uint256 paid,) = _tryCancel(bob, id, 0, false);
            assertTrue(whole, string.concat(c.name, ": the whole cancel is never refused, whatever the minimum"));
            if (!lent || paid != 0) {
                assertEq(paid, v.value, string.concat(c.name, ": the whole cancel pays every resting token"));
            }
        }
        _check(string.concat(c.name, ": after the whole cancel"));
        vm.revertToState(snap);
        sliceRefused_ = _assertSliceLeavesTheMinimum(c, id, v, min);
        vm.revertToState(snap);
        _assertPartialFillLeavesTheMinimum(c, id, tick, lent, min);
        vm.revertToStateAndDelete(snap);
        taken_ = _assertWholeFillIgnoresTheMinimum(c, id, tick, lent, rested);
    }

    function _assertSliceLeavesTheMinimum(Case memory c, uint256 id, OrderValue memory v, uint128 min)
        internal
        returns (bool refused_)
    {
        uint256 ask = v.value / 3;
        uint256 slack = 3 + (v.shares == 0 ? 0 : 2 * (v.value / v.shares + 1));
        (bool ok,, bytes4 err) = _tryCancel(bob, id, ask, false);
        if (v.value - ask >= uint256(min) + slack) {
            assertTrue(ok, string.concat(c.name, ": a partial cancel that leaves the minimum is accepted"));
        }
        if (v.value - ask + slack < min) {
            assertFalse(ok, string.concat(c.name, ": a partial cancel that leaves less than the minimum is refused"));
            assertEq(
                err,
                IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector,
                string.concat(c.name, ": and the refusal names the minimum")
            );
            refused_ = true;
        }
        _check(string.concat(c.name, ": after the partial cancel"));
    }

    function _assertPartialFillLeavesTheMinimum(Case memory c, uint256 id, int24 tick, bool lent, uint128 min)
        internal
    {
        bool side = c.inputIsToken0;
        OrderValue memory before = _value(id);
        Fill memory f;
        {
            uint128 half = uint128(_atTickPrice(side, before.value, tick) / 2);
            bool ok;
            bytes4 err;
            (ok, err, f) = _fillPicked(side, tick, half, lent);
            if (!ok) {
                assertEq(
                    err,
                    IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                    string.concat(c.name, ": a small fill is refused only when it would take nothing")
                );
                return;
            }
        }
        assertEq(
            f.makerOutput,
            _atTickPrice(side, f.filledInput, tick),
            string.concat(c.name, ": a partial fill pays the tick price")
        );
        OrderValue memory left = _value(id);
        uint256 slack = 4 + (before.shares == 0 ? 0 : 3 * (before.value / before.shares + 1));
        if (!left.closed && left.value != 0) {
            assertGe(
                left.value + slack, min, string.concat(c.name, ": a partial fill leaves the minimum order or nothing")
            );
        }
        _check(string.concat(c.name, ": after the partial fill"));
    }

    function _assertWholeFillIgnoresTheMinimum(Case memory c, uint256 id, int24 tick, bool lent, uint128 rested)
        internal
        returns (uint256 taken_)
    {
        bool side = c.inputIsToken0;
        (,, Fill memory f) = _fillPicked(side, tick, _budget(side, rested, tick), lent);
        taken_ = f.filledInput;
        if (!lent) {
            assertEq(
                f.filledInput,
                rested,
                string.concat(c.name, ": a taker of the whole tick fills it, whatever the minimum")
            );
        }
        if (f.filledInput == 0) return 0;
        assertEq(
            f.makerOutput,
            _atTickPrice(side, f.filledInput, tick),
            string.concat(c.name, ": the whole fill pays the tick price")
        );
        OrderValue memory v = _value(id);
        uint256 owed = v.fixedOutput + v.yieldOutput;
        (bool ok, uint256 paid,) = _tryCollect(bob, id);
        assertTrue(ok, string.concat(c.name, ": the collect is never refused, whatever the minimum"));
        assertEq(paid, owed, string.concat(c.name, ": the collect pays the whole filled output"));
        _check(string.concat(c.name, ": after the whole fill"));
    }

    function _liquidityOrderUnderAProceedsMinimum(Case memory c, uint256 row) internal returns (bool rests_) {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        assertTrue(
            _deposit(bob, side, c.amount, tick), string.concat(c.name, ": arrangement, Bob's liquidity order rests")
        );
        uint256 proceeds = _atTickPrice(side, c.amount, tick);
        uint128 min = _minRow(row, !side, proceeds);
        _setMin(!side, min);
        uint256 other;
        {
            (, Fill memory f,) = _fillTickLogged(side, tick, _budget(side, c.amount, tick));
            assertEq(
                f.filledInput, c.amount, string.concat(c.name, ": the fill takes the whole leg, whatever the minimum")
            );
            assertEq(f.makerOutput, proceeds, string.concat(c.name, ": at the tick price"));
            uint256 input;
            (input, other) = _legs(bob, tick, side);
            assertEq(input, 0, string.concat(c.name, ": nothing of the sold token is left"));
            assertGe(
                other + 1, f.makerOutput + f.makerFee, string.concat(c.name, ": the position holds price plus fee")
            );
        }
        {
            FlipCell memory cell = _p().getFlipCell(tick);
            uint256 idle = side ? cell.idle1 : cell.idle0;
            uint256 resting = _p().getExecBucketDead(tick, !side).potNorm;
            rests_ = resting != 0 && idle == 0;
            if (other >= min) {
                assertTrue(rests_, string.concat(c.name, ": proceeds of at least the minimum rest for sale"));
            } else {
                assertEq(idle, other, string.concat(c.name, ": proceeds under the minimum wait aside, all of them"));
                assertEq(resting, 0, string.concat(c.name, ": and none of them is for sale"));
            }
            _note("liquidity-min", c, "min|proceeds|idle", min, other, idle);
        }
        _assertClosePaysEveryTokenReceived(c, tick, other);
    }

    function _assertClosePaysEveryTokenReceived(Case memory c, int24 tick, uint256 other) internal {
        (uint256 preview0, uint256 preview1) = _p().previewLiquidityClose(bob, tick, 1e18);
        (bool ok, uint256 paid0, uint256 paid1) = _tryClose(bob, tick, 1e18);
        assertTrue(ok, string.concat(c.name, ": the close is never refused, whatever the minimum"));
        assertEq(paid0, preview0, string.concat(c.name, ": the close pays the token0 its preview read"));
        assertEq(paid1, preview1, string.concat(c.name, ": the close pays the token1 its preview read"));
        assertEq(c.inputIsToken0 ? paid1 : paid0, other, string.concat(c.name, ": the close pays every token received"));
        _check(string.concat(c.name, ": after the close"));
    }

    function _smallFillsUnderALoweredMinimum(Case memory c) internal returns (bool lowered_, bool rests_) {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        assertTrue(
            _deposit(bob, side, c.amount, tick), string.concat(c.name, ": arrangement, Bob's liquidity order rests")
        );
        uint128 small = _minOf(!side) / 2;
        lowered_ = _minFloor(!side) < _minOf(!side);
        _setMin(!side, _minFloor(!side));
        rests_ = true;
        for (uint256 i; i < 3; ++i) {
            (bool filled, Fill memory f,) = _fillTickLogged(side, tick, small);
            assertTrue(filled && f.filledInput != 0, string.concat(c.name, ": arrangement, a small fill lands"));
            FlipCell memory cell = _p().getFlipCell(tick);
            uint256 idle = side ? cell.idle1 : cell.idle0;
            if (i == 0 && f.makerOutput + f.makerFee >= _minOf(!side)) {
                assertEq(idle, 0, string.concat(c.name, ": a fill of at least the lowered minimum rests for sale"));
            }
            if (idle != 0) rests_ = false;
        }
        if (rests_) {
            assertGt(
                _p().getExecBucketDead(tick, !side).potNorm,
                0,
                string.concat(c.name, ": the small fills rest for sale on the other side")
            );
        }
        _check(string.concat(c.name, ": after the small fills"));
    }

    function _stressUnder(Case memory c, bool stressedSide, RatioRow memory row, bool changeAfter, uint256 wait)
        internal
        returns (bool stressed_)
    {
        if (!changeAfter) _setRatios(row);
        (uint256 borrowed, uint256 cap) = _stress(stressedSide, uint256(c.amount) * 6, 100, c.ladder);
        _nextBlock(wait);
        if (changeAfter) _setRatios(row);
        pair.updateState();
        _check(string.concat(c.name, ": borrowed side"));
        stressed_ = cap != 0 && borrowed * 10 >= cap * 9;
        _note("ratios", c, "borrowed|capAtBorrow|capNow", borrowed, cap, _p().getSideCap(stressedSide));
    }

    function _simpleOrderExitsUnder(Case memory c, RatioRow memory row, bool changeAfter)
        internal
        returns (bool stressed_)
    {
        bool side = c.inputIsToken0;
        (bool ok, uint256 id, uint128 rested) = _placeStrict(bob, side, c.amount, _restTick(side, c.away), false);
        assertTrue(ok, string.concat(c.name, ": arrangement, Bob's simple order rests"));
        assertEq(rested, c.amount, string.concat(c.name, ": a simple order rests every token offered"));
        stressed_ = _stressUnder(c, side, row, changeAfter, c.wait);
        assertEq(_value(id).value, c.amount, string.concat(c.name, ": the view owes Bob every token he rested"));
        uint256 snap = vm.snapshotState();
        _assertWholeCancelPays(bob, id, c, c.amount);
        vm.revertToStateAndDelete(snap);
        _assertSlicedCancelPays(bob, id, c);
    }

    function _liquidityOrderClosesUnder(Case memory c, RatioRow memory row, bool changeAfter)
        internal
        returns (bool stressed_)
    {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        assertTrue(
            _deposit(bob, side, c.amount, tick), string.concat(c.name, ": arrangement, Bob's liquidity order rests")
        );
        stressed_ = _stressUnder(c, side, row, changeAfter, c.wait);
        _assertClosesPayEveryTokenDeposited(c, tick);
    }

    function _filledOrderCollectsUnder(Case memory c, bool lent, RatioRow memory row, bool changeAfter)
        internal
        returns (bool filled_, bool stressed_)
    {
        bool side = c.inputIsToken0;
        uint256 id;
        {
            int24 tick = _restTick(side, c.away);
            bool rests;
            uint128 rested;
            (rests, id, rested) = _placeStrict(bob, side, c.amount, tick, lent);
            if (!rests) {
                assertTrue(lent, string.concat(c.name, ": arrangement, a simple order always rests"));
                return (false, false);
            }
            _setShares(ShareRow({ lent: WHOLE, nonLent: WHOLE }));
            _fillTickLogged(side, tick, _budget(side, rested, tick));
        }
        uint256 owed;
        {
            OrderValue memory v = _value(id);
            owed = v.fixedOutput + v.yieldOutput;
        }
        if (owed == 0) return (false, false);
        stressed_ = _stressUnder(c, !side, row, changeAfter, c.wait + 7 days);
        {
            OrderValue memory v = _value(id);
            assertEq(
                v.fixedOutput + v.yieldOutput, owed, string.concat(c.name, ": a filled order's output earns nothing")
            );
        }
        uint256 before = _token(!side).balanceOf(bob);
        (bool ok, uint256 paid,) = _tryCollect(bob, id);
        assertTrue(ok, string.concat(c.name, ": the collect of a filled order is never refused"));
        assertEq(paid, owed, string.concat(c.name, ": the collect pays the whole filled output"));
        assertEq(_token(!side).balanceOf(bob) - before, owed, string.concat(c.name, ": in the output token"));
        _check(string.concat(c.name, ": after the collect"));
        filled_ = true;
    }

    function _lentOrderCancelsAfterAChange(Case memory c, RatioRow memory row)
        internal
        returns (bool placed_, bool rehomed_, bool grown_)
    {
        bool side = c.inputIsToken0;
        if (_placeLentUpTo(bob, side, c.amount) == 0) return (false, false, false);
        uint256 id = lentIds[0];
        delete lentIds;
        delete lentTicks;
        _stressUnder(c, side, row, true, c.wait);
        OrderValue memory v = _value(id);
        grown_ = v.value > v.principal;
        assertGe(v.value, v.principal, string.concat(c.name, ": a lent order never reads under its principal"));
        uint256 snap = vm.snapshotState();
        (bool cash, uint256 cashPaid, bytes4 err) = _tryCancel(bob, id, 0, true);
        vm.revertToState(snap);
        rehomed_ = _assertLentCancelNeverRefused(id, c, v, cash, cashPaid, err);
        vm.revertToStateAndDelete(snap);
        _assertLentSliceNeverRefused(id, c, v, cash);
        placed_ = true;
    }

    function _lentCancelFollowsTheUnlendRule(Case memory c, RatioRow memory row, bool changeAfter, uint256 percent)
        internal
        returns (uint8 outcome_)
    {
        bool side = c.inputIsToken0;
        if (!changeAfter) _setRatios(row);
        if (_placeLentUpTo(bob, side, c.amount) == 0) return 0;
        uint256 id = lentIds[0];
        delete lentIds;
        delete lentTicks;
        _stress(side, uint256(c.amount) * 2, percent, c.ladder);
        _nextBlock(c.wait);
        if (changeAfter) _setRatios(row);
        pair.updateState();
        _check(string.concat(c.name, ": borrowed side"));
        OrderValue memory v = _value(id);
        uint256 yardstick = _p().getMaxUnlendAssets(theLender, side);
        (,, uint256 theLenderHolds) = _p().getSupplyPosition(theLender, side);
        uint256 snap = vm.snapshotState();
        (bool cash,,) = _tryCancel(bob, id, 0, true);
        vm.revertToStateAndDelete(snap);
        uint256 slack = v.value / 20 + 4;
        _note("lent-cancel-vs-unlend", c, "orderValue|theLenderCouldUnlend|cash", v.value, yardstick, cash ? 1 : 0);
        if (theLenderHolds < v.value + slack) return 0;
        if (yardstick >= v.value + slack) {
            assertTrue(
                cash, string.concat(c.name, ": the cancel pays cash where a lender could unlend the same amount")
            );
            return 1;
        }
        if (yardstick + slack < v.value) {
            assertFalse(cash, string.concat(c.name, ": the cancel pays no cash where a lender could not unlend it"));
            return 2;
        }
    }

    function _lentFillTakesWhatHandCancelPaysUnder(Case memory c, RatioRow memory row, bool changeAfter)
        internal
        returns (Exits memory x_, Exits memory roomed_)
    {
        bool side = c.inputIsToken0;
        if (!changeAfter) _setRatios(row);
        if (_placeLentUpTo(bob, side, uint256(c.amount) * 4) == 0) return (x_, roomed_);
        uint256[] memory ids = lentIds;
        int24[] memory ticks = lentTicks;
        delete lentIds;
        delete lentTicks;
        _stress(side, 0, 100, c.ladder);
        if (changeAfter) _setRatios(row);
        pair.updateState();
        _check(string.concat(c.name, ": borrowed side"));
        (x_, roomed_) = _assertFillsTakeWhatHandCancelsPayBeforeAndAfterALend(c, ids, ticks);
    }

    function _lentExitsAtAZeroLendRatioAfterAReserveSwap(Case memory c)
        internal
        returns (Exits memory x_, bool overCap_)
    {
        bool side = c.inputIsToken0;
        factory.setLendBorrowBps(0, _pairList());
        if (_placeLentUpTo(bob, side, uint256(c.amount) * 4) == 0) return (x_, false);
        uint256[] memory ids = lentIds;
        int24[] memory ticks = lentTicks;
        delete lentIds;
        delete lentTicks;
        _stress(side, 0, 100, c.ladder);
        MockERC20Flex tin = _tokenIn(side);
        uint128 amountIn = uint128(_reserveIn(side) / 12);
        tin.mint(arb, amountIn);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        try _p()
            .swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: side, to: arb, callBackData: "" }), 0) { }
            catch { }
        vm.stopPrank();
        pair.updateState();
        _check(string.concat(c.name, ": after the swap out of the reserve"));
        overCap_ = _borrowedOf(side) > _p().getSideCap(side);
        _note(
            "lent-fill-vs-hand-zero-lend-ratio",
            c,
            "borrowed|borrowable|overCap",
            _borrowedOf(side),
            _p().getSideCap(side),
            overCap_ ? 1 : 0
        );
        x_ = _assertFillsTakeWhatHandCancelsPay(c, ids, ticks, ids.length);
        _note("lent-fill-vs-hand-zero-lend-ratio", c, "resting|cashByHand|filled", x_.resting, x_.byHand, x_.filled);
    }

    function _assertHeadroomIsTheReserveTimesTheFactor(Case memory c) internal view returns (uint256 head_) {
        bool side = c.inputIsToken0;
        head_ = _p().getMaxLendAssets(side);
        (,, uint128 supply, uint128 lentOrders, uint128 lentCollateral,) = _p().getSideLedger(side);
        uint256 budget = _reserveOf(side) * _p().getLendFactor(side) / BPS;
        uint256 used = uint256(supply) + lentOrders + lentCollateral;
        assertApproxEqAbs(
            head_,
            budget > used ? budget - used : 0,
            3,
            string.concat(c.name, ": the lend headroom is the reserve times the factor, less everything lent")
        );
    }

    function _sharedBudgetAtFactor(Case memory c, uint32 factor) internal returns (bool exercised_) {
        bool side = c.inputIsToken0;
        pair.updateState();
        uint256 otherHead = _p().getMaxLendAssets(!side);
        factory.setLendFactor(factor, _oneToken(side));
        assertEq(_p().getLendFactor(side), factor, string.concat(c.name, ": arrangement, the lend factor is set"));
        assertEq(
            _p().getMaxLendAssets(!side), otherHead, string.concat(c.name, ": the other token keeps its own budget")
        );
        uint256 head = _assertHeadroomIsTheReserveTimesTheFactor(c);
        if (factor != 0) {
            exercised_ = _sharedLendBudget(c);
            _assertHeadroomIsTheReserveTimesTheFactor(c);
            return exercised_;
        }
        int24 tick = _restTick(side, c.away);
        uint128 size = 4 * _minOf(side) + 3;
        assertEq(head, 0, string.concat(c.name, ": a zero factor leaves no lend headroom"));
        assertEq(
            _placeError(carol, side, size, tick, true),
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
            string.concat(c.name, ": a zero factor refuses every lent order")
        );
        (bool ok,) = _lend(carol, side, size);
        assertFalse(ok, string.concat(c.name, ": and every plain lend"));
        (ok,,) = _placeStrict(carol, side, size, tick, false);
        assertTrue(ok, string.concat(c.name, ": the same order, not lent, still rests"));
        _check(string.concat(c.name, ": after the zero factor"));
        exercised_ = true;
    }

    function _factorLoweredUnderTheLent(Case memory c) internal returns (bool exercised_) {
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        uint128 size = 4 * _minOf(side) + 3;
        bool ok;
        {
            uint256 head = _p().getMaxLendAssets(side);
            (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, side);
            if (head < 8 * uint256(size) || FixedPointMathLib.min(onTick, inRange) < 3 * uint256(size)) return false;
            (ok,) = _lend(theLender, side, head / 2);
            assertTrue(ok, string.concat(c.name, ": arrangement, the lender's lend is admitted"));
        }
        uint32 factor = _p().getLendFactor(side);
        uint256 id;
        (ok, id,) = _placeStrict(bob, side, size, tick, true);
        assertTrue(ok, string.concat(c.name, ": arrangement, Bob's lent order rests"));
        factory.setLendFactor(factor / 4, _oneToken(side));
        assertEq(_assertHeadroomIsTheReserveTimesTheFactor(c), 0, string.concat(c.name, ": no headroom is left"));
        assertEq(
            _placeError(carol, side, size, tick, true),
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
            string.concat(c.name, ": a lent order past the lowered budget is refused")
        );
        (ok,) = _lend(carol, side, size);
        assertFalse(ok, string.concat(c.name, ": a plain lend past the lowered budget is refused too"));
        (ok,,) = _placeStrict(carol, side, size, tick, false);
        assertTrue(ok, string.concat(c.name, ": the same order, not lent, still rests"));
        {
            OrderValue memory v = _value(id);
            uint256 snap = vm.snapshotState();
            uint256 paid;
            (ok, paid,) = _tryCancel(bob, id, 0, true);
            assertTrue(ok, string.concat(c.name, ": the lent order placed before still cancels in cash"));
            assertEq(paid, v.value, string.concat(c.name, ": for its whole value"));
            vm.revertToStateAndDelete(snap);
        }
        factory.setLendFactor(factor, _oneToken(side));
        (ok,,) = _placeStrict(carol, side, size, tick, true);
        assertTrue(ok, string.concat(c.name, ": the factor raised back admits the lent order"));
        _check(string.concat(c.name, ": after the lowered factor"));
        exercised_ = true;
    }

    function _placementAtTheTickCaps(Case memory c, CapRow memory row)
        internal
        returns (uint8 binding_, bool whole_, bool placed_)
    {
        bool side = c.inputIsToken0;
        _setCaps(row);
        int24 tick = _restTick(side, c.away);
        uint256 room;
        {
            uint256 head = _p().getMaxLendAssets(side);
            (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, side);
            room = FixedPointMathLib.min(onTick, inRange);
            _note("tick-caps", c, "head|onTick|inRange", head, onTick, inRange);
            assertLe(room, head, string.concat(c.name, ": a tick never admits above the shared headroom"));
            whole_ = head != 0 && room == head;
        }
        if (row.factor == 0 || row.perTick == 0 || row.perRange == 0) {
            assertEq(room, 0, string.concat(c.name, ": a zero factor or a zero tick shape admits no lent order"));
        }
        uint128 size = 4 * _minOf(side) + 3;
        if (room >= 4 * uint256(size)) {
            _assertOrderUsesTheRoomItIsPlacedIn(c, tick, room);
            placed_ = true;
        }
        binding_ = _assertRefusedPastTheRoom(c, tick, size);
    }

    function _assertOrderUsesTheRoomItIsPlacedIn(Case memory c, int24 tick, uint256 room) internal {
        bool side = c.inputIsToken0;
        (bool fits,, uint128 rested) = _placeStrict(bob, side, uint128(room - room / 1000), tick, true);
        assertTrue(fits, string.concat(c.name, ": a lent order within the room is admitted"));
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, side);
        assertLe(
            FixedPointMathLib.min(onTick, inRange) + rested,
            room + 2,
            string.concat(c.name, ": the order uses the room it was placed in")
        );
    }

    function _assertRefusedPastTheRoom(Case memory c, int24 tick, uint128 size) internal returns (uint8 binding_) {
        bool side = c.inputIsToken0;
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, side);
        uint128 over = uint128(FixedPointMathLib.min(onTick, inRange) + size);
        bytes4 err = _placeError(carol, side, over, tick, true);
        if (err == IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector) binding_ = 1;
        if (err == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector) binding_ = 2;
        assertTrue(binding_ != 0, string.concat(c.name, ": a lent order past the room is refused by one of the caps"));
        (bool ok,,) = _placeStrict(carol, side, over, tick, false);
        assertTrue(ok, string.concat(c.name, ": the same order, not lent, still rests"));
        if (_p().getMaxLendAssets(side) >= uint256(over) + 4) {
            (ok,) = _lend(carol, side, over);
            assertTrue(ok, string.concat(c.name, ": a plain lend of the same amount has no tick cap"));
        }
        _check(string.concat(c.name, ": after the tick caps"));
    }

    function _restingLentOrderOutlivesClosedDoors(Case memory c) internal returns (bool exercised_) {
        bool side = c.inputIsToken0;
        Resting memory r = _rest(c, LENT);
        if (!r.ok) return false;
        _setCaps(CapRow({ factor: 0, perTick: 0, perRange: 0, rangeSize: 1 }));
        factory.setLendFactor(0, _tokens());
        assertTrue(
            _placeError(carol, side, c.amount, r.tick, true) != bytes4(0),
            string.concat(c.name, ": arrangement, no new lent order is admitted")
        );
        OrderValue memory v = _value(r.id);
        uint256 snap = vm.snapshotState();
        Take memory t = _take(c, r, _budget(side, r.rested, r.tick));
        (uint24 lentShare,) = _p().getMakerFeesPips();
        _assertTake(c, r, t, lentShare);
        assertGt(t.filledInput, 0, string.concat(c.name, ": the resting lent order is still filled"));
        _assertCollectPays(c, r, t.owed);
        _check(string.concat(c.name, ": after the fill"));
        vm.revertToState(snap);
        (bool cash, uint256 cashPaid, bytes4 err) = _tryCancel(bob, r.id, 0, true);
        vm.revertToStateAndDelete(snap);
        _assertLentCancelNeverRefused(r.id, c, v, cash, cashPaid, err);
        exercised_ = true;
    }

    function _swapFillsUpToTheTickCap(Case memory c, uint16 minFill, uint16 maxFill)
        internal
        returns (uint256 closed_, uint256 passed_)
    {
        bool side = c.inputIsToken0;
        factory.setFillTicks(minFill, maxFill, _pairList());
        (, uint24 nonLentShare) = _p().getMakerFeesPips();
        uint128 size = uint128(c.amount / 8);
        uint256[4] memory ids;
        int24[4] memory ticks;
        for (uint256 k; k < 4; ++k) {
            ticks[k] = _restTick(side, int24(int256(1 + k)));
            bool ok;
            (ok, ids[k],) = _placeStrict(bob, side, size, ticks[k], false);
            assertTrue(ok, string.concat(c.name, ": arrangement, Bob's simple orders rest"));
        }
        _otherSwap(uint128(_reserveIn(side) / 2), side);
        _check(string.concat(c.name, ": after the swap"));
        int24 spot = _spotTick();
        for (uint256 k; k < 4; ++k) {
            if (side ? spot < ticks[k] : spot > ticks[k]) ++passed_;
            if (_assertOrderAfterTheSwap(c, ids[k], ticks[k], size, nonLentShare == 0)) ++closed_;
        }
        assertLe(closed_, maxFill, string.concat(c.name, ": a swap fills at most the tick cap"));
        _check(string.concat(c.name, ": after the exits"));
    }

    function _assertOrderAfterTheSwap(Case memory c, uint256 id, int24 tick, uint128 size, bool noShare)
        internal
        returns (bool closed_)
    {
        OrderValue memory v = _value(id);
        uint256 price = _atTickPrice(c.inputIsToken0, size, tick);
        closed_ = v.closed;
        if (v.closed) {
            assertGe(v.fixedOutput + 2, price, string.concat(c.name, ": a filled order is owed its tick price"));
            if (noShare) {
                assertLe(v.fixedOutput, price, string.concat(c.name, ": and nothing on top at a zero share"));
            }
            (bool collected, uint256 paid,) = _tryCollect(bob, id);
            assertTrue(collected, string.concat(c.name, ": a filled order collects"));
            assertEq(paid, v.fixedOutput, string.concat(c.name, ": the whole filled output"));
        } else if (v.fixedOutput == 0) {
            assertEq(v.value, size, string.concat(c.name, ": an order the cap left out keeps every token"));
            (bool cancelled, uint256 paid,) = _tryCancel(bob, id, 0, false);
            assertTrue(cancelled, string.concat(c.name, ": and still cancels"));
            assertEq(paid, size, string.concat(c.name, ": for every token"));
        }
    }

    function _lentOrderEarnsAtTheRateSetUnderIt(Case memory c, InterestParams memory params)
        internal
        returns (bool placed_, bool grown_)
    {
        bool side = c.inputIsToken0;
        if (_placeLentUpTo(bob, side, c.amount) == 0) return (false, false);
        uint256 id = lentIds[0];
        delete lentIds;
        delete lentTicks;
        factory.setInterestRates(params, _tokens());
        _stress(side, uint256(c.amount) * 2, 100, c.ladder);
        _nextBlock(c.wait);
        pair.updateState();
        _check(string.concat(c.name, ": borrowed side"));
        OrderValue memory v = _value(id);
        grown_ = v.value > v.principal;
        assertGe(v.value, v.principal, string.concat(c.name, ": a lent order never reads under its principal"));
        _note("interest-after", c, "principal|value|shares", v.principal, v.value, v.shares);
        uint256 snap = vm.snapshotState();
        (bool cash, uint256 cashPaid, bytes4 err) = _tryCancel(bob, id, 0, true);
        vm.revertToStateAndDelete(snap);
        _assertLentCancelNeverRefused(id, c, v, cash, cashPaid, err);
        placed_ = true;
    }

    function _feeChangeBetweenTwoFills(Case memory c, uint8 kind, bool raise) internal returns (bool measured_) {
        Resting memory r = _rest(c, kind);
        if (!r.ok) return false;
        _setShares(raise ? ShareRow({ lent: 0, nonLent: 0 }) : ShareRow({ lent: WHOLE, nonLent: WHOLE }));
        uint128 third = uint128(_atTickPrice(c.inputIsToken0, r.rested, r.tick) / 3);
        Take memory one = _take(c, r, third);
        if (one.filledInput == 0) return false;
        _assertTake(c, r, one, raise ? 0 : WHOLE);
        _setShares(raise ? ShareRow({ lent: WHOLE, nonLent: WHOLE }) : ShareRow({ lent: 0, nonLent: 0 }));
        _setSwapFees(_feeRow(raise ? 2 : 0));
        assertEq(
            _owed(c, r), one.owed, string.concat(c.name, ": a fee change leaves what was already earned as it was")
        );
        Take memory two = _take(c, r, third);
        if (two.filledInput == 0) return false;
        uint256 second = two.makerOutput + two.makerFee;
        assertEq(
            two.makerOutput,
            _atTickPrice(c.inputIsToken0, two.filledInput, r.tick),
            string.concat(c.name, ": the second fill pays the tick price")
        );
        if (!raise) assertEq(two.makerFee, 0, string.concat(c.name, ": the second fill pays the new, zero share"));
        else assertGt(two.makerFee, 0, string.concat(c.name, ": the second fill pays the new, whole share"));
        assertLe(two.owed, one.owed + second, string.concat(c.name, ": the maker is owed both fills, no more"));
        assertGe(two.owed + 4, one.owed + second, string.concat(c.name, ": each fill at the share of its own time"));
        _check(string.concat(c.name, ": after the second fill"));
        _assertCollectPays(c, r, two.owed);
        _check(string.concat(c.name, ": after the collect"));
        measured_ = true;
    }

    function _takeTenThousand(bool lent, FeeRow memory fee, ShareRow memory sh) internal returns (Take memory t_) {
        Case memory c = _defaultCase(false);
        Resting memory r;
        r.kind = lent ? LENT : SIMPLE;
        r.tick = _restTick(false, c.away);
        (r.ok, r.id, r.rested) = _placeStrict(bob, false, uint128(8000 * _unit(false)), r.tick, lent);
        assertTrue(r.ok, "arrangement: Bob's order rests");
        _setSwapFees(fee);
        _setShares(sh);
        t_ = _take(c, r, uint128(10_000 * _unit(true)));
        assertTrue(t_.ok, "arrangement: the taker's 10 000 land");
        assertEq(t_.paid, 10_000 * _unit(true), "arrangement: the taker pays 10 000");
        assertEq(t_.makerOutput, _atTickPrice(false, t_.filledInput, r.tick), "the maker is credited the tick price");
        _check("after the 10 000");
    }

    uint8 internal constant K_FEE_TABLE = 0;
    uint8 internal constant K_FEE_CHANGE = 1;
    uint8 internal constant K_FEE_BASE_ONLY = 2;
    uint8 internal constant K_FLIPS = 3;
    uint8 internal constant K_SWAP_VS_FILL = 4;
    uint8 internal constant K_LIQUIDITY_VS_SIMPLE = 5;
    uint8 internal constant K_MINIMUM = 6;
    uint8 internal constant K_LIQUIDITY_MINIMUM = 7;
    uint8 internal constant K_SMALL_FILLS = 8;
    uint8 internal constant K_SIMPLE_RATIOS = 9;
    uint8 internal constant K_LIQUIDITY_RATIOS = 10;
    uint8 internal constant K_COLLECT_RATIOS = 11;
    uint8 internal constant K_LENT_RATIOS = 12;
    uint8 internal constant K_LENT_VS_UNLEND = 13;
    uint8 internal constant K_FILL_VS_HAND = 14;
    uint8 internal constant K_ZERO_LEND_RATIO = 15;
    uint8 internal constant K_LEND_FACTOR = 16;
    uint8 internal constant K_FACTOR_LOWERED = 17;
    uint8 internal constant K_TICK_CAPS = 18;
    uint8 internal constant K_CLOSED_DOORS = 19;
    uint8 internal constant K_INTEREST_CANCEL = 20;
    uint8 internal constant K_INTEREST_FILLED = 21;
    uint8 internal constant K_INTEREST_AFTER = 22;
    uint8 internal constant K_FILL_TICKS = 23;

    uint8 internal constant K_LENT_ROOM = 24;
    uint8 internal constant K_PRICE_PAID = 25;
    uint256 internal constant ROOM_ROWS = 8;
    uint256 internal constant STEPS = 15;
    uint256 internal constant STEP_TICK_BOUND = 1;
    uint256 internal constant STEP_RESERVES = 2;
    uint256 internal constant STEP_ORDER = 4;
    uint256 internal constant STEP_SIBLING = 8;
    uint256 internal constant STEP_LEND = 16;
    uint256 internal constant STEP_COLLATERAL = 32;
    uint256 internal constant STEP_UNLEND = 64;
    uint256 internal constant STEP_CANCEL = 128;
    uint256 internal constant STEP_FILL = 256;
    uint256 internal constant STEP_UNTOUCHED = 512;
    uint256 internal constant STEP_GROUP_CANCEL = 1024;
    uint256 internal constant STEP_GROUP_FILL = 2048;
    uint256 internal constant STEP_BUDGET_BOUND = 4096;
    uint256 internal constant STEP_BUDGET_EVERY_ROOM = 8192;
    uint256 internal constant STEP_GROUP_PAST_THE_CURVE_REACH = 16_384;

    struct SharedCell {
        int24 tick;
        uint256 rest;
        uint256 took;
        uint256 aside;
        uint256 bobHolds;
    }

    struct RoomRow {
        uint32 factor;
        uint32 perTick;
        uint32 perRange;
        uint16 rangeSize;
        uint32 lendFactor;
    }

    struct Rooms {
        uint256[6] room;
        uint256 head;
        uint256 reserve0;
        uint256 reserve1;
    }

    struct Ceilings {
        uint256[6] gross;
        bool[6] known;
        uint256 reserve0;
        uint256 reserve1;
    }

    struct RoomRun {
        bool side;
        int24[3] ticks;
        bool hasSibling;
        bool hasOutsider;
        bool hasLoan;
        LoanId loan;
        uint32 tickBps;
        uint32 rangeBps;
        uint256 bobId;
        uint256 carolId;
        uint256 onTick;
        uint256 onSibling;
        uint256 steps;
        uint256 compared;
        uint256 drift;
        uint256 spread;
        uint256 untouched;
    }

    function _wholeFillUnderARaisedMinimumWaitsAside(Case memory c) internal returns (Aside memory a_) {
        bool side = c.inputIsToken0;
        a_.tick = _restTick(side, c.away);
        assertTrue(
            _deposit(bob, side, c.amount, a_.tick), string.concat(c.name, ": arrangement, Bob's liquidity order rests")
        );
        uint128 own = _minOf(!side);
        a_.min = 2 * _atTickPrice(side, c.amount, a_.tick);
        _setMin(!side, uint128(a_.min));
        {
            (, Fill memory f,) = _fillTickLogged(side, a_.tick, _budget(side, c.amount, a_.tick));
            assertEq(
                f.filledInput, c.amount, string.concat(c.name, ": the fill takes the whole order, whatever the minimum")
            );
            (a_.fills, a_.sold, a_.received) = (1, f.filledInput, f.makerOutput + f.makerFee);
        }
        a_.aside = _asideOf(a_.tick, !side);
        assertEq(
            a_.aside, a_.received, string.concat(c.name, ": everything received under the raised minimum waits aside")
        );
        assertEq(_potOf(a_.tick, !side), 0, string.concat(c.name, ": and none of it rests for sale"));
        _check(string.concat(c.name, ": after the whole fill"));
        _setMin(!side, own);
        assertEq(
            _asideOf(a_.tick, !side),
            a_.aside,
            string.concat(c.name, ": the minimum lowered back puts none of it for sale")
        );
        assertEq(_potOf(a_.tick, !side), 0, string.concat(c.name, ": it waits for the close"));
        _assertATakerFindsNothingOfWhatWaitsAside(c, a_);
        _assertTheCloseReturnsWhatWaitedAside(c, a_);
    }

    function _closeOneHundredthOfCarols(Case memory c, int24 tick) internal returns (uint256 took_) {
        (bool ok, uint256 paid0, uint256 paid1) = _tryClose(carol, tick, 0.01e18);
        assertTrue(ok, string.concat(c.name, ": a partial close is never refused, whatever the minimum"));
        took_ = c.inputIsToken0 ? paid0 : paid1;
    }

    function _partialCloseUnderARaisedMinimum(Case memory c) internal returns (SharedCell memory s_) {
        bool side = c.inputIsToken0;
        s_.tick = _restTick(side, c.away);
        assertTrue(_deposit(bob, side, c.amount, s_.tick), string.concat(c.name, ": arrangement, Bob deposits"));
        assertTrue(
            _deposit(carol, side, c.amount, s_.tick),
            string.concat(c.name, ": arrangement, Carol deposits as much on the same tick")
        );
        uint256 snap = vm.snapshotState();
        s_.rest = 2 * uint256(c.amount) - _closeOneHundredthOfCarols(c, s_.tick);
        assertEq(
            _asideOf(s_.tick, side), 0, string.concat(c.name, ": at the pair's own minimum the rest stays for sale")
        );
        assertGt(_potOf(s_.tick, side), 0, string.concat(c.name, ": at the pair's own minimum the rest rests"));
        vm.revertToState(snap);
        _setMin(side, uint128(s_.rest));
        _closeOneHundredthOfCarols(c, s_.tick);
        assertEq(
            _asideOf(s_.tick, side),
            0,
            string.concat(c.name, ": a minimum of exactly what the close leaves keeps it for sale")
        );
        assertGt(_potOf(s_.tick, side), 0, string.concat(c.name, ": a minimum of exactly the rest leaves it resting"));
        vm.revertToState(snap);
        _setMin(side, uint128(s_.rest + 1));
        _closeOneHundredthOfCarols(c, s_.tick);
        assertEq(
            _asideOf(s_.tick, side),
            s_.rest,
            string.concat(c.name, ": a minimum one raw unit above what the close leaves moves all of it aside")
        );
        assertEq(_potOf(s_.tick, side), 0, string.concat(c.name, ": and leaves none of it for sale"));
        vm.revertToStateAndDelete(snap);
        _setMin(side, uint128(4 * uint256(c.amount)));
        s_.took = _closeOneHundredthOfCarols(c, s_.tick);
        s_.aside = _asideOf(s_.tick, side);
        assertEq(
            s_.aside + s_.took,
            2 * uint256(c.amount),
            string.concat(c.name, ": everything the partial close left waits aside")
        );
        assertEq(_potOf(s_.tick, side), 0, string.concat(c.name, ": nothing of the tick rests for sale any more"));
        _check(string.concat(c.name, ": after the partial close"));
        _assertTheOtherDepositorWaitsThenCloses(c, s_);
    }

    function _assertTheOtherDepositorWaitsThenCloses(Case memory c, SharedCell memory s) internal {
        bool side = c.inputIsToken0;
        (s.bobHolds,) = _legs(bob, s.tick, side);
        assertEq(s.bobHolds, c.amount, string.concat(c.name, ": Bob, who closed nothing, still holds his deposit"));
        {
            (, Fill memory f,) = _fillTickLogged(side, s.tick, _budget(side, c.amount, s.tick));
            assertEq(f.count, 0, string.concat(c.name, ": a taker finds nothing of the tick for sale"));
        }
        (bool ok, uint256 paid0, uint256 paid1) = _tryClose(bob, s.tick, 1e18);
        assertTrue(ok, string.concat(c.name, ": Bob's close is never refused"));
        assertEq(side ? paid0 : paid1, s.bobHolds, string.concat(c.name, ": Bob is paid what he held"));
        (ok, paid0, paid1) = _tryClose(carol, s.tick, 1e18);
        assertTrue(ok, string.concat(c.name, ": Carol's close is never refused"));
        assertEq(
            s.took + s.bobHolds + (side ? paid0 : paid1),
            2 * uint256(c.amount),
            string.concat(c.name, ": the closes pay every token deposited")
        );
        _check(string.concat(c.name, ": after the closes"));
    }

    function _roomRow(uint256 r) internal pure returns (RoomRow memory row_) {
        row_ = RoomRow({
            factor: FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS,
            perTick: DefaultPairConfig.MAX_BORROW_PER_TICK_BPS,
            perRange: DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS,
            rangeSize: DefaultPairConfig.TICK_RANGE_SIZE,
            lendFactor: DefaultPairConfig.LEND_FACTOR_BPS
        });
        if (r == 0) row_.factor = 0;
        if (r == 2) row_.factor = 1;
        if (r == 3 || r >= 6) row_.factor = FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS;
        if (r == 4) (row_.perTick, row_.perRange) = (0, 0);
        if (r >= 5) {
            row_.perTick = FactoryConstants.MAX_BORROW_PER_TICK_BPS;
            row_.perRange = FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS;
        }
        if (r == 6) (row_.rangeSize, row_.lendFactor) = (TickMath.MAX_RANGE_SIZE, PairConstants.MAX_LEND_FACTOR_BPS);
        if (r == 7) row_.rangeSize = 1;
    }

    function _legName(uint256 i) internal pure returns (string memory name_) {
        string[6] memory names = [
            "the tick, room on the tick",
            "the tick, room on its group",
            "a tick of the same group, room on the tick",
            "a tick of the same group, room on its group",
            "a tick of another group, room on the tick",
            "a tick of another group, room on its group"
        ];
        name_ = names[i];
    }

    function _lpDeposit(uint256 numerator, uint256 denominator) internal returns (uint256 minted_) {
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        uint128 amount0 = uint128(basis0 * numerator / denominator);
        uint128 amount1 = uint128(basis1 * numerator / denominator);
        token0.mint(lp2, amount0);
        token1.mint(lp2, amount1);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.mint(amount0, amount1, lp2, "") returns (uint256 minted) {
            minted_ = minted;
        } catch { }
        vm.stopPrank();
    }

    function _lpWithdraw(uint256 lpAmount) internal returns (bool ok_) {
        vm.prank(lp2);
        try pair.burn(lpAmount, lp2) returns (uint128, uint128) {
            ok_ = true;
        } catch { }
    }

    function _lendTheCollateral(LoanId loan) internal returns (bool lent_) {
        vm.startPrank(borrower);
        try pair.lendCollateral(loan, LoanBook.batchOf(address(pair), loan)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            lent_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _unlendAll(address who, bool isToken0) internal returns (bool ok_) {
        (, uint128 shares,) = _p().getSupplyPosition(who, isToken0);
        if (shares == 0) return false;
        vm.prank(who);
        try pair.unlendShares(isToken0, shares, address(0)) returns (uint256, uint128) {
            ok_ = true;
        } catch { }
    }

    function _arrangeRooms(Case memory c, RoomRow memory row) internal returns (RoomRun memory u_) {
        u_.side = c.inputIsToken0;
        factory.setLendFactor(row.lendFactor, _tokens());
        _setCaps(CapRow({ factor: row.factor, perTick: row.perTick, perRange: row.perRange, rangeSize: row.rangeSize }));
        u_.loan = _p().getNextLoanId();
        _borrowToward(!u_.side, _reserveOf(!u_.side) / 100, 40);
        u_.hasLoan = LoanId.unwrap(_p().getNextLoanId()) != LoanId.unwrap(u_.loan);
        pair.updateState();
        (u_.tickBps, u_.rangeBps) = _p().getMaxLentOrderPerTickAndRange();
        u_.ticks[0] = _restTick(u_.side, c.away);
        (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(u_.ticks[0], grid);
        int24 other = _restTick(u_.side, c.away + 1);
        if (other < lower || other >= upper) other = _restTick(u_.side, c.away - 1);
        u_.hasSibling = other >= lower && other < upper;
        u_.ticks[1] = u_.hasSibling ? other : u_.ticks[0];
        other = u_.side ? lower - 1 : upper;
        (, int24 minTick, int24 maxTick,) = _p().getTickGrid();
        u_.hasOutsider = other >= minTick && other < maxTick;
        u_.ticks[2] = u_.hasOutsider ? other : u_.ticks[0];
    }

    function _readRooms(RoomRun memory u) internal view returns (Rooms memory r_) {
        for (uint256 j; j < 3; ++j) {
            (r_.room[2 * j], r_.room[2 * j + 1]) = _p().getAvailableLentOrder(u.ticks[j], u.side);
        }
        r_.head = _p().getMaxLendAssets(u.side);
        (r_.reserve0, r_.reserve1) = _p().previewReserves();
    }

    function _netted(RoomRun memory u) internal pure returns (uint256[6] memory n_) {
        n_[0] = u.onTick;
        n_[1] = u.onTick + u.onSibling;
        n_[2] = u.hasSibling ? u.onSibling : u.onTick;
        n_[3] = n_[1];
        if (!u.hasOutsider) (n_[4], n_[5]) = (n_[0], n_[1]);
    }

    function _learn(RoomRun memory u, Rooms memory r) internal pure returns (Ceilings memory k_) {
        uint256[6] memory netted = _netted(u);
        for (uint256 i; i < 6; ++i) {
            k_.known[i] = r.room[i] < r.head;
            k_.gross[i] = (k_.known[i] ? r.room[i] : r.head) + netted[i];
        }
        (k_.reserve0, k_.reserve1) = (r.reserve0, r.reserve1);
    }

    function _assertZeroLimitsAdmitNothing(Case memory c, RoomRun memory u, Rooms memory r, string memory step)
        internal
        pure
    {
        for (uint256 i; i < 6; ++i) {
            if ((i % 2 == 0 ? u.tickBps : u.rangeBps) != 0) continue;
            assertEq(
                r.room[i],
                0,
                string.concat(c.name, ": ", step, ", ", _legName(i), ": a zero limit admits no lent order")
            );
        }
    }

    function _relearnAfter(Case memory c, RoomRun memory u, Ceilings memory before, int8 way, string memory step)
        internal
        returns (Ceilings memory after_)
    {
        Rooms memory r = _readRooms(u);
        _assertZeroLimitsAdmitNothing(c, u, r, step);
        after_ = _learn(u, r);
        _noteTheGroupReadFromTwoTicks(u, r);
        for (uint256 i; i < 6; ++i) {
            if (!before.known[i] || !after_.known[i] || before.gross[i] < (way == 0 ? 1e9 : 1e3)) continue;
            string memory leg = string.concat(c.name, ": ", step, ", ", _legName(i));
            ++u.compared;
            if (way > 0) {
                assertGt(after_.gross[i], before.gross[i], string.concat(leg, ": the ceiling rises with the reserves"));
            } else if (way < 0) {
                assertLt(after_.gross[i], before.gross[i], string.concat(leg, ": the ceiling falls with the reserves"));
            } else {
                assertTrue(
                    after_.gross[i] != before.gross[i], string.concat(leg, ": the ceiling moves with the reserves")
                );
            }
            if (way == 0) continue;
            uint256 drift = FixedPointMathLib.dist(
                    after_.gross[i] * (u.side ? before.reserve0 : before.reserve1),
                    before.gross[i] * (u.side ? after_.reserve0 : after_.reserve1)
                ) * 1e12 / (before.gross[i] * (u.side ? after_.reserve0 : after_.reserve1));
            if (drift > u.drift) u.drift = drift;
        }
        _check(string.concat(c.name, ": ", step));
    }

    function _noteTheGroupReadFromTwoTicks(RoomRun memory u, Rooms memory r) internal pure {
        if (!u.hasSibling) return;
        if (r.room[1] == 0) return;
        uint256 spread = FixedPointMathLib.dist(r.room[1], r.room[3]) * 1e12 / r.room[1];
        if (spread > u.spread) u.spread = spread;
    }

    function _assertRoomsFollow(Case memory c, RoomRun memory u, Ceilings memory k, Rooms memory r, string memory step)
        internal
        pure
    {
        uint256[6] memory netted = _netted(u);
        for (uint256 i; i < 6; ++i) {
            string memory leg = string.concat(c.name, ": ", step, ", ", _legName(i));
            if (k.known[i]) {
                assertEq(
                    r.room[i],
                    FixedPointMathLib.min(k.gross[i].zeroFloorSub(netted[i]), r.head),
                    string.concat(leg, ": the room is the ceiling less the lent orders resting there")
                );
            } else if (k.gross[i] >= netted[i] + r.head) {
                assertEq(r.room[i], r.head, string.concat(leg, ": the room is the lend budget left, under the ceiling"));
            } else {
                assertLe(r.room[i], r.head, string.concat(leg, ": the room is within the lend budget left"));
                if (r.room[i] != r.head) {
                    assertGe(
                        r.room[i] + netted[i],
                        k.gross[i],
                        string.concat(leg, ": the ceiling is above the lend budget it was read under")
                    );
                }
            }
        }
    }

    function _assertFollows(Case memory c, RoomRun memory u, Ceilings memory k, string memory step)
        internal
        returns (Rooms memory r_)
    {
        r_ = _readRooms(u);
        assertEq(
            r_.reserve0, k.reserve0, string.concat(c.name, ": ", step, ": arrangement, the token0 reserve is still")
        );
        assertEq(
            r_.reserve1, k.reserve1, string.concat(c.name, ": ", step, ": arrangement, the token1 reserve is still")
        );
        _assertRoomsFollow(c, u, k, r_, step);
        _check(string.concat(c.name, ": ", step));
    }

    function _assertOnlyTheLendBudgetMoved(
        Case memory c,
        RoomRun memory u,
        Rooms memory before,
        Rooms memory r,
        string memory step
    ) internal pure {
        assertLe(r.head, before.head, string.concat(c.name, ": ", step, ": arrangement, the lend budget left fell"));
        for (uint256 i; i < 6; ++i) {
            assertEq(
                r.room[i],
                FixedPointMathLib.min(before.room[i], r.head),
                string.concat(
                    c.name, ": ", step, ", ", _legName(i), ": the room is what it was, within the lend budget"
                )
            );
            if (before.room[i] == 0 || before.room[i] >= r.head) continue;
            ++u.untouched;
            u.steps |= STEP_UNTOUCHED;
        }
    }

    function _tickRoomUnderALiftedLendBudget(RoomRun memory u) internal returns (uint256 room_) {
        uint256 snap = vm.snapshotState();
        factory.setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS, _tokens());
        (room_,) = _p().getAvailableLentOrder(u.ticks[0], u.side);
        vm.revertToStateAndDelete(snap);
    }

    function _assertWhatLimitsTheTickRoom(Case memory c, RoomRun memory u, Rooms memory r) internal {
        uint256 ceiling = _tickRoomUnderALiftedLendBudget(u);
        if (ceiling < r.head) {
            assertEq(
                r.room[0],
                ceiling,
                string.concat(c.name, ": under the lend budget left, the room on the tick is its own ceiling")
            );
            if (ceiling != 0) u.steps |= STEP_TICK_BOUND;
        } else {
            assertEq(
                r.room[0],
                r.head,
                string.concat(c.name, ": under the tick's own ceiling, the room on the tick is the lend budget left")
            );
            u.steps |= STEP_BUDGET_BOUND;
        }
    }

    function _roomsAcrossTheReserves(Case memory c, RoomRun memory u) internal returns (Ceilings memory k_) {
        Rooms memory r = _readRooms(u);
        _assertZeroLimitsAdmitNothing(c, u, r, "at the start");
        k_ = _learn(u, r);
        _assertWhatLimitsTheTickRoom(c, u, r);
        uint256 minted = _lpDeposit(1, 10);
        if (minted == 0) return k_;
        k_ = _relearnAfter(c, u, k_, 1, "after an LP deposit");
        if (!_lpWithdraw(minted)) return k_;
        k_ = _relearnAfter(c, u, k_, -1, "after an LP withdrawal");
        if (!_otherSwap(uint128(_reserveIn(!u.side) / 100), !u.side)) return k_;
        k_ = _relearnAfter(c, u, k_, 0, "after a swap");
        if (u.compared != 0) u.steps |= STEP_RESERVES;
    }

    function _markATickWhoseRoomANarrowerGroupGivesBack(RoomRun memory u) internal {
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(u.ticks[0], u.side);
        if (onTick != 0 || inRange != 0) return;
        uint256 snap = vm.snapshotState();
        factory.setTickRangeSize(DefaultPairConfig.TICK_RANGE_SIZE, _pairList());
        (uint256 narrowOnTick,) = _p().getAvailableLentOrder(u.ticks[0], u.side);
        vm.revertToStateAndDelete(snap);
        if (narrowOnTick != 0) u.steps |= STEP_GROUP_PAST_THE_CURVE_REACH;
    }

    function _roomsAcrossLentOrders(Case memory c, RoomRun memory u, Ceilings memory k) internal {
        uint128 size = 4 * _minOf(u.side) + 3;
        uint256 amount = _roomAt(u.side, u.ticks[0]) / 3;
        if (amount < size) {
            _markATickWhoseRoomANarrowerGroupGivesBack(u);
            return;
        }
        bool ok;
        uint128 rested;
        (ok, u.bobId, rested) = _placeStrict(bob, u.side, uint128(amount), u.ticks[0], true);
        assertTrue(ok, string.concat(c.name, ": a lent order of a third of the room is admitted"));
        (u.onTick, u.steps) = (rested, u.steps | STEP_ORDER);
        _assertFollows(c, u, k, "after a lent order rests on the tick");
        if (!u.hasSibling) return;
        amount = _roomAt(u.side, u.ticks[1]) / 2;
        if (amount < size) return;
        (ok, u.carolId, rested) = _placeStrict(carol, u.side, uint128(amount), u.ticks[1], true);
        assertTrue(ok, string.concat(c.name, ": a lent order of half the room of a tick of the same group is admitted"));
        (u.onSibling, u.steps) = (rested, u.steps | STEP_SIBLING);
        _assertFollows(c, u, k, "after a lent order rests on a tick of the same group");
    }

    function _roomsAcrossLends(Case memory c, RoomRun memory u, Ceilings memory k) internal {
        Rooms memory before = _readRooms(u);
        (bool lent,) = _lend(theLender, u.side, before.head / 2);
        if (lent) {
            _assertOnlyTheLendBudgetMoved(
                c, u, before, _assertFollows(c, u, k, "after a plain lend"), "after a plain lend"
            );
            u.steps |= STEP_LEND;
        }
        before = _readRooms(u);
        if (u.hasLoan && _lendTheCollateral(u.loan)) {
            _assertOnlyTheLendBudgetMoved(
                c, u, before, _assertFollows(c, u, k, "after a collateral is lent"), "after a collateral is lent"
            );
            u.steps |= STEP_COLLATERAL;
        }
        if (lent && u.steps & STEP_UNTOUCHED == 0) _assertTheLendBudgetLeftIsEveryRoom(c, u);
        if (lent && _unlendAll(theLender, u.side)) {
            _assertFollows(c, u, k, "after the plain lend is unlent");
            u.steps |= STEP_UNLEND;
        }
    }

    function _assertTheLendBudgetLeftIsEveryRoom(Case memory c, RoomRun memory u) internal {
        Rooms memory r = _readRooms(u);
        for (uint256 i; i < 6; ++i) {
            assertTrue(
                r.room[i] == 0 || r.room[i] == r.head,
                string.concat(
                    c.name, ", ", _legName(i), ": no room was left under the lend budget, so the room is that budget"
                )
            );
        }
        u.steps |= STEP_BUDGET_EVERY_ROOM;
    }

    function _roomsAcrossADepositUnderTheOrders(Case memory c, RoomRun memory u, Ceilings memory k)
        internal
        returns (Ceilings memory k_)
    {
        if (_lpDeposit(1, 20) == 0) return k;
        k_ = _relearnAfter(c, u, k, 1, "after an LP deposit under the resting lent orders");
        assertEq(
            _value(u.bobId).principal,
            u.onTick,
            string.concat(c.name, ": the lent order still counts for the principal it rested")
        );
    }

    function _roomsAcrossExits(Case memory c, RoomRun memory u, Ceilings memory k) internal {
        factory.setUtilizationFee(0, 10_000, _pairList());
        factory.setDynamicFee(0, 0, _pairList());
        _setShares(ShareRow({ lent: WHOLE, nonLent: WHOLE }));
        _assertFollows(c, u, k, "after the fees are set flat");
        if (u.onSibling != 0) {
            if (!_assertACancelThenAWholeFillGiveTheRoomBack(c, u, k, true)) return;
            k = _learn(u, _readRooms(u));
        }
        _assertACancelThenAWholeFillGiveTheRoomBack(c, u, k, false);
    }

    function _assertACancelThenAWholeFillGiveTheRoomBack(Case memory c, RoomRun memory u, Ceilings memory k, bool group)
        internal
        returns (bool filled_)
    {
        uint256 rested = group ? u.onSibling : u.onTick;
        uint256 snap = vm.snapshotState();
        (bool ok,,) = _tryCancel(group ? carol : bob, group ? u.carolId : u.bobId, 0, true);
        if (ok) {
            if (group) u.onSibling = 0;
            else u.onTick = 0;
            _assertFollows(
                c,
                u,
                k,
                group
                    ? "after the lent order of the same group is cancelled"
                    : "after the lent order of the tick is cancelled"
            );
            u.steps |= group ? STEP_GROUP_CANCEL : STEP_CANCEL;
        }
        vm.revertToStateAndDelete(snap);
        if (group) u.onSibling = rested;
        else u.onTick = rested;
        if (ok) filled_ = _assertAWholeFillGivesTheRoomBack(c, u, group);
    }

    function _assertAWholeFillGivesTheRoomBack(Case memory c, RoomRun memory u, bool group)
        internal
        returns (bool filled_)
    {
        int24 tick = u.ticks[group ? 1 : 0];
        uint128 budget = _budget(u.side, group ? u.onSibling : u.onTick, tick);
        uint256 snap = vm.snapshotState();
        Rooms memory twin = _roomsAfterTheSameFillOfASimpleOrder(c, u, group, budget);
        vm.revertToStateAndDelete(snap);
        _fillTickLogged(u.side, tick, budget);
        if (!_value(group ? u.carolId : u.bobId).closed) return false;
        if (group) u.onSibling = 0;
        else u.onTick = 0;
        _assertTheRoomsOfTheTwin(
            c,
            _readRooms(u),
            twin,
            group
                ? "after the lent order of the same group is filled whole"
                : "after the lent order of the tick is filled whole"
        );
        u.steps |= group ? STEP_GROUP_FILL : STEP_FILL;
        filled_ = true;
    }

    function _roomsAfterTheSameFillOfASimpleOrder(Case memory c, RoomRun memory u, bool group, uint128 budget)
        internal
        returns (Rooms memory twin_)
    {
        uint256 rested = group ? u.onSibling : u.onTick;
        (bool ok,,) = _tryCancel(group ? carol : bob, group ? u.carolId : u.bobId, 0, true);
        assertTrue(ok, string.concat(c.name, ": arrangement, the lent order is cancelled for its twin"));
        (ok,,) = _placeStrict(group ? carol : bob, u.side, uint128(rested), u.ticks[group ? 1 : 0], false);
        assertTrue(ok, string.concat(c.name, ": arrangement, the same order, not lent, rests on the tick"));
        (, Fill memory f,) = _fillTickLogged(u.side, u.ticks[group ? 1 : 0], budget);
        assertEq(f.filledInput, rested, string.concat(c.name, ": arrangement, the fill takes the simple order whole"));
        twin_ = _readRooms(u);
    }

    function _assertTheRoomsOfTheTwin(Case memory c, Rooms memory r, Rooms memory twin, string memory step) internal {
        assertEq(
            r.reserve0, twin.reserve0, string.concat(c.name, ": ", step, ": arrangement, the twin's token0 reserve")
        );
        assertEq(
            r.reserve1, twin.reserve1, string.concat(c.name, ": ", step, ": arrangement, the twin's token1 reserve")
        );
        assertEq(
            r.head,
            twin.head,
            string.concat(c.name, ": ", step, ": the lend budget left is what the same fill of a simple order leaves")
        );
        for (uint256 i; i < 6; ++i) {
            assertEq(
                r.room[i],
                twin.room[i],
                string.concat(
                    c.name, ": ", step, ", ", _legName(i), ": the room is what the same fill of a simple order leaves"
                )
            );
        }
        _check(string.concat(c.name, ": ", step));
    }

    function _seededRoomRow(uint256 seed) internal pure returns (RoomRow memory row_) {
        CapRow memory caps = _seededCaps(seed);
        if ((seed >> 200) % 4 != 0) {
            caps.factor = uint32(bound(seed >> 120, 1000, FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS));
            caps.perTick = uint32(bound(seed >> 140, 2000, FactoryConstants.MAX_BORROW_PER_TICK_BPS));
            caps.perRange = uint32(bound(seed >> 160, 500, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS));
        }
        row_ = RoomRow({
            factor: caps.factor,
            perTick: caps.perTick,
            perRange: caps.perRange,
            rangeSize: caps.rangeSize,
            lendFactor: uint32(
                (seed >> 204) % 4 == 0
                    ? _edge(seed >> 180, 0, PairConstants.MAX_LEND_FACTOR_BPS)
                    : bound(seed >> 180, 5000, PairConstants.MAX_LEND_FACTOR_BPS)
            )
        });
    }

    function _lentOrderRoomCase(Case memory c, RoomRow memory row)
        internal
        returns (uint256 steps_, uint256 drift_, uint256 untouched_, uint256 spread_)
    {
        RoomRun memory u = _arrangeRooms(c, row);
        Ceilings memory k = _roomsAcrossTheReserves(c, u);
        _roomsAcrossLentOrders(c, u, k);
        _roomsAcrossLends(c, u, k);
        if (u.onTick != 0) {
            k = _roomsAcrossADepositUnderTheOrders(c, u, k);
            _roomsAcrossExits(c, u, k);
        }
        (steps_, drift_, untouched_, spread_) = (u.steps, u.drift, u.untouched, u.spread);
    }

    function _receiveTheProceeds(Case memory c, Resting memory r) internal returns (uint256 paid_) {
        uint256 before = _token(!c.inputIsToken0).balanceOf(bob);
        bool ok;
        if (r.kind == LIQUIDITY) (ok,,) = _tryClose(bob, r.tick, 1e18);
        else (ok,,) = _tryCollect(bob, r.id);
        assertTrue(ok, string.concat(c.name, ": the proceeds of a filled order are never refused"));
        paid_ = _token(!c.inputIsToken0).balanceOf(bob) - before;
    }

    function _takePartAtTheTickPrice(Case memory c, Resting memory r, uint24 share, bool whole, Take memory sum)
        internal
    {
        Take memory t = _take(
            c,
            r,
            whole
                ? _budget(c.inputIsToken0, r.rested, r.tick)
                : uint128(_atTickPrice(c.inputIsToken0, r.rested, r.tick) / 2)
        );
        assertTrue(t.ok, string.concat(c.name, ": arrangement, the fill lands"));
        assertEq(
            t.makerOutput,
            _atTickPrice(c.inputIsToken0, t.filledInput, r.tick),
            string.concat(c.name, ": the maker is credited the tick price, rounded down to the smallest unit")
        );
        if (share == 0) {
            assertEq(t.makerFee, 0, string.concat(c.name, ": a zero share adds nothing to the tick price"));
        }
        sum.filledInput += t.filledInput;
        sum.makerOutput += t.makerOutput;
        sum.makerFee += t.makerFee;
    }

    function _wholeFillPaysTheTickPrice(Case memory c, uint8 kind, uint24 share, uint256 parts)
        internal
        returns (uint256 short_, uint256 fee_, uint256 left_)
    {
        Resting memory r = _rest(c, kind);
        assertTrue(r.ok, string.concat(c.name, ": arrangement, the order rests"));
        _setShares(ShareRow({ lent: share, nonLent: share }));
        Take memory sum;
        for (uint256 part = parts; part != 0; --part) {
            _takePartAtTheTickPrice(c, r, share, part == 1, sum);
        }
        (fee_, left_) = (sum.makerFee, r.rested - sum.filledInput);
        assertLe(
            left_,
            parts - 1,
            string.concat(c.name, ": the fills take the whole order, one raw unit a partial fill aside")
        );
        sum.owed = _owed(c, r);
        assertLe(
            sum.owed,
            sum.makerOutput + sum.makerFee,
            string.concat(c.name, ": the maker is never owed above the tick price and its fee part")
        );
        short_ = sum.makerOutput + sum.makerFee - sum.owed;
        assertEq(_receiveTheProceeds(c, r), sum.owed, string.concat(c.name, ": the maker receives what it is owed"));
        _check(string.concat(c.name, ": after the proceeds are paid"));
    }

    function _flag(bool on) internal pure returns (uint256 flag_) {
        flag_ = on ? 1 : 0;
    }

    function _lendFactorRow(uint256 r) internal pure returns (uint32 factor_) {
        uint32[FACTOR_ROWS] memory rows = [uint32(0), 5000, 10_000, 25_000, PairConstants.MAX_LEND_FACTOR_BPS];
        factor_ = rows[r];
    }

    function _runCase(uint8 what, uint256 a, uint256 b, uint256 d) internal returns (uint256[4] memory r_) {
        uint256 frame = FrameMemory.mark();
        uint256 snap = vm.snapshotState();
        r_ = _dispatch(what, a, b, d);
        (uint256 r0, uint256 r1, uint256 r2, uint256 r3) = (r_[0], r_[1], r_[2], r_[3]);
        vm.revertToStateAndDelete(snap);
        FrameMemory.release(frame);
        r_ = [r0, r1, r2, r3];
    }

    function _dispatch(uint8 what, uint256 a, uint256 b, uint256 d) internal returns (uint256[4] memory r_) {
        if (what == K_LENT_ROOM) {
            (r_[0], r_[1], r_[2], r_[3]) = _lentOrderRoomCase(_case(a), _roomRow(b));
            return r_;
        }
        if (what == K_PRICE_PAID) {
            (r_[0], r_[1], r_[2]) = _wholeFillPaysTheTickPrice(_case(a), uint8(b & 0xff), uint24(d), b >> 8);
            return r_;
        }
        if (what <= K_LIQUIDITY_VS_SIMPLE) return _runFeeCase(what, a, b, d);
        if (what <= K_SMALL_FILLS) return _runMinimumCase(what, a, b, d);
        if (what <= K_ZERO_LEND_RATIO) return _runRatioCase(what, a, b, d);
        if (what <= K_CLOSED_DOORS) return _runPlacementCase(what, a, b);
        return _runInterestCase(what, a, b, d);
    }

    function _runFeeCase(uint8 what, uint256 a, uint256 b, uint256 d) internal returns (uint256[4] memory r_) {
        Case memory c = _case(a);
        if (what == K_FEE_TABLE) {
            FeeRow memory fee = _feeRow(b);
            (r_[0], r_[1]) = _fillAtEveryShare(c, uint8(d), fee);
            r_[2] = fee.lp;
        } else if (what == K_FEE_CHANGE) {
            r_[0] = _flag(_feeChangeBetweenTwoFills(c, uint8(b), d == 1));
        } else if (what == K_FEE_BASE_ONLY) {
            r_[0] = _flag(_makerFeeIgnoresTheDynamicParts(c, uint8(b)));
        } else if (what == K_FLIPS) {
            _setSwapFees(_feeRow(b));
            ShareRow memory sh = _shareRow((a + b) % SHARE_ROWS);
            _setShares(sh);
            bool paid = _liquidityOrderFlipsAtTheSamePrice(c);
            assertEq(paid, sh.nonLent != 0, string.concat(c.name, ": the position is paid the non-lent share"));
            r_[0] = _flag(paid);
        } else if (what == K_SWAP_VS_FILL) {
            _setShares(_shareRow(b));
            r_[0] = _flag(_swapFillPaysWhatFillTickPays(c));
        } else {
            _setShares(_shareRow(b));
            if (d == 0) _liquidityOrderEarnsWhatASimpleOrderEarns(c);
            else _twoDepositorsShareByDeposit(c);
        }
    }

    function _runMinimumCase(uint8 what, uint256 a, uint256 b, uint256 d) internal returns (uint256[4] memory r_) {
        Case memory c = _case(a);
        if (what == K_MINIMUM) {
            (bool placed, bool refused) = _orderUnderARaisedMinimum(c, d == 1, b);
            if (d == 0) {
                assertEq(
                    refused,
                    b >= 3,
                    string.concat(c.name, ": a partial cancel is refused once the minimum is above the order")
                );
            }
            (r_[0], r_[1]) = (_flag(placed), _flag(refused));
        } else if (what == K_LIQUIDITY_MINIMUM) {
            bool rests = _liquidityOrderUnderAProceedsMinimum(c, b);
            assertEq(
                rests,
                b < 3,
                string.concat(c.name, ": the proceeds rest for sale exactly while the minimum is not above them")
            );
            r_[0] = _flag(rests);
        } else {
            (bool lowered, bool rested) = _smallFillsUnderALoweredMinimum(c);
            if (lowered) {
                assertTrue(
                    rested, string.concat(c.name, ": small fills rest for sale once the minimum is lowered under them")
                );
            }
            (r_[0], r_[1]) = (_flag(lowered), _flag(rested));
        }
    }

    function _runRatioCase(uint8 what, uint256 a, uint256 b, uint256 d) internal returns (uint256[4] memory r_) {
        if (what == K_ZERO_LEND_RATIO) {
            (Exits memory swapped, bool overCap) = _lentExitsAtAZeroLendRatioAfterAReserveSwap(_case(a));
            (r_[0], r_[1], r_[2]) = (swapped.resting, swapped.byHand, swapped.filled);
            r_[3] = swapped.orders + (overCap ? uint256(1) << 128 : 0);
            return r_;
        }
        Case memory c = _rowCase(a, b);
        RatioRow memory row = _ratioRow(b);
        if (what == K_SIMPLE_RATIOS) {
            if (d == 0) factory.setInterestRates(_interestRow(b % INTEREST_ROWS), _tokens());
            r_[0] = _flag(_simpleOrderExitsUnder(c, row, d == 1));
        } else if (what == K_LIQUIDITY_RATIOS) {
            factory.setInterestRates(_interestRow(b % INTEREST_ROWS), _tokens());
            r_[0] = _flag(_liquidityOrderClosesUnder(c, row, b % 2 == 0));
        } else if (what == K_COLLECT_RATIOS) {
            factory.setInterestRates(_interestRow(b % INTEREST_ROWS), _tokens());
            (bool filled, bool stressed) = _filledOrderCollectsUnder(c, a % 2 == 1, row, b % 2 == 1);
            (r_[0], r_[1]) = (_flag(filled), _flag(stressed));
        } else if (what == K_LENT_RATIOS) {
            (r_[0], r_[1], r_[2]) = _lentRatioCase(c, row, d == 1);
        } else if (what == K_LENT_VS_UNLEND) {
            r_[0] = _lentCancelFollowsTheUnlendRule(c, row, d % 2 == 1, d < 2 ? 100 : 60);
        } else {
            (Exits memory x, Exits memory roomed) = _lentFillTakesWhatHandCancelPaysUnder(c, row, d == 1);
            (r_[0], r_[1], r_[2], r_[3]) = (x.resting, roomed.filled, x.filled, x.orders);
        }
    }

    function _lentRatioCase(Case memory c, RatioRow memory row, bool changeAfter)
        internal
        returns (uint256 placed_, uint256 rehomed_, uint256 grown_)
    {
        if (changeAfter) {
            (bool placed, bool rehomed, bool grown) = _lentOrderCancelsAfterAChange(c, row);
            return (_flag(placed), _flag(rehomed), _flag(grown));
        }
        _setRatios(row);
        (bool wasRehomed, bool wasGrown) = _lentCancelPaysCashOrShares(c, 100);
        (placed_, rehomed_, grown_) = (_flag(wasRehomed || wasGrown), _flag(wasRehomed), _flag(wasGrown));
    }

    function _runPlacementCase(uint8 what, uint256 a, uint256 b) internal returns (uint256[4] memory r_) {
        Case memory c = _case(a);
        if (what == K_LEND_FACTOR) {
            uint32 factor = _lendFactorRow(b);
            uint256 snap = vm.snapshotState();
            factory.setLendFactor(factor, _tokens());
            r_[1] = _flag(_lentCollateralUsesTheSameBudget(c));
            vm.revertToStateAndDelete(snap);
            r_[0] = _flag(_sharedBudgetAtFactor(c, factor));
        } else if (what == K_FACTOR_LOWERED) {
            r_[0] = _flag(_factorLoweredUnderTheLent(c));
        } else if (what == K_TICK_CAPS) {
            (uint8 binding, bool whole, bool placed) = _placementAtTheTickCaps(c, _capRow(b));
            (r_[0], r_[1], r_[2]) = (binding, _flag(whole), _flag(placed));
        } else {
            r_[0] = _flag(_restingLentOrderOutlivesClosedDoors(c));
        }
    }

    function _runInterestCase(uint8 what, uint256 a, uint256 b, uint256 d) internal returns (uint256[4] memory r_) {
        if (what == K_FILL_TICKS) {
            (r_[0], r_[1]) = _swapFillsUpToTheTickCap(_case(a), uint16(b), uint16(d));
            return r_;
        }
        Case memory c = _rowCase(a, b);
        if (what == K_INTEREST_CANCEL) {
            factory.setInterestRates(_interestRow(b), _tokens());
            (bool rehomed, bool grown) = _lentCancelPaysCashOrShares(c, a % 2 == 0 ? 100 : 60);
            if (b == 0) assertFalse(grown, string.concat(c.name, ": no rate, no interest"));
            (r_[0], r_[1]) = (_flag(rehomed), _flag(grown));
        } else if (what == K_INTEREST_FILLED) {
            factory.setInterestRates(_interestRow(b), _tokens());
            (bool whole, bool fee, bool pending) = _filledOrderPaysItsTickPrice(c, true);
            (r_[0], r_[1]) = (_flag(whole || fee), _flag(pending));
        } else {
            (bool placed, bool earned) = _lentOrderEarnsAtTheRateSetUnderIt(c, _interestRow(b));
            if (b == 0) assertFalse(earned, string.concat(c.name, ": no rate, no interest from then on"));
            (r_[0], r_[1]) = (_flag(placed), _flag(earned));
        }
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersSettingsTest is HumanSpecOrdersSettingsFixture {
    function _draw(string memory rule, bool exercised) internal {
        string memory drawnKey = string.concat("HS_DRAWN_", rule);
        string memory doneKey = string.concat("HS_DONE_", rule);
        uint256 drawn = vm.envOr(drawnKey, uint256(0)) + 1;
        uint256 done = vm.envOr(doneKey, uint256(0)) + (exercised ? 1 : 0);
        vm.setEnv(drawnKey, vm.toString(drawn));
        vm.setEnv(doneKey, vm.toString(done));
        console2.log(string.concat("HS|draws|", rule, "|drawn|exercised"), drawn, done);
    }

    function _feeTable(uint8 kind) internal returns (uint256 measured_) {
        for (uint256 i; i < 2 * CURVES; ++i) {
            uint256[FEE_ROWS] memory wholeFee;
            uint256[FEE_ROWS] memory output;
            uint256[FEE_ROWS] memory lp;
            for (uint256 row; row < FEE_ROWS; ++row) {
                uint256[4] memory r = _runCase(K_FEE_TABLE, i, row, kind);
                (wholeFee[row], output[row], lp[row]) = (r[0], r[1], r[2]);
                if (r[1] != 0) ++measured_;
            }
            for (uint256 row; row < FEE_ROWS; ++row) {
                if (output[row] == 0 || output[row] != output[1]) continue;
                assertApproxEqAbs(
                    wholeFee[row] * lp[1],
                    wholeFee[1] * lp[row],
                    FixedPointMathLib.max(lp[1], lp[row]),
                    string.concat(
                        "the whole base fee follows the LP swap fee, shape ",
                        vm.toString(i),
                        ", fee row ",
                        vm.toString(row)
                    )
                );
            }
        }
    }

    function test_settings_everyBoundUsedHereIsTheOneTheFactoryEnforces() public {
        _defaultCase(true);
        IUniPoolPair[] memory list = _pairList();
        factory.setMakerFees(WHOLE, WHOLE, list);
        vm.expectRevert();
        factory.setMakerFees(WHOLE + 1, 0, list);
        vm.expectRevert();
        factory.setMakerFees(0, WHOLE + 1, list);
        factory.setBorrowLimitBps(9999, list);
        vm.expectRevert();
        factory.setBorrowLimitBps(10_000, list);
        factory.setLendBorrowBps(10_000, list);
        vm.expectRevert();
        factory.setLendBorrowBps(10_001, list);
        factory.setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS, _tokens());
        vm.expectRevert();
        factory.setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS + 1, _tokens());
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, list);
        vm.expectRevert();
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS + 1, list);
        factory.setMaxBorrowPerTickAndRange(
            FactoryConstants.MAX_BORROW_PER_TICK_BPS, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS, list
        );
        vm.expectRevert();
        factory.setMaxBorrowPerTickAndRange(FactoryConstants.MAX_BORROW_PER_TICK_BPS + 1, 0, list);
        vm.expectRevert();
        factory.setMaxBorrowPerTickAndRange(0, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS + 1, list);
        factory.setTickRangeSize(1, list);
        factory.setTickRangeSize(TickMath.MAX_RANGE_SIZE, list);
        vm.expectRevert();
        factory.setTickRangeSize(0, list);
        vm.expectRevert();
        factory.setTickRangeSize(TickMath.MAX_RANGE_SIZE + 1, list);
        factory.setFillTicks(0, 1, list);
        factory.setFillTicks(PairConstants.HARD_MAX_FILL_TICKS, PairConstants.HARD_MAX_FILL_TICKS, list);
        vm.expectRevert();
        factory.setFillTicks(0, 0, list);
        vm.expectRevert();
        factory.setFillTicks(2, 1, list);
        vm.expectRevert();
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS + 1, list);
        uint128 floor0 = _minFloor(true);
        factory.setMinTokenAmount(true, floor0, list);
        factory.setMinTokenAmount(true, type(uint128).max, list);
        vm.expectRevert();
        factory.setMinTokenAmount(true, floor0 - 1, list);
        _setSwapFees(_feeRow(0));
        _setSwapFees(_feeRow(2));
        (uint24 lp, uint24 protocol, uint24 burn) = _p().getFeesPips();
        vm.expectRevert();
        factory.setFees(lp + 1, protocol, burn, 0, 0, 0, 0, list);
        vm.expectRevert();
        factory.setFees(0, protocol, burn, 0, 0, 0, 0, list);
        factory.setInterestRates(_interestRow(2), _tokens());
        factory.setInterestRates(_interestRow(0), _tokens());
        InterestParams memory p = _interestRow(2);
        p.interestRateAddBps = 1;
        vm.expectRevert();
        factory.setInterestRates(p, _tokens());
        p = _interestRow(2);
        p.protocolInterestFeePips += 1;
        vm.expectRevert();
        factory.setInterestRates(p, _tokens());
        p = _interestRow(2);
        p.optimalPointBps = 0;
        vm.expectRevert();
        factory.setInterestRates(p, _tokens());
        p.optimalPointBps = 10_000;
        vm.expectRevert();
        factory.setInterestRates(p, _tokens());
    }

    function test_settings_simpleOrder_fillPaysTheTickPricePlusItsShareOfTheBaseFee_everyShareAndFee_everyCurve()
        public
    {
        uint256 measured = _feeTable(SIMPLE);
        console2.log("HS|fee-share|simple orders, shape and fee rows measured", measured);
        assertEq(measured, 2 * CURVES * FEE_ROWS, "a simple order was filled on every shape at every fee");
    }

    function test_settings_lentOrder_fillPaysTheTickPricePlusItsShareOfTheBaseFee_everyShareAndFee_everyCurve() public {
        uint256 measured = _feeTable(LENT);
        console2.log("HS|fee-share|lent orders, shape and fee rows measured", measured);
        assertGe(measured, CURVES * FEE_ROWS, "a lent order was filled on at least half the shapes at every fee");
    }

    function test_settings_liquidityOrder_fillPaysTheTickPricePlusItsShareOfTheBaseFee_everyShareAndFee_everyCurve()
        public
    {
        uint256 measured = _feeTable(LIQUIDITY);
        console2.log("HS|fee-share|liquidity orders, shape and fee rows measured", measured);
        assertEq(measured, 2 * CURVES * FEE_ROWS, "a liquidity order was filled on every shape at every fee");
    }

    function testFuzz_settings_fill_paysTheTickPricePlusTheMakersShareOfTheBaseFee(uint256 seed) public {
        seed = _mix(seed);
        _draw("FILL_SHARE", _seededFill(seed));
    }

    function test_settings_fill_aFeeChangeBetweenTwoFillsLeavesTheFirstFillAsItWas_everyCurve() public {
        uint256 measured;
        for (uint256 i; i < 2 * CURVES; ++i) {
            for (uint256 kind; kind < 3; ++kind) {
                for (uint256 raise; raise < 2; ++raise) {
                    measured += _runCase(K_FEE_CHANGE, i, kind, raise)[0];
                }
            }
        }
        console2.log("HS|fee-change-between-fills|orders filled twice across a fee change, out of 120", measured);
        assertGe(measured, 80, "orders were filled twice across a fee change on most shapes");
    }

    function test_settings_fill_theMakersPartIgnoresTheDynamicAndUtilizationFees_everyCurve() public {
        uint256 dearer;
        for (uint256 i; i < 2 * CURVES; ++i) {
            for (uint256 kind; kind < 3; ++kind) {
                dearer += _runCase(K_FEE_BASE_ONLY, i, kind, 0)[0];
            }
        }
        console2.log("HS|fee-base-only|fills compared", 2 * CURVES * 3);
        console2.log("HS|fee-base-only|fills the dynamic parts made dearer for the taker", dearer);
        assertGe(dearer, 1, "the dynamic parts were charged on at least one fill");
    }

    function test_settings_liquidityOrder_flipsAtItsTickPriceWithItsFee_everyShareAndFee_everyCurve() public {
        uint256 feePaid;
        for (uint256 i; i < 2 * CURVES; ++i) {
            for (uint256 row; row < FEE_ROWS; ++row) {
                feePaid += _runCase(K_FLIPS, i, row, 0)[0];
            }
        }
        console2.log("HS|liquidity-flip-settings|positions flipped three times", 2 * CURVES * FEE_ROWS);
        console2.log("HS|liquidity-flip-settings|positions paid a fee part", feePaid);
    }

    function testFuzz_settings_liquidityOrder_flipsAtItsTickPriceWithItsFee(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        _setSwapFees(_seededFee(seed >> 8));
        ShareRow memory sh =
            ShareRow({ lent: uint24(_edge(seed >> 124, 0, WHOLE)), nonLent: uint24(_edge(seed >> 150, 0, WHOLE)) });
        _setShares(sh);
        bool paid = _liquidityOrderFlipsAtTheSamePrice(c);
        if (sh.nonLent == 0) assertFalse(paid, string.concat(c.name, ": a zero share adds nothing to the proceeds"));
        _draw("LIQUIDITY_FLIP", true);
    }

    function test_settings_sameResult_swapFillPaysWhatATickFillPays_everyShare_everyCurve() public {
        uint256 compared;
        for (uint256 i; i < 2 * CURVES; ++i) {
            for (uint256 row; row < SHARE_ROWS; ++row) {
                compared += _runCase(K_SWAP_VS_FILL, i, row, 0)[0];
            }
        }
        console2.log("HS|swap-vs-filltick-settings|shape and share rows compared", compared);
        assertGe(compared, CURVES * SHARE_ROWS, "a swap reached the order on at least half the rows");
    }

    function test_settings_liquidityOrder_earnsWhatASimpleOrderEarns_andDepositorsShareByDeposit_everyShare_everyCurve()
        public
    {
        for (uint256 i; i < 2 * CURVES; ++i) {
            for (uint256 row; row < SHARE_ROWS; ++row) {
                for (uint256 which; which < 2; ++which) {
                    _runCase(K_LIQUIDITY_VS_SIMPLE, i, row, which);
                }
            }
        }
        console2.log("HS|liquidity-vs-simple-settings|cases compared", 2 * CURVES * SHARE_ROWS * 2);
    }

    function testFuzz_settings_sameResult_swapFillPaysWhatATickFillPays_atAnyShareAndFee(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        _setSwapFees(_seededFee(seed >> 8));
        _setShares(
            ShareRow({ lent: uint24(_edge(seed >> 124, 0, WHOLE)), nonLent: uint24(_edge(seed >> 150, 0, WHOLE)) })
        );
        _draw("SWAP_VS_FILLTICK", _swapFillPaysWhatFillTickPays(c));
    }

    function testFuzz_settings_liquidityOrder_earnsWhatASimpleOrderEarns_atAnyShareAndFee(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        _setSwapFees(_seededFee(seed >> 8));
        _setShares(
            ShareRow({ lent: uint24(_edge(seed >> 124, 0, WHOLE)), nonLent: uint24(_edge(seed >> 150, 0, WHOLE)) })
        );
        if ((seed >> 200) % 2 == 0) _liquidityOrderEarnsWhatASimpleOrderEarns(c);
        else _twoDepositorsShareByDeposit(c);
        _draw("LIQUIDITY_VS_SIMPLE", true);
    }

    function test_settings_simpleOrder_exitsAndFillsWhateverTheMinimumBecomes_everyCurve() public {
        uint256 refused;
        for (uint256 i; i < 2 * CURVES; ++i) {
            for (uint256 row; row < MIN_ROWS; ++row) {
                refused += _runCase(K_MINIMUM, i, row, 0)[1];
            }
        }
        console2.log("HS|minimum|simple orders whose partial cancel was refused", refused);
    }

    function test_settings_lentOrder_exitsAndFillsWhateverTheMinimumBecomes_everyCurve() public {
        uint256 placed;
        uint256 refused;
        for (uint256 i; i < 2 * CURVES; ++i) {
            for (uint256 row; row < MIN_ROWS; ++row) {
                uint256[4] memory r = _runCase(K_MINIMUM, i, row, 1);
                placed += r[0];
                refused += r[1];
            }
        }
        console2.log("HS|minimum|lent orders placed", placed);
        console2.log("HS|minimum|lent orders whose partial cancel was refused", refused);
        assertGe(placed, CURVES * MIN_ROWS, "a lent order rested on at least half the rows");
    }

    function testFuzz_settings_order_exitsAndFillsWhateverTheMinimumBecomes(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        bool lent = (seed >> 130) % 2 == 0;
        bool side = c.inputIsToken0;
        int24 tick = _restTick(side, c.away);
        (bool ok, uint256 id, uint128 rested) = _placeStrict(bob, side, c.amount, tick, lent);
        if (!ok) {
            _draw("MINIMUM", false);
            return;
        }
        uint128 min = uint128(_edge(seed >> 132, _minFloor(side), 4 * uint256(rested)));
        if ((seed >> 250) % 8 == 0) min = type(uint128).max;
        _setMin(side, min);
        _assertExitsAndFillsUnderTheMinimum(c, id, tick, lent, rested, min);
        _draw("MINIMUM", true);
    }

    function test_settings_liquidityOrder_restsItsProceedsWhenTheyReachTheMinimum_andAlwaysCloses_everyCurve() public {
        uint256 rests;
        for (uint256 i; i < 2 * CURVES; ++i) {
            for (uint256 row; row < MIN_ROWS; ++row) {
                rests += _runCase(K_LIQUIDITY_MINIMUM, i, row, 0)[0];
            }
        }
        console2.log("HS|liquidity-min|rows where the proceeds rest for sale", rests);
        console2.log("HS|liquidity-min|rows where the proceeds wait aside", 2 * CURVES * MIN_ROWS - rests);
    }

    function test_settings_liquidityOrder_smallFillsRestForSale_onceTheMinimumIsLoweredUnderThem_everyCurve() public {
        uint256 lowered;
        uint256 rests;
        for (uint256 i; i < 2 * CURVES; ++i) {
            uint256[4] memory r = _runCase(K_SMALL_FILLS, i, 0, 0);
            lowered += r[0];
            rests += r[1];
        }
        console2.log("HS|liquidity-min-lowered|shapes where the minimum could be lowered", lowered);
        console2.log("HS|liquidity-min-lowered|shapes where the three small fills rest for sale", rests);
        console2.log("HS|liquidity-min-lowered|shapes where they still wait aside", 2 * CURVES - rests);
    }

    function test_settings_liquidityOrder_proceedsOfAWholeFillWaitAside_onceTheMinimumIsRaisedAboveThem_defaultSettings()
        public
    {
        Case memory c = _defaultCase(true);
        Aside memory a = _wholeFillUnderARaisedMinimumWaitsAside(c);
        console2.log("HS|min-raised|deposited", uint256(c.amount));
        console2.log("HS|min-raised|minimum of the token received", a.min);
        console2.log("HS|min-raised|received at the tick price", a.received);
        console2.log("HS|min-raised|waiting aside", a.aside);
        assertEq(c.amount, 5_000_000_000_000_000_012_345, "arrangement: Bob deposits 5 000");
        assertEq(a.min, 5_134_142_949_917_572_653_216, "the minimum of the token received is raised to 5 134.14");
        assertEq(a.received, 2_567_071_474_958_786_326_608, "the whole fill pays 2 567.07, the tick price");
        assertEq(a.aside, 2_567_071_474_958_786_326_608, "and all 2 567.07 wait aside");
    }

    function test_settings_liquidityOrder_proceedsOfAWholeFillWaitAside_onceTheMinimumIsRaisedAboveThem_everyCurve()
        public
    {
        for (uint256 i; i < 2 * CURVES; ++i) {
            _wholeFillUnderARaisedMinimumWaitsAside(_case(i));
        }
    }

    function test_settings_liquidityOrder_aPartialCloseMovesTheWholeTickAside_onceTheMinimumIsAboveWhatItLeaves_defaultSettings()
        public
    {
        Case memory c = _defaultCase(true);
        SharedCell memory s = _partialCloseUnderARaisedMinimum(c);
        console2.log("HS|min-raised-close|each deposited", uint256(c.amount));
        console2.log("HS|min-raised-close|minimum of the token deposited", uint256(_minOf(c.inputIsToken0)));
        console2.log("HS|min-raised-close|the two deposits less one hundredth of Carol's", s.rest);
        console2.log("HS|min-raised-close|Carol took out", s.took);
        console2.log("HS|min-raised-close|Bob still holds", s.bobHolds);
        console2.log("HS|min-raised-close|waiting aside", s.aside);
        assertEq(
            uint256(_minOf(c.inputIsToken0)),
            20_000_000_000_000_000_049_380,
            "the minimum of the token deposited is raised to 20 000, above the 10 000 on the tick"
        );
        assertEq(s.took, 50_000_000_000_000_000_123, "Carol takes out 50, one hundredth of her 5 000");
        assertEq(s.aside, 9_950_000_000_000_000_024_567, "the 9 950 left on the tick all wait aside");
        assertEq(s.rest, s.aside, "at the pair's own minimum the same 9 950 stayed for sale");
        assertEq(s.bobHolds, 5_000_000_000_000_000_012_345, "Bob still holds his 5 000");
    }

    function test_settings_liquidityOrder_aPartialCloseMovesTheWholeTickAside_onceTheMinimumIsAboveWhatItLeaves_everyCurve()
        public
    {
        for (uint256 i; i < 2 * CURVES; ++i) {
            _partialCloseUnderARaisedMinimum(_case(i));
        }
    }

    function _roomTally(uint256 row) internal returns (uint256[STEPS] memory tally_, uint256[3] memory worst_) {
        for (uint256 i; i < 2 * CURVES; ++i) {
            uint256[4] memory r = _runCase(K_LENT_ROOM, i, row, 0);
            for (uint256 b; b < STEPS; ++b) {
                if (r[0] & (1 << b) != 0) ++tally_[b];
            }
            if (r[1] > worst_[0]) worst_[0] = r[1];
            worst_[1] += r[2];
            if (r[3] > worst_[2]) worst_[2] = r[3];
        }
        console2.log("HS|lent-room|row", row);
        console2.log(
            "HS|lent-room|shapes: own ceiling read, reserves compared, order placed", tally_[0], tally_[1], tally_[2]
        );
        console2.log(
            "HS|lent-room|shapes: second order in the group, plain lend, lent collateral",
            tally_[3],
            tally_[4],
            tally_[5]
        );
        console2.log(
            "HS|lent-room|shapes: unlend, cancel, whole fill against its twin", tally_[6], tally_[7], tally_[8]
        );
        console2.log(
            "HS|lent-room|shapes: cancel and whole fill of the second order of the group", tally_[10], tally_[11]
        );
        console2.log("HS|lent-room|shapes and rooms a lend left untouched under the lend budget", tally_[9], worst_[1]);
        console2.log(
            "HS|lent-room|shapes: the lend budget left limits the tick, the lend budget left is every room",
            tally_[12],
            tally_[13]
        );
        console2.log("HS|lent-room|shapes: a group past the curve's reach leaves its tick no room", tally_[14]);
        console2.log("HS|lent-room|largest drift from the reserves' own move, parts per trillion", worst_[0]);
        console2.log("HS|lent-room|largest spread of one group read from two ticks, parts per trillion", worst_[2]);
    }

    function test_settings_lentOrder_roomIsTheTickCeilingOrTheLendBudgetLeft_followsTheReservesAndTheLentOrdersOnly_atEveryFactorAndTickLimit_everyCurve()
        public
    {
        for (uint256 row; row < ROOM_ROWS; ++row) {
            (uint256[STEPS] memory tally, uint256[3] memory worst) = _roomTally(row);
            assertEq(tally[4], 2 * CURVES, "a plain lend was admitted on every shape");
            assertEq(tally[6], 2 * CURVES, "and unlent on every shape");
            assertEq(tally[7], tally[2], "every lent order placed on the tick was cancelled");
            assertEq(tally[8], tally[2], "and filled whole against its twin");
            assertEq(tally[10], tally[3], "every second lent order of the group was cancelled");
            assertEq(tally[11], tally[3], "and filled whole against its twin");
            assertLe(
                worst[0],
                row == 2 ? 50_000_000 : row == 7 ? 20_000 : 10_000,
                "an LP deposit or withdrawal moves the ceiling as it moves the reserve, to the measured grain"
            );
            assertLe(worst[2], 4_000_000, "one group read from two ticks agrees to four parts per million");
            assertEq(
                tally[14],
                row == 6 ? 2 : 0,
                "only the widest group reaches past the curve, on the two shortest-reach shapes: neither it nor its tick gets room"
            );
            if (row == 0 || row == 2 || row == 4) {
                assertEq(tally[2], 0, "a zero factor, the smallest factor or a zero tick limit admits no lent order");
            }
            if (row == 1 || row == 3 || row == 5) {
                assertEq(
                    tally[0] + tally[12],
                    2 * CURVES,
                    "the room on the tick is its own ceiling or the lend budget left on every shape"
                );
                assertEq(
                    tally[0],
                    row == 1 ? 2 * CURVES : 2 * CURVES - 2,
                    "the tick's own ceiling limits the room on every shape but two at the largest factor or tick limit"
                );
                assertEq(tally[12], row == 1 ? 0 : 2, "and the lend budget left limits it on those two");
                assertEq(tally[1], 2 * CURVES, "and compared across the reserves on every shape");
                assertEq(tally[2], 2 * CURVES, "a lent order was placed on every shape");
                assertEq(tally[3], 2 * CURVES, "and a second one on a tick of the same group");
                assertGe(tally[5], 18, "a collateral was lent on nearly every shape");
                assertEq(
                    tally[9] + tally[13],
                    2 * CURVES,
                    "a lend left the rooms under the lend budget untouched, or that budget is every room, on every shape"
                );
                assertEq(
                    tally[13], row == 1 ? 0 : 1, "the lend budget left is every room on one shape of the largest ones"
                );
            }
            if (row == 6) {
                assertEq(
                    tally[2],
                    2 * CURVES - tally[14],
                    "at every upper bound a lent order was placed on every shape whose group stays within the curve's reach"
                );
            }
            if (row == 7) {
                assertEq(tally[2], 2 * CURVES, "with groups of one tick a lent order was placed on every shape");
                assertEq(tally[3], 0, "and no group holds a second tick");
                assertEq(tally[0], 8, "the lend budget, not the tick, is the limit on twelve shapes of twenty");
                assertEq(tally[12], 12, "the lend budget left limits the room on the tick on those twelve");
            }
        }
    }

    function testFuzz_settings_lentOrder_roomIsTheTickCeilingOrTheLendBudgetLeft_followsTheReservesAndTheLentOrdersOnly(uint256 seed)
        public
    {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        (uint256 steps,,,) = _lentOrderRoomCase(c, _seededRoomRow(seed >> 8));
        _draw("LENT_ROOM", steps & STEP_ORDER != 0);
    }

    function test_lentOrder_groupPastTheCurveReach_refusesANewPlacementOnATickWithDepth_aRestingOrderStillCancels()
        public
    {
        Case memory c = _case(9);
        RoomRow memory row = _roomRow(6);
        row.rangeSize = 40;
        RoomRun memory u = _arrangeRooms(c, row);
        int24 tick = u.ticks[0];
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, u.side);
        console2.log("HS|past-reach|groups of forty: room on the tick, on its group", onTick, inRange);
        assertGt(onTick, 0, "with groups of forty ticks the tick has room of its own");
        assertGt(inRange, 0, "and so does its group");
        (bool ok, uint256 id, uint128 rested) = _placeStrict(bob, u.side, uint128(onTick / 3), tick, true);
        assertTrue(ok, "a lent order of a third of the tick's room rests");
        factory.setTickRangeSize(50, _pairList());
        (onTick, inRange) = _p().getAvailableLentOrder(tick, u.side);
        assertEq(
            onTick, 0, "with groups of fifty ticks the group's far edge is past the curve's reach: the tick has no room"
        );
        assertEq(inRange, 0, "nor does its group");
        uint128 size = 4 * _minOf(u.side) + 3;
        assertEq(
            _placeError(carol, u.side, size, tick, true),
            IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector,
            "a new lent order of the order minimum on that tick is refused"
        );
        (ok,,) = _placeStrict(carol, u.side, size, tick, false);
        assertTrue(ok, "a non-lent order on the same tick still rests");
        OrderValue memory v = _value(id);
        assertGe(v.value, rested, "the resting lent order is worth at least what it rested");
        uint256 before = _token(u.side).balanceOf(bob);
        uint256 paid;
        (ok, paid,) = _tryCancel(bob, id, 0, true);
        assertTrue(ok, "the resting lent order is never checked again: it cancels for cash");
        assertEq(paid, v.value, "and pays the value its view reads");
        assertEq(_token(u.side).balanceOf(bob) - before, paid, "to Bob");
    }

    function _priceRow(uint8 kind, uint256 parts, uint24 share)
        internal
        returns (uint256 worst_, uint256 short_, uint256 paidFee_, uint256 left_)
    {
        for (uint256 i; i < 2 * CURVES; ++i) {
            uint256[4] memory r = _runCase(K_PRICE_PAID, i, uint256(kind) | (parts << 8), share);
            if (r[0] > worst_) worst_ = r[0];
            if (r[0] != 0) ++short_;
            if (r[1] != 0) ++paidFee_;
            if (r[2] > left_) left_ = r[2];
        }
        console2.log("HS|price-paid|kind, fills, share", kind, parts, share);
        console2.log("HS|price-paid|largest shortfall, shapes short, shapes paid a fee", worst_, short_, paidFee_);
        console2.log("HS|price-paid|largest part of the order left unsold", left_);
    }

    function test_settings_liquidityOrder_filledWholeReceivesExactlyItsTickPrice_andExactlyItsFeePartOnTop_everyCurve()
        public
    {
        uint24[3] memory shares = [uint24(0), 300_000, WHOLE];
        for (uint256 s; s < shares.length; ++s) {
            (uint256 worst,, uint256 paidFee,) = _priceRow(LIQUIDITY, 1, shares[s]);
            assertEq(worst, 0, "a liquidity order filled whole receives its tick price and its fee part exactly");
            assertEq(paidFee, shares[s] == 0 ? 0 : 2 * CURVES, "and a fee part exactly when its share is set");
        }
    }

    function test_settings_simpleOrder_filledWholeReceivesItsTickPriceAndItsFeePart_oneRawUnitAtMostUnder_everyCurve()
        public
    {
        uint24[3] memory shares = [uint24(0), 300_000, WHOLE];
        for (uint256 s; s < shares.length; ++s) {
            (uint256 worst,, uint256 paidFee,) = _priceRow(SIMPLE, 1, shares[s]);
            assertLe(worst, 1, "a simple order filled whole receives its tick price and fee part, one raw unit under");
            assertEq(paidFee, shares[s] == 0 ? 0 : 2 * CURVES, "and a fee part exactly when its share is set");
        }
    }

    function test_settings_fill_inTwoPartsPaysTheTickPriceOfEachPart_simpleOneRawUnitUnder_liquidityExactly_everyCurve()
        public
    {
        uint24[2] memory shares = [uint24(0), 300_000];
        for (uint256 s; s < shares.length; ++s) {
            (uint256 worst,,,) = _priceRow(SIMPLE, 2, shares[s]);
            assertLe(worst, 1, "a simple order filled in two parts receives both tick prices, one raw unit under");
            (worst,,,) = _priceRow(LIQUIDITY, 2, shares[s]);
            assertEq(worst, 0, "a liquidity order filled in two parts receives both tick prices exactly");
        }
    }

    function testFuzz_settings_fill_makerFilledWholeReceivesItsTickPriceAndItsFeePart(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        _setSwapFees(_seededFee(seed >> 8));
        uint8 kind = (seed >> 120) % 2 == 0 ? SIMPLE : LIQUIDITY;
        (uint256 short,,) = _wholeFillPaysTheTickPrice(c, kind, uint24(_edge(seed >> 124, 0, WHOLE)), 1);
        if (kind == LIQUIDITY) {
            assertEq(
                short, 0, string.concat(c.name, ": a liquidity order receives its tick price and fee part exactly")
            );
        } else {
            assertLe(short, 1, string.concat(c.name, ": a simple order receives them, one raw unit at most under"));
        }
        _draw("PRICE_PAID", true);
    }

    function test_settings_simpleOrder_cancelPaysEveryToken_atEveryBorrowRatio_everyCurve() public {
        for (uint256 row; row < RATIO_ROWS; ++row) {
            uint256 stressed;
            for (uint256 curve; curve < CURVES; ++curve) {
                stressed += _runCase(K_SIMPLE_RATIOS, curve, row, 0)[0];
            }
            console2.log("HS|ratios|simple cancel, ratios set before, row and shapes borrowed to 90 %", row, stressed);
        }
    }

    function test_settings_simpleOrder_cancelPaysEveryToken_whenTheBorrowRatiosChangeUnderIt_everyCurve() public {
        uint256 cutToZero;
        for (uint256 row; row < RATIO_ROWS; ++row) {
            uint256 stressed;
            for (uint256 curve; curve < CURVES; ++curve) {
                stressed += _runCase(K_SIMPLE_RATIOS, curve, row, 1)[0];
            }
            if (row == 0) cutToZero = stressed;
            console2.log(
                "HS|ratios|simple cancel, ratios changed after, row and shapes borrowed to 90 %", row, stressed
            );
        }
        assertGe(cutToZero, 3, "the ratios were cut to zero under a side borrowed to its cap on several shapes");
    }

    function testFuzz_settings_simpleOrder_cancelPaysEveryToken_atAnyBorrowRatio(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        factory.setInterestRates(_seededInterest(seed >> 60), _tokens());
        bool stressed = _simpleOrderExitsUnder(c, _seededRatios(seed >> 8), (seed >> 200) % 2 == 0);
        _draw("SIMPLE_RATIOS", stressed);
    }

    function test_settings_liquidityOrder_closePaysEveryToken_atEveryBorrowRatio_everyCurve() public {
        for (uint256 row; row < RATIO_ROWS; ++row) {
            uint256 stressed;
            for (uint256 curve; curve < CURVES; ++curve) {
                stressed += _runCase(K_LIQUIDITY_RATIOS, curve, row, 0)[0];
            }
            console2.log("HS|ratios|liquidity close, row and shapes borrowed to 90 %", row, stressed);
        }
    }

    function testFuzz_settings_liquidityOrder_closePaysEveryToken_atAnyBorrowRatio(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        factory.setInterestRates(_seededInterest(seed >> 60), _tokens());
        bool stressed = _liquidityOrderClosesUnder(c, _seededRatios(seed >> 8), (seed >> 200) % 2 == 0);
        _draw("LIQUIDITY_RATIOS", stressed);
    }

    function test_settings_filledOrder_collectPaysInFull_atEveryBorrowRatio_everyCurve() public {
        uint256 collected;
        uint256 stressed;
        for (uint256 row; row < RATIO_ROWS; ++row) {
            for (uint256 curve; curve < CURVES; ++curve) {
                uint256[4] memory r = _runCase(K_COLLECT_RATIOS, curve, row, 0);
                collected += r[0];
                stressed += r[1];
            }
        }
        console2.log("HS|ratios|filled orders collected", collected);
        console2.log("HS|ratios|of which with the output token borrowed to 90 % of its cap", stressed);
        assertGe(collected, RATIO_ROWS * CURVES * 3 / 4, "a filled order was collected on most rows");
    }

    function testFuzz_settings_filledOrder_collectPaysInFull_atAnyBorrowRatio(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        factory.setInterestRates(_seededInterest(seed >> 60), _tokens());
        (bool filled,) =
            _filledOrderCollectsUnder(c, (seed >> 201) % 2 == 0, _seededRatios(seed >> 8), (seed >> 200) % 2 == 0);
        _draw("COLLECT_RATIOS", filled);
    }

    function test_settings_lentOrder_cancelPaysCashOrShares_interestIncluded_atEveryBorrowRatio_everyCurve() public {
        uint256 inShares;
        uint256 withInterest;
        for (uint256 row; row < RATIO_ROWS; ++row) {
            uint256 rehomed;
            uint256 grown;
            for (uint256 curve; curve < CURVES; ++curve) {
                uint256[4] memory r = _runCase(K_LENT_RATIOS, curve, row, 0);
                rehomed += r[1];
                grown += r[2];
            }
            inShares += rehomed;
            withInterest += grown;
            console2.log("HS|ratios|lent cancel, ratios set before, row and shapes paid in shares", row, rehomed);
            console2.log("HS|ratios|lent cancel, ratios set before, row and shapes with interest", row, grown);
        }
        assertGe(inShares, RATIO_ROWS, "the cancel was paid in shares on several rows and shapes");
        assertGe(withInterest, 3 * CURVES, "interest had accrued on the order on many rows and shapes");
    }

    function test_settings_lentOrder_cancelPaysCashOrShares_whenTheBorrowRatiosChangeUnderIt_everyCurve() public {
        uint256 cutToZero;
        for (uint256 row; row < RATIO_ROWS; ++row) {
            uint256 placed;
            uint256 rehomed;
            uint256 grown;
            for (uint256 curve; curve < CURVES; ++curve) {
                uint256[4] memory r = _runCase(K_LENT_RATIOS, curve, row, 1);
                placed += r[0];
                rehomed += r[1];
                grown += r[2];
            }
            if (row == 0) cutToZero = rehomed;
            console2.log("HS|ratios|lent cancel, ratios changed after, row and orders placed", row, placed);
            console2.log("HS|ratios|lent cancel, ratios changed after, row and shapes paid in shares", row, rehomed);
            console2.log("HS|ratios|lent cancel, ratios changed after, row and shapes with interest", row, grown);
        }
        assertGe(cutToZero, 5, "ratios cut to zero under the order pay it in shares on several shapes");
    }

    function testFuzz_settings_lentOrder_cancelPaysCashOrShares_atAnyBorrowRatio(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        RatioRow memory row = _seededRatios(seed >> 8);
        if ((seed >> 200) % 2 == 0) {
            (bool placed,,) = _lentOrderCancelsAfterAChange(c, row);
            _draw("LENT_RATIOS", placed);
        } else {
            _setRatios(row);
            (bool rehomed, bool grown) = _lentCancelPaysCashOrShares(c, 30 + (seed >> 180) % 71);
            _draw("LENT_RATIOS", rehomed || grown);
        }
    }

    function test_settings_lentOrder_cashCancelFollowsTheUnlendRule_atEveryBorrowRatio_everyCurve() public {
        uint256 bothCash;
        uint256 neitherCash;
        for (uint256 row; row < RATIO_ROWS; ++row) {
            uint256 cash;
            uint256 shares;
            for (uint256 curve; curve < CURVES; ++curve) {
                for (uint256 mode; mode < 4; ++mode) {
                    uint256 outcome = _runCase(K_LENT_VS_UNLEND, curve, row, mode)[0];
                    if (outcome == 1) ++cash;
                    else if (outcome == 2) ++shares;
                }
            }
            bothCash += cash;
            neitherCash += shares;
            console2.log("HS|lent-cancel-vs-unlend|row and cases where both pay cash", row, cash);
            console2.log("HS|lent-cancel-vs-unlend|row and cases where neither pays cash", row, shares);
        }
        assertGe(bothCash, RATIO_ROWS * CURVES, "the cancel and the unlend both paid cash on many cases");
        assertGe(neitherCash, 5 * CURVES, "neither the cancel nor the unlend paid cash on many cases");
    }

    function testFuzz_settings_lentOrder_cashCancelFollowsTheUnlendRule_atAnyBorrowRatio(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        uint8 outcome = _lentCancelFollowsTheUnlendRule(
            c, _seededRatios(seed >> 8), (seed >> 200) % 2 == 0, 30 + (seed >> 180) % 71
        );
        _draw("LENT_VS_UNLEND", outcome != 0);
    }

    function test_settings_lentOrder_fillTakesWhatItsHandCancelPays_atEveryBorrowRatio_everyCurve() public {
        uint256[4] memory total;
        for (uint256 mode; mode < 2; ++mode) {
            for (uint256 row; row < RATIO_ROWS; ++row) {
                uint256[4] memory tally;
                uint256 partAfterALend;
                for (uint256 curve; curve < CURVES; ++curve) {
                    uint256[4] memory x = _runCase(K_FILL_VS_HAND, curve, row, mode);
                    if (x[3] == 0) ++tally[0];
                    else if (x[2] == 0) ++tally[1];
                    else if (x[2] + x[3] < x[0]) ++tally[2];
                    else ++tally[3];
                    if (x[1] > x[2] && x[1] + x[3] < x[0]) ++partAfterALend;
                }
                (total[0], total[1]) = (total[0] + tally[1], total[1] + tally[2]);
                (total[2], total[3]) = (total[2] + tally[3], total[3] + partAfterALend);
                console2.log(
                    mode == 0
                        ? "HS|lent-fill-vs-hand|ratios set before|row|no order|both take nothing|both take a part"
                        : "HS|lent-fill-vs-hand|ratios changed after|row|no order|both take nothing|both take a part",
                    row
                );
                console2.log("HS|lent-fill-vs-hand|tally", tally[0], tally[1], tally[2]);
                console2.log(
                    "HS|lent-fill-vs-hand|both take everything|both take a part after a lend", tally[3], partAfterALend
                );
            }
        }
        assertGe(total[0], 3 * CURVES, "the fill and the hand cancel both took nothing on many cases");
        assertGe(total[1] + total[2], 3 * CURVES, "the fill and the hand cancel both took tokens on many cases");
        assertGe(total[3], 2 * CURVES, "a lend made room for a part of the lent orders on many cases");
    }

    function test_settings_lentOrder_fillTakesWhatItsHandCancelPays_atAZeroLendRatio_afterASwapOutOfTheReserve_everyCurve()
        public
    {
        uint256 overCap;
        uint256 measured;
        uint256 nothing;
        for (uint256 i; i < 2 * CURVES; ++i) {
            uint256[4] memory x = _runCase(K_ZERO_LEND_RATIO, i, 0, 0);
            if (x[3] % (uint256(1) << 128) == 0) continue;
            ++measured;
            if (x[3] >> 128 != 0) ++overCap;
            if (x[2] == 0) ++nothing;
        }
        console2.log("HS|lent-fill-vs-hand-zero-lend-ratio|shapes measured", measured);
        console2.log("HS|lent-fill-vs-hand-zero-lend-ratio|shapes left above their borrowable by the swap", overCap);
        console2.log(
            "HS|lent-fill-vs-hand-zero-lend-ratio|shapes where the fill and the hand cancel take nothing", nothing
        );
        assertGe(overCap, CURVES, "the swap left the side above its borrowable on at least half the shapes");
        assertGe(nothing, CURVES, "above its borrowable the side let no lent order out, by a fill or by hand");
        assertGe(measured - nothing, 1, "under its borrowable the side let the lent orders out on at least one shape");
    }

    function test_settings_lentOrder_placementSharesOneBudget_atEveryLendFactor_everyCurve() public {
        uint256 thinnest = type(uint256).max;
        for (uint256 row; row < FACTOR_ROWS; ++row) {
            uint256 exercised;
            uint256 collateral;
            for (uint256 i; i < 2 * CURVES; ++i) {
                uint256[4] memory r = _runCase(K_LEND_FACTOR, i, row, 0);
                exercised += r[0];
                collateral += r[1];
            }
            if (exercised < thinnest) thinnest = exercised;
            console2.log(
                "HS|lend-factor|factor and shapes where the shared budget was filled", _lendFactorRow(row), exercised
            );
            console2.log(
                "HS|lend-factor|factor and shapes where a lent collateral used it", _lendFactorRow(row), collateral
            );
        }
        assertGe(thinnest, CURVES, "the shared budget was exercised on at least half the shapes at every factor");
    }

    function test_settings_lentOrder_placementStopsWhenTheLendFactorIsLoweredUnderTheLent_everyCurve() public {
        uint256 exercised;
        for (uint256 i; i < 2 * CURVES; ++i) {
            exercised += _runCase(K_FACTOR_LOWERED, i, 0, 0)[0];
        }
        console2.log("HS|lend-factor|shapes where the factor was lowered under the lent total", exercised);
        assertGe(exercised, CURVES, "the lowered factor was exercised on at least half the shapes");
    }

    function test_settings_lentOrder_placementIsRefusedPastItsTickRoom_atEveryTickCap_everyCurve() public {
        uint256 placedWithin;
        for (uint256 row; row < CAP_ROWS; ++row) {
            uint256[3] memory binding;
            uint256 whole;
            uint256 placed;
            for (uint256 i; i < 2 * CURVES; ++i) {
                uint256[4] memory r = _runCase(K_TICK_CAPS, i, row, 0);
                ++binding[r[0]];
                whole += r[1];
                placed += r[2];
            }
            placedWithin += placed;
            console2.log("HS|tick-caps|row and shapes where a lent order was placed within the room", row, placed);
            console2.log("HS|tick-caps|row and shapes refused by the tick or range cap", row, binding[1]);
            console2.log("HS|tick-caps|row and shapes refused by the shared budget", row, binding[2]);
            console2.log("HS|tick-caps|row and shapes where one tick admits the whole lend budget", row, whole);
        }
        assertGe(placedWithin, 2 * CURVES, "a lent order was placed within its tick room on many rows and shapes");
    }

    function testFuzz_settings_lentOrder_placementIsRefusedPastItsRoom_atAnyCapAndFactor(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        uint32 factor = uint32(_edge(seed >> 8, 0, PairConstants.MAX_LEND_FACTOR_BPS));
        factory.setLendFactor(factor, _tokens());
        _assertHeadroomIsTheReserveTimesTheFactor(c);
        (,, bool placed) = _placementAtTheTickCaps(c, _seededCaps(seed >> 40));
        _assertHeadroomIsTheReserveTimesTheFactor(c);
        _draw("PLACEMENT_CAPS", placed);
    }

    function test_settings_lentOrder_restingOrderIsFilledAndCancelled_afterEveryPlacementDoorCloses_everyCurve()
        public
    {
        uint256 exercised;
        for (uint256 i; i < 2 * CURVES; ++i) {
            exercised += _runCase(K_CLOSED_DOORS, i, 0, 0)[0];
        }
        console2.log("HS|closed-doors|shapes where a resting lent order outlived the closed doors", exercised);
        assertGe(exercised, CURVES, "a lent order rested on at least half the shapes");
    }

    function test_settings_lentOrder_interestIsPaidWithThePrincipal_atEveryInterestCurve_everyCurve() public {
        uint256 thinnest = type(uint256).max;
        for (uint256 row; row < INTEREST_ROWS; ++row) {
            uint256 grown;
            uint256 rehomed;
            for (uint256 curve; curve < CURVES; ++curve) {
                uint256[4] memory r = _runCase(K_INTEREST_CANCEL, curve, row, 0);
                rehomed += r[0];
                grown += r[1];
            }
            if (row != 0 && grown < thinnest) thinnest = grown;
            console2.log("HS|interest|row and shapes where the order earned interest", row, grown);
            console2.log("HS|interest|row and shapes paid in shares", row, rehomed);
        }
        assertGe(thinnest, CURVES / 2, "interest accrued on at least half the shapes at every non-zero rate");
    }

    function test_settings_lentOrder_filledOutputEarnsNothing_andCollects_atEveryInterestCurve_everyCurve() public {
        uint256 thinnest = type(uint256).max;
        for (uint256 row; row < INTEREST_ROWS; ++row) {
            uint256 filled;
            uint256 pending;
            for (uint256 curve; curve < CURVES; ++curve) {
                uint256[4] memory r = _runCase(K_INTEREST_FILLED, curve, row, 0);
                filled += r[0];
                pending += r[1];
            }
            if (filled < thinnest) thinnest = filled;
            console2.log("HS|interest|row and lent orders filled whole or paid a fee", row, filled);
            console2.log("HS|interest|row and shapes with liquidations pending at the collect", row, pending);
        }
        assertGe(thinnest, CURVES / 2, "a lent order was filled on at least half the shapes at every interest curve");
    }

    function testFuzz_settings_lentOrder_interestRule_atAnyInterestCurve(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        factory.setInterestRates(_seededInterest(seed >> 8), _tokens());
        if ((seed >> 200) % 2 == 0) {
            (, bool grown) = _lentCancelPaysCashOrShares(c, 30 + (seed >> 180) % 71);
            _draw("INTEREST", grown);
        } else {
            (bool whole, bool fee,) = _filledOrderPaysItsTickPrice(c, true);
            _draw("INTEREST", whole || fee);
        }
    }

    function test_settings_simpleOrder_aSwapFillsAtMostTheTickCap_andLeavesTheOthersWhole_everyCurve() public {
        uint16[2][6] memory rows = [
            [uint16(0), 1],
            [uint16(0), 2],
            [uint16(0), DefaultPairConfig.MAX_FILL_TICKS],
            [uint16(0), PairConstants.HARD_MAX_FILL_TICKS],
            [uint16(1), 1],
            [PairConstants.HARD_MAX_FILL_TICKS, PairConstants.HARD_MAX_FILL_TICKS]
        ];
        uint256 filledAtAll;
        for (uint256 row; row < rows.length; ++row) {
            uint256 closed;
            uint256 passed;
            for (uint256 i; i < 2 * CURVES; ++i) {
                uint256[4] memory r = _runCase(K_FILL_TICKS, i, rows[row][0], rows[row][1]);
                closed += r[0];
                passed += r[1];
            }
            filledAtAll += closed;
            console2.log("HS|fill-ticks|cap and orders filled by one swap, out of 80", rows[row][1], closed);
            console2.log("HS|fill-ticks|cap and order ticks the price went past", rows[row][1], passed);
        }
        assertGe(filledAtAll, rows.length * CURVES, "a swap filled orders at every tick cap");
    }

    function testFuzz_settings_simpleOrder_aSwapFillsAtMostTheTickCap_andLeavesTheOthersWhole(uint256 seed) public {
        seed = _mix(seed);
        Case memory c = _seededCase(seed);
        uint16 maxFill = uint16(_edge(seed >> 8, 1, PairConstants.HARD_MAX_FILL_TICKS));
        uint16 minFill = uint16(_edge(seed >> 40, 0, maxFill));
        _setShares(
            ShareRow({ lent: uint24(_edge(seed >> 124, 0, WHOLE)), nonLent: uint24(_edge(seed >> 150, 0, WHOLE)) })
        );
        (uint256 closed,) = _swapFillsUpToTheTickCap(c, minFill, maxFill);
        _draw("FILL_TICKS", closed != 0);
    }

    function test_settings_lentOrder_earnsAtTheRateSetUnderIt_andCancelsForItsValue_everyCurve() public {
        uint256 thinnest = type(uint256).max;
        for (uint256 row; row < INTEREST_ROWS; ++row) {
            uint256 placed;
            uint256 grown;
            for (uint256 curve; curve < CURVES; ++curve) {
                uint256[4] memory r = _runCase(K_INTEREST_AFTER, curve, row, 0);
                placed += r[0];
                grown += r[1];
            }
            if (row != 0 && grown < thinnest) thinnest = grown;
            console2.log("HS|interest-after|row and lent orders placed before the change", row, placed);
            console2.log("HS|interest-after|row and orders that earned interest after it", row, grown);
        }
        assertGe(thinnest, CURVES / 2, "interest accrued at the new rate on at least half the shapes");
    }

    function test_settings_feeExample_takerPays100OfFee_makerGetsItsShareOfTheBaseFeeOnWhatItReceives() public {
        uint256 unit = 10 ** 18;
        Take memory simple = _takeTenThousand(
            false, FeeRow({ lp: 10_000, protocol: 0 }), ShareRow({ lent: 100_000, nonLent: 900_000 })
        );
        console2.log("HS|fee-example|simple order, fee 1 %, share 90 %: maker credited", simple.makerOutput);
        console2.log("HS|fee-example|simple order, fee 1 %, share 90 %: maker fee part", simple.makerFee);
        console2.log("HS|fee-example|simple order, fee 1 %, share 90 %: LPs keep", simple.lpKept);
        assertApproxEqAbs(
            simple.makerFee + simple.lpKept, 100 * unit, 2, "the taker's fee of 100 is split between maker and LPs"
        );
        assertApproxEqAbs(simple.makerFee, 89.1e18, 1e12, "a simple order's maker is paid 89.10, 90 % of 1 % of 9 900");
        Take memory lent = _takeTenThousand(
            true, FeeRow({ lp: 10_000, protocol: 0 }), ShareRow({ lent: 100_000, nonLent: 900_000 })
        );
        console2.log("HS|fee-example|lent order, fee 1 %, share 10 %: maker fee part", lent.makerFee);
        console2.log("HS|fee-example|lent order, fee 1 %, share 10 %: LPs keep", lent.lpKept);
        assertApproxEqAbs(
            lent.makerFee + lent.lpKept, 100 * unit, 2, "the taker's fee of 100 is split between maker and LPs"
        );
        assertApproxEqAbs(lent.makerFee, 9.9e18, 1e12, "a lent order's maker is paid 9.90, 10 % of 1 % of 9 900");
        Take memory widest = _takeTenThousand(
            false, FeeRow({ lp: WIDEST_FEE, protocol: 0 }), ShareRow({ lent: 100_000, nonLent: 900_000 })
        );
        console2.log(
            "HS|fee-example|simple order, fee 39.9999 %, share 90 %: taker's fee", widest.paid - widest.makerOutput
        );
        console2.log("HS|fee-example|simple order, fee 39.9999 %, share 90 %: maker credited", widest.makerOutput);
        console2.log("HS|fee-example|simple order, fee 39.9999 %, share 90 %: maker fee part", widest.makerFee);
        console2.log("HS|fee-example|simple order, fee 39.9999 %, share 90 %: LPs keep", widest.lpKept);
        assertApproxEqAbs(
            widest.makerFee + widest.lpKept,
            widest.paid - widest.makerOutput,
            10,
            "the fee is split between maker and LPs"
        );
        assertLt(
            widest.makerFee * 10, (widest.paid - widest.makerOutput) * 9, "the maker's part is under 90 % of the fee"
        );
    }
}

contract HumanSpecOrdersSettingsTuner {
    HumanSpecOrdersSettingsInvariantBase internal immutable suite;

    constructor(HumanSpecOrdersSettingsInvariantBase suite_) {
        suite = suite_;
    }

    function tuneMakerShares(uint256 seed) external {
        try suite.actTune(0, seed) { } catch { }
    }

    function tuneSwapFees(uint256 seed) external {
        try suite.actTune(1, seed) { } catch { }
    }

    function tuneBorrowRatios(uint256 seed) external {
        try suite.actTune(2, seed) { } catch { }
    }

    function tuneTickCaps(uint256 seed) external {
        try suite.actTune(3, seed) { } catch { }
    }

    function tuneMinimum(uint256 seed) external {
        try suite.actTune(4, seed) { } catch { }
    }

    function tuneInterest(uint256 seed) external {
        try suite.actTune(5, seed) { } catch { }
    }

    function tuneFillTicks(uint256 seed) external {
        try suite.actTune(6, seed) { } catch { }
    }
}

abstract contract HumanSpecOrdersSettingsInvariantBase is HumanSpecOrdersInvariantBase, HumanSpecOrdersSettingsFixture {
    HumanSpecOrdersSettingsTuner internal tuner;
    uint256 internal tuned;

    function setUp() public virtual override(HumanSpecOrdersInvariantBase, UniPoolPairSwapWithHintFixture) {
        super.setUp();
        tuner = new HumanSpecOrdersSettingsTuner(this);
        targetContract(address(tuner));
        _setShares(ShareRow({ lent: 900_000, nonLent: 100_000 }));
        _setRatios(RatioRow({ borrowLimit: 9500, lendBorrow: 5000, lendFactor: 20_000 }));
    }

    function actTune(uint256 what, uint256 seed) external {
        seed = _mix(seed);
        if (what == 0) {
            _setShares(ShareRow({ lent: uint24(_edge(seed, 0, WHOLE)), nonLent: uint24(_edge(seed >> 32, 0, WHOLE)) }));
        } else if (what == 1) {
            _setSwapFees(_seededFee(seed));
        } else if (what == 2) {
            _setRatios(_seededRatios(seed));
        } else if (what == 3) {
            _setCaps(_seededCaps(seed));
        } else if (what == 4) {
            bool isToken0 = seed % 2 == 0;
            _setMin(isToken0, uint128(_edge(seed >> 8, _minFloor(isToken0), 50_000 * _unit(isToken0))));
        } else if (what == 5) {
            factory.setInterestRates(_seededInterest(seed), _tokens());
        } else {
            uint16 maxFill = uint16(_edge(seed, 1, PairConstants.HARD_MAX_FILL_TICKS));
            factory.setFillTicks(uint16(_edge(seed >> 32, 0, maxFill)), maxFill, _pairList());
        }
        ++tuned;
    }

    function _probeUnderTunedSettings() internal {
        _probeEveryExit();
        console2.log("HS|invariant-settings|settings changed so far in this run", tuned);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersSettingsInvariantDefaultCurve is HumanSpecOrdersSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 4, fee: MAKER_FEE, decimals0: 18, decimals1: 18 });
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_everyOrderExits_whateverTheSettingsBecome_andThePoolIsNeverShort() public {
        _probeUnderTunedSettings();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersSettingsInvariantFinestFlattest is HumanSpecOrdersSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 17, curve: 0, fee: DYNAMIC_FEE, decimals0: 6, decimals1: 18 });
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_everyOrderExits_whateverTheSettingsBecome_andThePoolIsNeverShort() public {
        _probeUnderTunedSettings();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersSettingsInvariantMostConcentrated is HumanSpecOrdersSettingsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 500, curve: 9, fee: UTILIZATION_FEE, decimals0: 18, decimals1: 6 });
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_everyOrderExits_whateverTheSettingsBecome_andThePoolIsNeverShort() public {
        _probeUnderTunedSettings();
    }
}

abstract contract HumanSpecOrdersSharedTickFixture is UniPoolPairParkedExitFrontFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant CURVES = 10;
    uint256 internal constant SLICE_RESOLUTION = 1e12;
    uint256 internal constant ROUNDING = 16;
    uint128 internal constant AMPLE_BUDGET = 10_000_000e18;

    struct Draw {
        uint256 curve;
        uint128 oldSize;
        uint128 newSize;
        uint256 longestWait;
        uint256 oldShareBps;
        uint256 newShareBps;
        uint256 budgetBps;
    }

    struct SharedTick {
        bool parked;
        uint256 steps;
        int24 tick;
        uint256 oldId;
        uint256 newId;
        uint256 newJoinedAfter;
    }

    struct Shared {
        uint256 oldValue;
        uint256 newValue;
        uint256 oldGrowth;
        uint256 newGrowth;
        uint256 surplus;
        uint256 filled;
        uint256 newThenOld;
        uint256 oldThenNew;
    }

    address internal bob = address(0xB0BB);
    address internal carol = address(0xCA401);
    uint256 internal curveIndex = 4;

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _view() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _curve(uint256 i) internal pure returns (uint64 ann_, uint64 gamma_) {
        if (i == 0) return (uint64(MIN_A), uint64(MIN_GAMMA));
        if (i == 1) return (uint64(MAX_A), uint64(MIN_GAMMA));
        if (i == 2) return (uint64(MIN_A), uint64(MAX_GAMMA));
        if (i == 3) return (uint64(10 * 4 * A_MULTIPLIER), 1e15);
        if (i == 4) return (DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        if (i == 5) return (uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL));
        if (i == 6) return (uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL + 1));
        if (i == 7) return (uint64(1000 * 4 * A_MULTIPLIER), 1e17);
        if (i == 8) return (uint64(MAX_A), 1e17);
        return (uint64(MAX_A), uint64(MAX_GAMMA));
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = unguardedPairCreationConfig();
        (config_.curve.ann, config_.curve.gamma) = _curve(curveIndex);
        int256 minBuffer = int256(factory.minTickBuffer(_tier(), config_));
        if (minBuffer > config_.borrowRisk.tickBuffer) config_.borrowRisk.tickBuffer = int16(minBuffer);
    }

    function _openCurve(uint256 i) internal {
        curveIndex = i;
        setUp();
        (uint64 wantedAnn, uint64 wantedGamma) = _curve(i);
        (uint256 ann, uint256 gamma,,,,) = _view().getCurveParams();
        assertEq(ann, wantedAnn, "arrangement: the pair is on the curve asked for");
        assertEq(gamma, wantedGamma, "arrangement: the pair has the gamma asked for");
    }

    function _valueOf(uint256 id) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(_view(), id);
    }

    function _tryLend(address who, uint128 assets) internal returns (bool ok_) {
        token0.mint(who, assets);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        try pair.lendAssets(true, assets, address(0)) returns (uint128, uint128) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _tryPlaceLentOrder(address who, uint128 amount, int24 tick) internal returns (bool ok_, uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        try pair.placeOrder(true, tick, amount, true, address(0)) returns (uint256 id, uint128, bytes memory batch) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            (ok_, id_) = (true, id);
        } catch { }
        vm.stopPrank();
    }

    function _tryOpenDeadLoan(int16 tickOffset) internal returns (bool ok_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        int24 liquidationTick = _view()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _view().getInterestMultiplier0(), _view().previewYieldAccumulator(true), true
            ) + _view().getTickBuffer() + tickOffset;
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: DEAD_LOAN, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        ) returns (
            LoanId, uint128, bytes memory batch
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _tryUnlend(uint128 shares) internal returns (bool ok_) {
        vm.prank(exiting);
        try pair.unlendShares(true, shares, address(0)) returns (uint256, uint128) {
            ok_ = true;
        } catch { }
    }

    function _tryCashCancel(address who, uint256 id, uint256 ask) internal returns (bool ok_, uint256 paid_) {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(who);
        try pair.cancelOrder(id, ask, true, address(0), batch) returns (uint256 paid, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            (ok_, paid_) = (true, paid);
        } catch { }
    }

    function _fillTheTick(int24 tick, uint128 amountIn) internal returns (uint256 out_, uint256 spent_) {
        token1.mint(taker, amountIn);
        uint256 held0 = token0.balanceOf(taker);
        uint256 held1 = token1.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) returns (
            uint128, uint128
        ) { }
            catch { }
        vm.stopPrank();
        (out_, spent_) = (token0.balanceOf(taker) - held0, held1 - token1.balanceOf(taker));
    }

    function _parkASharedTick(Draw memory d) internal returns (SharedTick memory s_) {
        _openCurve(d.curve);
        if (!_tryLend(exiting, EXITING_SUPPLY) || !_tryLend(staying, STAYING_SUPPLY)) return s_;
        s_.steps = 1;
        s_.tick = _spotTick() - 20;
        bool ok;
        (ok, s_.oldId) = _tryPlaceLentOrder(bob, d.oldSize, s_.tick);
        if (!ok) return s_;
        s_.steps = 2;
        uint256 dead;
        for (uint256 i; i < DEAD_TICKS; ++i) {
            if (_tryOpenDeadLoan(DEAD_OFFSET + int16(uint16(i)))) ++dead;
        }
        if (dead == 0) return s_;
        s_.steps = 3;
        for (uint256 wait = d.longestWait; wait >= 20 days && s_.newJoinedAfter == 0; wait -= 20 days) {
            uint256 snap = vm.snapshotState();
            vm.warp(vm.getBlockTimestamp() + wait);
            (ok, s_.newId) = _tryPlaceLentOrder(carol, d.newSize, s_.tick);
            if (ok) {
                vm.deleteStateSnapshot(snap);
                s_.newJoinedAfter = wait;
            } else {
                vm.revertToStateAndDelete(snap);
            }
        }
        if (s_.newJoinedAfter == 0) return s_;
        s_.steps = 4;
        vm.warp(vm.getBlockTimestamp() + PARKING_ACCRUAL - s_.newJoinedAfter);
        try pair.updateState() { }
        catch {
            return s_;
        }
        try pair.liquidate(type(uint256).max) returns (LiquidationResult memory) { }
        catch {
            return s_;
        }
        try pair.stabilize() { }
        catch {
            return s_;
        }
        s_.parked = _fencedDoorParked();
    }

    function _drainTheSurplusDownTo(uint256 target) internal returns (uint256 surplus_) {
        if (_X(true) > int256(target)) {
            (, uint128 shares,) = _view().getSupplyPosition(exiting, true);
            uint256 lo;
            uint256 hi = shares;
            while (hi - lo > 1e9) {
                uint256 mid = lo + (hi - lo) / 2;
                uint256 snap = vm.snapshotState();
                bool fits = _tryUnlend(uint128(mid)) && _X(true) >= int256(target);
                vm.revertToStateAndDelete(snap);
                if (fits) lo = mid;
                else hi = mid;
            }
            if (lo != 0) _tryUnlend(uint128(lo));
        }
        int256 left = _X(true);
        surplus_ = left > 0 ? uint256(left) : 0;
    }

    function _makeTheSurplusScarce(SharedTick memory s, Draw memory d) internal returns (Shared memory m_) {
        OrderValue memory a = _valueOf(s.oldId);
        OrderValue memory b = _valueOf(s.newId);
        uint256 target = a.value.zeroFloorSub(a.principal) * d.oldShareBps / BPS + b.value.zeroFloorSub(b.principal)
            * d.newShareBps / BPS;
        m_.surplus = _drainTheSurplusDownTo(target);
        _check("after the surplus is drained");
        a = _valueOf(s.oldId);
        b = _valueOf(s.newId);
        (m_.oldValue, m_.newValue) = (a.value, b.value);
        (m_.oldGrowth, m_.newGrowth) = (a.value.zeroFloorSub(a.principal), b.value.zeroFloorSub(b.principal));
        console2.log("HS|shared-tick|old order value|its interest", m_.oldValue, m_.oldGrowth);
        console2.log("HS|shared-tick|new order value|its interest", m_.newValue, m_.newGrowth);
        console2.log("HS|shared-tick|what is left to pay interest with", m_.surplus);
    }

    function _assertTheFillTakesTheSameFraction(SharedTick memory s, Shared memory m, uint256 budgetBps)
        internal
        returns (bool filled_)
    {
        uint256 snap = vm.snapshotState();
        (uint256 out, uint256 spent) = _fillTheTick(s.tick, AMPLE_BUDGET);
        m.filled = out;
        filled_ = out != 0;
        if (filled_) _assertSameFraction(s, m, out, "a fill of the whole tick");
        vm.revertToState(snap);
        if (filled_ && budgetBps < BPS) {
            (out,) = _fillTheTick(s.tick, uint128(spent * budgetBps / BPS));
            if (out != 0) _assertSameFraction(s, m, out, "a fill of a part of what the whole fill takes");
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertSameFraction(SharedTick memory s, Shared memory m, uint256 out, string memory what) internal {
        _check(string.concat("after ", what));
        uint256 oldTaken = m.oldValue - _valueOf(s.oldId).value;
        uint256 newTaken = m.newValue - _valueOf(s.newId).value;
        console2.log(
            string.concat("HS|shared-tick|", what, "|taker receives|from the old|from the new"), out, oldTaken, newTaken
        );
        assertGt(oldTaken, 0, string.concat(what, " takes from the old order"));
        assertGt(newTaken, 0, string.concat(what, " takes from the new order"));
        assertLt(
            out + SLICE_RESOLUTION,
            m.oldValue + m.newValue,
            string.concat("arrangement: ", what, " leaves a part resting")
        );
        assertApproxEqAbs(
            oldTaken * m.newValue,
            newTaken * m.oldValue,
            ROUNDING * (m.oldValue + m.newValue),
            string.concat(what, " takes the same fraction of the old order and of the new order")
        );
        assertApproxEqAbs(
            out, oldTaken + newTaken, 2 * ROUNDING, string.concat(what, " pays the taker what the two orders give up")
        );
    }

    function _largestCashCancel(address who, uint256 id) internal returns (uint256 most_, bool whole_) {
        uint256 resting = _valueOf(id).value;
        if (resting == 0) return (0, false);
        uint256 snap = vm.snapshotState();
        (whole_,) = _tryCashCancel(who, id, 0);
        vm.revertToState(snap);
        if (whole_) most_ = resting;
        uint256 hi = resting;
        while (!whole_ && hi - most_ > SLICE_RESOLUTION) {
            uint256 mid = most_ + (hi - most_) / 2;
            (bool ok,) = _tryCashCancel(who, id, mid);
            vm.revertToState(snap);
            if (ok) most_ = mid;
            else hi = mid;
        }
        vm.deleteStateSnapshot(snap);
    }

    function _handCancelsInTurn(address first, uint256 firstId, address second, uint256 secondId)
        internal
        returns (uint256 paid_)
    {
        (uint256 most, bool whole) = _largestCashCancel(first, firstId);
        if (most != 0) {
            bool ok;
            (ok, paid_) = _tryCashCancel(first, firstId, whole ? 0 : most);
            assertTrue(ok, "arrangement: the first maker takes its largest cash cancel");
        }
        (most,) = _largestCashCancel(second, secondId);
        paid_ += most;
        _check("after the hand cancels in turn");
    }

    function _assertHandCancelsDependOnWhoIsFirst(SharedTick memory s, Shared memory m) internal {
        uint256 snap = vm.snapshotState();
        m.newThenOld = _handCancelsInTurn(carol, s.newId, bob, s.oldId);
        vm.revertToState(snap);
        m.oldThenNew = _handCancelsInTurn(bob, s.oldId, carol, s.newId);
        vm.revertToStateAndDelete(snap);
        console2.log("HS|shared-tick|hand cancels, new order first then old", m.newThenOld);
        console2.log("HS|shared-tick|hand cancels, old order first then new", m.oldThenNew);
        console2.log("HS|shared-tick|the fill of the whole tick", m.filled);
        uint256 most = FixedPointMathLib.max(m.newThenOld, m.oldThenNew);
        uint256 least = FixedPointMathLib.min(m.newThenOld, m.oldThenNew);
        assertGt(
            most - least, 4 * SLICE_RESOLUTION, "what the two hand cancels pay together depends on who cancels first"
        );
        assertLe(m.filled, most + 2 * SLICE_RESOLUTION, "the fill pays no more than the better turn of hand cancels");
        assertGe(m.filled + 2 * SLICE_RESOLUTION, least, "the fill pays no less than the worse turn of hand cancels");
    }

    function _sharedTickCase(Draw memory d, bool hands) internal returns (bool reached_) {
        SharedTick memory s = _parkASharedTick(d);
        console2.log(
            "HS|shared-tick|curve|side parked|new order joined after days",
            d.curve,
            s.parked ? 1 : 0,
            s.newJoinedAfter / 1 days
        );
        console2.log("HS|shared-tick|steps done of supplies, old order, loans, new order", s.steps);
        if (!s.parked) return false;
        Shared memory m = _makeTheSurplusScarce(s, d);
        if (m.surplus >= m.oldGrowth + m.newGrowth || m.oldGrowth * m.newValue <= m.newGrowth * m.oldValue) {
            return false;
        }
        if (!_assertTheFillTakesTheSameFraction(s, m, d.budgetBps)) return false;
        if (hands) _assertHandCancelsDependOnWhoIsFirst(s, m);
        reached_ = true;
    }

    function _sharedTickCaseApart(Draw memory d, bool hands) internal returns (bool reached_) {
        uint256 frame = FrameMemory.mark();
        uint256 snap = vm.snapshotState();
        reached_ = _sharedTickCase(d, hands);
        vm.revertToStateAndDelete(snap);
        FrameMemory.release(frame);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecOrdersSharedTickTest is HumanSpecOrdersSharedTickFixture {
    function _everyCurve(bool hands, uint256 budgetBps) internal returns (uint256 reached_) {
        for (uint256 i; i < CURVES; ++i) {
            Draw memory d = Draw({
                curve: i,
                oldSize: LENT_WALL,
                newSize: LENT_WALL,
                longestWait: 80 days,
                oldShareBps: 2500,
                newShareBps: BPS,
                budgetBps: budgetBps
            });
            if (_sharedTickCaseApart(d, hands)) ++reached_;
        }
        console2.log("HS|shared-tick|curves where two lent orders shared a parked tick with scarce interest", reached_);
    }

    function test_lentOrders_sharingATick_areFilledAtTheSameFraction_whenTheirInterestCannotAllBePaid_everyCurve()
        public
    {
        assertGe(_everyCurve(false, 4000), 3 * CURVES / 4, "the shared tick was reached on most curves");
    }

    function test_lentOrders_sharingATick_handCancelsPayByWhoCancelsFirst_andTheFillPaysBetweenTheTwo_everyCurve()
        public
    {
        assertGe(_everyCurve(true, BPS), 3 * CURVES / 4, "the shared tick was reached on most curves");
    }

    function testFuzz_lentOrders_sharingATick_areFilledAtTheSameFraction_whenTheirInterestCannotAllBePaid(uint256 seed)
        public
    {
        seed = uint256(keccak256(abi.encode(seed)));
        Draw memory d = Draw({
            curve: seed % CURVES,
            oldSize: uint128(bound(seed >> 8, 20_000e18, 100_000e18) + (seed >> 200) % 997),
            newSize: uint128(bound(seed >> 40, 20_000e18, 100_000e18) + (seed >> 210) % 997),
            longestWait: 20 days * (1 + (seed >> 72) % 4),
            oldShareBps: bound(seed >> 80, 500, 9500),
            newShareBps: bound(seed >> 100, 500, 9500),
            budgetBps: (seed >> 120) % 2 == 0 ? BPS : bound(seed >> 124, 1000, 9000)
        });
        bool reached = _sharedTickCase(d, (seed >> 140) % 4 == 0);
        uint256 drawn = vm.envOr("HS_DRAWN_SHARED_TICK", uint256(0)) + 1;
        uint256 done = vm.envOr("HS_DONE_SHARED_TICK", uint256(0)) + (reached ? 1 : 0);
        vm.setEnv("HS_DRAWN_SHARED_TICK", vm.toString(drawn));
        vm.setEnv("HS_DONE_SHARED_TICK", vm.toString(done));
        console2.log("HS|draws|SHARED_TICK|drawn|exercised", drawn, done);
    }
}
