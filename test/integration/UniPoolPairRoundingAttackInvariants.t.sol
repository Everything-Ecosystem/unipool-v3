// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { CommonBase } from "forge-std/Base.sol";
import { StdAssertions } from "forge-std/StdAssertions.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Test, console } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    OrderCancelledData,
    OrderCollectedData,
    OrderFilledData,
    PairCreationConfig,
    RepayParams,
    SwapParams,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { ACC_SCALE, PIPS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LoanLists, LoanListsLib } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import {
    DefaultPairConfig,
    ceilingCurvePairCreationConfig,
    defaultPairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import {
    FillHarnessBook,
    Ledger,
    UniPoolPairFillHarness,
    deployUniPoolPairFillHarness
} from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;

contract RoundingAttackHandler is CommonBase, StdAssertions, StdUtils {
    using FixedPointMathLib for uint256;
    using OrderListsLib for OrderLists;
    using LoanListsLib for LoanLists;

    uint256 internal constant SCALE = 1e36;
    uint256 internal constant MAX_SIZE = 1e24;

    struct Member {
        uint256 id;
        address owner;
        bool isLent;
        uint64 version;
        uint256 entryScale;
        uint256 norm;
        uint256 owedScaled;
        uint256 fairScaled;
        uint256 paid;
        uint256 swept;
        uint256 capShort;
        uint256 fills;
        uint256 settles;
        uint256 rescales;
        uint256 dust;
        uint256 lastRecon;
        bool touched;
        bool alive;
    }

    struct Slot {
        uint256 reserved;
        uint256 fills;
        uint256 accDust;
        uint256 settles;
        uint256 exits;
        uint256 wholeExits;
        uint256 paidTotal;
        uint256 sweptTotal;
        uint256 released;
        uint256 membersEver;
        uint256 gapBound;
        bool closed;
    }

    struct FillPre {
        uint64 lentVersion;
        uint64 deadVersion;
        uint256 lentNorm;
        uint256 deadNorm;
        uint256 lentScale;
        uint256 deadScale;
    }

    struct SettlePre {
        uint256 recon;
        uint256 pot;
        uint256 potTotal;
        bool closed;
        uint64 count;
    }

    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;
    UniPoolFactory internal factory;
    MockERC20 internal token0;
    MockERC20 internal token1;
    int24 public tick;
    uint256 internal priceB;
    bool internal aimed;
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);
    address[4] public makers = [address(0x1A), address(0x1B), address(0x1C), address(0x1D)];

    Member[] internal members;
    mapping(uint256 => uint256) internal memberIndex;
    OrderLists internal orderLists;
    Slot[] internal slots;
    mapping(bytes32 => uint256) internal slotIndex;
    LoanLists internal loanLists;

    uint256 public placedLent;
    uint256 public placedDead;
    uint256 public fillsLent;
    uint256 public fillsDead;
    uint256 public massCloses;
    uint256 public collects;
    uint256 public wholeCancels;
    uint256 public rehomes;
    uint256 public slices;
    uint256 public feeChanges;
    uint256 public indexMoves;
    uint256 public borrows;
    uint256 public repays;
    uint256 public totalResets;
    uint256 public unfillableWholeFills;

    uint256 public worstOverFair;
    uint256 public worstOverFairScaled;
    uint256 public worstOverFairWholeExits;
    uint256 public worstOverFairSlices;
    uint256 public worstOverFairWithoutWholeExit;
    uint256 public worstOverFairWithoutExit;
    uint256 public worstUnderFair;
    uint256 public worstOverOwed;
    uint256 public worstUnderOwed;
    uint256 public worstSwept;
    uint256 public worstReleased;
    uint256 public worstCapShort;
    uint256 public worstSettleLoss;
    string[] internal trace;

    constructor(
        UniPoolPairFillHarness pair_,
        UniPoolFactory factory_,
        MockERC20 token0_,
        MockERC20 token1_,
        int24 tick_,
        bool aimed_
    ) {
        pair = pair_;
        views = IUniPoolPair(address(pair_));
        factory = factory_;
        token0 = token0_;
        token1 = token1_;
        tick = tick_;
        priceB = TickMath._calcPriceAtTick(tick_, gridOf(IUniPoolPair(address(pair))));
        aimed = aimed_;
    }

    function placeLent(uint8 who, uint256 sizeSeed, uint8 shape) external {
        _place(who, sizeSeed, shape, true);
    }

    function placeNonLent(uint8 who, uint256 sizeSeed, uint8 shape) external {
        _place(who, sizeSeed, shape, false);
    }

    function fillDust(uint256 amountSeed, bool onLent) external {
        (uint256 deadCost, uint256 lentCost) = _wallCosts();
        if (deadCost + lentCost == 0) return;
        uint256 v = _bound(amountSeed, 1, aimed ? 100 : 1000);
        if (onLent && lentCost != 0) v += deadCost;
        _fill(uint128(v));
    }

    function fillPartial(uint256 amountSeed, uint8 shape) external {
        (uint256 deadCost, uint256 lentCost) = _wallCosts();
        uint256 cost = deadCost + lentCost;
        if (cost == 0) return;
        uint256 s = shape % 8;
        uint256 v;
        if (s == 0) v = _bound(amountSeed, 1, FixedPointMathLib.max(1, cost / 1000));
        else if (s == 1) v = _bound(amountSeed, 1, cost);
        else if (s == 2) v = _bound(amountSeed, FixedPointMathLib.max(1, cost / 2), cost);
        else if (s == 3) v = deadCost + _bound(amountSeed, 1, FixedPointMathLib.max(1, lentCost / 1000));
        else if (s == 4) v = deadCost + _bound(amountSeed, 1, FixedPointMathLib.max(1, lentCost));
        else if (s == 5) v = _bound(amountSeed, 1, FixedPointMathLib.max(1, deadCost));
        else if (s == 6) v = _toFloor(cost, amountSeed);
        else v = deadCost != 0 ? _toFloor(deadCost, amountSeed) : _toFloor(cost, amountSeed);
        _fill(uint128(FixedPointMathLib.min(v, 1e30)));
    }

    function fillWhole(uint256 amountSeed, bool triple) external {
        (uint256 deadCost, uint256 lentCost) = _wallCosts();
        uint256 cost = deadCost + lentCost;
        if (cost == 0) return;
        uint256 v = triple ? cost * 3 : cost + 1 + amountSeed % cost;
        (uint128 minAmount,) = views.getMinTokenAmounts();
        bool substantial = _wallResting() >= uint256(minAmount) * 2;
        if (!_fill(uint128(FixedPointMathLib.min(v, 1e30))) && substantial) unfillableWholeFills++;
    }

    function _wallResting() internal view returns (uint256 resting_) {
        ExecBucket memory lentBucket = views.getExecBucket(tick, true);
        ExecBucket memory deadBucket = views.getExecBucketDead(tick, true);
        resting_ = SupplyIndex._toUnderlying(
            ExecMath._bucketResting(lentBucket.orderNormShares, lentBucket.remainingFactor), pair.ledger0().supplyIndex
        ) + ExecMath._bucketResting(deadBucket.orderFixedNorm, deadBucket.remainingFactor);
    }

    function _fill(uint128 amountIn) internal returns (bool filled_) {
        if (amountIn == 0) return false;
        _note(string.concat("fillTick amountIn=", vm.toString(amountIn)));
        FillPre memory pre;
        pre.lentVersion = uint64(views.getExecTickVersion(tick, true));
        pre.deadVersion = uint64(views.getExecTickVersionDead(tick, true));
        pre.lentNorm = views.getExecBucket(tick, true).orderNormShares;
        pre.deadNorm = views.getExecBucketDead(tick, true).orderFixedNorm;
        pre.lentScale = views.getExecBucket(tick, true).scale;
        pre.deadScale = views.getExecBucketDead(tick, true).scale;
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) {
            vm.stopPrank();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 flipped;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].emitter != address(pair)) continue;
                if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                    (flipped,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
                }
                if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
                _bookFill(pre, abi.decode(logs[i].data, (OrderFilledData)), flipped);
                flipped = 0;
            }
            if (views.getExecTickVersion(tick, true) != pre.lentVersion) _close(true, pre.lentVersion);
            else if (views.getExecBucket(tick, true).scale != pre.lentScale) _rescaled(true, pre.lentVersion);
            if (views.getExecTickVersionDead(tick, true) != pre.deadVersion) _close(false, pre.deadVersion);
            else if (views.getExecBucketDead(tick, true).scale != pre.deadScale) _rescaled(false, pre.deadVersion);
            filled_ = true;
        } catch (bytes memory reason) {
            vm.stopPrank();
            vm.getRecordedLogs();
            _requireSelector(reason, IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "fill");
        }
        _scan();
    }

    function collect(uint8 who, uint256 idxSeed) external {
        (uint256 mi, uint256 idx, bool ok) = _pick(who, idxSeed);
        if (!ok) return;
        Member storage m = members[mi];
        SettlePre memory p = _preSettle(m);
        _note(
            string.concat("collect maker=", vm.toString(who % 4), " idx=", vm.toString(idx), " id=", vm.toString(m.id))
        );
        vm.recordLogs();
        vm.prank(m.owner);
        try pair.collectOrder(m.id, address(0), OrderBook.batchOf(address(pair), m.id)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            _postSettle(m, p, vm.getRecordedLogs(), false);
            orderLists.sync(views, m.owner, m.id);
            collects++;
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            _requireSelector(reason, IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "collect");
            assertEq(p.recon, 0, "nothing to collect while the reconstruction is nonzero");
        }
        _scan();
    }

    function cancelWhole(uint8 who, uint256 idxSeed) external {
        (uint256 mi, uint256 idx, bool ok) = _pick(who, idxSeed);
        if (!ok) return;
        Member storage m = members[mi];
        SettlePre memory p = _preSettle(m);
        uint256 bal0 = token0.balanceOf(m.owner);
        _note(
            string.concat(
                "cancelWhole maker=", vm.toString(who % 4), " idx=", vm.toString(idx), " id=", vm.toString(m.id)
            )
        );
        vm.recordLogs();
        vm.prank(m.owner);
        try pair.cancelOrder(m.id, 0, false, address(0), OrderBook.batchOf(address(pair), m.id)) returns (
            uint256 cancelled, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            _postSettle(m, p, vm.getRecordedLogs(), true);
            orderLists.sync(views, m.owner, m.id);
            assertEq(token0.balanceOf(m.owner) - bal0, cancelled, "the cancel return is not the token0 paid");
            if (cancelled == 0 && m.isLent && !p.closed) rehomes++;
            wholeCancels++;
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            _requireSelector(reason, IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector, "whole cancel");
        }
        _scan();
    }

    function cancelSlice(uint8 who, uint256 idxSeed, uint256 amountSeed, uint8 shape) external {
        (uint256 mi, uint256 idx, bool ok) = _pick(who, idxSeed);
        if (!ok) return;
        Member storage m = members[mi];
        if (m.version != _currentVersion(m.isLent)) return;
        uint256 resting = _restingUpper(m);
        if (resting == 0) return;
        _slice(m, who % 4, idx, _sliceAmount(amountSeed, shape, resting));
        _scan();
    }

    function sliceEveryOrderToTheMinimum(bool lent) external {
        (uint128 minAmount,) = views.getMinTokenAmounts();
        uint64 version = _currentVersion(lent);
        for (uint256 who; who < 4; ++who) {
            uint256 count = orderLists.count(makers[who]);
            for (uint256 idx; idx < count; ++idx) {
                Member storage m = members[memberIndex[orderLists.at(makers[who], idx)] - 1];
                if (m.isLent != lent || m.version != version) continue;
                uint256 resting = _restingUpper(m);
                if (resting > uint256(minAmount) + 1) _slice(m, who, idx, resting - minAmount);
            }
        }
        _scan();
    }

    function _slice(Member storage m, uint256 who, uint256 idx, uint256 amountOut) internal {
        SettlePre memory p = _preSettle(m);
        _note(
            string.concat(
                "cancelSlice maker=",
                vm.toString(who),
                " idx=",
                vm.toString(idx),
                " id=",
                vm.toString(m.id),
                " amountOut=",
                vm.toString(amountOut)
            )
        );
        vm.recordLogs();
        vm.prank(m.owner);
        try pair.cancelOrder(m.id, amountOut, false, address(0), OrderBook.batchOf(address(pair), m.id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            _postSettle(m, p, vm.getRecordedLogs(), true);
            orderLists.sync(views, m.owner, m.id);
            slices++;
        } catch (bytes memory reason) {
            vm.getRecordedLogs();
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderFilled.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                "unexpected slice revert"
            );
        }
    }

    function setMakerFees(uint8 lentPick, uint8 deadPick) external {
        uint24[4] memory picks = [uint24(0), 100_000, 900_000, uint24(PIPS)];
        uint24 lent = aimed ? picks[2 + lentPick % 2] : picks[lentPick % 4];
        uint24 dead = aimed ? picks[2 + deadPick % 2] : picks[deadPick % 4];
        _note(string.concat("setMakerFees lent=", vm.toString(lent), " nonLent=", vm.toString(dead)));
        vm.prank(address(factory));
        pair.setMakerFees(lent, dead);
        feeChanges++;
    }

    function setSwapFees(uint8 pick) external {
        uint256 s = aimed ? 2 + pick % 3 : pick % 5;
        uint24 lp;
        uint24 proto;
        uint24 burn;
        if (s == 1) lp = FactoryConstants.MIN_LP_SWAP_FEE_PIPS;
        else if (s == 2) (lp, proto, burn) = (42_500, 7500, 1000);
        else if (s == 3) (lp, proto) = (300_000, 100_000);
        else if (s == 4) (lp, proto, burn) = (399_900, 100, 200_000);
        _note(string.concat("setFees lp=", vm.toString(lp), " protocol=", vm.toString(proto)));
        vm.prank(address(factory));
        pair.setFees(lp, proto, burn, 0);
        feeChanges++;
    }

    function borrowToken0(uint256 amountSeed, uint256 tickSeed) external {
        (uint256 r0, uint256 r1) = views.getReserves();
        if (r0 == 0 || r1 == 0) return;
        uint256 price = (r1 * WAD) / r0;
        if (price < OnePercentGrid.MIN_PRICE * 2) return;
        int24 currentTick =
            views.calcTickAtPrice(price, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true);
        int256 tickWide = int256(currentTick) + int256(views.getTickBuffer()) + int256(_bound(tickSeed, 1, 40));
        if (
            tickWide <= TickMath._minTick(gridOf(IUniPoolPair(address(pair))))
                || tickWide >= int256(TickMath._maxTick(gridOf(IUniPoolPair(address(pair))))) - 1
        ) return;
        int24 liqTick = int24(tickWide);
        uint128 amountOut;
        try views.getAvailableBorrow(liqTick, true) returns (uint256 onTick, uint256 inRange) {
            uint256 cap = FixedPointMathLib.min(onTick, FixedPointMathLib.min(inRange, 2e23));
            if (cap < 1e18) return;
            amountOut = uint128(_bound(amountSeed, 1e18, cap));
        } catch {
            return;
        }
        _note(string.concat("borrowToken0 amount=", vm.toString(amountOut), " liqTick=", vm.toString(int256(liqTick))));
        token1.mint(borrower, 1e27);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        ) returns (
            LoanId id, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            loanLists.add(borrower, id);
            borrows++;
        } catch (bytes memory reason) {
            _requireLoanRevert(reason, "borrow");
        }
        vm.stopPrank();
        _scan();
    }

    function warpAccrue(uint256 secondsSeed) external {
        uint256 dt = _bound(secondsSeed, 1 hours, 30 days);
        _note(string.concat("warpAccrue seconds=", vm.toString(dt)));
        vm.warp(vm.getBlockTimestamp() + dt);
        views.updateState();
        indexMoves++;
        _scan();
    }

    function repay(uint256 loanSeed, uint256 amountSeed) external {
        uint256 count = loanLists.count(borrower);
        if (count == 0) return;
        uint256 idx = loanSeed % count;
        LoanId loanId = loanLists.at(borrower, idx);
        LoanInfo memory loan = views.getLoan(loanId);
        if (loan.amount == 0 || !views.getIsLoanActive(loanId)) return;
        uint128 amount = amountSeed % 2 == 0 ? loan.amount : uint128(_bound(amountSeed, 1, loan.amount));
        uint256 mNow = views.previewInterestMultiplier0(vm.getBlockTimestamp());
        _note(string.concat("repay idx=", vm.toString(idx), " amount=", vm.toString(amount)));
        uint256 slice = uint256(loan.scaledDebt).fullMulDiv(amount, loan.amount);
        token0.mint(borrower, Repay._calcAmountToRepay(slice, mNow) + 2);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        RepayParams memory lbRepay2 = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp()),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay2, LoanBook.batchOf(address(pair), lbRepay2.loanId)) returns (
            bool, uint256, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            loanLists.sync(views, borrower, loanId);
            repays++;
        } catch (bytes memory reason) {
            _requireLoanRevert(reason, "repay");
        }
        vm.stopPrank();
        _scan();
    }

    function memberCount() external view returns (uint256 count_) {
        count_ = members.length;
    }

    function memberAt(uint256 i) external view returns (Member memory member_) {
        member_ = members[i];
    }

    function slotCount() external view returns (uint256 count_) {
        count_ = slots.length;
    }

    function slotAt(uint256 i) external view returns (Slot memory slot_) {
        slot_ = slots[i];
    }

    function checkAll() external {
        _scan();
    }

    function traceLength() external view returns (uint256 length_) {
        length_ = trace.length;
    }

    function traceAt(uint256 i) external view returns (string memory line_) {
        line_ = trace[i];
    }

    function _note(string memory line) internal {
        trace.push(line);
    }

    function wallCost() external view returns (uint256 cost_) {
        (uint256 deadCost, uint256 lentCost) = _wallCosts();
        cost_ = deadCost + lentCost;
    }

    function _place(uint8 who, uint256 sizeSeed, uint8 shape, bool lent) internal {
        address maker = makers[who % 4];
        (uint128 minAmount,) = views.getMinTokenAmounts();
        uint128 size = _size(sizeSeed, shape, minAmount);
        _note(
            string.concat(
                lent ? "placeLent maker=" : "placeNonLent maker=", vm.toString(who % 4), " size=", vm.toString(size)
            )
        );
        token0.mint(maker, size);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        try pair.placeOrder(true, tick, size, lent, address(0)) returns (uint256 id, uint128, bytes memory bookBatch) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            _register(id, maker, lent);
        } catch (bytes memory reason) {
            _requirePlacementRevert(reason);
        }
        vm.stopPrank();
        _scan();
    }

    function _size(uint256 seed, uint8 shape, uint128 minAmount) internal view returns (uint128 size_) {
        uint256 s = aimed ? shape % 5 : shape % 8;
        uint256 lo = uint256(minAmount) + 1;
        if (s == 0) return uint128(_bound(seed, lo, uint256(minAmount) * 2));
        if (s == 1) return uint128(_logUniform(seed, lo, MAX_SIZE) | 1);
        if (s == 2) return uint128(_bound(seed, lo, lo + 1e6));
        if (s == 3) return uint128(_logUniform(seed, lo, MAX_SIZE) + (seed % 9973) * 2 + 1);
        if (s == 4) return uint128(MAX_SIZE - (seed % 7) * 2 - 1);
        return uint128(_logUniform(seed, lo, 1e22));
    }

    function _logUniform(uint256 seed, uint256 lo, uint256 hi) internal pure returns (uint256 v_) {
        uint256 e = _bound(seed >> 128, 0, 21);
        uint256 mant = _bound(seed & type(uint128).max, 1, 999);
        v_ = mant * 10 ** e;
        v_ = _bound(v_, lo, hi);
    }

    function _register(uint256 id, address maker, bool lent) internal {
        Order memory o = views.getOrder(id);
        Member memory m;
        m.id = id;
        m.owner = maker;
        m.isLent = lent;
        m.version = o.bucketVersion;
        m.entryScale = o.entryScale;
        m.norm = ExecMath._normalize(lent ? o.inputShares : o.inputAmount, o.entryFactor);
        m.alive = true;
        members.push(m);
        memberIndex[id] = members.length;
        orderLists.add(maker, id);
        Slot storage s = _slot(lent, o.bucketVersion);
        if (s.membersEver != 0 && _liveCount(lent, o.bucketVersion) == 1) totalResets++;
        s.membersEver++;
        if (lent) placedLent++;
        else placedDead++;
    }

    function _toFloor(uint256 cost, uint256 seed) internal pure returns (uint256 v_) {
        v_ = cost > 4e15 ? cost - _bound(seed, 1e14, 2e15) : cost - 1;
    }

    function _wallCosts() internal view returns (uint256 deadCost_, uint256 lentCost_) {
        ExecBucket memory lentBucket = views.getExecBucket(tick, true);
        ExecBucket memory deadBucket = views.getExecBucketDead(tick, true);
        uint256 lentValue = SupplyIndex._toUnderlying(
            ExecMath._bucketResting(lentBucket.orderNormShares, lentBucket.remainingFactor), pair.ledger0().supplyIndex
        );
        uint256 deadValue = ExecMath._bucketResting(deadBucket.orderFixedNorm, deadBucket.remainingFactor);
        (uint24 lp, uint24 proto,) = views.getFeesPips();
        if (deadValue != 0) {
            deadCost_ = deadValue.fullMulDivUp(WAD, priceB).fullMulDivUp(PIPS, PIPS - lp - proto) + 1;
        }
        if (lentValue != 0) {
            lentCost_ = lentValue.fullMulDivUp(WAD, priceB).fullMulDivUp(PIPS, PIPS - lp - proto) + 1;
        }
    }

    function _bookFill(FillPre memory pre, OrderFilledData memory d, uint256 flipped) internal {
        bool lent = d.isLent;
        uint64 version = lent ? pre.lentVersion : pre.deadVersion;
        uint256 divisor = lent ? pre.lentNorm : pre.deadNorm;
        uint256 scale = lent ? pre.lentScale : pre.deadScale;
        uint256 proceeds = d.makerOutput + d.makerFee - flipped;
        assertGt(divisor, 0, "a fill accrued on a zero divisor");
        uint256 ghost = _ghostNorm(lent, version, scale);
        Slot storage s = _slot(lent, version);
        s.reserved += proceeds;
        s.fills++;
        s.accDust += divisor / ACC_SCALE + 1;
        if (scale == 0) assertEq(divisor, ghost, "a slot's norm pool is not the sum of its members' registered norms");
        else assertGe(divisor, ghost, "a rescaled slot's norm pool fell under its members' translated norms");
        assertLe(divisor - ghost, s.gapBound, "a slot's norm pool exceeds its members' by more than the rescale floors");
        if (lent) fillsLent++;
        else fillsDead++;
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            Member storage m = members[i];
            if (!m.alive || m.isLent != lent || m.version != version) continue;
            uint256 weight = _weight(m, scale);
            m.owedScaled += proceeds.fullMulDiv(weight * SCALE, divisor);
            if (weight != 0) m.fairScaled += proceeds.fullMulDiv(weight * SCALE, ghost);
            m.fills++;
            m.dust += weight;
            m.touched = true;
        }
    }

    function _weight(Member storage m, uint256 scale) internal view returns (uint256 weight_) {
        weight_ = ExecMath._translate(m.norm, scale - m.entryScale);
    }

    function _rescaled(bool lent, uint64 version) internal {
        Slot storage s = _slot(lent, version);
        s.gapBound = s.gapBound / ExecMath.SCALE_STEP + _liveCount(lent, version);
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            Member storage m = members[i];
            if (m.alive && m.isLent == lent && m.version == version) m.rescales++;
        }
    }

    function _close(bool lent, uint64 version) internal {
        _slot(lent, version).closed = true;
        massCloses++;
    }

    function _pick(uint8 who, uint256 idxSeed) internal view returns (uint256 mi_, uint256 idx_, bool ok_) {
        address maker = makers[who % 4];
        uint256 count = orderLists.count(maker);
        if (count == 0) return (0, 0, false);
        idx_ = idxSeed % count;
        uint256 id = orderLists.at(maker, idx_);
        mi_ = memberIndex[id];
        require(mi_ != 0, "an order the ghost never registered");
        mi_ -= 1;
        ok_ = true;
    }

    function _preSettle(Member storage m) internal view returns (SettlePre memory p_) {
        ExecBucket memory b = _bucketAt(m.isLent, m.version);
        p_.recon = pair.memberOutput(m.id);
        p_.pot = b.outputOwed;
        p_.potTotal = b.outputOwed;
        p_.closed = m.version != _currentVersion(m.isLent);
        p_.count = b.count;
    }

    function _postSettle(Member storage m, SettlePre memory p, Vm.Log[] memory logs, bool exit) internal {
        OrderCollectedData memory d = _collected(logs, m.id);
        assertEq(d.filledValueSettled, d.collectedOutput, "the settled amount is not the collected output");
        uint256 own = FixedPointMathLib.min(p.recon, p.pot);
        assertEq(d.collectedOutput, own, "a settle paid other than its reconstruction capped at the sub-pot");
        assertEq(_closedSlotSettled(logs, m), p.closed, "ClosedSlotSettled went out other than on a closed slot");
        uint256 swept = d.collectedOutput - own;
        uint256 capShort = p.recon - own;
        assertEq(capShort, 0, "the sub-pot cap bound a draw");
        Slot storage s = _slot(m.isLent, m.version);
        m.paid += own;
        m.swept += swept;
        m.capShort += capShort;
        m.settles++;
        m.touched = true;
        s.paidTotal += own;
        s.sweptTotal += swept;
        s.settles++;
        if (swept > worstSwept) worstSwept = swept;
        if (capShort > worstCapShort) worstCapShort = capShort;
        if (d.pruned) {
            m.alive = false;
            if (!p.closed) {
                s.exits++;
                s.wholeExits++;
                if (_liveCount(m.isLent, m.version) == 0) {
                    uint256 released = p.potTotal - own;
                    s.released += released;
                    if (released > worstReleased) worstReleased = released;
                    assertEq(_bucketAt(m.isLent, m.version).outputOwed, 0, "the last exit left a reserved residue");
                }
            } else if (p.count <= 1) {
                uint256 released = p.potTotal - own;
                s.released += released;
                if (released > worstReleased) worstReleased = released;
                assertEq(
                    _bucketAt(m.isLent, m.version).outputOwed,
                    0,
                    "the closed slot's last claimant left a reserved residue"
                );
            }
        } else {
            if (exit && !p.closed) s.exits++;
            Order memory o = views.getOrder(m.id);
            m.norm = ExecMath._normalize(m.isLent ? o.inputShares : o.inputAmount, o.entryFactor);
        }
    }

    function _collected(Vm.Log[] memory logs, uint256 id) internal view returns (OrderCollectedData memory d_) {
        bool prunedByCancel;
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory log = logs[i - 1];
            if (log.emitter != address(pair)) continue;
            if (log.topics[0] == IUniPoolPairCore.OrderCollected.selector && uint256(log.topics[2]) == id) {
                return abi.decode(log.data, (OrderCollectedData));
            }
            if (log.topics[0] == IUniPoolPairCore.OrderCancelled.selector && uint256(log.topics[2]) == id) {
                prunedByCancel = abi.decode(log.data, (OrderCancelledData)).pruned;
            }
        }
        // a cancel that prunes the order and settles nothing emits no OrderCollected: OrderCancelled's `pruned` is
        // the removal marker, and the zero draw is still checked against the reconstruction by the caller
        require(prunedByCancel, "no OrderCollected for the settled order");
        d_.pruned = true;
    }

    function _closedSlotSettled(Vm.Log[] memory logs, Member storage m) internal view returns (bool found_) {
        bytes32 slot = bytes32(TickId.unwrap(Ticks._calcTickId(tick, m.version)));
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory log = logs[i];
            if (log.emitter != address(pair) || log.topics[0] != IUniPoolPairCore.ClosedSlotSettled.selector) continue;
            assertEq(log.topics[1], slot, "ClosedSlotSettled names another slot");
            ExecBucket memory b = _bucketAt(m.isLent, m.version);
            assertEq(
                log.data,
                abi.encode(true, m.isLent, b.count, b.outputOwed, b.filledYieldValue),
                "ClosedSlotSettled carries other than the slot as the settle leaves it"
            );
            found_ = true;
        }
    }

    function _restingUpper(Member storage m) internal view returns (uint256 resting_) {
        (uint256 principal, uint256 shares,) = pair.memberResting(m.id);
        resting_ = m.isLent ? SupplyIndex._toUnderlying(shares, pair.ledger0().supplyIndex) : principal;
    }

    function _sliceAmount(uint256 seed, uint8 shape, uint256 resting) internal view returns (uint256 amountOut_) {
        uint256 s = aimed ? shape % 3 : shape % 4;
        if (s == 0) return _bound(seed, 1, FixedPointMathLib.min(resting, 1000));
        if (s == 1) return resting - _bound(seed, 0, FixedPointMathLib.min(resting - 1, 1000));
        if (s == 2) return _bound(seed, 1, resting);
        (uint128 minAmount,) = views.getMinTokenAmounts();
        if (resting <= minAmount) return 1;
        return _bound(seed, 1, resting - minAmount);
    }

    function _bucketAt(bool lent, uint64 version) internal view returns (ExecBucket memory b_) {
        b_ = lent ? pair.getExecBucket0AtVersion(tick, version) : pair.getExecBucketDead0AtVersion(tick, version);
    }

    function _currentVersion(bool lent) internal view returns (uint64 version_) {
        version_ = uint64(lent ? views.getExecTickVersion(tick, true) : views.getExecTickVersionDead(tick, true));
    }

    function _slot(bool lent, uint64 version) internal returns (Slot storage s_) {
        bytes32 key = keccak256(abi.encode(lent, version));
        uint256 i = slotIndex[key];
        if (i == 0) {
            slots.push();
            i = slots.length;
            slotIndex[key] = i;
        }
        s_ = slots[i - 1];
    }

    function _ghostNorm(bool lent, uint64 version, uint256 scale) internal view returns (uint256 sum_) {
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            Member storage m = members[i];
            if (m.alive && m.isLent == lent && m.version == version) sum_ += _weight(m, scale);
        }
    }

    function _liveCount(bool lent, uint64 version) internal view returns (uint256 count_) {
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            Member storage m = members[i];
            if (m.alive && m.isLent == lent && m.version == version) count_++;
        }
    }

    function _scan() internal {
        _checkReservation();
        _checkLentPoolsInLockstep();
        _checkWallsWithinCustody();
        uint256 n = members.length;
        for (uint256 i; i < n; ++i) {
            _checkMember(members[i]);
        }
        uint256 k = slots.length;
        for (uint256 i; i < k; ++i) {
            Slot storage s = slots[i];
            assertEq(s.sweptTotal, 0, "a closed slot's claimant swept a residue");
            assertLe(s.paidTotal, s.reserved, "a slot's members drew more than its fills reserved");
            assertLe(
                s.released,
                s.accDust + s.settles + s.fills,
                "a slot's residue exceeds the floor dust its fills and settles can leave"
            );
        }
    }

    function _checkMember(Member storage m) internal {
        Slot storage s = _slot(m.isLent, m.version);
        uint256 recon;
        uint256 pending;
        if (m.alive) {
            SettlePre memory p = _preSettle(m);
            recon = p.recon;
            pending = FixedPointMathLib.min(p.recon, p.pot);
            if (!m.touched) assertEq(recon, m.lastRecon, "a claim moved without a fill on its slot or its own settle");
            m.lastRecon = recon;
            m.touched = false;
        }
        uint256 attributed = (m.paid + m.capShort + recon) * SCALE;
        uint256 payable_ = (m.paid + pending) * SCALE;
        assertLe(attributed, m.owedScaled + m.fills, "attributed above the exact model");
        assertLe(
            m.owedScaled,
            payable_ + (m.dust / ACC_SCALE + m.settles + m.rescales + 2) * SCALE,
            "payable below the exact model by more than the floor dust"
        );
        uint256 gotScaled = (m.paid + m.swept + pending) * SCALE;
        assertLe(gotScaled, m.fairScaled + m.fills, "paid above the fair share by more than the fills' floor dust");
        assertEq(s.sweptTotal, 0, "a slot recorded a sweep");
        if (gotScaled > m.fairScaled) {
            uint256 over = (gotScaled - m.fairScaled) / SCALE;
            if (over > worstOverFair) worstOverFair = over;
            if (gotScaled - m.fairScaled > worstOverFairScaled) {
                worstOverFairScaled = gotScaled - m.fairScaled;
                worstOverFairWholeExits = s.wholeExits;
                worstOverFairSlices = s.exits - s.wholeExits;
            }
            if (s.wholeExits == 0 && over > worstOverFairWithoutWholeExit) worstOverFairWithoutWholeExit = over;
            if (s.exits == 0 && over > worstOverFairWithoutExit) worstOverFairWithoutExit = over;
        } else {
            uint256 under = (m.fairScaled - gotScaled) / SCALE;
            if (under > worstUnderFair) worstUnderFair = under;
        }
        if (attributed > m.owedScaled) {
            uint256 over = (attributed - m.owedScaled) / SCALE;
            if (over > worstOverOwed) worstOverOwed = over;
        } else {
            uint256 under = (m.owedScaled - payable_) / SCALE;
            if (under > worstUnderOwed) worstUnderOwed = under;
        }
    }

    function _checkReservation() internal view {
        uint256 sum;
        uint64 lentVersion = _currentVersion(true);
        for (uint64 v; v <= lentVersion; ++v) {
            sum += pair.getExecBucket0AtVersion(tick, v).outputOwed;
        }
        uint64 deadVersion = _currentVersion(false);
        for (uint64 v; v <= deadVersion; ++v) {
            sum += pair.getExecBucketDead0AtVersion(tick, v).outputOwed;
        }
        assertEq(pair.ledger1().fillClaimsOwed, sum, "fillClaimsOwed is not the sum of the reserved pots");
        assertGe(pair.fillPayoutBase(false), sum, "the fill payout base no longer covers the reserved pots");
    }

    function _checkLentPoolsInLockstep() internal view {
        if (pair.ledger0().supplyIndex != RAY) return;
        ExecBucket memory lentBucket = views.getExecBucket(tick, true);
        assertEq(
            lentBucket.orderNormShares,
            lentBucket.orderYieldPrincipalNorm,
            "at an unmoved index the lent share pool left the lent principal pool"
        );
    }

    function _checkWallsWithinCustody() internal view {
        ExecBucket memory lentBucket = views.getExecBucket(tick, true);
        ExecBucket memory deadBucket = views.getExecBucketDead(tick, true);
        uint256 deadResting = ExecMath._bucketResting(deadBucket.orderFixedNorm, deadBucket.remainingFactor);
        assertLe(deadResting, deadBucket.filledYieldValue, "the non-lent wall rests on more than its own custody");
        assertLe(
            deadResting + ExecMath._bucketResting(lentBucket.orderYieldPrincipalNorm, lentBucket.remainingFactor),
            pair.ledger0().orderBalance,
            "the walls rest on more principal than the side's custody"
        );
    }

    function _requireSelector(bytes memory reason, bytes4 expected, string memory what) internal pure {
        require(bytes4(reason) == expected, string.concat("unexpected revert on ", what));
    }

    function _requirePlacementRevert(bytes memory reason) internal pure {
        bytes4 sel = bytes4(reason);
        require(
            sel == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderSharesZero.selector
                || sel == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                || sel == IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                || sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
            "unexpected placement revert"
        );
    }

    function _requireLoanRevert(bytes memory reason, string memory what) internal pure {
        bytes4 sel = bytes4(reason);
        require(
            sel == IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector
                || sel == IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector
                || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                || sel == IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector
                || sel == IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector
                || sel == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector
                || sel == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                || sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                || sel == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
                || sel == IUniPoolPairCore.UniPoolPairPriceTooSmall.selector
                || sel == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector
                || sel == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector
                || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
            string.concat("unexpected revert on ", what)
        );
    }
}

