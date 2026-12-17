// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanParams, OrderValue, PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { LentFillBookingHandler } from "./UniPoolPairLentFillBookingInvariant.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract LentFillParityHandler is LentFillBookingHandler {
    using FixedPointMathLib for uint256;

    uint256 internal constant BPS = 10_000;

    address internal factoryAddress;

    uint256 public probes;
    uint256 public grownProbes;
    uint256 public cutProbes;
    uint256 public feeRefusals;
    uint256 public moreViolations;
    uint256 public lessViolations;
    uint256 public stateViolations;
    uint256 public twinGapsPastTheOrdersScale;
    uint256 public worstMore;
    uint256 public worstLess;
    uint256 public worstState;
    uint256 public numLbb;
    uint256 public numDonate;
    uint256 public numEdge;
    uint256 public residualShortfalls;
    string public firstResidual;
    string public firstBreak;

    struct Snap {
        uint256 sideCap;
        uint256 totalBorrowed;
        int256 front;
        int256 excess;
        uint256 free;
        uint256 balance;
        uint256 rest;
        uint256 twin;
        bool pending;
    }

    constructor(UniPoolPairFillHarness pair_, MockERC20 token0_, MockERC20 token1_, address factory_)
        LentFillBookingHandler(pair_, token0_, token1_)
    {
        factoryAddress = factory_;
    }

    function h_setLendBorrowBps(uint256 seed) external act {
        uint16[8] memory set = [uint16(1), 7, 100, 2500, 5000, 9000, 9999, 10_000];
        vm.prank(factoryAddress);
        IUniPoolPair(address(pair)).setLendBorrowBps(set[seed % set.length]);
        ++numLbb;
    }

    function h_donate(uint256 amountSeed) external act {
        uint256 amount = bound(amountSeed, 1, 50e18);
        token0.mint(address(pair), amount);
        ++numDonate;
    }

    function seed() external {
        int24 spot = _spotTick();
        uint128[4] memory sizes = [uint128(5e18), 30e18, 80e18, 150e18];
        for (uint256 i; i < 4; ++i) {
            int24 tick = spot - 2 - int24(int256(i));
            (uint256 room, uint256 roomInRange) = _views().getAvailableLentOrder(tick, true);
            uint256 amount = FixedPointMathLib.min(sizes[i], FixedPointMathLib.min(room, roomInRange));
            if (amount < 1e17) continue;
            token0.mint(address(this), amount);
            (uint256 id,) = OrderBook.placeOrderTracked(
                IUniPoolPairCore(address(pair)), true, tick, uint128(amount), true, address(0)
            );
            orderIds.push(id);
            orderTicks.push(tick);
            orderAt[tick] = id;
        }
        token0.mint(address(this), 100e18);
        pair.lendAssets(true, 100e18, address(0));
        _borrowLoop(_headroom() * 9 / 10);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        pair.updateState();
    }

    function h_borrowToEdge(uint256 indexSeed, uint256 fracSeed) external act {
        (bool found, uint256 k) = _pickLent(indexSeed);
        if (!found) return;
        _settle();
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), orderIds[k]);
        uint256 keep = v.principal * _views().getLendBorrowBps() * bound(fracSeed, 3000, 13_000) / (BPS * BPS);
        _borrowLoop(_headroom().zeroFloorSub(keep));
        ++numEdge;
    }

    function _headroom() internal view returns (uint256 headroom_) {
        int256 front = _views().getFrontedYield(true);
        uint256 gross = _views().getTotalBorrowed0() + (front > 0 ? uint256(front) : 0);
        headroom_ = _views().getSideCap(true).zeroFloorSub(gross);
    }

    function _borrowLoop(uint256 amount) internal returns (uint256 borrowed_) {
        for (uint256 j; j < 120 && borrowed_ < amount; ++j) {
            int16 margin = int16(int256(6 + j));
            (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick0(margin), true);
            uint256 chunk = FixedPointMathLib.min(amount - borrowed_, FixedPointMathLib.min(onTick, inRange));
            if (chunk < 1e12) continue;
            token1.mint(address(this), 100_000e18);
            try pair.borrow(
                BorrowParams({
                    isToken0: true,
                    loanParams: LoanParams({
                        amountOut: uint128(chunk),
                        liquidationTick: _liqTick0(margin),
                        maxCollateralIn: type(uint128).max
                    }),
                    owner: address(this),
                    to: address(this),
                    callbackData: ""
                })
            ) returns (
                LoanId id, uint128, bytes memory batch
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                loans.push(id);
                borrowed_ += chunk;
                ++numBorrow;
            } catch { }
        }
    }

    function h_probeParity(uint256 indexSeed) external act {
        (bool found, uint256 k) = _pickLent(indexSeed);
        if (!found) return;
        _settle();
        token1.mint(address(this), FILL_ALL);
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), orderIds[k]);
        if (v.value == 0) return;
        uint256 hand = _handMax(orderIds[k], v.value);
        uint256 snap = vm.snapshotState();
        (uint256 filled,, bool feeRefused) = _fillLent(orderTicks[k], FILL_ALL);
        vm.revertToStateAndDelete(snap);
        if (feeRefused) {
            ++feeRefusals;
            return;
        }
        ++probes;
        if (v.value > v.principal) ++grownProbes;
        if (hand < v.value) ++cutProbes;
        uint256 dust = _dust(v);
        if (filled > hand + TOLERANCE) {
            ++moreViolations;
            if (filled - hand > worstMore) worstMore = filled - hand;
            _noteBreak("fill > hand", v, hand, filled);
        }
        (uint128 minResidual,) = _views().getMinTokenAmounts();
        if (hand > filled + dust && hand <= filled + dust + minResidual) {
            ++residualShortfalls;
            if (bytes(firstResidual).length == 0) firstResidual = _describe(v, hand, filled);
        } else if (hand > filled + dust) {
            ++lessViolations;
            if (hand - filled > worstLess) worstLess = hand - filled;
            _noteBreak("fill < hand", v, hand, filled);
        }
    }

    function h_probeAfterState(uint256 indexSeed) external act {
        (bool found, uint256 k) = _pickLent(indexSeed);
        if (!found) return;
        _settle();
        token1.mint(address(this), FILL_ALL);
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), orderIds[k]);
        if (v.value == 0) return;
        uint256 snap = vm.snapshotState();
        (uint256 filled,, bool feeRefused) = _fillLent(orderTicks[k], FILL_ALL);
        Snap memory a = _snap(orderIds[k]);
        vm.revertToState(snap);
        if (feeRefused) ++feeRefusals;
        if (filled == 0) return;
        bool ok;
        try pair.cancelOrder(
            orderIds[k], filled >= v.value ? 0 : filled, true, address(0), OrderBook.batchOf(address(pair), orderIds[k])
        ) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            ok = true;
        } catch { }
        if (!ok) {
            ++stateViolations;
            _noteBreak("hand cannot take what the fill took", v, 0, filled);
            vm.revertToStateAndDelete(snap);
            return;
        }
        Snap memory b = _snap(orderIds[k]);
        vm.revertToStateAndDelete(snap);
        uint256 gap = _gap(a, b);
        uint256 twinGap = _twinGap(a, b);
        if (twinGap > _dust(v)) ++twinGapsPastTheOrdersScale;
        if (gap > _dust(v) || twinGap > _twinDust(v)) {
            gap = FixedPointMathLib.max(gap, twinGap);
            ++stateViolations;
            if (gap > worstState) worstState = gap;
            if (bytes(firstBreak).length == 0) {
                firstBreak = string.concat(
                    "state after fill != after hand cancel", _describe(v, gap, filled), _stateDetail(a, b)
                );
            }
        }
    }

    function _pickLent(uint256 indexSeed) internal view returns (bool found_, uint256 k_) {
        if (orderIds.length == 0) return (false, 0);
        k_ = bound(indexSeed, 0, orderIds.length - 1);
        for (uint256 i; i < orderIds.length; ++i) {
            if (_resting(orderIds[k_]) != 0) return (true, k_);
            k_ = (k_ + 1) % orderIds.length;
        }
    }

    function _dust(OrderValue memory v) internal view returns (uint256 dust_) {
        dust_ = _dustUnits() * _valueOverGrowth(v.value, v.principal);
    }

    function _twinDust(OrderValue memory v) internal view returns (uint256 dust_) {
        (uint128 raw,, uint256 value) = _views().getSupplyPosition(address(this), true);
        dust_ =
            _dustUnits() * FixedPointMathLib.max(_valueOverGrowth(v.value, v.principal), _valueOverGrowth(value, raw));
    }

    function _dustUnits() internal view returns (uint256 units_) {
        uint256 lbb = _views().getLendBorrowBps();
        units_ = TOLERANCE + (lbb == 0 ? 1 : BPS / lbb + 1);
    }

    function _valueOverGrowth(uint256 value, uint256 principal) internal pure returns (uint256 ratio_) {
        ratio_ = value > principal ? value.divUp(value - principal) : 1;
    }

    function _handMax(uint256 id, uint256 value) internal returns (uint256 max_) {
        if (_handPasses(id, 0)) return value;
        uint256 hi = value;
        while (hi - max_ > 1) {
            uint256 mid = max_ + (hi - max_) / 2;
            if (_handPasses(id, mid)) max_ = mid;
            else hi = mid;
        }
    }

    function _handPasses(uint256 id, uint256 ask) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        try pair.cancelOrder(id, ask, true, address(0), OrderBook.batchOf(address(pair), id)) {
            ok_ = true;
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _snap(uint256 id) internal view returns (Snap memory s_) {
        s_.sideCap = pair.committedSideCap(true);
        s_.pending = s_.sideCap != _views().getSideCap(true);
        s_.totalBorrowed = _views().getTotalBorrowed0();
        s_.front = _views().getFrontedYield(true);
        s_.excess = _X(true);
        s_.free = pair.committedFreeReserve(true);
        s_.balance = token0.balanceOf(address(pair));
        s_.rest = _resting(id);
        s_.twin = _views().getMaxUnlendAssets(address(this), true);
    }

    function _gap(Snap memory a, Snap memory b) internal pure returns (uint256 gap_) {
        gap_ = _absDiff(a.sideCap, b.sideCap);
        gap_ = FixedPointMathLib.max(gap_, _absDiff(a.totalBorrowed, b.totalBorrowed));
        gap_ = FixedPointMathLib.max(gap_, _absDiffSigned(a.front, b.front));
        gap_ = FixedPointMathLib.max(gap_, _absDiffSigned(a.excess, b.excess));
        gap_ = FixedPointMathLib.max(gap_, _absDiff(a.free, b.free));
        gap_ = FixedPointMathLib.max(gap_, _absDiff(a.balance, b.balance));
        gap_ = FixedPointMathLib.max(gap_, _absDiff(a.rest, b.rest));
    }

    function _twinGap(Snap memory a, Snap memory b) internal pure returns (uint256 gap_) {
        if (!a.pending && !b.pending) gap_ = _absDiff(a.twin, b.twin);
    }

    function _absDiff(uint256 a, uint256 b) internal pure returns (uint256 d_) {
        d_ = a > b ? a - b : b - a;
    }

    function _absDiffSigned(int256 a, int256 b) internal pure returns (uint256 d_) {
        d_ = a > b ? uint256(a - b) : uint256(b - a);
    }

    function _stateDetail(Snap memory a, Snap memory b) internal pure returns (string memory d_) {
        d_ = string.concat(_pair("sideCap", a.sideCap, b.sideCap), _pair("borrowed", a.totalBorrowed, b.totalBorrowed));
        d_ = string.concat(d_, _pair("free", a.free, b.free), _pair("balance", a.balance, b.balance));
        d_ = string.concat(d_, _pair("rest", a.rest, b.rest), _pair("twin", a.twin, b.twin));
        d_ = string.concat(d_, " front ", vm.toString(a.front), "|", vm.toString(b.front));
        d_ = string.concat(d_, " X ", vm.toString(a.excess), "|", vm.toString(b.excess));
    }

    function _pair(string memory name, uint256 a, uint256 b) internal pure returns (string memory d_) {
        d_ = string.concat(" ", name, " ", vm.toString(a), "|", vm.toString(b));
    }

    function _noteBreak(string memory what, OrderValue memory v, uint256 hand, uint256 filled) internal {
        if (bytes(firstBreak).length != 0) return;
        firstBreak = string.concat(what, _describe(v, hand, filled));
    }

    function _describe(OrderValue memory v, uint256 hand, uint256 filled) internal view returns (string memory d_) {
        Ledger memory l = pair.ledger0();
        d_ = string.concat(
            " value=",
            vm.toString(v.value),
            " principal=",
            vm.toString(v.principal),
            " hand=",
            vm.toString(hand),
            " fill=",
            vm.toString(filled),
            " lbb=",
            vm.toString(_views().getLendBorrowBps()),
            " sideCap=",
            vm.toString(_views().getSideCap(true)),
            " borrowed=",
            vm.toString(uint256(l.totalBorrowed)),
            " front=",
            vm.toString(int256(_views().getFrontedYield(true))),
            " X=",
            vm.toString(_X(true))
        );
    }
}

