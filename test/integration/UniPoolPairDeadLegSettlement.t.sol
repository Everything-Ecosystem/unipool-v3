// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { ExecBucket, FillTickParams, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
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
import { MockERC20Dec6 } from "./UniPoolPairFillTick.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairDeadLegSettlementTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0xB0B);

    address internal makerA = address(0x1A);
    address internal makerB = address(0x1B);
    address internal makerC = address(0x1C);
    address internal makerD = address(0x1D);

    MockERC20Dec6 internal token0;
    MockERC20Dec6 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    function setUp() public {
        MockERC20Dec6 a = new MockERC20Dec6();
        MockERC20Dec6 b = new MockERC20Dec6();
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
        token0.mint(owner, 2_000_000e6);
        token1.mint(owner, 1_000_000e6);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e6, 1_000_000e6, lp);
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        _zeroFees(pairs);
        factory.setDynamicFee(0, 1e16, pairs);
    }

    /// @dev A lifecycle revert (`NothingToCollect`, `OrderFilled`, a minimum gate) is a legitimate outcome for the
    /// helpers below, so they swallow it. An arithmetic PANIC never is: it is exactly the bricked collect/cancel
    /// class the reserved-pot clamps exist to prevent, and a bare `catch { }` would score that brick as
    /// "the maker recovered zero" — which several assertions here would happily accept.
    /// @param err The raw revert payload.
    function _rejectPanic(bytes memory err) internal {
        if (err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assertTrue(false, "arithmetic panic in an order lifecycle call");
        }
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, uint128 amount, int24 tick) internal returns (uint256 id) {
        token1.mint(who, amount);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(false, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _fill(uint128 amountIn, int24 tick) internal returns (uint256 out) {
        token0.mint(taker, amountIn);
        uint256 before = token1.balanceOf(taker);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        ) { }
        catch (bytes memory err) {
            _rejectPanic(err);
        }
        vm.stopPrank();
        out = token1.balanceOf(taker) - before;
    }

    function _collect(address who, uint256 id) internal returns (uint256 got0) {
        uint256 before = token0.balanceOf(who);
        vm.startPrank(who);
        try pair.collectOrder(id, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch (bytes memory err) {
            _rejectPanic(err);
        }
        vm.stopPrank();
        got0 = token0.balanceOf(who) - before;
    }

    function _cancel(address who, uint256 id) internal returns (uint256 got0, uint256 got1) {
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        vm.startPrank(who);
        try pair.cancelOrder(id, 0, false, address(0), OrderBook.batchOf(address(pair), id)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch (bytes memory err) {
            _rejectPanic(err);
        }
        vm.stopPrank();
        got0 = token0.balanceOf(who) - b0;
        got1 = token1.balanceOf(who) - b1;
    }

    function _closeLiquidity(address who, int24 tick) internal returns (uint256 got0, uint256 got1) {
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        vm.startPrank(who);
        try pair.closeLiquidity(tick, 1e18, address(0)) { }
        catch (bytes memory err) {
            _rejectPanic(err);
        }
        vm.stopPrank();
        got0 = token0.balanceOf(who) - b0;
        got1 = token1.balanceOf(who) - b1;
    }

    function _exit(address who, uint256 id) internal returns (uint256 got0, uint256 got1) {
        (uint256 c0) = _collect(who, id);
        (uint256 x0, uint256 x1) = _cancel(who, id);
        got0 = c0 + x0;
        got1 = x1;
    }

    function _threeMakerPartialWall() internal returns (int24 tick, uint256 idA, uint256 idB, uint256 idC) {
        tick = _spotTick() + 5;
        idA = _place(makerA, 10e6, tick);
        idB = _place(makerB, 10e6, tick);
        idC = _place(makerC, 10e6, tick);

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wallCost = uint128(30e6 * b / 1e18);
        _fill(wallCost * 2 / 3, tick);

        ExecBucket memory bucket = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertGt(bucket.remainingFactor, 0, "fill must be partial");
        assertLt(bucket.remainingFactor, RAY, "fill must have consumed something");
        assertGt((10e6 * uint256(bucket.remainingFactor)) % RAY, 0, "per-member resting must be fractional");
    }

    function test_collectOrder_equalMakersCollectEqualOutput() public {
        (, uint256 idA, uint256 idB, uint256 idC) = _threeMakerPartialWall();

        uint256 gotA = _collect(makerA, idA);
        uint256 gotB = _collect(makerB, idB);
        uint256 gotC = _collect(makerC, idC);

        assertGt(gotA, 0, "first collector is paid");
        assertEq(gotA, gotB, "identical makers collect identical output");
        assertEq(gotB, gotC, "the last collector is not shorted by the earlier draws");
    }

    function test_collectOrder_payoutIsPermutationIndependent() public {
        (, uint256 idA, uint256 idB, uint256 idC) = _threeMakerPartialWall();

        uint256 snapshot = vm.snapshotState();
        uint256 firstA = _collect(makerA, idA);
        vm.revertToState(snapshot);
        uint256 lastA;
        {
            _collect(makerC, idC);
            _collect(makerB, idB);
            lastA = _collect(makerA, idA);
        }

        assertEq(firstA, lastA, "a maker's payout does not depend on who collects first");
    }

    function test_collectOrder_keepsMemberNormUnchanged() public {
        (, uint256 idA,,) = _threeMakerPartialWall();

        Order memory pre = IUniPoolPairViews(address(pair)).getOrder(idA);
        uint256 normBefore = ExecMath._normalize(pre.inputAmount, pre.entryFactor);

        _collect(makerA, idA);

        Order memory post = IUniPoolPairViews(address(pair)).getOrder(idA);
        uint256 normAfter = ExecMath._normalize(post.inputAmount, post.entryFactor);
        assertEq(normAfter, normBefore, "a collect must not erode the member's registered norm");
    }

    function test_cancelOrder_allExitsReturnEscrowAndClaimsToZero() public {
        (, uint256 idA, uint256 idB, uint256 idC) = _threeMakerPartialWall();

        _exit(makerA, idA);
        _exit(makerB, idB);
        _exit(makerC, idC);

        assertEq(pair.ledger1().orderBalance, 0, "no order escrow may survive the last member's exit");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "no reserved fill output may survive the last claimant");
    }

    function test_exitOrder_conservesTakerPaymentAcrossMakers() public {
        int24 tick = _spotTick() + 5;
        uint256 idA = _place(makerA, 10e6, tick);
        uint256 idB = _place(makerB, 10e6, tick);
        uint256 idC = _place(makerC, 10e6, tick);

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wallCost = uint128(30e6 * b / 1e18);
        uint256 takerPaid0 = token0.balanceOf(taker);
        uint256 takerOut1 = _fill(wallCost * 2 / 3, tick);
        takerPaid0 = takerPaid0 + wallCost * 2 / 3 - token0.balanceOf(taker);

        (uint256 a0, uint256 a1) = _exit(makerA, idA);
        (uint256 b0, uint256 b1) = _exit(makerB, idB);
        (uint256 c0, uint256 c1) = _exit(makerC, idC);

        assertLe(a0 + b0 + c0, takerPaid0, "makers never share more than the taker paid");
        assertGe(a0 + b0 + c0 + 3, takerPaid0, "the taker payment reaches the makers up to bounded dust");
        assertLe(takerOut1 + a1 + b1 + c1, 30e6, "token1 conservation");
        assertGe(takerOut1 + a1 + b1 + c1 + 3, 30e6, "no more than bounded token1 dust is withheld");
    }

    /// @dev The member-flooring shape at the LOWEST floor the grid admits (`MIN_TOKEN_AMOUNT_RAW_UNITS`): two minimum
    /// co-makers are walked down to the residual floor, where no member is ever floored to zero, and the bucket then
    /// refuses every partial fill outright instead of settling as fully filled and letting the first collector take
    /// the whole pot.
    function test_fillTick_minimumCoMakersAreAllOrNothingAtTheResidualFloor() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMinTokenAmount(false, 1000, pairs);

        int24 tick = _spotTick() + 5;
        _place(makerA, 1000, tick);
        _place(makerB, 1000, tick);
        assertEq(pair.ledger1().orderBalance, 2000, "both minimum-size makers rest in the same bucket");

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _fill(uint128(2000 * b / 1e18 * 2 / 3), tick);

        ExecBucket memory bucket = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertEq(pair.ledger1().orderBalance, 1000, "the clamp lands the residual on exactly the floor");
        assertEq(bucket.remainingFactor, RAY / 2, "half the wall survives");
        assertEq(
            ExecMath._memberResting(1000, ExecMath._fullFactor(), bucket.scale, bucket.remainingFactor),
            500,
            "and no member is floored to zero"
        );

        _fill(uint128(1000 * b / 1e18 * 2 / 3), tick);

        bucket = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertEq(bucket.remainingFactor, RAY / 2, "a member-flooring partial fill must not be admitted at all");
        assertEq(pair.ledger1().orderBalance, 1000, "and it must leave both makers' escrow untouched");
    }

    function test_exitOrder_minimumCoMakersShareAWholeFillEvenly() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMinTokenAmount(false, 1000, pairs);

        int24 tick = _spotTick() + 5;
        uint256 idA = _place(makerA, 1000, tick);
        uint256 idB = _place(makerB, 1000, tick);
        assertEq(pair.ledger1().orderBalance, 2000, "both minimum-size makers rest in the same bucket");

        _fill(uint128(2000 * TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID) / 1e18 + 2), tick);

        ExecBucket memory bucket = IUniPoolPairViews(address(pair)).getExecBucketDead(tick, false);
        assertEq(bucket.remainingFactor, 0, "the whole wall is the only fill the grid admits, and it lands");

        (uint256 a0, uint256 a1) = _exit(makerA, idA);
        (uint256 b0, uint256 b1) = _exit(makerB, idB);

        assertEq(a0 + a1 * 2, b0 + b1 * 2, "co-makers of one whole fill recover the same value");
        assertGt(b0 + b1, 0, "the second maker out is not zeroed by the first");
        assertEq(pair.ledger1().orderBalance, 0, "no principal is left in escrow without an owner");
    }

    function test_fillTick_fullLifecycleZeroesEveryPotAndPaysLateJoinerFairly() public {
        int24 tick = _spotTick() + 5;
        uint256 idA = _place(makerA, 10e6, tick);
        uint256 idB = _place(makerB, 10e6, tick);
        uint256 idC = _place(makerC, 10e6, tick);

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wallCost = uint128(30e6 * b / 1e18);
        _fill(wallCost * 2 / 3, tick);

        uint256 gotA1 = _collect(makerA, idA);
        (, uint256 gotB1) = _cancel(makerB, idB);

        uint256 idD = _place(makerD, 10e6, tick);
        _fill(wallCost, tick);

        uint256 gotA2 = _collect(makerA, idA);
        (uint256 cA0, uint256 cA1) = _cancel(makerA, idA);
        uint256 gotC = _collect(makerC, idC);
        (uint256 cC0, uint256 cC1) = _cancel(makerC, idC);
        uint256 gotD = _collect(makerD, idD);
        (uint256 cD0, uint256 cD1) = _cancel(makerD, idD);

        assertEq(gotA1 + gotA2 + cA0, gotC + cC0, "equal makers end with equal output");
        assertEq(cA1 + cC1 + cD1, 0, "a fully consumed wall returns no principal");
        assertGt(gotD + cD0, 0, "the late joiner is paid for its own fills");
        assertGt(gotB1, 0, "the early canceller recovered resting principal");

        assertEq(pair.ledger1().orderBalance, 0, "order escrow drains to zero");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "reserved output drains to zero");
    }

    function test_collectOrder_makerFeeSharesRideTheAccumulatorEvenly() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setDynamicFee(3000, 1e16, pairs);
        factory.setFees(3000, 1000, 0, 0, 0, 0, 0, pairs);
        factory.setMakerFees(500_000, 500_000, pairs);

        (, uint256 idA, uint256 idB, uint256 idC) = _threeMakerPartialWall();

        uint256 gotA = _collect(makerA, idA);
        uint256 gotB = _collect(makerB, idB);
        uint256 gotC = _collect(makerC, idC);

        assertGt(gotA, 0, "fee-on collect pays");
        assertEq(gotA, gotB, "identical makers collect identical output under maker fees");
        assertEq(gotB, gotC, "the maker-fee fold does not re-introduce the settle-order race");
    }

    function test_exitOrder_plainMakerIsWholeBesideALiquidityOrder() public {
        int24 tick = _spotTick() + 5;
        uint256 idA = _place(makerA, 10e6, tick);
        token1.mint(makerB, 10e6);
        vm.startPrank(makerB);
        token1.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, 0, 10e6, 0, address(0));
        vm.stopPrank();

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _fill(uint128(uint256(20e6) * b / 1e18 * 2 / 3), tick);

        (uint256 a0, uint256 a1) = _exit(makerA, idA);
        assertGt(a0, 0, "the plain co-maker collects its own share beside the flip tranche");
        assertGt(a1, 0, "the plain co-maker recovers its resting principal");

        (uint256 b0, uint256 b1) = _closeLiquidity(makerB, tick);
        assertEq(pair.ledger1().orderBalance, 0, "no escrow residue once the flip cell drains too");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "no reserved-output residue either");
        b0;
        b1;
    }

    function testFuzz_deadLeg_terminalStateIsAlwaysClean(uint128 qa, uint128 qb, uint128 qc, uint8 fillNum) public {
        qa = uint128(bound(qa, 1000, 50_000e6));
        qb = uint128(bound(qb, 1000, 50_000e6));
        qc = uint128(bound(qc, 1000, 50_000e6));
        fillNum = uint8(bound(fillNum, 1, 9));

        int24 tick = _spotTick() + 5;
        uint256 idA = _place(makerA, qa, tick);
        uint256 idB = _place(makerB, qb, tick);
        uint256 idC = _place(makerC, qc, tick);

        uint256 wall = uint256(qa) + qb + qc;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wallCost = uint128(wall * b / 1e18);
        uint256 takerOut1 = _fill(uint128(uint256(wallCost) * fillNum / 10), tick);

        _collect(makerA, idA);
        (uint256 a0, uint256 a1) = _exit(makerA, idA);
        (uint256 b0, uint256 b1) = _exit(makerB, idB);
        (uint256 c0, uint256 c1) = _exit(makerC, idC);

        assertLe(takerOut1 + a1 + b1 + c1, wall, "token1 conservation");
        assertEq(pair.ledger1().orderBalance, 0, "terminal order escrow is zero");
        assertEq(pair.ledger0().fillClaimsOwed, 0, "terminal reserved output is zero");
        a0;
        b0;
        c0;
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(address(factory));
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}
