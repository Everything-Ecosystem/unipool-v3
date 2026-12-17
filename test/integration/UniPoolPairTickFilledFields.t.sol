// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { FillTickParams, TickFill } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using OrderBook for IUniPoolPairCore;

contract UniPoolPairTickFilledFieldsTest is UniPoolPairFillFixture {
    address internal filler = address(0xF177);
    address internal recipient = address(0x4EC1);

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _place(bool inputIsToken0, uint128 inputAmount, int24 tick) internal {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(maker, inputAmount);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        IUniPoolPairCore(address(pair)).placeOrderTracked(inputIsToken0, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function _fundFiller(bool isToken0Out, uint128 amountIn) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(filler, amountIn);
        vm.prank(filler);
        tin.approve(address(pair), type(uint256).max);
    }

    function _tickFilledLogs(Vm.Log[] memory logs) internal view returns (Vm.Log[] memory found_) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (_isTickFilled(logs[i])) ++n;
        }
        found_ = new Vm.Log[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (_isTickFilled(logs[i])) found_[n++] = logs[i];
        }
    }

    function _isTickFilled(Vm.Log memory log) internal view returns (bool is_) {
        is_ = log.emitter == address(pair) && log.topics.length == 4
            && log.topics[0] == IUniPoolPairCore.TickFilled.selector;
    }

    function _assertTickFilled(
        Vm.Log memory log,
        int24 tick,
        bool isToken0Out,
        uint128 amountIn,
        uint128 amountOut,
        string memory which
    ) internal view {
        assertEq(address(uint160(uint256(log.topics[1]))), filler, string.concat(which, ": sender is the filler"));
        assertEq(int24(int256(uint256(log.topics[2]))), tick, string.concat(which, ": tick is the filled tick"));
        assertEq(address(uint160(uint256(log.topics[3]))), recipient, string.concat(which, ": to is the recipient"));
        (bool evIsToken0Out, uint128 evIn, uint128 evOut) = abi.decode(log.data, (bool, uint128, uint128));
        assertEq(evIsToken0Out, isToken0Out, string.concat(which, ": isToken0Out is the fill direction"));
        assertEq(evIn, amountIn, string.concat(which, ": amountIn is the gross charged"));
        assertEq(evOut, amountOut, string.concat(which, ": amountOut is the output delivered"));
    }

    function test_fillTick_token1OutToAnotherRecipient_emitsEveryTickFilledField() public {
        int24 tick = _spotTick() + 50;
        _place(false, 5000e18, tick);
        _fundFiller(false, 80_000e18);
        (uint128 quotedOut, uint128 quotedIn) = IUniPoolPair(address(pair)).quoteFillTick(false, tick, 80_000e18);
        uint256 recipientBefore = token1.balanceOf(recipient);
        uint256 fillerBefore = token0.balanceOf(filler);

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.TickFilled(filler, false, tick, quotedIn, quotedOut, recipient);
        vm.recordLogs();
        vm.prank(filler);
        (uint128 out, uint128 used) = pair.fillTick(
            FillTickParams({ isToken0Out: false, tick: tick, amountIn: 80_000e18, amountOut: 0, to: recipient })
        );

        Vm.Log[] memory filled = _tickFilledLogs(vm.getRecordedLogs());
        assertEq(filled.length, 1, "one TickFilled per fillTick");
        _assertTickFilled(filled[0], tick, false, used, out, "token1-out fill");
        assertEq(out, 5000e18, "the whole token1 wall filled");
        assertEq(token1.balanceOf(recipient) - recipientBefore, out, "the recipient, not the filler, got the output");
        assertEq(fillerBefore - token0.balanceOf(filler), used, "the filler paid the gross");
        assertEq(token1.balanceOf(filler), 0, "the filler got no output");
    }

    function test_fillTick_token0OutToAnotherRecipient_emitsTheRecipientTopic() public {
        int24 tick = _spotTick();
        _place(true, 10_000e18, tick);
        _fundFiller(true, 1000e18);

        vm.recordLogs();
        vm.prank(filler);
        (uint128 out, uint128 used) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: 1000e18, amountOut: 0, to: recipient })
        );

        Vm.Log[] memory filled = _tickFilledLogs(vm.getRecordedLogs());
        assertEq(filled.length, 1, "one TickFilled per fillTick");
        _assertTickFilled(filled[0], tick, true, used, out, "token0-out fill");
        assertEq(token0.balanceOf(recipient), out, "the recipient got the output");
    }

    function test_fillTicks_token1OutBatch_emitsOneTickFilledPerFillWithTheRecipient() public {
        int24 near = _spotTick() + 20;
        int24 far = _spotTick() + 60;
        _place(false, 3000e18, near);
        _place(false, 2000e18, far);
        _fundFiller(false, 200_000e18);
        TickFill[] memory fills = new TickFill[](2);
        fills[0] = TickFill({ tick: near, amountOut: 0 });
        fills[1] = TickFill({ tick: far, amountOut: 0 });
        uint256 fillerBefore = token0.balanceOf(filler);

        vm.recordLogs();
        vm.prank(filler);
        (uint256 out, uint128 used) = pair.fillTicks(false, 200_000e18, fills, recipient);

        Vm.Log[] memory filled = _tickFilledLogs(vm.getRecordedLogs());
        assertEq(filled.length, 2, "one TickFilled per fill of the batch");
        (, uint128 inNear, uint128 outNear) = abi.decode(filled[0].data, (bool, uint128, uint128));
        (, uint128 inFar, uint128 outFar) = abi.decode(filled[1].data, (bool, uint128, uint128));
        _assertTickFilled(filled[0], near, false, inNear, 3000e18, "first fill");
        _assertTickFilled(filled[1], far, false, inFar, 2000e18, "second fill");
        assertEq(uint256(outNear) + outFar, out, "the fills' outputs sum to the batch output");
        assertEq(uint256(inNear) + inFar, used, "the fills' gross inputs sum to the batch input");
        assertEq(token1.balanceOf(recipient), out, "the recipient got every fill's output");
        assertEq(fillerBefore - token0.balanceOf(filler), used, "the filler paid every fill's gross");
    }
}
