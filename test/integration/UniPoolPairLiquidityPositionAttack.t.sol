// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidityPositionAttackTest is UniPoolPairLiquidityPositionFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant WALL = 100_000e18 + 31_337;
    address internal attacker = address(0xBAD);

    function setUp() public override {
        super.setUp();
        holders.push(attacker);
    }

    function _valueAt(int24 tick, uint256 amount0, uint256 amount1) internal pure returns (uint256 value_) {
        value_ = amount0 + amount1.fullMulDiv(TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e18);
    }

    function _skim(bool isToken0) internal returns (uint256 skimmed_) {
        skimmed_ = factory.skimSurplus(IUniPoolPair(address(pair)), isToken0, address(0x5C1A), type(uint256).max);
    }

    function _twoSided(int24 tick) internal {
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 20_000e18 + 3);
        (uint256 x0, uint256 x1) = _legs(tick);
        assertGt(x0 * x1, 0, "the cell holds both tokens");
    }

    function test_attack_singleTokenIntoATwoSidedCell_isRefused_evenFlashSized() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        token0.mint(attacker, 10_000_000e18);
        vm.startPrank(attacker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeLiquidity(tick, 10_000_000e18, 0, 0, address(0));
        vm.stopPrank();
    }

    function test_attack_proportionalJoinThenRedeem_isNeverASwap() public {
        int24 tick = _spotTick();
        _twoSided(tick);
        (uint256 alice0, uint256 alice1) = _views().previewLiquidityClose(alice, tick, 1e18);
        uint256 before0 = token0.balanceOf(attacker);
        uint256 before1 = token1.balanceOf(attacker);
        {
            (, uint128 used0, uint128 used1) = _deposit(attacker, tick, 5_000_000e18, 5_000_000e18);
            (uint256 paid0, uint256 paid1) = _close(attacker, tick, 1e18);
            assertLe(paid0, used0, "the round trip returns no more token0 than it put in");
            assertLe(paid1, used1, "the round trip returns no more token1 than it put in");
        }
        assertLe(token0.balanceOf(attacker), before0 + 5_000_000e18, "no token0 gained");
        assertLe(token1.balanceOf(attacker), before1 + 5_000_000e18, "no token1 gained");
        (uint256 after0, uint256 after1) = _views().previewLiquidityClose(alice, tick, 1e18);
        assertGe(after0, alice0, "the incumbent kept its token0");
        assertGe(after1, alice1, "the incumbent kept its token1");
    }

    function test_attack_jitAroundAFill_earnsOnlyItsCapitalShareOfTheFee() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        uint256 snap = vm.snapshotState();
        _fill(true, tick, 20_000e18);
        uint256 soloGain;
        {
            (uint256 solo0, uint256 solo1) = _views().previewLiquidityClose(alice, tick, 1e18);
            soloGain = _valueAt(tick, solo0, solo1) - WALL;
        }
        vm.revertToState(snap);

        (, uint128 used0,) = _deposit(attacker, tick, WALL, 0);
        _fill(true, tick, 20_000e18);
        uint256 attackerGain;
        {
            (uint256 paid0, uint256 paid1) = _close(attacker, tick, 1e18);
            attackerGain = _valueAt(tick, paid0, paid1) - used0;
        }
        (uint256 alice0, uint256 alice1) = _views().previewLiquidityClose(alice, tick, 1e18);
        uint256 aliceGain = _valueAt(tick, alice0, alice1) - WALL;
        assertLe(attackerGain, aliceGain + 4, "the joiner earns no more than an equal incumbent");
        assertLe(attackerGain + aliceGain, soloGain + 4, "the two share the same fee pool the incumbent had alone");
    }

    function test_attack_firstShareInflation_isDust() public {
        int24 tick = _spotTick();
        (uint128 min0,) = _views().getMinTokenAmounts();
        (uint128 minted,,) = _deposit(attacker, tick, min0 * 3, 0);
        assertEq(minted, min0 * 3, "the genesis mints one share per credited raw unit");
        for (uint256 i; i < 5; i++) {
            _fill(true, tick, uint128(uint256(min0) / 20));
        }
        (uint128 victimShares, uint128 used0, uint128 used1) = _deposit(alice, tick, WALL, WALL);
        assertGt(victimShares, 0, "the victim mints");
        (uint256 paid0, uint256 paid1) = _close(alice, tick, 1e18);
        uint256 spent = _valueAt(tick, used0, used1);
        uint256 lost = spent - FixedPointMathLib.min(spent, _valueAt(tick, paid0, paid1));
        assertLe(lost, 4, "an inflated first share costs the victim raw-unit dust at most");
    }

    function test_attack_roundingOnTheSupply_repeatedDustRoundTripsNeverExtract() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 3333e18 + 1);
        (uint128 min0,) = _views().getMinTokenAmounts();
        uint256 spent;
        uint256 got;
        (uint256 alice0, uint256 alice1) = _views().previewLiquidityClose(alice, tick, 1e18);
        for (uint256 i; i < 12; i++) {
            (, uint128 used0, uint128 used1) =
                _deposit(attacker, tick, uint128(min0 + i * 7919), uint128(min0 + i * 104_729));
            spent += _valueAt(tick, used0, used1);
            (uint256 paid0, uint256 paid1) = _close(attacker, tick, 1e18);
            got += _valueAt(tick, paid0, paid1);
        }
        assertLe(got, spent, "dust round trips never extract value");
        (uint256 after0, uint256 after1) = _views().previewLiquidityClose(alice, tick, 1e18);
        assertGe(after0, alice0, "the incumbent's token0 never shrinks under the attack");
        assertGe(after1, alice1, "the incumbent's token1 never shrinks under the attack");
    }

    function test_attack_roundingOnTheValue_aFlooredLegNeverUnderpricesAJoin() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, WALL, 0);
        _fill(true, tick, 7e18 + 3);
        (uint256 x0, uint256 x1) = _legs(tick);
        uint256 supply = _cell(tick).totalShares;
        (uint128 shares, uint128 used0, uint128 used1) = _deposit(attacker, tick, 1e18 + 1, 1e18 + 1);
        (uint256 y0, uint256 y1) = _legs(tick);
        assertLe(uint256(shares) * x0, (y0 - x0) * supply, "the token0 leg prices the join at or above its value");
        assertLe(uint256(shares) * x1, (y1 - x1) * supply, "the token1 leg prices the join at or above its value");
        assertLe(y0 - x0, used0, "the token0 leg never grows past the pull");
        assertLe(y1 - x1, used1, "the token1 leg never grows past the pull");
    }

    function test_skim_afterAFullLiquidityWindDown_collectsOnlyOwnerlessDust() public {
        int24 tick = _spotTick();
        uint256 orderId = _views().getNextOrderId();
        token0.mint(bob, 30_000e18 + 7);
        vm.startPrank(bob);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, 30_000e18 + 7, false, address(0));
        vm.stopPrank();
        _deposit(alice, tick, WALL, 0);
        _deposit(carol, tick, 7777e18 + 13, 0);
        _fill(true, tick, 20_000e18 + 11);
        _swapDir(false, 200_000e18);
        _fill(true, tick, 9000e18 + 5);
        _close(alice, tick, 1e18);
        _close(carol, tick, 1e18);
        vm.prank(bob);
        pair.cancelOrder(orderId, 0, false, address(0));
        _ok("wind-down");
        assertEq(_cell(tick).totalShares, 0, "every position closed");
        (int256 ownerless0, uint256 sweepable0) = _views().getRoundingSurplus(true);
        (int256 ownerless1, uint256 sweepable1) = _views().getRoundingSurplus(false);
        assertGe(ownerless0, 0, "token0 never short");
        assertGe(ownerless1, 0, "token1 never short");
        _skim(true);
        _skim(false);
        _ok("swept");
        (int256 left0,) = _views().getRoundingSurplus(true);
        (int256 left1,) = _views().getRoundingSurplus(false);
        assertEq(uint256(ownerless0) - uint256(left0), sweepable0, "the sweep took exactly the token0 sweepable");
        assertEq(uint256(ownerless1) - uint256(left1), sweepable1, "the sweep took exactly the token1 sweepable");
    }
}

