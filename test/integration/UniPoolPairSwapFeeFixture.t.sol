// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { FeeParams, OrderFilledData, SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

struct SwapCapture {
    SwapFlowData flow;
    address sender;
    address to;
    uint256 swaps;
    uint256 fills;
    uint256 filledInput;
    uint256 makerOutput;
    uint256 makerFee;
}

abstract contract UniPoolPairSwapFeeFixture is UniPoolPairFillFixture {
    address internal recipient = address(0xBEEF);

    function _pairList() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = IUniPoolPair(address(pair));
    }

    function _placeWall(bool inputIsToken0, uint128 amount, int24 tick, bool lent) internal returns (uint256 id_) {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, amount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(inputIsToken0, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _swapCaptured(bool isToken0Out, uint128 amountIn, address to) internal returns (SwapCapture memory c_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: to, callBackData: "" }));
        vm.stopPrank();
        c_ = _decodeSwap(vm.getRecordedLogs(), address(pair));
    }

    function _decodeSwap(Vm.Log[] memory logs, address emitter) internal pure returns (SwapCapture memory c_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                c_.flow = abi.decode(logs[i].data, (SwapFlowData));
                c_.sender = address(uint160(uint256(logs[i].topics[1])));
                c_.to = address(uint160(uint256(logs[i].topics[2])));
                ++c_.swaps;
            } else if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory o = abi.decode(logs[i].data, (OrderFilledData));
                c_.filledInput += o.filledInput;
                c_.makerOutput += o.makerOutput;
                c_.makerFee += o.makerFee;
                ++c_.fills;
            }
        }
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _reserveValueRay(Ledger memory l) internal pure returns (uint256 value_) {
        value_ = uint256(l.reserveShares) * l.supplyIndex + uint256(l.reserveDust) * RAY + l.reserveDustFraction;
    }

    function _assertReserveLedgerUnchanged(Ledger memory before, Ledger memory afterSwap, string memory side)
        internal
        pure
    {
        assertEq(afterSwap.pricingReserve, before.pricingReserve, string.concat(side, ": pricingReserve unchanged"));
        assertEq(afterSwap.reserveShares, before.reserveShares, string.concat(side, ": reserveShares unchanged"));
        assertEq(afterSwap.reserveDust, before.reserveDust, string.concat(side, ": reserveDust unchanged"));
        assertEq(
            afterSwap.reserveDustFraction,
            before.reserveDustFraction,
            string.concat(side, ": reserveDustFraction unchanged")
        );
        assertEq(afterSwap.supplyIndex, before.supplyIndex, string.concat(side, ": supplyIndex unchanged"));
    }

    function _assertExactFeeSplit(SwapCapture memory c, uint256 totalPips, string memory what) internal view {
        (, uint24 protocolPips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 amountIn = c.flow.amountIn;
        uint256 net = amountIn * (PIPS - totalPips) / PIPS;
        assertEq(c.flow.totalSwapFeePips, totalPips, string.concat(what, ": the once-resolved rate is emitted"));
        assertEq(
            c.flow.protocolFee,
            amountIn * protocolPips / PIPS,
            string.concat(what, ": protocol fee floored on the gross")
        );
        assertEq(c.flow.makerFee, c.makerFee, string.concat(what, ": maker fee is the sum of the fills' fees"));
        assertEq(
            uint256(c.flow.lpFee),
            amountIn - c.flow.protocolFee - net - c.makerFee,
            string.concat(what, ": lpFee is the leftover after protocol fee, net budget and maker fee")
        );
    }

    function _assertPureHarvest(SwapCapture memory c, string memory what) internal pure {
        assertEq(c.swaps, 1, string.concat(what, ": one Swap"));
        assertEq(c.fills, 1, string.concat(what, ": the stale wall is harvested"));
        assertEq(c.flow.residualNetIn, 0, string.concat(what, ": no net input reaches the curve"));
        assertEq(c.flow.residualOut, 0, string.concat(what, ": no output leaves the curve"));
        assertGt(c.flow.amountOut, 0, string.concat(what, ": the taker is paid"));
        assertEq(c.flow.wallOut, c.flow.amountOut, string.concat(what, ": the whole output is the wall's"));
        assertEq(c.flow.wallOut, c.filledInput, string.concat(what, ": wallOut is the filled maker input"));
    }

    function _liveCurve() internal view returns (CryptoSwapMath.CurveState memory curve_) {
        (uint128 r0, uint128 r1,) = IUniPoolPair(address(pair)).getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        curve_ = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _preStateRate(bool isToken0Out, uint128 amountIn) internal view returns (uint24 rate_) {
        (,, FeeParams memory fees) = IUniPoolPair(address(pair)).getReservesAndFees();
        rate_ = FeesLib._totalSwapFeePips(_liveCurve(), isToken0Out ? 1 : 0, amountIn, fees);
    }

    function _strandStaleWall(bool isToken0Out, bool lent) internal returns (int24 tick_) {
        tick_ = isToken0Out ? _spotTick() : _spotTick() + 1;
        _placeWall(isToken0Out, isToken0Out ? 1_500_000e18 : 600_000e18, tick_, lent);
        SwapCapture memory c = _swapCaptured(isToken0Out, isToken0Out ? 500_000e18 : 400_000e18, taker);
        assertEq(c.fills, 1, "the pinning swap fills the wall in part");
        assertGt(c.flow.residualNetIn, 0, "the pinning swap walks the curve to the wall first");
        uint256 b = TickMath._calcPriceAtTick(tick_, tickGrid);
        if (isToken0Out) assertLt(pair.spotWad(), b, "the retained LP fee pushed the spot below the wall");
        else assertGt(pair.spotWad(), b, "the retained LP fee pushed the spot above the wall");
    }
}