abstract contract LentFillParityInvariantTest is BackingSurplusOracle {
    address internal owner = address(this);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    LentFillParityHandler internal handler;

    function _curve() internal pure virtual returns (uint256 index_);

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        CurvePreset memory curve = CurvePresets.every()[_curve()];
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
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        vm.startPrank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        p.setLendFactor(true, 30_000);
        vm.stopPrank();

        handler = new LentFillParityHandler(pair, token0, token1, address(factory));
        handler.seed();
        bytes4[] memory selectors = new bytes4[](24);
        selectors[0] = LentFillBookingHandler.h_place.selector;
        selectors[1] = LentFillBookingHandler.h_place.selector;
        selectors[2] = LentFillBookingHandler.h_place.selector;
        selectors[3] = LentFillBookingHandler.h_lend.selector;
        selectors[4] = LentFillBookingHandler.h_unlend.selector;
        selectors[5] = LentFillBookingHandler.h_borrow.selector;
        selectors[6] = LentFillBookingHandler.h_borrow.selector;
        selectors[7] = LentFillBookingHandler.h_borrow.selector;
        selectors[8] = LentFillBookingHandler.h_repay.selector;
        selectors[9] = LentFillBookingHandler.h_warp.selector;
        selectors[10] = LentFillBookingHandler.h_warp.selector;
        selectors[11] = LentFillBookingHandler.h_liquidate.selector;
        selectors[12] = LentFillBookingHandler.h_swapOut0.selector;
        selectors[13] = LentFillBookingHandler.h_fillTick.selector;
        selectors[14] = LentFillBookingHandler.h_cancel.selector;
        selectors[15] = LentFillParityHandler.h_setLendBorrowBps.selector;
        selectors[16] = LentFillParityHandler.h_donate.selector;
        selectors[17] = LentFillParityHandler.h_probeParity.selector;
        selectors[18] = LentFillParityHandler.h_probeParity.selector;
        selectors[19] = LentFillParityHandler.h_probeParity.selector;
        selectors[20] = LentFillParityHandler.h_probeAfterState.selector;
        selectors[21] = LentFillParityHandler.h_probeAfterState.selector;
        selectors[22] = LentFillParityHandler.h_borrowToEdge.selector;
        selectors[23] = LentFillParityHandler.h_borrowToEdge.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function invariant_aLentFillExitsExactlyLikeItsHandCancel() public {
        _check("invariant");
        assertEq(handler.shortViolations(), 0, "a step left the pool short");
        assertEq(handler.capViolations(), 0, "a pass booked past the post-fill side cap");
        assertEq(handler.handViolations(), 0, "a lent fill paid more than the hand cancel of the same order");
        assertEq(handler.moreViolations(), 0, handler.firstBreak());
        assertEq(handler.lessViolations(), 0, handler.firstBreak());
        assertEq(handler.stateViolations(), 0, handler.firstBreak());
    }

    function afterInvariant() external {
        emit log_named_uint("parity probes", handler.probes());
        emit log_named_uint("of which grown", handler.grownProbes());
        emit log_named_uint("of which the hand cancel is cut", handler.cutProbes());
        emit log_named_uint("fills the fee commit refused", handler.feeRefusals());
        emit log_named_uint("fill > hand", handler.moreViolations());
        emit log_named_uint("fill < hand", handler.lessViolations());
        emit log_named_uint("state breaks", handler.stateViolations());
        emit log_named_uint("worst more", handler.worstMore());
        emit log_named_uint("worst less", handler.worstLess());
        emit log_named_uint("worst state gap", handler.worstState());
        emit log_named_uint("lendBorrowBps changes", handler.numLbb());
        emit log_named_uint("donations", handler.numDonate());
        emit log_named_uint("borrows to an edge", handler.numEdge());
        emit log_named_uint("fill short of the hand by at most the minimum residual", handler.residualShortfalls());
        emit log_string(handler.firstResidual());
        emit log_named_uint("borrows", handler.numBorrow());
        emit log_named_uint("swaps", handler.numSwap());
        emit log_named_uint("fillTicks", handler.numFill());
        emit log_string(handler.firstBreak());
    }
}