abstract contract RoundingAttackFixture is Test {
    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = 10_000;
    }

    function _pairConfig() internal view virtual returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    RoundingAttackHandler internal handler;

    function _deploy(bool aimed) internal {
        _deploy(aimed, true);
    }

    function _deploy(bool aimed, bool withLoans) internal {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), _tier(), 2_000_000e18, 1_000_000e18, lp, _pairConfig()
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, one);
        int24 tick =
            TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair)))) - 1;
        handler = new RoundingAttackHandler(pair, factory, token0, token1, tick, aimed);
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](withLoans ? 14 : 12);
        selectors[0] = RoundingAttackHandler.placeLent.selector;
        selectors[1] = RoundingAttackHandler.placeNonLent.selector;
        selectors[2] = RoundingAttackHandler.fillDust.selector;
        selectors[3] = RoundingAttackHandler.fillPartial.selector;
        selectors[4] = RoundingAttackHandler.fillWhole.selector;
        selectors[5] = RoundingAttackHandler.collect.selector;
        selectors[6] = RoundingAttackHandler.cancelWhole.selector;
        selectors[7] = RoundingAttackHandler.cancelSlice.selector;
        selectors[8] = RoundingAttackHandler.setMakerFees.selector;
        selectors[9] = RoundingAttackHandler.setSwapFees.selector;
        selectors[10] = RoundingAttackHandler.warpAccrue.selector;
        selectors[11] = RoundingAttackHandler.sliceEveryOrderToTheMinimum.selector;
        if (withLoans) {
            selectors[12] = RoundingAttackHandler.borrowToken0.selector;
            selectors[13] = RoundingAttackHandler.repay.selector;
        }
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function _assertPoolNotShort() internal view {
        _assertSideNotShort(pair.ledger0(), token0.balanceOf(address(pair)), "token0");
        _assertSideNotShort(pair.ledger1(), token1.balanceOf(address(pair)), "token1");
    }

    function _assertSideNotShort(Ledger memory l, uint256 balance, string memory side) internal pure {
        uint256 owed = uint256(l.pricingReserve) + l.orderBalance + l.supplyBalance + l.collateralBalance
            + l.fillClaimsOwed + SupplyIndex._realizedFeeReserve(l.protocolFeesAccumulated, l.unrealizedInterestCut);
        assertGe(balance + l.totalBorrowed + l.frontedYield, owed, string.concat(side, " is short of what it owes"));
    }

    function _fold(string memory key, uint256 value) internal returns (uint256 max_) {
        max_ = FixedPointMathLib.max(vm.envOr(key, uint256(0)), value);
        vm.setEnv(key, vm.toString(max_));
    }

    function _track(string memory prefix, string memory name, uint256 value, uint256 calls) internal {
        string memory key = string.concat(prefix, "_", name);
        uint256 prev = vm.envOr(key, uint256(0));
        bool grew = value > prev;
        if (grew) {
            vm.setEnv(key, vm.toString(value));
            vm.setEnv(string.concat(key, "_trace"), _joinedTrace(name, value, calls));
        }
        console.log(string.concat(name, " max=", vm.toString(grew ? value : prev), " thisRun=", vm.toString(value)));
    }

    function _joinedTrace(string memory name, uint256 value, uint256 calls)
        internal
        view
        returns (string memory joined_)
    {
        uint256 n = handler.traceLength();
        joined_ = string.concat(
            "run@call",
            vm.toString(calls),
            " ",
            name,
            "=",
            vm.toString(value),
            " (overFair=",
            vm.toString(handler.worstOverFair()),
            " underFair=",
            vm.toString(handler.worstUnderFair()),
            " swept=",
            vm.toString(handler.worstSwept()),
            " capShort=",
            vm.toString(handler.worstCapShort()),
            ") actions=",
            vm.toString(n)
        );
        for (uint256 i; i < n; ++i) {
            joined_ = string.concat(joined_, "\n    ", vm.toString(i), ": ", handler.traceAt(i));
        }
    }

    function _printTrace(string memory prefix, string memory name) internal view {
        console.log(string.concat("--- trace of the run that set the ", name, " maximum ---"));
        console.log(vm.envOr(string.concat(prefix, "_", name, "_trace"), string("none")));
    }

    function _report(string memory prefix) internal {
        string memory callsKey = string.concat(prefix, "_afterInvariantCalls");
        uint256 calls = vm.envOr(callsKey, uint256(0)) + 1;
        vm.setEnv(callsKey, vm.toString(calls));
        console.log(string.concat("=== ", prefix, " (campaign maxima folded over runs) ==="));
        console.log("afterInvariant calls:", calls);
        _track(prefix, "overFair", handler.worstOverFair(), calls);
        _track(prefix, "overFairScaled1e36", handler.worstOverFairScaled(), calls);
        _track(prefix, "overFairWholeExitsAtMax", handler.worstOverFairWholeExits(), calls);
        _track(prefix, "overFairSlicesAtMax", handler.worstOverFairSlices(), calls);
        _track(prefix, "overFairWithoutWholeExit", handler.worstOverFairWithoutWholeExit(), calls);
        _track(prefix, "overFairWithoutExit", handler.worstOverFairWithoutExit(), calls);
        _track(prefix, "underFair", handler.worstUnderFair(), calls);
        _track(prefix, "overOwed", handler.worstOverOwed(), calls);
        _track(prefix, "underOwed", handler.worstUnderOwed(), calls);
        _track(prefix, "swept", handler.worstSwept(), calls);
        _track(prefix, "released", handler.worstReleased(), calls);
        _track(prefix, "capShort", handler.worstCapShort(), calls);
        _printTrace(prefix, "overFair");
        _printTrace(prefix, "underFair");
        _printTrace(prefix, "swept");
        _printTrace(prefix, "capShort");
        console.log("fillsLent      :", _fold(string.concat(prefix, "_fillsLent"), handler.fillsLent()));
        console.log("fillsDead      :", _fold(string.concat(prefix, "_fillsDead"), handler.fillsDead()));
        console.log("massCloses     :", _fold(string.concat(prefix, "_massCloses"), handler.massCloses()));
        console.log("collects       :", _fold(string.concat(prefix, "_collects"), handler.collects()));
        console.log("wholeCancels   :", _fold(string.concat(prefix, "_wholeCancels"), handler.wholeCancels()));
        console.log("rehomes        :", _fold(string.concat(prefix, "_rehomes"), handler.rehomes()));
        console.log("slices         :", _fold(string.concat(prefix, "_slices"), handler.slices()));
        console.log("borrows        :", _fold(string.concat(prefix, "_borrows"), handler.borrows()));
        console.log("repays         :", _fold(string.concat(prefix, "_repays"), handler.repays()));
        console.log("indexMoves     :", _fold(string.concat(prefix, "_indexMoves"), handler.indexMoves()));
        console.log("totalResets    :", _fold(string.concat(prefix, "_totalResets"), handler.totalResets()));
        console.log(
            "unfillableWholeFills:",
            _fold(string.concat(prefix, "_unfillableWholeFills"), handler.unfillableWholeFills())
        );
        console.log("placedLent     :", _fold(string.concat(prefix, "_placedLent"), handler.placedLent()));
        console.log("placedDead     :", _fold(string.concat(prefix, "_placedDead"), handler.placedDead()));
    }
}

