// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    LiquidationCommittedData,
    LoanId,
    LoanInfo,
    Order,
    OrderFilledData,
    OrderValue,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { IUniPoolSupplyToken } from "../../src/interfaces/IUniPoolSupplyToken.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { HumanSpecLendFixture } from "./HumanSpecLend.t.sol";

abstract contract HumanSpecRoundingFixture is HumanSpecLendFixture {
    uint256 internal constant K_SWAP = 0;
    uint256 internal constant K_FILL_TICK = 1;
    uint256 internal constant K_MAKER_SIMPLE = 2;
    uint256 internal constant K_MAKER_LENT = 3;
    uint256 internal constant K_PLACE = 4;
    uint256 internal constant K_EXIT_SIMPLE = 5;
    uint256 internal constant K_EXIT_LENT = 6;
    uint256 internal constant K_LIQ_DEPOSIT = 7;
    uint256 internal constant K_LIQ_CLOSE = 8;
    uint256 internal constant K_MINT = 9;
    uint256 internal constant K_BURN = 10;
    uint256 internal constant K_LP_ROUND_TRIP = 11;
    uint256 internal constant K_LEND = 12;
    uint256 internal constant K_LEND_SHARES = 13;
    uint256 internal constant K_UNLEND_SHARES = 14;
    uint256 internal constant K_UNLEND_ASSETS = 15;
    uint256 internal constant K_BORROW = 16;
    uint256 internal constant K_REPAY = 17;
    uint256 internal constant K_ACCRUE = 18;
    uint256 internal constant K_PROTOCOL_FEE = 19;
    uint256 internal constant K_SETTLE = 20;
    uint256 internal constant KINDS = 21;
    uint256 internal constant CASES = 20;
    uint256 internal constant RANDOM_OPS = 15;
    int256 internal constant VIEW_ROUNDING = 3;

    struct Watch {
        int256 o0;
        int256 o1;
    }

    struct Basis {
        uint256 b0;
        uint256 b1;
        uint256 supply;
    }

    struct Two {
        uint256 a;
        uint256 b;
    }

    struct Payees {
        uint256[2] balance;
        int256[2] cover;
        uint256[2] basis;
        uint256[] held;
    }

    uint256[KINDS] internal seen;
    uint256[KINDS] internal over;
    uint256[KINDS] internal under;
    int256[KINDS] internal keptLeast;
    int256[KINDS] internal keptMost;
    int256[KINDS] internal keptLeastNetOfLentHandback;
    bool[KINDS] internal watched;
    uint256 internal previewMisses;
    uint256 internal largestPreviewMiss;
    uint256 internal diluted;
    uint256 internal settlesThatMovedATokenOut;
    uint256 internal settlesThatTookTheCover;
    uint256 internal settlesThatRaisedAHolding;
    uint256 internal settlesThatPaidTheLps;
    int256 internal leastOwnerless = type(int256).max;
    uint256 internal freshCount;

    uint256[] internal orders;
    LoanId[] internal loans;
    address[] internal positionOwners;
    int24[] internal positionTicks;

    function _kindName(uint256 k) internal pure returns (string memory name_) {
        string[KINDS] memory names = [
            "swap taker",
            "fillTick taker",
            "simple order filled",
            "lent order filled",
            "order placed",
            "simple order exit",
            "lent order exit",
            "liquidity deposit",
            "liquidity close",
            "LP mint",
            "LP burn",
            "LP mint then burn",
            "lendAssets",
            "lendShares",
            "unlendShares",
            "unlendAssets",
            "borrow",
            "repay",
            "interest accrual",
            "protocol fee sweep",
            "liquidation settle"
        ];
        name_ = names[k];
    }

    function _roundingShape(uint256 i) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256 c = i % CURVES;
        uint256 pass = (i / CURVES) % 2;
        uint256 pick = (c + 2 * pass) % 5;
        s_ = Shape({
            tier: _matrixTier(c + 3 * pass),
            curve: c,
            fee: uint8((c + pass) % 4),
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1]
        });
    }

    function _fresh() internal returns (address who_) {
        who_ = address(uint160(uint256(keccak256(abi.encode("human spec rounding owner", ++freshCount)))));
    }

    function _token(bool isToken0) internal view returns (MockERC20Flex token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _pay(address who, bool isToken0, uint256 amount) internal {
        MockERC20Flex t = _token(isToken0);
        t.mint(who, amount);
        vm.prank(who);
        t.approve(address(pair), type(uint256).max);
    }

    function _views() internal view returns (IUniPoolPairViews views_) {
        views_ = IUniPoolPairViews(address(pair));
    }

    function _supplyToken(bool isToken0) internal view returns (IUniPoolSupplyToken token_) {
        (address s0, address s1) = _p().getSupplyTokens();
        token_ = IUniPoolSupplyToken(isToken0 ? s0 : s1);
    }

    function _position(address who, bool isToken0) internal view returns (uint256 shares_, uint256 value_) {
        (, uint128 shares, uint256 value) = _p().getSupplyPosition(who, isToken0);
        (shares_, value_) = (shares, value);
    }

    function _precisions() internal view returns (uint64 p0_, uint64 p1_) {
        (,,,, p0_, p1_) = _p().getCurveParams();
    }

    function _resetTally() internal {
        for (uint256 k; k < KINDS; ++k) {
            seen[k] = 0;
            over[k] = 0;
            under[k] = 0;
            keptLeast[k] = 0;
            keptMost[k] = 0;
            keptLeastNetOfLentHandback[k] = 0;
            watched[k] = false;
        }
        previewMisses = 0;
        largestPreviewMiss = 0;
        diluted = 0;
        settlesThatMovedATokenOut = 0;
        settlesThatTookTheCover = 0;
        settlesThatRaisedAHolding = 0;
        settlesThatPaidTheLps = 0;
        leastOwnerless = type(int256).max;
    }

    function _watch() internal returns (Watch memory w_) {
        try pair.stabilize() { } catch { }
        (w_.o0,) = _p().getRoundingSurplus(true);
        (w_.o1,) = _p().getRoundingSurplus(false);
    }

    function _keep(uint256 k, int256 d, int256 lentHandback) internal {
        if (!watched[k]) {
            (watched[k], keptLeast[k], keptMost[k]) = (true, d, d);
            keptLeastNetOfLentHandback[k] = d + lentHandback;
            return;
        }
        if (d < keptLeast[k]) keptLeast[k] = d;
        if (d > keptMost[k]) keptMost[k] = d;
        if (d + lentHandback < keptLeastNetOfLentHandback[k]) keptLeastNetOfLentHandback[k] = d + lentHandback;
    }

    function _lessThanAShareEach(uint256 lentPartialFills, uint256 supplyIndex) internal pure returns (int256 most_) {
        most_ = int256(FixedPointMathLib.fullMulDivUp(lentPartialFills, supplyIndex, RAY));
    }

    function _kept(uint256 k, Watch memory w) internal {
        Two memory noLentPartialFills;
        _kept(k, w, noLentPartialFills);
    }

    function _kept(uint256 k, Watch memory w, Two memory lentPartialFills) internal {
        (int256 a0,) = _p().getRoundingSurplus(true);
        (int256 a1,) = _p().getRoundingSurplus(false);
        (uint256 l0, uint256 l1) = _p().getLastYieldAccumulator();
        _keep(k, a0 - w.o0, _lessThanAShareEach(lentPartialFills.a, l0));
        _keep(k, a1 - w.o1, _lessThanAShareEach(lentPartialFills.b, l1));
        if (a0 < leastOwnerless) leastOwnerless = a0;
        if (a1 < leastOwnerless) leastOwnerless = a1;
    }

    function _due(uint256 k, uint256 got, uint256 due) internal {
        ++seen[k];
        if (got > due) {
            if (got - due > over[k]) over[k] = got - due;
        } else if (due - got > under[k]) {
            under[k] = due - got;
        }
    }

    function _exact(uint256 got, uint256 preview) internal {
        if (got == preview) return;
        ++previewMisses;
        uint256 miss = got > preview ? got - preview : preview - got;
        if (miss > largestPreviewMiss) largestPreviewMiss = miss;
    }

    function _makers(Vm.Log[] memory logs) internal returns (Two memory lentPartialFills_) {
        (uint64 p0, uint64 p1) = _precisions();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            int24 tick = int24(uint24(uint256(logs[i].topics[1]) >> 232));
            uint256 due = Sweep._outToIn(d.inputIsToken0, d.filledInput, TickMath._calcPriceAtTick(tick, grid), p0, p1);
            _due(d.isLent ? K_MAKER_LENT : K_MAKER_SIMPLE, d.makerOutput, due);
            if (d.isLent && !d.massClosed) {
                if (d.inputIsToken0) ++lentPartialFills_.a;
                else ++lentPartialFills_.b;
            }
        }
    }

    function _swapJudged(bool isToken0Out, uint256 amount) internal returns (bool ok_) {
        if (amount == 0 || amount > type(uint128).max) return false;
        Watch memory w = _watch();
        (bool quoted, uint128 quote) = _quotedOut(isToken0Out, uint128(amount));
        if (!quoted) return false;
        _pay(taker, !isToken0Out, amount);
        uint256 before = _tokenOut(isToken0Out).balanceOf(taker);
        SwapParams memory params = SwapParams({
            amountIn: uint128(amount), amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: ""
        });
        vm.recordLogs();
        vm.prank(taker);
        try pair.swap(params) {
            ok_ = true;
        } catch { }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok_) return false;
        _due(K_SWAP, _tokenOut(isToken0Out).balanceOf(taker) - before, quote);
        _kept(K_SWAP, w, _makers(logs));
    }

    function _takerPaidTheTickPrice(bool isToken0Out, int24 tick, uint256 got, uint256 paid) internal {
        (uint64 p0, uint64 p1) = _precisions();
        uint256 cost = Sweep._outToInCeil(isToken0Out, got, TickMath._calcPriceAtTick(tick, grid), p0, p1);
        if (paid < cost && cost - paid > over[K_FILL_TICK]) over[K_FILL_TICK] = cost - paid;
    }

    function _fillJudged(bool isToken0Out, int24 tick, uint256 amount) internal returns (bool ok_) {
        if (amount == 0 || amount > type(uint128).max) return false;
        Watch memory w = _watch();
        Two memory quote;
        try _p().quoteFillTick(isToken0Out, tick, uint128(amount)) returns (uint128 out, uint128 used) {
            (quote.a, quote.b) = (out, used);
        } catch {
            return false;
        }
        _pay(arb, !isToken0Out, amount);
        Two memory before = Two({ a: _tokenOut(isToken0Out).balanceOf(arb), b: _tokenIn(isToken0Out).balanceOf(arb) });
        FillTickParams memory params =
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: uint128(amount), amountOut: 0, to: arb });
        vm.recordLogs();
        vm.prank(arb);
        try pair.fillTick(params) returns (uint128, uint128) {
            ok_ = true;
        } catch { }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok_) return false;
        uint256 got = _tokenOut(isToken0Out).balanceOf(arb) - before.a;
        uint256 paid = before.b - _tokenIn(isToken0Out).balanceOf(arb);
        _due(K_FILL_TICK, got, quote.a);
        _exact(paid, quote.b);
        _takerPaidTheTickPrice(isToken0Out, tick, got, paid);
        _kept(K_FILL_TICK, w, _makers(logs));
    }

    function _placeJudged(address who, bool isToken0, uint256 amount, int24 tick, bool lent)
        internal
        returns (uint256 id_)
    {
        if (amount == 0 || amount > type(uint128).max) return 0;
        Watch memory w = _watch();
        _pay(who, isToken0, amount);
        uint256 before = _token(isToken0).balanceOf(who);
        vm.prank(who);
        try pair.placeOrder(isToken0, tick, uint128(amount), lent, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            id_ = id;
        } catch {
            return 0;
        }
        uint256 pulled = before - _token(isToken0).balanceOf(who);
        _due(K_PLACE, OrderBook.getOrderValue(_views(), id_).value, pulled);
        _kept(K_PLACE, w);
        orders.push(id_);
    }

    function _exitJudged(uint256 id) internal returns (bool ok_) {
        Order memory o = OrderBook.getOrder(_views(), id);
        if (o.owner == address(0)) return false;
        Watch memory w = _watch();
        OrderValue memory due = OrderBook.getOrderValue(_views(), id);
        Two memory before =
            Two({ a: _token(o.inputIsToken0).balanceOf(o.owner), b: _token(!o.inputIsToken0).balanceOf(o.owner) });
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(o.owner);
        try pair.cancelOrder(id, 0, true, address(0), batch) returns (uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch { }
        if (!ok_) return false;
        uint256 k = o.isLent ? K_EXIT_LENT : K_EXIT_SIMPLE;
        _due(k, _token(o.inputIsToken0).balanceOf(o.owner) - before.a, due.value);
        _due(k, _token(!o.inputIsToken0).balanceOf(o.owner) - before.b, due.fixedOutput + due.yieldOutput);
        _kept(k, w);
    }

    function _previewDeposit(int24 tick, uint256 m0, uint256 m1)
        internal
        view
        returns (uint256 shares_, Two memory preview_)
    {
        try _p().previewLiquidityDeposit(tick, uint128(m0), uint128(m1)) returns (uint256 s, uint256 a0, uint256 a1) {
            (shares_, preview_.a, preview_.b) = (s, a0, a1);
        } catch { }
    }

    function _depositJudged(address who, bool isToken0, int24 tick, uint256 amount) internal returns (bool ok_) {
        if (amount == 0 || amount > type(uint128).max / 4) return false;
        Watch memory w = _watch();
        Two memory m = Two({ a: isToken0 ? amount : 0, b: isToken0 ? 0 : amount });
        (uint256 shares, Two memory preview) = _previewDeposit(tick, m.a, m.b);
        if (shares == 0) {
            uint256 other = 4 * amount * _unit(!isToken0) / _unit(isToken0) + 4 * _unit(!isToken0);
            m = Two({ a: isToken0 ? amount : other, b: isToken0 ? other : amount });
            (shares, preview) = _previewDeposit(tick, m.a, m.b);
        }
        if (shares == 0) return false;
        _pay(who, true, m.a);
        _pay(who, false, m.b);
        Two memory before = Two({ a: token0.balanceOf(who), b: token1.balanceOf(who) });
        vm.prank(who);
        try pair.placeLiquidity(tick, uint128(m.a), uint128(m.b), 0, address(0)) returns (
            uint128 minted, uint128, uint128
        ) {
            ok_ = true;
            _exact(minted, shares);
        } catch { }
        if (!ok_) return false;
        Two memory pulled = Two({ a: before.a - token0.balanceOf(who), b: before.b - token1.balanceOf(who) });
        _exact(pulled.a, preview.a);
        _exact(pulled.b, preview.b);
        (uint256 v0, uint256 v1) = _p().previewLiquidityClose(who, tick, 1e18);
        _due(K_LIQ_DEPOSIT, v0, pulled.a);
        _due(K_LIQ_DEPOSIT, v1, pulled.b);
        positionOwners.push(who);
        positionTicks.push(tick);
        _kept(K_LIQ_DEPOSIT, w);
    }

    function _keptBeforeTheClose(address who, int24 tick, uint256 fractionWad, uint256 held)
        internal
        returns (Two memory kept_)
    {
        uint256 beforeClose = vm.snapshotState();
        vm.prank(who);
        try pair.closeLiquidity(tick, fractionWad, address(0)) returns (uint256, uint256) { } catch { }
        uint256 keptShares = _p().getLiquidityPosition(who, tick).shares;
        vm.revertToState(beforeClose);
        if (keptShares != 0 && keptShares < held) {
            vm.prank(who);
            pair.transferLiquidity(
                tick, uint128(held - keptShares), address(uint160(uint256(keccak256("rounding kept shares")))), ""
            );
            (kept_.a, kept_.b) = _p().previewLiquidityClose(who, tick, 1e18);
        }
        vm.revertToStateAndDelete(beforeClose);
    }

    function _closeJudged(address who, int24 tick, uint256 fractionWad) internal returns (bool ok_) {
        uint256 held = _p().getLiquidityPosition(who, tick).shares;
        if (held == 0) return false;
        Watch memory w = _watch();
        Two memory preview;
        (preview.a, preview.b) = _p().previewLiquidityClose(who, tick, fractionWad);
        Two memory whole;
        (whole.a, whole.b) = _p().previewLiquidityClose(who, tick, 1e18);
        Two memory kept = _keptBeforeTheClose(who, tick, fractionWad, held);
        Two memory before = Two({ a: token0.balanceOf(who), b: token1.balanceOf(who) });
        vm.prank(who);
        try pair.closeLiquidity(tick, fractionWad, address(0)) returns (uint256, uint256) {
            ok_ = true;
        } catch { }
        if (!ok_) return false;
        Two memory got = Two({ a: token0.balanceOf(who) - before.a, b: token1.balanceOf(who) - before.b });
        _exact(got.a, preview.a);
        _exact(got.b, preview.b);
        _due(K_LIQ_CLOSE, got.a, whole.a > kept.a ? whole.a - kept.a : 0);
        _due(K_LIQ_CLOSE, got.b, whole.b > kept.b ? whole.b - kept.b : 0);
        _kept(K_LIQ_CLOSE, w);
    }

    function _basis() internal view returns (Basis memory b_) {
        (b_.b0, b_.b1) = _p().getMintBasis();
        b_.supply = _p().getLPSupply();
    }

    function _perLp(uint256 k, Basis memory a, Basis memory b) internal {
        ++seen[k];
        if (b.b0 * a.supply < a.b0 * b.supply || b.b1 * a.supply < a.b1 * b.supply) ++diluted;
    }

    function _mintJudged(address who, uint256 amount0) internal returns (uint256 minted_, Two memory paid_) {
        Watch memory w = _watch();
        Basis memory a = _basis();
        if (a.b0 == 0 || amount0 == 0 || amount0 > type(uint128).max / 2) return (0, paid_);
        uint256 amount1 = FixedPointMathLib.fullMulDiv(amount0, a.b1, a.b0);
        if (amount1 == 0 || amount1 > type(uint128).max) return (0, paid_);
        _pay(who, true, amount0);
        _pay(who, false, amount1);
        Two memory before = Two({ a: token0.balanceOf(who), b: token1.balanceOf(who) });
        vm.prank(who);
        try pair.mint(uint128(amount0), uint128(amount1), who, "") returns (uint256 liquidity) {
            minted_ = liquidity;
        } catch {
            return (0, paid_);
        }
        paid_ = Two({ a: before.a - token0.balanceOf(who), b: before.b - token1.balanceOf(who) });
        _perLp(K_MINT, a, _basis());
        _kept(K_MINT, w);
    }

    function _burnJudged(address who, uint256 lpAmount) internal returns (bool ok_, Two memory got_) {
        if (lpAmount == 0) return (false, got_);
        Watch memory w = _watch();
        Basis memory a = _basis();
        Two memory before = Two({ a: token0.balanceOf(who), b: token1.balanceOf(who) });
        vm.prank(who);
        try pair.burn(lpAmount, who) returns (uint128, uint128) {
            ok_ = true;
        } catch {
            return (false, got_);
        }
        got_ = Two({ a: token0.balanceOf(who) - before.a, b: token1.balanceOf(who) - before.b });
        _perLp(K_BURN, a, _basis());
        _kept(K_BURN, w);
    }

    function _roundTripJudged(uint256 amount0) internal returns (bool ok_) {
        address who = _fresh();
        (uint256 minted, Two memory paid) = _mintJudged(who, amount0);
        if (minted == 0) return false;
        (bool burned, Two memory got) = _burnJudged(who, minted);
        if (!burned) return false;
        _due(K_LP_ROUND_TRIP, got.a, paid.a);
        _due(K_LP_ROUND_TRIP, got.b, paid.b);
        ok_ = true;
    }

    function _lendJudged(address who, bool isToken0, uint256 assets) internal returns (bool ok_) {
        assets = FixedPointMathLib.min(assets, _p().getMaxLendAssets(isToken0));
        if (assets == 0) return false;
        Watch memory w = _watch();
        uint256 preview = _supplyToken(isToken0).previewDeposit(assets);
        Two memory before;
        (before.a, before.b) = _position(who, isToken0);
        vm.prank(who);
        try pair.lendAssets(isToken0, uint128(assets), address(0)) returns (uint128 shares, uint128) {
            ok_ = true;
            _exact(shares, preview);
        } catch { }
        if (!ok_) return false;
        Two memory afterLend;
        (afterLend.a, afterLend.b) = _position(who, isToken0);
        _exact(afterLend.a - before.a, preview);
        _due(K_LEND, afterLend.b - before.b, assets);
        _kept(K_LEND, w);
    }

    function _lendSharesJudged(address who, bool isToken0, uint256 shares) internal returns (bool ok_) {
        shares = FixedPointMathLib.min(shares, _supplyToken(isToken0).maxMint(who));
        if (shares == 0 || shares > type(uint128).max) return false;
        Watch memory w = _watch();
        uint256 price = _supplyToken(isToken0).previewMint(shares);
        Two memory before;
        (before.a, before.b) = _position(who, isToken0);
        uint256 balance = _token(isToken0).balanceOf(who);
        vm.prank(who);
        try pair.lendShares(isToken0, uint128(shares), address(0)) returns (uint128 assets, uint128) {
            ok_ = true;
            _exact(assets, price);
        } catch { }
        if (!ok_) return false;
        uint256 pulled = balance - _token(isToken0).balanceOf(who);
        _exact(pulled, price);
        Two memory afterLend;
        (afterLend.a, afterLend.b) = _position(who, isToken0);
        _exact(afterLend.a - before.a, shares);
        _due(K_LEND_SHARES, afterLend.b - before.b, pulled);
        _kept(K_LEND_SHARES, w);
    }

    function _maxUnlendShares(address who, bool isToken0) internal view returns (uint256 most_) {
        try _p().getMaxUnlendShares(who, isToken0) returns (uint128 m) {
            most_ = m;
        } catch { }
    }

    function _maxUnlendAssets(address who, bool isToken0) internal view returns (uint256 most_) {
        try _p().getMaxUnlendAssets(who, isToken0) returns (uint128 m) {
            most_ = m;
        } catch { }
    }

    function _unlendSharesJudged(address who, bool isToken0, uint256 shares) internal returns (bool ok_) {
        shares = FixedPointMathLib.min(shares, _maxUnlendShares(who, isToken0));
        if (shares == 0) return false;
        Watch memory w = _watch();
        uint256 preview = _supplyToken(isToken0).previewRedeem(shares);
        (, uint256 valueBefore) = _position(who, isToken0);
        uint256 balance = _token(isToken0).balanceOf(who);
        vm.prank(who);
        try pair.unlendShares(isToken0, uint128(shares), address(0)) returns (uint256 withdrawn, uint128) {
            ok_ = true;
            _exact(withdrawn, preview);
        } catch { }
        if (!ok_) return false;
        uint256 got = _token(isToken0).balanceOf(who) - balance;
        _exact(got, preview);
        (, uint256 valueAfter) = _position(who, isToken0);
        _due(K_UNLEND_SHARES, got, valueBefore - valueAfter);
        _kept(K_UNLEND_SHARES, w);
    }

    function _unlendAssetsJudged(address who, bool isToken0, uint256 assets) internal returns (bool ok_) {
        assets = FixedPointMathLib.min(assets, _maxUnlendAssets(who, isToken0));
        if (assets == 0) return false;
        Watch memory w = _watch();
        uint256 preview = _supplyToken(isToken0).previewWithdraw(assets);
        Two memory before;
        (before.a, before.b) = _position(who, isToken0);
        uint256 balance = _token(isToken0).balanceOf(who);
        vm.prank(who);
        try pair.unlendAssets(isToken0, uint128(assets), address(0)) returns (uint128 burned, uint128) {
            ok_ = true;
            _exact(burned, preview);
        } catch { }
        if (!ok_) return false;
        uint256 got = _token(isToken0).balanceOf(who) - balance;
        _exact(got, assets);
        Two memory afterExit;
        (afterExit.a, afterExit.b) = _position(who, isToken0);
        _exact(before.a - afterExit.a, preview);
        _due(K_UNLEND_ASSETS, got, before.b - afterExit.b);
        _kept(K_UNLEND_ASSETS, w);
    }

    function _borrowJudged(address who, bool isToken0, uint256 wanted) internal returns (bool ok_) {
        (bool found, BorrowParams memory bp) = _loanWithRoom(who, isToken0, wanted);
        if (!found) return false;
        Watch memory w = _watch();
        uint256 balance = _token(isToken0).balanceOf(who);
        LoanId id;
        vm.prank(who);
        try pair.borrow(bp) returns (LoanId loanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            (ok_, id) = (true, loanId);
        } catch { }
        if (!ok_) return false;
        loans.push(id);
        _due(K_BORROW, _token(isToken0).balanceOf(who) - balance, bp.loanParams.amountOut);
        uint256 booked = LoanBook.getLoan(_views(), id).amount;
        if (booked < bp.loanParams.amountOut && bp.loanParams.amountOut - booked > over[K_BORROW]) {
            over[K_BORROW] = bp.loanParams.amountOut - booked;
        }
        _kept(K_BORROW, w);
    }

    function _repayJudged(LoanId id) internal returns (bool ok_) {
        if (!LoanBook.getIsLoanActive(_views(), id)) return false;
        LoanInfo memory l = LoanBook.getLoan(_views(), id);
        Watch memory w = _watch();
        _pay(l.owner, l.isToken0, 2 * uint256(l.amount) + 10 * _unit(l.isToken0));
        uint256 held = _token(!l.isToken0).balanceOf(l.owner);
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        RepayParams memory params = RepayParams({
            loanId: id,
            amount: l.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: true,
            callbackData: ""
        });
        vm.prank(l.owner);
        try pair.repay(params, batch) returns (bool, uint256, bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch { }
        if (!ok_) return false;
        uint256 returned = _token(!l.isToken0).balanceOf(l.owner) - held;
        if (l.isLent) ++seen[K_REPAY];
        else _due(K_REPAY, returned, l.collateral);
        _kept(K_REPAY, w);
    }

    function _accrueJudged(uint256 secs) internal returns (bool ok_) {
        Watch memory w = _watch();
        _nextBlock(secs);
        try pair.updateState() {
            ok_ = true;
        } catch { }
        ++seen[K_ACCRUE];
        _kept(K_ACCRUE, w);
        _settleJudged();
    }

    function _cover(bool isToken0) internal view returns (int256 cover_) {
        cover_ = _X(isToken0) - int256(_credit(isToken0));
    }

    function _held() internal view returns (uint256[] memory held_) {
        address[2] memory lenders = [theLender, carol];
        held_ = new uint256[](4 + 2 * orders.length);
        for (uint256 i; i < 4; ++i) {
            (, held_[i]) = _position(lenders[i / 2], i % 2 == 0);
        }
        for (uint256 j; j < orders.length; ++j) {
            if (OrderBook.getOrder(_views(), orders[j]).owner == address(0)) continue;
            OrderValue memory v = OrderBook.getOrderValue(_views(), orders[j]);
            held_[4 + 2 * j] = v.value;
            held_[5 + 2 * j] = v.fixedOutput + v.yieldOutput;
        }
    }

    function _payees() internal view returns (Payees memory p_) {
        p_.balance = [token0.balanceOf(address(pair)), token1.balanceOf(address(pair))];
        p_.cover = [_cover(true), _cover(false)];
        (p_.basis[0], p_.basis[1]) = _p().getMintBasis();
        p_.held = _held();
    }

    function _seizedInto(Vm.Log[] memory logs) internal view returns (uint256[2] memory into_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.LiquidationCommitted.selector) continue;
            (LiquidationCommittedData memory d, uint128 shares) =
                abi.decode(logs[i].data, (LiquidationCommittedData, uint128));
            uint256 c = d.isToken0 ? 1 : 0;
            uint256 image = shares == 0 ? 0 : _supplyToken(c == 0).convertToAssets(shares) + 1;
            into_[c] += d.collateralSeized - d.lentCollateralSeized
            + FixedPointMathLib.max(d.lentCollateralSeized, image);
        }
    }

    function _settleJudged() internal {
        Watch memory w;
        (w.o0,) = _p().getRoundingSurplus(true);
        (w.o1,) = _p().getRoundingSurplus(false);
        Payees memory a = _payees();
        vm.recordLogs();
        bool settled;
        try pair.stabilize() {
            settled = true;
        } catch { }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!settled) return;
        ++seen[K_SETTLE];
        Payees memory b = _payees();
        uint256[2] memory seized = _seizedInto(logs);
        for (uint256 k; k < 2; ++k) {
            if (b.balance[k] < a.balance[k]) ++settlesThatMovedATokenOut;
            if (b.cover[k] < a.cover[k]) ++settlesThatTookTheCover;
            if (b.basis[k] > a.basis[k] + seized[k] + 1) ++settlesThatPaidTheLps;
        }
        for (uint256 j; j < a.held.length; ++j) {
            if (b.held[j] > a.held[j]) ++settlesThatRaisedAHolding;
        }
        _kept(K_SETTLE, w);
    }

    function _sweepJudged() internal returns (bool ok_) {
        Watch memory w = _watch();
        Two memory due = Two({ a: _p().getRealizedFeeReserve(true), b: _p().getRealizedFeeReserve(false) });
        address collector = _p().getFeeCollector();
        Two memory before = Two({ a: token0.balanceOf(collector), b: token1.balanceOf(collector) });
        try pair.distributeProtocolFees() {
            ok_ = true;
        } catch { }
        if (!ok_) return false;
        _due(K_PROTOCOL_FEE, token0.balanceOf(collector) - before.a, due.a);
        _due(K_PROTOCOL_FEE, token1.balanceOf(collector) - before.b, due.b);
        _kept(K_PROTOCOL_FEE, w);
    }

    function _odd(bool isToken0, uint256 units, uint256 salt) internal view returns (uint256 amount_) {
        amount_ = units * _unit(isToken0) + 12_345 + salt * 7919;
    }

    function _lentRoom(bool isToken0, int24 tick) internal view returns (uint256 room_) {
        room_ = _availableLentOrder(tick, isToken0);
    }

    function _crowdSide(bool isToken0, uint256 salt) internal {
        uint256 unit = _unit(isToken0);
        _lendJudged(theLender, isToken0, FixedPointMathLib.min(_p().getMaxLendAssets(isToken0) / 4, 4000 * unit) + salt);
        _placeJudged(bob, isToken0, _odd(isToken0, 900, salt), _orderTick(isToken0, 2), false);
        int24 lentTick = _orderTick(isToken0, 3);
        uint256 half = _lentRoom(isToken0, lentTick) / 2;
        bool lent = half > unit;
        _placeJudged(
            bob,
            isToken0,
            lent ? FixedPointMathLib.min(half, _odd(isToken0, 1100, salt)) : _odd(isToken0, 1100, salt),
            lentTick,
            lent
        );
        _depositJudged(carol, isToken0, _orderTick(isToken0, 4), _odd(isToken0, 700, salt));
        _borrowJudged(theBorrower, isToken0, _odd(isToken0, 1500, salt));
    }

    function _crowd(uint256 salt) internal {
        delete orders;
        delete loans;
        delete positionOwners;
        delete positionTicks;
        _crowdSide(true, salt);
        _crowdSide(false, salt + 1);
        _accrueJudged(20 days);
        _check("the crowded pool, seasoned");
    }

    function _openCase(uint256 i) internal {
        _openSeasoned(_roundingShape(i));
        _crowd(i);
    }

    function _forEachCase(function(uint256) internal scenario) internal {
        for (uint256 i; i < CASES; ++i) {
            uint256 freePointer = FrameMemory.mark();
            _openCase(i);
            scenario(i);
            _check("after the case");
            FrameMemory.release(freePointer);
        }
    }

    function _orderInputValue(uint256 id) internal view returns (bool ok_, bool isToken0_, int24 tick_, uint256 v_) {
        Order memory o = OrderBook.getOrder(_views(), id);
        if (o.owner == address(0)) return (false, false, 0, 0);
        (ok_, isToken0_, tick_, v_) = (true, o.inputIsToken0, o.tick, OrderBook.getOrderValue(_views(), id).value);
    }

    function _fillOrderPart(uint256 id, uint256 divisor) internal returns (bool ok_) {
        (bool live, bool isToken0, int24 tick, uint256 value) = _orderInputValue(id);
        if (!live || value == 0) return false;
        (uint64 p0, uint64 p1) = _precisions();
        uint256 cost = Sweep._outToInCeil(isToken0, value / divisor, TickMath._calcPriceAtTick(tick, grid), p0, p1);
        ok_ = _fillJudged(isToken0, tick, cost + cost / 50 + 3);
    }

    function _randomOrder(uint256 seed) internal view returns (bool found_, uint256 id_) {
        if (orders.length == 0) return (false, 0);
        id_ = orders[seed % orders.length];
        found_ = OrderBook.getOrder(_views(), id_).owner != address(0);
    }

    function _randomOp(uint256 seed) internal {
        uint256 op = seed % RANDOM_OPS;
        bool side = (seed >> 8) % 2 == 0;
        uint256 unit = _unit(side);
        uint256 size = _bound(seed >> 16, unit / 100 + 1, 3000 * unit) + (seed >> 200) % 9973;
        if (op == 0) {
            _swapJudged(side, _reserveIn(side) / _bound(seed >> 40, 20, 5000) + (seed >> 180) % 997);
        } else if (op == 1) {
            (bool found, uint256 id) = _randomOrder(seed >> 24);
            if (found) _fillOrderPart(id, 1 + (seed >> 32) % 4);
        } else if (op == 2) {
            _placeJudged(bob, side, size, _orderTick(side, 1 + (seed >> 48) % 5), false);
        } else if (op == 3) {
            int24 tick = _orderTick(side, 1 + (seed >> 48) % 5);
            uint256 room = _lentRoom(side, tick);
            if (room > 2 * _minAmount(side)) {
                _placeJudged(bob, side, _bound(size, _minAmount(side), room / 2), tick, true);
            }
        } else if (op == 4) {
            (bool found, uint256 id) = _randomOrder(seed >> 24);
            if (found) _exitJudged(id);
        } else if (op == 5) {
            _depositJudged(_fresh(), side, _orderTick(side, 1 + (seed >> 48) % 5), size);
        } else if (op == 6) {
            if (positionOwners.length != 0) {
                uint256 k = (seed >> 24) % positionOwners.length;
                _closeJudged(positionOwners[k], positionTicks[k], _bound(seed >> 64, 1e15, 1e18));
            }
        } else if (op == 7) {
            _mintJudged(lp2, size);
        } else if (op == 8) {
            _burnJudged(lp2, lpOf(address(pair)).balanceOf(lp2) / _bound(seed >> 24, 3, 400));
        } else if (op == 9) {
            if ((seed >> 30) % 2 == 0) _lendJudged(theLender, side, size);
            else _lendSharesJudged(theLender, side, size);
        } else if (op == 10) {
            (uint256 shares,) = _position(theLender, side);
            if ((seed >> 30) % 2 == 0) _unlendSharesJudged(theLender, side, shares / _bound(seed >> 32, 1, 7) + 1);
            else _unlendAssetsJudged(theLender, side, size);
        } else if (op == 11) {
            _borrowJudged(theBorrower, side, size);
        } else if (op == 12) {
            if (loans.length != 0) _repayJudged(loans[(seed >> 24) % loans.length]);
        } else if (op == 13) {
            _accrueJudged(_bound(seed >> 24, 12, 20 days));
        } else {
            _sweepJudged();
        }
    }

    function _logTally(string memory what) internal view {
        console2.log(string.concat("ROUNDING|", what));
        for (uint256 k; k < KINDS; ++k) {
            console2.log(
                string.concat(
                    "ROUNDING|",
                    _kindName(k),
                    "|seen ",
                    vm.toString(seen[k]),
                    "|over ",
                    vm.toString(over[k]),
                    "|under ",
                    vm.toString(under[k]),
                    "|kept least ",
                    vm.toString(keptLeast[k]),
                    "|kept most ",
                    vm.toString(keptMost[k]),
                    "|kept least net of lent handback ",
                    vm.toString(keptLeastNetOfLentHandback[k])
                )
            );
        }
        console2.log(
            string.concat(
                "ROUNDING|preview misses ",
                vm.toString(previewMisses),
                "|largest ",
                vm.toString(largestPreviewMiss),
                "|LP dilutions ",
                vm.toString(diluted),
                "|least ownerless ",
                vm.toString(leastOwnerless)
            )
        );
    }

    function _assertNobodyGotMoreThanItsDue() internal view {
        for (uint256 k; k < KINDS; ++k) {
            assertEq(over[k], 0, string.concat(_kindName(k), ": someone received more than its exact due"));
            if (watched[k] && k != K_SETTLE) {
                assertGe(
                    keptLeastNetOfLentHandback[k],
                    k == K_ACCRUE ? -VIEW_ROUNDING : int256(0),
                    string.concat(_kindName(k), ": the operation took from the ownerless surplus")
                );
            }
        }
        assertEq(previewMisses, 0, "an operation paid other than its own preview or quote");
        assertEq(diluted, 0, "a mint or a burn lowered the value of an LP token");
        assertEq(settlesThatMovedATokenOut, 0, "a liquidation settle sent a token out of the pool");
        assertEq(settlesThatTookTheCover, 0, "a liquidation settle took from the cash over the prepaid credit");
        assertEq(settlesThatRaisedAHolding, 0, "a liquidation settle raised a lender's position or an order's value");
        assertEq(settlesThatPaidTheLps, 0, "a liquidation settle raised the LP claim past the collateral it seized");
        assertGe(leastOwnerless, -VIEW_ROUNDING, "the ownerless surplus of a side read under the view's own rounding");
    }

    function _assertExercised(uint256 k) internal view {
        assertGt(seen[k], 0, string.concat(_kindName(k), ": never exercised"));
    }

    function _pin(uint256 k, uint256 underPinned, int256 keptPinned) internal view {
        _assertExercised(k);
        assertEq(under[k], underPinned, string.concat(_kindName(k), ": the largest amount kept from a due moved"));
        assertEq(keptMost[k], keptPinned, string.concat(_kindName(k), ": the largest rounding left to the pool moved"));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRoundingTest is HumanSpecRoundingFixture {
    function _swapsCase(uint256 i) internal {
        for (uint256 k; k < 2; ++k) {
            bool out0 = (k + i) % 2 == 0;
            _swapJudged(out0, _reserveIn(out0) / 997 + 7 + i);
            _swapJudged(out0, _reserveIn(out0) / 61 + 13 * i);
            _swapJudged(!out0, _reserveIn(!out0) / 89 + 101 + i);
            _swapJudged(out0, _unit(!out0) + 3);
        }
    }

    function _fillsCase(uint256) internal {
        uint256 n = orders.length;
        for (uint256 j; j < n; ++j) {
            _fillOrderPart(orders[j], 3);
            _fillOrderPart(orders[j], 1);
        }
    }

    function _exitsCase(uint256 i) internal {
        uint256 n = orders.length;
        for (uint256 j; j < n; ++j) {
            if (j % 2 == 0) _fillOrderPart(orders[j], 2 + i % 3);
        }
        _swapJudged(i % 2 == 0, _reserveIn(i % 2 == 0) / 47 + 5);
        for (uint256 j; j < 2; ++j) {
            bool side = (i + j) % 2 == 0;
            _depositJudged(_fresh(), side, _orderTick(side, 4), _odd(side, 300, i + j));
        }
        for (uint256 j; j < n; ++j) {
            _exitJudged(orders[j]);
        }
        uint256 m = positionOwners.length;
        for (uint256 j; j < m; ++j) {
            _closeJudged(positionOwners[j], positionTicks[j], 0.37e18 + i);
            _closeJudged(positionOwners[j], positionTicks[j], 1e18);
        }
    }

    function _lpCase(uint256 i) internal {
        _mintJudged(lp2, _odd(true, 1000, i));
        _burnJudged(lp2, lpOf(address(pair)).balanceOf(lp2) / 7 + i);
        _burnJudged(lp, lpOf(address(pair)).balanceOf(lp) / 31 + 3);
        _mintJudged(_fresh(), _odd(true, 3, i));
        (uint24 lpFee, uint24 protocolFee,) = _p().getFeesPips();
        factory.setFees(lpFee, protocolFee, 0, 0, 0, 0, 0, _pairList());
        _roundTripJudged(_odd(true, 500, i));
        _roundTripJudged(_unit(true) + 7 + i);
    }

    function _lendsCase(uint256 i) internal {
        for (uint256 k; k < 2; ++k) {
            bool side = (i + k) % 2 == 0;
            _lendJudged(theLender, side, _odd(side, 250, i));
            _lendJudged(carol, side, _unit(side) / 3 + 1);
            _lendSharesJudged(theLender, side, _odd(side, 40, i));
            _accrueJudged(3 days + i);
            (uint256 shares,) = _position(theLender, side);
            _unlendSharesJudged(theLender, side, shares / 3 + 1);
            _unlendAssetsJudged(theLender, side, _odd(side, 17, i));
            (shares,) = _position(carol, side);
            _unlendSharesJudged(carol, side, shares);
            (shares,) = _position(theLender, side);
            _unlendSharesJudged(theLender, side, shares);
        }
    }

    function _loansCase(uint256 i) internal {
        for (uint256 k; k < 2; ++k) {
            bool side = (i + k) % 2 == 0;
            _borrowJudged(theBorrower, side, _odd(side, 300, i));
            _borrowJudged(carol, side, _unit(side) * 3 + 1);
        }
        _accrueJudged(1 days + 17 * i);
        uint256 n = loans.length;
        for (uint256 j; j < n; ++j) {
            _repayJudged(loans[j]);
        }
    }

    function _interestCase(uint256 i) internal {
        uint16[3] memory ratios = [uint16(0), 9000, 10_000];
        factory.setLendBorrowBps(ratios[i % 3], _pairList());
        _accrueJudged(1 hours + i);
        _accrueJudged(1 days);
        bool side = i % 2 == 0;
        uint32 factorBefore = _p().getLendFactor(side);
        _setLendFactor(side, 1);
        _accrueJudged(30 days + 11 * i);
        _accrueJudged(13);
        _borrowJudged(theBorrower, !side, _odd(!side, 200, i));
        _accrueJudged(7 days);
        _setLendFactor(side, factorBefore);
        _accrueJudged(1 days + 1);
    }

    function _feesCase(uint256 i) internal {
        _swapJudged(i % 2 == 0, _reserveIn(i % 2 == 0) / 53 + i);
        _sweepJudged();
        _accrueJudged(9 days + i);
        _sweepJudged();
        _swapJudged(i % 2 == 1, _reserveIn(i % 2 == 1) / 71 + 3);
        _accrueJudged(2 days);
        _sweepJudged();
    }

    function test_rounding_swap_takerGetsItsQuote_makersAtMostTheirTickPrice_thePoolKeepsTheRest_everyCurve() public {
        _forEachCase(_swapsCase);
        _logTally("swap");
        _assertNobodyGotMoreThanItsDue();
        _pin(K_SWAP, 0, 1_337_562_128_826);
        _pin(K_MAKER_SIMPLE, 0, 0);
        _pin(K_MAKER_LENT, 0, 0);
        assertEq(seen[K_SWAP], 160, "the swaps judged moved");
        assertEq(seen[K_MAKER_SIMPLE], 75, "the simple-order fills judged moved");
        assertEq(seen[K_MAKER_LENT], 17, "the lent-order fills judged moved");
    }

    function test_rounding_fillTick_takerPaysAtLeastTheTickPrice_makersAtMostIt_everyCurve() public {
        _forEachCase(_fillsCase);
        _logTally("fillTick");
        _assertNobodyGotMoreThanItsDue();
        _pin(K_FILL_TICK, 0, 1_981_169_781_221);
        _pin(K_MAKER_SIMPLE, 0, 0);
        _pin(K_MAKER_LENT, 0, 0);
        assertEq(seen[K_FILL_TICK], 160, "the fills judged moved");
        assertEq(seen[K_MAKER_SIMPLE], 80, "the simple-order fills judged moved");
        assertEq(seen[K_MAKER_LENT], 80, "the lent-order fills judged moved");
    }

    function test_rounding_orderAndLiquidityExits_payAtMostTheViewAndTheValueTheyGiveUp_everyCurve() public {
        _forEachCase(_exitsCase);
        _logTally("exits");
        _assertNobodyGotMoreThanItsDue();
        _pin(K_PLACE, 1, 1);
        _pin(K_EXIT_SIMPLE, 0, 1);
        _pin(K_EXIT_LENT, 0, 1);
        _pin(K_LIQ_DEPOSIT, 1, 0);
        _pin(K_LIQ_CLOSE, 1, 3);
        assertEq(seen[K_EXIT_SIMPLE], 80, "the simple-order exits judged moved");
        assertEq(seen[K_EXIT_LENT], 80, "the lent-order exits judged moved");
        assertEq(seen[K_LIQ_CLOSE], 320, "the liquidity closes judged moved");
    }

    function test_rounding_lpMintAndBurn_neverLowerTheValueOfAnLpToken_aRoundTripGetsAtMostItsDeposit_everyCurve()
        public
    {
        _forEachCase(_lpCase);
        _logTally("LP");
        _assertNobodyGotMoreThanItsDue();
        _pin(K_MINT, 0, 0);
        _pin(K_BURN, 0, 0);
        _pin(K_LP_ROUND_TRIP, 1_866_047_961_978, 0);
        assertEq(seen[K_LP_ROUND_TRIP], 80, "the mint-then-burn legs judged moved");
    }

    function test_rounding_lendAndUnlend_sharesAndTokensNeverAboveTheExactValue_everyCurve() public {
        _forEachCase(_lendsCase);
        _logTally("lend");
        _assertNobodyGotMoreThanItsDue();
        _pin(K_LEND, 1, 1);
        _pin(K_LEND_SHARES, 1, 1);
        _pin(K_UNLEND_SHARES, 1, 1);
        _pin(K_UNLEND_ASSETS, 1, 1);
        assertEq(seen[K_LEND], 120, "the lends judged moved");
        assertEq(seen[K_UNLEND_SHARES], 120, "the share unlends judged moved");
    }

    function test_rounding_borrowAndRepay_debtRoundedUp_collateralBackExactly_everyCurve() public {
        _forEachCase(_loansCase);
        _logTally("borrow");
        _assertNobodyGotMoreThanItsDue();
        _pin(K_BORROW, 0, 1);
        _pin(K_REPAY, 0, 2);
        assertEq(seen[K_BORROW], 120, "the borrows judged moved");
        assertEq(seen[K_REPAY], 120, "the repays judged moved");
    }

    function test_rounding_interestSplit_withinAndPastTheLendBudget_neverPaysMoreThanTheInterest_everyCurve() public {
        _forEachCase(_interestCase);
        _logTally("interest");
        _assertNobodyGotMoreThanItsDue();
        _pin(K_ACCRUE, 0, 2);
        assertEq(seen[K_ACCRUE], 140, "the accruals judged moved");
        assertEq(keptLeast[K_ACCRUE], -VIEW_ROUNDING, "the largest dip of the view across an accrual moved");
        assertEq(leastOwnerless, 1 - VIEW_ROUNDING, "the lowest ownerless reading moved");
    }

    function test_rounding_protocolFeeSweep_paysExactlyTheRealizedReserve_everyCurve() public {
        _forEachCase(_feesCase);
        _logTally("protocol fee");
        _assertNobodyGotMoreThanItsDue();
        _pin(K_PROTOCOL_FEE, 0, 0);
        assertEq(seen[K_PROTOCOL_FEE], 120, "the protocol fee legs judged moved");
    }

    function testFuzz_rounding_anySequenceOfOperations_nobodyGetsMoreThanItsDue(uint256 shapeSeed, uint256 opsSeed)
        public
    {
        _openSeasoned(_seededShape(shapeSeed));
        _crowd(shapeSeed % 997);
        for (uint256 j; j < 14; ++j) {
            _randomOp(uint256(keccak256(abi.encode(opsSeed, j))));
        }
        _check("after the random operations");
        _logTally("fuzz");
        _assertNobodyGotMoreThanItsDue();
    }

    function test_rounding_aPartialLentFillHandsItsBucketBackLessThanAShareAnEarlierFillOverBurned_theViewDipsOneUnit()
        public
    {
        testFuzz_rounding_anySequenceOfOperations_nobodyGetsMoreThanItsDue(
            30_224_636_636_016_411_531_425_912_481_994_226_045_761, 32_679_488_653_972_831
        );
        assertEq(keptLeast[K_FILL_TICK], -1, "the partial lent fill's dip of the view moved");
        assertEq(keptLeastNetOfLentHandback[K_FILL_TICK], 1, "the partial lent fill's dip net of its handback moved");
    }
}

contract HumanSpecRoundingHandler {
    HumanSpecRoundingInvariantBase internal immutable SUITE;

    constructor(HumanSpecRoundingInvariantBase suite) {
        SUITE = suite;
    }

    function act(uint256 seed) external {
        _run(abi.encodeCall(SUITE.actAny, (seed)));
    }

    function _run(bytes memory data) internal {
        (bool ok, bytes memory err) = address(SUITE).call(data);
        if (!ok && err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }
}

abstract contract HumanSpecRoundingInvariantBase is HumanSpecRoundingFixture {
    HumanSpecRoundingHandler internal handler;
    uint256 public actions;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function _invariantSettings() internal virtual { }

    function setUp() public virtual override {
        super.setUp();
        _openSeasoned(_invariantShape());
        _invariantSettings();
        _crowd(7);
        handler = new HumanSpecRoundingHandler(this);
        targetContract(address(handler));
    }

    function actAny(uint256 seed) external {
        ++actions;
        _randomOp(seed);
    }

    function afterInvariant() public view {
        _logTally("invariant");
        console2.log("INVARIANT|actions", actions);
    }

    function _replaySequence(address[] memory senders, uint256[] memory seeds) internal {
        for (uint256 i; i < seeds.length; ++i) {
            vm.prank(senders[i]);
            handler.act(seeds[i]);
        }
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_nobodyGetsMoreThanItsDue_andTheOwnerlessSurplusIsNeverNegative() public {
        _assertNobodyGotMoreThanItsDue();
        (int256 o0,) = _p().getRoundingSurplus(true);
        (int256 o1,) = _p().getRoundingSurplus(false);
        assertGe(o0, -VIEW_ROUNDING, "the token0 ownerless surplus read under the view's own rounding");
        assertGe(o1, -VIEW_ROUNDING, "the token1 ownerless surplus read under the view's own rounding");
        _check("invariant");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRoundingInvariantFlattestCurveModel is HumanSpecRoundingInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 6 });
    }

    function test_settle_clearsASideWithoutLendersAfterTwentyDays_paysNoOne_theViewLosesTheDeadDebtRounding() public {
        address[] memory senders = new address[](8);
        uint256[] memory seeds = new uint256[](8);
        (senders[0], seeds[0]) = (0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 13_860);
        (senders[1], seeds[1]) = (0x0000000000000000000000000000000000002517, 809_565);
        (senders[2], seeds[2]) =
        (
            0x502D6f0C8fF75587FeE32F8666dbA3aC15B0A595,
            195_086_618_477_306_920_110_467_257_707_239_119_280_218_350_822_538_716_093_589_950_798_328_923_775
        );
        (senders[3], seeds[3]) = (0x0000000000000000000000000000000058eF27A9, 6_912_000);
        (senders[4], seeds[4]) = (0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 5860);
        (senders[5], seeds[5]) = (0x0000000000000000000000000000000000001582, 0);
        (senders[6], seeds[6]) = (0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 255);
        (senders[7], seeds[7]) = (0x000000000000000000000000000000000000429f, 106_515_973);
        _replaySequence(senders, seeds);
        invariant_nobodyGetsMoreThanItsDue_andTheOwnerlessSurplusIsNeverNegative();
        assertEq(pair.ledger0().totalBorrowed, 0, "the settle after twenty days did not clear the token0 loans");
        assertEq(keptLeast[K_SETTLE], -2, "the view's dip across the settle that cleared token0 moved");
        assertEq(keptLeast[K_ACCRUE], -1, "the view's largest dip across an accrual alone moved");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRoundingInvariantMakerFee is HumanSpecRoundingInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 500, curve: 8, fee: MAKER_FEE, decimals0: 6, decimals1: 18 });
    }

    function test_close_aPartialCloseMovesThePotRemainderToIdle_theKeptSharesValuedBeforeIt_nobodyOverpaid() public {
        address[] memory senders = new address[](7);
        uint256[] memory seeds = new uint256[](7);
        for (uint256 i; i < 7; ++i) {
            (senders[i], seeds[i]) = (0x0000000000000000000000000000000058eF27A9, 899_939_583_936_613_651_239_135_456);
        }
        (senders[3], seeds[3]) =
        (
            0xC2A1038a0D81d21e287ECCba3C102c22f97A6F22,
            57_495_212_467_880_416_448_659_988_225_422_606_542_227_498_073_938_684_585_949_210_610_014_981_019_775
        );
        _replaySequence(senders, seeds);
        invariant_nobodyGetsMoreThanItsDue_andTheOwnerlessSurplusIsNeverNegative();
        int24 tick = positionTicks[0];
        assertEq(positionTicks[2], tick, "the second depositor joined Carol's token0 cell");
        assertEq(_views().getFlipCell(tick).idle0, 4, "the last close moved the pot's remainder of 3 to idle");
        assertGt(_p().getLiquidityPosition(positionOwners[2], tick).shares, 0, "the last close kept shares");
        assertEq(seen[K_LIQ_CLOSE], 12, "the liquidity closes judged moved");
        _pin(K_LIQ_CLOSE, 1, 0);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRoundingInvariantPastTheLendBudget is HumanSpecRoundingInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 4, fee: DYNAMIC_FEE, decimals0: 8, decimals1: 18 });
    }

    function _invariantSettings() internal override {
        factory.setLendBorrowBps(10_000, _pairList());
    }

    function setUp() public override {
        super.setUp();
        _setLendFactor(true, 1);
        _setLendFactor(false, 1);
    }

    function test_settle_clearsASideWithoutLendersPastTheLendBudget_paysNoOne_theViewLosesTheDeadDebtRounding() public {
        address[] memory senders = new address[](11);
        uint256[] memory seeds = new uint256[](11);
        (senders[0], seeds[0]) = (0x0000000000000000000000000000000000003d7e, 4500);
        (senders[1], seeds[1]) =
        (
            0x0000000000000000000000000000000000001F29,
            11_611_355_020_474_841_540_480_971_782_312_979_100_240_958_165_354_638_348_773
        );
        (senders[2], seeds[2]) = (0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 5056);
        (senders[3], seeds[3]) =
        (
            0x0000000000000000000000000000000000003d7e,
            95_780_968_427_321_923_036_951_374_541_187_579_722_138_547_677_827_476
        );
        (senders[4], seeds[4]) = (0x0000000000000000000000000000000000002093, 307_838_030_514_834_757_738);
        (senders[5], seeds[5]) =
        (
            0x0000000000000000000000000000000000003d7e,
            95_780_968_427_321_923_036_946_303_938_786_666_804_532_835_742_912_916
        );
        (senders[6], seeds[6]) =
        (0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 955_373_914_007_934_251_637_844_558_639_327_515_329_281_901);
        (senders[7], seeds[7]) = (0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 450_000);
        (senders[8], seeds[8]) = (0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 450_000);
        (senders[9], seeds[9]) = (0x33a710f2B93434E2a2B48e09BA4a789dDf1b8A50, 208_106_755);
        (senders[10], seeds[10]) = (0xC2A1038a0D81d21e287ECCba3C102c22f97A6F22, 3_671_930_179_643_263);
        _replaySequence(senders, seeds);
        invariant_nobodyGetsMoreThanItsDue_andTheOwnerlessSurplusIsNeverNegative();
        assertEq(pair.ledger1().totalBorrowed, 0, "the settle past the lend budget did not clear the token1 loans");
        assertEq(keptLeast[K_SETTLE], -3, "the view's dip across the settle that cleared token1 moved");
        assertEq(keptLeast[K_ACCRUE], -2, "the view's largest dip across an accrual alone moved");
    }

    function test_close_aPartialCloseMovesThePotRemainderToIdle_theKeptSharesValuedBeforeIt_nobodyOverpaid() public {
        address[] memory senders = new address[](11);
        uint256[] memory seeds = new uint256[](11);
        (senders[0], seeds[0]) = (0xB3D02e0589a89B765aD59f1d92D1d1c9AADF6e26, 50_000);
        (senders[1], seeds[1]) = (0x0000c2d8aeABD164012CE7a55Cac03F959231499, 8_859_221_801_041_453_043_900_645);
        (senders[2], seeds[2]) = (0xB3D02e0589a89B765aD59f1d92D1d1c9AADF6e26, 50_000);
        (senders[3], seeds[3]) = (0x660929E36CB20E06C55077237512590957138F9b, 2_000_000_000_000_000_000_000);
        for (uint256 i = 4; i < 11; ++i) {
            (senders[i], seeds[i]) =
            (0x000000000000000000000000000000000000471D, 3_773_825_292_230_101_151_951_790_286_278_711);
        }
        (senders[7], seeds[7]) =
        (0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE, 2_000_000_000_000_000_000_000_000_000_000_000_000_000);
        _replaySequence(senders, seeds);
        invariant_nobodyGetsMoreThanItsDue_andTheOwnerlessSurplusIsNeverNegative();
        int24 tick = positionTicks[6];
        assertEq(positionTicks[5], tick, "the second depositor joined the first one's token0 cell");
        assertEq(_views().getFlipCell(tick).idle0, 190, "the last close moved the pot's remainder of 189 to idle");
        assertGt(_p().getLiquidityPosition(positionOwners[6], tick).shares, 0, "the last close kept shares");
        assertEq(seen[K_LIQ_CLOSE], 12, "the liquidity closes judged moved");
        _pin(K_LIQ_CLOSE, 1, 0);
    }
}
