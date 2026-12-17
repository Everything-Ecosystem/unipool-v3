// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract SharedLentTickFixture is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant SLICE = 1e9;
    uint256 internal constant DUST = 64;
    uint128 internal constant FILL_ALL = 1e30;
    uint256 internal constant FUNDS = 1e30;
    uint256 internal constant WHOLE_OFFER = 0;
    uint256 internal constant PART_OFFER = 1;
    uint256 internal constant SWAP = 2;

    struct Case {
        uint256 curve;
        uint16 lendBorrowBps;
        bool isToken0;
        uint256 members;
        uint256 seed;
        bool withNonLent;
        bool pastBudget;
        uint256 fundingBps;
        uint256 mode;
        bool lastUngrown;
        bool timeBeforeRepay;
    }

    struct Members {
        uint256[] value;
        uint256[] principal;
        uint256 total;
        uint256 growth;
        uint256 grown;
    }

    struct Outcome {
        bool refused;
        bool reached;
        bool whole;
        bool within;
        bool compared;
        bool swap;
        uint256 capBefore;
        uint256 funding;
        uint256 filled;
        uint256 growthPaid;
        uint256 best;
        uint256 worst;
        uint256 paidForward;
        uint256 paidBackward;
        uint256 exactReplays;
        uint256 replayGap;
        uint256 rested;
        bool crossed;
        bool boundsHold;
    }

    struct Census {
        uint256 cases;
        uint256 refused;
        uint256 members;
        uint256 token1Cases;
        uint256 swaps;
        uint256 partialOffers;
        uint256 cutShort;
        uint256 compared;
        uint256 withNonLent;
        uint256 pastBudget;
        uint256 exactReplays;
        uint256 replays;
        uint256 restExits;
        uint256 worstBestGap;
        uint256 worstWorstGap;
        uint256 rested;
        uint256 replayShortfalls;
        uint256 worstReplayShortfall;
        uint256 swapsShortOfTheTick;
        uint256 fillsAboveTheBestHandOrder;
        uint256 largestExcessOverTheBestHandOrder;
    }

    bool internal sideIs0;
    int24 internal sharedTick;
    uint256[] internal memberIds;
    address[] internal memberOwners;
    uint256 internal nonLentId;
    LoanId[] internal debts;
    address internal nonLentMaker = address(0xD0D1);
    address internal wallMaker = address(0xD0D2);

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

    function _side() internal view returns (MockERC20 token_) {
        token_ = sideIs0 ? token0 : token1;
    }

    function _takerIn() internal view returns (MockERC20 token_) {
        token_ = sideIs0 ? token1 : token0;
    }

    function _open(uint256 curve, uint16 lendBorrowBps) internal {
        _openOnCurve(curve);
        IUniPoolPair[] memory pairs = _pairs();
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setLendBorrowBps(lendBorrowBps, pairs);
        _setLendFactor(true, 20_000);
        _setLendFactor(false, 20_000);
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
        emit log_string(curve.name);
    }

    function _setLendFactor(bool isToken0, uint32 bps) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _views(), isToken0: isToken0 });
        factory.setLendFactor(bps, tokens);
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _gross(bool isToken0) internal view returns (uint256 gross_) {
        Ledger memory l = _ledger(isToken0);
        gross_ = uint256(l.totalBorrowed) + l.frontedYield;
    }

    function _withinCap() internal view returns (bool within_) {
        within_ = _gross(sideIs0) <= pair.committedSideCap(sideIs0);
    }

    function _funding() internal view returns (uint256 funding_) {
        int256 x = _X(sideIs0);
        funding_ = (x > 0 ? uint256(x) : 0) + pair.frontableCeilingOf(sideIs0);
    }

    function _minToken() internal view returns (uint256 min_) {
        (uint128 min0, uint128 min1) = _views().getMinTokenAmounts();
        min_ = sideIs0 ? min0 : min1;
    }

    function _liqTick(bool isToken0, int16 margin) internal view returns (bool ok_, int24 tick_) {
        (bool priced, int24 current) = _currentLiqTick(isToken0);
        if (!priced) return (false, 0);
        int256 wide = int256(current) + int256(_views().getTickBuffer()) + int256(margin);
        if (wide <= OnePercentGrid.MIN_TICK + 1 || wide >= int256(OnePercentGrid.MAX_TICK) - 1) return (false, 0);
        (ok_, tick_) = (true, int24(wide));
    }

    function _currentLiqTick(bool isToken0) internal view returns (bool ok_, int24 tick_) {
        IUniPoolPair v = _views();
        (uint256 r0, uint256 r1) = v.getReserves();
        if (r0 == 0 || r1 == 0) return (false, 0);
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 multiplier = isToken0 ? v.getInterestMultiplier0() : v.getInterestMultiplier1();
        try v.calcTickAtPrice(price, multiplier, v.previewYieldAccumulator(isToken0), true) returns (int24 t) {
            (ok_, tick_) = (true, t);
        } catch { }
    }

    function _borrowRoom(int24 liqTick, bool isToken0) internal view returns (uint256 room_) {
        try _views().getAvailableBorrow(liqTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _borrowAt(bool isToken0, uint256 amount, int24 liqTick) internal {
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, FUNDS);
        BorrowParams memory params;
        params.isToken0 = isToken0;
        params.loanParams =
            LoanParams({ amountOut: uint128(amount), liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        params.owner = borrower;
        params.to = borrower;
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(params) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            debts.push(id);
        } catch { }
        vm.stopPrank();
    }

    function _borrowToCap(bool isToken0) internal {
        for (uint256 j; j < 80; ++j) {
            uint256 lentTerm = uint256(_ledger(isToken0).lentOrderTotal).fullMulDiv(_views().getLendBorrowBps(), 10_000);
            uint256 cap = pair.committedSideCap(isToken0).zeroFloorSub(lentTerm);
            uint256 reached = _gross(isToken0);
            if (reached + 1e15 >= cap) break;
            (bool ok, int24 liqTick) = _liqTick(isToken0, int16(int256(40 + j)));
            if (!ok) break;
            uint256 amount = FixedPointMathLib.min(cap - reached, _borrowRoom(liqTick, isToken0));
            if (amount < 1e15) continue;
            _borrowAt(isToken0, amount, liqTick);
        }
    }

    function _repayEveryDebt() internal {
        for (uint256 i; i < debts.length; ++i) {
            _repayWhole(debts[i]);
        }
        _check("after every loan repaid");
    }

    function _repayWhole(LoanId id) internal {
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        LoanInfo memory l;
        try _views().getLoan(batch, id) returns (LoanInfo memory info) {
            l = info;
        } catch {
            return;
        }
        if (l.owner == address(0) || l.amount == 0) return;
        MockERC20 t = l.isToken0 ? token0 : token1;
        t.mint(borrower, FUNDS);
        RepayParams memory params;
        params.loanId = id;
        params.amount = l.amount;
        params.deadline = uint40(vm.getBlockTimestamp() + 1);
        vm.startPrank(borrower);
        t.approve(address(pair), type(uint256).max);
        try pair.repay(params, batch) returns (bool, uint256, bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        } catch { }
        vm.stopPrank();
    }

    function _value(uint256 id) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id);
    }

    function _placeAs(address who, int24 tick, uint256 size, bool isLent) internal returns (bool placed_, uint256 id_) {
        if (size == 0) return (false, 0);
        _side().mint(who, size);
        vm.startPrank(who);
        _side().approve(address(pair), type(uint256).max);
        try pair.placeOrder(sideIs0, tick, uint128(size), isLent, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            (placed_, id_) = (true, id);
        } catch { }
        vm.stopPrank();
    }

    function _join(address who, uint256 size) internal returns (bool joined_) {
        (uint256 onTick, uint256 inRange) = _views().getAvailableLentOrder(sharedTick, sideIs0);
        size = FixedPointMathLib.min(size, FixedPointMathLib.min(onTick, inRange));
        if (size < 1e18) return false;
        uint256 id;
        (joined_, id) = _placeAs(who, sharedTick, size, true);
        if (joined_) {
            memberIds.push(id);
            memberOwners.push(who);
        }
    }

    function _build(Case memory c) internal {
        _open(c.curve, c.lendBorrowBps);
        sideIs0 = c.isToken0;
        int24 spot = _spotTick();
        sharedTick = sideIs0 ? spot - 2 : spot + 2;
        if (c.withNonLent) {
            uint256 wall = sideIs0 ? 30e18 : 15e18;
            (, nonLentId) = _placeAs(nonLentMaker, sharedTick, wall, false);
            _placeAs(wallMaker, sideIs0 ? spot - 1 : spot + 1, wall, false);
            _placeAs(wallMaker, sideIs0 ? spot - 3 : spot + 3, wall, false);
        }
        uint256 scale = sideIs0 ? 1 : 2;
        for (uint256 k; k < c.members; ++k) {
            uint256 w = uint256(keccak256(abi.encode(c.seed, k)));
            if (c.pastBudget) _setLendFactor(sideIs0, 20_000);
            _join(address(uint160(0x5E10 + k)), (20e18 + w % 280e18) / scale);
            if (c.pastBudget) _setLendFactor(sideIs0, 1000);
            _borrowToCap(sideIs0);
            if (c.lastUngrown && k == c.members - 1) break;
            vm.warp(vm.getBlockTimestamp() + 1 days + (w >> 128) % 8 days);
        }
        pair.stabilize();
        _check("the shared tick, built");
    }

    function _fundTo(uint256 fundingBps) internal {
        Members memory m = _members();
        uint256 target = m.growth.fullMulDiv(fundingBps, 10_000);
        uint256 funding = _funding();
        if (target > funding) _side().mint(address(pair), target - funding);
        _check("after the funding donation");
    }

    function _members() internal view returns (Members memory m_) {
        uint256 n = memberIds.length;
        m_.value = new uint256[](n);
        m_.principal = new uint256[](n);
        for (uint256 k; k < n; ++k) {
            OrderValue memory v = _value(memberIds[k]);
            m_.value[k] = v.value;
            m_.principal[k] = v.principal;
            m_.total += v.value;
            m_.growth += v.value.zeroFloorSub(v.principal);
            if (v.value > v.principal) ++m_.grown;
        }
    }

    function _tryCancel(uint256 k, uint256 ask) internal returns (bool ok_, uint256 paid_) {
        uint256 before = _side().balanceOf(memberOwners[k]);
        ok_ = _cashCancel(memberOwners[k], memberIds[k], ask);
        if (ok_) paid_ = _side().balanceOf(memberOwners[k]) - before;
    }

    function _cashCancel(address who, uint256 id, uint256 ask) internal returns (bool ok_) {
        bytes memory batch = OrderBook.batchOf(address(pair), id);
        vm.prank(who);
        try pair.cancelOrder(id, ask, true, address(0), batch) returns (uint256, bytes memory kept) {
            OrderBook.keep(OrderBook.BOOK, address(pair), kept);
            ok_ = true;
        } catch { }
    }

    function _handMax(uint256 k) internal returns (uint256 max_) {
        uint256 resting = _value(memberIds[k]).value;
        if (resting == 0) return 0;
        uint256 snap = vm.snapshotState();
        (bool whole,) = _tryCancel(k, 0);
        vm.revertToState(snap);
        if (whole) {
            vm.revertToStateAndDelete(snap);
            return resting;
        }
        uint256 hi = resting;
        while (hi - max_ > SLICE) {
            uint256 mid = max_ + (hi - max_) / 2;
            (bool ok,) = _tryCancel(k, mid);
            vm.revertToState(snap);
            if (ok) max_ = mid;
            else hi = mid;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _handTake(uint256 k, uint256 amount) internal returns (uint256 paid_) {
        if (amount == 0) return 0;
        bool ok;
        (ok, paid_) = _tryCancel(k, amount == _value(memberIds[k]).value ? 0 : amount);
        assertTrue(ok, "the hand cancel refused the slice its own bisection admitted");
    }

    function _handSequence(uint256[] memory order) internal returns (uint256 paid_) {
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < order.length; ++i) {
            paid_ += _handTake(order[i], _handMax(order[i]));
        }
        vm.revertToStateAndDelete(snap);
    }

    function _ratioOrder(Members memory m, bool cheapestFirst) internal pure returns (uint256[] memory order_) {
        uint256 n = m.value.length;
        order_ = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            order_[i] = i;
        }
        for (uint256 i = 1; i < n; ++i) {
            uint256 j = i;
            while (j > 0 && _cheaper(m, order_[j], order_[j - 1]) == cheapestFirst) {
                (order_[j], order_[j - 1]) = (order_[j - 1], order_[j]);
                --j;
            }
        }
    }

    function _cheaper(Members memory m, uint256 a, uint256 b) internal pure returns (bool cheaper_) {
        cheaper_ =
            m.value[a].zeroFloorSub(m.principal[a]) * m.value[b] < m.value[b].zeroFloorSub(m.principal[b]) * m.value[a];
    }

    function _act(uint256 mode, uint128 amountIn) internal returns (bool ok_) {
        _takerIn().mint(taker, amountIn);
        vm.startPrank(taker);
        _takerIn().approve(address(pair), type(uint256).max);
        if (mode == SWAP) {
            try pair.swap(
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: sideIs0, to: taker, callBackData: "" })
            ) {
                ok_ = true;
            } catch { }
        } else {
            try pair.fillTick(
                FillTickParams({ isToken0Out: sideIs0, tick: sharedTick, amountIn: amountIn, amountOut: 0, to: taker })
            ) {
                ok_ = true;
            } catch { }
        }
        vm.stopPrank();
    }

    function _offer(uint256 mode, uint256 seed) internal returns (uint128 amountIn_) {
        if (mode == WHOLE_OFFER) return FILL_ALL;
        if (mode == PART_OFFER) {
            try _views().quoteFillTick(sideIs0, sharedTick, FILL_ALL) returns (uint128, uint128 used) {
                amountIn_ = uint128(uint256(used) * (1 + seed % 3) / 4);
            } catch { }
            return amountIn_;
        }
        (uint256 r0, uint256 r1) = _views().getReserves();
        uint256 amount = 4 * (sideIs0 ? r1 : r0);
        for (uint256 i; i < 24 && amount > 1e12; ++i) {
            uint256 snap = vm.snapshotState();
            bool ok = _act(SWAP, uint128(amount));
            vm.revertToStateAndDelete(snap);
            if (ok) return uint128(amount);
            amount /= 2;
        }
    }

    function _slices(Members memory before, Members memory afterFill)
        internal
        pure
        returns (uint256[] memory slices_, uint256 filled_, uint256 growthPaid_)
    {
        slices_ = new uint256[](before.value.length);
        for (uint256 k; k < slices_.length; ++k) {
            slices_[k] = before.value[k] - afterFill.value[k];
            filled_ += slices_[k];
            growthPaid_ += slices_[k].zeroFloorSub(before.principal[k] - afterFill.principal[k]);
        }
    }

    function _replayWithHands(uint256[] memory slices, bool reverse) internal returns (uint256 paid_, uint256 exact_) {
        uint256 snap = vm.snapshotState();
        uint256 n = slices.length;
        for (uint256 i; i < n; ++i) {
            uint256 k = reverse ? n - 1 - i : i;
            (uint256 paid, bool exact) = _replayOne(k, slices[k]);
            paid_ += paid;
            if (exact) ++exact_;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _replayOne(uint256 k, uint256 slice) internal returns (uint256 paid_, bool exact_) {
        if (slice == 0) return (0, false);
        (exact_, paid_) = _tryCancel(k, slice >= _value(memberIds[k]).value ? 0 : slice);
        if (exact_) return (paid_, true);
        paid_ = _handTake(k, FixedPointMathLib.min(slice, _handMax(k)));
    }

    function _fillAgainstHands(uint256 mode, uint128 amountIn) internal returns (Outcome memory o_) {
        Members memory before = _members();
        o_.funding = _funding();
        o_.within = _withinCap();
        o_.swap = mode == SWAP;
        o_.capBefore = pair.committedSideCap(sideIs0);
        uint256 root = vm.snapshotState();
        uint256[] memory dry = _dryRun(mode, amountIn, before);
        vm.revertToState(root);
        if (dry.length == 0) {
            vm.revertToStateAndDelete(root);
            o_.refused = true;
            return o_;
        }
        if (mode == SWAP) {
            o_.crossed = _tookWhatFillTickTakes(before, dry);
            vm.revertToState(root);
        }
        bool cutByBudget = mode == WHOLE_OFFER || (mode == SWAP && o_.crossed);
        _handsBefore(cutByBudget && before.grown == before.value.length, before, dry, o_);
        vm.revertToStateAndDelete(root);
        assertTrue(_act(mode, amountIn), "the fill landed in its dry run only");
        _assertFill(before, dry, o_);
    }

    function _tookWhatFillTickTakes(Members memory before, uint256[] memory swapSlices) internal returns (bool took_) {
        uint256[] memory tickSlices = _dryRun(WHOLE_OFFER, FILL_ALL, before);
        if (tickSlices.length == 0) return false;
        uint256 swapTotal;
        uint256 tickTotal;
        for (uint256 k; k < swapSlices.length; ++k) {
            swapTotal += swapSlices[k];
            tickTotal += tickSlices[k];
        }
        took_ = swapTotal + swapSlices.length * DUST >= tickTotal;
    }

    function _dryRun(uint256 mode, uint128 amountIn, Members memory before) internal returns (uint256[] memory dry_) {
        if (amountIn == 0 || !_act(mode, amountIn)) return dry_;
        (dry_,,) = _slices(before, _members());
    }

    function _handsBefore(bool compare, Members memory before, uint256[] memory dry, Outcome memory o) internal {
        o.compared = compare;
        if (compare) {
            o.best = _handSequence(_ratioOrder(before, true));
            o.worst = _handSequence(_ratioOrder(before, false));
        }
        uint256 exact;
        (o.paidForward, exact) = _replayWithHands(dry, false);
        o.exactReplays = exact;
        (o.paidBackward, exact) = _replayWithHands(dry, true);
        o.exactReplays += exact;
    }

    function _assertFill(Members memory before, uint256[] memory dry, Outcome memory o) internal {
        Members memory afterFill = _members();
        uint256[] memory slices;
        (slices, o.filled, o.growthPaid) = _slices(before, afterFill);
        _assertOneFraction(before, slices, dry, o.filled);
        o.reached = o.filled != 0;
        o.whole = afterFill.total == 0;
        for (uint256 k; k < slices.length; ++k) {
            if (afterFill.value[k] != 0) ++o.rested;
        }
        assertLe(
            o.growthPaid, o.funding + slices.length * DUST, "the fill paid more growth than the surplus and front fund"
        );
        if (!o.whole) {
            for (uint256 k; k < slices.length; ++k) {
                assertGt(afterFill.value[k], 0, "a member's unpaid value left the tick");
            }
        }
        _assertAgainstHands(o, slices.length);
        _check("after the fill of the shared tick");
        if (!o.within) return;
        if (o.swap) {
            assertLe(_gross(sideIs0), o.capBefore, "the swap's walls booked past the side cap they were sized on");
        } else {
            assertTrue(_withinCap(), "the fill pushed the side past its cap");
        }
    }

    function _assertOneFraction(Members memory before, uint256[] memory slices, uint256[] memory dry, uint256 filled)
        internal
        pure
    {
        for (uint256 k; k < slices.length; ++k) {
            assertEq(slices[k], dry[k], "the fill differs from its dry run");
            assertApproxEqAbs(
                slices[k],
                before.value[k].fullMulDiv(filled, before.total),
                DUST,
                "a member of the shared tick was filled at another fraction than the tick"
            );
        }
    }

    function _assertAgainstHands(Outcome memory o, uint256 n) internal view {
        uint256 tolerance = n * (4 * SLICE + _minToken()) + DUST;
        uint256 replayed = FixedPointMathLib.min(o.paidForward, o.paidBackward);
        if (replayed + tolerance < o.filled) o.replayGap = o.filled - replayed;
        o.boundsHold = _views().getLendBorrowBps() == 0;
        if (o.boundsHold) {
            assertApproxEqAbs(
                o.paidForward, o.filled, tolerance, "the members' pro-rata hand cancels pay other than the fill"
            );
            assertApproxEqAbs(
                o.paidBackward, o.filled, tolerance, "the reversed pro-rata hand cancels pay other than the fill"
            );
        }
        if (o.boundsHold && o.compared && o.reached && !o.whole) {
            assertLe(o.filled, o.best + tolerance, "the fill paid more than the best hand order");
            assertGe(o.filled + tolerance, o.worst, "the fill paid less than the worst hand order");
        }
    }

    function _restExitsInFull(bool timeFirst) internal returns (uint256 exited_) {
        if (timeFirst) {
            vm.warp(vm.getBlockTimestamp() + 12 days);
            pair.updateState();
        }
        _repayEveryDebt();
        for (uint256 k; k < memberIds.length; ++k) {
            uint256 resting = _value(memberIds[k]).value;
            if (resting == 0) continue;
            (bool ok, uint256 paid) = _tryCancel(k, 0);
            if (!ok) _explainRefusal(k);
            assertApproxEqAbs(paid, resting, 2, "a member's rest exited other than its value");
            ++exited_;
            _check("after a member's rest exits");
        }
    }

    function _explainRefusal(uint256 k) internal {
        bytes memory batch = OrderBook.batchOf(address(pair), memberIds[k]);
        bytes memory reason;
        vm.prank(memberOwners[k]);
        try pair.cancelOrder(memberIds[k], 0, true, address(0), batch) { }
        catch (bytes memory err) {
            reason = err;
        }
        fail(
            string.concat(
                "a member's unpaid rest cannot exit in full once funding returns: revert ",
                vm.toString(reason),
                " gross ",
                vm.toString(_gross(sideIs0)),
                " cap ",
                vm.toString(pair.committedSideCap(sideIs0)),
                " X ",
                vm.toString(_X(sideIs0))
            )
        );
    }

    function _run(Case memory c, Census memory s) internal {
        ++s.cases;
        emit log_named_uint("case lendBorrowBps", c.lendBorrowBps);
        emit log_named_uint("case token0 side", c.isToken0 ? 1 : 0);
        emit log_named_uint("case members", c.members);
        emit log_named_uint("case mode", c.mode);
        emit log_named_uint("case lent past the budget", c.pastBudget ? 1 : 0);
        emit log_named_uint("case funding bps", c.fundingBps);
        _build(c);
        Members memory m = _members();
        if (m.value.length < 2 && c.members >= 2) return;
        s.members += m.value.length;
        if (!c.isToken0) ++s.token1Cases;
        if (c.withNonLent) ++s.withNonLent;
        if (c.pastBudget) ++s.pastBudget;
        _fundTo(c.fundingBps);
        Outcome memory o = _fillAgainstHands(c.mode, _offer(c.mode, c.seed));
        if (o.refused) {
            ++s.refused;
            return;
        }
        if (c.mode == SWAP) ++s.swaps;
        if (c.mode == PART_OFFER) ++s.partialOffers;
        if (o.reached && !o.whole) ++s.cutShort;
        if (c.mode == SWAP && !o.crossed) ++s.swapsShortOfTheTick;
        if (o.compared && o.reached && !o.whole && !o.boundsHold && o.filled > o.best) {
            ++s.fillsAboveTheBestHandOrder;
            if (o.filled - o.best > s.largestExcessOverTheBestHandOrder) {
                s.largestExcessOverTheBestHandOrder = o.filled - o.best;
            }
        }
        if (o.compared && o.reached && !o.whole) {
            ++s.compared;
            if (o.best > o.filled && o.best - o.filled > s.worstBestGap) s.worstBestGap = o.best - o.filled;
            if (o.filled > o.worst && o.filled - o.worst > s.worstWorstGap) s.worstWorstGap = o.filled - o.worst;
        }
        s.exactReplays += o.exactReplays;
        s.replays += 2 * m.value.length;
        s.rested += o.rested;
        if (o.replayGap != 0) {
            ++s.replayShortfalls;
            if (o.replayGap > s.worstReplayShortfall) s.worstReplayShortfall = o.replayGap;
        }
        s.restExits += _restExitsInFull(c.timeBeforeRepay);
    }

    function _logCensus(Census memory s) internal {
        emit log_named_uint("cases", s.cases);
        emit log_named_uint("fills the trade machinery refused", s.refused);
        emit log_named_uint("members", s.members);
        emit log_named_uint("token1 cases", s.token1Cases);
        emit log_named_uint("swaps", s.swaps);
        emit log_named_uint("partial offers", s.partialOffers);
        emit log_named_uint("fills cut short by a budget", s.cutShort);
        emit log_named_uint("fills compared with both hand orders", s.compared);
        emit log_named_uint("largest best-hand-order excess over the fill (wei)", s.worstBestGap);
        emit log_named_uint("largest fill excess over the worst hand order (wei)", s.worstWorstGap);
        emit log_named_uint("cases with non-lent walls", s.withNonLent);
        emit log_named_uint("cases lent past the lend budget", s.pastBudget);
        emit log_named_uint("pro-rata hand replays", s.replays);
        emit log_named_uint("  exact", s.exactReplays);
        emit log_named_uint("members left resting by the fill", s.rested);
        emit log_named_uint("rests that exited in full once funded", s.restExits);
        emit log_named_uint("fills the pro-rata hand replay fell short of (lendBorrowBps > 0)", s.replayShortfalls);
        emit log_named_uint("  largest shortfall (wei)", s.worstReplayShortfall);
        emit log_named_uint("swaps that took less from the shared tick than a fillTick takes", s.swapsShortOfTheTick);
        emit log_named_uint("fills above the best hand order (lendBorrowBps > 0)", s.fillsAboveTheBestHandOrder);
        emit log_named_uint("  largest excess (wei)", s.largestExcessOverTheBestHandOrder);
    }

    function _rate(uint256 index) internal pure returns (uint16 bps_) {
        uint16[4] memory rates = [uint16(0), 1, 100, 10_000];
        bps_ = rates[index % 4];
    }

    function _case(uint256 index) internal pure returns (Case memory c_) {
        c_.curve = (index / 8) % 10;
        c_.lendBorrowBps = _rate(index);
        c_.isToken0 = (index / 3) % 2 == 0;
        c_.members = 2 + (index / 8 + index / 80) % 4;
        c_.seed = uint256(keccak256(abi.encode("shared lent tick", index)));
        c_.withNonLent = index % 3 != 1;
        c_.pastBudget = (index / 5) % 2 == 1;
        c_.fundingBps = 1000 + (index * 2711) % 8000;
        c_.mode = (index / 7) % 3;
        c_.timeBeforeRepay = index % 2 == 1;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSharedLentTickFillsProRataTest is SharedLentTickFixture {
    using FixedPointMathLib for uint256;

    function _concrete(bool isToken0, uint256 members, uint256 mode, uint16 lendBorrowBps)
        internal
        pure
        returns (Case memory c_)
    {
        c_.curve = 4;
        c_.lendBorrowBps = lendBorrowBps;
        c_.isToken0 = isToken0;
        c_.members = members;
        c_.seed = 0xC0FFEE;
        c_.fundingBps = 4000;
        c_.mode = mode;
    }

    function test_fillTick_token0TwoMemberTickCutShortByTheSurplus_paysBetweenTheTwoHandOrders() public {
        Census memory s;
        _run(_concrete(true, 2, WHOLE_OFFER, 0), s);
        _logCensus(s);
        assertEq(s.cutShort, 1, "the funding did not cut the fill short");
        assertEq(s.compared, 1, "the fill was not compared with both hand orders");
        assertEq(s.restExits, s.rested, "not every member's rest exited");
    }

    function test_fillTick_token1ThreeMemberTickCutShortByTheSurplus_paysBetweenTheTwoHandOrders() public {
        Census memory s;
        _run(_concrete(false, 3, WHOLE_OFFER, 0), s);
        _logCensus(s);
        assertEq(s.cutShort, 1, "the funding did not cut the fill short");
        assertEq(s.compared, 1, "the fill was not compared with both hand orders");
        assertEq(s.restExits, s.rested, "not every member's rest exited");
    }

    function test_swap_token0MultiWallSwapThroughAFourMemberTick_fillsEveryMemberAtOneFraction() public {
        Census memory s;
        Case memory c = _concrete(true, 4, SWAP, 0);
        c.withNonLent = true;
        _run(c, s);
        _logCensus(s);
        assertEq(s.swaps, 1, "the swap did not land");
        assertEq(s.cutShort, 1, "the swap did not cut the shared tick short");
        assertEq(s.restExits, s.rested, "not every member's rest exited");
    }

    function test_swap_token1MultiWallSwapThroughAFiveMemberTick_fillsEveryMemberAtOneFraction() public {
        Census memory s;
        Case memory c = _concrete(false, 5, SWAP, 0);
        c.withNonLent = true;
        c.timeBeforeRepay = true;
        _run(c, s);
        _logCensus(s);
        assertEq(s.swaps, 1, "the swap did not land");
        assertEq(s.cutShort, 1, "the swap did not cut the shared tick short");
        assertEq(s.restExits, s.rested, "not every member's rest exited");
    }

    function test_fillTick_fullLendBorrowRateLentPastTheBudget_fillsEveryMemberAtOneFraction() public {
        Census memory s;
        Case memory c = _concrete(true, 5, WHOLE_OFFER, 10_000);
        c.withNonLent = true;
        c.pastBudget = true;
        _run(c, s);
        _logCensus(s);
        assertEq(s.refused, 0, "the fill was refused");
        assertEq(s.restExits, s.rested, "not every member's rest exited");
    }

    function test_fillTick_partialOfferOnAThreeMemberTick_fillsEveryMemberAtOneFraction() public {
        Census memory s;
        _run(_concrete(false, 3, PART_OFFER, 100), s);
        _logCensus(s);
        assertEq(s.partialOffers, 1, "the offer did not land");
        assertEq(s.restExits, s.rested, "not every member's rest exited");
    }

    function test_fillTick_equalGrowthsOnBothTokens_payWhatEveryHandOrderPays() public {
        for (uint256 side; side < 2; ++side) {
            uint256 root = vm.snapshotState();
            Case memory c = _concrete(side == 0, 3, WHOLE_OFFER, 0);
            _open(c.curve, c.lendBorrowBps);
            sideIs0 = c.isToken0;
            sharedTick = sideIs0 ? _spotTick() - 2 : _spotTick() + 2;
            for (uint256 k; k < 3; ++k) {
                assertTrue(_join(address(uint160(0x5E20 + k)), (40e18 + k * 70e18) / (sideIs0 ? 1 : 2)), "no join");
            }
            _borrowToCap(sideIs0);
            vm.warp(vm.getBlockTimestamp() + 6 days);
            pair.stabilize();
            _fundTo(3000);
            Outcome memory o = _fillAgainstHands(WHOLE_OFFER, FILL_ALL);
            uint256 tolerance = 3 * (4 * SLICE + _minToken()) + DUST;
            assertTrue(o.reached && !o.whole, "the funding did not cut the fill short");
            assertApproxEqAbs(o.filled, o.best, tolerance, "the fill differs from the hand cancels on equal growths");
            assertApproxEqAbs(o.filled, o.worst, tolerance, "the fill differs from the reversed hand cancels");
            assertEq(_restExitsInFull(side == 1), 3, "not every member's rest exited");
            vm.revertToStateAndDelete(root);
            delete memberIds;
            delete memberOwners;
            delete debts;
        }
    }

    function test_fillTick_loneMemberOnBothTokens_paysItsLargestHandCancel() public {
        for (uint256 side; side < 2; ++side) {
            uint256 root = vm.snapshotState();
            Census memory s;
            Case memory c = _concrete(side == 0, 1, WHOLE_OFFER, 0);
            _build(c);
            _fundTo(5000);
            Outcome memory o = _fillAgainstHands(WHOLE_OFFER, FILL_ALL);
            assertTrue(o.reached && !o.whole, "the funding did not cut the fill short");
            assertApproxEqAbs(o.filled, o.best, 4 * SLICE + DUST, "the lone member's fill differs from its hand cancel");
            assertEq(o.best, o.worst, "a lone member has one hand order");
            s.restExits = _restExitsInFull(false);
            assertEq(s.restExits, 1, "the lone member's rest did not exit");
            vm.revertToStateAndDelete(root);
            delete memberIds;
            delete memberOwners;
            delete debts;
        }
    }

    function test_fillTick_aMemberThatHasNotGrown_isFilledAtTheTickFractionBelowBothHandOrders() public {
        Case memory c = _concrete(true, 2, WHOLE_OFFER, 0);
        c.lastUngrown = true;
        _build(c);
        Members memory m = _members();
        assertGt(m.value[0], m.principal[0], "the first member did not grow");
        assertLe(m.value[1], m.principal[1], "the last member grew");
        _fundTo(4000);
        uint256 x = _funding();
        uint256 grownFirst = _handSequence(_two(0, 1));
        uint256 ungrownFirst = _handSequence(_two(1, 0));
        Outcome memory o = _fillAgainstHands(WHOLE_OFFER, FILL_ALL);
        emit log_named_uint("fill", o.filled);
        emit log_named_uint("hand, grown member first", grownFirst);
        emit log_named_uint("hand, ungrown member first", ungrownFirst);
        assertTrue(o.reached && !o.whole, "the funding did not cut the fill short");
        _assertUngrownBelowBothOrders(m, x, grownFirst, ungrownFirst, o.filled);
        assertEq(_restExitsInFull(false), 2, "not every member's rest exited");
    }

    function _assertUngrownBelowBothOrders(
        Members memory m,
        uint256 x,
        uint256 grownFirst,
        uint256 ungrownFirst,
        uint256 filled
    ) internal view {
        uint256 gA = m.value[0] - m.principal[0];
        uint256 hand = m.value[1] + x.fullMulDiv(m.value[0], gA);
        uint256 tolerance = 2 * (4 * SLICE + _minToken()) + DUST + m.total / gA * DUST;
        assertApproxEqAbs(filled, x.fullMulDiv(m.total, gA), m.total / gA * DUST + DUST, "fill != X.V/gA");
        assertApproxEqAbs(filled + m.value[1].fullMulDiv(gA - x, gA), hand, tolerance, "fill != hand - b(1 - X/gA)");
        assertLt(filled, grownFirst, "the fill reached the grown-first hand order");
        assertLt(filled, ungrownFirst, "the fill reached the ungrown-first hand order");
        assertApproxEqAbs(grownFirst, hand, tolerance, "grown first != b + X.Va/gA");
        assertApproxEqAbs(ungrownFirst, hand, tolerance, "ungrown first != b + X.Va/gA");
    }

    function _two(uint256 a, uint256 b) internal pure returns (uint256[] memory v_) {
        v_ = new uint256[](2);
        (v_[0], v_[1]) = (a, b);
    }

    function test_fillTickAndSwap_sharedLentTickOnEveryCurveAndLendBorrowRate_fillsEveryMemberAtOneFraction() public {
        Census memory s;
        for (uint256 index; index < 80; ++index) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            _run(_case(index), s);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            delete memberIds;
            delete memberOwners;
            delete debts;
            nonLentId = 0;
        }
        _logCensus(s);
        assertLe(s.refused * 10, s.cases, "the trade machinery refused more than one fill in ten");
        assertGt(s.compared, 20, "too few fills were compared with both hand orders");
        assertGt(s.swaps, 10, "too few swaps landed");
        assertGt(s.token1Cases, 20, "too few token1 cases");
    }

    /// forge-config: default.fuzz.runs = 48
    /// forge-config: ci.fuzz.runs = 48
    function testFuzz_sharedLentTick_fillsEveryMemberAtOneFractionWithinTheFunding(
        uint256 curve,
        uint256 seed,
        uint256 members,
        uint256 fundingBps,
        uint256 knobs
    ) public {
        Case memory c;
        c.curve = curve % 10;
        c.lendBorrowBps = _rate(knobs >> 1);
        c.isToken0 = (knobs >> 3) & 1 == 0;
        c.members = bound(members, 2, 5);
        c.seed = seed;
        c.withNonLent = (knobs >> 4) & 1 == 0;
        c.pastBudget = (knobs >> 5) & 1 == 1;
        c.fundingBps = bound(fundingBps, 500, 9500);
        c.mode = (knobs >> 6) % 3;
        c.timeBeforeRepay = (knobs >> 8) & 1 == 1;
        Census memory s;
        _run(c, s);
        _logCensus(s);
    }
}
