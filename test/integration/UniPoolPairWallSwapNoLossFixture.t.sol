// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { ExecBucket, Order, OrderFilledData, OrderValue } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderValueProbe } from "./UniPoolPairOrderValue.t.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

abstract contract UniPoolPairWallSwapNoLossFixture is OrderValueProbe, UniPoolPairWallSwapMatrixFixture {
    struct Filled {
        int24 tick;
        uint232 version;
        OrderFilledData data;
    }

    struct PoolValue {
        uint256 reserve0;
        uint256 reserve1;
        uint256 protocolFee0;
        uint256 protocolFee1;
        uint256 realizedFee0;
        uint256 realizedFee1;
        uint256 priceScale;
        uint256 d;
        uint256 priceOracle;
        uint256 lastPrices;
        uint256 xcpProfit;
        uint256 virtualPrice;
        uint256 lpSupply;
    }

    struct MakerBook {
        uint256[] ids;
        Order[] orders;
        OrderValue[] values;
        int24[] cells;
        uint256[] cell0;
        uint256[] cell1;
    }

    struct Pot {
        int24 tick;
        bool isLent;
        uint232 version;
        uint256 owed;
        uint256 potNorm;
    }

    struct Outcome {
        Run run;
        Filled[] fills;
        PoolValue pool;
        MakerBook book;
    }

    struct Case {
        bool isToken0Out;
        uint128 amountIn;
        uint16 wrongHint;
        uint256 snap;
        string what;
    }

    struct Coverage {
        uint256 swaps;
        uint256 refused;
        uint256 fills;
        uint256 filledWhole;
        uint256 keptEveryWei;
        uint256 exits;
        uint256 cells;
        uint256 hints;
        uint256 hintsRefused;
        uint256 exactOuts;
        uint256 shortByOne;
        uint256 stale;
        uint256 rehomed;
    }

    struct ExactOut {
        uint128 target;
        uint128 needIn;
        uint128 delivered;
        bool planned;
        uint16 plan;
        string label;
    }

    function _probePair() internal view override returns (IUniPoolPair pair_) {
        pair_ = _p();
    }

    function _probeToken(bool isToken0) internal view override returns (IERC20 token_) {
        token_ = IERC20(address(isToken0 ? token0 : token1));
    }

    function recordSwapFills(bool isToken0Out, uint128 amountIn, bool hinted, uint16 kStar)
        external
        returns (Run memory r_, Filled[] memory fills_)
    {
        Vm.Log[] memory logs;
        (r_, logs) = _swapRunLogged(isToken0Out, amountIn, 0, hinted, kStar);
        fills_ = _fills(logs);
    }

    function recordExactOutFills(bool isToken0Out, uint128 amountIn, uint128 amountOut, uint16 plan, bool hinted)
        external
        returns (Run memory r_, Filled[] memory fills_)
    {
        Vm.Log[] memory logs;
        (r_, logs) = _routerRunLogged(isToken0Out, amountIn, amountOut, true, uint256(plan) + 1, hinted);
        fills_ = _fills(logs);
    }

    function _fills(Vm.Log[] memory logs) internal view returns (Filled[] memory fills_) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (_isFill(logs[i])) ++n;
        }
        fills_ = new Filled[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (!_isFill(logs[i])) continue;
            uint256 id = uint256(logs[i].topics[1]);
            fills_[n].tick = int24(int256(id) >> 232);
            fills_[n].version = uint232(id);
            fills_[n].data = abi.decode(logs[i].data, (OrderFilledData));
            ++n;
        }
    }

    function _isFill(Vm.Log memory log) internal view returns (bool fill_) {
        fill_ = log.emitter == address(pair) && log.topics.length > 1
            && log.topics[0] == IUniPoolPairCore.OrderFilled.selector;
    }

    function _readPool() internal view returns (PoolValue memory v_) {
        IUniPoolPair p = _p();
        (v_.reserve0, v_.reserve1) = p.getReserves();
        (v_.protocolFee0, v_.protocolFee1) = p.getAccumulatedProtocolFees();
        v_.realizedFee0 = p.getRealizedFeeReserve(true);
        v_.realizedFee1 = p.getRealizedFeeReserve(false);
        (,, v_.priceScale, v_.d,,) = p.getCurveParams();
        (v_.priceOracle, v_.lastPrices,, v_.xcpProfit, v_.virtualPrice) = p.getOracleState();
        v_.lpSupply = p.getLPSupply();
    }

    function _readBook() internal view returns (MakerBook memory b_) {
        IUniPoolPair p = _p();
        uint256 next = p.getNextOrderId();
        uint256 n;
        for (uint256 id = 1; id < next; ++id) {
            if (p.getOrder(id).owner != address(0)) ++n;
        }
        (b_.ids, b_.orders, b_.values) = (new uint256[](n), new Order[](n), new OrderValue[](n));
        n = 0;
        for (uint256 id = 1; id < next; ++id) {
            Order memory o = p.getOrder(id);
            if (o.owner == address(0)) continue;
            b_.ids[n] = id;
            b_.orders[n] = o;
            b_.values[n] = p.getOrderValue(id);
            ++n;
        }
        b_.cells = cellTicks;
        (b_.cell0, b_.cell1) = (new uint256[](cellTicks.length), new uint256[](cellTicks.length));
        for (uint256 i; i < cellTicks.length; ++i) {
            (b_.cell0[i], b_.cell1[i]) = p.previewLiquidityClose(maker2, cellTicks[i], 1e18);
        }
    }

    function _readPots(MakerBook memory b, bool inputIsToken0) internal view returns (Pot[] memory pots_) {
        Pot[] memory all = new Pot[](b.ids.length + b.cells.length);
        uint256 n;
        for (uint256 i; i < b.ids.length; ++i) {
            if (b.orders[i].inputIsToken0 == inputIsToken0) n = _addPot(all, n, b.orders[i].tick, b.orders[i].isLent);
        }
        for (uint256 i; i < b.cells.length; ++i) {
            n = _addPot(all, n, b.cells[i], false);
        }
        pots_ = new Pot[](n);
        for (uint256 i; i < n; ++i) {
            pots_[i] = all[i];
            ExecBucket memory bucket = pots_[i].isLent
                ? _p().getExecBucket(pots_[i].tick, inputIsToken0)
                : _p().getExecBucketDead(pots_[i].tick, inputIsToken0);
            pots_[i].version = pots_[i].isLent
                ? _p().getExecTickVersion(pots_[i].tick, inputIsToken0)
                : _p().getExecTickVersionDead(pots_[i].tick, inputIsToken0);
            (pots_[i].owed, pots_[i].potNorm) = (bucket.outputOwed, bucket.potNorm);
        }
    }

    function _addPot(Pot[] memory pots, uint256 n, int24 tick, bool isLent) internal pure returns (uint256 n_) {
        for (uint256 i; i < n; ++i) {
            if (pots[i].tick == tick && pots[i].isLent == isLent) return n;
        }
        (pots[n].tick, pots[n].isLent) = (tick, isLent);
        n_ = n + 1;
    }

    function _potIndex(Pot[] memory pots, Filled memory f) internal pure returns (uint256 k_) {
        for (k_ = 0; k_ < pots.length; ++k_) {
            if (pots[k_].tick == f.tick && pots[k_].isLent == f.data.isLent) return k_;
        }
        revert("a fill landed on a slot no maker of the book rests on");
    }

    function _isStaticFee() internal view returns (bool static_) {
        (, uint64 feeGamma) = _p().getDynamicFeeParams();
        (uint24 utilizationPips,) = _p().getUtilizationFee();
        static_ = feeGamma == 0 && utilizationPips == 0;
    }

    function _outcome(bool isToken0Out, uint128 amountIn, bool hinted, uint16 hint, string memory what)
        internal
        returns (Outcome memory o_)
    {
        (o_.run, o_.fills) = this.recordSwapFills(isToken0Out, amountIn, hinted, hint);
        if (o_.run.ok) _check(what);
        o_.pool = _readPool();
        o_.book = _readBook();
    }

    function _quoterPlan(bool isToken0Out, uint128 amountIn) internal returns (bool ok_, uint16 plan_) {
        uint256 snap = vm.snapshotState();
        try quoter.previewSwapPlan(address(pair), address(_tokenIn(isToken0Out)), amountIn) returns (uint16 k) {
            (ok_, plan_) = (true, k);
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _assertNoLoss(
        bool isToken0Out,
        uint128 amountIn,
        uint16 wrongHint,
        string memory what,
        Coverage memory cov
    ) internal {
        Case memory k = Case({
            isToken0Out: isToken0Out, amountIn: amountIn, wrongHint: wrongHint, snap: 0, what: what
        });
        MakerBook memory pre = _readBook();
        Pot[] memory pots = _readPots(pre, isToken0Out);
        k.snap = vm.snapshotState();
        Outcome memory u = _assertSwapPaysItsQuote(k, cov);
        if (u.run.ok) {
            _assertMakersPaid(k, pre, pots, u, cov);
            _assertExitsPayTheViews(u.book, what, cov);
        }
        vm.revertToState(k.snap);
        _assertHintsNeverPayMore(k, u, cov);
        if (u.run.ok && u.run.out > 100) {
            _assertExactOutMatchesThePair(k, uint128(u.run.out - u.run.out / 100), cov);
            vm.revertToState(k.snap);
        }
        _assertStaleHintNeverPaysMore(k, true, cov);
        vm.revertToState(k.snap);
        _assertStaleHintNeverPaysMore(k, false, cov);
        vm.revertToStateAndDelete(k.snap);
    }

    function _assertSwapPaysItsQuote(Case memory k, Coverage memory cov) internal returns (Outcome memory u_) {
        (bool quoted, uint128 quotedOut) = _quotedOut(k.isToken0Out, k.amountIn);
        (bool planned, bytes memory planRefusal) = _planVerdict(k.isToken0Out, k.amountIn);
        u_ = _outcome(k.isToken0Out, k.amountIn, false, 0, string.concat(k.what, ", unhinted"));
        assertEq(u_.run.ok, quoted, string.concat(k.what, ": the swap lands exactly when its exact quote does"));
        assertEq(planned, u_.run.ok, string.concat(k.what, ": the swap plan lands exactly when the swap does"));
        if (!u_.run.ok) {
            assertEq(
                planRefusal, u_.run.ret, string.concat(k.what, ": the swap plan refuses with the swap's own error")
            );
            ++cov.refused;
            return u_;
        }
        ++cov.swaps;
        assertLe(u_.run.out, quotedOut, string.concat(k.what, ": the taker never gets more than its exact quote"));
        assertEq(u_.run.out, quotedOut, string.concat(k.what, ": the swap pays its exact quote"));
    }

    function _planVerdict(bool isToken0Out, uint128 amountIn) internal view returns (bool ok_, bytes memory refusal_) {
        try _p().quoteSwapPlan(isToken0Out, amountIn) returns (uint16) {
            ok_ = true;
        } catch (bytes memory reason) {
            refusal_ = reason;
        }
    }

    function _assertHintsNeverPayMore(Case memory k, Outcome memory u, Coverage memory cov) internal {
        (bool planned, uint16 plan) = _quotedPlan(k.isToken0Out, k.amountIn);
        (bool previewed, uint16 preview) = _quoterPlan(k.isToken0Out, k.amountIn);
        uint16[5] memory hints =
            [plan, preview, plan == type(uint16).max ? plan : plan + 1, plan > 0 ? plan - 1 : 0, k.wrongHint];
        bool[5] memory used = [planned, previewed, planned, planned, true];
        for (uint256 i; i < hints.length; ++i) {
            if (!used[i]) continue;
            _assertHintNeverPaysMore(k, u, hints[i], cov);
            vm.revertToState(k.snap);
        }
    }

    function _assertHintNeverPaysMore(Case memory k, Outcome memory u, uint16 hint, Coverage memory cov) internal {
        string memory label = string.concat(k.what, ", hint ", vm.toString(uint256(hint)));
        _assertNeverMore(u, _outcome(k.isToken0Out, k.amountIn, true, hint, label), label, cov);
    }

    function _assertNeverMore(Outcome memory u, Outcome memory h, string memory what, Coverage memory cov)
        internal
        pure
    {
        if (!u.run.ok) {
            assertFalse(h.run.ok, string.concat(what, ": a hint never lands a swap the unhinted one refuses"));
            return;
        }
        if (!h.run.ok) {
            ++cov.hintsRefused;
            return;
        }
        ++cov.hints;
        assertLe(h.run.out, u.run.out, string.concat(what, ": a hint never pays more than the unhinted swap"));
        assertEq(h.run.returned, h.run.out, string.concat(what, ": returns what it delivers"));
        _assertSameRun(u.run, h.run, what);
        _assertSamePool(u.pool, h.pool, what);
        _assertSameBook(u.book, h.book, what);
        _assertSameFills(u.fills, h.fills, what);
    }

    function _assertStaleHintNeverPaysMore(Case memory k, bool sameSide, Coverage memory cov) internal {
        (bool planned, uint16 stale) = _quotedPlan(k.isToken0Out, k.amountIn);
        if (!planned) return;
        bool side = sameSide ? k.isToken0Out : !k.isToken0Out;
        _otherSwap(uint128(_reserveIn(side) / 200), side);
        string memory label =
            string.concat(k.what, sameSide ? ", stale hint after a front-run" : ", stale hint after a back-run");
        uint256 snap = vm.snapshotState();
        Outcome memory u = _outcome(k.isToken0Out, k.amountIn, false, 0, string.concat(label, ", unhinted"));
        vm.revertToState(snap);
        Outcome memory h = _outcome(k.isToken0Out, k.amountIn, true, stale, label);
        _assertNeverMore(u, h, label, cov);
        ++cov.stale;
        vm.revertToStateAndDelete(snap);
    }

    function _assertSamePool(PoolValue memory a, PoolValue memory b, string memory what) internal pure {
        assertEq(b.reserve0, a.reserve0, string.concat(what, ": the same reserve0"));
        assertEq(b.reserve1, a.reserve1, string.concat(what, ": the same reserve1"));
        assertEq(b.protocolFee0, a.protocolFee0, string.concat(what, ": the same protocol cut, token0"));
        assertEq(b.protocolFee1, a.protocolFee1, string.concat(what, ": the same protocol cut, token1"));
        assertEq(b.realizedFee0, a.realizedFee0, string.concat(what, ": the same realized fee reserve, token0"));
        assertEq(b.realizedFee1, a.realizedFee1, string.concat(what, ": the same realized fee reserve, token1"));
        assertEq(b.priceScale, a.priceScale, string.concat(what, ": the same price scale"));
        assertEq(b.d, a.d, string.concat(what, ": the same D"));
        assertEq(b.priceOracle, a.priceOracle, string.concat(what, ": the same price oracle"));
        assertEq(b.lastPrices, a.lastPrices, string.concat(what, ": the same last price"));
        assertEq(b.xcpProfit, a.xcpProfit, string.concat(what, ": the same LP profit"));
        assertEq(b.virtualPrice, a.virtualPrice, string.concat(what, ": the same virtual price"));
        assertEq(b.lpSupply, a.lpSupply, string.concat(what, ": the same LP supply"));
    }

    function _assertSameBook(MakerBook memory a, MakerBook memory b, string memory what) internal pure {
        assertEq(b.ids.length, a.ids.length, string.concat(what, ": the same live orders"));
        for (uint256 i; i < a.ids.length; ++i) {
            string memory label = string.concat(what, ", order ", vm.toString(a.ids[i]));
            assertEq(b.ids[i], a.ids[i], string.concat(label, ": the same order"));
            assertEq(
                keccak256(abi.encode(b.orders[i])),
                keccak256(abi.encode(a.orders[i])),
                string.concat(label, ": the same record")
            );
            _assertSameValue(a.values[i], b.values[i], label);
        }
        assertEq(b.cells.length, a.cells.length, string.concat(what, ": the same liquidity cells"));
        for (uint256 i; i < a.cells.length; ++i) {
            assertEq(b.cell0[i], a.cell0[i], string.concat(what, ": a liquidity cell closes for the same token0"));
            assertEq(b.cell1[i], a.cell1[i], string.concat(what, ": a liquidity cell closes for the same token1"));
        }
    }

    function _assertSameValue(OrderValue memory a, OrderValue memory b, string memory what) internal pure {
        assertEq(b.closed, a.closed, string.concat(what, ": the same slot state"));
        assertEq(b.principal, a.principal, string.concat(what, ": the same resting principal"));
        assertEq(b.shares, a.shares, string.concat(what, ": the same resting shares"));
        assertEq(b.value, a.value, string.concat(what, ": the same resting value"));
        assertEq(b.fixedOutput, a.fixedOutput, string.concat(what, ": the same fixed-leg claim"));
        assertEq(b.yieldOutput, a.yieldOutput, string.concat(what, ": the same lent claim"));
    }

    function _assertSameFills(Filled[] memory a, Filled[] memory b, string memory what) internal pure {
        assertEq(b.length, a.length, string.concat(what, ": the same wall fills"));
        for (uint256 i; i < a.length; ++i) {
            assertEq(keccak256(abi.encode(b[i])), keccak256(abi.encode(a[i])), string.concat(what, ": the same fill"));
        }
    }

    function _assertMakersPaid(
        Case memory k,
        MakerBook memory pre,
        Pot[] memory pots,
        Outcome memory u,
        Coverage memory cov
    ) internal view {
        assertEq(
            keccak256(abi.encode(u.book.ids)),
            keccak256(abi.encode(pre.ids)),
            string.concat(k.what, ": a swap prunes no order")
        );
        for (uint256 i; i < u.fills.length; ++i) {
            Filled memory f = u.fills[i];
            string memory label = string.concat(k.what, ", wall at tick ", vm.toString(f.tick));
            assertEq(f.data.inputIsToken0, k.isToken0Out, string.concat(label, ": fills only the taker's output side"));
            _assertFillCredited(f, label);
            _assertPotHoldsTheFill(pots, f, label);
            _assertMembersOfTheFill(pre, u.book, f, label, cov);
            ++cov.fills;
        }
        _assertUnfilledKeepEveryWei(pre, u, k.what, cov);
    }

    function _assertFillCredited(Filled memory f, string memory what) internal view {
        (,,,, uint64 precision0, uint64 precision1) = _p().getCurveParams();
        assertEq(
            f.data.makerOutput,
            Sweep._outToIn(
                f.data.inputIsToken0,
                f.data.filledInput,
                TickMath._calcPriceAtTick(f.tick, grid),
                precision0,
                precision1
            ),
            string.concat(what, ": a filled wall is credited its whole input at its price")
        );
    }

    function _assertPotHoldsTheFill(Pot[] memory pots, Filled memory f, string memory what) internal pure {
        uint256 k = _potIndex(pots, f);
        assertEq(f.version, pots[k].version, string.concat(what, ": a fill lands on the slot that rested"));
        if (pots[k].potNorm == 0) {
            assertEq(
                f.data.outputOwedAfter,
                pots[k].owed + f.data.makerOutput + f.data.makerFee,
                string.concat(what, ": the makers' pot holds every wei the fill paid")
            );
        }
        pots[k].owed = f.data.outputOwedAfter;
        if (f.data.massClosed) (pots[k].version, pots[k].owed) = (f.version + 1, 0);
    }

    function _assertMembersOfTheFill(
        MakerBook memory pre,
        MakerBook memory post,
        Filled memory f,
        string memory what,
        Coverage memory cov
    ) internal pure {
        uint256 claimed;
        for (uint256 j; j < pre.ids.length; ++j) {
            if (!_restsOn(pre.orders[j], f)) continue;
            OrderValue memory v = post.values[j];
            claimed += v.fixedOutput + v.yieldOutput;
            if (f.data.remainingFactorAfter == 0) {
                assertEq(
                    v.principal + v.shares + v.value, 0, string.concat(what, ": a wall filled whole rests nothing")
                );
            }
            assertGe(
                v.fixedOutput + v.yieldOutput,
                pre.values[j].fixedOutput + pre.values[j].yieldOutput,
                string.concat(what, ": a fill never lowers a maker's claim")
            );
        }
        assertLe(claimed, f.data.outputOwedAfter, string.concat(what, ": the makers' claims are backed by their pot"));
        if (f.data.remainingFactorAfter == 0) ++cov.filledWhole;
    }

    function _restsOn(Order memory o, Filled memory f) internal pure returns (bool on_) {
        on_ = o.tick == f.tick && o.inputIsToken0 == f.data.inputIsToken0 && o.isLent == f.data.isLent
            && uint232(o.bucketVersion) == f.version;
    }

    function _assertUnfilledKeepEveryWei(
        MakerBook memory pre,
        Outcome memory u,
        string memory what,
        Coverage memory cov
    ) internal pure {
        for (uint256 j; j < pre.ids.length; ++j) {
            if (_wasFilled(pre.orders[j], u.fills)) continue;
            _assertSameValue(
                pre.values[j],
                u.book.values[j],
                string.concat(what, ", unfilled order ", vm.toString(pre.ids[j]), " keeps every wei")
            );
            ++cov.keptEveryWei;
        }
        for (uint256 c; c < pre.cells.length; ++c) {
            bool filled;
            for (uint256 i; i < u.fills.length && !filled; ++i) {
                filled = u.fills[i].tick == pre.cells[c] && !u.fills[i].data.isLent;
            }
            if (filled) continue;
            assertEq(u.book.cell0[c], pre.cell0[c], string.concat(what, ": an unfilled cell keeps every wei, token0"));
            assertEq(u.book.cell1[c], pre.cell1[c], string.concat(what, ": an unfilled cell keeps every wei, token1"));
        }
    }

    function _wasFilled(Order memory o, Filled[] memory fills) internal pure returns (bool filled_) {
        for (uint256 i; i < fills.length && !filled_; ++i) {
            filled_ = _restsOn(o, fills[i]);
        }
    }

    function _assertExitsPayTheViews(MakerBook memory b, string memory what, Coverage memory cov) internal virtual {
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < b.ids.length; ++i) {
            _assertCashCancelPaysTheView(b.ids[i]);
            _check(string.concat(what, ", after a cancel"));
            vm.revertToState(snap);
            _assertCollectPaysTheView(b.ids[i]);
            _check(string.concat(what, ", after a collect"));
            vm.revertToState(snap);
            ++cov.exits;
        }
        for (uint256 i; i < b.cells.length; ++i) {
            if (_assertCloseLiquidityPaysTheView(b.cells[i], b.cell0[i], b.cell1[i], what)) ++cov.cells;
            vm.revertToState(snap);
        }
        vm.deleteStateSnapshot(snap);
    }

    function _assertCloseLiquidityPaysTheView(int24 tick, uint256 view0, uint256 view1, string memory what)
        internal
        returns (bool closed_)
    {
        if (view0 + view1 == 0) return false;
        (uint256 before0, uint256 before1) = (token0.balanceOf(maker2), token1.balanceOf(maker2));
        vm.prank(maker2);
        (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, 1e18, maker2);
        assertEq(paid0, view0, string.concat(what, ": a liquidity close pays the view's token0"));
        assertEq(paid1, view1, string.concat(what, ": a liquidity close pays the view's token1"));
        assertEq(token0.balanceOf(maker2) - before0, paid0, string.concat(what, ": the close moves what it returns, 0"));
        assertEq(token1.balanceOf(maker2) - before1, paid1, string.concat(what, ": the close moves what it returns, 1"));
        _check(string.concat(what, ", after a liquidity close"));
        closed_ = true;
    }

    function _quotedIn(bool isToken0Out, uint128 amountOut)
        internal
        view
        returns (bool ok_, uint128 amountIn_, uint128 delivered_)
    {
        try _p().quoteAmountIn(isToken0Out, amountOut) returns (uint128 a, uint128 d) {
            (ok_, amountIn_, delivered_) = (true, a, d);
        } catch { }
    }

    function _assertExactOutMatchesThePair(Case memory k, uint128 target, Coverage memory cov) internal {
        ExactOut memory e;
        bool ok;
        (ok, e.needIn, e.delivered) = _quotedIn(k.isToken0Out, target);
        if (!ok) return;
        e.target = target;
        e.label = string.concat(k.what, ", exact-out of ", vm.toString(uint256(target)));
        assertGe(e.delivered, target, string.concat(e.label, ": the exact-out quote delivers its target"));
        uint256 snap = vm.snapshotState();
        Outcome memory own =
            _outcome(k.isToken0Out, e.needIn, false, 0, string.concat(e.label, ", the pair's own swap"));
        assertTrue(own.run.ok, string.concat(e.label, ": the quoted input swaps"));
        assertEq(own.run.out, e.delivered, string.concat(e.label, ": and delivers the quoted output"));
        vm.revertToState(snap);
        (e.planned, e.plan) = _quotedPlan(k.isToken0Out, e.needIn);
        _assertRouterMatchesThePair(k, e, own, false);
        vm.revertToState(snap);
        if (e.planned && e.plan != type(uint16).max) {
            _assertRouterMatchesThePair(k, e, own, true);
            vm.revertToState(snap);
        }
        ++cov.exactOuts;
        if (_isStaticFee() && e.needIn > 1) {
            (Run memory short_,) = this.recordExactOutFills(k.isToken0Out, e.needIn - 1, target, 0, false);
            assertFalse(short_.ok, string.concat(e.label, ": an exact-out never takes less than its quote"));
            ++cov.shortByOne;
            vm.revertToState(snap);
        }
        vm.deleteStateSnapshot(snap);
    }

    function _assertRouterMatchesThePair(Case memory k, ExactOut memory e, Outcome memory own, bool hinted) internal {
        string memory route = string.concat(e.label, hinted ? ", the Router hinted" : ", the Router");
        uint256 before = _tokenIn(k.isToken0Out).balanceOf(taker);
        Outcome memory r = _routed(k.isToken0Out, e, hinted);
        assertTrue(r.run.ok, string.concat(route, ": lands on the quoted input"));
        assertEq(
            _tokenIn(k.isToken0Out).balanceOf(taker), before, string.concat(route, ": takes exactly the quoted input")
        );
        assertEq(r.run.out, e.delivered, string.concat(route, ": pays what the pair's own swap pays"));
        assertEq(r.run.pairState, own.run.pairState, string.concat(route, ": books the pair as its own swap does"));
        assertEq(r.run.pairWrites, own.run.pairWrites, string.concat(route, ": writes the same pair slots"));
        _check(route);
        _assertSamePool(own.pool, r.pool, route);
        _assertSameBook(own.book, r.book, route);
        _assertSameFills(own.fills, r.fills, route);
    }

    function _routed(bool isToken0Out, ExactOut memory e, bool hinted) internal returns (Outcome memory r_) {
        (r_.run, r_.fills) = this.recordExactOutFills(isToken0Out, e.needIn, e.target, e.plan, hinted);
        r_.pool = _readPool();
        r_.book = _readBook();
    }

    function _logCoverage(string memory what, Coverage memory cov) internal pure {
        string memory makers = string.concat(
            _tally(" swaps ", cov.swaps), _tally(" refused ", cov.refused), _tally(" fills ", cov.fills)
        );
        makers =
            string.concat(makers, _tally(" filledWhole ", cov.filledWhole), _tally(" keptEveryWei ", cov.keptEveryWei));
        makers = string.concat(makers, _tally(" exits ", cov.exits), _tally(" cells ", cov.cells));
        string memory takers = string.concat(_tally(" hints ", cov.hints), _tally(" hintsRefused ", cov.hintsRefused));
        takers = string.concat(takers, _tally(" exactOuts ", cov.exactOuts), _tally(" shortByOne ", cov.shortByOne));
        takers = string.concat(takers, _tally(" stale ", cov.stale));
        console2.log(string.concat("NOLOSS|", what, "|", makers));
        console2.log(string.concat("NOLOSS|", what, "|", takers));
    }

    function _tally(string memory key, uint256 count) internal pure returns (string memory tally_) {
        tally_ = string.concat(key, vm.toString(count));
    }

    function _wholeBookInput(bool isToken0Out) internal view returns (bool found_, uint256 input_) {
        (bool whole, uint16 plan) = _quotedPlan(isToken0Out, uint128(_reserveIn(isToken0Out)));
        if (whole) (found_,, input_) = _planReaching(isToken0Out, plan);
    }
}