/// forge-config: default.invariant.runs = 24
/// forge-config: default.invariant.depth = 48
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 48
/// forge-config: ci.invariant.fail-on-revert = false
/// forge-config: ci.invariant.shrink-run-limit = 0
contract UniPoolPairLentFillParityFlatCurveModelInvariantTest is LentFillParityInvariantTest {
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_probeAfterState_theSupplysMaxUnlendIsHeldAtItsOwnValueOverGrowth_notTheOrders() public {
        handler.h_fillTick(
            2_109_460_944_097_959_267_419_045_637_753,
            460_762_161_945_915_095_771_465_684_590_001_168_319_735_516_261_400_543_081
        );
        handler.h_fillTick(950_725_318_193_066_813, 17_912);
        handler.h_warp(type(uint256).max - 2);
        handler.h_unlend(8096);
        handler.h_place(
            34_158_051_194_032_318_312_028_631_512_282_628_249_343_680_695_910_062_912_157_880_067_724_541_432_147,
            120_634_641_993_693_867_654_067
        );
        handler.h_borrowToEdge(
            363_431_493_487_047_970_945_922_051_714_638_722_514_266_021_681_856_422_505, 15_054_431_661_447_235_862
        );
        handler.h_swapOut0(188_083_429_748_724_925_393_140_780_580_282_223_969_103_355_095_353);
        handler.h_place(22_517_707_940, 3_005_222_250_600_131_655);
        handler.h_swapOut0(57_842_697_515_494_714_516_173);
        handler.h_lend(18);
        handler.h_warp(18_838_307_494_308_672_485_780_575_403_087_231_548);
        handler.h_probeAfterState(6_191_245_898_151);
        assertEq(handler.twinGapsPastTheOrdersScale(), 1, "the supply's max unlend stayed within the order's scale");
        assertEq(handler.stateViolations(), 0, handler.firstBreak());
    }

    function _curve() internal pure override returns (uint256 index_) { }
}

/// forge-config: default.invariant.runs = 24
/// forge-config: default.invariant.depth = 48
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 48
/// forge-config: ci.invariant.fail-on-revert = false
/// forge-config: ci.invariant.shrink-run-limit = 0
contract UniPoolPairLentFillParityDefaultCurveModelInvariantTest is LentFillParityInvariantTest {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 4;
    }
}

/// forge-config: default.invariant.runs = 24
/// forge-config: default.invariant.depth = 48
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 48
/// forge-config: ci.invariant.fail-on-revert = false
/// forge-config: ci.invariant.shrink-run-limit = 0
contract UniPoolPairLentFillParityConcentratedCurveModelInvariantTest is LentFillParityInvariantTest {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 7;
    }
}

/// forge-config: default.invariant.runs = 24
/// forge-config: default.invariant.depth = 48
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 48
/// forge-config: ci.invariant.fail-on-revert = false
/// forge-config: ci.invariant.shrink-run-limit = 0
contract UniPoolPairLentFillParityCeilingCurveModelInvariantTest is LentFillParityInvariantTest {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 9;
    }
}
