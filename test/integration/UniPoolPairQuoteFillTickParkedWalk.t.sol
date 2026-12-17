// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanParams,
    OrderValue,
    PairCreationConfig,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { MAX_X, MIN_X, MIN_X_RATIO } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract QuoteFillTickParkedWalkFixture is UniPoolPairAvailabilityFixture, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint128 internal constant FILL_ALL = 1e30;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant DEFAULT_CURVE = 4;
    uint256 internal constant PLAN_RATIO_WAD = 1.8e14;
    uint256 internal constant GATE_RATIO_WAD = 3e13;
    uint256 internal constant GROWTH_WARP = 7 days;
    uint256 internal constant PLAN_WARP = 1 days;
    uint16 internal constant WIDE_BORROW_LIMIT_BPS = 9999;

    struct Wall {
        uint256 id;
        int24 tick;
        bool lent;
    }

    struct Census {
        uint256 walls;
        uint256 grownLent;
        uint256 boundByThePark;
    }

    Wall[] internal walls;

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

    function _token(bool isToken0) internal view returns (MockERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _open(uint256 curveIndex, bool grown) internal {
        CurvePreset memory curve = CurvePresets.every()[curveIndex];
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
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        PairToken[] memory both = new PairToken[](2);
        both[0] = PairToken({ pair: p, isToken0: true });
        both[1] = PairToken({ pair: p, isToken0: false });
        factory.setLendFactor(20_000, both);
        if (!grown) {
            factory.setInterestRates(
                InterestParams({
                    protocolInterestFeePips: 0,
                    optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
                    interestRateBaseBps: 0,
                    interestRateOptimalBps: 0,
                    interestRateAddBps: 0
                }),
                both
            );
        }
        emit log_string(curve.name);
    }

    function _reserveOf(bool isX0) internal view returns (uint256 reserve_) {
        reserve_ = isX0 ? pair.ledger0().pricingReserve : pair.ledger1().pricingReserve;
    }

    function _borrowedOf(bool isX0) internal view returns (uint256 borrowed_) {
        borrowed_ = isX0 ? _views().getTotalBorrowed0() : _views().getTotalBorrowed1();
    }

    function _liqTick(bool isX0, int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        tick_ = _views()
            .calcTickAtPrice(
                isX0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1,
                isX0 ? _views().getInterestMultiplier0() : _views().getInterestMultiplier1(),
                _views().previewYieldAccumulator(isX0),
                true
            ) + _views().getTickBuffer() + margin;
    }

    function _tryBorrow(bool isX0, uint256 amount, int16 margin) internal {
        BorrowParams memory bp = BorrowParams({
            isToken0: isX0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: _liqTick(isX0, margin), maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        MockERC20 collateral = _token(!isX0);
        collateral.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loans.push(id);
        } catch { }
        vm.stopPrank();
    }

    function _oneTickLoan(bool isX0) internal returns (bool opened_) {
        for (int16 m = 1; m < 24 && !opened_; ++m) {
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick(isX0, m), isX0);
            uint256 amount = FixedPointMathLib.min(_reserveOf(isX0) * 3 / 10, FixedPointMathLib.min(onTick, inRange));
            if (amount < 1e18) continue;
            _tryBorrow(isX0, amount, m);
            opened_ = _borrowedOf(isX0) != 0;
        }
    }

    function _trySwap(bool isToken0Out, uint128 amountIn) internal returns (bool ok_, bytes memory ret_) {
        MockERC20 tin = _token(!isToken0Out);
        MockERC20 tout = _token(isToken0Out);
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ok_ = true;
            ret_ = abi.encode(uint128(tout.balanceOf(taker) - before));
        } catch (bytes memory reason) {
            ret_ = reason;
        }
        vm.stopPrank();
    }

    function _postWalkRatioWad(bool isX0) internal view returns (uint256 ratio_) {
        (,, uint256 priceScale,,,) = _views().getCurveParams();
        uint256 residual = _reserveOf(isX0).zeroFloorSub(_borrowedOf(isX0));
        uint256 other = _reserveOf(!isX0);
        ratio_ = isX0
            ? residual.fullMulDiv(WAD, other.fullMulDiv(priceScale, WAD))
            : residual.fullMulDiv(priceScale, WAD).fullMulDiv(WAD, other);
    }

    function _priceable(uint256 r0, uint256 r1) internal view returns (bool priceable_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 precision0, uint64 precision1) =
            _views().getCurveParams();
        uint256 value0 = r0 * precision0;
        uint256 value1 = (r1 * precision1).fullMulDiv(priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return false;
        (, priceable_) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
    }

    function _drainToRatio(bool isX0, uint256 targetWad) internal {
        uint128 lo;
        uint128 hi = 1_000_000e18;
        for (uint256 i; i < 96 && hi - lo > 1; ++i) {
            uint128 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            (bool ok,) = _trySwap(isX0, mid);
            uint256 ratio = ok ? _postWalkRatioWad(isX0) : 0;
            vm.revertToStateAndDelete(snap);
            if (ok && ratio >= targetWad) lo = mid;
            else hi = mid;
        }
        (bool drained,) = _trySwap(isX0, lo);
        assertTrue(drained, "the drain did not swap");
    }

    function _wallTick(bool isX0, int24 away) internal view returns (int24 tick_) {
        tick_ = isX0 ? _spotTick() - away : _spotTick() + away;
    }

    function _placeLent(bool isX0, uint256 size, int24 away) internal {
        int24 tick = _wallTick(isX0, away);
        (uint256 room, uint256 roomR) = _views().getAvailableLentOrder(tick, isX0);
        uint256 placed = FixedPointMathLib.min(size, FixedPointMathLib.min(room, roomR));
        if (placed < 1e17) return;
        walls.push(Wall({ id: _place(maker, isX0, uint128(placed), tick, true), tick: tick, lent: true }));
    }

    function _placeWalls(bool isX0) internal {
        _placeLent(isX0, 5e18, 2);
        _placeLent(isX0, 40e18, 3);
        walls.push(
            Wall({ id: _place(maker2, isX0, 30e18, _wallTick(isX0, 4), false), tick: _wallTick(isX0, 4), lent: false })
        );
        _placeLent(isX0, 150e18, 5);
    }

    function _build(uint256 curveIndex, bool isX0, bool grown, uint256 drainRatioWad, uint256 warp)
        internal
        returns (bool built_)
    {
        _open(curveIndex, grown);
        if (!_oneTickLoan(isX0)) return false;
        if (drainRatioWad != 0) _drainToRatio(isX0, drainRatioWad);
        factory.setBorrowLimitBps(WIDE_BORROW_LIMIT_BPS, _pairs());
        _placeWalls(isX0);
        vm.warp(vm.getBlockTimestamp() + warp);
        pair.updateState();
        _check("built state");
        built_ = true;
    }

    function _theWalkParks(bool isX0) internal returns (bool parks_, bool settledNothing_) {
        uint256 snap = vm.snapshotState();
        (uint256 live0, uint256 live1) = LiveLoans.count(IUniPoolPairViews(address(pair)));
        (uint256 reserve0, uint256 reserve1) = (pair.ledger0().pricingReserve, pair.ledger1().pricingReserve);
        pair.stabilize();
        (uint256 after0, uint256 after1) = LiveLoans.count(IUniPoolPairViews(address(pair)));
        settledNothing_ = after0 == live0 && after1 == live1 && pair.ledger0().pricingReserve == reserve0
            && pair.ledger1().pricingReserve == reserve1;
        (bool ok, bytes memory reason) = _trySwap(isX0, 1e15);
        parks_ = !ok && reason.length == 4 && bytes4(reason) == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        vm.revertToStateAndDelete(snap);
    }

    function _thePlanRefusesTheWalk(bool isX0) internal view returns (bool refuses_) {
        uint256 residual = _reserveOf(isX0).zeroFloorSub(_borrowedOf(isX0));
        refuses_ = _postWalkRatioWad(isX0) >= MIN_X_RATIO
            && !(isX0 ? _priceable(residual, _reserveOf(false)) : _priceable(_reserveOf(true), residual));
    }

    function _quote(bool isX0, int24 tick) internal view returns (bytes memory quoted_) {
        try _views().quoteFillTick(isX0, tick, FILL_ALL) returns (uint128 out, uint128 used) {
            quoted_ = abi.encode(out, used);
        } catch (bytes memory reason) {
            quoted_ = reason;
        }
    }

    function _fill(bool isX0, int24 tick) internal returns (bytes memory executed_) {
        MockERC20 tin = _token(!isX0);
        tin.mint(taker, FILL_ALL);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isX0, tick: tick, amountIn: FILL_ALL, amountOut: 0, to: taker })
        ) returns (
            uint128 out, uint128 used
        ) {
            executed_ = abi.encode(out, used);
        } catch (bytes memory reason) {
            executed_ = reason;
        }
        vm.stopPrank();
    }

    function _assertEachWallFillsAsQuoted(bool isX0, Census memory c) internal {
        for (uint256 k; k < walls.length; ++k) {
            Wall memory w = walls[k];
            OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), w.id);
            uint256 snap = vm.snapshotState();
            bytes memory quoted = _quote(isX0, w.tick);
            bytes memory executed = _fill(isX0, w.tick);
            assertEq(executed, quoted, "quoteFillTick != fillTick");
            _check("after a quoted fillTick");
            ++c.walls;
            if (w.lent && v.value > v.principal) {
                ++c.grownLent;
                if (executed.length != 64 || abi.decode(executed, (uint128)) < v.value) ++c.boundByThePark;
            }
            vm.revertToStateAndDelete(snap);
        }
    }

    function _assertTheSwapIntoTheSideMatchesItsQuotes(bool isX0) internal {
        uint256 snap = vm.snapshotState();
        (uint128 quotedOut,,,) = _views().quoteAmountOut(!isX0, 1e18);
        (bool ok, bytes memory delivered) = _trySwap(!isX0, 1e18);
        assertTrue(ok, "the swap into the parked side was refused");
        assertEq(abi.decode(delivered, (uint128)), quotedOut, "quoteAmountOut != swap");
        _check("after the swap into the parked side");
        vm.revertToStateAndDelete(snap);
        snap = vm.snapshotState();
        (uint128 quotedIn, uint128 quotedDelivered) = _views().quoteAmountIn(!isX0, quotedOut / 2);
        (ok, delivered) = _trySwap(!isX0, quotedIn);
        assertTrue(ok, "the exact-out swap into the parked side was refused");
        assertEq(abi.decode(delivered, (uint128)), quotedDelivered, "quoteAmountIn's delivered output != swap");
        _check("after the exact-out swap into the parked side");
        vm.revertToStateAndDelete(snap);
    }

    function _parkedWalk(uint256 curveIndex, bool isX0, bool grown, uint256 ratioWad, uint256 warp, Census memory c)
        internal
        returns (bool reached_)
    {
        uint256 root = vm.snapshotState();
        reached_ = _build(curveIndex, isX0, grown, ratioWad, warp);
        if (reached_ && ratioWad == PLAN_RATIO_WAD) reached_ = _thePlanRefusesTheWalk(isX0);
        if (reached_) {
            (bool parks, bool settledNothing) = _theWalkParks(isX0);
            reached_ = parks && settledNothing;
        }
        if (reached_) {
            _assertEachWallFillsAsQuoted(isX0, c);
            _assertTheSwapIntoTheSideMatchesItsQuotes(isX0);
        }
        vm.revertToStateAndDelete(root);
    }

    function _unparkedWalk(uint256 curveIndex, bool isX0, Census memory c) internal returns (bool reached_) {
        uint256 root = vm.snapshotState();
        reached_ = _build(curveIndex, isX0, true, 0, GROWTH_WARP);
        if (reached_) {
            (bool parks, bool settledNothing) = _theWalkParks(isX0);
            assertFalse(parks, "the walk parks a side whose loan is not due");
            assertTrue(settledNothing, "the walk settled a loan that is not due");
            _assertEachWallFillsAsQuoted(isX0, c);
        }
        vm.revertToStateAndDelete(root);
    }

    function _everyCurve(bool isX0, bool grown, uint256 ratioWad, uint256 warp) internal returns (Census memory c_) {
        uint256 reached;
        for (uint256 cv; cv < CurvePresets.every().length; ++cv) {
            if (_parkedWalk(cv, isX0, grown, ratioWad, warp, c_)) ++reached;
            else emit log_string("  not reached on this curve");
        }
        emit log_named_uint("curves reached", reached);
        assertGt(reached, 0, "the walk parked on no curve");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
abstract contract QuoteFillTickParkedWalkTest is QuoteFillTickParkedWalkFixture {
    function _assertTheParkBindsAGrownWall(Census memory c) internal pure {
        assertGt(c.grownLent, 0, "no grown lent wall rests on the parked side");
        assertGt(c.boundByThePark, 0, "the park bound no grown lent wall's fill");
    }

    function test_quoteFillTick_gateRefusedWalkParksToken0_eachWallFillsAsQuoted() public {
        Census memory c;
        assertTrue(_parkedWalk(DEFAULT_CURVE, true, true, GATE_RATIO_WAD, GROWTH_WARP, c), "the walk did not park");
        _assertTheParkBindsAGrownWall(c);
    }

    function test_quoteFillTick_gateRefusedWalkParksToken1_eachWallFillsAsQuoted() public {
        Census memory c;
        assertTrue(_parkedWalk(DEFAULT_CURVE, false, true, GATE_RATIO_WAD, GROWTH_WARP, c), "the walk did not park");
        _assertTheParkBindsAGrownWall(c);
    }

    function test_quoteFillTick_planRefusedWalkParksToken0_eachWallFillsAsQuoted() public {
        Census memory c;
        assertTrue(
            _parkedWalk(DEFAULT_CURVE, true, true, PLAN_RATIO_WAD, PLAN_WARP, c), "the plan did not refuse the walk"
        );
        _assertTheParkBindsAGrownWall(c);
    }

    function test_quoteFillTick_planRefusedWalkParksToken1_eachWallFillsAsQuoted() public {
        Census memory c;
        assertTrue(
            _parkedWalk(DEFAULT_CURVE, false, true, PLAN_RATIO_WAD, PLAN_WARP, c), "the plan did not refuse the walk"
        );
        _assertTheParkBindsAGrownWall(c);
    }

    function test_quoteFillTick_refusedWalkOverUngrownWallsParksToken0_eachWallFillsAsQuoted() public {
        Census memory c;
        assertTrue(
            _parkedWalk(DEFAULT_CURVE, true, false, GATE_RATIO_WAD, DefaultPairConfig.PRICE_DECAY, c),
            "the walk did not park"
        );
        assertEq(c.grownLent, 0, "a lent wall grew at a zero rate");
    }

    function test_quoteFillTick_refusedWalkOverUngrownWallsParksToken1_eachWallFillsAsQuoted() public {
        Census memory c;
        assertTrue(
            _parkedWalk(DEFAULT_CURVE, false, false, GATE_RATIO_WAD, DefaultPairConfig.PRICE_DECAY, c),
            "the walk did not park"
        );
        assertEq(c.grownLent, 0, "a lent wall grew at a zero rate");
    }

    function test_quoteFillTick_walkParksNothing_eachWallFillsAsQuoted() public {
        Census memory c;
        assertTrue(_unparkedWalk(DEFAULT_CURVE, true, c), "no token0 loan opened");
        assertTrue(_unparkedWalk(DEFAULT_CURVE, false, c), "no token1 loan opened");
        assertGt(c.grownLent, 0, "no grown lent wall rests on either side");
    }

    function test_quoteFillTick_gateRefusedWalkParksToken0_eachWallFillsAsQuotedOnEveryCurve() public {
        _assertTheParkBindsAGrownWall(_everyCurve(true, true, GATE_RATIO_WAD, GROWTH_WARP));
    }

    function test_quoteFillTick_gateRefusedWalkParksToken1_eachWallFillsAsQuotedOnEveryCurve() public {
        _assertTheParkBindsAGrownWall(_everyCurve(false, true, GATE_RATIO_WAD, GROWTH_WARP));
    }

    function test_quoteFillTick_planRefusedWalkParksToken0_eachWallFillsAsQuotedOnEveryCurve() public {
        _assertTheParkBindsAGrownWall(_everyCurve(true, true, PLAN_RATIO_WAD, PLAN_WARP));
    }

    function test_quoteFillTick_planRefusedWalkParksToken1_eachWallFillsAsQuotedOnEveryCurve() public {
        _assertTheParkBindsAGrownWall(_everyCurve(false, true, PLAN_RATIO_WAD, PLAN_WARP));
    }

    function test_quoteFillTick_refusedWalkOverUngrownWallsParksToken0_eachWallFillsAsQuotedOnEveryCurve() public {
        _everyCurve(true, false, GATE_RATIO_WAD, DefaultPairConfig.PRICE_DECAY);
    }

    function test_quoteFillTick_refusedWalkOverUngrownWallsParksToken1_eachWallFillsAsQuotedOnEveryCurve() public {
        _everyCurve(false, false, GATE_RATIO_WAD, DefaultPairConfig.PRICE_DECAY);
    }

    function test_quoteFillTick_walkParksNothing_eachWallFillsAsQuotedOnEveryCurve() public {
        Census memory c;
        for (uint256 cv; cv < CurvePresets.every().length; ++cv) {
            _unparkedWalk(cv, true, c);
            _unparkedWalk(cv, false, c);
        }
        assertGt(c.grownLent, 0, "no grown lent wall rests on any curve");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairQuoteFillTickParkedWalkCurveModelTest is QuoteFillTickParkedWalkTest { }
