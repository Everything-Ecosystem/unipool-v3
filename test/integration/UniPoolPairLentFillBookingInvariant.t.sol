// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderFilledData,
    OrderValue,
    PairCreationConfig,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract LentFillBookingHandler is BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant TOLERANCE = 16;
    uint128 internal constant FILL_ALL = 1e30;

    UniPoolPairFillHarness internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;

    LoanId[] internal loans;
    uint256[] internal orderIds;
    int24[] internal orderTicks;
    mapping(int24 tick => uint256 orderId) internal orderAt;

    uint256 public passes;
    uint256 public passesWithinCap;
    uint256 public lentFillsCompared;
    uint256 public grownFillsCompared;
    uint256 public partialFillsCompared;
    uint256 public capViolations;
    uint256 public handViolations;
    uint256 public shortViolations;
    uint256 public receivableViolations;
    uint256 public numPlace;
    uint256 public numLend;
    uint256 public numUnlend;
    uint256 public numBorrow;
    uint256 public numRepay;
    uint256 public numWarp;
    uint256 public numSwap;
    uint256 public numFill;
    uint256 public numCancel;
    uint256 public numLiquidate;

    struct PassStart {
        bool within;
        uint256 reserve;
        uint256 lentOrderTotal;
        uint256 gross;
    }

    constructor(UniPoolPairFillHarness pair_, MockERC20 token0_, MockERC20 token1_) {
        pair = pair_;
        token0 = token0_;
        token1 = token1_;
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    modifier act() {
        _;
        _afterStep();
    }

    function _afterStep() internal {
        if (_S(true) < 0 || _S(false) < 0) ++shortViolations;
        Ledger memory l = pair.ledger0();
        uint256 receivable = SupplyIndex._supplierUnpaidInterest(
            l.scaledBorrow, l.interestMultiplier, l.totalBorrowed, l.unrealizedInterestCut, l.interestCutFraction
        );
        if (l.frontedYield > receivable) ++receivableViolations;
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _gross(Ledger memory l) internal pure returns (uint256 gross_) {
        gross_ = uint256(l.totalBorrowed) + l.frontedYield;
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _liqTick0(int16 margin) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        tick_ = _views()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _views().getInterestMultiplier0(), _views().previewYieldAccumulator(true), true
            ) + _views().getTickBuffer() + margin;
    }

    function _settle() internal {
        (bool ok,) = address(pair).call(abi.encodeWithSignature("stabilize()"));
        ok;
    }

    function _passStart() internal returns (PassStart memory s_) {
        _settle();
        Ledger memory l = pair.ledger0();
        s_.reserve = l.pricingReserve;
        s_.lentOrderTotal = l.lentOrderTotal;
        s_.gross = _gross(l);
        s_.within = s_.gross <= pair.committedSideCap(true);
        vm.recordLogs();
    }

    function _passEnd(PassStart memory s) internal {
        vm.getRecordedLogs();
        Ledger memory l = pair.ledger0();
        ++passes;
        if (s.within) {
            ++passesWithinCap;
            uint256 cap = Availability._calcSideCap(
                s.reserve,
                _views().getBorrowLimitBps(),
                _views().getLendBorrowBps(),
                _views().getLendFactor(true),
                l.lentOrderTotal,
                l.lentCollatTotal,
                l.supplyBalance,
                false
            );
            if (_gross(l) > cap) ++capViolations;
        } else if (l.lentOrderTotal < s.lentOrderTotal || _gross(l) > s.gross) {
            ++capViolations;
        }
    }

    function h_place(uint256 tickSeed, uint256 amountSeed) external act {
        int24 tick = _spotTick() - 1 - int24(int256(bound(tickSeed, 0, 15)));
        if (orderAt[tick] != 0 && _resting(orderAt[tick]) != 0) return;
        (uint256 room, uint256 roomInRange) = _views().getAvailableLentOrder(tick, true);
        uint256 amount =
            FixedPointMathLib.min(bound(amountSeed, 1e18, 300e18), FixedPointMathLib.min(room, roomInRange));
        if (amount < 1e18) return;
        token0.mint(address(this), amount);
        (uint256 id,) =
            OrderBook.placeOrderTracked(IUniPoolPairCore(address(pair)), true, tick, uint128(amount), true, address(0));
        orderIds.push(id);
        orderTicks.push(tick);
        orderAt[tick] = id;
        ++numPlace;
    }

    function h_lend(uint256 amountSeed) external act {
        uint256 amount = bound(amountSeed, 1e18, 300e18);
        token0.mint(address(this), amount);
        pair.lendAssets(true, uint128(amount), address(0));
        ++numLend;
    }

    function h_unlend(uint256 fractionSeed) external act {
        uint256 max = _views().getMaxUnlendAssets(address(this), true);
        uint256 amount = max * bound(fractionSeed, 1, 100) / 100;
        if (amount == 0) return;
        pair.unlendAssets(true, uint128(amount), address(0));
        ++numUnlend;
    }

    function h_borrow(uint256 amountSeed, uint256 marginSeed) external act {
        int16 margin = int16(int256(bound(marginSeed, 4, 40)));
        (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(_liqTick0(margin), true);
        uint256 amount = FixedPointMathLib.min(bound(amountSeed, 1e16, 400e18), FixedPointMathLib.min(onTick, inRange));
        if (amount < 1e16) return;
        token1.mint(address(this), 100_000e18);
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: _liqTick0(margin), maxCollateralIn: type(uint128).max
            }),
            owner: address(this),
            to: address(this),
            callbackData: ""
        });
        (LoanId id,, bytes memory batch) = pair.borrow(bp);
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        loans.push(id);
        ++numBorrow;
    }

    function h_repay(uint256 indexSeed) external act {
        if (loans.length == 0) return;
        uint256 i = bound(indexSeed, 0, loans.length - 1);
        LoanInfo memory loan = _views().getLoan(LoanBook.batchOf(address(pair), loans[i]), loans[i]);
        if (loan.owner == address(0)) return;
        token0.mint(address(this), Repay._calcAmountToRepay(loan.scaledDebt, _views().getInterestMultiplier0()) + 1e18);
        (,, bytes memory batch) = pair.repay(
            RepayParams({
                loanId: loans[i],
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            }),
            LoanBook.batchOf(address(pair), loans[i])
        );
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        ++numRepay;
    }

    function h_warp(uint256 secondsSeed) external act {
        vm.warp(vm.getBlockTimestamp() + bound(secondsSeed, 1 hours, 30 days));
        pair.updateState();
        ++numWarp;
    }

    function h_liquidate(uint256 amountSeed) external act {
        uint128 amountIn = uint128(bound(amountSeed, 1e18, 400e18));
        token0.mint(address(this), amountIn);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: address(this), callBackData: "" })
        );
        pair.liquidate();
        ++numLiquidate;
    }

    function h_swapOut0(uint256 amountSeed) external act {
        uint128 amountIn = uint128(bound(amountSeed, 1e15, 150e18));
        token1.mint(address(this), amountIn);
        PassStart memory s = _passStart();
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
        );
        _passEnd(s);
        ++numSwap;
    }

    function h_fillTick(uint256 indexSeed, uint256 budgetSeed) external act {
        if (orderIds.length == 0) return;
        uint256 k = bound(indexSeed, 0, orderIds.length - 1);
        for (uint256 i; i < orderIds.length && _resting(orderIds[k]) == 0; ++i) {
            k = (k + 1) % orderIds.length;
        }
        uint128 budget = uint128(bound(budgetSeed, 1e15, FILL_ALL));
        token1.mint(address(this), budget);
        PassStart memory s = _passStart();
        uint256 snap = vm.snapshotState();
        (uint256 filled, bool whole,) = _fillLent(orderTicks[k], budget);
        vm.revertToStateAndDelete(snap);
        bool handFails = filled != 0 && !_handTakes(orderIds[k], filled, whole);
        bool grown = _isGrown(orderIds[k]);
        s = _passStart();
        _fillLent(orderTicks[k], budget);
        _passEnd(s);
        if (filled != 0) {
            ++lentFillsCompared;
            if (grown) ++grownFillsCompared;
            if (!whole) ++partialFillsCompared;
        }
        if (handFails) ++handViolations;
        ++numFill;
    }

    function h_cancel(uint256 indexSeed, uint256 fractionSeed, bool requireCash) external act {
        if (orderIds.length == 0) return;
        uint256 k = bound(indexSeed, 0, orderIds.length - 1);
        for (uint256 i; i < orderIds.length && _resting(orderIds[k]) == 0; ++i) {
            k = (k + 1) % orderIds.length;
        }
        uint256 value = _resting(orderIds[k]);
        if (value == 0) return;
        uint256 fraction = bound(fractionSeed, 1, 100);
        (, bytes memory batch) = pair.cancelOrder(
            orderIds[k],
            fraction == 100 ? 0 : value * fraction / 100,
            requireCash,
            address(0),
            OrderBook.batchOf(address(pair), orderIds[k])
        );
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        ++numCancel;
    }

    function _fillLent(int24 tick, uint128 budget) internal returns (uint256 filled_, bool whole_, bool feeRefused_) {
        vm.recordLogs();
        bool ok;
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: budget, amountOut: 0, to: address(this) })
        ) {
            ok = true;
        } catch (bytes memory reason) {
            bytes4 selector = bytes4(reason);
            feeRefused_ = selector == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector
                || selector == IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector
                || selector == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector;
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) return (0, false, feeRefused_);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0 || !d.isLent) continue;
            filled_ += d.filledInput;
            whole_ = whole_ || d.remainingFactorAfter == 0;
        }
    }

    function _resting(uint256 id) internal view returns (uint256 value_) {
        try IUniPoolPairViews(address(pair)).getOrderValue(OrderBook.batchOf(address(pair), id), id) returns (
            OrderValue memory v
        ) {
            value_ = v.value;
        } catch { }
    }

    function _isGrown(uint256 id) internal view returns (bool grown_) {
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id);
        grown_ = v.value > v.principal;
    }

    function _handTakes(uint256 id, uint256 filled, bool whole) internal returns (bool takes_) {
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), id);
        uint256 more = v.principal == 0 ? TOLERANCE : TOLERANCE * v.value.divUp(v.principal);
        uint256 ask = whole ? 0 : filled.zeroFloorSub(more);
        if (!whole && ask == 0) return true;
        uint256 snap = vm.snapshotState();
        try pair.cancelOrder(id, ask, true, address(0), OrderBook.batchOf(address(pair), id)) {
            takes_ = true;
        } catch { }
        vm.revertToStateAndDelete(snap);
    }
}