contract UniPoolPairRoundingAttackInvariantsTest is RoundingAttackFixture {
    function setUp() public virtual {
        _deploy(false);
    }

    function invariant_everyMemberStaysWithinTheRoundingBoundOfTheExactModel() public {
        handler.checkAll();
        _assertPoolNotShort();
    }

    function afterInvariant() external {
        _report("ATK_COLD");
    }
}

contract UniPoolPairRoundingAttackAimedInvariantsTest is RoundingAttackFixture {
    function setUp() public virtual {
        _deploy(true);
    }

    function invariant_dustFillsOffLatticeJoinsAndBigFeesStayWithinTheRoundingBound() public {
        handler.checkAll();
        _assertPoolNotShort();
    }

    function afterInvariant() external {
        _report("ATK_AIMED");
    }
}

contract UniPoolPairRoundingAttackQuietSideInvariantsTest is RoundingAttackFixture {
    function setUp() public virtual {
        _deploy(false, false);
    }

    function invariant_aLentWallOnASideThatNeverBorrowedStaysInLockstepAndFillable() public {
        handler.checkAll();
        _assertPoolNotShort();
        assertEq(pair.ledger0().supplyIndex, RAY, "the token0 index moved on a side that never borrowed");
        _assertSubstantialLentWallQuotesAFill();
    }

    function _assertSubstantialLentWallQuotesAFill() internal view {
        IUniPoolPair views = IUniPoolPair(address(pair));
        int24 tick = handler.tick();
        ExecBucket memory lentBucket = views.getExecBucket(tick, true);
        (uint128 minAmount,) = views.getMinTokenAmounts();
        uint256 lentResting = ExecMath._bucketResting(lentBucket.orderYieldPrincipalNorm, lentBucket.remainingFactor);
        if (lentBucket.count == 0 || lentResting < uint256(minAmount) * 4) return;
        ExecBucket memory deadBucket = views.getExecBucketDead(tick, true);
        uint256 deadResting = ExecMath._bucketResting(deadBucket.orderFixedNorm, deadBucket.remainingFactor);
        uint128 out;
        try views.quoteFillTick(true, tick, uint128(handler.wallCost() * 3)) returns (uint128 quoted, uint128) {
            out = quoted;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "unexpected quote revert");
        }
        assertGt(out, deadResting, "a substantial lent wall quotes no fill on a side that never borrowed");
    }

    function afterInvariant() external {
        _report("ATK_QUIET");
    }
}

