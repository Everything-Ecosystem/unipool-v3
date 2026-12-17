pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, Order, OrderFilledData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { ACC_SCALE, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairRoundingAttackLentTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant BPS = 1e4;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal attacker = address(0xA77ACC);
    address internal victim = address(0x71C71);
    address internal third = address(0x3D);
    address internal filler = address(0xF111);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    struct Reserved {
        uint256 output;
        uint256 fee;
        uint256 fills;
    }

    struct GapResult {
        uint256 reserved;
        uint256 fills;
        uint256 nk;
        uint256 gap;
        uint256 sumFirst;
        uint256 sumSecond;
    }

    function _runTwoMakerGap(int24 tick, uint256 idAtk, uint256 idVic, uint256 bps, uint256 rounds)
        internal
        returns (GapResult memory g)
    {
        for (uint256 k; k < rounds; ++k) {
            Reserved memory r = _fillFractionOfResting(tick, bps);
            g.reserved += _total(r);
            g.fills += r.fills;
        }
        g.nk = _bucket(tick).orderNormShares;
        uint256 snap = vm.snapshotState();
        uint256 atk1 = _collectIfAny(attacker, idAtk);
        uint256 vic1 = _collectIfAny(victim, idVic);
        g.sumFirst = atk1 + vic1;
        _assertPoolNotShort();
        vm.revertToState(snap);
        uint256 vic2 = _collectIfAny(victim, idVic);
        uint256 atk2 = _collectIfAny(attacker, idAtk);
        g.sumSecond = atk2 + vic2;
        _assertPoolNotShort();
        g.gap = vic2 > vic1 ? vic2 - vic1 : vic1 - vic2;
    }

    function _deploy(uint128 genesis0, uint128 genesis1) internal {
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
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        factory.setMaxBorrowPerTickAndRange(
            FactoryConstants.MAX_BORROW_PER_TICK_BPS, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS, one
        );
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, one);
        vm.prank(address(factory));
        p.setFees(0, 0, 0, 0);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
    }

    function _setLendFactor(uint32 bps) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, bps);
    }

    function _setMakerFee(uint24 pips) internal {
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setMakerFees(pips, pips, one);
    }

    function _tick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) - 1;
    }

    function _place(address who, uint128 amount, int24 tick) internal returns (uint256 id) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(true, tick, amount, true, address(0));
        vm.stopPrank();
    }

    function _fill(int24 tick, uint128 amountIn) internal returns (Reserved memory r) {
        (r,) = _fillTry(tick, amountIn, true);
    }

    function _fillTry(int24 tick, uint128 amountIn, bool mustFill) internal returns (Reserved memory r, bool ok) {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler })
        ) {
            ok = true;
        } catch (bytes memory reason) {
            assertTrue(!mustFill, "fill produced no output");
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "only zero-output dust");
        }
        vm.stopPrank();
        if (!ok) return (r, ok);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) {
                continue;
            }
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            r.output += d.makerOutput;
            r.fee += d.makerFee;
            r.fills++;
        }
    }

    function _fillFractionOfResting(int24 tick, uint256 bps) internal returns (Reserved memory r) {
        ExecBucket memory b = _bucket(tick);
        uint256 resting = ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor);
        uint128 fillIn = uint128(
            resting.fullMulDiv(bps, BPS).fullMulDiv(TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e18)
        );
        if (fillIn == 0) return r;
        (r,) = _fillTry(tick, fillIn, false);
    }

    function _total(Reserved memory r) internal pure returns (uint256) {
        return r.output + r.fee;
    }

    function _collect(address who, uint256 id) internal returns (uint256 out) {
        vm.prank(who);
        (out,) = pair.collectOrder(id, address(0));
    }

    function _collectIfAny(address who, uint256 id) internal returns (uint256 out) {
        vm.prank(who);
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256 c, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            out = c;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairNothingToCollect.selector, "only an empty claim");
        }
    }

    function _cancelWhole(address who, uint256 id) internal returns (uint256 out) {
        vm.prank(who);
        out = pair.cancelOrder(id, 0, false, address(0));
    }

    function _bucket(int24 tick) internal view returns (ExecBucket memory) {
        return IUniPoolPair(address(pair)).getExecBucket(tick, true);
    }

    function _version(int24 tick) internal view returns (uint232) {
        return IUniPoolPair(address(pair)).getExecTickVersion(tick, true);
    }

    function _assertPoolNotShort() internal view {
        _sideNotShort(true);
        _sideNotShort(false);
    }

    function _sideNotShort(bool isToken0) internal view {
        uint256 bal = (isToken0 ? token0 : token1).balanceOf(address(pair));
        uint256 owed;
        if (isToken0) {
            owed = uint256(pair.ledger0().pricingReserve) + pair.ledger0().orderBalance + pair.ledger0().fillClaimsOwed
                + pair.ledger0().protocolFeesAccumulated;
        } else {
            owed = uint256(pair.ledger1().pricingReserve) + pair.ledger1().orderBalance + pair.ledger1().fillClaimsOwed
                + pair.ledger1().protocolFeesAccumulated;
        }
        assertGe(bal, owed, "pool is short of what it owes");
    }

    function test_attack1_largeNormSettleOrderGapIsZero() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(0);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 sizeA = uint128(onTick / 4);
        uint128 sizeB = uint128(onTick / 4 + 7777);
        uint256 idAtk = _place(attacker, sizeA, tick);
        uint256 idVic = _place(victim, sizeB, tick);
        assertGt(_bucket(tick).orderNormShares, RAY, "the norm exceeds RAY, so the conditional 1-wei bound is off");

        GapResult memory g = _runTwoMakerGap(tick, idAtk, idVic, 50, 20);

        assertLe(g.sumFirst, g.reserved, "P1: makers never draw more than the pot reserved");
        assertLe(g.sumSecond, g.reserved, "P2: makers never draw more than the pot reserved");
        assertEq(g.sumFirst, g.sumSecond, "both settle orders pay the same total");
        assertEq(g.gap, 0, "with the floored advance the settle-order gap is exactly zero even at N ~= 200 RAY");
        assertLe(g.reserved - g.sumFirst, 1400, "measured unpaid residue at N ~= 199 RAY over 20 fills is 1333 wei");
        assertLe(
            g.reserved - g.sumFirst,
            g.nk / RAY * g.fills + 2,
            "the unpaid residue stays under N_k/RAY per fill plus one floor per member"
        );
        _cancelWhole(attacker, idAtk);
        _cancelWhole(victim, idVic);
        assertEq(_bucket(tick).outputOwed, 0, "the last exit releases the residue as surplus");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the released residue is no longer reserved");
        _assertPoolNotShort();
    }

    function test_attack1b_depletedFactorJoinSettleOrderGapIsZero() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(0);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint256 idThird = _place(third, uint128(onTick / 2), tick);
        for (uint256 k; k < 30; ++k) {
            ExecBucket memory b = _bucket(tick);
            if (b.remainingFactor <= ExecMath.MIN_ENTRY_FACTOR * 4) break;
            _fillFractionOfResting(tick, 9000);
        }
        ExecBucket memory bd = _bucket(tick);
        assertGt(bd.count, 0, "the depletion leaves the wall live");
        assertGt(bd.remainingFactor, ExecMath.MIN_ENTRY_FACTOR, "the factor never lands below MIN_ENTRY_FACTOR");
        _collectIfAny(third, idThird);

        (uint256 onTick2,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 join = uint128(FixedPointMathLib.min(onTick2 / 4, 1e24));
        uint256 idAtk = _place(attacker, join, tick);
        uint256 idVic = _place(victim, join + 3, tick);

        GapResult memory g = _runTwoMakerGap(tick, idAtk, idVic, 200, 1);
        assertGt(g.fills, 0, "the fill reserved output");
        assertEq(g.sumFirst, g.sumSecond, "both settle orders pay the same total after the depleted-factor join");
        assertEq(g.gap, 0, "the depleted-factor join leaves a settle-order gap of exactly zero");
        uint256 thirdGot = _collectIfAny(third, idThird);
        assertLe(
            g.reserved - g.sumFirst - thirdGot,
            g.nk / RAY * g.fills + 3,
            "the unpaid residue of the join fill stays under N_k/RAY per fill plus one floor per member"
        );
        assertLe(g.reserved - g.sumFirst - thirdGot, 120, "measured unpaid residue of the join fill is 111 wei");
        _cancelWhole(attacker, idAtk);
        _cancelWhole(victim, idVic);
        _cancelWhole(third, idThird);
        assertEq(_bucket(tick).outputOwed, 0, "the last exit releases the residue as surplus");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the released residue is no longer reserved");
        _assertPoolNotShort();
    }

    function test_attack1c_forcedMinFactorSettleOrderGapIsZeroAndSolvent() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(0);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        _place(third, uint128(onTick / 2), tick);
        pair.pokeExecFactor(tick, true, true, ExecMath.MIN_ENTRY_FACTOR);

        (uint256 onTick2,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        assertGt(onTick2, 0, "the tick still admits lent orders at the forced floor");
        uint128 join = uint128(FixedPointMathLib.min(onTick2 / 4, 1e24));
        uint256 idAtk = _place(attacker, join, tick);
        uint256 idVic = _place(victim, join + 5, tick);
        uint256 nk = _bucket(tick).orderNormShares;
        assertGt(nk, RAY * 1_000_000, "the forced floor amplifies the registered norm past a million RAY");

        Reserved memory rp = _fillFractionOfResting(tick, 5000);
        assertEq(rp.fills, 0, "a partial fill at the forced floor is clamped to nothing");
        Reserved memory r = _fill(tick, type(uint128).max / 2);
        assertGt(r.fills, 0, "the whole fill at the forced floor reserved output");
        assertEq(_version(tick), 1, "the forced-floor wall closes whole");
        uint256 pot = pair.getExecBucket0AtVersion(tick, 0).outputOwed;

        uint256 snap = vm.snapshotState();
        uint256 atk1 = _collectIfAny(attacker, idAtk);
        uint256 vic1 = _collectIfAny(victim, idVic);
        assertLe(atk1 + vic1, pot, "even at the forced floor the two collectors never outdraw the pot");
        _assertPoolNotShort();
        vm.revertToState(snap);
        uint256 vic2 = _collectIfAny(victim, idVic);
        uint256 atk2 = _collectIfAny(attacker, idAtk);
        assertLe(atk2 + vic2, pot, "the pot cap holds under either settle order at the forced floor");
        _assertPoolNotShort();

        uint256 gap = vic2 > vic1 ? vic2 - vic1 : vic1 - vic2;
        assertEq(gap, 0, "even at the forced floor the settle-order gap is exactly zero");
        assertEq(atk1, atk2, "the attacker is paid exactly its own claim first or last");
        assertEq(vic1, vic2, "the victim is paid exactly its own claim first or last");
    }

    function test_attack2_dustFillsAttackerCollectsFirstNeverOverDraws() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(424_200);
        int24 tick = _tick();

        uint256 idAtk = _place(attacker, uint128(3e27), tick);
        uint256 idVic = _place(victim, uint128(1e27), tick);
        assertEq(_bucket(tick).orderNormShares, 4e27, "two makers register four RAY of norm");

        uint128[8] memory ins = [uint128(1), 2, 3, 7, 13, 41, 100, 100];
        uint256 reserved;
        uint256 atkGot;
        uint256 fills;
        for (uint256 i; i < ins.length; ++i) {
            (Reserved memory r,) = _fillTry(tick, ins[i], false);
            reserved += _total(r);
            fills += r.fills;
            atkGot += _collectIfAny(attacker, idAtk);
        }
        uint256 vicGot = _collectIfAny(victim, idVic);

        assertEq(fills, 6, "six of the eight dust fills produce output, the 1- and 2-wei ones floor to none");
        assertEq(reserved, 258, "the admitted dust fills reserve the floors of their values: 258 wei");
        assertEq(atkGot, 192, "the early collector draws the floor of three quarters of each fill: 192 wei");
        assertEq(vicGot, 64, "the victim draws the floor of a quarter of the whole: 64 wei");
        assertLe(
            atkGot, reserved * 3 / 4, "with the floored advance the early collector never beats its exact pro-rata"
        );
        assertEq(_bucket(tick).outputOwed, 2, "2 wei of floor residue stay in the pot, drawn by nobody");
        assertLe(_bucket(tick).outputOwed, fills + 2, "the residue stays under one floor per member per fill");
        _cancelWhole(attacker, idAtk);
        _cancelWhole(victim, idVic);
        assertEq(_bucket(tick).outputOwed, 0, "the last exit releases the dust residue as surplus");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the released residue is no longer reserved");
        _assertPoolNotShort();
    }

    function test_attack2b_subRayFillPaysItsFloorAndTheResidueIsReleasedAtLastExit() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(0);
        int24 tick = _tick();

        uint256 idAtk = _place(attacker, uint128(3e27), tick);
        uint256 idVic = _place(victim, uint128(1e27), tick);
        assertEq(_bucket(tick).orderNormShares, 4e27, "two makers register four RAY of norm");

        Reserved memory r = _fill(tick, 3);
        assertEq(r.fills, 1, "the 3-wei fill is admitted");
        assertEq(_total(r), 2, "it reserves the 2 wei its 1 wei of input is worth, the third stays in the pair");
        assertEq(_bucket(tick).outputOwed, 2, "the pot holds the 2 wei");
        assertEq(
            _bucket(tick).yieldFillAcc,
            2 * ACC_SCALE / 4e27,
            "2 wei over 4e27 of norm advances the accumulator by its floor"
        );
        assertEq(_collectIfAny(attacker, idAtk), 1, "the attacker draws the floor of three quarters of 2 wei");
        assertEq(_collectIfAny(victim, idVic), 0, "a quarter of 2 wei floors to nothing");
        assertEq(_bucket(tick).outputOwed, 1, "the floors leave one wei in the pot");
        _cancelWhole(attacker, idAtk);
        assertEq(_bucket(tick).outputOwed, 1, "the residue stays reserved while a member still rests");
        _cancelWhole(victim, idVic);
        assertEq(_bucket(tick).count, 0, "every member left");
        assertEq(_bucket(tick).outputOwed, 0, "the last exit releases the residue as surplus");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the released output is no longer reserved");
        _assertPoolNotShort();
    }

    function test_attack3_normDriftPartialCancelsPoolNotShort() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(150_000);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 size = uint128(onTick / 8);
        uint256 idAtk = _place(attacker, size, tick);
        uint256 idVic = _place(victim, size, tick);
        uint256 idThird = _place(third, size, tick);

        _fillFractionOfResting(tick, 1000);

        for (uint256 k; k < 6; ++k) {
            Order memory o = IUniPoolPair(address(pair)).getOrder(idAtk);
            uint256 out = uint256(o.inputAmount) / 1000;
            if (out == 0) break;
            vm.prank(attacker);
            try pair.cancelOrder(idAtk, out, false, address(0), OrderBook.batchOf(address(pair), idAtk)) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            } catch (bytes memory reason) {
                bytes4 sel = bytes4(reason);
                assertTrue(
                    sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                        || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                        || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                        || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                    "cancel only reverts with a typed gate, never a rounding panic"
                );
            }
            _fillFractionOfResting(tick, 2000);
        }

        ExecBucket memory b = _bucket(tick);
        uint256 pot = b.outputOwed;
        uint256 snap = vm.snapshotState();
        uint256 a1 = _collectIfAny(attacker, idAtk);
        uint256 v1 = _collectIfAny(victim, idVic);
        uint256 t1 = _collectIfAny(third, idThird);
        assertLe(a1 + v1 + t1, pot, "after norm drift the members still never outdraw the pot");
        _assertPoolNotShort();
        vm.revertToState(snap);
        uint256 t2 = _collectIfAny(third, idThird);
        uint256 v2 = _collectIfAny(victim, idVic);
        uint256 a2 = _collectIfAny(attacker, idAtk);
        assertLe(a2 + v2 + t2, pot, "the pot cap holds under any settle order after drift");
        _assertPoolNotShort();
    }

    function test_attack4_closedSlotResidueBoundedAndReleased() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(424_200);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 size = uint128(onTick / 16);
        uint256 idAtk = _place(attacker, size + 1, tick);
        uint256 idVic = _place(victim, size + 3, tick);
        uint256 idThird = _place(third, size + 7, tick);

        uint256 reserved;
        uint256 fills;
        for (uint256 k; k < 5; ++k) {
            Reserved memory r = _fillFractionOfResting(tick, 1500);
            reserved += _total(r);
            fills += r.fills;
        }
        uint256 nk = _bucket(tick).orderNormShares;
        Reserved memory rc = _fill(tick, type(uint128).max / 2);
        reserved += _total(rc);
        fills += rc.fills;
        assertEq(_version(tick), 1, "the slot closed");

        uint256[3] memory p1;
        uint256[3] memory p2;
        uint256 snap = vm.snapshotState();
        p1[0] = _collectIfAny(attacker, idAtk);
        p1[1] = _collectIfAny(victim, idVic);
        assertGt(
            pair.getExecBucket0AtVersion(tick, 0).outputOwed, 0, "the residue stays reserved until the last claimant"
        );
        p1[2] = _collectIfAny(third, idThird);
        assertEq(pair.getExecBucket0AtVersion(tick, 0).outputOwed, 0, "P1: the last settle releases the closed pot");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "P1: the released residue is no longer reserved");
        _assertPoolNotShort();
        vm.revertToState(snap);
        p2[2] = _collectIfAny(third, idThird);
        p2[1] = _collectIfAny(victim, idVic);
        assertGt(
            pair.getExecBucket0AtVersion(tick, 0).outputOwed, 0, "the residue stays reserved until the last claimant"
        );
        p2[0] = _collectIfAny(attacker, idAtk);
        assertEq(pair.getExecBucket0AtVersion(tick, 0).outputOwed, 0, "P2: the last settle releases the closed pot");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "P2: the released residue is no longer reserved");
        _assertPoolNotShort();

        assertEq(p1[0], p2[0], "the attacker is paid exactly its own claim first or last");
        assertEq(p1[1], p2[1], "the victim is paid exactly its own claim in either order");
        assertEq(p1[2], p2[2], "the third maker is paid exactly its own claim first or last");
        assertLe(p1[0] + p1[1] + p1[2], reserved, "the claimants never draw more than reserved");
        assertLe(
            reserved - (p1[0] + p1[1] + p1[2]),
            nk / RAY * fills + 3,
            "the unpaid residue stays under N_k/RAY per fill plus one floor per claimant"
        );
        assertLe(reserved - (p1[0] + p1[1] + p1[2]), 300, "measured unpaid residue on this closed slot is 228 wei");
    }

    function test_attack5_reopenAfterResetNoStaleAccrual() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(200_000);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 size = uint128(onTick / 8);
        uint256 idA = _place(attacker, size, tick);
        uint256 idB = _place(victim, size, tick);
        for (uint256 k; k < 4; ++k) {
            _fillFractionOfResting(tick, 1500);
        }
        _collectIfAny(attacker, idA);
        _collectIfAny(victim, idB);
        _cancelWhole(attacker, idA);
        _cancelWhole(victim, idB);
        assertEq(_bucket(tick).count, 0, "every member left, the slot reset");
        assertEq(_bucket(tick).outputOwed, 0, "the reset released the reserved-output residue");
        assertEq(pair.ledger1().fillClaimsOwed, 0, "no stale reservation survives the reset");

        uint256 idC = _place(third, size, tick);
        Order memory oc = IUniPoolPair(address(pair)).getOrder(idC);
        assertEq(oc.yieldAccEntry, _bucket(tick).yieldFillAcc, "the fresh member snapshots the persisted accumulator");
        assertEq(oc.entryFactor, RAY, "the re-opened slot starts at the full factor");

        Reserved memory r = _fillFractionOfResting(tick, 2000);
        uint256 got = _collectIfAny(third, idC);
        assertLe(got, _total(r), "the fresh member draws only its own post-reset fill, no stale accrual");
        assertGt(got, 0, "the fresh member is paid its own fill");
        _assertPoolNotShort();
    }

    function test_attack6_lentClaimFrozenAcrossIndexAndFeeMoves() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(100_000);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 size = uint128(onTick / 8);
        uint256 idA = _place(attacker, size, tick);
        uint256 idB = _place(victim, size, tick);
        _fillFractionOfResting(tick, 2500);

        uint256 frozen = _previewCollect(attacker, idA);
        assertGt(frozen, 0, "the maker has a filled claim");

        uint256 snap = vm.snapshotState();
        _setMakerFee(900_000);
        assertEq(_previewCollect(attacker, idA), frozen, "a maker-fee raise moves nothing");
        vm.revertToState(snap);
        _setMakerFee(0);
        assertEq(_previewCollect(attacker, idA), frozen, "a maker-fee cut moves nothing");
        vm.revertToState(snap);
        pair.forceSupplyIndex(true, 5 * RAY);
        assertEq(_previewCollect(attacker, idA), frozen, "an input-index move moves nothing");
        vm.revertToState(snap);
        _collectIfAny(victim, idB);
        assertEq(_previewCollect(attacker, idA), frozen, "the other maker settling first moves nothing");
        vm.revertToState(snap);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        assertEq(_previewCollect(attacker, idA), frozen, "a year passing moves nothing");
    }

    function test_attack7_noRevertOrPanicOnRoundingPaths() public {
        _deploy(uint128(5e28), uint128(1e29));
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(333_300);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 size = uint128(onTick / 8);
        uint256 idA = _place(attacker, size, tick);
        uint256 idB = _place(victim, size, tick);
        uint256 idC = _place(third, size, tick);

        for (uint256 k; k < 8; ++k) {
            _fillFractionOfResting(tick, 900);
        }
        _collectIfAny(attacker, idA);
        vm.prank(attacker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairNothingToCollect.selector);
        pair.collectOrder(idA, address(0));

        vm.prank(victim);
        pair.cancelOrder(idB, 0, false, address(0));

        _fill(tick, type(uint128).max / 2);
        assertEq(_version(tick), 1, "the slot closed");
        vm.prank(third);
        pair.cancelOrder(idC, 0, false, address(0));
        _collectIfAny(attacker, idA);
        assertEq(pair.ledger1().fillClaimsOwed, 0, "the closed slot's reservation is fully released");
        _assertPoolNotShort();
    }

    function test_attack8_sixDecimalOutputSettleOrderGapIsZero() public {
        _deploy6(18, 6);
        _setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS);
        _setMakerFee(500_000);
        int24 tick = _tick();

        (uint256 onTick,) = IUniPoolPair(address(pair)).getAvailableLentOrder(tick, true);
        uint128 sizeA = uint128(onTick / 4);
        uint256 idAtk = _place(attacker, sizeA, tick);
        uint256 idVic = _place(victim, uint128(onTick / 4 + 999), tick);

        GapResult memory g = _runTwoMakerGap(tick, idAtk, idVic, 50, 20);

        assertGt(g.fills, 0, "some fills produced 6-dec output");
        assertLe(g.sumFirst, g.reserved, "makers never draw more than reserved (6-dec output)");
        assertLe(g.sumSecond, g.reserved, "makers never draw more than reserved (6-dec output)");
        assertEq(g.gap, 0, "on a 6-dec output the settle-order gap is exactly zero");
        assertLe(
            g.reserved - g.sumFirst, 600, "measured unpaid residue on the 6-dec output is 539 wei == 0.000539 token1"
        );
        assertEq(g.sumFirst, g.sumSecond, "both settle orders pay the same total on a 6-dec output");
        assertEq(
            pair.ledger1().fillClaimsOwed, 0, "the closed slot's last claimant releases the residue, never draws it"
        );
    }

    function _previewCollect(address who, uint256 id) internal returns (uint256 out) {
        uint256 snap = vm.snapshotState();
        out = _collectIfAny(who, id);
        vm.revertToState(snap);
    }

    DecimalMockERC20 internal d0;
    DecimalMockERC20 internal d1;

    function _deploy6(uint8 dec0, uint8 dec1) internal {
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
        (d0, d1) = address(a) < address(b) ? (a, b) : (b, a);
        d0.setDecimals(dec0);
        d1.setDecimals(dec1);
        uint128 g0 = uint128(50_000_000_000 * 10 ** dec0);
        uint128 g1 = uint128(50_000_000_000 * 10 ** dec1);
        d0.mint(owner, g0);
        d1.mint(owner, g1);
        d0.approve(address(factory), type(uint256).max);
        d1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(d0), address(d1), 10_000, g0, g1, lp);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        factory.setMaxBorrowPerTickAndRange(
            FactoryConstants.MAX_BORROW_PER_TICK_BPS, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS, one
        );
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, one);
        vm.prank(address(factory));
        p.setFees(0, 0, 0, 0);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        token0 = MockERC20(address(d0));
        token1 = MockERC20(address(d1));
    }
}
