// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSwap as SwapLib } from "../../src/libraries/UniPoolPairSwap.sol";
import { BandSpreadHarness, deployBandSpreadHarness } from "../harness/BandSpreadHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { amountOutMargin } from "../utils/QuoterMargin.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairBandSpreadTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    BandSpreadHarness internal pair;

    uint128 internal constant DISPLACE_IN = 150_000e18;
    uint128 internal constant PROBE_IN = 10_000e18;
    uint256 internal constant SPLIT_TOLERANCE_DIVISOR = 1e5;
    uint256 internal constant FLAT_RESTART_GAIN_DIVISOR = 1000;
    uint128 internal constant SPLIT_TOTAL = 50_000e18;
    uint128 internal constant MAX_SPLIT_TOTAL = 100_000e18;
    uint256 internal constant MAX_CHUNKS = 20;
    uint128 internal constant MAX_SANDWICH_LEG = 50_000e18;
    uint128 internal constant DUST_IN = 1e6;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        BandSpreadHarness impl = deployBandSpreadHarness();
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
        pair = BandSpreadHarness(address(p));

        token0.mint(trader, 10_000_000e18);
        token1.mint(trader, 10_000_000e18);
        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal returns (uint128 out_) {
        MockERC20 outToken = isToken0Out ? token0 : token1;
        uint256 before = outToken.balanceOf(trader);
        vm.prank(trader);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" })
        );
        out_ = uint128(outToken.balanceOf(trader) - before);
    }

    function _openBandUp() internal {
        _swap(DISPLACE_IN, true);
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
    }

    function test_spread_zeroAtRest_bothDirections() public view {
        assertEq(pair.extGetAmountOut(true, PROBE_IN), pair.extGetAmountOutRaw(true, PROBE_IN));
        assertEq(pair.extGetAmountOut(false, PROBE_IN), pair.extGetAmountOutRaw(false, PROBE_IN));
    }

    function test_spread_chargesConsumingDirectionOnly() public {
        _openBandUp();
        assertLt(pair.extGetAmountOut(false, PROBE_IN), pair.extGetAmountOutRaw(false, PROBE_IN));
        assertEq(pair.extGetAmountOut(true, PROBE_IN), pair.extGetAmountOutRaw(true, PROBE_IN));
    }

    function test_spread_roundTripForfeitsDisplacement() public {
        uint128 got0 = _swap(DISPLACE_IN, true);
        uint128 rawReverse = pair.extGetAmountOutRaw(false, got0);
        uint128 gotBack1 = _swap(got0, false);
        assertLt(gotBack1, rawReverse);
        assertLt(gotBack1, DISPLACE_IN);
    }

    function test_spread_reversalChargedWithinSameBlock() public {
        _swap(DISPLACE_IN, true);
        assertLt(pair.extGetAmountOut(false, PROBE_IN), pair.extGetAmountOutRaw(false, PROBE_IN));
    }

    function test_spread_quoteMatchesExecution() public {
        _openBandUp();
        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, PROBE_IN);
        uint256 balBefore = token1.balanceOf(trader);
        _swap(PROBE_IN, false);
        assertEq(token1.balanceOf(trader) - balBefore, quoted);
    }

    function test_spread_getAmountInConsistentWithGetAmountOut() public {
        _openBandUp();
        uint128 out = pair.extGetAmountOut(false, PROBE_IN);
        uint128 inNeeded = pair.extGetAmountIn(false, out);
        assertGe(inNeeded, PROBE_IN * 9999 / 10_000);
        assertLe(inNeeded, PROBE_IN * 10_001 / 10_000);
    }

    function testFuzz_spread_getAmountInSufficientWithDynamicFeeWhileDisplaced(uint128 amountOut, bool isToken0Out)
        public
    {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setTickBuffer(39, ps);
        factory.setDynamicFee(140_000, 23e14, ps);
        _swap(DISPLACE_IN, true);

        amountOut = uint128(bound(amountOut, 1e18, 200_000e18));
        uint128 requiredIn = pair.extGetAmountIn(isToken0Out, amountOut);
        uint128 achievedOut = pair.extGetAmountOut(isToken0Out, requiredIn);
        assertGe(achievedOut, amountOut - amountOut / 1e9 - 1);
        assertLe(achievedOut, uint256(amountOut) * (PIPS - 42_500 - 7500) / (PIPS - 140_000 - 7500));
    }

    function test_spread_decayClosesCharge() public {
        _openBandUp();
        uint128 healCharged = pair.extGetAmountOut(false, PROBE_IN);
        vm.warp(vm.getBlockTimestamp() + 200);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
        uint128 healAfterDecay = pair.extGetAmountOut(false, PROBE_IN);
        uint128 healRaw = pair.extGetAmountOutRaw(false, PROBE_IN);
        assertGt(healAfterDecay, healCharged);
        assertApproxEqRel(healAfterDecay, healRaw, 1e12);
    }

    function _band() internal view returns (uint256 priceBuy_, uint256 priceSell_) {
        (priceBuy_, priceSell_) = IUniPoolPair(address(pair)).getPriceBand();
    }

    function test_spread_anchoredLegMovesItsAnchorToWhereItStopped() public {
        _openBandUp();
        (uint256 buyBefore, uint256 sellBefore) = _band();
        assertGt(buyBefore, pair.extLiveSpot());
        _swap(PROBE_IN, false);
        (uint256 buyAfter, uint256 sellAfter) = _band();
        assertGt(buyAfter, buyBefore);
        assertGe(buyAfter, pair.extLiveSpot());
        assertEq(sellAfter, sellBefore);
    }

    function test_spread_anchoredSellLowersPriceSellToWhereItStopped() public {
        _swap(DISPLACE_IN, false);
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
        (uint256 buyBefore, uint256 sellBefore) = _band();
        assertLt(sellBefore, pair.extLiveSpot());
        _swap(PROBE_IN, true);
        (uint256 buyAfter, uint256 sellAfter) = _band();
        assertLt(sellAfter, sellBefore);
        assertLe(sellAfter, pair.extLiveSpot());
        assertEq(buyAfter, buyBefore);
    }

    function test_spread_sameBlockBuysWalkARisingAsk() public {
        _openBandUp();
        uint128 first = _swap(PROBE_IN, false);
        uint128 second = _swap(PROBE_IN, false);
        uint128 third = _swap(PROBE_IN, false);
        assertGt(first, second);
        assertGt(second, third);
    }

    function test_spread_splitHealPaysNoLessThanOneShot() public {
        _openBandUp();
        uint256 snap = vm.snapshotState();
        uint256 oneShot = _swap(5 * PROBE_IN, false);
        vm.revertToState(snap);
        uint256 split;
        for (uint256 i; i < 5; ++i) {
            split += _swap(PROBE_IN, false);
        }
        assertLe(split, oneShot + oneShot / SPLIT_TOLERANCE_DIVISOR);
    }

    function test_spread_rawPushFromRestLeavesTheBand() public {
        (uint256 buyBefore, uint256 sellBefore) = _band();
        _swap(DISPLACE_IN, true);
        (uint256 buyAfter, uint256 sellAfter) = _band();
        assertEq(buyAfter, buyBefore);
        assertEq(sellAfter, sellBefore);
    }

    function test_spread_dustRawPushFromRestLeavesTheBand() public {
        (uint256 buyBefore, uint256 sellBefore) = _band();
        for (uint256 dir; dir < 2; ++dir) {
            uint256 snap = vm.snapshotState();
            _swap(DUST_IN, dir == 0);
            (uint256 buyAfter, uint256 sellAfter) = _band();
            assertEq(buyAfter, buyBefore);
            assertEq(sellAfter, sellBefore);
            vm.revertToState(snap);
        }
    }

    function test_spread_sameBlockReversalMovesOnlyItsOwnAnchor() public {
        (uint256 buyBefore, uint256 sellBefore) = _band();
        uint128 got0 = _swap(DISPLACE_IN, true);
        _swap(got0, false);
        (uint256 buyAfter, uint256 sellAfter) = _band();
        assertGt(buyAfter, buyBefore);
        assertEq(sellAfter, sellBefore);
    }

    function test_spread_quoteAfterAWalkMatchesExecution() public {
        _openBandUp();
        _swap(PROBE_IN, false);
        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, PROBE_IN);
        assertEq(_swap(PROBE_IN, false), quoted);
    }

    function test_spread_walkPublishesTheMovedAnchor() public {
        _openBandUp();
        vm.recordLogs();
        _swap(PROBE_IN, false);
        (uint256 buy,) = _band();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 published;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.AccrualSync.selector) {
                continue;
            }
            (,,,, uint256 priceBuy,,) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
            assertEq(priceBuy, buy);
            ++published;
        }
        assertEq(published, 1);
    }

    function _nextBlock() internal {
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
    }

    function _openBandFor(bool isToken0Out) internal {
        _swap(DISPLACE_IN, !isToken0Out);
        _nextBlock();
    }

    function _splitOut(uint128 total, uint256 n, bool isToken0Out, bool frozen) internal returns (uint256 out_) {
        (uint256 buy, uint256 sell) = _band();
        for (uint256 i; i < n; ++i) {
            out_ += _swap(uint128(total / n), isToken0Out);
            if (frozen) pair.extSetBand(buy, sell);
        }
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_spread_splitGainsUnderTenPpmOverOneShot(uint256 n, uint128 total, bool isToken0Out) public {
        n = bound(n, 2, MAX_CHUNKS);
        total = uint128(bound(total, PROBE_IN, MAX_SPLIT_TOTAL));
        total -= uint128(total % n);
        _openBandFor(isToken0Out);
        uint256 snap = vm.snapshotState();
        uint256 oneShot = _swap(total, isToken0Out);
        vm.revertToState(snap);
        assertLe(_splitOut(total, n, isToken0Out, false), oneShot + oneShot / SPLIT_TOLERANCE_DIVISOR);
    }

    function test_spread_walkLeavesUnderAThousandthOfTheFlatRestartSplitGain() public {
        for (uint256 dir; dir < 2; ++dir) {
            bool isToken0Out = dir == 0;
            uint256 root = vm.snapshotState();
            _openBandFor(isToken0Out);
            uint256 snap = vm.snapshotState();
            uint256 oneShot = _swap(SPLIT_TOTAL, isToken0Out);
            vm.revertToState(snap);
            uint256 flat = _splitOut(SPLIT_TOTAL, 5, isToken0Out, true);
            vm.revertToState(snap);
            uint256 walked = _splitOut(SPLIT_TOTAL, 5, isToken0Out, false);
            assertGt(flat, oneShot);
            assertLe(walked > oneShot ? walked - oneShot : 0, (flat - oneShot) / FLAT_RESTART_GAIN_DIVISOR);
            vm.revertToState(root);
        }
    }

    function test_spread_sellerAfterASaleAndAPartBuyBackFromRestPricesRaw() public {
        (, uint256 sellBefore) = _band();
        uint128 got0 = _swap(DISPLACE_IN, true);
        _swap(got0 / 2, false);
        (, uint256 sellAfter) = _band();
        assertEq(sellAfter, sellBefore);
        assertLe(pair.extLiveSpot(), sellAfter);
        assertEq(pair.extGetAmountOut(true, PROBE_IN), pair.extGetAmountOutRaw(true, PROBE_IN));
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_spread_aWalkNeverWritesAnAnchorTheSpotPassed(uint128 lead, uint128 amountIn, bool isToken0Out)
        public
    {
        lead = uint128(bound(lead, 1e18, DISPLACE_IN));
        amountIn = uint128(bound(amountIn, PROBE_IN, DISPLACE_IN));
        _swap(lead, !isToken0Out);
        (uint256 buyBefore, uint256 sellBefore) = _band();
        _swap(amountIn, isToken0Out);
        (uint256 buyAfter, uint256 sellAfter) = _band();
        uint256 spot = pair.extLiveSpot();
        if (isToken0Out) {
            assertEq(buyAfter, buyBefore);
            assertTrue(sellAfter == sellBefore || sellAfter < spot);
        } else {
            assertEq(sellAfter, sellBefore);
            assertTrue(buyAfter == buyBefore || buyAfter > spot);
        }
    }

    function test_spread_pushTheSpotOvertakesLeavesItsAnchor() public {
        _swap(1e18, true);
        (uint256 buyBefore,) = _band();
        assertGt(buyBefore, pair.extLiveSpot());
        _swap(DISPLACE_IN, false);
        (uint256 buyAfter,) = _band();
        assertGt(pair.extLiveSpot(), buyBefore);
        assertEq(buyAfter, buyBefore);
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_spread_sameBlockRoundTripReturnsLessThanItPaid(uint128 amountIn, bool isToken0Out, bool open)
        public
    {
        amountIn = uint128(bound(amountIn, PROBE_IN / 10, DISPLACE_IN));
        if (open) _openBandFor(isToken0Out);
        assertLt(_swap(_swap(amountIn, isToken0Out), !isToken0Out), amountIn);
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_spread_sandwichNeverReturnsTheAttackerMoreThanItPaid(
        uint128 front,
        uint128 victim,
        bool isToken0Out,
        bool open
    ) public {
        front = uint128(bound(front, PROBE_IN / 10, MAX_SANDWICH_LEG));
        victim = uint128(bound(victim, PROBE_IN / 10, MAX_SANDWICH_LEG));
        if (open) _openBandFor(isToken0Out);
        uint128 got = _swap(front, isToken0Out);
        _swap(victim, isToken0Out);
        assertLt(_swap(got, !isToken0Out), front);
    }

    function test_spread_quotesAndTheQuoterAfterWalksMatchExecution() public {
        UniPoolQuoter quoter = deployQuoter(owner, address(factory));
        for (uint256 dir; dir < 2; ++dir) {
            bool isToken0Out = dir == 0;
            uint256 root = vm.snapshotState();
            _openBandFor(isToken0Out);
            _swap(PROBE_IN, isToken0Out);
            _swap(PROBE_IN, isToken0Out);
            address tokenIn = isToken0Out ? address(token1) : address(token0);
            (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, PROBE_IN);
            uint128 floor = quoter.getAmountOut(address(pair), tokenIn, PROBE_IN);
            SwapLib.SwapInfo memory info = quoter.getSwapInfo(address(pair), tokenIn);
            assertLe(floor, quoted);
            assertLe(quoted - floor, amountOutMargin(info.curve, info.isToken0Out, info.fees));
            (uint128 viaQuoter,,,) = quoter.quoteAmountOut(address(pair), tokenIn, PROBE_IN);
            assertEq(viaQuoter, quoted);
            assertEq(IUniPoolPair(address(pair)).quoteSwapPlan(isToken0Out, PROBE_IN), 0);
            (uint128 needIn, uint128 delivered) = IUniPoolPair(address(pair)).quoteAmountIn(isToken0Out, quoted);
            assertGe(delivered, quoted);
            uint256 snap = vm.snapshotState();
            assertEq(_swap(PROBE_IN, isToken0Out), quoted);
            vm.revertToState(snap);
            assertEq(_swap(needIn, isToken0Out), delivered);
            vm.revertToState(root);
        }
    }
}
