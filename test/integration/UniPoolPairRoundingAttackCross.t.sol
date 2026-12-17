// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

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
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { ACC_SCALE, PIPS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { FillHarnessBook, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using FillHarnessBook for UniPoolPairFillHarness;

abstract contract UniPoolPairRoundingAttackCrossBase is Test {
    bytes4 constant PANIC = 0x4e487b71;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal alice = address(0xA11);
    address internal bob = address(0xB0B);
    address internal carol = address(0xCA201);
    address internal dave = address(0xDA4E);
    address internal erin = address(0xE217);
    address internal frank = address(0xF2A7);
    address internal filler = address(0xF111);
    address internal taker = address(0x7A4E);
    address internal borrower = address(0xB0B0);

    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    uint256 internal u0;
    uint256 internal u1;
    uint128 internal min0;

    struct Reserved {
        uint256 output;
        uint256 fee;
        uint256 flipped;
        uint256 fills;
    }

    struct Actor {
        address who;
        uint256 id;
        uint8 kind;
    }

    struct Collected {
        uint256 paid1;
        uint256 paid0;
        uint256 settled;
        bool pruned;
    }

    struct SideDelta {
        uint256 claims;
        uint256 protocolFees;
        uint256 reserve;
    }

    Actor[] internal book;

    function _decimals() internal pure virtual returns (uint8 dec0, uint8 dec1);

    function setUp() public {
        (uint8 dec0, uint8 dec1) = _decimals();
        u0 = 10 ** dec0;
        u1 = 10 ** dec1;
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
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
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);
        uint128 g0 = uint128(2_000_000 * u0);
        uint128 g1 = uint128(1_000_000 * u1);
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, g0, g1, lp, unguardedPairCreationConfig()
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory one = _one();
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, one);
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, one);
        (min0,) = _p().getMinTokenAmounts();
    }

    function _one() internal view returns (IUniPoolPair[] memory one) {
        one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
    }

    function _p() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    function _setMakerFees(uint24 lentPips, uint24 nonLentPips) internal {
        factory.setMakerFees(lentPips, nonLentPips, _one());
    }

    function _setSwapFees(uint24 lpPips, uint24 protocolPips) internal {
        (,, uint24 burn) = _p().getFeesPips();
        factory.setFees(lpPips, protocolPips, burn, 0, 0, 0, 0, _one());
    }

    function _tick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) - 1;
    }

    function _next(uint256 seed) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed)));
    }

    function _absDiff(uint256 x, uint256 y) internal pure returns (uint256) {
        return x > y ? x - y : y - x;
    }

    function _placeOrder(address who, uint128 amount, int24 tick, bool lent) internal returns (uint256 id) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(true, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _placeLiquidity(address who, uint128 amount, int24 tick) internal returns (uint256 shares) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (shares,,) = pair.placeLiquidity(tick, amount, 0, 0, address(0));
        vm.stopPrank();
    }

    function _fill(int24 tick, uint128 amountIn) internal returns (Reserved memory r) {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler }));
        vm.stopPrank();
        r = _parseFills(vm.getRecordedLogs());
    }

    function _fillRaw(int24 tick, uint128 amountIn) internal returns (uint128 out, uint128 used) {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        (out, used) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler })
        );
        vm.stopPrank();
    }

    function _tryFill(int24 tick, uint128 amountIn) internal returns (Reserved memory r, bool ok) {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler })
        ) {
            ok = true;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "dust fill: only a skip");
        }
        vm.stopPrank();
        r = _parseFills(vm.getRecordedLogs());
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal returns (uint256 out, Reserved memory r) {
        DecimalMockERC20 tin = isToken0Out ? token1 : token0;
        DecimalMockERC20 tout = isToken0Out ? token0 : token1;
        tin.mint(taker, amountIn);
        uint256 before = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        r = _parseFills(vm.getRecordedLogs());
        out = tout.balanceOf(taker) - before;
    }

    function _parseFills(Vm.Log[] memory logs) internal view returns (Reserved memory r) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                (uint128 flippedValue,,) = abi.decode(logs[i].data, (uint128, uint128, uint232));
                r.flipped += flippedValue;
            }
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            r.output += d.makerOutput;
            r.fee += d.makerFee;
            r.fills++;
        }
    }

    function _kept(Reserved memory r) internal pure returns (uint256) {
        return r.output + r.fee - r.flipped;
    }

    function _lastCollected(Vm.Log[] memory logs) internal pure returns (uint256 settled, bool pruned, bool found) {
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] != IUniPoolPairCore.OrderCollected.selector) continue;
            OrderCollectedData memory d = abi.decode(logs[i - 1].data, (OrderCollectedData));
            assertEq(d.filledValueSettled, d.collectedOutput, "OrderCollected: settled != collected");
            return (d.collectedOutput, d.pruned, true);
        }
    }

    function _cancelPruned(Vm.Log[] memory logs) internal pure returns (bool pruned_) {
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] != IUniPoolPairCore.OrderCancelled.selector) continue;
            return abi.decode(logs[i - 1].data, (OrderCancelledData)).pruned;
        }
        revert("no OrderCancelled for the cancelled order");
    }

    function _collect(address who, uint256 id) internal returns (Collected memory c) {
        uint256 b1 = token1.balanceOf(who);
        vm.recordLogs();
        vm.prank(who);
        (uint256 collected,) = pair.collectOrder(id, address(0));
        (c.settled, c.pruned,) = _lastCollected(vm.getRecordedLogs());
        c.paid1 = token1.balanceOf(who) - b1;
        assertEq(c.paid1, collected, "collect: return != token delta");
        assertEq(c.settled, collected, "collect: event != return");
    }

    function _collectIfAny(address who, uint256 id) internal returns (Collected memory c) {
        uint256 b1 = token1.balanceOf(who);
        vm.recordLogs();
        vm.prank(who);
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            (c.settled, c.pruned,) = _lastCollected(vm.getRecordedLogs());
        } catch (bytes memory reason) {
            assertEq(
                bytes4(reason), IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "collect: only an empty claim"
            );
        }
        c.paid1 = token1.balanceOf(who) - b1;
    }

    function _cancel(address who, uint256 id, bool requireCash) internal returns (Collected memory c) {
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        vm.recordLogs();
        vm.prank(who);
        pair.cancelOrder(id, 0, requireCash, address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        (c.settled, c.pruned, found) = _lastCollected(logs);
        if (!found) c.pruned = _cancelPruned(logs);
        c.paid0 = token0.balanceOf(who) - b0;
        c.paid1 = token1.balanceOf(who) - b1;
        assertEq(c.paid1, c.settled, "cancel: settled output != token delta");
    }

    function _closeLiquidity(address who, int24 tick, uint256 fraction) internal returns (Collected memory c) {
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        vm.prank(who);
        (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, fraction, address(0));
        c.paid0 = token0.balanceOf(who) - b0;
        c.paid1 = token1.balanceOf(who) - b1;
        assertEq(c.paid0, paid0, "close: token0 return != token delta");
        assertEq(c.paid1, paid1, "close: token1 return != token delta");
        c.pruned = _p().getLiquidityPosition(who, tick).shares == 0;
    }

    struct Outcome {
        uint256[] paid;
        uint256 settled;
        uint256 released;
        uint256 potsLeft;
    }

    function _settleActor(Actor memory x, int24 tick) internal returns (uint256 paid1, uint256 settled) {
        uint256 before = token1.balanceOf(x.who);
        Collected memory c;
        if (x.kind == 0) c = _collectIfAny(x.who, x.id);
        else if (x.kind == 1) c = _cancel(x.who, x.id, false);
        else c = _closeLiquidity(x.who, tick, WAD);
        paid1 = token1.balanceOf(x.who) - before;
        settled = c.settled;
    }

    function _settleInOrder(Actor[] memory a, uint8[] memory order, int24 tick) internal returns (Outcome memory o) {
        uint256 snap = vm.snapshotState();
        uint256 claimsBefore = pair.ledger1().fillClaimsOwed;
        o.paid = new uint256[](a.length);
        for (uint256 i; i < order.length; ++i) {
            (uint256 paid1, uint256 settled) = _settleActor(a[order[i]], tick);
            o.paid[order[i]] = paid1;
            o.settled += settled;
            _assertIdentity(tick, "settle step");
        }
        (o.potsLeft,) = _potSum(tick);
        o.released = claimsBefore - o.potsLeft - o.settled;
        _assertClosedSlotsDrained(tick);
        vm.revertToState(snap);
    }

    function _assertClosedSlotsDrained(int24 tick) internal view {
        uint232 v = _p().getExecTickVersion(tick, true);
        for (uint232 k; k < v; ++k) {
            ExecBucket memory b = pair.getExecBucket0AtVersion(tick, k);
            assertEq(b.outputOwed, 0, "a closed lent slot keeps a pot after its last claimant");
            assertEq(b.count, 0, "a closed lent slot keeps a claimant");
        }
        v = _p().getExecTickVersionDead(tick, true);
        for (uint232 k; k < v; ++k) {
            ExecBucket memory b = pair.getExecBucketDead0AtVersion(tick, k);
            assertEq(b.outputOwed, 0, "a closed dead slot keeps a pot after its last claimant");
            assertEq(b.count, 0, "a closed dead slot keeps a claimant");
        }
    }

    function _dyn5(uint8[5] memory p) internal pure returns (uint8[] memory d) {
        d = new uint8[](5);
        for (uint256 i; i < 5; ++i) {
            d[i] = p[i];
        }
    }

    function _dyn6(uint8[6] memory p) internal pure returns (uint8[] memory d) {
        d = new uint8[](6);
        for (uint256 i; i < 6; ++i) {
            d[i] = p[i];
        }
    }

    function _sum(uint256[] memory v) internal pure returns (uint256 s) {
        for (uint256 i; i < v.length; ++i) {
            s += v[i];
        }
    }

    function _potSum(int24 tick) internal view returns (uint256 sum1, uint256 sum0) {
        uint232 v = _p().getExecTickVersion(tick, true);
        for (uint232 k; k <= v; ++k) {
            sum1 += pair.getExecBucket0AtVersion(tick, k).outputOwed;
        }
        v = _p().getExecTickVersionDead(tick, true);
        for (uint232 k; k <= v; ++k) {
            sum1 += pair.getExecBucketDead0AtVersion(tick, k).outputOwed;
        }
        v = _p().getExecTickVersion(tick, false);
        for (uint232 k; k <= v; ++k) {
            sum0 += pair.getExecBucket1AtVersion(tick, k).outputOwed;
        }
        v = _p().getExecTickVersionDead(tick, false);
        for (uint232 k; k <= v; ++k) {
            sum0 += pair.getExecBucketDead1AtVersion(tick, k).outputOwed;
        }
    }

    function _assertSubPots(int24 tick) internal view {
        ExecBucket memory b = _p().getExecBucketDead(tick, true);
        assertLe(b.potNorm, b.orderFixedNorm, "dead0 cell pot above its bucket");
        b = _p().getExecBucketDead(tick, false);
        assertLe(b.potNorm, b.orderFixedNorm, "dead1 cell pot above its bucket");
    }

    function _assertIdentity(int24 tick, string memory tag) internal view {
        (uint256 s1, uint256 s0) = _potSum(tick);
        assertEq(pair.ledger1().fillClaimsOwed, s1, string.concat("token1 fillClaimsOwed != sum of pots: ", tag));
        assertEq(pair.ledger0().fillClaimsOwed, s0, string.concat("token0 fillClaimsOwed != sum of pots: ", tag));
        assertGe(pair.fillPayoutBase(false), s1, string.concat("token1 fill base below the claims: ", tag));
        assertGe(pair.fillPayoutBase(true), s0, string.concat("token0 fill base below the claims: ", tag));
        _assertSubPots(tick);
        _assertLentPoolsInLockstep(tick, tag);
    }

    function _assertLentPoolsInLockstep(int24 tick, string memory tag) internal view {
        if (pair.ledger0().supplyIndex != RAY) return;
        ExecBucket memory lentBucket = _p().getExecBucket(tick, true);
        assertEq(
            lentBucket.orderNormShares,
            lentBucket.orderYieldPrincipalNorm,
            string.concat("at an unmoved index the lent share pool left the lent principal pool: ", tag)
        );
    }

    function _surplus1() internal view returns (uint256) {
        return pair.fillPayoutBase(false) - pair.ledger1().fillClaimsOwed;
    }

    function _side1() internal view returns (SideDelta memory s) {
        s.claims = pair.ledger1().fillClaimsOwed;
        s.protocolFees = pair.ledger1().protocolFeesAccumulated;
        s.reserve = pair.ledger1().pricingReserve;
    }

    function _liqTick0() internal view returns (int24) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        (,,,, uint64 p0, uint64 p1) = _p().getCurveParams();
        uint256 price = (r1 * p1 * WAD) / (r0 * p0);
        return _p().calcTickAtPrice(price, _p().getInterestMultiplier0(), _p().previewYieldAccumulator(true), true)
            + _p().getTickBuffer() + 6;
    }

    function _borrowToken0(uint128 amount) internal returns (LoanId loanId) {
        pair.updateState();
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amount, liquidationTick: _liqTick0(), maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 5_000_000 * u1);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _repayToken0(LoanId loanId) internal {
        LoanInfo memory loan = _p().getLoan(loanId);
        uint256 m0 = _p().getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + u0);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _accrueRealizedYear() internal {
        LoanId loanId = _borrowToken0(uint128(12_000 * u0));
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayToken0(loanId);
    }

    function _spreadOver5(Actor[] memory a, uint256[] memory base, int24 tick)
        internal
        returns (uint256 worstPair, uint256 worstSingle)
    {
        uint8[5][5] memory perms = [
            [uint8(4), 3, 2, 1, 0],
            [uint8(2), 0, 4, 1, 3],
            [uint8(3), 2, 1, 0, 4],
            [uint8(1), 4, 0, 3, 2],
            [uint8(3), 4, 1, 2, 0]
        ];
        for (uint256 k; k < 5; ++k) {
            uint256[] memory got = _settleInOrder(a, _dyn5(perms[k]), tick).paid;
            for (uint256 j; j < 5; ++j) {
                uint256 d = _absDiff(got[j], base[j]);
                if (d > worstSingle) worstSingle = d;
                assertEq(got[j], base[j], "a claim moved with the settle order");
            }
            uint256 dp = _absDiff(got[2] + got[3], base[2] + base[3]);
            if (dp > worstPair) worstPair = dp;
        }
    }

    function _spreadOver6(Actor[] memory a, uint256[] memory base, int24 tick)
        internal
        returns (uint256 worstPair, uint256 worstSingle)
    {
        uint8[6][5] memory perms = [
            [uint8(5), 4, 3, 2, 1, 0],
            [uint8(4), 5, 0, 1, 2, 3],
            [uint8(1), 0, 3, 2, 5, 4],
            [uint8(3), 1, 5, 0, 2, 4],
            [uint8(2), 4, 0, 5, 3, 1]
        ];
        for (uint256 k; k < 5; ++k) {
            uint256[] memory got = _settleInOrder(a, _dyn6(perms[k]), tick).paid;
            for (uint256 j; j < 6; ++j) {
                uint256 d = _absDiff(got[j], base[j]);
                if (d > worstSingle) worstSingle = d;
                assertEq(got[j], base[j], "a claim moved with the settle order");
            }
            uint256 dp = _absDiff(got[0] + got[1], base[0] + base[1]);
            if (dp > worstPair) worstPair = dp;
            dp = _absDiff(got[2] + got[3], base[2] + base[3]);
            if (dp > worstPair) worstPair = dp;
        }
    }

    function test_sameTick_lentDeadLiquidity_liveClaimsSettleOrderIndependent_closedResidueBounded() public {
        _setMakerFees(100_000, 100_000);
        int24 tick = _tick();
        Actor[] memory a = new Actor[](5);
        a[0] = Actor({ who: alice, id: _placeOrder(alice, uint128(30_000 * u0), tick, true), kind: 0 });
        a[2] = Actor({ who: bob, id: _placeOrder(bob, uint128(10_000 * u0), tick, false), kind: 0 });
        _placeLiquidity(dave, uint128(5000 * u0), tick);
        a[3] = Actor({ who: dave, id: 0, kind: 2 });
        Reserved memory r1 = _fill(tick, uint128(12_000 * u1));
        assertEq(_p().getExecTickVersionDead(tick, true), 1, "fill 1 closes the dead slot");
        assertEq(_p().getExecTickVersion(tick, true), 0, "fill 1 leaves the lent slot live");
        _assertIdentity(tick, "fill 1");

        _accrueRealizedYear();
        _setMakerFees(0, uint24(PIPS));
        a[4] = Actor({ who: carol, id: _placeOrder(carol, uint128(10_000 * u0), tick, false), kind: 1 });
        a[1] = Actor({ who: erin, id: _placeOrder(erin, uint128(20_000 * u0), tick, true), kind: 0 });
        Reserved memory r2 = _fill(tick, uint128(9000 * u1));
        assertEq(_p().getExecTickVersionDead(tick, true), 2, "fill 2 closes the re-opened dead slot");
        assertEq(_p().getExecTickVersion(tick, true), 0, "fill 2 leaves the lent slot live");
        assertGe(r1.fills + r2.fills, 4, "both legs filled in both passes");
        _assertIdentity(tick, "fill 2");

        Outcome memory base = _settleInOrder(a, _dyn5([uint8(0), 1, 2, 3, 4]), tick);
        (uint256 worstPair, uint256 worstSingle) = _spreadOver5(a, base.paid, tick);
        uint256 reserved = r1.output + r1.fee + r2.output + r2.fee;
        emit log_named_uint("reserved (output + fee, both passes)", reserved);
        emit log_named_uint("paid to all five makers", _sum(base.paid));
        emit log_named_uint("unpaid, released as surplus by the closed slots' last claimants", base.released);
        emit log_named_uint("unpaid, floor dust left on the live lent slot", base.potsLeft);
        emit log_named_uint("closed-pair sum spread across settle orders", worstPair);
        emit log_named_uint("closed-slot single claim spread across settle orders", worstSingle);
        assertLe(_sum(base.paid), reserved, "makers drew more than the takers paid");
        uint256 unpaid = reserved - _sum(base.paid);
        assertGe(unpaid, base.released + base.potsLeft, "paid out of a released residue or a live pot");
        assertLe(unpaid - base.released - base.potsLeft, 1, "the pot's floored split leaves over one unit unreserved");
        assertLe(base.released + base.potsLeft, 1, "more than 1 wei unpaid across two passes and five makers");
        assertEq(worstPair, 0, "the closed slot's residue moved with the settle order");
        assertEq(worstSingle, 0, "a claimant moved with the settle order");
    }

    function test_massCloseThenReopen_oldClaimantsAndNewCohortNeverCrossDraw() public {
        _setMakerFees(50_000, 50_000);
        int24 tick = _tick();
        Actor[] memory a = new Actor[](6);
        a[0] = Actor({ who: alice, id: _placeOrder(alice, uint128(20_000 * u0), tick, true), kind: 0 });
        a[1] = Actor({ who: bob, id: _placeOrder(bob, uint128(10_000 * u0), tick, true), kind: 1 });
        a[2] = Actor({ who: carol, id: _placeOrder(carol, uint128(10_000 * u0), tick, false), kind: 0 });
        a[3] = Actor({ who: dave, id: _placeOrder(dave, uint128(5000 * u0), tick, false), kind: 1 });
        Reserved memory r1 = _fill(tick, uint128(100_000 * u1));
        assertEq(_p().getExecTickVersion(tick, true), 1, "the lent slot closed");
        assertEq(_p().getExecTickVersionDead(tick, true), 1, "the dead slot closed");
        _assertIdentity(tick, "mass close");

        a[4] = Actor({ who: erin, id: _placeOrder(erin, uint128(20_000 * u0), tick, true), kind: 0 });
        a[5] = Actor({ who: frank, id: _placeOrder(frank, uint128(10_000 * u0), tick, false), kind: 0 });
        Reserved memory r2 = _fill(tick, uint128(3000 * u1));
        Reserved memory r3 = _fill(tick, uint128(6000 * u1));
        assertEq(_p().getExecTickVersionDead(tick, true), 2, "the re-opened dead slot closed again");
        assertEq(_p().getExecTickVersion(tick, true), 1, "the re-opened lent slot stays live");
        _assertIdentity(tick, "new cohort filled");

        {
            uint256 snap = vm.snapshotState();
            Collected memory viaCollect = _collect(bob, a[1].id);
            vm.revertToState(snap);
            Collected memory viaCancel = _cancel(bob, a[1].id, false);
            vm.revertToState(snap);
            assertEq(viaCancel.settled, viaCollect.settled, "closed slot: cancel and collect settle differently");
            assertTrue(viaCancel.pruned && viaCollect.pruned, "closed slot: both doors prune");
        }

        Outcome memory base = _settleInOrder(a, _dyn6([uint8(0), 1, 2, 3, 4, 5]), tick);
        (uint256 worstPair, uint256 worstSingle) = _spreadOver6(a, base.paid, tick);
        uint256 oldPaid = base.paid[0] + base.paid[1] + base.paid[2] + base.paid[3];
        uint256 newPaid = base.paid[4] + base.paid[5];
        emit log_named_uint("old cohort reserved", _kept(r1));
        emit log_named_uint("old cohort paid", oldPaid);
        emit log_named_uint("new cohort reserved", _kept(r2) + _kept(r3));
        emit log_named_uint("new cohort paid", newPaid);
        emit log_named_uint("unpaid released as surplus by the closed slots", base.released);
        emit log_named_uint("unpaid left on the live lent slot", base.potsLeft);
        emit log_named_uint("closed-pair sum spread", worstPair);
        emit log_named_uint("closed-slot single spread", worstSingle);
        assertLe(oldPaid, _kept(r1), "the old cohort drew from the new cohort's pot");
        assertLe(newPaid, _kept(r2) + _kept(r3), "the new cohort drew from the old slot");
        assertLe(_kept(r1) - oldPaid, 2, "old cohort: more than 2 wei unpaid");
        assertLe(_kept(r2) + _kept(r3) - newPaid, 2, "new cohort: more than 2 wei unpaid");
        assertEq(
            base.released + base.potsLeft,
            _kept(r1) + _kept(r2) + _kept(r3) - oldPaid - newPaid,
            "unpaid neither released nor in a pot"
        );
        assertLe(base.released + base.potsLeft, 2, "more than 2 wei unpaid across both cohorts");
        assertEq(worstPair, 0, "closed-slot residue moved with the settle order");
        assertEq(worstSingle, 0, "a claimant moved with the settle order");
    }

    function test_massClose_lastClaimantReleasesTheResidueToTheSurplus_potsExactlyZero() public {
        _setMakerFees(33_300, 77_700);
        int24 tick = _tick();
        uint256[4] memory ids;
        ids[0] = _placeOrder(alice, uint128(7777 * u0 + 3), tick, true);
        ids[1] = _placeOrder(bob, uint128(3331 * u0 + 1), tick, true);
        ids[2] = _placeOrder(carol, uint128(5555 * u0 + 7), tick, false);
        ids[3] = _placeOrder(dave, uint128(1111 * u0 + 9), tick, false);
        _fill(tick, uint128(50_000 * u1));
        uint256 potL = pair.getExecBucket0AtVersion(tick, 0).outputOwed;
        uint256 potD = pair.getExecBucketDead0AtVersion(tick, 0).outputOwed;
        assertEq(pair.ledger1().fillClaimsOwed, potL + potD, "two closed pots reserved");
        uint256 surplusBefore = _surplus1();

        uint256 paidL = _collect(alice, ids[0]).paid1 + _cancel(bob, ids[1], false).paid1;
        uint256 paidD = _cancel(carol, ids[2], false).paid1 + _collect(dave, ids[3]).paid1;
        emit log_named_uint("lent closed-slot residue released", potL - paidL);
        emit log_named_uint("dead closed-slot residue released", potD - paidD);
        assertLe(potL - paidL, 1, "lent closed slot: more than 1 wei unpaid");
        assertLe(potD - paidD, 1, "dead closed slot: more than 1 wei unpaid");
        assertEq(pair.getExecBucket0AtVersion(tick, 0).outputOwed, 0, "lent closed pot not zero");
        assertEq(pair.getExecBucketDead0AtVersion(tick, 0).outputOwed, 0, "dead closed pot not zero");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "reservation not fully released");
        assertEq(pair.getExecBucket0AtVersion(tick, 0).count, 0, "lent closed count not zero");
        assertEq(pair.getExecBucketDead0AtVersion(tick, 0).count, 0, "dead closed count not zero");
        assertEq(_surplus1() - surplusBefore, potL + potD - paidL - paidD, "the reserve did not gain the residues");
        _assertIdentity(tick, "all closed claimants settled");
    }

    function test_residueFarming_minMakersDustFills_residueBoundedAndReleasedWholeToTheSurplus() public {
        _setMakerFees(uint24(PIPS), uint24(PIPS));
        int24 tick = _tick();
        uint256 n = 6;
        Actor[] memory a = new Actor[](2 * n);
        for (uint256 i; i < n; ++i) {
            address who = address(uint160(0x1000 + i));
            a[i] = Actor({ who: who, id: _placeOrder(who, uint128(min0 + i), tick, false), kind: 0 });
        }
        for (uint256 i; i < n; ++i) {
            address who = address(uint160(0x2000 + i));
            a[n + i] = Actor({ who: who, id: _placeOrder(who, uint128(min0 + 7 * i), tick, true), kind: 0 });
        }
        uint256 reserved;
        uint256 fills;
        uint256 skipped;
        uint256 q = u1 > u0 ? u1 / u0 : 1;
        for (uint256 k; k < 40; ++k) {
            (Reserved memory r, bool ok) = _tryFill(tick, uint128((1 + (k * k) % 97) * q));
            reserved += _kept(r);
            fills += r.fills;
            if (!ok) skipped++;
        }
        _assertIdentity(tick, "dead dust fills");
        {
            Reserved memory r = _fill(tick, uint128(uint256(min0) * 7 * u1 / (2 * u0)));
            reserved += _kept(r);
            fills += r.fills;
        }
        assertEq(_p().getExecTickVersionDead(tick, true), 1, "the dead slot closed");
        assertEq(_p().getExecTickVersion(tick, true), 0, "the lent slot stays live");
        for (uint256 k; k < 40; ++k) {
            (Reserved memory r, bool ok) = _tryFill(tick, uint128((1 + (k * 7) % 53) * q));
            reserved += _kept(r);
            fills += r.fills;
            if (!ok) skipped++;
        }
        _assertIdentity(tick, "lent dust fills");

        uint256 surplusStart = _surplus1();
        uint256 paid;
        for (uint256 i; i < 2 * n; ++i) {
            (uint256 p,) = _settleActor(a[i], tick);
            paid += p;
        }
        _assertIdentity(tick, "all collected");
        (uint256 potsBefore,) = _potSum(tick);
        for (uint256 i; i < 2 * n; ++i) {
            if (_p().getOrder(a[i].id).owner == a[i].who) _cancel(a[i].who, a[i].id, false);
        }
        _assertIdentity(tick, "all left");
        (uint256 potsAfter,) = _potSum(tick);
        emit log_named_uint("fills registered", fills);
        emit log_named_uint("dust fills skipped by the pair", skipped);
        emit log_named_uint("reserved to the pots", reserved);
        emit log_named_uint("paid to the twelve makers", paid);
        emit log_named_uint("unpaid residue, all released as surplus", reserved - paid);
        emit log_named_uint("of which released by the closed dead slot's last claimant", reserved - paid - potsBefore);
        emit log_named_uint("of which released by the live lent slot's last exit", potsBefore);
        assertLe(paid, reserved, "makers drew more than reserved");
        assertEq(potsAfter, 0, "a pot survives its last exit");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "reservation not back to zero");
        assertEq(_surplus1() - surplusStart, reserved - paid, "the surplus did not gain exactly the unpaid residue");
        assertLe(potsBefore, 5, "live lent slot residue above 5 wei");
        assertLe(reserved - paid, 7, "unpaid residue above 7 wei over eighty dust fills and twelve makers");
    }

    function test_feeExtremesBetweenFills_claimsFrozenAndReserveComplementNeverUnderflows() public {
        int24 tick = _tick();
        uint256 idA = _placeOrder(alice, uint128(20_000 * u0), tick, true);
        uint256 idB = _placeOrder(bob, uint128(20_000 * u0), tick, false);
        _setSwapFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0);
        _setMakerFees(0, 0);
        _fillChecked(tick, uint128(12_000 * u1), FactoryConstants.MIN_LP_SWAP_FEE_PIPS);
        assertEq(_p().getExecTickVersionDead(tick, true), 1, "bob's dead slot closed");
        uint256 frozenA = _previewCollect(alice, idA);
        uint256 frozenB = _previewCollect(bob, idB);
        assertGt(frozenA, 0, "alice filled");
        assertGt(frozenB, 0, "bob filled");

        _setSwapFees(100_000, 20_000);
        _setMakerFees(uint24(PIPS), uint24(PIPS));
        assertEq(_previewCollect(alice, idA), frozenA, "a fee raise moved alice's frozen claim");
        assertEq(_previewCollect(bob, idB), frozenB, "a fee raise moved bob's frozen claim");
        _fillChecked(tick, uint128(2000 * u1), 100_000);
        uint256 afterHighA = _previewCollect(alice, idA);
        assertGt(afterHighA, frozenA, "fill 2 accrued to alice");

        _setSwapFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0);
        _setMakerFees(0, 0);
        assertEq(_previewCollect(alice, idA), afterHighA, "a fee cut moved alice's claim");
        assertEq(_previewCollect(bob, idB), frozenB, "a fee cut moved bob's closed claim");
        _fillChecked(tick, uint128(2000 * u1), FactoryConstants.MIN_LP_SWAP_FEE_PIPS);

        _setSwapFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0);
        _setMakerFees(uint24(PIPS), uint24(PIPS));
        _fillChecked(tick, uint128(2000 * u1), FactoryConstants.MIN_LP_SWAP_FEE_PIPS);
        _assertIdentity(tick, "four fee regimes");

        factory.setDynamicFee(120_000, 1e15, _one());
        _setMakerFees(uint24(PIPS), uint24(PIPS));
        _fillChecked(tick, uint128(60_000 * u1), FactoryConstants.MIN_LP_SWAP_FEE_PIPS);
        assertEq(_p().getExecTickVersion(tick, true), 1, "the partial fill under the dynamic fee closed alice");
        (, Reserved memory rs) = _swap(uint128(30_000 * u1), true);
        assertEq(rs.fills, 0, "nothing rests any more");
        _assertIdentity(tick, "dynamic fee");
        Collected memory cA = _collect(alice, idA);
        Collected memory cB = _collect(bob, idB);
        assertEq(cB.paid1, frozenB, "bob's closed claim changed across five fee regimes");
        assertGt(cA.paid1, afterHighA, "alice's claim lost a fill");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "reservation not released");
    }

    function _fillChecked(int24 tick, uint128 amountIn, uint24 midLpPips) internal {
        SideDelta memory before = _side1();
        uint256 fillerBefore = token1.balanceOf(filler) + amountIn;
        Reserved memory r = _fill(tick, amountIn);
        uint256 used = fillerBefore - token1.balanceOf(filler);
        assertGt(r.fills, 0, "fill registered nothing");
        SideDelta memory afterS = _side1();
        uint256 claims = afterS.claims - before.claims;
        uint256 protocolFee = afterS.protocolFees - before.protocolFees;
        uint256 reserve = afterS.reserve - before.reserve;
        assertEq(claims, r.output + r.fee, "claims != maker output + maker fee");
        assertLe(claims + protocolFee + reserve, used, "the ledgers booked more than the gross");
        assertLe(
            used - claims - protocolFee - reserve,
            r.fills * _oneOutValue(tick),
            "gross != claims + protocol fee + retained lp fee + under one OUT unit's value per fill"
        );
        assertLe(r.fee, r.output * midLpPips / PIPS, "maker fee above the mid-rate lp fee on the filled output");
    }

    function _oneOutValue(int24 tick) internal view returns (uint256 value_) {
        value_ = Sweep._outToInCeil(true, 1, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), WAD / u0, WAD / u1);
    }

    function _previewCollect(address who, uint256 id) internal returns (uint256 out) {
        uint256 snap = vm.snapshotState();
        out = _collectIfAny(who, id).paid1;
        vm.revertToState(snap);
    }

    function test_lentCancelUnderCapacityPressure_rehomeAndCashSettleTheSameOutput_collectNeverGated() public {
        _setMakerFees(100_000, 100_000);
        int24 tick = _tick();
        uint256 idA = _placeOrder(alice, uint128(50_000 * u0), tick, true);
        _fill(tick, uint128(5000 * u1));
        _borrowToken0(uint128(200_000 * u0));
        factory.setBorrowLimitBps(500, _one());
        assertGt(pair.ledger0().totalBorrowed, pair.committedSideCap(true), "capacity not violated");
        _assertIdentity(tick, "under pressure");

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.cancelOrder(idA, 0, true, address(0));

        uint256 snap = vm.snapshotState();
        Collected memory viaCollect = _collect(alice, idA);
        assertGt(viaCollect.paid1, 0, "collect paid nothing");
        _assertIdentity(tick, "collect under pressure");
        vm.revertToState(snap);

        Collected memory viaRehome = _cancel(alice, idA, false);
        (, uint128 shares,) = _p().getSupplyPosition(alice, true);
        assertEq(viaRehome.paid0, 0, "re-home paid cash");
        assertGt(shares, 0, "re-home credited no supply position");
        assertEq(viaRehome.settled, viaCollect.settled, "re-home settled a different output than collect");
        assertEq(viaRehome.paid1, viaCollect.paid1, "re-home paid a different output than collect");
        _assertIdentity(tick, "re-home");
        vm.revertToState(snap);

        factory.setBorrowLimitBps(8500, _one());
        Collected memory viaCash = _cancel(alice, idA, true);
        assertGt(viaCash.paid0, 0, "cash route paid no resting value");
        assertEq(viaCash.settled, viaCollect.settled, "cash cancel settled a different output than collect");
        assertEq(viaCash.paid1, viaCollect.paid1, "cash cancel paid a different output than collect");
        _assertIdentity(tick, "cash");
    }

    function test_quoteEqualsExec_onRoundingHeavyState() public {
        _setMakerFees(77_700, 33_300);
        int24 tick = _tick();
        _placeOrder(alice, uint128(30_000 * u0 + 12_345), tick, true);
        _placeOrder(bob, uint128(10_000 * u0 + 777), tick, false);
        _placeLiquidity(dave, uint128(5000 * u0 + 99), tick);
        _fill(tick, uint128(3333 * u1 + 1));
        _accrueRealizedYear();
        pair.updateState();
        _assertIdentity(tick, "rounding-heavy state");

        uint128[5] memory sizes = [
            uint128(u1 / 1000 + 7),
            uint128(4000 * u1 + 3),
            uint128(15_000 * u1 + 5),
            uint128(31_000 * u1 + 11),
            uint128(90_000 * u1)
        ];
        for (uint256 k; k < sizes.length; ++k) {
            uint256 snap = vm.snapshotState();
            (uint128 qOut, uint128 qUsed) = _p().quoteFillTick(true, tick, sizes[k]);
            (uint128 out, uint128 used) = _fillRaw(tick, sizes[k]);
            assertEq(out, qOut, "quoteFillTick out != fillTick out");
            assertEq(used, qUsed, "quoteFillTick used != fillTick used");
            _assertIdentity(tick, "after quoted fill");
            vm.revertToState(snap);
        }
        for (uint256 k; k < sizes.length; ++k) {
            uint256 snap = vm.snapshotState();
            (uint128 qOut,,,) = _p().quoteAmountOut(true, sizes[k]);
            (uint256 out,) = _swap(sizes[k], true);
            assertEq(out, qOut, "quoteAmountOut != swap out");
            _assertIdentity(tick, "after quoted swap");
            vm.revertToState(snap);
        }
        (uint256 p0, uint256 p1) = _p().previewLiquidityClose(dave, tick, WAD);
        Collected memory c = _closeLiquidity(dave, tick, WAD);
        assertEq(c.paid0, p0, "previewLiquidityClose token0 != close");
        assertEq(c.paid1, p1, "previewLiquidityClose token1 != close");
        _assertIdentity(tick, "liquidity close");
    }

    function test_flipRoundTrip_potFilledBackAndForth_conservesAndReleasesWhole() public {
        _setMakerFees(100_000, 100_000);
        int24 tick = _tick();
        uint256 idB = _placeOrder(bob, uint128(10_000 * u0), tick, false);
        _placeLiquidity(dave, uint128(5000 * u0), tick);
        Reserved memory r1 = _fill(tick, uint128(4000 * u1));
        assertGt(r1.flipped, 0, "nothing flipped");
        _assertIdentity(tick, "falling fill");
        (uint256 rise, Reserved memory r2) = _swap(uint128(1000 * u0), false);
        assertGt(rise, 0, "rising swap delivered nothing");
        assertGe(r2.fills, 1, "the rising swap did not harvest the stale pot");
        _assertIdentity(tick, "rising swap");
        (uint256 p0, uint256 p1) = _p().previewLiquidityClose(dave, tick, WAD);
        Collected memory cD = _closeLiquidity(dave, tick, WAD);
        assertEq(cD.paid0, p0, "preview token0 != close");
        assertEq(cD.paid1, p1, "preview token1 != close");
        _assertIdentity(tick, "liquidity close");
        Collected memory cB = _cancel(bob, idB, false);
        _assertIdentity(tick, "bob left");
        emit log_named_uint("dave token0 back", cD.paid0);
        emit log_named_uint("dave token1 back", cD.paid1);
        emit log_named_uint("bob token1 output", cB.paid1);
        emit log_named_uint("bob token0 resting back", cB.paid0);
        emit log_named_uint("token0 fillClaimsOwed after everyone left", pair.ledger0().fillClaimsOwed);
        emit log_named_uint("token1 fillClaimsOwed after everyone left", pair.ledger1().fillClaimsOwed);
        assertEq(pair.ledger1().fillClaimsOwed, 0, "token1 reservation survives its owners");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "token0 reservation survives its owners");
        assertLe(pair.ledger0().orderBalance, 2, "token0 custody survives its owners beyond dust");
        assertLe(pair.ledger1().orderBalance, 2, "token1 custody survives its owners beyond dust");
    }

    function _grossFor(int24 tick, uint256 filledInput) internal view returns (uint128 gross) {
        (,,,, uint64 p0, uint64 p1) = _p().getCurveParams();
        uint256 net = Sweep._outToInUp(true, filledInput, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), p0, p1);
        (uint24 lpPips, uint24 protocolPips,) = _p().getFeesPips();
        gross = uint128(net * PIPS / (PIPS - lpPips - protocolPips) + 1);
    }

    struct Whale {
        uint256 idA;
        uint256 idB;
        uint256 normB;
        uint256 normTotal;
        uint256 reserved;
    }

    struct Farm {
        uint256 fair;
        uint256 fills;
        uint256 feePaid;
        uint256 stranded;
        uint256 attributed;
    }

    function _clampFloor(uint256 big) internal view returns (uint256 floor_) {
        floor_ = min0;
        if (big / 1e9 > floor_) floor_ = big / 1e9;
    }

    function _depleteThenJoin(int24 tick, uint256 keep) internal returns (Whale memory w) {
        uint128 big = uint128(1_000_000 * u0);
        w.idA = _placeOrder(alice, big, tick, true);
        w.reserved = _kept(_fill(tick, _grossFor(tick, big - keep)));
        uint256 factor = _p().getExecBucket(tick, true).remainingFactor;
        assertEq(_p().getExecTickVersion(tick, true), 0, "alice's slot must stay live");
        assertGe(factor, ExecMath.MIN_ENTRY_FACTOR, "factor below the join floor");
        emit log_named_uint("depleted lent factor (RAY = 1e27)", factor);
        emit log_named_uint(
            "alice resting left (raw)", ExecMath._bucketResting(_p().getExecBucket(tick, true).orderNormShares, factor)
        );
        w.idB = _placeOrder(bob, big, tick, true);
        Order memory oB = _p().getOrder(w.idB);
        assertEq(oB.entryFactor, factor, "bob did not join at the depleted factor");
        w.normB = ExecMath._normalize(oB.inputShares, oB.entryFactor);
        w.normTotal = _p().getExecBucket(tick, true).orderNormShares;
    }

    function _lentResting(int24 tick) internal view returns (uint256) {
        ExecBucket memory b = _p().getExecBucket(tick, true);
        return ExecMath._bucketResting(b.orderNormShares, b.remainingFactor);
    }

    function _assertPartialFills(int24 tick, uint128 amountIn, string memory tag) internal {
        uint256 snap = vm.snapshotState();
        uint256 before = _lentResting(tick);
        (Reserved memory r, bool ok) = _tryFill(tick, amountIn);
        assertTrue(ok, string.concat("refused: ", tag));
        assertEq(r.fills, 1, string.concat("not registered: ", tag));
        assertEq(_p().getExecTickVersion(tick, true), 0, string.concat("closed the slot: ", tag));
        assertLt(_lentResting(tick), before, string.concat("filled nothing: ", tag));
        assertGt(_lentResting(tick), 0, string.concat("left nothing resting: ", tag));
        _assertIdentity(tick, tag);
        vm.revertToState(snap);
    }

    function test_lentJoinAtADepletedFactor_keepsTheSlotPartiallyFillable() public {
        (,, uint24 burn) = _p().getFeesPips();
        vm.prank(address(factory));
        pair.setFees(500, 0, burn, 0);
        int24 tick = _tick();
        uint256 floorKeep = _clampFloor(1_000_000 * u0);
        Whale memory w = _depleteThenJoin(tick, floorKeep / 2);
        assertEq(_p().getExecBucket(tick, true).scale, 1, "the depletion rescaled the slot");
        uint256 resting = _lentResting(tick);
        emit log_named_uint("slot resting after the whale joined (raw token0)", resting);
        _assertPartialFills(tick, uint128(1000 * u1), "a 1000-token partial fill at a depleted factor");
        _assertPartialFills(tick, _grossFor(tick, resting / 2), "a half-slot fill at a depleted factor");

        uint256 snap = vm.snapshotState();
        _cancel(bob, w.idB, false);
        (Reserved memory half, bool ok) = _tryFill(tick, _grossFor(tick, _lentResting(tick) / 2));
        assertFalse(ok, "alice's residual at the placement minimum took a partial fill");
        assertEq(half.fills, 0, "alice's residual at the placement minimum registered a partial fill");
        assertEq(
            _fill(tick, _grossFor(tick, _lentResting(tick) + u0)).fills, 1, "alice's residual alone did not fill whole"
        );
        assertEq(_p().getExecTickVersion(tick, true), 1, "alice's whole-consume did not close the slot");
        vm.revertToState(snap);

        Reserved memory whole = _fill(tick, _grossFor(tick, resting + u0));
        assertEq(_p().getExecTickVersion(tick, true), 1, "the whole-consume did not close the slot");
        assertGt(_kept(whole), 0, "the whole-consume reserved nothing");
        _assertIdentity(tick, "whole consume at the floor");
        w.reserved += _kept(whole);
        _settleClosedFloorSlot(tick, w);
    }

    function _settleClosedFloorSlot(int24 tick, Whale memory w) internal {
        uint256 surplusBefore = _surplus1();
        uint256 paidB = _collect(bob, w.idB).paid1;
        uint256 paidA = _collect(alice, w.idA).paid1;
        uint256 residue = w.reserved - paidA - paidB;
        emit log_named_uint("whole-consume residue released as surplus (output raw)", residue);
        emit log_named_uint("bound normB / RAY + 2", w.normB / RAY + 2);
        assertLe(residue, w.normB / RAY + 2, "closed-slot residue above normB/RAY + 2");
        assertEq(pair.getExecBucket0AtVersion(tick, 0).outputOwed, 0, "the closed pot was left, not released");
        assertEq(pair.getExecBucket0AtVersion(tick, 0).count, 0, "a claimant remains on the closed slot");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation was left");
        assertEq(_surplus1() - surplusBefore, residue, "the surplus did not gain exactly the residue");
        _assertIdentity(tick, "closed floor slot settled");
    }

    function _selfFillDust(int24 tick, Whale memory w, uint256 n) internal returns (Farm memory f) {
        uint256 q = u1 > u0 ? u1 / u0 : 1;
        for (uint256 k; k < n; ++k) {
            uint128 amountIn = uint128(2000 * q + k);
            uint256 before = token1.balanceOf(filler) + amountIn;
            Reserved memory r = _fill(tick, amountIn);
            f.feePaid += before - token1.balanceOf(filler) - r.output;
            if (_kept(r) * ACC_SCALE < w.normTotal) f.stranded += _kept(r);
            else f.attributed += _kept(r);
            w.reserved += _kept(r);
            f.fills += r.fills;
        }
        f.fair = (f.stranded + f.attributed) * w.normB / w.normTotal;
    }

    function _collectBobAfterDust(Whale memory w, Farm memory f) internal returns (uint256 paidB) {
        if (f.attributed != 0) return _collect(bob, w.idB).paid1;
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNothingToCollect.selector);
        pair.collectOrder(w.idB, address(0));
    }

    function _aliceClaim(Whale memory w) internal view returns (uint256) {
        return pair.memberOutput(w.idA);
    }

    function _exitBothAndAssertReleased(int24 tick, Whale memory w, uint256 potLeft) internal {
        uint256 surplusBefore = _surplus1();
        _cancel(alice, w.idA, false);
        _cancel(bob, w.idB, false);
        assertEq(_p().getExecBucket(tick, true).outputOwed, 0, "the pot survived its last member");
        assertEq(_p().getExecBucket(tick, true).count, 0, "a member survived");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the reservation survived its last member");
        assertEq(_surplus1() - surplusBefore, potLeft, "the surplus did not gain exactly the stranded dust");
        _assertIdentity(tick, "both left");
    }

    function test_lentWhaleAtDepletedFactor_dustSelfFillsDrawNothingFromCoMakers() public {
        (,, uint24 burn) = _p().getFeesPips();
        vm.prank(address(factory));
        pair.setFees(500, 0, burn, 0);
        _setMakerFees(0, 0);
        int24 tick = _tick();
        Whale memory w = _depleteThenJoin(tick, 2 * _clampFloor(1_000_000 * u0));
        Farm memory f = _selfFillDust(tick, w, 100);
        _assertIdentity(tick, "dust self fills");
        uint256 paidB = _collectBobAfterDust(w, f);
        uint256 claimA = _aliceClaim(w);
        uint256 paidA = _collect(alice, w.idA).paid1;
        uint256 potLeft = _p().getExecBucket(tick, true).outputOwed;
        emit log_named_uint("dust self-fills registered", f.fills);
        emit log_named_uint("bob registered norm / ACC_SCALE (output raw)", w.normB / ACC_SCALE);
        emit log_named_uint("dust output below the advance quantum, stranded in the pot (output raw)", f.stranded);
        emit log_named_uint("dust output attributed pro-rata (output raw)", f.attributed);
        emit log_named_uint("bob paid (output raw)", paidB);
        emit log_named_uint("bob pro-rata share (output raw)", f.fair);
        emit log_named_uint("swap fee bob paid for those fills (output raw)", f.feePaid);
        emit log_named_uint("alice paid == her registered claim (output raw)", paidA);
        emit log_named_uint("pot left after both collected (output raw)", potLeft);
        assertLe(paidB, f.fair, "bob drew above his pro-rata share");
        assertEq(f.attributed == 0 ? paidB : 0, 0, "dust below the quantum paid bob");
        assertEq(paidA, claimA, "alice was not paid exactly her registered claim");
        assertEq(w.reserved - paidA - paidB, potLeft, "unpaid is not exactly the pot");
        assertGe(potLeft, f.stranded, "stranded dust left the pot before the last exit");
        assertLe(potLeft - f.stranded, f.fills + 2, "floor dust above one wei per fill");
        _exitBothAndAssertReleased(tick, w, potLeft);
    }

    function _approveAll() internal {
        address[6] memory who = [alice, bob, carol, dave, erin, frank];
        for (uint256 i; i < 6; ++i) {
            token0.mint(who[i], 1e12 * u0);
            token1.mint(who[i], 1e12 * u1);
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _actorAt(uint256 seed) internal view returns (address) {
        address[6] memory who = [alice, bob, carol, dave, erin, frank];
        return who[seed % 6];
    }

    function _call(address who, bytes memory data, bytes4[] memory allowed, string memory tag)
        internal
        returns (bool ok)
    {
        bytes memory ret;
        vm.prank(who);
        (ok, ret) = address(pair).call(data);
        if (ok) {
            OrderBook.keepReturned(address(pair), data, ret);
            return true;
        }
        bytes4 sel = ret.length >= 4 ? bytes4(ret) : bytes4(0);
        assertTrue(sel != PANIC, string.concat("panic on ", tag));
        bool allowedSel;
        for (uint256 i; i < allowed.length; ++i) {
            if (allowed[i] == sel) allowedSel = true;
        }
        assertTrue(allowedSel, string.concat("unexpected revert on ", tag));
    }

    function _sel(bytes4 s0, bytes4 s1, bytes4 s2, bytes4 s3, bytes4 s4) internal pure returns (bytes4[] memory v) {
        v = new bytes4[](5);
        v[0] = s0;
        v[1] = s1;
        v[2] = s2;
        v[3] = s3;
        v[4] = s4;
    }

    function _placeAllowed() internal pure returns (bytes4[] memory) {
        return _sel(
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
            IUniPoolPairCore.UniPoolPairOrderWouldCross.selector,
            IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector,
            IUniPoolPairCore.UniPoolPairOrderOutputZero.selector,
            IUniPoolPairCore.UniPoolPairOrderSharesZero.selector
        );
    }

    function _opPlace(uint256 op, uint256 seed, int24 tick) internal {
        address who = _actorAt(seed);
        seed = _next(seed);
        uint128 amount = uint128(_bound(seed, min0, 5000 * u0));
        if (op == 2) return _opDeposit(who, amount, tick);
        bytes memory data = abi.encodeCall(IUniPoolPairCore.placeOrder, (true, tick, amount, op == 0, address(0)));
        uint256 nextId = _p().getNextOrderId();
        if (_call(who, data, _placeAllowed(), "place")) {
            book.push(Actor({ who: who, id: nextId, kind: 0 }));
        }
    }

    function _opDeposit(address who, uint128 amount, int24 tick) internal {
        bool listed = _p().getLiquidityPosition(who, tick).shares != 0;
        uint128 amount1 = _p().getFlipCell(tick).totalShares == 0 ? 0 : uint128(5000 * u1);
        bytes memory data = abi.encodeCall(IUniPoolPairCore.placeLiquidity, (tick, amount, amount1, 0, address(0)));
        bool ok = _call(
            who,
            data,
            _sel(
                IUniPoolPairCore.UniPoolPairOrderWouldCross.selector,
                IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector,
                IUniPoolPairCore.UniPoolPairOrderOutputZero.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector
            ),
            "deposit"
        );
        if (ok && !listed) book.push(Actor({ who: who, id: 0, kind: 2 }));
    }

    function _opFill(uint256 seed, bool dust) internal {
        uint128 amountIn = dust ? uint128(_bound(seed, 1, u1 / 1000)) : uint128(_bound(seed, 100 * u1, 20_000 * u1));
        bytes memory data = abi.encodeCall(
            IUniPoolPairCore.fillTick,
            (FillTickParams({ isToken0Out: true, tick: _tick0(), amountIn: amountIn, amountOut: 0, to: filler }))
        );
        token1.mint(filler, amountIn);
        vm.prank(filler);
        token1.approve(address(pair), type(uint256).max);
        _call(
            filler,
            data,
            _sel(
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
            ),
            "fill"
        );
    }

    int24 internal fuzzTick;

    function _tick0() internal view returns (int24) {
        return fuzzTick;
    }

    function _opRise(uint256 seed) internal {
        uint128 amountIn = uint128(_bound(seed, 10 * u0, 3000 * u0));
        token0.mint(taker, amountIn);
        vm.prank(taker);
        token0.approve(address(pair), type(uint256).max);
        bytes memory data = abi.encodeWithSignature(
            "swap((uint128,uint128,bool,address,bytes))",
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" })
        );
        _call(
            taker,
            data,
            _sel(
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector,
                IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
            ),
            "rising swap"
        );
    }

    function _pick(uint256 seed) internal view returns (bool found, uint256 k) {
        if (book.length == 0) return (false, 0);
        return (true, seed % book.length);
    }

    function _prune(uint256 k) internal {
        bool live = book[k].kind == 2
            ? _p().getLiquidityPosition(book[k].who, fuzzTick).shares != 0
            : _p().getOrder(book[k].id).owner != address(0);
        if (live) return;
        book[k] = book[book.length - 1];
        book.pop();
    }

    function _opCollect(uint256 seed) internal {
        (bool found, uint256 k) = _pick(seed);
        if (!found) return;
        Actor memory x = book[k];
        if (x.kind == 2) return _opClose(seed, k);
        bytes memory data =
            abi.encodeCall(IUniPoolPairCore.collectOrder, (x.id, address(0), OrderBook.batchOf(address(pair), x.id)));
        _call(
            x.who,
            data,
            _sel(
                IUniPoolPairCore.UniPoolPairNothingToCollect.selector,
                IUniPoolPairCore.UniPoolPairNothingToCollect.selector,
                IUniPoolPairCore.UniPoolPairNothingToCollect.selector,
                IUniPoolPairCore.UniPoolPairNothingToCollect.selector,
                IUniPoolPairCore.UniPoolPairNothingToCollect.selector
            ),
            "collect"
        );
        _prune(k);
    }

    function _opCancel(uint256 seed, bool slice) internal {
        (bool found, uint256 k) = _pick(seed);
        if (!found) return;
        Actor memory x = book[k];
        if (x.kind == 2) return _opClose(seed, k);
        uint256 amountOut = slice ? uint256(_p().getOrder(x.id).inputAmount) / 3 : 0;
        bytes memory data = abi.encodeCall(
            IUniPoolPairCore.cancelOrder, (x.id, amountOut, false, address(0), OrderBook.batchOf(address(pair), x.id))
        );
        _call(
            x.who,
            data,
            _sel(
                IUniPoolPairCore.UniPoolPairOrderFilled.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector
            ),
            slice ? "slice" : "cancel"
        );
        _prune(k);
    }

    function _opClose(uint256 seed, uint256 k) internal {
        Actor memory x = book[k];
        uint256 fraction = _bound(_next(seed), 1, WAD);
        if (fraction > WAD / 2) fraction = WAD;
        bytes memory data = abi.encodeCall(IUniPoolPairCore.closeLiquidity, (fuzzTick, fraction, address(0)));
        _call(
            x.who,
            data,
            _sel(
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                IUniPoolPairCore.UniPoolPairInvalidAmount.selector
            ),
            "liquidity close"
        );
        _prune(k);
    }

    function _opFeeOrAccrue(uint256 seed) internal {
        uint256 which = seed % 3;
        seed = _next(seed);
        if (which == 0) {
            _setMakerFees(uint24(_bound(seed, 0, PIPS)), uint24(_bound(_next(seed), 0, PIPS)));
        } else if (which == 1) {
            _setSwapFees(
                uint24(_bound(seed, FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 90_000)),
                uint24(_bound(_next(seed), 0, 20_000))
            );
        } else {
            _accrueRealizedYear();
        }
    }

    function _op(uint256 op, uint256 seed) internal {
        if (op < 3) _opPlace(op, seed, fuzzTick);
        else if (op == 3) _opFill(seed, true);
        else if (op == 4) _opFill(seed, false);
        else if (op == 5) _opRise(seed);
        else if (op == 6) _opCollect(seed);
        else if (op == 7) _opCancel(seed, false);
        else if (op == 8) _opCancel(seed, true);
        else if (op == 9) _opFill(seed, false);
        else _opFeeOrAccrue(seed);
    }

    function _exitAll() internal {
        while (book.length != 0) {
            Actor memory x = book[book.length - 1];
            if (x.kind == 2) {
                _closeLiquidity(x.who, fuzzTick, WAD);
                assertEq(_p().getLiquidityPosition(x.who, fuzzTick).shares, 0, "exit did not empty the position");
            } else {
                _cancel(x.who, x.id, false);
                assertEq(_p().getOrder(x.id).owner, address(0), "exit did not prune");
            }
            book.pop();
        }
    }

    /// forge-config: default.fuzz.runs = 24
    function testFuzz_lifecycle_randomOpsNeverPanicNorBreakTheClaimIdentity(uint256 seed) public {
        _approveAll();
        fuzzTick = _tick();
        int24 tick = fuzzTick;
        for (uint256 step; step < 28; ++step) {
            seed = _next(seed);
            _op(seed % 11, _next(seed));
            _assertIdentity(tick, "fuzz step");
        }
        _exitAll();
        _assertIdentity(tick, "everyone left");
        (uint256 s1, uint256 s0) = _potSum(tick);
        assertEq(s1, 0, "a token1 pot survives every owner");
        assertEq(s0, 0, "a token0 pot survives every owner");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "token1 reservation survives every owner");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "token0 reservation survives every owner");
        assertEq(_p().getFlipCell(tick).totalShares, 0, "a cell share survives every owner");
        assertEq(_p().getExecBucketDead(tick, true).potNorm, 0, "a token0 cell pot survives every owner");
        assertEq(_p().getExecBucketDead(tick, false).potNorm, 0, "a token1 cell pot survives every owner");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairRoundingAttackCross18Test is UniPoolPairRoundingAttackCrossBase {
    function _decimals() internal pure override returns (uint8, uint8) {
        return (18, 18);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairRoundingAttackCrossOutput6Test is UniPoolPairRoundingAttackCrossBase {
    function _decimals() internal pure override returns (uint8, uint8) {
        return (18, 6);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairRoundingAttackCrossInput6Test is UniPoolPairRoundingAttackCrossBase {
    function _decimals() internal pure override returns (uint8, uint8) {
        return (6, 18);
    }
}
