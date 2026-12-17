// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    InterestParams,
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
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairParkedExitFrontFixture } from "./UniPoolPairParkedExitFront.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

abstract contract SharedLentTickParkedFixture is UniPoolPairParkedExitFrontFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant SLICE = 1e9;
    uint256 internal constant DUST = 64;
    uint128 internal constant FILL_ALL = 10_000_000e18;
    uint256 internal constant LAST_JOIN = 60 days;
    uint256 internal constant JOIN_WINDOW = 40 days;
    uint128 internal constant PATIENT_LOAN = 50_000e18;
    int16 internal constant PATIENT_OFFSET = 420;
    uint128 internal constant FUNDING_LOAN = 400_000e18;
    /// @notice Where `_reopen` puts the dead loans: at `DEAD_OFFSET` the Curve model prices about 2,500 a tick on
    /// A 1000, γ 0.1, too little debt to park it.
    int16 internal constant REOPENED_DEAD_OFFSET = 60;

    struct Members {
        uint256[] value;
        uint256[] principal;
        uint256 total;
        uint256 growth;
        uint256 grown;
    }

    struct Outcome {
        bool refused;
        bool whole;
        bool within;
        bool compared;
        uint256 funding;
        uint256 filled;
        uint256 growthPaid;
        uint256 best;
        uint256 worst;
        uint256 paidForward;
        uint256 paidBackward;
        uint256 exactReplays;
        uint256 nonLentBefore;
        uint256 delivered;
    }

    struct Spec {
        uint256 seed;
        uint256 members;
        uint256 fundingBps;
        bool withNonLent;
        bool partialOffer;
    }

    struct Census {
        uint256 cases;
        uint256 parked;
        uint256 refused;
        uint256 members;
        uint256 fundingBound;
        uint256 partialOffers;
        uint256 withNonLent;
        uint256 compared;
        uint256 exactReplays;
        uint256 replays;
        uint256 restExits;
        uint256 worstBestGap;
        uint256 worstWorstGap;
    }

    int24 internal sharedTick;
    uint256[] internal memberIds;
    address[] internal memberOwners;
    uint256 internal nonLentId;
    address internal nonLentMaker = address(0xD0D0);
    LoanId internal patientLoan;
    int16 internal deadOffset = DEAD_OFFSET;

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

    function _reopen(uint256 curve, uint16 lendBorrowBps) internal {
        _reopenOnCurve(curve);
        deadOffset = REOPENED_DEAD_OFFSET;
        IUniPoolPair[] memory pairs = _pairs();
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _views(), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        factory.setLendFactor(170_000, tokens);
        factory.setLendBorrowBps(lendBorrowBps, pairs);
    }

    function _reopenOnCurve(uint256 index) internal {
        CurvePreset memory curve = CurvePresets.every()[index];
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        (uint128 genesis0, uint128 genesis1) = _genesis();
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = curve.ann;
        config.curve.gamma = curve.gamma;
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            _tier(),
            genesis0,
            genesis1,
            lp,
            atMinTickBuffer(factory, _tier(), config)
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        _rebuildGrid();
        emit log_string(curve.name);
    }

    function _rebuildGrid() internal {
        (uint64 lnBase,,, uint16 rangeSize) = _views().getTickGrid();
        tickGrid = TickMath._buildGrid(lnBase, rangeSize);
    }

    function _setLendBorrowBps(uint16 bps) internal {
        factory.setLendBorrowBps(bps, _pairs());
    }

    function _value(uint256 id) internal view returns (OrderValue memory v_) {
        v_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id);
    }

    function _join(address who, uint128 amount) internal returns (bool joined_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        try pair.placeOrder(true, sharedTick, amount, true, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            memberIds.push(id);
            memberOwners.push(who);
            joined_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _placeNonLent(uint128 amount) internal {
        token0.mint(nonLentMaker, amount);
        vm.startPrank(nonLentMaker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 id,, bytes memory batch) = pair.placeOrder(true, sharedTick, amount, false, address(0));
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        vm.stopPrank();
        nonLentId = id;
    }

    function _borrowToken0(uint128 amount, int16 offset) internal returns (LoanId id_) {
        int24 liqTick = _liqTick0(offset);
        (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(liqTick, true);
        amount = uint128(FixedPointMathLib.min(amount, FixedPointMathLib.min(onTick, inRange)));
        BorrowParams memory params;
        params.isToken0 = true;
        params.loanParams =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        params.owner = borrower;
        params.to = borrower;
        token1.mint(borrower, 50_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(params) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            id_ = id;
        } catch { }
        vm.stopPrank();
    }

    function _liqTick0(int16 offset) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        tick_ = _views()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _views().getInterestMultiplier0(), _views().previewYieldAccumulator(true), true
            ) + _views().getTickBuffer() + offset;
    }

    function _repayToken0(LoanId id) internal {
        LoanInfo memory loan = LoanBook.getLoan(IUniPoolPairViews(address(pair)), id);
        uint256 due = Repay._calcAmountToRepay(loan.scaledDebt, _views().getInterestMultiplier0());
        token0.mint(borrower, due + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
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

    function _parkWithMembers(uint256[] memory joinAfter, uint128[] memory sizes, uint128 nonLent, bool patient)
        internal
        returns (bool parked_)
    {
        _seedSupplies();
        sharedTick = _spotTick() - 20;
        if (!_join(address(0x5E00), sizes[0])) return false;
        if (nonLent != 0) _placeNonLent(nonLent);
        if (patient) patientLoan = _borrowToken0(PATIENT_LOAN, PATIENT_OFFSET);
        for (uint256 i; i < DEAD_TICKS; ++i) {
            _borrowToken0(DEAD_LOAN, deadOffset + int16(uint16(i)));
        }
        uint256 start = vm.getBlockTimestamp();
        for (uint256 k = 1; k < sizes.length; ++k) {
            vm.warp(start + joinAfter[k]);
            _join(address(uint160(0x5E00 + k)), sizes[k]);
        }
        vm.warp(start + PARKING_ACCRUAL);
        pair.updateState();
        pair.liquidate(type(uint256).max);
        pair.stabilize();
        parked_ = _fencedDoorParked();
        _check("parked with the shared tick");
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

    function _funding() internal returns (uint256 funding_) {
        int256 x = _X(true);
        funding_ = x > 0 ? uint256(x) : 0;
        if (!_fencedDoorParked()) funding_ += pair.frontableCeilingOf(true);
    }

    function _withinCap() internal view returns (bool within_) {
        Ledger memory l = pair.ledger0();
        within_ = uint256(l.totalBorrowed) + l.frontedYield <= pair.committedSideCap(true);
    }

    function _minToken() internal view returns (uint256 min_) {
        (min_,) = _views().getMinTokenAmounts();
    }

    function _drainSurplusTo(uint256 target) internal {
        if (_X(true) <= int256(target)) return;
        (, uint128 shares,) = _views().getSupplyPosition(exiting, true);
        uint256 lo;
        uint256 hi = shares;
        while (hi - lo > 1e9) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            vm.prank(exiting);
            bool ok;
            try pair.unlendShares(true, uint128(mid), address(0)) {
                ok = _X(true) >= int256(target);
            } catch { }
            vm.revertToStateAndDelete(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        if (lo == 0) return;
        vm.prank(exiting);
        pair.unlendShares(true, uint128(lo), address(0));
        _check("after the surplus drain");
    }

    function _tryCancel(uint256 k, uint256 ask) internal returns (bool ok_, uint256 paid_) {
        uint256 before = token0.balanceOf(memberOwners[k]);
        ok_ = _cashCancel(memberOwners[k], memberIds[k], ask);
        if (ok_) paid_ = token0.balanceOf(memberOwners[k]) - before;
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
            while (j > 0 && _before(m, order_[j], order_[j - 1]) == cheapestFirst) {
                (order_[j], order_[j - 1]) = (order_[j - 1], order_[j]);
                --j;
            }
        }
    }

    function _before(Members memory m, uint256 a, uint256 b) internal pure returns (bool cheaper_) {
        uint256 ga = m.value[a].zeroFloorSub(m.principal[a]);
        uint256 gb = m.value[b].zeroFloorSub(m.principal[b]);
        cheaper_ = ga * m.value[b] < gb * m.value[a];
    }

    function _fill(uint128 amountIn) internal returns (bool ok_, uint256 out_) {
        FillTickParams memory params;
        params.isToken0Out = true;
        params.tick = sharedTick;
        params.amountIn = amountIn;
        params.to = taker;
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(params) returns (uint128 out, uint128) {
            (ok_, out_) = (true, out);
        } catch { }
        vm.stopPrank();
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

    function _assertOneFraction(Members memory before, uint256[] memory slices, uint256 filled) internal pure {
        for (uint256 k; k < slices.length; ++k) {
            assertApproxEqAbs(
                slices[k],
                before.value[k].fullMulDiv(filled, before.total),
                DUST,
                "a member of the shared tick was filled at another fraction than the tick"
            );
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
        uint256 max = _handMax(k);
        assertGe(max + SLICE + DUST, slice, "a member cannot cancel by hand the slice the fill took from it");
        paid_ = _handTake(k, max);
    }

    function _fillAgainstHands(uint128 amountIn, bool compare) internal returns (Outcome memory o_) {
        Members memory before = _members();
        o_.funding = _funding();
        o_.within = _withinCap();
        o_.nonLentBefore = nonLentId == 0 ? 0 : _value(nonLentId).value;
        uint256 root = vm.snapshotState();
        uint256[] memory dry = _dryRun(amountIn, before);
        vm.revertToState(root);
        if (dry.length == 0) {
            vm.revertToStateAndDelete(root);
            o_.refused = true;
            return o_;
        }
        _handsBefore(compare && before.grown == before.value.length, before, dry, o_);
        vm.revertToStateAndDelete(root);
        bool landed;
        (landed, o_.delivered) = _fill(amountIn);
        assertTrue(landed, "the fill landed in its dry run only");
        _assertFill(before, dry, o_);
    }

    function _dryRun(uint128 amountIn, Members memory before) internal returns (uint256[] memory dry_) {
        (bool landed,) = _fill(amountIn);
        if (!landed) return dry_;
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
        for (uint256 k; k < slices.length; ++k) {
            assertEq(slices[k], dry[k], "the fill differs from its dry run");
        }
        _assertOneFraction(before, slices, o.filled);
        uint256 nonLentFilled = nonLentId == 0 ? 0 : o.nonLentBefore - _value(nonLentId).value;
        assertApproxEqAbs(
            o.delivered,
            o.filled + nonLentFilled,
            slices.length * DUST,
            "the fill delivered other than its members gave"
        );
        assertLe(
            o.growthPaid, o.funding + slices.length * DUST, "the fill paid more growth than the surplus and front fund"
        );
        o.whole = afterFill.total == 0;
        if (!o.whole) {
            for (uint256 k; k < slices.length; ++k) {
                assertGt(afterFill.value[k], 0, "a member's unpaid value left the tick");
            }
        }
        _assertAgainstHands(o, slices.length);
        _check("after the fill of the shared tick");
        if (o.within) assertTrue(_withinCap(), "the fill pushed the side past its cap");
    }

    function _assertAgainstHands(Outcome memory o, uint256 n) internal view {
        uint256 tolerance = n * (4 * SLICE + _minToken()) + DUST;
        assertApproxEqAbs(
            o.paidForward, o.filled, tolerance, "the members' pro-rata hand cancels pay other than the fill"
        );
        assertApproxEqAbs(
            o.paidBackward, o.filled, tolerance, "the reversed pro-rata hand cancels pay other than the fill"
        );
        if (o.compared && !o.whole) {
            assertLe(o.filled, o.best + tolerance, "the fill paid more than the best hand order");
            assertGe(o.filled + tolerance, o.worst, "the fill paid less than the worst hand order");
        }
    }

    function _restExitsInFull(string memory where) internal returns (uint256 exited_) {
        for (uint256 k; k < memberIds.length; ++k) {
            uint256 resting = _value(memberIds[k]).value;
            if (resting == 0) continue;
            (bool ok, uint256 paid) = _tryCancel(k, 0);
            if (!ok) _explainRefusal(k, where);
            assertApproxEqAbs(paid, resting, 2, string.concat("a member's rest exited other than its value @", where));
            ++exited_;
            _check(string.concat("after a member's rest exits @", where));
        }
    }

    function _explainRefusal(uint256 k, string memory where) internal {
        bytes memory batch = OrderBook.batchOf(address(pair), memberIds[k]);
        bytes memory reason;
        vm.prank(memberOwners[k]);
        try pair.cancelOrder(memberIds[k], 0, true, address(0), batch) { }
        catch (bytes memory err) {
            reason = err;
        }
        Ledger memory l = pair.ledger0();
        fail(
            string.concat(
                "a member's unpaid rest cannot exit in full once funding returns @",
                where,
                " revert ",
                vm.toString(reason),
                " gross ",
                vm.toString(uint256(l.totalBorrowed) + l.frontedYield),
                " cap ",
                vm.toString(pair.committedSideCap(true)),
                " X ",
                vm.toString(_X(true)),
                " parked ",
                vm.toString(_fencedDoorParked())
            )
        );
    }

    function _fundByRepay() internal {
        if (LoanId.unwrap(patientLoan) != 0) {
            _repayToken0(patientLoan);
            _healBacklog();
        } else {
            _healBacklog();
            LoanId fresh = _borrowToken0(FUNDING_LOAN, PATIENT_OFFSET);
            vm.warp(vm.getBlockTimestamp() + LIVE_ACCRUAL);
            if (LoanId.unwrap(fresh) != 0) _repayToken0(fresh);
        }
        _check("after the funding returns");
    }

    function _healBacklog() internal {
        for (uint256 amount = 3_000_000e18; amount >= 30_000e18; amount /= 2) {
            if (_trySwapToken0In(uint128(amount))) break;
        }
        vm.warp(vm.getBlockTimestamp() + IUniPoolPair(address(pair)).getPriceDecay());
        vm.roll(vm.getBlockNumber() + 1);
        while (pair.liquidate(type(uint256).max).liquidatedTicks0 != 0) { }
        _check("after the backlog is liquidated");
    }

    function _trySwapToken0In(uint128 amountIn) internal returns (bool ok_) {
        SwapParams memory params;
        params.amountIn = amountIn;
        params.to = taker;
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        try pair.swap(params) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _clear() internal {
        delete memberIds;
        delete memberOwners;
        nonLentId = 0;
        patientLoan = LoanId.wrap(0);
    }

    function _two(uint256 a, uint256 b) internal pure returns (uint256[] memory v_) {
        v_ = new uint256[](2);
        (v_[0], v_[1]) = (a, b);
    }

    function _twoSizes(uint128 a, uint128 b) internal pure returns (uint128[] memory v_) {
        v_ = new uint128[](2);
        (v_[0], v_[1]) = (a, b);
    }

    function _scenario(uint256 seed, uint256 n)
        internal
        pure
        returns (uint256[] memory joinAfter_, uint128[] memory sizes_)
    {
        joinAfter_ = new uint256[](n);
        sizes_ = new uint128[](n);
        for (uint256 k; k < n; ++k) {
            uint256 w = uint256(keccak256(abi.encode(seed, k)));
            sizes_[k] = uint128(20_000e18 + w % 130_000e18);
            joinAfter_[k] = k == 0 ? 0 : (w >> 128) % (JOIN_WINDOW + 1);
        }
        for (uint256 i = 2; i < n; ++i) {
            uint256 j = i;
            while (j > 1 && joinAfter_[j] < joinAfter_[j - 1]) {
                (joinAfter_[j], joinAfter_[j - 1]) = (joinAfter_[j - 1], joinAfter_[j]);
                --j;
            }
        }
    }

    function _spec(uint256 seed, uint256 members, uint256 fundingBps, bool withNonLent, bool partialOffer)
        internal
        pure
        returns (Spec memory spec_)
    {
        spec_ = Spec({
            seed: seed, members: members, fundingBps: fundingBps, withNonLent: withNonLent, partialOffer: partialOffer
        });
    }

    function _runCase(Spec memory spec, Census memory c) internal {
        ++c.cases;
        if (!_parkSpec(spec)) return;
        ++c.parked;
        Members memory m = _members();
        c.members += m.value.length;
        if (spec.withNonLent) ++c.withNonLent;
        _drainSurplusTo(m.growth.fullMulDiv(spec.fundingBps, 10_000));
        uint128 amountIn = spec.partialOffer ? _partOfTheWholeOffer(spec.seed) : FILL_ALL;
        bool partialOffer = amountIn != FILL_ALL;
        if (partialOffer) ++c.partialOffers;
        Outcome memory o = _fillAgainstHands(amountIn, !partialOffer);
        if (o.refused) {
            ++c.refused;
            return;
        }
        _census(o, partialOffer, m.value.length, c);
        _fundByRepay();
        c.restExits += _restExitsInFull("the matrix");
    }

    function _parkSpec(Spec memory spec) internal returns (bool parked_) {
        (uint256[] memory joinAfter, uint128[] memory sizes) = _scenario(spec.seed, spec.members);
        parked_ = _parkWithMembers(
            joinAfter, sizes, spec.withNonLent ? uint128(10_000e18 + spec.seed % 70_000e18) : 0, true
        );
    }

    function _census(Outcome memory o, bool partialOffer, uint256 n, Census memory c) internal pure {
        if (!partialOffer && !o.whole) ++c.fundingBound;
        if (o.compared && !o.whole) {
            ++c.compared;
            if (o.best > o.filled && o.best - o.filled > c.worstBestGap) c.worstBestGap = o.best - o.filled;
            if (o.filled > o.worst && o.filled - o.worst > c.worstWorstGap) c.worstWorstGap = o.filled - o.worst;
        }
        c.exactReplays += o.exactReplays;
        c.replays += 2 * n;
    }

    function _partOfTheWholeOffer(uint256 seed) internal view returns (uint128 amountIn_) {
        amountIn_ = FILL_ALL;
        try _views().quoteFillTick(true, sharedTick, FILL_ALL) returns (uint128, uint128 used) {
            uint256 part = uint256(used) * (1 + seed % 3) / 4;
            if (part != 0) amountIn_ = uint128(part);
        } catch { }
    }

    function _logCensus(Census memory c) internal {
        emit log_named_uint("cases", c.cases);
        emit log_named_uint("parked cases", c.parked);
        emit log_named_uint("fills the trade machinery refused", c.refused);
        emit log_named_uint("members", c.members);
        emit log_named_uint("whole offers the funding cut short", c.fundingBound);
        emit log_named_uint("partial offers", c.partialOffers);
        emit log_named_uint("cases with a non-lent maker on the tick", c.withNonLent);
        emit log_named_uint("fills compared with both hand orders", c.compared);
        emit log_named_uint("largest best-hand-order excess over the fill (wei)", c.worstBestGap);
        emit log_named_uint("largest fill excess over the worst hand order (wei)", c.worstWorstGap);
        emit log_named_uint("pro-rata hand replays", c.replays);
        emit log_named_uint("  exact", c.exactReplays);
        emit log_named_uint("rests that exited in full once funded", c.restExits);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSharedLentTickFillsProRataParkedTest is SharedLentTickParkedFixture {
    using FixedPointMathLib for uint256;

    function test_fillTick_parkedTwoMemberTick_paysTheWorkedExampleBetweenTheTwoHandOrders() public {
        assertTrue(_parkWithMembers(_two(0, LAST_JOIN), _twoSizes(LENT_WALL, LENT_WALL), 0, false), "not parked");
        Members memory m = _members();
        uint256 gA = m.value[0] - m.principal[0];
        uint256 gB = m.value[1] - m.principal[1];
        assertGt(gA, gB, "the older member grew no more than the younger one");
        _drainSurplusTo(gB + gA / 4);
        uint256 x = _funding();
        assertEq(x, uint256(_X(true)), "the parked side fronts");
        Outcome memory o = _fillAgainstHands(FILL_ALL, true);
        assertFalse(o.refused, "the fill was refused");
        emit log_named_uint("fill", o.filled);
        emit log_named_uint("hand, younger then older", o.best);
        emit log_named_uint("hand, older then younger", o.worst);
        assertApproxEqAbs(o.filled, x.fullMulDiv(m.total, m.growth), m.total / m.growth * DUST, "fill != X.V/g");
        assertApproxEqAbs(
            o.best,
            m.value[1] + (x - gB).fullMulDiv(m.value[0], gA),
            4 * SLICE,
            "younger first != b + gB + (X - gB).Va/gA"
        );
        assertApproxEqAbs(o.worst, x.fullMulDiv(m.value[0], gA), 4 * SLICE, "older first != X.Va/gA");
        assertApproxEqAbs(o.filled, 120_015.5e18, 0.01e18, "the worked example's fill moved");
        assertApproxEqAbs(o.best, 132_775.88e18, 0.01e18, "the worked example's best hand order moved");
        assertApproxEqAbs(o.worst, 103_695.84e18, 0.01e18, "the worked example's worst hand order moved");
        assertLt(o.filled, o.best, "the fill reached the best hand order");
        assertGt(o.filled, o.worst, "the fill fell to the worst hand order");
        assertApproxEqAbs(o.growthPaid, x, m.value.length * DUST, "the fill left funded growth unpaid");
        _fundByRepay();
        assertEq(_restExitsInFull("the worked example"), 2, "not every member's rest exited");
    }

    function test_fillTick_parkedTickOfEqualGrowths_paysWhatEveryHandOrderPays() public {
        uint256[] memory joins = new uint256[](3);
        uint128[] memory sizes = new uint128[](3);
        (sizes[0], sizes[1], sizes[2]) = (LENT_WALL, 40_000e18, 140_000e18);
        assertTrue(_parkWithMembers(joins, sizes, 0, false), "not parked");
        Members memory m = _members();
        _drainSurplusTo(m.growth / 3);
        Outcome memory o = _fillAgainstHands(FILL_ALL, true);
        assertFalse(o.refused, "the fill was refused");
        uint256 tolerance = 3 * (4 * SLICE + _minToken()) + DUST;
        assertFalse(o.whole, "the funding did not cut the fill short");
        assertApproxEqAbs(o.filled, o.best, tolerance, "the fill differs from the hand cancels on equal growths");
        assertApproxEqAbs(
            o.filled, o.worst, tolerance, "the fill differs from the reversed hand cancels on equal growths"
        );
        _fundByRepay();
        assertEq(_restExitsInFull("equal growths"), 3, "not every member's rest exited");
    }

    function test_fillTick_parkedLoneMember_paysItsLargestHandCancel() public {
        uint256[] memory joins = new uint256[](1);
        uint128[] memory sizes = new uint128[](1);
        sizes[0] = LENT_WALL;
        assertTrue(_parkWithMembers(joins, sizes, 0, false), "not parked");
        Members memory m = _members();
        _drainSurplusTo(m.growth / 2);
        Outcome memory o = _fillAgainstHands(FILL_ALL, true);
        assertFalse(o.refused, "the fill was refused");
        assertFalse(o.whole, "the funding did not cut the fill short");
        assertApproxEqAbs(o.filled, o.best, 4 * SLICE + DUST, "the lone member's fill differs from its hand cancel");
        assertEq(o.best, o.worst, "a lone member has one hand order");
        _fundByRepay();
        assertEq(_restExitsInFull("a lone member"), 1, "the lone member's rest did not exit");
    }

    function test_fillTick_parkedFiveMemberTickWithANonLentMaker_fillsEveryMemberAtOneFraction() public {
        Census memory c;
        _runCase(_spec(7, 5, 3000, true, false), c);
        _logCensus(c);
        assertEq(c.parked, 1, "not parked");
        assertEq(c.fundingBound, 1, "the funding did not cut the fill short");
        assertEq(c.compared, 1, "the fill was not compared with the hand orders");
        assertEq(c.members, 5, "not every member joined");
        assertEq(c.restExits, 5, "not every member's rest exited");
    }

    function test_fillTick_parkedPartialOffer_fillsEveryMemberAtOneFraction() public {
        Census memory c;
        _runCase(_spec(11, 3, 6000, true, true), c);
        _logCensus(c);
        assertEq(c.parked, 1, "not parked");
        assertEq(c.partialOffers, 1, "the offer was not partial");
    }

    function test_fillTick_parkedSharedTickOnEveryCurveAndLendBorrowRate_fillsEveryMemberAtOneFraction() public {
        Census memory c;
        uint256 cases = CurvePresets.every().length * 8;
        for (uint256 index; index < cases; ++index) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            _matrixCase(index, c);
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
            _clear();
        }
        _logCensus(c);
        assertGe(c.parked * 4, c.cases * 3, "fewer than three cases in four parked");
        assertLe(c.refused * 3, c.parked, "the trade machinery refused more than one fill in three");
        assertGe(c.compared * 3, c.cases, "fewer than one fill in three was compared with both hand orders");
    }

    function _matrixCase(uint256 index, Census memory c) internal {
        uint16[4] memory rates = [uint16(0), 1, 100, 10_000];
        _reopen(index / 8, rates[index % 4]);
        _runCase(
            _spec(index * 7919 + 13, 2 + (index / 8) % 4, 1000 + (index * 2711) % 8000, index % 3 == 0, index % 5 == 4),
            c
        );
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_fillTick_parkedSharedTick_fillsEveryMemberAtOneFractionWithinTheFunding(
        uint256 seed,
        uint256 members,
        uint256 fundingBps,
        uint256 lendBorrow,
        bool withNonLent,
        bool partialOffer
    ) public {
        uint16[4] memory rates = [uint16(0), 1, 100, 10_000];
        _setLendBorrowBps(rates[lendBorrow % 4]);
        Census memory c;
        _runCase(_spec(seed, bound(members, 2, 5), bound(fundingBps, 500, 9500), withNonLent, partialOffer), c);
        _logCensus(c);
        vm.assume(c.parked == 1);
    }
}
