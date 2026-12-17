// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanParams,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairFees } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { PreviewBudgetHarness, deployPreviewBudgetHarness } from "../harness/PreviewBudgetHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for PreviewBudgetHarness;

abstract contract PreviewBudgetFixture is Test, BackingSurplusOracle {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant CAP = Constants.PREAMBLE_LIQUIDATION_ITER;
    uint128 internal constant LOAN = 2e15;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    PreviewBudgetHarness internal pair;

    function setUp() public virtual {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        PreviewBudgetHarness impl = deployPreviewBudgetHarness();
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
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = PreviewBudgetHarness(address(p));
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, only);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness) {
        return UniPoolPairFillHarness(address(pair));
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20) {
        return isT0 ? token0 : token1;
    }

    function _v() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    function _hotToken0Rate() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _seedUnderwaterToken0Backlog(uint256 n) internal {
        _seedUnderwaterToken0Backlog(n, LOAN);
    }

    function _seedUnderwaterToken0Backlog(uint256 n, uint128 loanSize) internal {
        _hotToken0Rate();
        pair.updateState();
        (uint256 r0, uint256 r1) = _v().getReserves();
        int24 baseTick = _v()
            .calcTickAtPrice((r1 * WAD) / r0, _v().getInterestMultiplier0(), _v().previewYieldAccumulator(true), true);
        int16 buffer = _v().getTickBuffer();

        token1.mint(borrower, 1_000_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        for (uint256 i; i < n; ++i) {
            pair.borrowTracked(
                BorrowParams({
                    isToken0: true,
                    loanParams: LoanParams({
                        amountOut: loanSize,
                        liquidationTick: baseTick + buffer + int16(int256(i + 1)),
                        maxCollateralIn: type(uint128).max
                    }),
                    owner: borrower,
                    to: borrower,
                    callbackData: ""
                })
            );
        }
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + 7300 days);
        pair.updateState();
    }

    function _routerFloor(bool isToken0Out, uint128 amountIn) internal view returns (uint128 floor_) {
        address tin = isToken0Out ? address(token1) : address(token0);
        UniPoolPairSwap.SwapInfo memory info = UniPoolPairSwap.getSwapInfo(address(factory), address(pair), tin);
        floor_ = UniPoolPairFees.getAmountOut(info.curve, info.isToken0Out, amountIn, info.fees);
    }

    function _delivered(bool isToken0Out, uint128 amountIn) internal returns (uint256 delivered_) {
        (address tin, address tout) =
            isToken0Out ? (address(token1), address(token0)) : (address(token0), address(token1));
        uint256 snap = vm.snapshotState();
        MockERC20(tin).mint(taker, amountIn);
        vm.startPrank(taker);
        MockERC20(tin).approve(address(pair), type(uint256).max);
        uint256 before = MockERC20(tout).balanceOf(taker);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        delivered_ = MockERC20(tout).balanceOf(taker) - before;
        vm.stopPrank();
        _check("router floor / after the reference swap");
        vm.revertToState(snap);
    }

    function _routerLegReverts(bool isToken0Out, uint128 amountIn, uint128 floor) internal returns (bool reverted_) {
        (address tin,) = isToken0Out ? (address(token1), address(token0)) : (address(token0), address(token1));
        uint256 snap = vm.snapshotState();
        MockERC20(tin).mint(taker, amountIn);
        vm.startPrank(taker);
        MockERC20(tin).approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: floor, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            reverted_ = false;
        } catch (bytes memory err) {
            reverted_ = bytes4(err) == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _outLegFenced(bool isToken0Out, uint128 amountIn) internal returns (bool fenced_) {
        (address tin,) = isToken0Out ? (address(token1), address(token0)) : (address(token0), address(token1));
        uint256 snap = vm.snapshotState();
        MockERC20(tin).mint(taker, amountIn);
        vm.startPrank(taker);
        MockERC20(tin).approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            fenced_ = false;
        } catch (bytes memory err) {
            fenced_ = bytes4(err) == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _exactOutLegReverts(bool isToken0Out, uint128 amountOut)
        internal
        returns (bool reverted_, uint128 quotedIn_)
    {
        address tin = isToken0Out ? address(token1) : address(token0);
        UniPoolPairSwap.SwapInfo memory info = UniPoolPairSwap.getSwapInfo(address(factory), address(pair), tin);
        quotedIn_ = UniPoolPairFees.getAmountIn(info.curve, info.isToken0Out, amountOut, info.fees);
        uint256 snap = vm.snapshotState();
        MockERC20(tin).mint(taker, quotedIn_);
        vm.startPrank(taker);
        MockERC20(tin).approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({
                amountIn: quotedIn_, amountOut: amountOut, isToken0Out: isToken0Out, to: taker, callBackData: ""
            })
        ) {
            reverted_ = false;
        } catch (bytes memory err) {
            reverted_ = bytes4(err) == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }
}

contract UniPoolPairViewCascadeAdversarialTest is PreviewBudgetFixture {
    function test_previewReserves_matchesTheGate() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        (uint256 loansBefore,) = LiveLoans.count(_v());
        assertEq(loansBefore, CAP + 16, "setup: the backlog exceeds the preamble budget");
        _check("adversarial / before the preamble");

        (uint256 previewR0, uint256 previewR1) = _v().previewReserves();
        LiquidationResult memory atBudget = pair.previewLiquidationBounded(CAP);

        pair.distributeProtocolFees();

        (uint256 committedR0, uint256 committedR1) = _v().getReserves();
        (uint256 loansAfter,) = LiveLoans.count(_v());
        _check("adversarial / after the preamble");

        console2.log("backlog before / after", loansBefore, loansAfter);
        console2.log("previewReserves  r0/r1", previewR0, previewR1);
        console2.log("preview(CAP)     r0/r1", uint256(atBudget.reserve0), uint256(atBudget.reserve1));
        console2.log("committed        r0/r1", committedR0, committedR1);
        console2.log(
            "delta r0 (previewReserves - committed)",
            previewR0 > committedR0 ? previewR0 - committedR0 : committedR0 - previewR0
        );
        console2.log(
            "delta r1 (previewReserves - committed)",
            previewR1 > committedR1 ? previewR1 - committedR1 : committedR1 - previewR1
        );

        assertGt(loansAfter, 0, "the gate parked: the preamble did NOT drain the backlog");
        assertEq(uint256(atBudget.reserve0), committedR0, "the budgeted preview missed the gate's token0 reserve");
        assertEq(uint256(atBudget.reserve1), committedR1, "the budgeted preview missed the gate's token1 reserve");
        assertEq(previewR0, committedR0, "previewReserves matches the gate token0 reserve");
        assertEq(previewR1, committedR1, "previewReserves matches the gate token1 reserve");
    }

    function test_previewLiquidation_reproducesTheGateAtTheBudgetAndNowhereElse() public {
        _seedUnderwaterToken0Backlog(CAP + 16);

        uint256 snap = vm.snapshotState();
        pair.distributeProtocolFees();
        (uint256 committedR0, uint256 committedR1) = _v().getReserves();
        vm.revertToState(snap);

        uint256 matches;
        uint256 firstMatch = type(uint256).max;
        for (uint256 k = 1; k <= CAP + 24; ++k) {
            LiquidationResult memory r = pair.previewLiquidationBounded(k);
            if (uint256(r.reserve0) == committedR0 && uint256(r.reserve1) == committedR1) {
                matches++;
                if (firstMatch == type(uint256).max) firstMatch = k;
            }
        }
        LiquidationResult memory unbounded = pair.previewLiquidationBounded(type(uint256).max);
        LiquidationResult memory atBudget = pair.previewLiquidationBounded(CAP);

        console2.log("committed r0/r1", committedR0, committedR1);
        console2.log("preview(uint256.max) r0/r1", uint256(unbounded.reserve0), uint256(unbounded.reserve1));
        console2.log("preview(CAP)         r0/r1", uint256(atBudget.reserve0), uint256(atBudget.reserve1));
        console2.log(
            "preview(CAP) ticks0 / preview(max) ticks0",
            uint256(atBudget.liquidatedTicks0),
            uint256(unbounded.liquidatedTicks0)
        );
        console2.log("maxIter values in [1, CAP+24] that reproduce the gate", matches, firstMatch);

        assertEq(matches, 1, "more than one budget reproduces the gate: the preview is not keyed to the budget");
        assertEq(firstMatch, CAP, "the budget that reproduces the gate is not the gate's own budget");
        assertGt(
            uint256(unbounded.liquidatedTicks0),
            uint256(atBudget.liquidatedTicks0),
            "the unbounded preview did not out-walk the budgeted one: the probe is vacuous"
        );
        _check("budget parity");
    }

    function test_previewLiquidation_atBudgetSpendsExactlyTheGatesBudgetAndParks() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        LiquidationResult memory atBudget = pair.previewLiquidationBounded(CAP);

        uint256 snap = vm.snapshotState();
        pair.distributeProtocolFees();
        (uint256 loansAfter,) = LiveLoans.count(_v());
        vm.revertToState(snap);

        uint256 gateDrained = CAP + 16 - loansAfter;
        console2.log(
            "gate drained ticks / preview(CAP) previewed ticks0", gateDrained, uint256(atBudget.liquidatedTicks0)
        );
        console2.log("preview(CAP) parked0 / parked1", atBudget.parked0 ? 1 : 0, atBudget.parked1 ? 1 : 0);

        assertEq(
            uint256(atBudget.liquidatedTicks0), gateDrained, "the budgeted preview did not spend the gate's budget"
        );
        assertEq(uint256(atBudget.liquidatedTicks0), CAP, "the gate did not exhaust its budget: the probe is vacuous");
        assertTrue(atBudget.parked0, "the budgeted preview exhausted the budget without parking token0");
        assertTrue(atBudget.parked1, "the budgeted preview exhausted the budget without parking token1");
        _check("budget park");
    }

    function test_previewReserves_gasSaturatesWithItsTickBudget() public {
        uint256[5] memory sizes = [uint256(8), 32, 64, 128, 256];
        uint256[5] memory viewGas;
        uint256[5] memory execGas;
        for (uint256 i; i < sizes.length; ++i) {
            uint256 snap = vm.snapshotState();
            _seedUnderwaterToken0Backlog(sizes[i]);
            (uint256 loans,) = LiveLoans.count(_v());

            uint256 g0 = gasleft();
            _v().previewReserves();
            viewGas[i] = g0 - gasleft();

            token0.mint(taker, 1e18);
            vm.startPrank(taker);
            token0.approve(address(pair), type(uint256).max);
            SwapParams memory sp =
                SwapParams({ amountIn: 1e15, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" });
            uint256 g1 = gasleft();
            pair.swap(sp);
            execGas[i] = g1 - gasleft();
            vm.stopPrank();
            _check("preview gas / after the swap");

            console2.log("ticks / previewReserves gas / swap-preamble gas", loans, viewGas[i], execGas[i]);
            vm.revertToState(snap);
        }

        assertLt(viewGas[4], (viewGas[2] * 101) / 100, "previewReserves gas saturates with its tick budget");
        assertLt(execGas[4], (execGas[3] * 101) / 100, "the swap preamble gas is not saturated by its tick budget");
    }

    function test_unboundedLiquidate_gasIsUnboundedInTheBacklog() public {
        uint256[4] memory sizes = [uint256(32), 64, 128, 256];
        uint256[4] memory used;
        for (uint256 i; i < sizes.length; ++i) {
            uint256 snap = vm.snapshotState();
            _seedUnderwaterToken0Backlog(sizes[i]);
            uint256 g0 = gasleft();
            pair.liquidate(type(uint256).max);
            used[i] = g0 - gasleft();
            (uint256 remaining,) = LiveLoans.count(_v());
            _check("unbounded liquidate");
            console2.log("ticks / liquidate(uint256.max) gas / remaining", sizes[i], used[i], remaining);
            assertEq(remaining, 0, "the unbounded call left loans behind");
            vm.revertToState(snap);
        }
        assertGt(used[3], used[1] * 3, "liquidate(uint256.max) gas is bounded in the backlog after all");
    }

    function test_routerSwapPricing_quoteGasSaturatesWithTheBudget() public {
        uint256[4] memory sizes = [uint256(0), 32, 128, 256];
        uint256[4] memory used;
        for (uint256 i; i < sizes.length; ++i) {
            uint256 snap = vm.snapshotState();
            if (sizes[i] > 0) _seedUnderwaterToken0Backlog(sizes[i]);
            uint256 g0 = gasleft();
            UniPoolPairSwap.getSwapInfo(address(factory), address(pair), address(token1));
            used[i] = g0 - gasleft();
            _check("router quote gas");
            console2.log("backlog ticks / getSwapInfo gas (paid inside every router swap leg)", sizes[i], used[i]);
            vm.revertToState(snap);
        }
        assertLt(used[3], (used[2] * 101) / 100, "the router per-leg quote gas saturates with the preamble budget");
    }

    function test_routerSwapFloor_matchesDeliveryOnceThePreviewIsBudgeted() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        uint128 amountIn = 1000e18;

        uint128 floorOut1 = _routerFloor(false, amountIn);
        uint256 delivered1 = _delivered(false, amountIn);

        console2.log("t0->t1  router floor / delivered", uint256(floorOut1), delivered1);

        assertTrue(_outLegFenced(true, amountIn), "the token0-out leg sold the side a due tick still parks");
        assertEq(uint256(floorOut1), delivered1, "the token1-out floor equals delivery once the preview is budgeted");
        assertFalse(_routerLegReverts(false, amountIn, floorOut1), "the pair honours the router token1-out floor");
        _check("router floor / measured");
    }

    function test_routerExactOutLeg_stillHonoursItsOwnQuotePastTheBudget() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        uint128 wanted = 400e18;

        (bool revertedT1Out, uint128 quotedInT1Out) = _exactOutLegReverts(false, wanted);
        (bool revertedT0Out, uint128 quotedInT0Out) = _exactOutLegReverts(true, wanted);

        console2.log("exact-out t0->t1  wanted / quoted amountIn", uint256(wanted), uint256(quotedInT1Out));
        console2.log("   the pair refused that pairing", revertedT1Out ? 1 : 0);
        console2.log("exact-out t1->t0  wanted / quoted amountIn", uint256(wanted), uint256(quotedInT0Out));
        console2.log("   the pair refused that pairing", revertedT0Out ? 1 : 0);

        assertGt(quotedInT1Out, 0, "setup: the exact-out quote is empty");
        assertGt(quotedInT0Out, 0, "setup: the exact-out quote is empty");
        assertFalse(revertedT1Out, "the token1-out exact-out leg stopped honouring its own quote");
        assertFalse(revertedT0Out, "the token0-out exact-out leg failed its own quote");
        assertTrue(_outLegFenced(true, quotedInT0Out), "the token0-out exact-out leg sold the parked side");
        _check("router exact-out leg");
    }

    function test_routerSwapFloor_isExactWhileTheBacklogFitsTheBudget() public {
        _seedUnderwaterToken0Backlog(CAP / 2);
        uint128 amountIn = 1000e18;

        uint128 floorOut0 = _routerFloor(true, amountIn);
        uint256 delivered0 = _delivered(true, amountIn);
        uint128 floorOut1 = _routerFloor(false, amountIn);
        uint256 delivered1 = _delivered(false, amountIn);

        console2.log("t1->t0  router floor / delivered", uint256(floorOut0), delivered0);
        console2.log("t0->t1  router floor / delivered", uint256(floorOut1), delivered1);

        assertEq(uint256(floorOut0), delivered0, "the token0-out floor missed delivery inside the budget");
        assertEq(uint256(floorOut1), delivered1, "the token1-out floor missed delivery inside the budget");
        _check("router floor / inside the budget");
    }

    function test_routerSwapFloor_neverOverQuotesAtAnySwapSize() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        uint128[4] memory ins = [uint128(1e15), 1e18, 1000e18, 100_000e18];
        uint256[4] memory over;
        for (uint256 i; i < ins.length; ++i) {
            uint128 floor = _routerFloor(false, ins[i]);
            uint256 delivered = _delivered(false, ins[i]);
            over[i] = floor > delivered ? uint256(floor) - delivered : 0;
            console2.log("t0->t1 in / floor / delivered", uint256(ins[i]), uint256(floor), delivered);
            console2.log("   floor above delivery by", over[i]);
        }
        assertEq(over[3], 0, "no over-quote at any swap size once the preview is budgeted");
        assertEq(over[2], 0, "no over-quote at any swap size once the preview is budgeted");
        assertEq(over[1], 0, "no over-quote at any swap size once the preview is budgeted");
        assertEq(over[0], 0, "no over-quote at any swap size once the preview is budgeted");
        _check("router floor / size sweep");
    }

    function test_routerSwapFloor_holdsAtEveryParkedValue() public {
        uint128[3] memory loanSizes = [uint128(2e15), 2e17, 2e18];
        for (uint256 i; i < loanSizes.length; ++i) {
            uint256 snap = vm.snapshotState();
            _seedUnderwaterToken0Backlog(CAP + 32, loanSizes[i]);
            uint128 amountIn = 1000e18;

            uint128 floor = _routerFloor(false, amountIn);
            uint256 delivered = _delivered(false, amountIn);

            console2.log("loanSize / router floor / delivered", uint256(loanSizes[i]), uint256(floor), delivered);
            assertLe(uint256(floor), delivered, "the token1-out floor landed above delivery");
            assertTrue(_outLegFenced(true, amountIn), "the token0-out leg sold the side a due tick still parks");
            _check("router floor / parked value");
            vm.revertToState(snap);
        }
    }

    function test_backlogFeasibility_atScale() public {
        uint256[4] memory sizes = [uint256(128), 256, 512, 1024];
        for (uint256 i; i < sizes.length; ++i) {
            uint256 snap = vm.snapshotState();
            _seedUnderwaterToken0Backlog(sizes[i]);
            (uint256 loans,) = LiveLoans.count(_v());
            uint256 g0 = gasleft();
            _v().previewReserves();
            uint256 viewGas = g0 - gasleft();
            LiquidationResult memory r = pair.previewLiquidationBounded(type(uint256).max);
            console2.log("requested / seeded ticks / previewReserves gas", sizes[i], loans, viewGas);
            console2.log(
                "   previewed ticks0 (the admissible prefix) / parked0", uint256(r.liquidatedTicks0), r.parked0 ? 1 : 0
            );
            assertLe(uint256(r.liquidatedTicks0), loans, "the preview walked more ticks than the backlog holds");
            _check("backlog feasibility");
            vm.revertToState(snap);
        }
    }

    function test_routerAddLiquidityLoop_gasAtScale() public {
        uint256[3] memory sizes = [uint256(128), 512, 1024];
        for (uint256 i; i < sizes.length; ++i) {
            uint256 snap = vm.snapshotState();
            _seedUnderwaterToken0Backlog(sizes[i]);
            uint256 rounds;
            uint256 total;
            LiquidationResult memory res;
            do {
                uint256 g0 = gasleft();
                res = pair.liquidate(type(uint256).max);
                total += g0 - gasleft();
                rounds++;
            } while ((res.liquidatedTicks0 > 0 || res.liquidatedTicks1 > 0) && rounds < 20);
            (uint256 remaining,) = LiveLoans.count(_v());
            console2.log("backlog / addLiquidity-loop rounds / total gas", sizes[i], rounds, total);
            console2.log("   loans remaining", remaining);
            _check("addLiquidity loop");
            vm.revertToState(snap);
        }
    }
}
