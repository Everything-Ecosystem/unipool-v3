// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { FillTickParams, OrderFilledData, SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairFillTickDynamicFeeChargeTest is UniPoolPairFillFixture {
    uint24 internal constant MID_FEE = 42_500;
    uint24 internal constant OUT_FEE = 200_000;
    uint24 internal constant PROTOCOL_FEE = 7500;
    uint64 internal constant FEE_GAMMA = 1e15;
    uint16 internal constant PENALTY = 2500;
    uint128 internal constant WALL = 24_323e18;
    uint128 internal constant OFFER = 500_000e18;

    function setUp() public virtual override {
        super.setUp();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setLiquidationPenaltyBps(PENALTY, pairs);
        factory.setFees(MID_FEE, PROTOCOL_FEE, 0, 0, 0, 0, 0, pairs);
        factory.setDynamicFee(OUT_FEE, FEE_GAMMA, pairs);
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _placeWall(int24 tick, uint128 amount) internal {
        token0.mint(maker, amount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _fill(int24 tick, uint128 amountIn) internal returns (uint128 out_, uint128 used_, uint256 netUsed_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        (out_, used_) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            netUsed_ += d.makerOutput;
        }
    }

    function test_fillTick_worseningPartialFill_isChargedItsCoveringRateNotTheBandMax() public {
        int24 tick = _spotTick();
        _placeWall(tick, WALL);
        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, OFFER);

        (uint128 out, uint128 used, uint256 netUsed) = _fill(tick, OFFER);

        assertEq(out, WALL, "the whole wall fills");
        assertLt(used, OFFER, "the fill is partial: the offer is only partly charged");
        assertGt(netUsed, 0, "the wall consumed a net amount");
        assertEq(out, quotedOut, "quote/exec output parity");
        assertEq(used, quotedUsed, "quote/exec charge parity");
        uint256 worstCaseFee = netUsed * (OUT_FEE + PROTOCOL_FEE) / (PIPS - OUT_FEE - PROTOCOL_FEE);
        uint256 fee = used - netUsed;
        assertLt(fee, worstCaseFee * 9 / 10, "the charge is the band's worst case");
        assertGt(fee, netUsed * (MID_FEE + PROTOCOL_FEE) / PIPS, "the charge sits below the mid-fee floor");
    }

    function _swapRatePipsOnThisState(uint128 amountIn) internal returns (uint24 rate_) {
        uint256 snap = vm.snapshotState();
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.Swap.selector) continue;
                rate_ = abi.decode(logs[i].data, (SwapFlowData)).totalSwapFeePips;
            }
        } catch {
            rate_ = 0;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_fillTick_quoteMatchesExecAndNeverUndercutsASwapOfTheSameGross(uint128 wallSeed, uint128 offerSeed)
        public
    {
        uint128 wall = uint128(bound(uint256(wallSeed), 1000e18, 200_000e18));
        uint128 offer = uint128(bound(uint256(offerSeed), 1000e18, 800_000e18));
        int24 tick = _spotTick();
        _placeWall(tick, wall);
        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, offer);
        vm.assume(quotedOut > 0 && quotedUsed > 0);
        uint24 swapRate = _swapRatePipsOnThisState(quotedUsed);
        vm.assume(swapRate > 0);

        (uint128 out, uint128 used, uint256 netUsed) = _fill(tick, offer);

        assertEq(out, quotedOut, "quote/exec output parity");
        assertEq(used, quotedUsed, "quote/exec charge parity");
        assertLe(used, offer, "the charge exceeds the offer");
        uint256 fee = used - netUsed;
        assertGe(fee + 1, uint256(used) * swapRate / PIPS, "the fill is cheaper than a swap of the same gross");
        uint256 bound = uint256(OUT_FEE) + PROTOCOL_FEE;
        assertLe(
            fee, (netUsed * bound + (PIPS - bound) - 1) / (PIPS - bound) + 1, "the charge exceeds the rate's ceiling"
        );
    }
}