contract UniPoolPairRoundingAttackDifferentialTest is RoundingAttackFixture {
    address internal probe = address(0xD1FF);

    function setUp() public {
        _deploy(true);
    }

    function _drive(uint256 seed, uint256 steps) internal returns (uint256 seed_) {
        seed_ = seed;
        for (uint256 i; i < steps; ++i) {
            seed_ = uint256(keccak256(abi.encode(seed_)));
            uint256 action = seed_ % 10;
            uint8 who = uint8(seed_ >> 8);
            uint8 shape = uint8(seed_ >> 16);
            uint256 arg = uint256(keccak256(abi.encode(seed_, i)));
            if (action == 0) handler.placeLent(who, arg, shape);
            else if (action == 1) handler.placeNonLent(who, arg, shape);
            else if (action == 2) handler.fillDust(arg, shape % 2 == 0);
            else if (action <= 4) handler.fillPartial(arg, shape);
            else if (action == 5) handler.fillWhole(arg, shape % 2 == 0);
            else if (action == 6) handler.collect(who, arg);
            else if (action == 7) handler.cancelSlice(who, arg, arg >> 1, shape);
            else if (action == 8) handler.setMakerFees(who, shape);
            else handler.setSwapFees(shape);
        }
    }

    /// forge-config: default.fuzz.runs = 20
    function testFuzz_quoteFillTickMatchesFillTickOnRoundingHeavyStates(uint256 seed) public {
        handler.placeLent(0, seed, 1);
        handler.placeNonLent(1, seed >> 1, 3);
        seed = _drive(seed, 24);
        pair.updateState();
        uint256 cost = handler.wallCost();
        vm.assume(cost > 1);
        uint128[5] memory amounts = [
            uint128(1),
            uint128(_bound(seed, 1, 1000)),
            uint128(_bound(seed >> 32, 1, cost)),
            uint128(cost / 2 + 1),
            uint128(cost * 2)
        ];
        for (uint256 i; i < amounts.length; ++i) {
            _diffFill(amounts[i]);
        }
    }

    function _diffFill(uint128 amountIn) internal {
        uint256 snapshot = vm.snapshotState();
        bool quoteOk;
        bytes4 quoteSel;
        uint128 qOut;
        uint128 qIn;
        try IUniPoolPair(address(pair)).quoteFillTick(true, handler.tick(), amountIn) returns (uint128 o, uint128 i) {
            quoteOk = true;
            qOut = o;
            qIn = i;
        } catch (bytes memory reason) {
            quoteSel = bytes4(reason);
        }
        token1.mint(probe, amountIn);
        vm.startPrank(probe);
        token1.approve(address(pair), type(uint256).max);
        uint256 b0 = token0.balanceOf(probe);
        uint256 b1 = token1.balanceOf(probe);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: handler.tick(), amountIn: amountIn, amountOut: 0, to: probe })
        ) returns (
            uint128 out, uint128 used
        ) {
            assertTrue(quoteOk, "the fill executed where the quote reverted");
            assertEq(out, qOut, "quoteFillTick amountOut differs from fillTick");
            assertEq(used, qIn, "quoteFillTick amountInUsed differs from fillTick");
            assertEq(token0.balanceOf(probe) - b0, out, "fillTick paid a different token0 amount than it returned");
            assertEq(b1 - token1.balanceOf(probe), used, "fillTick pulled a different token1 amount than it returned");
        } catch (bytes memory reason) {
            assertFalse(quoteOk, "the quote succeeded where the fill reverted");
            assertEq(bytes4(reason), quoteSel, "the quote and the fill revert differently");
        }
        vm.stopPrank();
        vm.revertToState(snapshot);
    }

    /// forge-config: default.fuzz.runs = 20
    function testFuzz_quoteAmountOutMatchesSwapOnRoundingHeavyStates(uint256 seed) public {
        uint256 cost;
        (seed, cost) = _roundingHeavyStateBeforeTheWall(seed);
        uint256[7] memory amounts = _amountsAimedAtTheWall(seed, cost);
        uint256 wallHits;
        for (uint256 i; i < amounts.length; ++i) {
            wallHits += _diffSwap(uint128(amounts[i]));
        }
        assertGt(wallHits, 0, "no swap crossed the wall");
    }

    function _roundingHeavyStateBeforeTheWall(uint256 seed) internal returns (uint256 seed_, uint256 cost_) {
        handler.placeLent(0, seed, 1);
        handler.placeNonLent(1, seed >> 1, 3);
        seed_ = _drive(seed, 24);
        pair.updateState();
        cost_ = handler.wallCost();
        vm.assume(cost_ > 1);
        vm.assume(TickMath._calcPriceAtTick(handler.tick(), gridOf(IUniPoolPair(address(pair)))) < pair.spotWad());
        uint128 fillable;
        try IUniPoolPair(address(pair)).quoteFillTick(true, handler.tick(), uint128(cost_ * 3)) returns (
            uint128 o, uint128
        ) {
            fillable = o;
        } catch { }
        vm.assume(fillable > 0);
    }

    function _diffSwap(uint128 amountIn) internal returns (uint256 wallHit_) {
        uint256 snapshot = vm.snapshotState();
        bool quoteOk;
        bytes4 quoteSel;
        uint128 qOut;
        uint256 wallOut;
        try IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn) returns (
            uint128 o, uint256 w, uint256, uint256
        ) {
            quoteOk = true;
            qOut = o;
            wallOut = w;
        } catch (bytes memory reason) {
            quoteSel = bytes4(reason);
        }
        token1.mint(probe, amountIn);
        vm.startPrank(probe);
        token1.approve(address(pair), type(uint256).max);
        uint256 b0 = token0.balanceOf(probe);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: probe, callBackData: "" })
        ) {
            assertTrue(quoteOk, "the swap executed where the quote reverted");
            assertEq(token0.balanceOf(probe) - b0, qOut, "quoteAmountOut differs from the swap's delivery");
            if (wallOut > 0) wallHit_ = 1;
        } catch (bytes memory reason) {
            assertFalse(quoteOk, "the quote succeeded where the swap reverted");
            assertEq(bytes4(reason), quoteSel, "the quote and the swap revert differently");
        }
        vm.stopPrank();
        vm.revertToState(snapshot);
    }

    function _amountsAimedAtTheWall(uint256 seed, uint256 cost) internal view returns (uint256[7] memory amounts_) {
        (, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        (bool smallestPriced,) = _quoteWallOut(1e15);
        assertTrue(smallestPriced, "the smallest swap is priced");
        uint256 lastQuoted = _lastQuotedAmountIn(1e15, FixedPointMathLib.min(r1 * 16 + cost * 3, type(uint128).max - 1));
        (, uint256 wallOutAtTheEnd) = _quoteWallOut(lastQuoted);
        assertGt(wallOutAtTheEnd, 0, "the last quoted swap reaches the wall");
        uint256 atTheWall = _firstAmountInAtTheWall(1e15, lastQuoted);
        amounts_ = [
            atTheWall - 1,
            atTheWall,
            FixedPointMathLib.min(atTheWall + cost / 3, lastQuoted),
            FixedPointMathLib.min(atTheWall + cost, lastQuoted),
            _bound(seed, atTheWall, lastQuoted),
            lastQuoted,
            lastQuoted + 1
        ];
    }

    function _lastQuotedAmountIn(uint256 lo, uint256 hi) internal view returns (uint256 lastQuoted_) {
        (bool pricedAtHi,) = _quoteWallOut(hi);
        if (pricedAtHi) return hi;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (bool priced,) = _quoteWallOut(mid);
            if (priced) lo = mid;
            else hi = mid;
        }
        lastQuoted_ = lo;
    }

    function _firstAmountInAtTheWall(uint256 lo, uint256 hi) internal view returns (uint256 first_) {
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (bool priced, uint256 wallOut) = _quoteWallOut(mid);
            if (priced && wallOut > 0) hi = mid;
            else lo = mid;
        }
        first_ = hi;
    }

    function _quoteWallOut(uint256 amountIn) internal view returns (bool priced_, uint256 wallOut_) {
        try IUniPoolPair(address(pair)).quoteAmountOut(true, uint128(amountIn)) returns (
            uint128, uint256 w, uint256, uint256
        ) {
            (priced_, wallOut_) = (true, w);
        } catch { }
    }
}

