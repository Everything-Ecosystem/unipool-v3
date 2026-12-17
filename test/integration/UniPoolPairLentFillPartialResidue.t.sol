// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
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
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract LentFillPartialResidueFixture is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint128 internal constant FILL_ALL = 1e30;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant CUT = 0;
    uint256 internal constant MEMBERS = 1;
    uint256 internal constant PAST_BUDGET = 2;
    uint256 internal constant UNDER = 3;
    uint256 internal constant CUT_TRIES = 48;
    uint256 internal constant HAND_REACH = 16;

    address internal supplier = address(0x5EED);

    bool internal side0;
    int24 internal wallTick;
    uint256[] internal ids;
    address[] internal owners;

    struct Tally {
        uint256 scenarios;
        uint256 edges;
        uint256 wholeAtEdge;
        uint256 partials;
        uint256 roomSpent;
        uint256 compared;
        uint256 samePay;
        uint256 roomCompared;
        uint256 roomSamePay;
        uint256 residues;
        uint256 maxResidue;
        uint256 underPrincipal;
        uint256 pastBudget;
        uint256 edgeAtCustody;
        uint256 clamped;
    }

    struct Wall {
        uint256 value;
        uint256 principal;
        uint256 custody;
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

    function _open(uint256 curve, uint16 lendBorrowBps, bool onToken0) internal {
        CurvePreset memory preset = CurvePresets.every()[curve];
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = preset.ann;
        config.curve.gamma = preset.gamma;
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
        side0 = onToken0;
        IUniPoolPair[] memory pairs = _pairs();
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setLendBorrowBps(lendBorrowBps, pairs);
        PairToken[] memory both = new PairToken[](2);
        both[0] = PairToken({ pair: p, isToken0: true });
        both[1] = PairToken({ pair: p, isToken0: false });
        factory.setLendFactor(20_000, both);
        emit log_string(preset.name);
    }

    function _setLendFactor(uint256 bps) internal {
        PairToken[] memory t = new PairToken[](1);
        t[0] = PairToken({ pair: _views(), isToken0: side0 });
        factory.setLendFactor(uint32(bps), t);
    }

    function _scale(uint256 amount) internal view returns (uint256 scaled_) {
        scaled_ = side0 ? amount : amount / 2;
    }

    function _sideToken() internal view returns (MockERC20 token_) {
        token_ = side0 ? token0 : token1;
    }

    function _inToken() internal view returns (MockERC20 token_) {
        token_ = side0 ? token1 : token0;
    }

    function _ledger() internal view returns (Ledger memory l_) {
        l_ = side0 ? pair.ledger0() : pair.ledger1();
    }

    function _lend(address who, uint256 amount) internal {
        _sideToken().mint(who, amount);
        vm.startPrank(who);
        _sideToken().approve(address(pair), type(uint256).max);
        pair.lendAssets(side0, uint128(amount), address(0));
        vm.stopPrank();
    }

    function _burnHalfTheLp() internal {
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        pair.burn(held / 2, lp);
    }

    function _liqTick(int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        tick_ = side0
            ? _views()
                .calcTickAtPrice(
                    (r1 * WAD) / r0, _views().getInterestMultiplier0(), _views().previewYieldAccumulator(true), true
                )
            : _views()
                .calcTickAtPrice(
                    (r0 * WAD) / r1, _views().getInterestMultiplier1(), _views().previewYieldAccumulator(false), true
                );
        tick_ += _views().getTickBuffer() + margin;
    }

    function _borrowOnce(uint256 amount, int16 margin) internal returns (bool ok_) {
        BorrowParams memory bp = BorrowParams({
            isToken0: side0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: _liqTick(margin), maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        _inToken().mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        _inToken().approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loans.push(id);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _totalBorrowed() internal view returns (uint256 borrowed_) {
        borrowed_ = side0 ? _views().getTotalBorrowed0() : _views().getTotalBorrowed1();
    }

    function _ladder(uint256 target) internal {
        for (uint256 j; j < 400 && _totalBorrowed() < target; ++j) {
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick(margin), side0);
            uint256 amount = FixedPointMathLib.min(target - _totalBorrowed(), FixedPointMathLib.min(onTick, inRange));
            if (amount < 1e16) continue;
            _borrowOnce(amount, margin);
        }
    }

    function _gross() internal view returns (uint256 gross_) {
        int256 front = _views().getFrontedYield(side0);
        gross_ = _totalBorrowed() + (front > 0 ? uint256(front) : 0);
    }

    function _withinCap() internal view returns (bool within_) {
        within_ = _gross() <= _views().getSideCap(side0);
    }

    function _headroom() internal view returns (uint256 headroom_) {
        headroom_ = _views().getSideCap(side0).zeroFloorSub(_gross());
    }

    function _borrowHeadroomTo(uint256 target) internal returns (bool ok_) {
        for (uint256 j; j < 60; ++j) {
            uint256 h = _headroom();
            if (h == target) return true;
            if (h < target) return false;
            uint256 gap = h - target;
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick(margin), side0);
            uint256 room = FixedPointMathLib.min(onTick, inRange);
            uint256 amount = gap <= room ? gap : (gap > 1e18 ? FixedPointMathLib.min(room, gap - 1e18) : 0);
            if (amount != 0) _borrowOnce(amount, margin);
        }
        ok_ = _headroom() == target;
    }

    function _findWallTick(uint256 size) internal returns (bool found_) {
        int24 spot = _spotTick();
        for (int24 k = 2; k <= 40; ++k) {
            int24 tick = side0 ? spot - k : spot + k;
            (uint256 room, uint256 roomInRange) = _views().getAvailableLentOrder(tick, side0);
            if (FixedPointMathLib.min(room, roomInRange) >= size) {
                wallTick = tick;
                return true;
            }
        }
    }

    function _placeLent(address who, uint256 size) internal {
        ids.push(_place(who, side0, uint128(size), wallTick, true));
        owners.push(who);
    }

    function _fillTick(uint128 amountIn) internal returns (uint256 out_, uint256 used_) {
        _inToken().mint(taker, amountIn);
        vm.startPrank(taker);
        _inToken().approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: side0, tick: wallTick, amountIn: amountIn, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            (out_, used_) = (out, used);
        } catch { }
        vm.stopPrank();
    }

    function _valueOf(uint256 id) internal view returns (uint256 value_) {
        value_ = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id).value;
    }

    function _restingSum() internal view returns (uint256 sum_) {
        for (uint256 i; i < ids.length; ++i) {
            sum_ += _valueOf(ids[i]);
        }
    }

    function _wall() internal view returns (Wall memory w_) {
        ExecBucket memory b = _views().getExecBucket(wallTick, side0);
        w_.value = SupplyIndex._toUnderlying(
            ExecMath._bucketResting(b.orderNormShares, b.remainingFactor), _ledger().supplyIndex
        );
        w_.principal = ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor);
        w_.custody = b.filledYieldValue;
    }

    function _uncounted() internal view returns (uint256 uncounted_) {
        Ledger memory l = _ledger();
        uint256 lent = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
        uncounted_ = lent - Availability._calcCountedLent(l.pricingReserve, _views().getLendFactor(side0), lent);
    }

    function _minTokenAmount() internal view returns (uint256 min_) {
        (uint128 min0, uint128 min1) = _views().getMinTokenAmounts();
        min_ = side0 ? min0 : min1;
    }

    function _cancelPasses(uint256 k, uint256 ask) internal returns (bool ok_, uint256 paid_) {
        uint256 snap = vm.snapshotState();
        vm.prank(owners[k]);
        try pair.cancelOrder(ids[k], ask, true, owners[k], OrderBook.batchOf(address(pair), ids[k])) returns (
            uint256 cancelled, bytes memory
        ) {
            (ok_, paid_) = (true, cancelled);
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _unlendOneShare() internal returns (bool ok_, bytes4 err_) {
        uint256 snap = vm.snapshotState();
        vm.prank(supplier);
        try pair.unlendShares(side0, 1, supplier) {
            ok_ = true;
        } catch (bytes memory reason) {
            if (reason.length >= 4) err_ = bytes4(reason);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _grownBase(uint256 curve, uint16 lendBorrowBps, bool onToken0) internal {
        _open(curve, lendBorrowBps, onToken0);
        _lend(supplier, _scale(500e18));
        _burnHalfTheLp();
        _ladder(_views().getSideCap(side0) * 6 / 10);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.stabilize();
    }

    function _repayEveryLoan() internal {
        for (uint256 j; j < loans.length; ++j) {
            LoanInfo memory loan = LoanBook.getLoan(IUniPoolPairViews(address(pair)), loans[j]);
            if (loan.owner == address(0)) continue;
            _sideToken().mint(borrower, uint256(loan.amount) * 10 + 1e21);
            RepayParams memory params = RepayParams({
                loanId: loans[j],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            });
            bytes memory batch = LoanBook.batchOf(address(pair), loans[j]);
            vm.startPrank(borrower);
            _sideToken().approve(address(pair), type(uint256).max);
            (,, bytes memory kept) = pair.repay(params, batch);
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            vm.stopPrank();
        }
        delete loans;
    }

    function _deeplyGrownBase(uint256 curve, uint16 lendBorrowBps, bool onToken0) internal {
        _open(curve, lendBorrowBps, onToken0);
        _lend(supplier, _scale(100e18));
        _burnHalfTheLp();
        _ladder(_views().getSideCap(side0) * 95 / 100);
        vm.warp(vm.getBlockTimestamp() + 3 * 365 days);
        pair.stabilize();
        _repayEveryLoan();
        _ladder(_views().getSideCap(side0) * 6 / 10);
        pair.stabilize();
    }

    function _cutToAResidue(bool underPrincipal) internal returns (bool cut_) {
        for (uint256 i; i < CUT_TRIES && !cut_; ++i) {
            uint256 snap = vm.snapshotState();
            _fillTick(uint128(1e18 + i * 7e16 + 13));
            Wall memory w = _wall();
            cut_ = (underPrincipal ? w.value < w.principal : w.value <= w.principal) && w.custody > w.value;
            if (cut_) vm.deleteStateSnapshot(snap);
            else vm.revertToStateAndDelete(snap);
        }
    }

    function _build(uint256 curve, uint16 lendBorrowBps, bool onToken0, uint256 kind) internal returns (bool built_) {
        if (kind == UNDER) _deeplyGrownBase(curve, lendBorrowBps, onToken0);
        else _grownBase(curve, lendBorrowBps, onToken0);
        if (!_findWallTick(_scale(kind == UNDER ? 30e18 : 100e18) + 7)) return false;
        if (kind == MEMBERS) {
            _placeLent(address(0x7001), _scale(33e18) + 1);
            _placeLent(address(0x7002), _scale(33e18) + 2);
            _placeLent(address(0x7003), _scale(34e18) + 5);
            _fillTick(3e18 + 1);
        } else {
            _placeLent(address(0x7001), _scale(kind == UNDER ? 30e18 : 100e18) + 7);
        }
        if (!_cutToAResidue(kind == UNDER)) return false;
        if (kind == PAST_BUDGET) {
            Ledger memory l = _ledger();
            uint256 lent = uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance;
            _setLendFactor((lent - _wall().value / 2) * BPS / l.pricingReserve);
        }
        _check("built");
        built_ = _withinCap();
    }

    function _fillAt(uint256 headroom) internal returns (bool set_, uint256 out_, bool whole_) {
        set_ = _borrowHeadroomTo(headroom) && _withinCap();
        if (!set_) return (false, 0, false);
        (out_,) = _fillTick(FILL_ALL);
        whole_ = _restingSum() == 0;
        _check("after a fill at the probed headroom");
        assertTrue(_withinCap(), "a lent fill left the side past its cap");
    }

    function _outAt(uint256 headroom) internal returns (bool set_, uint256 out_, bool whole_) {
        uint256 snap = vm.snapshotState();
        (set_, out_, whole_) = _fillAt(headroom);
        vm.revertToStateAndDelete(snap);
    }

    function _wholeEdge() internal returns (bool found_, uint256 edge_) {
        uint256 hi = _headroom();
        (bool set,, bool whole) = _outAt(hi);
        if (!set || !whole) return (false, 0);
        uint256 lo;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (set,, whole) = _outAt(mid);
            if (!set) return (false, 0);
            if (whole) hi = mid;
            else lo = mid;
        }
        (found_, edge_) = (true, hi);
    }

    function _clampEdge(uint256 edge, uint256 clamped) internal returns (uint256 at_) {
        uint256 lo;
        uint256 hi = edge - 1;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (bool set, uint256 out,) = _outAt(mid);
            if (!set) return 0;
            if (out >= clamped) hi = mid;
            else lo = mid;
        }
        at_ = hi;
    }

    function _handMember(uint256 fill) internal view returns (bool ok_, uint256 k_) {
        uint256 best;
        for (uint256 i; i < ids.length; ++i) {
            uint256 value = _valueOf(ids[i]);
            if (value > best) (best, k_) = (value, i);
        }
        ok_ = fill != 0 && best >= fill + _minTokenAmount();
    }

    function _logProbe(uint256 headroom, uint256 fill, uint256 floors, uint256 paid) internal {
        Wall memory w = _wall();
        emit log_named_uint("headroom", headroom);
        emit log_named_uint("  fill pays", fill);
        emit log_named_uint("  hand's floors", floors);
        emit log_named_uint("  hand pays", paid);
        emit log_named_uint("  wall value", w.value);
        emit log_named_uint("  wall principal", w.principal);
        emit log_named_uint("  wall custody", w.custody);
    }

    function _handBest(uint256 k, uint256 fill) internal returns (uint256 paid_) {
        (bool ok, uint256 paid) = _cancelPasses(k, fill);
        if (ok) {
            for (uint256 i = 1; i <= HAND_REACH; ++i) {
                (bool up, uint256 upPaid) = _cancelPasses(k, fill + i);
                if (!up) return paid;
                paid = upPaid;
            }
            fail("the hand cancel takes a slice far past the partial fill");
        }
        for (uint256 i = 1; i <= HAND_REACH && i < fill; ++i) {
            (ok, paid) = _cancelPasses(k, fill - i);
            if (ok) return paid;
        }
        fail("the hand cancel cannot take a slice near the partial fill");
    }

    function _comparePartial(uint256 headroom, uint256 fill, Tally memory t) internal {
        (bool ok, uint256 k) = _handMember(fill);
        if (!ok) return;
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), ids[k]);
        Wall memory w = _wall();
        uint256 floors = _ledger().supplyIndex.divUp(RAY) + 1;
        if (v.principal > v.value) floors += (fill * (v.principal - v.value)).divUp(v.principal);
        if (w.principal > w.value) floors += (fill * (w.principal - w.value)).divUp(w.principal);
        uint256 paid = _handBest(k, fill);
        if (paid != fill) _logProbe(headroom, fill, floors, paid);
        assertLe(paid, fill + 1, "the hand's largest slice pays past one wei over the partial fill");
        assertGe(paid + floors, fill, "the hand's largest slice pays past its floors under the partial fill");
        ++t.compared;
        if (paid == fill) ++t.samePay;
        if (fill < t.clamped) {
            assertLe(paid, fill, "the hand cancel pays more than a room-bound partial fill");
            ++t.roomCompared;
            if (paid == fill) ++t.roomSamePay;
        }
    }

    function _assertRoomSpent(bool openBefore) internal {
        (bool openAfter, bytes4 err) = _unlendOneShare();
        assertTrue(openBefore, "the side refused one lent share where a fill could take lent principal");
        assertFalse(openAfter, "a room-bound partial fill left lent exit room behind");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "the last share is refused for room");
    }

    function _probe(uint256 headroom, bool atEdge, Tally memory t) internal returns (uint256 out_) {
        uint256 root = vm.snapshotState();
        bool set = _borrowHeadroomTo(headroom) && _withinCap();
        if (set) {
            (bool openBefore,) = _unlendOneShare();
            uint256 state = vm.snapshotState();
            bool whole;
            (, out_, whole) = _fillAt(headroom);
            if (atEdge) {
                assertTrue(whole, "the whole-consume edge did not consume the wall whole");
                ++t.wholeAtEdge;
            } else {
                assertFalse(whole, "a fill under the whole-consume edge consumed the wall whole");
                ++t.partials;
                if (out_ != 0 && out_ < t.clamped) {
                    _assertRoomSpent(openBefore);
                    ++t.roomSpent;
                }
            }
            vm.revertToStateAndDelete(state);
            if (!atEdge) _comparePartial(headroom, out_, t);
        }
        vm.revertToStateAndDelete(root);
        if (!set && atEdge) fail("the whole-consume edge headroom could not be set again");
    }

    function _noteRegime(uint256 edge, uint16 lendBorrowBps, uint256 kind, Tally memory t) internal {
        uint256 root = vm.snapshotState();
        assertTrue(_borrowHeadroomTo(edge), "could not set the edge headroom");
        Wall memory w = _wall();
        uint256 uncounted = _uncounted();
        vm.revertToStateAndDelete(root);
        uint256 residue = w.custody.zeroFloorSub(FixedPointMathLib.min(w.value, w.principal));
        assertLe(w.value, w.principal, "regime: the wall is growth-free");
        assertGt(residue, 0, "regime: the wall carries a custody residue");
        ++t.residues;
        if (residue > t.maxResidue) t.maxResidue = residue;
        if (w.value < w.principal) ++t.underPrincipal;
        if (uncounted != 0) ++t.pastBudget;
        if (kind == PAST_BUDGET) assertGt(uncounted, 0, "regime: the lent total runs past the lend budget");
        if (lendBorrowBps == BPS && uncounted == 0) {
            assertEq(edge, w.custody, "the whole consume is admitted short of the custody it debits");
            ++t.edgeAtCustody;
        }
    }

    function _roomBoundProbes(uint256 edge, Tally memory t) internal {
        uint256 at = _clampEdge(edge, t.clamped);
        for (uint256 d = 1; d <= 8 && d < at; ++d) {
            _probe(at - d, false, t);
        }
    }

    function _edgeRun(uint256 curve, uint16 lendBorrowBps, bool onToken0, uint256 kind, Tally memory t) internal {
        uint256 root = vm.snapshotState();
        ++t.scenarios;
        if (_build(curve, lendBorrowBps, onToken0, kind)) {
            (bool found, uint256 edge) = _wholeEdge();
            if (found) {
                ++t.edges;
                _noteRegime(edge, lendBorrowBps, kind, t);
                t.clamped = 0;
                _probe(edge, true, t);
                t.clamped = _probe(edge - 1, false, t);
                for (uint256 d = 2; d <= 4 && d < edge; ++d) {
                    _probe(edge - d, false, t);
                }
                _roomBoundProbes(edge, t);
                for (uint256 j = 1; j < 8; ++j) {
                    _probe(edge * j / 8, false, t);
                }
            }
        }
        vm.revertToStateAndDelete(root);
        delete ids;
        delete owners;
    }

    function _logTally(string memory tag, Tally memory t) internal {
        emit log(tag);
        emit log_named_uint("  scenarios", t.scenarios);
        emit log_named_uint("  whole-consume edges found", t.edges);
        emit log_named_uint("  whole consumes at the edge", t.wholeAtEdge);
        emit log_named_uint("  partial fills probed", t.partials);
        emit log_named_uint("  room-bound partial fills that spent the room to the wei", t.roomSpent);
        emit log_named_uint("  partial fills compared with the hand cancel", t.compared);
        emit log_named_uint("  of which the hand pays what the fill pays", t.samePay);
        emit log_named_uint("  room-bound partial fills compared with the hand cancel", t.roomCompared);
        emit log_named_uint("  of which the hand pays what the fill pays", t.roomSamePay);
        emit log_named_uint("  edges whose wall carried a custody residue", t.residues);
        emit log_named_uint("  largest residue (wei)", t.maxResidue);
        emit log_named_uint("  edges whose wall read under its principal", t.underPrincipal);
        emit log_named_uint("  edges with lent principal past the lend budget", t.pastBudget);
        emit log_named_uint("  edges pinned at the custody mirror", t.edgeAtCustody);
    }

    function _assertTally(Tally memory t, uint256 kind) internal pure {
        assertGt(t.edges, 0, "no whole-consume edge was found");
        assertEq(t.wholeAtEdge, t.edges, "an edge did not consume the wall whole");
        assertEq(t.residues, t.edges, "regime: an edge's wall carried no custody residue");
        assertGt(t.roomSpent, 0, "regime: no room-bound partial fill");
        assertGt(t.compared, 0, "regime: no partial fill was compared with the hand cancel");
        if (kind == PAST_BUDGET) assertEq(t.pastBudget, t.edges, "regime: an edge had no lent past the budget");
        if (kind == UNDER) assertEq(t.underPrincipal, t.edges, "regime: an edge's wall read at its principal");
    }

    function _edgeMatrix(uint256 kind, uint16 lendBorrowBps) internal {
        Tally memory t;
        uint256 curves = CurvePresets.every().length;
        for (uint256 c; c < curves; ++c) {
            uint256 freePointer = FrameMemory.mark();
            _edgeRun(c, lendBorrowBps, true, kind, t);
            FrameMemory.release(freePointer);
            _edgeRun(c, lendBorrowBps, false, kind, t);
            FrameMemory.release(freePointer);
        }
        _logTally("growth-free lent walls around the whole-consume edge", t);
        _assertTally(t, kind);
    }

    function _compareSameSlice(uint256 fill, Tally memory t) internal {
        (bool ok, uint256 k) = _handMember(fill);
        if (!ok) return;
        (bool passes, uint256 paid) = _cancelPasses(k, fill);
        assertTrue(passes, "the hand cancel of the partial fill's slice is refused");
        if (paid != fill) _logProbe(0, fill, 0, paid);
        assertApproxEqAbs(paid, fill, 1, "the hand cancel of the partial fill's slice pays past one wei of it");
        ++t.compared;
        if (paid == fill) ++t.samePay;
    }

    function _zeroRateRun(uint256 curve, bool onToken0, uint256 kind, Tally memory t) internal {
        uint256 root = vm.snapshotState();
        ++t.scenarios;
        if (_build(curve, 0, onToken0, kind)) {
            uint256 snap = vm.snapshotState();
            (uint256 out, uint256 used) = _fillTick(FILL_ALL);
            bool whole = _restingSum() == 0;
            _check("after the whole fill at a zero lend-borrow rate");
            assertTrue(_withinCap(), "a lent fill left the side past its cap");
            vm.revertToStateAndDelete(snap);
            if (whole) {
                ++t.edges;
                ++t.wholeAtEdge;
                if (ids.length == 1) {
                    (bool passes, uint256 paid) = _cancelPasses(0, 0);
                    assertTrue(passes, "the whole hand cancel is refused where the fill takes the wall whole");
                    assertEq(paid, out, "the whole fill pays other than the whole hand cancel");
                }
            }
            for (uint256 j = 1; j < 8; ++j) {
                snap = vm.snapshotState();
                (out,) = _fillTick(uint128(used * j / 8));
                _check("after a part fill at a zero lend-borrow rate");
                assertTrue(_withinCap(), "a lent fill left the side past its cap");
                vm.revertToStateAndDelete(snap);
                ++t.partials;
                _compareSameSlice(out, t);
            }
        }
        vm.revertToStateAndDelete(root);
        delete ids;
        delete owners;
    }
}

