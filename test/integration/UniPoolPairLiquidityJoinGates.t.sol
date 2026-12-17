// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidityJoinGatesTest is UniPoolPairLiquidityPositionFixture {
    uint128 internal constant BID = 10_000e18 + 123_456_789;
    uint128 internal constant WALL = 100_000e18 + 31_337;
    uint128 internal constant JOIN0 = 50_000e18;
    uint128 internal constant JOIN1 = 1000e18;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _fund(address who, uint128 amount0, uint128 amount1) internal {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _placePlain(address who, int24 tick, uint128 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _expectJoinExhausted(int24 tick, uint128 amount0, uint128 amount1) internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector);
        _views().previewLiquidityDeposit(tick, amount0, amount1);
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector);
        pair.placeLiquidity(tick, amount0, amount1, 0, address(0));
    }

    function _joinAsPreviewed(int24 tick, uint128 amount0, uint128 amount1) internal {
        (uint256 previewShares, uint256 preview0, uint256 preview1) =
            _views().previewLiquidityDeposit(tick, amount0, amount1);
        vm.prank(bob);
        (uint128 shares, uint128 used0, uint128 used1) = pair.placeLiquidity(tick, amount0, amount1, 0, address(0));
        assertEq(shares, previewShares, "the join at the floor mints what its preview reports");
        assertEq(used0, preview0, "and pulls the previewed token0");
        assertEq(used1, preview1, "and the previewed token1");
        assertEq(_liveShares(bob, tick), shares, "the joiner holds the shares");
    }

    function test_placeLiquidity_oneSidedJoinUnderMinEntryFactorRevertsTickExhausted_andLandsAtIt() public {
        _setFeesZero();
        int24 tick = _spotTick() - 2;
        _deposit(alice, tick, BID, 0);
        _placePlain(maker, tick, BID);
        ExecBucket memory slot = _dead(true, tick);
        assertEq(slot.count, 1, "a plain member shares the pot's slot");
        assertGt(slot.potNorm, 0, "beside the cell's pot");
        _fund(bob, BID, 0);

        pair.pokeExecFactor(tick, true, false, ExecMath.MIN_ENTRY_FACTOR - 1);
        _expectJoinExhausted(tick, BID, 0);

        pair.pokeExecFactor(tick, true, false, ExecMath.MIN_ENTRY_FACTOR);
        _joinAsPreviewed(tick, BID, 0);
    }

    function test_placeLiquidity_twoSidedJoinChecksEachLegAgainstMinEntryFactor() public {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 20_000e18);
        _fill(false, tick, 2000e18);
        ExecBucket memory leg0 = _dead(true, tick);
        ExecBucket memory leg1 = _dead(false, tick);
        assertGt(leg0.potNorm, 0, "the cell holds a token0 pot");
        assertGt(leg1.potNorm, 0, "and a token1 pot");
        assertLt(leg0.remainingFactor, RAY, "a fill wrote the token0 pot's factor");
        assertLt(leg1.remainingFactor, RAY, "and the token1 pot's");
        _fund(bob, WALL, WALL);

        pair.pokeExecFactor(tick, true, false, ExecMath.MIN_ENTRY_FACTOR - 1);
        _expectJoinExhausted(tick, WALL, WALL);
        pair.pokeExecFactor(tick, true, false, leg0.remainingFactor);

        pair.pokeExecFactor(tick, false, false, ExecMath.MIN_ENTRY_FACTOR - 1);
        _expectJoinExhausted(tick, WALL, WALL);

        pair.pokeExecFactor(tick, true, false, ExecMath.MIN_ENTRY_FACTOR);
        pair.pokeExecFactor(tick, false, false, ExecMath.MIN_ENTRY_FACTOR);
        _joinAsPreviewed(tick, WALL, WALL);
    }

    function test_placeLiquidity_twoSidedJoinAtThePreviewedMinSharesLands_andAFillBetweenRefusesItBeforeAnyPull()
        public
    {
        _setFeesZero();
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 20_000e18);
        (uint256 previewShares, uint256 preview0, uint256 preview1) =
            _views().previewLiquidityDeposit(tick, JOIN0, JOIN1);
        assertLt(preview0, JOIN0, "token1 binds the join");
        assertGt(preview1, 0, "the join is two-sided");
        token0.mint(bob, JOIN0);
        token1.mint(bob, JOIN1);

        uint256 snap = vm.snapshotState();
        _fund(bob, 0, 0);
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        pair.placeLiquidity(tick, JOIN0, JOIN1, uint128(previewShares + 1), address(0));
        vm.prank(bob);
        (uint128 shares, uint128 used0, uint128 used1) =
            pair.placeLiquidity(tick, JOIN0, JOIN1, uint128(previewShares), address(0));
        assertEq(shares, previewShares, "minShares at the preview lands the previewed mint");
        assertEq(used0, preview0, "pulling the previewed token0");
        assertEq(used1, preview1, "and the previewed token1");
        vm.revertToState(snap);

        _fill(true, tick, 5000e18);
        (uint256 movedShares,,) = _views().previewLiquidityDeposit(tick, JOIN0, JOIN1);
        assertLt(movedShares, previewShares, "the fill moved the cell's ratio against the stale preview");
        assertEq(token0.allowance(bob, address(pair)), 0, "no allowance: a pull would revert before the check");
        vm.prank(bob);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquiditySlippage.selector);
        pair.placeLiquidity(tick, JOIN0, JOIN1, uint128(previewShares), address(0));
        assertEq(token0.balanceOf(bob), JOIN0, "the refused join pulled no token0");
        assertEq(token1.balanceOf(bob), JOIN1, "nor token1");

        _fund(bob, 0, 0);
        vm.prank(bob);
        (shares,,) = pair.placeLiquidity(tick, JOIN0, JOIN1, uint128(movedShares), address(0));
        assertEq(shares, movedShares, "a fresh preview's minShares lands");
        _ok("join");
    }
}