contract UniPoolPairRoundingAttackTargetedTest is RoundingAttackFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant SCALE = 1e36;
    uint256 internal constant FILLS = 48;
    address internal attacker = address(0xA77);
    address internal victim = address(0x71C);
    address internal filler = address(0xF111);

    struct Model {
        uint256 owedA;
        uint256 owedV;
        uint256 owedB;
        uint256 reserved;
    }

    function setUp() public {
        _deploy(false);
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setMakerFees(uint24(PIPS), uint24(PIPS), one);
        vm.prank(address(factory));
        pair.setFees(399_900, 100, 0, 0);
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _place(address who, uint128 amount, bool lent) internal returns (uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, handler.tick(), amount, lent, address(0));
        vm.stopPrank();
    }

    function _fill(uint128 amountIn) internal returns (uint256 proceeds_) {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: handler.tick(), amountIn: amountIn, amountOut: 0, to: filler })
        );
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) {
                continue;
            }
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            proceeds_ += d.makerOutput + d.makerFee;
        }
    }

    function _collect(address who, uint256 id, uint256 idx) internal returns (uint256 out_) {
        vm.prank(who);
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256 collected, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            out_ = collected;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "only an empty claim");
        }
    }

    function _bucket(bool lent) internal view returns (ExecBucket memory b_) {
        b_ = lent ? _views().getExecBucket(handler.tick(), true) : _views().getExecBucketDead(handler.tick(), true);
    }

    function _norm(uint256 id, bool lent) internal view returns (uint256 norm_) {
        Order memory o = _views().getOrder(id);
        norm_ = ExecMath._normalize(lent ? o.inputShares : o.inputAmount, o.entryFactor);
    }

    function _recon(uint256 id) internal view returns (uint256 recon_) {
        recon_ = pair.memberOutput(id);
    }

    function _depleteToTheRescaleFloor(bool lent) internal {
        uint256 cost = handler.wallCost();
        _fill(uint128(cost - cost / 500_000));
        ExecBucket memory b = _bucket(lent);
        assertEq(b.scale, 0, "the deep fill stops above the rescale floor");
        assertGt(b.remainingFactor, ExecMath.RESCALE_FLOOR, "the deep fill does not rescale the slot");
        assertLe(b.remainingFactor, 4 * ExecMath.RESCALE_FLOOR, "the deep fill leaves the deepest live factor");
    }

    function _size() internal view returns (uint128 size_) {
        (uint256 onTick,) = _views().getAvailableLentOrder(handler.tick(), true);
        size_ = uint128(FixedPointMathLib.min(6e23, onTick / 4));
        assertGe(size_, 1e23, "the tick admits a large lent order");
    }

    function _runDustFills(bool lent, uint256 idA, uint256 idV, uint256 idB, uint128 amountIn)
        internal
        returns (Model memory m)
    {
        uint256 nA = _norm(idA, lent);
        uint256 nV = _norm(idV, lent);
        uint256 nB = _norm(idB, lent);
        for (uint256 k; k < FILLS; ++k) {
            ExecBucket memory b = _bucket(lent);
            uint256 divisor = lent ? b.orderNormShares : b.orderFixedNorm;
            assertEq(divisor, nA + nV + nB, "the divisor is the sum of the registered norms");
            uint256 p = _fill(amountIn);
            assertGt(p, 0, "the dust fill reserved output");
            m.reserved += p;
            m.owedA += p.fullMulDiv(nA * SCALE, divisor);
            m.owedV += p.fullMulDiv(nV * SCALE, divisor);
            m.owedB += p.fullMulDiv(nB * SCALE, divisor);
        }
    }

    function _over(uint256 recon, uint256 owedScaled) internal pure returns (uint256 over_) {
        over_ = recon * SCALE > owedScaled + FILLS ? (recon * SCALE - owedScaled) / SCALE + 1 : 0;
    }

    function test_lentFloorDust_hugeJoinerAtTheDeepestLiveFactorTakesNothingAboveItsExactShare() public {
        uint128 size = _size();
        uint256 idA = _place(attacker, size, true);
        _depleteToTheRescaleFloor(true);
        _collect(attacker, idA, 0);
        uint256 idV = _place(victim, size, true);
        uint256 idB = _place(attacker, size, true);
        assertGt(_norm(idB, true), RAY * 100, "the joiner's registered norm dwarfs RAY");
        uint256 potBefore = _bucket(true).outputOwed;
        assertLe(potBefore, 1, "the floor fill left more than its own floor wei behind");

        Model memory m = _runDustFills(true, idA, idV, idB, uint128(8 * _divisorOverRay(true)));
        assertEq(_over(_recon(idB), m.owedB), 0, "the attacker reconstructs above its exact share");
        assertEq(_over(_recon(idV), m.owedV), 0, "the victim reconstructs above its exact share");

        Settled memory g = _settleAll(idA, idV, idB);
        _assertLentSettlement(idV, m, g, potBefore);
        _cancelAll(idA, idV, idB, true);
    }

    struct Settled {
        uint256 gotA;
        uint256 gotV;
        uint256 gotB;
    }

    function _divisorOverScale(bool lent) internal view returns (uint256 perFill_) {
        ExecBucket memory b = _bucket(lent);
        perFill_ = (lent ? b.orderNormShares : b.orderFixedNorm) / ACC_SCALE;
    }

    function _divisorOverRay(bool lent) internal view returns (uint256 perFill_) {
        ExecBucket memory b = _bucket(lent);
        perFill_ = (lent ? b.orderNormShares : b.orderFixedNorm) / RAY;
    }

    function _settleAll(uint256 idA, uint256 idV, uint256 idB) internal returns (Settled memory g_) {
        g_.gotB = _collect(attacker, idB, 1);
        g_.gotV = _collect(victim, idV, 0);
        g_.gotA = _collect(attacker, idA, 0);
    }

    function _assertLentSettlement(uint256 idV, Model memory m, Settled memory g, uint256 potBefore) internal {
        assertLe(g.gotB * SCALE, m.owedB + FILLS, "the attacker drew above its exact share");
        assertLe(g.gotV * SCALE, m.owedV + FILLS, "the victim drew above its exact share");
        assertLe(g.gotB + g.gotV + g.gotA, m.reserved, "the makers drew more than the fills reserved");
        uint256 theft = g.gotB > m.owedB / SCALE ? g.gotB - m.owedB / SCALE : 0;
        uint256 victimLoss = m.owedV / SCALE > g.gotV ? m.owedV / SCALE - g.gotV : 0;
        uint256 residue = m.reserved - g.gotB - g.gotV - g.gotA;
        console.log("lent: divisor / RAY (wei per fill bound)            :", _divisorOverRay(true));
        console.log("lent: reserved by the dust fills (wei of token1)    :", m.reserved);
        console.log("lent: attacker paid above its exact share (wei)     :", theft);
        console.log("lent: victim paid below its exact share (wei)       :", victimLoss);
        console.log("lent: residue left unowned after all collects       :", residue);
        assertEq(theft, 0, "the attacker took something above its exact share");
        assertLe(
            victimLoss, FILLS * (_norm(idV, true) / ACC_SCALE + 1) + 1, "the victim lost more than its own floor dust"
        );
        assertLe(
            residue, FILLS * (_divisorOverScale(true) + 1) + 3, "the floor residue exceeds fills * divisor / ACC_SCALE"
        );
        assertEq(_bucket(true).outputOwed, potBefore + residue, "the residue stays reserved while members rest");
    }

    function _cancelAll(uint256 idA, uint256 idV, uint256 idB, bool lent) internal {
        vm.prank(attacker);
        pair.cancelOrder(idB, 0, false, address(0));
        vm.prank(victim);
        pair.cancelOrder(idV, 0, false, address(0));
        vm.prank(attacker);
        pair.cancelOrder(idA, 0, false, address(0));
        assertEq(_bucket(lent).outputOwed, 0, "the last exit releases the residue");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation is fully released");
        _assertPoolNotShort();
    }

    function test_nonLentFloorDust_hugeJoinerAtTheDeepestLiveFactorNeverDrawsAboveExactAndResidueIsBounded() public {
        uint128 size = 6e23;
        uint256 idA = _place(attacker, size, false);
        _depleteToTheRescaleFloor(false);
        _collect(attacker, idA, 0);
        uint256 idV = _place(victim, size, false);
        uint256 idB = _place(attacker, size, false);
        uint256 nB = _norm(idB, false);
        assertGt(nB, RAY * 100, "the joiner's registered norm dwarfs RAY");
        uint256 perFillBound = (nB + _norm(idV, false) + _norm(idA, false)) / ACC_SCALE;
        uint256 potBefore = _bucket(false).outputOwed;
        assertLe(potBefore, 1, "the floor fill left more than its own floor wei behind");

        Model memory m = _runDustFills(false, idA, idV, idB, uint128(2 * (nB / RAY)));
        assertEq(_over(_recon(idB), m.owedB), 0, "a non-lent member reconstructs above its exact share");
        assertEq(_over(_recon(idV), m.owedV), 0, "a non-lent member reconstructs above its exact share");

        uint256 gotB = _collect(attacker, idB, 1);
        uint256 gotV = _collect(victim, idV, 0);
        uint256 gotA = _collect(attacker, idA, 0);
        assertLe(gotB * SCALE, m.owedB + FILLS, "the attacker drew above its exact share");
        assertLe(gotV * SCALE, m.owedV + FILLS, "the victim drew above its exact share");
        uint256 residue = m.reserved - gotB - gotV - gotA;
        console.log("non-lent: divisor / ACC_SCALE (wei per fill bound)  :", perFillBound);
        console.log("non-lent: reserved by the dust fills (wei of token1):", m.reserved);
        console.log("non-lent: residue left unowned after all collects   :", residue);
        assertLe(residue, FILLS * (perFillBound + 1) + 3, "the floor residue exceeds fills * divisor / ACC_SCALE");
        assertEq(_bucket(false).outputOwed, potBefore + residue, "the residue stays reserved while members rest");

        vm.prank(attacker);
        pair.cancelOrder(idB, 0, false, address(0));
        vm.prank(victim);
        pair.cancelOrder(idV, 0, false, address(0));
        vm.prank(attacker);
        pair.cancelOrder(idA, 0, false, address(0));
        assertEq(_bucket(false).outputOwed, 0, "the last exit releases the residue");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation is fully released");
        _assertPoolNotShort();
    }
}

contract UniPoolPairRoundingAttackInvariantsCeilingCurveTest is UniPoolPairRoundingAttackInvariantsTest {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}

contract UniPoolPairRoundingAttackAimedInvariantsCeilingCurveTest is UniPoolPairRoundingAttackAimedInvariantsTest {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}

contract UniPoolPairRoundingAttackQuietSideInvariantsCeilingCurveTest is
    UniPoolPairRoundingAttackQuietSideInvariantsTest
{
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}

/// forge-config: default.fuzz.runs = 20
contract UniPoolPairRoundingAttackDifferentialCeilingCurveTest is UniPoolPairRoundingAttackDifferentialTest {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}
