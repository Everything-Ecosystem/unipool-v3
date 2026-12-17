// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { ExecBucket, FillTickParams, FlipCell, OrderFilledData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairFlipTrancheEdgesTest is UniPoolPairLiquidityPositionFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant BID = 10_000e18 + 123_456_789;
    uint128 internal constant DUST_FILL = 1e6;
    uint128 internal constant FLIP = 1000e18;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _placeOrder(address who, bool inputIsToken0, int24 tick, uint128 amount) internal returns (uint256 id_) {
        (inputIsToken0 ? token0 : token1).mint(who, amount);
        vm.startPrank(who);
        (inputIsToken0 ? token0 : token1).approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(inputIsToken0, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _scan(Vm.Log[] memory logs) internal pure returns (uint256 flips_, uint256 reserved_) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) flips_++;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory data = abi.decode(logs[i].data, (OrderFilledData));
            if (data.inputIsToken0 && !data.isLent) reserved_ += data.makerOutput + data.makerFee;
        }
    }

    function _same(ExecBucket memory a, ExecBucket memory b) internal pure returns (bool same_) {
        same_ = keccak256(abi.encode(a)) == keccak256(abi.encode(b));
    }

    function test_fillTick_aPotTrancheFlooringToZeroBooksNothing_reservesOnlyKept_andTheFillLands() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (uint128 min0,) = _views().getMinTokenAmounts();
        _deposit(alice, tick, min0, 0);
        _placeOrder(maker, true, tick, uint128(uint256(min0) * 1e6));
        ExecBucket memory source = _dead(true, tick);
        assertEq(source.potNorm, min0, "the minimum pot rests");
        assertEq(source.orderFixedNorm, uint256(min0) * (1e6 + 1), "beside a plain member 1e6 times larger");
        FlipCell memory cellBefore = _cell(tick);
        ExecBucket memory destBefore = _dead(false, tick);
        uint256 claimsBefore = pair.ledger1().fillClaimsOwed;
        uint128 custodyBefore = pair.ledger1().orderBalance;

        vm.recordLogs();
        uint128 out = _fill(true, tick, DUST_FILL);
        (uint256 flips, uint256 reserved) = _scan(vm.getRecordedLogs());

        assertGt(out, 0, "the fill lands");
        assertGt(reserved, 0, "the makers' output is reserved");
        assertEq(reserved.fullMulDiv(source.potNorm, source.orderFixedNorm), 0, "the pot's tranche floors to zero");
        assertEq(flips, 0, "no OrderFlipped");
        uint256 kept = reserved.fullMulDiv(source.orderFixedNorm - source.potNorm, source.orderFixedNorm);
        assertEq(pair.ledger1().fillClaimsOwed - claimsBefore, kept, "only kept is reserved");
        assertEq(_dead(true, tick).outputOwed - source.outputOwed, kept, "into the plain members' pot");
        assertEq(_dead(true, tick).potNorm, source.potNorm, "the pot keeps its norm");
        assertEq(pair.ledger1().orderBalance, custodyBefore, "no custody reaches the token1 side");
        assertTrue(_same(_dead(false, tick), destBefore), "the destination bucket is untouched");
        FlipCell memory cellAfter = _cell(tick);
        assertEq(cellAfter.totalShares, cellBefore.totalShares, "the cell keeps its supply");
        assertEq(cellAfter.idle0, cellBefore.idle0, "its token0 idle");
        assertEq(cellAfter.idle1, cellBefore.idle1, "its token1 idle");
        assertEq(cellAfter.generation, cellBefore.generation, "and its generation");
    }

    function test_fillTick_aFlipPastTheUint128DestinationOrderBalanceRevertsTheWholeFill() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, BID, 0);
        uint128 headroom = FLIP - 1;
        uint128 filler = type(uint128).max - pair.ledger1().orderBalance - headroom;
        uint256 id = _placeOrder(carol, false, _spotTick() + 2, filler);
        assertEq(pair.ledger1().orderBalance, type(uint128).max - headroom, "token1 custody sits one flip short");
        token1.mint(taker, FLIP);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: FLIP, amountOut: 0, to: taker }));
        vm.stopPrank();
        assertEq(token1.balanceOf(taker), FLIP, "the refused fill pulled nothing");

        vm.prank(carol);
        pair.cancelOrder(id, 0, false, address(0));
        vm.recordLogs();
        _fill(true, tick, FLIP);
        (uint256 flips,) = _scan(vm.getRecordedLogs());
        assertEq(flips, 1, "with room under uint128 the same fill flips");
        assertEq(_dead(false, tick).potNorm, FLIP, "its whole output re-rests as the token1 pot");
    }
}
