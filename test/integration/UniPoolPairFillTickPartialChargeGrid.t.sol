// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { FillTickParams, OrderFilledData, SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairFillTickPartialChargeGridTest is UniPoolPairFillFixture {
    uint24 internal constant MID_FEE = 42_500;
    uint24 internal constant OUT_FEE = 200_000;
    uint24 internal constant PROTOCOL_FEE = 7500;
    uint64 internal constant FEE_GAMMA = 1e15;
    uint16 internal constant PENALTY = 2500;

    struct Point {
        uint128 quotedOut;
        uint128 quotedUsed;
        uint128 out;
        uint128 used;
        uint256 netUsed;
        uint24 swapRate;
    }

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
        Ledger memory before = pair.ledger1();
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        (out_, used_) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        netUsed_ = _netUsed(used_, before);
    }

    function _netUsed(uint256 used, Ledger memory before) internal returns (uint256 net_) {
        (uint256 makerOutput, uint256 makerFee) = this.makerLegs(vm.getRecordedLogs());
        Ledger memory afterFill = pair.ledger1();
        net_ = used - (afterFill.protocolFeesAccumulated - before.protocolFeesAccumulated)
            - (afterFill.pricingReserve - before.pricingReserve) - makerFee;
        assertLe(makerOutput, net_, "the makers are paid at most the net the wall consumed");
    }

    function makerLegs(Vm.Log[] calldata logs) external pure returns (uint256 makerOutput_, uint256 makerFee_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            makerOutput_ += d.makerOutput;
            makerFee_ += d.makerFee;
        }
    }

    function _swapRateOnThisState(uint128 amountIn) internal returns (uint24 rate_) {
        uint256 snap = vm.snapshotState();
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.Swap.selector) continue;
            rate_ = abi.decode(logs[i].data, (SwapFlowData)).totalSwapFeePips;
        }
        vm.revertToState(snap);
    }

    function _runPoint(uint128 wall, uint128 offer) internal returns (Point memory pt_) {
        uint256 snap = vm.snapshotState();
        int24 tick = _spotTick();
        _placeWall(tick, wall);
        (pt_.quotedOut, pt_.quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, offer);
        assertGt(pt_.quotedUsed, 0, "the quote charges the fill");
        pt_.swapRate = _swapRateOnThisState(pt_.quotedUsed);
        assertGe(pt_.swapRate, MID_FEE + PROTOCOL_FEE, "a swap of the charged gross pays at least the mid rate");

        (pt_.out, pt_.used, pt_.netUsed) = _fill(tick, offer);
        assertEq(pt_.out, pt_.quotedOut, "quote/exec output parity");
        assertEq(pt_.used, pt_.quotedUsed, "quote/exec charge parity");
        assertEq(pt_.out, wall, "the whole wall fills");
        assertLt(pt_.used, offer, "the fill is partial: the offer is only partly charged");
        vm.revertToState(snap);
    }

    function _assertNeverCheaperThanASwap(Point memory pt) internal pure {
        uint256 fee = pt.used - pt.netUsed;
        assertGe(
            fee,
            pt.used - uint256(pt.used) * (PIPS - pt.swapRate) / PIPS,
            "the fill is cheaper than a swap of the same gross"
        );
        uint256 ceiling = uint256(OUT_FEE) + PROTOCOL_FEE;
        assertLe(
            fee,
            (pt.netUsed * ceiling + (PIPS - ceiling) - 1) / (PIPS - ceiling),
            "the charge exceeds the rate's ceiling"
        );
    }

    function test_fillTick_aPartialFillIsNeverCheaperThanASwapOfTheSameGross_grid() public {
        uint128[4] memory walls = [uint128(1000e18), 24_323e18, 120_000e18, 200_000e18];
        uint128[3] memory offers = [uint128(300_000e18), 550_000e18, 800_000e18];
        for (uint256 w; w < walls.length; ++w) {
            for (uint256 o; o < offers.length; ++o) {
                _assertNeverCheaperThanASwap(_runPoint(walls[w], offers[o]));
            }
        }
    }

    function test_fillTick_aSmallPartialFillIsNeverCheaperThanASwapOfTheSameGross() public {
        uint128[3] memory walls = [uint128(1000e18), 2500e18, 7000e18];
        for (uint256 w; w < walls.length; ++w) {
            _assertNeverCheaperThanASwap(_runPoint(walls[w], 20_000e18));
        }
    }
}