abstract contract LentFillBookingInvariantTest is BackingSurplusOracle {
    address internal owner = address(this);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    LentFillBookingHandler internal handler;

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

        handler = new LentFillBookingHandler(pair, token0, token1);
        bytes4[] memory selectors = new bytes4[](20);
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
        selectors[13] = LentFillBookingHandler.h_swapOut0.selector;
        selectors[14] = LentFillBookingHandler.h_fillTick.selector;
        selectors[15] = LentFillBookingHandler.h_fillTick.selector;
        selectors[16] = LentFillBookingHandler.h_fillTick.selector;
        selectors[17] = LentFillBookingHandler.h_fillTick.selector;
        selectors[18] = LentFillBookingHandler.h_cancel.selector;
        selectors[19] = LentFillBookingHandler.h_lend.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function invariant_poolIsNeverShort() public {
        _check("invariant");
        assertEq(handler.shortViolations(), 0, "a step left the pool short");
    }

    function invariant_positiveFrontStaysWithinTheReceivable() public view {
        assertEq(handler.receivableViolations(), 0, "a step booked a front past the supplier receivable");
    }

    function invariant_noPassBooksPastThePostFillSideCap() public view {
        assertEq(handler.capViolations(), 0, "a pass booked past the post-fill side cap");
    }

    function invariant_noLentFillExitsMoreThanItsHandCancel() public view {
        assertEq(handler.handViolations(), 0, "a lent fill paid more than the hand cancel of the same order");
    }

    function afterInvariant() external {
        emit log_named_uint("passes", handler.passes());
        emit log_named_uint("passes within the cap", handler.passesWithinCap());
        emit log_named_uint("lent fills compared with a hand cancel", handler.lentFillsCompared());
        emit log_named_uint("of which grown orders", handler.grownFillsCompared());
        emit log_named_uint("of which partial fills", handler.partialFillsCompared());
        emit log_named_uint("places", handler.numPlace());
        emit log_named_uint("lends", handler.numLend());
        emit log_named_uint("unlends", handler.numUnlend());
        emit log_named_uint("borrows", handler.numBorrow());
        emit log_named_uint("repays", handler.numRepay());
        emit log_named_uint("warps", handler.numWarp());
        emit log_named_uint("liquidations", handler.numLiquidate());
        emit log_named_uint("swaps", handler.numSwap());
        emit log_named_uint("fillTicks", handler.numFill());
        emit log_named_uint("cancels", handler.numCancel());
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 64
/// forge-config: ci.invariant.fail-on-revert = false
contract UniPoolPairLentFillBookingFlatCurveModelInvariantTest is LentFillBookingInvariantTest {
    function _curve() internal pure override returns (uint256 index_) { }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 64
/// forge-config: ci.invariant.fail-on-revert = false
contract UniPoolPairLentFillBookingDefaultCurveModelInvariantTest is LentFillBookingInvariantTest {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 4;
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 64
/// forge-config: ci.invariant.fail-on-revert = false
contract UniPoolPairLentFillBookingConcentratedCurveModelInvariantTest is LentFillBookingInvariantTest {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 7;
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 64
/// forge-config: ci.invariant.fail-on-revert = false
contract UniPoolPairLentFillBookingCeilingCurveModelInvariantTest is LentFillBookingInvariantTest {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 9;
    }
}
