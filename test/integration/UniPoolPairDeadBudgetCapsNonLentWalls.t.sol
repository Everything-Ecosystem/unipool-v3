// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { ExecBucket, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;

contract UniPoolPairDeadBudgetCapsNonLentWallsTest is UniPoolPairFillFixture {
    uint128 internal constant FIRST = 20_000e18;
    uint128 internal constant SECOND = 20_000e18;
    uint128 internal constant SWAP_IN = 50_000e18;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _place(uint128 inputAmount, int24 tick) internal {
        token0.mint(maker, inputAmount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        IUniPoolPairCore(address(pair)).placeOrderTracked(true, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function _swap(uint128 amountIn, uint16 maxFillTicks) internal returns (uint256 out_) {
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }),
            maxFillTicks
        );
        vm.stopPrank();
        out_ = token0.balanceOf(taker) - before;
    }

    function _twoStaleWalls() internal returns (int24 firstTick_, int24 secondTick_) {
        int24 st = _spotTick();
        firstTick_ = st - 3;
        secondTick_ = st - 6;
        _place(FIRST, firstTick_);
        _place(SECOND, secondTick_);
        _swap(200_000e18, 0);
        assertLt(pair.spotWad(), TickMath._calcPriceAtTick(secondTick_, tickGrid), "both walls are stale");
    }

    function _mockDeadBudget(uint256 deadBudget) internal {
        Ledger memory l = pair.ledger0();
        assertEq(l.lentOrderTotal, 0, "every wall is non-lent");
        assertEq(l.totalBorrowed, 0, "no debt on the side");
        uint256 claims = uint256(l.pricingReserve) + l.orderBalance + l.collateralBalance + l.supplyBalance
            + l.fillClaimsOwed + l.protocolFeesAccumulated;
        assertGe(token0.balanceOf(address(pair)), claims, "the true balance backs every claim");
        uint256 backing = claims - l.orderBalance + deadBudget;
        vm.mockCall(address(token0), abi.encodeCall(IERC20.balanceOf, (address(pair))), abi.encode(backing));
    }

    function _restingFactor(int24 tick) internal view returns (uint256 factor_) {
        ExecBucket memory bucket = pair.getExecBucketDead0AtVersion(tick, 0);
        assertGt(bucket.count, 0, "the wall still rests");
        factor_ = bucket.remainingFactor;
    }

    function test_swap_deadBudgetUnderTheFirstWall_fillsItInPartAndLeavesTheSecondWhole() public {
        (int24 firstTick, int24 secondTick) = _twoStaleWalls();
        uint256 firstFactor = _restingFactor(firstTick);
        uint256 secondFactor = _restingFactor(secondTick);
        _mockDeadBudget(FIRST / 2);

        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, SWAP_IN);
        uint256 escrowBefore = pair.ledger0().orderBalance;
        uint256 out = _swap(SWAP_IN, PairConstants.HARD_MAX_FILL_TICKS);

        assertEq(out, quoted, "the swap delivers its quote under the dead budget");
        uint256 delivered = escrowBefore - pair.ledger0().orderBalance;
        assertLe(delivered, FIRST / 2, "the walls never deliver past the dead budget");
        assertApproxEqAbs(delivered, FIRST / 2, 1, "the first wall fills to the dead budget");
        assertLt(_restingFactor(firstTick), firstFactor, "the first wall filled in part");
        assertEq(_restingFactor(secondTick), secondFactor, "the second wall filled nothing");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(firstTick, true), 0, "the first wall still rests");
    }

    function test_swap_deadBudgetPastTheFirstWall_fillsItWholeAndTheSecondWithWhatIsLeft() public {
        (int24 firstTick, int24 secondTick) = _twoStaleWalls();
        uint256 secondFactor = _restingFactor(secondTick);
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(firstTick, true), 0, "the first wall rests");
        _mockDeadBudget(FIRST + SECOND / 2);

        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, SWAP_IN);
        uint256 escrowBefore = pair.ledger0().orderBalance;
        uint256 out = _swap(SWAP_IN, PairConstants.HARD_MAX_FILL_TICKS);

        assertEq(out, quoted, "the swap delivers its quote under the dead budget");
        uint256 delivered = escrowBefore - pair.ledger0().orderBalance;
        assertLe(delivered, FIRST + SECOND / 2, "the walls never deliver past the dead budget");
        assertApproxEqAbs(delivered, FIRST + SECOND / 2, 1, "the second wall takes what the first left");
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersionDead(firstTick, true), 1, "the first wall is consumed whole"
        );
        uint256 secondAfter = _restingFactor(secondTick);
        assertLt(secondAfter, secondFactor, "the second wall filled in part");
    }
}
