// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FillTickParams, FlipCell } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";

contract UniPoolPairCellShareSupplyInflationTest is UniPoolPairActorRoundingFixture {
    uint256 internal constant MAX_ROUNDS = 16;
    uint128 internal constant MAX_FILL_IN = 32;
    uint128 internal constant BUDGET1 = 1e4;
    uint128 internal constant JOIN1 = 1e8;

    address internal holder = address(0xA77AC);
    address internal depositor = address(0x71C71);
    int24 internal tick;
    uint128 internal min0;
    uint128 internal unit0;
    uint128 internal budget0;
    uint256 internal rounds;
    uint256 internal calls;

    function setUp() public override {
        super.setUp();
        _deploy(_pairConfig());
        tick = _spotTick();
        min0 = _minOrder(true);
        unit0 = uint128(10 ** token0.decimals());
        budget0 = 40 * min0;
        token0.mint(holder, budget0);
        token1.mint(holder, BUDGET1);
        token0.mint(depositor, type(uint128).max);
        token1.mint(depositor, type(uint128).max);
        _approve(holder);
        _approve(depositor);
    }

    function _pairConfig() internal pure virtual returns (Config memory c_) {
        c_ = Config({ dec0: 6, dec1: 8, genesis0: 8_000_000e6, genesis1: 100e8 });
    }

    function _expectedRounds() internal pure virtual returns (uint256 rounds_) {
        rounds_ = 8;
    }

    function _approve(address who) internal {
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _open() internal {
        vm.prank(holder);
        ipair.placeLiquidity(tick, min0, 0, 0, address(0));
        ++calls;
    }

    function _closeToOneRawUnit() internal {
        vm.prank(holder);
        ipair.closeLiquidity(tick, WAD - WAD / min0, address(0));
        ++calls;
    }

    function _smallestFill() internal {
        for (uint128 amountIn = 1; amountIn <= MAX_FILL_IN; ++amountIn) {
            vm.prank(holder);
            try ipair.fillTick(
                FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: holder })
            ) {
                ++calls;
                return;
            } catch { }
        }
        revert("no fill landed");
    }

    function _round() internal {
        vm.prank(holder);
        ipair.placeOrder(true, tick, min0, false, address(0));
        ++calls;
        _open();
        uint256 supply = ipair.getFlipCell(tick).totalShares;
        _smallestFill();
        _smallestFill();
        FlipCell memory cell = ipair.getFlipCell(tick);
        assertEq(cell.totalShares, supply, "the fills leave the supply");
        assertEq(cell.idle0, 1, "one raw unit of idle");
        assertEq(cell.idle1, 0, "no tranche reached the cell");
        (uint256 value0, uint256 value1) = ipair.previewLiquidityClose(holder, tick, WAD);
        assertEq(value0, 1, "the whole cell is worth one raw unit");
        assertEq(value1, 0, "the cell stays one-sided");
        ++rounds;
    }

    function _refusesTheMinimum() internal view returns (bool refused_) {
        try ipair.previewLiquidityDeposit(tick, min0, 0) { }
        catch (bytes memory reason) {
            refused_ = bytes4(reason) == IUniPoolPairCore.UniPoolPairInvalidAmount.selector;
        }
    }

    function _inflate() internal {
        _open();
        _closeToOneRawUnit();
        FlipCell memory cell = ipair.getFlipCell(tick);
        assertEq(cell.idle0, 1, "one raw unit of idle");
        assertEq(cell.totalShares, _precision(true), "one raw unit of shares at the empty-cell density");
        while (!_refusesTheMinimum() && rounds < MAX_ROUNDS) {
            _round();
        }
    }

    function _expectRefused(uint128 amount0, uint128 amount1, bytes4 reason) internal {
        vm.expectRevert(reason);
        vm.prank(depositor);
        ipair.placeLiquidity(tick, amount0, amount1, 0, address(0));
    }

    function test_placeLiquidity_aHolderAloneRaisesTheSupplyUntilNoDepositFits() public {
        uint64 generation = ipair.getFlipCell(tick).generation;
        _inflate();
        FlipCell memory cell = ipair.getFlipCell(tick);
        assertEq(rounds, _expectedRounds(), "rounds");
        assertEq(calls, 2 + 4 * rounds, "the holder's calls");
        assertEq(cell.generation, generation, "the generation never reset");
        assertEq(cell.idle0, 1, "one raw unit of idle");
        assertEq(budget0 - token0.balanceOf(holder), 1, "the holder is out one raw unit of the cell's token");
        assertLe(BUDGET1 - token1.balanceOf(holder), 6 * rounds, "and six raw units of the other a round at most");

        bytes4 overflow = IUniPoolPairCore.UniPoolPairInvalidAmount.selector;
        _expectRefused(min0, 0, overflow);
        _expectRefused(unit0, 0, overflow);
        _expectRefused(1_000_000 * unit0, 0, overflow);
        _expectRefused(type(uint128).max, 0, overflow);
        _expectRefused(1_000_000 * unit0, JOIN1, overflow);
        _expectRefused(0, JOIN1, IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);

        vm.prank(depositor);
        ipair.placeOrder(true, tick, min0, false, address(0));
        vm.prank(depositor);
        (uint128 shares,,) = ipair.placeLiquidity(tick - 1, 1000 * unit0, 0, 0, address(0));
        assertEq(shares, 1000 * unit0 * _precision(true), "the next tick down takes the deposit");
        _assertNotShort();
    }

    function test_closeLiquidity_onlyTheHolderReopensTheTick() public {
        _inflate();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        _expectRefused(1000 * unit0, 0, IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        vm.prank(holder);
        (uint256 paid0, uint256 paid1) = ipair.closeLiquidity(tick, WAD, address(0));
        assertEq(paid0, 1, "the holder takes its one raw unit back");
        assertEq(paid1, 0, "the cell stays one-sided");
        vm.prank(depositor);
        (uint128 shares,,) = ipair.placeLiquidity(tick, 1000 * unit0, 0, 0, address(0));
        assertEq(shares, 1000 * unit0 * _precision(true), "the emptied cell takes the deposit");
    }

    function test_placeLiquidity_oneFillOfAMinimumPotLeavesACrossedLegThatRefusesEveryDeposit() public {
        _open();
        _smallestFill();
        FlipCell memory cell = ipair.getFlipCell(tick);
        assertEq(calls, 2, "the holder's calls");
        assertEq(cell.idle0, 0, "the pot is gone");
        assertEq(cell.idle1, 1, "one raw unit of proceeds, idle on the crossed leg");

        _expectRefused(1000 * unit0, 0, IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        _expectRefused(0, JOIN1, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
        _expectRefused(1000 * unit0, JOIN1, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
    }

    function test_placeLiquidity_oneRawUnitOnEachLegRefusesEveryOneTokenDeposit() public {
        _open();
        _closeToOneRawUnit();
        _open();
        _smallestFill();
        FlipCell memory cell = ipair.getFlipCell(tick);
        assertEq(calls, 4, "the holder's calls");
        assertEq(cell.idle0, 1, "one raw unit of idle");
        assertEq(cell.idle1, 1, "one raw unit of proceeds, idle");

        _expectRefused(1000 * unit0, 0, IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        _expectRefused(0, JOIN1, IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        vm.prank(depositor);
        (, uint128 pulled0, uint128 pulled1) = ipair.placeLiquidity(tick, 1000 * unit0, JOIN1, 0, address(0));
        assertEq(pulled1, JOIN1, "the join takes the whole of the scarcer leg");
        assertEq(pulled0, pulled1, "one raw unit of one token per raw unit of the other");
    }
}

contract UniPoolPairCellShareSupplyInflation18DecimalsTest is UniPoolPairCellShareSupplyInflationTest {
    function _pairConfig() internal pure override returns (Config memory c_) {
        c_ = Config({ dec0: 18, dec1: 8, genesis0: 8_000_000e18, genesis1: 100e8 });
    }

    function _expectedRounds() internal pure override returns (uint256 rounds_) {
        rounds_ = 2;
    }
}