abstract contract LentFillPartialResidueTest is LentFillPartialResidueFixture {
    function _defaultCurveEdge(bool onToken0, uint256 kind) internal {
        Tally memory t;
        _edgeRun(4, 10_000, onToken0, kind, t);
        _logTally("default curve, lendBorrowBps 10000", t);
        _assertTally(t, kind);
        assertEq(t.edges, 1, "regime: the wall reached its whole-consume edge");
        assertEq(t.edgeAtCustody, 1, "the edge was not pinned at the custody mirror");
    }

    function test_fillTick_partlyFilledOrderOnToken0_partialFillTakesTheRoomToTheWeiAndWholeConsumeKeepsTheResidue()
        public
    {
        _defaultCurveEdge(true, CUT);
    }

    function test_fillTick_multiMemberBucketOnToken1_partialFillTakesTheRoomToTheWeiAndWholeConsumeKeepsTheResidue()
        public
    {
        _defaultCurveEdge(false, MEMBERS);
    }

    function test_growthFreeEdgeMatrix_zeroLendBorrowBps_fillsWholeAndInPartAsTheHandCancels() public {
        Tally memory t;
        uint256 curves = CurvePresets.every().length;
        for (uint256 c; c < curves; ++c) {
            uint256 freePointer = FrameMemory.mark();
            _zeroRateRun(c, true, CUT, t);
            FrameMemory.release(freePointer);
            _zeroRateRun(c, false, CUT, t);
            FrameMemory.release(freePointer);
            _zeroRateRun(c, true, MEMBERS, t);
            FrameMemory.release(freePointer);
            _zeroRateRun(c, false, MEMBERS, t);
            FrameMemory.release(freePointer);
        }
        _logTally("growth-free lent walls at a zero lend-borrow rate", t);
        assertGt(t.edges, 0, "no wall filled whole at a zero lend-borrow rate");
        assertGt(t.compared, 0, "no part fill was compared with the hand cancel");
    }

    function test_growthFreeEdgeMatrix_partlyFilledOrder_lendBorrowAt1() public {
        _edgeMatrix(CUT, 1);
    }

    function test_growthFreeEdgeMatrix_partlyFilledOrder_lendBorrowAt100() public {
        _edgeMatrix(CUT, 100);
    }

    function test_growthFreeEdgeMatrix_partlyFilledOrder_lendBorrowAtFull() public {
        _edgeMatrix(CUT, 10_000);
    }

    function test_growthFreeEdgeMatrix_valuedUnderItsPrincipal_lendBorrowAt1() public {
        _edgeMatrix(UNDER, 1);
    }

    function test_growthFreeEdgeMatrix_valuedUnderItsPrincipal_lendBorrowAt100() public {
        _edgeMatrix(UNDER, 100);
    }

    function test_growthFreeEdgeMatrix_valuedUnderItsPrincipal_lendBorrowAtFull() public {
        _edgeMatrix(UNDER, 10_000);
    }

    function test_growthFreeEdgeMatrix_multiMemberBucket_lendBorrowAt1() public {
        _edgeMatrix(MEMBERS, 1);
    }

    function test_growthFreeEdgeMatrix_multiMemberBucket_lendBorrowAt100() public {
        _edgeMatrix(MEMBERS, 100);
    }

    function test_growthFreeEdgeMatrix_multiMemberBucket_lendBorrowAtFull() public {
        _edgeMatrix(MEMBERS, 10_000);
    }

    function test_growthFreeEdgeMatrix_lentPastTheBudget_lendBorrowAt1() public {
        _edgeMatrix(PAST_BUDGET, 1);
    }

    function test_growthFreeEdgeMatrix_lentPastTheBudget_lendBorrowAt100() public {
        _edgeMatrix(PAST_BUDGET, 100);
    }

    function test_growthFreeEdgeMatrix_lentPastTheBudget_lendBorrowAtFull() public {
        _edgeMatrix(PAST_BUDGET, 10_000);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillPartialResidueCurveModelTest is LentFillPartialResidueTest { }
