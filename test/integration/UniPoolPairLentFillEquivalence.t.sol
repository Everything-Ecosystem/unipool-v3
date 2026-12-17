// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    Action,
    BorrowParams,
    Delegation,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderExit,
    OrderFilledData,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams,
    TickFill
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

abstract contract UniPoolPairLentFillEquivalenceFixture is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant SLICE_RESOLUTION = 1e9;
    uint256 internal constant PARITY_TOLERANCE = 2 * SLICE_RESOLUTION;
    uint256 internal constant PARITY_DUST = 16;
    uint128 internal constant FILL_ALL = 1e30;
    uint128 internal constant SWAP_CEILING = 1_000_000e18;
    uint16 internal constant WIDE_BORROW_LIMIT_BPS = 9999;

    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0BB);
    address internal deadMaker = address(0xDEAD1);
    address internal claimMaker = address(0xC1A1);
    address internal collatBorrower = address(0xB1B1);

    uint256[] internal lentIds;
    address[] internal lentOwners;
    int24[] internal lentTicks;
    uint256[] internal lentPlaced;
    uint256 internal deadId;
    bool internal asSupply;
    uint256[] internal twinPlaced;
    int24[] internal twinTicks;

    struct Scenario {
        uint256 curve;
        uint256 orders;
        uint256 orderSize;
        uint256 tickStep;
        uint256 supply;
        uint256 deadSize;
        uint256 claimSize;
        uint256 collatLoan;
        uint256 burnBps;
        uint256 debtBps;
        uint256 warp;
    }

    struct Build {
        bool seeded;
        Scenario sc;
        uint256 curve;
        uint16 rate;
        uint256 debtBps;
        uint256 warp;
        bool overCap;
        bool pastBudget;
    }

    struct Fills {
        uint256[] lent;
        bool[] whole;
        uint256 dead;
        bool deadWhole;
        uint256 actions;
    }

    struct Census {
        uint256 states;
        uint256 noBook;
        uint256 orders;
        uint256 whole;
        uint256 capacityBound;
        uint256 cashBound;
        uint256 blocked;
        uint256 otherBound;
        uint256 bothBoundStates;
        uint256 growthCharged;
        uint256 maxGap;
        uint256 deadCompared;
        uint256 sumsPastOneHandCancel;
    }

    struct SideView {
        uint256 maxUnlend;
        uint256 free;
        uint256 orderEscrow;
        uint256 collateralEscrow;
        uint256 supplyEscrow;
        uint256 orderBase;
        uint256 exitBase;
        uint256 exitCapacity;
        uint256 exitUnit;
        uint256 balance;
        int256 fronted;
    }

    struct TwinView {
        uint256 cap;
        uint256 exitCapacity;
        uint256 free;
        uint256 exitBase;
        uint256 maxUnlend;
        uint256 balance;
        uint256 debt;
        uint256 reserve;
        uint256 lent;
        uint256 index;
    }

    struct OrderRun {
        Fills f;
        Fills wide;
        bool[] grown;
        uint256[] placed;
        int24[] ticks;
        uint256 exactUpTo;
        SideView afterFill;
        TwinView twin;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _rates() internal pure returns (uint16[4] memory rates_) {
        rates_ = [uint16(0), 5000, 9000, 10_000];
    }

    function _openOnCurve(uint256 index) internal {
        CurvePreset memory curve = CurvePresets.every()[index];
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = curve.ann;
        config.curve.gamma = curve.gamma;
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            10_000,
            1000e18,
            500e18,
            lp,
            atMinTickBuffer(factory, 10_000, config)
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
    }

    function _openTicks() internal {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
    }

    function _setLendBorrow(uint16 rate) internal {
        factory.setLendBorrowBps(rate, _pairs());
        assertEq(_views().getLendBorrowBps(), rate, "the factory did not set the lend-borrow rate");
    }

    function _raiseLendFactor(uint32 bps) internal {
        PairToken[] memory t0 = new PairToken[](1);
        t0[0] = PairToken({ pair: _views(), isToken0: true });
        factory.setLendFactor(bps, t0);
    }

    function _liqTick0(int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        tick_ = _views()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _views().getInterestMultiplier0(), _views().previewYieldAccumulator(true), true
            ) + _views().getTickBuffer() + margin;
    }

    function _ladder0(uint256 target) internal returns (uint256 reached_) {
        for (uint256 j; j < 400; ++j) {
            reached_ = pair.ledger0().totalBorrowed;
            if (reached_ >= target) break;
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick0(margin), true);
            uint256 amt = FixedPointMathLib.min(target - reached_, FixedPointMathLib.min(onTick, inRange));
            if (amt < 1e16) continue;
            _tryBorrowToken0(uint128(amt), margin);
        }
        reached_ = pair.ledger0().totalBorrowed;
    }

    function _lendAs(address who, uint128 amount) internal {
        if (amount == 0) return;
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        try pair.lendAssets(true, amount, address(0)) { } catch { }
        vm.stopPrank();
    }

    function _twinSupplier(uint256 k) internal pure returns (address supplier_) {
        supplier_ = address(uint160(0x7000 + k));
    }

    function _supplyTwin(address who, uint256 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, uint128(amount), address(0));
        vm.stopPrank();
    }

    function _placeLent(address who, uint256 size, int24 tick) internal returns (uint256 placed_) {
        uint256 k = lentTicks.length;
        if (asSupply) {
            if (k >= twinTicks.length || twinTicks[k] != tick) return 0;
            placed_ = twinPlaced[k];
            _supplyTwin(_twinSupplier(k), placed_);
        } else {
            (uint256 room, uint256 roomR) = _views().getAvailableLentOrder(tick, true);
            placed_ = FixedPointMathLib.min(size, FixedPointMathLib.min(room, roomR));
            if (placed_ < 1e18) return 0;
            lentIds.push(_place(who, true, uint128(placed_), tick, true));
        }
        lentOwners.push(who);
        lentTicks.push(tick);
        lentPlaced.push(placed_);
    }

    function _placeBobLadder(uint256 total) internal {
        uint256 left = total;
        for (int24 k = 2; k <= 40 && left > 0; k++) {
            left -= _placeLent(bob, FixedPointMathLib.min(left, total / 5), _spotTick() - k);
        }
        if (left == total) _placeLent(bob, left, _spotTick() - 1);
    }

    function _makeFillClaims0(uint128 size) internal {
        if (size < 1e18) return;
        _place(claimMaker, false, size, _spotTick() + 2, false);
        _swapTry(uint128(uint256(size) * 4), false);
    }

    function _lentCollateral0(uint128 amount) internal {
        if (amount == 0) return;
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        int24 liqTick = _views()
            .calcTickAtPrice(
                (r0 * WAD) / r1, _views().getInterestMultiplier1(), _views().previewYieldAccumulator(false), true
            ) + _views().getTickBuffer() + 12;
        BorrowParams memory bp = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: collatBorrower,
            to: collatBorrower,
            callbackData: ""
        });
        token0.mint(collatBorrower, 100_000e18);
        vm.startPrank(collatBorrower);
        token0.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory lent) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lent);
            } catch { }
        } catch { }
        vm.stopPrank();
    }

    function _burnLp(uint256 bps) internal {
        if (bps == 0) return;
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        uint256 amount = held * bps / 10_000;
        if (amount == 0) return;
        uint256 reserve = pair.ledger0().pricingReserve;
        vm.prank(lp);
        pair.burn(amount, lp);
        assertEq(lpOf(address(pair)).balanceOf(lp), held - amount, "the LP burn did not burn the LP it was asked to");
        assertLt(pair.ledger0().pricingReserve, reserve, "the LP burn did not shrink the token0 reserve");
        _check("after the LP burn");
    }

    function _widenCapacity() internal {
        uint256 cap = _views().getSideCap(true);
        factory.setBorrowLimitBps(WIDE_BORROW_LIMIT_BPS, _pairs());
        assertGt(_views().getSideCap(true), cap, "the wider borrow limit did not raise the side cap");
    }

    function _swapTry(uint128 amountIn, bool isToken0Out) internal returns (bool ok_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _quoteFill(int24 tick, uint128 amountIn) internal view returns (bool ok_, uint128 out_, uint128 used_) {
        try _views().quoteFillTick(true, tick, amountIn) returns (uint128 out, uint128 used) {
            (ok_, out_, used_) = (true, out, used);
        } catch { }
    }

    function _stabilizedQuoteFill(int24 tick, uint128 amountIn)
        internal
        returns (bool ok_, uint128 out_, uint128 used_)
    {
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        (ok_, out_, used_) = _quoteFill(tick, amountIn);
        vm.revertToStateAndDelete(snap);
    }

    function _fillTickAt(int24 tick, uint128 amountIn) internal returns (uint256 out_, uint256 used_) {
        (bool quoted, uint128 qOut, uint128 qUsed) = _stabilizedQuoteFill(tick, amountIn);
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            (out_, used_) = (out, used);
        } catch { }
        vm.stopPrank();
        assertEq(out_ != 0, quoted, "quoteFillTick and fillTick disagree on whether the wall fills");
        if (quoted) {
            assertEq(out_, qOut, "fillTick delivered other than quoteFillTick");
            assertEq(used_, qUsed, "fillTick charged other than quoteFillTick");
        }
    }

    function _value(uint256 id) internal view returns (uint256 value_) {
        value_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id).value;
    }

    function _isGrown(uint256 id) internal view returns (bool grown_) {
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id);
        grown_ = v.value > v.principal;
    }

    function _grownFlags() internal view returns (bool[] memory grown_) {
        grown_ = new bool[](lentIds.length);
        for (uint256 k; k < lentIds.length; ++k) {
            grown_[k] = _isGrown(lentIds[k]);
        }
    }

    function _cancel(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        vm.prank(who);
        try pair.cancelOrder(id, ask, true, who, OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
    }

    function _cancelPasses(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        ok_ = _cancel(id, who, ask);
        vm.revertToStateAndDelete(snap);
    }

    function _handMax(uint256 id, address who) internal returns (uint256 max_) {
        uint256 resting = _value(id);
        if (resting == 0) return 0;
        if (_cancelPasses(id, who, 0)) return resting;
        uint256 hi = resting;
        while (hi - max_ > SLICE_RESOLUTION) {
            uint256 mid = max_ + (hi - max_) / 2;
            if (_cancelPasses(id, who, mid)) max_ = mid;
            else hi = mid;
        }
    }

    function _cancelExactly(uint256 k, uint256 amount, bool whole) internal {
        if (amount == 0 && !whole) return;
        assertTrue(
            _cancel(lentIds[k], lentOwners[k], whole ? 0 : amount),
            "the hand cancel cannot take out what the fill delivered"
        );
    }

    function _cancelTheSum(uint256 k, Fills memory f, uint256 hand, Census memory c) internal {
        if (f.lent[k] == 0 && !f.whole[k]) return;
        if (_cancelPasses(lentIds[k], lentOwners[k], f.whole[k] ? 0 : f.lent[k])) {
            _cancelExactly(k, f.lent[k], f.whole[k]);
            return;
        }
        uint256 most = FixedPointMathLib.min(hand, f.lent[k]);
        uint256 over = f.lent[k];
        while (over - most > 1) {
            uint256 mid = most + (over - most) / 2;
            if (_cancelPasses(lentIds[k], lentOwners[k], mid)) most = mid;
            else over = mid;
        }
        assertLe(
            f.lent[k] - most,
            (f.actions - 1) * PARITY_DUST * _exitUnit(),
            "the fills in a row delivered more than one hand cancel takes out, past their rounding"
        );
        ++c.sumsPastOneHandCancel;
        _cancelExactly(k, most, false);
    }

    function _readFills(Fills memory f) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0) continue;
            int24 tick = int24(int256(uint256(logs[i].topics[1])) >> 232);
            if (!d.isLent) {
                if (lentTicks.length != 0 && tick == lentTicks[0]) {
                    f.dead += d.filledInput;
                    f.deadWhole = f.deadWhole || d.remainingFactorAfter == 0;
                }
                continue;
            }
            for (uint256 k; k < lentTicks.length; ++k) {
                if (lentTicks[k] != tick) continue;
                f.lent[k] += d.filledInput;
                f.whole[k] = f.whole[k] || d.remainingFactorAfter == 0;
            }
        }
    }

    function _newFills() internal view returns (Fills memory f_) {
        f_.lent = new uint256[](lentTicks.length);
        f_.whole = new bool[](lentTicks.length);
    }

    function _sideView() internal view returns (SideView memory v_) {
        v_.maxUnlend = _views().getMaxUnlendShares(theLender, true);
        v_.free = _views().getFreeReserve(true);
        v_.orderEscrow = _views().getAvailableOrderEscrow(true);
        v_.collateralEscrow = _views().getAvailableCollateralEscrow(true);
        v_.supplyEscrow = _views().getAvailableSupplyEscrow(true);
        (v_.orderBase, v_.exitBase) = _views().getEscrowPayoutBase(true);
        v_.exitCapacity = _views().getLentExitCapacity(true);
        v_.exitUnit = _exitUnit();
        v_.balance = token0.balanceOf(address(pair));
        v_.fronted = _views().getFrontedYield(true);
    }

    function _exitUnit() internal view returns (uint256 unit_) {
        uint256 cost =
            uint256(_views().getLendBorrowBps()) * RAY + BPS * (_views().previewYieldAccumulator(false) - RAY);
        unit_ = cost == 0 ? 1 : (BPS * RAY).divUp(cost);
    }

    function _logSide(string memory tag, SideView memory v) internal {
        emit log(tag);
        emit log_named_uint("  max unlend", v.maxUnlend);
        emit log_named_uint("  free reserve", v.free);
        emit log_named_uint("  order escrow", v.orderEscrow);
        emit log_named_uint("  collateral escrow", v.collateralEscrow);
        emit log_named_uint("  supply escrow", v.supplyEscrow);
        emit log_named_uint("  order payout base", v.orderBase);
        emit log_named_uint("  exit payout base", v.exitBase);
        emit log_named_uint("  lent exit capacity", v.exitCapacity);
        emit log_named_uint("  lent exit of one wei of headroom", v.exitUnit);
        emit log_named_uint("  token0 balance", v.balance);
        emit log_named_int("  fronted yield", v.fronted);
    }

    function _logIfApart(SideView memory a, SideView memory b, uint256 dust, string memory where) internal {
        if (a.maxUnlend.dist(b.maxUnlend) > dust || a.exitCapacity.dist(b.exitCapacity) > dust) {
            _logSide(string.concat(where, ", first run"), a);
            _logSide(string.concat(where, ", second run"), b);
        }
    }

    function _assertSameCollective(SideView memory a, SideView memory b, uint256 dust, string memory where) internal {
        _logIfApart(a, b, dust, where);
        assertApproxEqAbs(
            a.maxUnlend, b.maxUnlend, PARITY_TOLERANCE, string.concat(where, ": the other lender's max unlend")
        );
        _assertSameCash(a, b, dust, where);
    }

    function _assertSameTwinAfter(SideView memory a, SideView memory b, uint256 dust, string memory where) internal {
        _logIfApart(a, b, dust, where);
        _assertSameCash(a, b, dust, where);
        if (a.exitCapacity != 0 || b.exitCapacity != 0) {
            assertApproxEqAbs(
                a.maxUnlend, b.maxUnlend, PARITY_TOLERANCE, string.concat(where, ": the other lender's max unlend")
            );
        }
    }

    function _assertSameCash(SideView memory a, SideView memory b, uint256 dust, string memory where) internal pure {
        assertApproxEqAbs(a.free, b.free, dust, string.concat(where, ": the free reserve"));
        assertApproxEqAbs(
            a.orderEscrow + a.collateralEscrow + a.supplyEscrow,
            b.orderEscrow + b.collateralEscrow + b.supplyEscrow,
            dust,
            string.concat(where, ": the escrow left to the lent classes")
        );
        assertApproxEqAbs(a.exitBase, b.exitBase, dust, string.concat(where, ": the exit payout base"));
        assertApproxEqAbs(
            a.exitCapacity,
            b.exitCapacity,
            dust * FixedPointMathLib.max(a.exitUnit, b.exitUnit),
            string.concat(where, ": the lent exit capacity")
        );
        assertApproxEqAbs(a.balance, b.balance, dust, string.concat(where, ": the token0 balance"));
        assertApproxEqAbs(a.fronted, b.fronted, dust, string.concat(where, ": the fronted yield"));
    }

    function _assertSameSide(SideView memory a, SideView memory b, uint256 dust, string memory where) internal {
        _assertSameCollective(a, b, dust, where);
        assertApproxEqAbs(a.orderEscrow, b.orderEscrow, dust, string.concat(where, ": the order escrow"));
        assertApproxEqAbs(a.collateralEscrow, b.collateralEscrow, dust, string.concat(where, ": the collateral escrow"));
        assertApproxEqAbs(a.supplyEscrow, b.supplyEscrow, dust, string.concat(where, ": the supply escrow"));
        assertApproxEqAbs(a.orderBase, b.orderBase, dust, string.concat(where, ": the order payout base"));
    }

    function _twinView() internal view returns (TwinView memory v_) {
        v_.cap = _views().getSideCap(true);
        v_.exitCapacity = _views().getLentExitCapacity(true);
        v_.free = _views().getFreeReserve(true);
        (, v_.exitBase) = _views().getEscrowPayoutBase(true);
        v_.maxUnlend = _views().getMaxUnlendShares(theLender, true);
        v_.balance = token0.balanceOf(address(pair));
        v_.debt = pair.ledger0().totalBorrowed;
        v_.reserve = pair.ledger0().pricingReserve;
        v_.lent = uint256(pair.ledger0().lentOrderTotal) + pair.ledger0().supplyBalance;
        v_.index = pair.ledger0().supplyIndex;
    }

    function _assertTwin(TwinView memory a, TwinView memory b) internal pure {
        assertEq(a.cap, b.cap, "the supply twin's side cap differs");
        assertEq(a.exitCapacity, b.exitCapacity, "the supply twin's lent exit capacity differs");
        assertEq(a.free, b.free, "the supply twin's free reserve differs");
        assertEq(a.exitBase, b.exitBase, "the supply twin's exit payout base differs");
        assertEq(a.maxUnlend, b.maxUnlend, "the supply twin's other lender max unlend differs");
        assertEq(a.balance, b.balance, "the supply twin's token0 balance differs");
        assertEq(a.debt, b.debt, "the supply twin's debt differs");
        assertEq(a.reserve, b.reserve, "the supply twin's reserve differs");
        assertEq(a.lent, b.lent, "the supply twin's lent principal differs");
        assertEq(a.index, b.index, "the supply twin's supply index differs");
    }

    function _lowerBorrowLimit(uint16 bps) internal {
        factory.setBorrowLimitBps(bps, _pairs());
    }

    function _build(Scenario memory sc, uint16 rate) internal {
        _openOnCurve(_bound(sc.curve, 0, CurvePresets.every().length - 1));
        _openTicks();
        _setLendBorrow(rate);
        _raiseLendFactor(20_000);
        _makeFillClaims0(uint128(_bound(sc.claimSize, 0, 100e18)));
        _lendAs(theLender, uint128(_bound(sc.supply, 0, 600e18)));
        uint256 orders = _bound(sc.orders, 1, 4);
        int24 step = int24(int256(_bound(sc.tickStep, 1, 6)));
        uint256 size = _bound(sc.orderSize, 1e18, 500e18);
        int24 tick = _spotTick() - 2;
        for (uint256 i; i < orders; ++i) {
            _placeLent(address(uint160(0x5000 + i)), size, tick);
            tick -= step;
        }
        uint256 dead = _bound(sc.deadSize, 0, 200e18);
        if (dead >= 1e18 && lentTicks.length != 0) {
            deadId = _place(deadMaker, true, uint128(dead), lentTicks[0], false);
        }
        _burnLp(_bound(sc.burnBps, 0, 6000));
        _lentCollateral0(uint128(_bound(sc.collatLoan, 0, 60e18)));
        _ladder0(_views().getSideCap(true) * _bound(sc.debtBps, 0, 12_000) / 10_000);
        _warp(_bound(sc.warp, 0, 60 days));
        _check("built state");
    }

    function _warp(uint256 warp) internal {
        if (warp == 0) return;
        vm.warp(vm.getBlockTimestamp() + warp);
        try pair.updateState() { } catch { }
    }

    function _buildRegime(Build memory b) internal {
        _openOnCurve(b.curve);
        _openTicks();
        _setLendBorrow(b.rate);
        if (!b.pastBudget) _raiseLendFactor(20_000);
        _lendAs(theLender, 500e18);
        _placeBobLadder(500e18);
        if (lentPlaced.length == 0 && !asSupply) {
            emit log_named_uint("no lent order can rest within 40 ticks of the spot on curve", b.curve);
            (uint256 room, uint256 roomR) = _views().getAvailableLentOrder(_spotTick() - 1, true);
            emit log_named_uint("  lent order room one tick under the spot", room);
            emit log_named_uint("  lent order room in that range", roomR);
        }
        _burnLp(5000);
        if (b.debtBps != 0) _ladder0(_views().getSideCap(true) * b.debtBps / 10_000);
        if (b.overCap && lentPlaced.length != 0) {
            _lowerBorrowLimit(4000);
            assertGt(pair.ledger0().totalBorrowed, _views().getSideCap(true), "the side did not go over its cap");
        }
        _warp(b.warp);
        _check("regime state");
    }

    function _runBuild(Build memory b) internal {
        if (b.seeded) _build(b.sc, b.rate);
        else _buildRegime(b);
    }

    function _regime(uint256 curve, uint16 rate, uint256 debtBps, uint256 warp, bool overCap)
        internal
        pure
        returns (Build memory b_)
    {
        b_.curve = curve;
        b_.rate = rate;
        b_.debtBps = debtBps;
        b_.warp = warp;
        b_.overCap = overCap;
    }

    function _seededBuild(Scenario memory sc, uint16 rate) internal pure returns (Build memory b_) {
        b_.seeded = true;
        b_.sc = sc;
        b_.rate = rate;
    }

    function _fillTickEach() internal returns (Fills memory f_) {
        f_ = _fillTickRange(0, lentTicks.length);
    }

    function _fillTickRange(uint256 from, uint256 to) internal returns (Fills memory f_) {
        f_ = _newFills();
        vm.recordLogs();
        for (uint256 k = from; k < to; ++k) {
            _fillTickAt(lentTicks[k], FILL_ALL);
            _check("after a fillTick");
        }
        _readFills(f_);
    }

    function _widenedFillTicks(uint256 from, uint256 to) internal returns (Fills memory f_) {
        uint256 snap = vm.snapshotState();
        _widenCapacity();
        f_ = _fillTickRange(from, to);
        vm.revertToStateAndDelete(snap);
    }

    function _widenedSwap(uint128 amountIn) internal returns (Fills memory f_) {
        uint256 snap = vm.snapshotState();
        _widenCapacity();
        f_ = _newFills();
        vm.recordLogs();
        if (amountIn != 0) _swapTry(amountIn, true);
        _readFills(f_);
        _check("after the swap with a wider capacity");
        vm.revertToStateAndDelete(snap);
    }

    function _deadPaysItsHandCancel(Fills memory f, bool exact, Census memory c) internal {
        if (deadId == 0 || _value(deadId) == 0) return;
        uint256 hand = _handMax(deadId, deadMaker);
        assertLe(f.dead, hand + SLICE_RESOLUTION, "the non-lent fill delivered more than its hand cancel takes out");
        if (exact && !f.deadWhole && _X(true) > 0) {
            assertApproxEqAbs(
                f.dead, hand, PARITY_TOLERANCE, "the non-lent fill delivered other than its hand cancel takes out"
            );
            ++c.deadCompared;
        }
    }

    function _cancelDeadLikeItsFill(Fills memory f) internal {
        if (f.dead == 0) return;
        vm.prank(deadMaker);
        (, bytes memory batch) = pair.cancelOrder(
            deadId, f.deadWhole ? 0 : f.dead, false, deadMaker, OrderBook.batchOf(address(pair), deadId)
        );
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        _check("after the non-lent hand cancel");
    }

    function _cancelPassesWidened(uint256 k, uint256 ask) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        _widenCapacity();
        ok_ = _cancel(lentIds[k], lentOwners[k], ask);
        vm.revertToStateAndDelete(snap);
    }

    function _cancelPassesFunded(uint256 k, uint256 ask, uint256 value) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        token0.mint(address(pair), value + 1e18);
        ok_ = _cancel(lentIds[k], lentOwners[k], ask);
        vm.revertToStateAndDelete(snap);
    }

    function _classify(Census memory c, uint256 k, uint256 value, uint256 hand) internal returns (uint256 kind_) {
        ++c.orders;
        if (hand + SLICE_RESOLUTION >= value) {
            ++c.whole;
            return 0;
        }
        if (hand == 0) {
            ++c.blocked;
            return 0;
        }
        uint256 ask = hand + PARITY_TOLERANCE >= value ? 0 : hand + PARITY_TOLERANCE;
        if (_cancelPassesWidened(k, ask)) {
            ++c.capacityBound;
            kind_ = 1;
        } else if (_cancelPassesFunded(k, ask, value)) {
            ++c.cashBound;
            kind_ = 2;
        } else {
            ++c.otherBound;
            kind_ = 3;
        }
    }

    function _assertKnownGap(Fills memory f, Fills memory wide, bool[] memory grown, uint256 k) internal pure {
        bool grownFill;
        uint256 filled;
        uint256 widened;
        for (uint256 j; j <= k; ++j) {
            grownFill = grownFill || (grown[j] && (j == k || f.lent[j] != 0));
            filled += f.lent[j];
            widened += wide.lent[j];
        }
        assertTrue(grownFill, "a lent fill after growth-free fills only delivered less than its hand cancel");
        assertGt(widened, filled, "a lent fill short of its hand cancel after grown fills was not capacity-bound");
    }

    function _handOne(Fills memory f, Fills memory wide, bool[] memory grown, uint256 k, bool exact, Census memory c)
        internal
        returns (uint256 hand_, uint256 kind_)
    {
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), lentIds[k]);
        hand_ = _handMax(lentIds[k], lentOwners[k]);
        kind_ = _classify(c, k, v.value, hand_);
        assertLe(f.lent[k], hand_ + SLICE_RESOLUTION, "the fill delivered more than the hand cancel could take out");
        uint256 gap = hand_.zeroFloorSub(f.lent[k]);
        if (exact && gap > PARITY_TOLERANCE) {
            _assertKnownGap(f, wide, grown, k);
            ++c.growthCharged;
        } else if (exact && gap > c.maxGap) {
            c.maxGap = gap;
        }
        if (f.actions > 1) _cancelTheSum(k, f, hand_, c);
        else _cancelExactly(k, f.lent[k], f.whole[k]);
        _check("after a hand cancel");
    }

    function _handEach(Fills memory f, Fills memory wide, uint256 exactUpTo, Census memory c)
        internal
        returns (uint256[] memory hands_)
    {
        bool[] memory grown = _grownFlags();
        _deadPaysItsHandCancel(f, exactUpTo != 0, c);
        _cancelDeadLikeItsFill(f);
        hands_ = new uint256[](lentIds.length);
        uint256 kinds;
        ++c.states;
        for (uint256 k; k < lentIds.length; ++k) {
            uint256 kind;
            (hands_[k], kind) = _handOne(f, wide, grown, k, k < exactUpTo, c);
            kinds |= 1 << kind;
        }
        if (kinds & 6 == 6) ++c.bothBoundStates;
    }

    function _unlendMax(address supplier) internal returns (uint256 most_) {
        uint128 shares = _views().getMaxUnlendShares(supplier, true);
        if (shares == 0) return 0;
        uint256 snap = vm.snapshotState();
        vm.prank(supplier);
        (most_,) = pair.unlendShares(true, shares, supplier);
        vm.revertToStateAndDelete(snap);
    }

    function _unlendExactly(address supplier, uint256 amount, bool whole) internal {
        bool ok;
        vm.startPrank(supplier);
        if (whole) {
            uint128 shares = _views().getSupplyPositionSharesOf(supplier, true);
            try pair.unlendShares(true, shares, supplier) returns (uint256 paid, uint128) {
                ok = true;
                assertApproxEqAbs(paid, amount, PARITY_DUST, "the whole unlend pays other than the whole fill");
            } catch { }
        } else if (amount != 0) {
            try pair.unlendAssets(true, uint128(amount), supplier) {
                ok = true;
            } catch { }
        } else {
            ok = true;
        }
        vm.stopPrank();
        assertTrue(ok, "the supply lender cannot unlend what the fill delivered");
    }

    function _unlendEach(OrderRun memory r, uint256[] memory hands) internal {
        _cancelDeadLikeItsFill(r.f);
        for (uint256 k; k < r.placed.length; ++k) {
            address supplier = _twinSupplier(k);
            uint256 most = _unlendMax(supplier);
            assertLe(r.f.lent[k], most + PARITY_DUST, "the fill delivered more than the unlend of the same principal");
            assertApproxEqAbs(
                hands[k], most, PARITY_TOLERANCE, "the hand cancel and the unlend of the same principal pay differently"
            );
            if (k < r.exactUpTo && !r.grown[k]) {
                assertApproxEqAbs(
                    r.f.lent[k], most, PARITY_DUST, "the fill and the unlend of the same principal pay differently"
                );
            }
            _unlendExactly(supplier, r.f.lent[k], r.f.whole[k]);
            _check("after an unlend");
        }
    }

    function _keepBook(OrderRun memory r) internal view {
        r.placed = lentPlaced;
        r.ticks = lentTicks;
        r.grown = _grownFlags();
        r.twin = _twinView();
    }

    function _buildTwin(Build memory b, OrderRun memory r) internal {
        twinPlaced = r.placed;
        twinTicks = r.ticks;
        asSupply = true;
        _runBuild(b);
        asSupply = false;
        assertEq(lentPlaced.length, r.placed.length, "the supply twin holds a different number of positions");
        _assertTwin(r.twin, _twinView());
    }

    function _tripleFillTick(Build memory b, Census memory c) internal {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        OrderRun memory r;
        _keepBook(r);
        if (r.placed.length == 0) {
            ++c.noBook;
            vm.revertToStateAndDelete(root);
            return;
        }
        uint256 state = vm.snapshotState();
        r.f = _fillTickEach();
        r.afterFill = _sideView();
        r.exactUpTo = r.placed.length;
        vm.revertToStateAndDelete(state);
        r.wide = _widenedFillTicks(0, r.placed.length);
        uint256[] memory hands = _handEach(r.f, r.wide, r.exactUpTo, c);
        _assertSameSide(r.afterFill, _sideView(), PARITY_DUST, "fillTick vs hand cancel");
        vm.revertToState(root);
        _buildTwin(b, r);
        _unlendEach(r, hands);
        _assertSameTwinAfter(r.afterFill, _sideView(), PARITY_DUST, "fillTick vs unlend");
        vm.revertToStateAndDelete(root);
    }

    function _largestSwap() internal returns (uint128 amountIn_) {
        uint256 hi = SWAP_CEILING;
        uint256 lo;
        for (uint256 i; i < 48 && hi - lo > 1e12; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _swapTry(uint128(mid), true);
            vm.revertToStateAndDelete(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        amountIn_ = uint128(lo);
    }

    function _lastReached(Fills memory f) internal pure returns (uint256 last_) {
        for (uint256 k; k < f.lent.length; ++k) {
            if (f.lent[k] != 0) last_ = k;
        }
    }

    function _swapFills(uint128 amountIn) internal returns (Fills memory f_) {
        f_ = _newFills();
        vm.recordLogs();
        if (amountIn != 0) assertTrue(_swapTry(amountIn, true), "the swap reverted");
        _readFills(f_);
        _check("after the swap");
    }

    function _tripleSwap(Build memory b, Census memory c) internal {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        OrderRun memory r;
        _keepBook(r);
        if (r.placed.length == 0) {
            ++c.noBook;
            vm.revertToStateAndDelete(root);
            return;
        }
        uint256 state = vm.snapshotState();
        uint128 amountIn = _largestSwap();
        r.f = _swapFills(amountIn);
        r.exactUpTo = _lastReached(r.f);
        vm.revertToStateAndDelete(state);
        r.wide = _widenedSwap(amountIn);
        uint256[] memory hands = _handEach(r.f, r.wide, r.exactUpTo, c);
        vm.revertToState(root);
        _buildTwin(b, r);
        _unlendEach(r, hands);
        vm.revertToStateAndDelete(root);
    }

    function _logCensus(string memory tag, Census memory c) internal {
        emit log(tag);
        emit log_named_uint("  states", c.states);
        emit log_named_uint("  states where no lent order can rest", c.noBook);
        emit log_named_uint("  lent orders compared", c.orders);
        emit log_named_uint("  hand exit whole", c.whole);
        emit log_named_uint("  hand exit capacity-bound", c.capacityBound);
        emit log_named_uint("  hand exit cash-bound", c.cashBound);
        emit log_named_uint("  hand exit blocked", c.blocked);
        emit log_named_uint("  hand exit freed by neither more capacity nor more cash alone", c.otherBound);
        emit log_named_uint("  states with a capacity-bound and a cash-bound order", c.bothBoundStates);
        emit log_named_uint("  under-filled by charged growth (known gap)", c.growthCharged);
        emit log_named_uint("  max other parity gap (wei)", c.maxGap);
        emit log_named_uint("  non-lent fills cut and compared exactly", c.deadCompared);
        emit log_named_uint("  sums of fills past one hand cancel by their rounding", c.sumsPastOneHandCancel);
    }

    function _seeded(uint256 seed) internal pure returns (Scenario memory sc_) {
        uint256[11] memory w;
        for (uint256 i; i < 11; ++i) {
            w[i] = uint256(keccak256(abi.encode(seed, i)));
        }
        sc_ = _sc(w);
    }

    function _sc(uint256[11] memory w) internal pure returns (Scenario memory sc_) {
        sc_ = Scenario({
            curve: w[0],
            orders: w[1],
            orderSize: w[2],
            tickStep: w[3],
            supply: w[4],
            deadSize: w[5],
            claimSize: w[6],
            collatLoan: w[7],
            burnBps: w[8],
            debtBps: w[9],
            warp: w[10]
        });
    }

    function _capacityBoundSeed() internal pure returns (Scenario memory sc_) {
        sc_ = _sc(
            [
                uint256(0x000000000000000000000000000000000000000000000002b5e3af16b1880000),
                0x264f58110ff8625e2a2185378517690eacd9881fc62eee12ecd6197be9c3ba00,
                0x0000000000000000000000000000000000000000000000000000000000000045,
                0x000000000000000000000000000000000000000000000000000000000000324a,
                0x0000000000000000000000000000000000000000000000000000000000002328,
                0x0000000000000000000000000000000000000000000000000000000000000006,
                0x8ec2c8807faa1a86f9d27134738ff4d3d2ae6556dcf4ac06c048ed32b5443604,
                0x0000000000000000000000000000000000000000000000000000000000000b51,
                0x000000000000000000000000c7183455a4c133ae270771860664b6b7ec320bb0,
                0x000000000000000080000000000000000000000000000000000000000000001b,
                0x0000000000000000000000000000000000000000000000000000000000001e0a
            ]
        );
    }

    function _cashBoundSeed() internal pure returns (Scenario memory sc_) {
        sc_ = _sc(
            [
                uint256(0x427da25fe773164f88948d3e215c94b6554e2ed5e5f203a821c9f2f6131cf759),
                0x0000000000000000000000000000000000000000000000000000000000003f04,
                0x000000000000000000000000000000000000000000000000000000000000001e,
                0x0000000000000000000000000000000000000000000000000000000000989680,
                0x000000000000000000000000000000000000000000000004563918244f400000,
                0x000000000000000000000000000000000000000000000000000000000000007f,
                0x0000000000000000000000000000000000000000000000000000000000001d4c,
                0x000000000000000000000000000000000000000000000000000000000000237c,
                0x0000000000000000000000000000000000000000000000000000000000003453,
                0x0000000000000000000000000000000000000000000000000000000000001a94,
                0x0000000000000000000000000000000000000000000000000000000000000d49
            ]
        );
    }
}

contract LentFillUnderFlashActor is IUniPoolFlashBorrower, IERC165 {
    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN_IN;
    int24 internal fillAt;

    constructor(IUniPoolPair pair, IERC20 tokenIn) {
        PAIR = pair;
        TOKEN_IN = tokenIn;
    }

    function fillUnderFlash(address flashToken, uint256 amount, int24 tick) external {
        fillAt = tick;
        TOKEN_IN.approve(address(PAIR), type(uint256).max);
        PAIR.flashLoan(flashToken, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        PAIR.fillTick(
            FillTickParams({ isToken0Out: true, tick: fillAt, amountIn: 1e30, amountOut: 0, to: address(this) })
        );
        if (token != address(TOKEN_IN)) IERC20(token).approve(msg.sender, amount + fee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IERC165).interfaceId;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillEquivalenceTest is UniPoolPairLentFillEquivalenceFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant NONE = type(uint256).max;

    uint16 internal constant RATE = 9000;

    uint256 internal delegationNonce;

    struct PairView {
        uint256 reserve0;
        uint256 reserve1;
        uint256 balance1;
        uint256 free1;
        uint256 claims1;
    }

    struct PartialRun {
        uint256 k;
        bool grown;
        uint256 total;
        bool exitedWhole;
        Fills f;
        SideView afterSequence;
    }

    struct BatchRun {
        Fills separate;
        TickFill[] fills;
        uint256 out;
        uint256 used;
        SideView side;
        PairView whole;
    }

    struct SwapRun {
        uint128 amountIn;
        uint16 plan;
        Fills plain;
        uint256 out;
        SideView side;
        PairView whole;
    }

    struct FlashRun {
        uint256[] outs;
        Fills direct;
        SideView side;
        PairView whole;
    }

    function _fillTickMatrix(uint256 debtBps, uint256 warp, bool overCap) internal returns (Census memory c_) {
        uint256 curves = CurvePresets.every().length;
        uint16[4] memory rates = _rates();
        for (uint256 cv; cv < curves; ++cv) {
            for (uint256 r; r < 4; ++r) {
                _tripleFillTick(_regime(cv, rates[r], debtBps, warp, overCap), c_);
            }
        }
    }

    function _swapMatrix(uint256 debtBps, uint256 warp) internal returns (Census memory c_) {
        uint256 curves = CurvePresets.every().length;
        uint16[4] memory rates = _rates();
        for (uint256 cv; cv < curves; ++cv) {
            for (uint256 r; r < 4; ++r) {
                _tripleSwap(_regime(cv, rates[r], debtBps, warp, false), c_);
            }
        }
    }

    function _seedOnEveryCurveAndRate(Scenario memory sc) internal returns (Census memory c_) {
        uint256 curves = CurvePresets.every().length;
        uint16[4] memory rates = _rates();
        for (uint256 cv; cv < curves; ++cv) {
            sc.curve = cv;
            for (uint256 r; r < 4; ++r) {
                _tripleFillTick(_seededBuild(sc, rates[r]), c_);
            }
        }
    }

    function test_triple_fillTick_debtZero_everyLenderExitsWholeOnEveryCurveAndRate() public {
        Census memory c = _fillTickMatrix(0, 0, false);
        _logCensus("debt 0", c);
        assertGt(c.orders, 0, "no lent order was compared");
        assertEq(c.whole, c.orders, "a lent order did not exit whole with no debt");
    }

    function test_triple_fillTick_unboundDebt_everyLenderExitsWholeOnEveryCurveAndRate() public {
        Census memory c = _fillTickMatrix(6000, 0, false);
        _logCensus("debt at 60% of the cap", c);
        assertGt(c.orders, 0, "no lent order was compared");
        assertEq(c.whole, c.orders, "a lent order did not exit whole at 60% of the cap");
    }

    function test_triple_fillTick_capacityBound_matchesOnEveryCurveAndRate() public {
        Census memory c = _fillTickMatrix(9800, 0, false);
        _logCensus("debt at 98% of the cap", c);
        assertGt(c.capacityBound, 0, "no lent order was capacity-bound at 98% of the cap");
    }

    function test_triple_fillTick_lentPastTheLendBudget_everyLenderExitsWholeOnEveryCurveAndRate() public {
        Census memory c;
        uint256 curves = CurvePresets.every().length;
        uint16[4] memory rates = _rates();
        for (uint256 cv; cv < curves; ++cv) {
            for (uint256 r; r < 4; ++r) {
                Build memory b = _regime(cv, rates[r], 9800, 0, false);
                b.pastBudget = true;
                _tripleFillTick(b, c);
            }
        }
        _logCensus("debt at 98% of the cap, the lent total past the lend budget", c);
        assertGt(c.orders, 0, "no lent order was compared");
        assertEq(c.whole, c.orders, "a lent order past the lend budget did not exit whole");
    }

    function test_triple_fillTick_overCap_nothingExitsOnEveryCurveAndRate() public {
        Census memory c = _fillTickMatrix(10_000, 0, true);
        _logCensus("side over its cap", c);
        assertGt(c.orders, 0, "no lent order was compared");
        assertEq(c.blocked, c.orders, "a lent order exited from a side over its cap");
    }

    function tripleInOneTransaction(Build memory b) external returns (Census memory c_, uint256 lentFilled_) {
        _tripleFillTick(b, c_);
        uint256 root = vm.snapshotState();
        _runBuild(b);
        Fills memory f = _fillTickEach();
        for (uint256 k; k < f.lent.length; ++k) {
            lentFilled_ += f.lent[k];
        }
        vm.revertToStateAndDelete(root);
    }

    function test_triple_fillTick_inTheBorrowsOwnTransaction_nothingLentExitsUnlessTheLendRatioIsZero() public {
        uint256 curves = CurvePresets.every().length;
        uint16[4] memory rates = _rates();
        uint256 fencedOrders;
        uint256 fencedBlocked;
        uint256 openOrders;
        uint256 openWhole;
        for (uint256 cv; cv < curves; ++cv) {
            for (uint256 r; r < 4; ++r) {
                (Census memory c, uint256 filled) = this.tripleInOneTransaction(_regime(cv, rates[r], 6000, 0, false));
                if (rates[r] == 0) {
                    openOrders += c.orders;
                    openWhole += c.whole;
                } else {
                    assertEq(filled, 0, "a lent order filled in the transaction that borrowed its token");
                    fencedOrders += c.orders;
                    fencedBlocked += c.blocked;
                }
            }
        }
        emit log_named_uint("lent orders compared after a borrow in their transaction", fencedOrders);
        emit log_named_uint("lent orders compared at lendBorrowBps 0", openOrders);
        assertGt(fencedOrders, 0, "no lent order was compared after a borrow in its transaction");
        assertEq(fencedBlocked, fencedOrders, "a hand exit or an unlend left in the transaction that borrowed");
        assertGt(openOrders, 0, "no lent order was compared at lendBorrowBps 0");
        assertEq(openWhole, openOrders, "a lent order did not exit whole at lendBorrowBps 0 after a borrow");
    }

    function test_triple_fillTick_grown_neverMoreThanTheHandExitsOnEveryCurveAndRate() public {
        Census memory c = _fillTickMatrix(9000, 30 days, false);
        _logCensus("debt at 90% of the cap, 30 days of growth", c);
        assertGt(c.orders, 0, "no lent order was compared");
    }

    function test_triple_fillTick_grownCapacityBound_neverMoreThanTheHandExitsOnEveryCurveAndRate() public {
        Census memory c = _fillTickMatrix(9800, 30 days, false);
        _logCensus("debt at 98% of the cap, 30 days of growth", c);
        assertGt(c.orders, 0, "no lent order was compared");
    }

    function test_triple_fillTick_capacityBoundSeed_matchesOnEveryCurveAndRate() public {
        Census memory c = _seedOnEveryCurveAndRate(_capacityBoundSeed());
        _logCensus("capacity-bound seed", c);
        assertGt(c.capacityBound, 0, "the capacity-bound seed reached no capacity-bound order");
    }

    function test_triple_fillTick_mainCashBoundSeed_matchesOnEveryCurveAndRate() public {
        Census memory c = _seedOnEveryCurveAndRate(_cashBoundSeed());
        _logCensus("seed whose fill is cash-bound", c);
        assertGt(c.capacityBound, 0, "the seed reached no capacity-bound order");
    }

    function test_triple_swap_unboundDebt_matchesOnEveryCurveAndRate() public {
        Census memory c = _swapMatrix(6000, 0);
        _logCensus("swap, debt at 60% of the cap", c);
        assertGt(c.orders, 0, "no lent order was compared");
    }

    function test_triple_swap_capacityBound_matchesOnEveryCurveAndRate() public {
        Census memory c = _swapMatrix(9800, 0);
        _logCensus("swap, debt at 98% of the cap", c);
        assertGt(c.orders, 0, "no lent order was compared");
    }

    function test_triple_census_seededStatesOnEveryRate() public {
        Census memory c;
        uint16[4] memory rates = _rates();
        for (uint256 seed; seed < 24; ++seed) {
            for (uint256 r; r < 4; ++r) {
                _tripleFillTick(_seededBuild(_seeded(seed), rates[r]), c);
            }
        }
        _logCensus("seeded states x lend-borrow rates", c);
        assertGt(c.whole, 0, "the census reached no whole exit");
        assertGt(c.capacityBound, 0, "the census reached no capacity-bound exit");
        assertGt(c.blocked, 0, "the census reached no blocked exit");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_triple_fillTick_paysWhatTheHandCancelAndTheUnlendPay(Scenario memory sc, uint8 rateIndex) public {
        Census memory c;
        _tripleFillTick(_seededBuild(sc, _rates()[rateIndex % 4]), c);
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_triple_swap_paysWhatTheHandCancelAndTheUnlendPay(Scenario memory sc, uint8 rateIndex) public {
        Census memory c;
        _tripleSwap(_seededBuild(sc, _rates()[rateIndex % 4]), c);
    }

    function _pairView() internal view returns (PairView memory v_) {
        (v_.reserve0, v_.reserve1) = _views().getReserves();
        v_.balance1 = token1.balanceOf(address(pair));
        v_.free1 = _views().getFreeReserve(false);
        (,,,,, v_.claims1) = _views().getSideLedger(false);
    }

    function _assertSamePair(PairView memory a, PairView memory b) internal pure {
        assertEq(a.reserve0, b.reserve0, "the token0 reserve differs");
        assertEq(a.reserve1, b.reserve1, "the token1 reserve differs");
        assertEq(a.balance1, b.balance1, "the token1 balance differs");
        assertEq(a.free1, b.free1, "the token1 free reserve differs");
        assertEq(a.claims1, b.claims1, "the token1 fill claims differ");
    }

    function _assertSameFills(Fills memory a, Fills memory b) internal pure {
        assertEq(a.lent.length, b.lent.length, "the two runs read a different book");
        for (uint256 k; k < a.lent.length; ++k) {
            assertEq(a.lent[k], b.lent[k], "a lent wall filled differently");
            assertEq(a.whole[k], b.whole[k], "a lent wall was consumed in one run only");
        }
        assertEq(a.dead, b.dead, "the non-lent wall filled differently");
    }

    function _accumulate(Fills memory total, Fills memory f) internal pure {
        for (uint256 k; k < f.lent.length; ++k) {
            total.lent[k] += f.lent[k];
            total.whole[k] = total.whole[k] || f.whole[k];
        }
        total.dead += f.dead;
        total.deadWhole = total.deadWhole || f.deadWhole;
        ++total.actions;
    }

    function _firstFillable() internal view returns (uint256 k_) {
        k_ = NONE;
        for (uint256 k; k < lentTicks.length; ++k) {
            (bool ok,,) = _quoteFill(lentTicks[k], FILL_ALL);
            if (ok) return k;
        }
    }

    function _partialFillThenCancel(Build memory b, uint256 fracBps) internal {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        PartialRun memory p;
        p.k = _firstFillable();
        if (p.k != NONE) {
            p.grown = _isGrown(lentIds[p.k]);
            uint256 state = vm.snapshotState();
            _fillPartThenCancelRest(p, fracBps);
            vm.revertToStateAndDelete(state);
            _cancelOnce(p);
        }
        vm.revertToStateAndDelete(root);
    }

    function _fillPartThenCancelRest(PartialRun memory p, uint256 fracBps) internal {
        (,, uint128 used) = _quoteFill(lentTicks[p.k], FILL_ALL);
        p.f = _newFills();
        vm.recordLogs();
        _fillTickAt(lentTicks[p.k], uint128(FixedPointMathLib.max(uint256(used) * fracBps / 10_000, 1)));
        _readFills(p.f);
        _check("after the partial fill");
        uint256 rest = _handMax(lentIds[p.k], lentOwners[p.k]);
        bool restWhole = rest != 0 && rest == _value(lentIds[p.k]);
        if (rest != 0) {
            assertTrue(
                _cancel(lentIds[p.k], lentOwners[p.k], restWhole ? 0 : rest), "the hand cancel of the rest failed"
            );
        }
        _check("after the cancel of the rest");
        p.total = p.f.lent[p.k] + rest;
        p.exitedWhole = p.f.whole[p.k] || restWhole;
        p.afterSequence = _sideView();
    }

    function _cancelOnce(PartialRun memory p) internal {
        _cancelDeadLikeItsFill(p.f);
        uint256 hand = _handMax(lentIds[p.k], lentOwners[p.k]);
        assertLe(p.total, hand + SLICE_RESOLUTION, "the fill and the cancel of the rest took out more than one cancel");
        if (!p.grown) {
            assertApproxEqAbs(
                p.total, hand, PARITY_TOLERANCE, "the fill and the cancel of the rest differ from one cancel"
            );
        }
        if (p.total != 0 || p.exitedWhole) {
            assertTrue(
                _cancel(lentIds[p.k], lentOwners[p.k], p.exitedWhole ? 0 : p.total),
                "one hand cancel cannot take out what the fill and the cancel of the rest did"
            );
        }
        _check("after the one hand cancel");
        _assertSameSide(p.afterSequence, _sideView(), PARITY_DUST, "fill then cancel vs one cancel");
    }

    function _swapStep(uint128 amountIn) internal returns (bool ok_, Fills memory f_) {
        f_ = _newFills();
        vm.recordLogs();
        ok_ = amountIn != 0 && _swapTry(amountIn, true);
        _readFills(f_);
        _check("after a swap of the sequence");
    }

    function _swapRowStep(uint128 amountIn, Fills memory total, Census memory c) internal returns (bool ok_) {
        uint256 pre = vm.snapshotState();
        Fills memory f;
        (ok_, f) = _swapStep(amountIn);
        if (!ok_) {
            vm.deleteStateSnapshot(pre);
            return false;
        }
        vm.revertToState(pre);
        _handEach(f, _widenedSwap(amountIn), _lastReached(f), c);
        vm.revertToStateAndDelete(pre);
        (ok_,) = _swapStep(amountIn);
        assertTrue(ok_, "the replayed swap reverted");
        _accumulate(total, f);
    }

    function _swapsInARow(Build memory b, uint256[4] memory weights, uint256 n) internal returns (Census memory c_) {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        uint256 largest = _largestSwap();
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            sum += weights[i];
        }
        Fills memory total = _newFills();
        uint256 start = vm.snapshotState();
        for (uint256 i; i < n; ++i) {
            if (!_swapRowStep(uint128(largest * weights[i] / sum), total, c_)) break;
        }
        vm.revertToStateAndDelete(start);
        _handEach(total, _newFills(), 0, c_);
        _logCensus("swaps in a row", c_);
        vm.revertToStateAndDelete(root);
    }

    function _repayLast() internal {
        for (uint256 j = loans.length; j > 0; j--) {
            LoanInfo memory loan = LoanBook.getLoan(IUniPoolPairViews(address(pair)), loans[j - 1]);
            if (loan.owner == address(0)) continue;
            token0.mint(borrower, uint256(loan.amount) * 2 + 1e18);
            RepayParams memory params = RepayParams({
                loanId: loans[j - 1],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            });
            bytes memory batch = LoanBook.batchOf(address(pair), loans[j - 1]);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            try pair.repay(params, batch) returns (bool, uint256, bytes memory kept) {
                LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            } catch { }
            vm.stopPrank();
            return;
        }
    }

    function _interleave(uint256 word) internal {
        uint256 action = word % 4;
        if (action == 0) {
            uint256 debt = pair.ledger0().totalBorrowed;
            _ladder0(debt + _views().getSideCap(true).zeroFloorSub(debt) / 2);
        } else if (action == 1) {
            _repayLast();
        } else if (action == 2) {
            _warp(1 days + (word >> 8) % 9 days);
        } else {
            _placeLentUnlessFenced(
                address(uint160(0x6000 + lentTicks.length)),
                20e18 + (word >> 8) % 100e18,
                (lentTicks.length == 0 ? _spotTick() - 1 : lentTicks[lentTicks.length - 1]) - 1
            );
        }
        _check("after an interleaved action");
    }

    function _placeLentUnlessFenced(address who, uint256 size, int24 tick) internal {
        uint256 snap = vm.snapshotState();
        token0.mint(who, size);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        bool fenced;
        try IUniPoolPairCore(address(pair)).placeOrder(true, tick, uint128(size), true, address(0)) { }
        catch (bytes memory reason) {
            fenced = reason.length == 4 && bytes4(reason) == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        }
        vm.stopPrank();
        vm.revertToStateAndDelete(snap);
        if (!fenced) _placeLent(who, size, tick);
    }

    function _stepFill(uint256 k, Census memory c) internal {
        uint256 pre = vm.snapshotState();
        Fills memory f = _newFills();
        vm.recordLogs();
        _fillTickAt(lentTicks[k], FILL_ALL);
        _readFills(f);
        SideView memory afterFill = _sideView();
        vm.revertToState(pre);
        Fills memory wide = _widenedFillTicks(k, k + 1);
        bool[] memory grown = _grownFlags();
        _cancelDeadLikeItsFill(f);
        _handOne(f, wide, grown, k, true, c);
        _assertSameSide(afterFill, _sideView(), PARITY_DUST, "interleaved fill vs hand cancel");
        vm.revertToStateAndDelete(pre);
        _fillTickAt(lentTicks[k], FILL_ALL);
        _check("after an interleaved fill");
    }

    function _interleaved(Build memory b, uint256 seed) internal {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        Census memory c;
        for (uint256 step; step < 6; ++step) {
            _interleave(uint256(keccak256(abi.encode(seed, step))));
            if (step < lentTicks.length) _stepFill(step, c);
        }
        _logCensus("borrow, repay, warp and place between fills", c);
        vm.revertToStateAndDelete(root);
    }

    function _separateFills() internal returns (BatchRun memory r_) {
        r_.separate = _newFills();
        TickFill[] memory filled = new TickFill[](lentTicks.length);
        uint256 n;
        vm.recordLogs();
        for (uint256 k; k < lentTicks.length; ++k) {
            (uint256 out, uint256 used) = _fillTickAt(lentTicks[k], FILL_ALL);
            _check("after a separate fillTick");
            if (out == 0) continue;
            filled[n++] = TickFill({ tick: lentTicks[k], amountOut: 0 });
            r_.out += out;
            r_.used += used;
        }
        _readFills(r_.separate);
        r_.side = _sideView();
        r_.whole = _pairView();
        r_.fills = new TickFill[](n);
        for (uint256 i; i < n; ++i) {
            r_.fills[i] = filled[i];
        }
    }

    function _assertBatchMatches(BatchRun memory r) internal {
        Fills memory batched = _newFills();
        token1.mint(taker, FILL_ALL);
        vm.recordLogs();
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (uint256 out, uint128 used) = pair.fillTicks(true, FILL_ALL, r.fills, taker);
        vm.stopPrank();
        _readFills(batched);
        _check("after the fillTicks batch");
        assertEq(out, r.out, "the batch delivered other than the separate fills");
        assertEq(used, r.used, "the batch charged other than the separate fills");
        _assertSameFills(r.separate, batched);
        _assertSameSide(r.side, _sideView(), 0, "fillTicks batch vs separate fills");
        _assertSamePair(r.whole, _pairView());
    }

    function _batchVsSeparate(Build memory b) internal {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        uint256 state = vm.snapshotState();
        BatchRun memory r = _separateFills();
        vm.revertToState(state);
        if (r.fills.length != 0) {
            _assertBatchMatches(r);
            vm.revertToState(state);
        }
        Census memory c;
        _handEach(r.separate, _widenedFillTicks(0, lentTicks.length), r.separate.lent.length, c);
        vm.deleteStateSnapshot(state);
        vm.revertToStateAndDelete(root);
    }

    function _swapRun(uint128 amountIn, bool hinted, uint16 kStar) internal returns (Fills memory f_, uint256 out_) {
        f_ = _newFills();
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        SwapParams memory params =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" });
        vm.recordLogs();
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        if (hinted) pair.swapWithHint(params, kStar);
        else pair.swap(params);
        vm.stopPrank();
        _readFills(f_);
        _check("after the swap");
        out_ = token0.balanceOf(taker) - before;
    }

    function _plainSwap(SwapRun memory s) internal {
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        s.plan = _views().quoteSwapPlan(true, s.amountIn);
        (uint128 quoted,,,) = _views().quoteAmountOut(true, s.amountIn);
        vm.revertToStateAndDelete(snap);
        (s.plain, s.out) = _swapRun(s.amountIn, false, 0);
        assertEq(s.out, quoted, "the swap delivered other than its quote");
        s.side = _sideView();
        s.whole = _pairView();
    }

    function _assertHintRun(SwapRun memory s, uint16 kStar) internal {
        (Fills memory hinted, uint256 out) = _swapRun(s.amountIn, true, kStar);
        assertEq(out, s.out, "the hinted swap delivered other than the plain swap");
        _assertSameFills(s.plain, hinted);
        _assertSameSide(s.side, _sideView(), 0, "hinted vs plain swap");
        _assertSamePair(s.whole, _pairView());
    }

    function _hintedVsUnhinted(Build memory b, uint256 sizeBps) internal {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        SwapRun memory s;
        s.amountIn = uint128(uint256(_largestSwap()) * sizeBps / 10_000);
        if (s.amountIn != 0) {
            uint256 state = vm.snapshotState();
            _plainSwap(s);
            vm.revertToState(state);
            _assertHintRun(s, s.plan);
            vm.revertToState(state);
            _assertHintRun(s, s.plan + 3);
            vm.revertToStateAndDelete(state);
            Census memory c;
            _handEach(s.plain, _widenedSwap(s.amountIn), _lastReached(s.plain), c);
        }
        vm.revertToStateAndDelete(root);
    }

    function _executeForCancel(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        Delegation memory d = Delegation({
            actions: new Action[](1),
            executor: address(0),
            nonce: ++delegationNonce,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        d.actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), data: abi.encode(id, ask, true, address(0))
        });
        bytes[] memory batches = LoanBook.batchesFor(address(pair), d);
        vm.prank(who);
        try pair.executeFor(who, d, "", batches) returns (bytes[] memory kept) {
            LoanBook.keepAll(address(pair), kept);
            ok_ = true;
        } catch { }
    }

    function _exitOrdersCancel(uint256 id, address who, uint256 ask) internal returns (bool ok_) {
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), orderId: id, amount: ask, requireCash: true, tick: 0
        });
        bytes[] memory batches = OrderBook.batchesFor(address(pair), exits);
        vm.prank(who);
        try pair.exitOrders(exits, address(0), batches) returns (bytes[] memory kept) {
            OrderBook.keepAll(address(pair), kept);
            ok_ = true;
        } catch { }
    }

    function _cancelVia(uint256 door, uint256 k, uint256 ask) internal returns (bool ok_) {
        if (door == 0) ok_ = _cancel(lentIds[k], lentOwners[k], ask);
        else if (door == 1) ok_ = _executeForCancel(lentIds[k], lentOwners[k], ask);
        else ok_ = _exitOrdersCancel(lentIds[k], lentOwners[k], ask);
    }

    function _cancelPassesVia(uint256 door, uint256 k, uint256 ask) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        ok_ = _cancelVia(door, k, ask);
        vm.revertToStateAndDelete(snap);
    }

    function _doorRun(uint256 door, Fills memory f, bool[] memory grown, SideView memory afterFill) internal {
        _cancelDeadLikeItsFill(f);
        for (uint256 k; k < lentIds.length; ++k) {
            if (!grown[k] && !f.whole[k]) {
                assertFalse(
                    _cancelPassesVia(door, k, f.lent[k] + PARITY_TOLERANCE), "a hand door pays more than the fill took"
                );
            }
            if (f.lent[k] != 0 || f.whole[k]) {
                assertTrue(
                    _cancelVia(door, k, f.whole[k] ? 0 : f.lent[k]),
                    "a hand door cannot take out what the fill delivered"
                );
            }
            _check("after a hand door");
        }
        _assertSameSide(afterFill, _sideView(), PARITY_DUST, "hand door vs fill");
    }

    function _doorsVsFill(Build memory b) internal {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        bool[] memory grown = _grownFlags();
        uint256 state = vm.snapshotState();
        Fills memory f = _fillTickEach();
        SideView memory afterFill = _sideView();
        vm.revertToState(state);
        for (uint256 door; door < 3; ++door) {
            _doorRun(door, f, grown, afterFill);
            vm.revertToState(state);
        }
        vm.deleteStateSnapshot(state);
        vm.revertToStateAndDelete(root);
    }

    function _flashAmount(bool flashToken0, uint256 out, uint256 fracBps) internal view returns (uint256 amount_) {
        uint256 balance = (flashToken0 ? token0 : token1).balanceOf(address(pair));
        amount_ = (flashToken0 ? balance.zeroFloorSub(out) : balance) * fracBps / 10_000;
    }

    function _directFills() internal returns (FlashRun memory r_) {
        r_.outs = new uint256[](lentTicks.length);
        r_.direct = _newFills();
        vm.recordLogs();
        for (uint256 k; k < lentTicks.length; ++k) {
            (r_.outs[k],) = _fillTickAt(lentTicks[k], FILL_ALL);
            _check("after a direct fillTick");
        }
        _readFills(r_.direct);
        r_.side = _sideView();
        r_.whole = _pairView();
    }

    function _assertFlashMatches(FlashRun memory r, bool flashToken0, uint256 fracBps) internal {
        LentFillUnderFlashActor actor = new LentFillUnderFlashActor(_views(), IERC20(address(token1)));
        token1.mint(address(actor), FILL_ALL);
        address flashToken = flashToken0 ? address(token0) : address(token1);
        Fills memory flashed = _newFills();
        vm.recordLogs();
        for (uint256 k; k < lentTicks.length; ++k) {
            try actor.fillUnderFlash(flashToken, _flashAmount(flashToken0, r.outs[k], fracBps), lentTicks[k]) {
                assertGt(r.outs[k], 0, "the fill under a flash delivered where the direct fill did not");
            } catch {
                assertEq(r.outs[k], 0, "the fill under a flash reverted where the direct fill delivered");
            }
            _check("after a fill under a flash");
        }
        _readFills(flashed);
        _assertSameFills(r.direct, flashed);
        _assertSameSide(r.side, _sideView(), 0, "fill under a flash vs direct fill");
        _assertSamePair(r.whole, _pairView());
    }

    function _flashVsDirect(Build memory b, bool flashToken0, uint256 fracBps) internal {
        uint256 root = vm.snapshotState();
        _runBuild(b);
        uint256 state = vm.snapshotState();
        FlashRun memory r = _directFills();
        vm.revertToState(state);
        _assertFlashMatches(r, flashToken0, fracBps);
        vm.revertToStateAndDelete(state);
        Census memory c;
        _handEach(r.direct, _widenedFillTicks(0, lentTicks.length), r.direct.lent.length, c);
        vm.revertToStateAndDelete(root);
    }

    function _curves() internal pure returns (uint256 curves_) {
        curves_ = CurvePresets.every().length;
    }

    function test_partialFillThenCancel_paysOneHandCancelOnEveryCurve() public {
        for (uint256 cv; cv < _curves(); ++cv) {
            _partialFillThenCancel(_regime(cv, RATE, 6000, 0, false), 5000);
            _partialFillThenCancel(_regime(cv, RATE, 9800, 0, false), 5000);
            _partialFillThenCancel(_regime(cv, RATE, 9800, 30 days, false), 5000);
        }
    }

    function test_swapsInARow_neverPayMoreThanTheHandCancelsOnEveryCurve() public {
        uint256[4] memory weights = [uint256(1), 1, 1, 0];
        for (uint256 cv; cv < _curves(); ++cv) {
            _swapsInARow(_regime(cv, RATE, 6000, 0, false), weights, 3);
            _swapsInARow(_regime(cv, RATE, 9800, 0, false), weights, 3);
        }
    }

    function test_swapsInARow_aSumOneWeiPastOneHandCancel_isHeldToTheRoundingOfItsSwaps() public {
        Scenario memory sc = Scenario({
            curve: 65_534,
            orders: 6517,
            orderSize: 393_594_077_404,
            tickStep: 8507,
            supply: 14_933,
            deadSize: 3_047_825_024,
            claimSize: 2_596_148_429_267_413_814_265_248_164_629_278,
            collatLoan: 15_705,
            burnBps: 20_353,
            debtBps: 10_000_000_000,
            warp: 72_000e18
        });
        uint256[4] memory weights = [uint256(29), 100, 0, 0];
        Census memory c = _swapsInARow(_seededBuild(sc, _rates()[1]), weights, 2);
        assertEq(c.sumsPastOneHandCancel, 1, "the two swaps' sum did not pass one hand cancel");
    }

    function test_interleaved_borrowRepayWarpBetweenFillsOnEveryCurve() public {
        for (uint256 cv; cv < _curves(); ++cv) {
            _interleaved(_regime(cv, RATE, 6000, 0, false), cv);
            _interleaved(_regime(cv, RATE, 9800, 0, false), cv + 100);
        }
    }

    function test_fillTicks_batchMatchesSeparateFillsOnEveryCurve() public {
        for (uint256 cv; cv < _curves(); ++cv) {
            _batchVsSeparate(_regime(cv, RATE, 6000, 0, false));
            _batchVsSeparate(_regime(cv, RATE, 9800, 0, false));
        }
    }

    function test_swapWithHint_matchesThePlainSwapOnEveryCurve() public {
        for (uint256 cv; cv < _curves(); ++cv) {
            _hintedVsUnhinted(_regime(cv, RATE, 6000, 0, false), 10_000);
            _hintedVsUnhinted(_regime(cv, RATE, 9800, 0, false), 5000);
        }
    }

    function test_handDoors_executeForAndExitOrdersPayWhatTheFillTookOnEveryCurve() public {
        for (uint256 cv; cv < _curves(); ++cv) {
            _doorsVsFill(_regime(cv, RATE, 9800, 0, false));
            _doorsVsFill(_regime(cv, 5000, 9800, 0, false));
        }
    }

    function test_flash_fillUnderAFlashMatchesTheDirectFillOnEveryCurve() public {
        for (uint256 cv; cv < _curves(); ++cv) {
            _flashVsDirect(_regime(cv, RATE, 9800, 0, false), true, 10_000);
            _flashVsDirect(_regime(cv, RATE, 9800, 0, false), false, 5000);
        }
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_partialFillThenCancel_paysOneHandCancel(Scenario memory sc, uint8 rateIndex, uint256 fracBps)
        public
    {
        _partialFillThenCancel(_seededBuild(sc, _rates()[rateIndex % 4]), _bound(fracBps, 1, 9999));
    }

    /// forge-config: default.fuzz.runs = 48
    /// forge-config: ci.fuzz.runs = 48
    function testFuzz_swapsInARow_neverPayMoreThanTheHandCancels(
        Scenario memory sc,
        uint8 rateIndex,
        uint256[4] memory weights,
        uint256 n
    ) public {
        for (uint256 i; i < 4; ++i) {
            weights[i] = _bound(weights[i], 1, 100);
        }
        _swapsInARow(_seededBuild(sc, _rates()[rateIndex % 4]), weights, _bound(n, 2, 4));
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_interleaved_eachFillPaysItsHandCancel(Scenario memory sc, uint8 rateIndex, uint256 seed) public {
        _interleaved(_seededBuild(sc, _rates()[rateIndex % 4]), seed);
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_fillTicks_batchMatchesSeparateFills(Scenario memory sc, uint8 rateIndex) public {
        _batchVsSeparate(_seededBuild(sc, _rates()[rateIndex % 4]));
    }

    /// forge-config: default.fuzz.runs = 48
    /// forge-config: ci.fuzz.runs = 48
    function testFuzz_swapWithHint_matchesThePlainSwap(Scenario memory sc, uint8 rateIndex, uint256 sizeBps) public {
        _hintedVsUnhinted(_seededBuild(sc, _rates()[rateIndex % 4]), _bound(sizeBps, 1, 10_000));
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_handDoors_payWhatTheFillTook(Scenario memory sc, uint8 rateIndex) public {
        _doorsVsFill(_seededBuild(sc, _rates()[rateIndex % 4]));
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_flash_fillUnderAFlashMatchesTheDirectFill(
        Scenario memory sc,
        uint8 rateIndex,
        bool flashToken0,
        uint256 fracBps
    ) public {
        _flashVsDirect(_seededBuild(sc, _rates()[rateIndex % 4]), flashToken0, _bound(fracBps, 0, 10_000));
    }
}
