// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket, LiquidityPosition } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";

library CellWalkChecks {
    function potsInDomain(IUniPoolPair pair, int24 tick) internal view returns (bool ok0_, bool ok1_) {
        (uint128 min0, uint128 min1) = pair.getMinTokenAmounts();
        ExecBucket memory d0 = pair.getExecBucketDead(tick, true);
        ExecBucket memory d1 = pair.getExecBucketDead(tick, false);
        ok0_ = d0.potNorm == 0 || (d0.potNorm >= min0 && ExecMath._bucketResting(d0.potNorm, d0.remainingFactor) != 0);
        ok1_ = d1.potNorm == 0 || (d1.potNorm >= min1 && ExecMath._bucketResting(d1.potNorm, d1.remainingFactor) != 0);
    }

    function liveShares(IUniPoolPair pair, address[] memory holders, int24 tick) internal view returns (uint256 sum_) {
        uint64 generation = pair.getFlipCell(tick).generation;
        for (uint256 i; i < holders.length; i++) {
            LiquidityPosition memory p = pair.getLiquidityPosition(holders[i], tick);
            if (p.generation == generation) sum_ += p.shares;
        }
    }
}

contract UniPoolPairLiquidityCellWalkTest is UniPoolPairLiquidityPositionFixture {
    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _holds(int24 tick, string memory step) internal view {
        (bool ok0, bool ok1) = CellWalkChecks.potsInDomain(_views(), tick);
        assertTrue(ok0, string.concat("the token0 pot leaves its domain or rests as a sliver @", step));
        assertTrue(ok1, string.concat("the token1 pot leaves its domain or rests as a sliver @", step));
        assertEq(
            CellWalkChecks.liveShares(_views(), holders, tick),
            _cell(tick).totalShares,
            string.concat("live shares != supply @", step)
        );
    }

    function test_cellWalk_holdsThePotDomainAndTheShareSupplyAfterEveryStep() public {
        _setFeesZero();
        int24 tick = _spotTick();
        (, uint128 min1) = _views().getMinTokenAmounts();

        _deposit(alice, tick, 90_000e18, 0);
        _holds(tick, "alice opens the cell");
        _deposit(bob, tick, 10_000e18, 0);
        _holds(tick, "bob joins one-sided");
        _fill(true, tick, uint128(uint256(min1) * 3 / 2));
        assertGe(_dead(false, tick).potNorm, min1, "the flip opens a token1 pot at its floor or over");
        assertLt(_dead(false, tick).potNorm, uint256(min1) * 2, "under twice the floor");
        _holds(tick, "a fill flips");

        uint128 third = uint128(_liveShares(alice, tick) / 3);
        vm.prank(alice);
        pair.transferLiquidity(tick, third, carol, "");
        _ok("transfer");
        _holds(tick, "alice transfers a third to carol");
        _deposit(maker, tick, 5000e18, 1e18);
        _holds(tick, "maker joins two-sided");

        _close(alice, tick, 0.9e18);
        assertGt(_liveShares(alice, tick), 0, "alice still holds");
        assertEq(_dead(false, tick).potNorm, 0, "the sub-minimum token1 residual left the pot");
        assertGt(_cell(tick).idle1, 0, "and parked in idle");
        _holds(tick, "a fractional close flushes the token1 residual");

        _fill(true, tick, 30_000e18);
        assertGt(_dead(false, tick).potNorm, 0, "a second flip re-opens the token1 pot");
        _holds(tick, "a second fill");
        _fill(false, tick, 5000e18);
        _holds(tick, "a reverse fill flips into the token0 pot");

        _close(bob, tick, WAD);
        _holds(tick, "bob leaves");
        _close(carol, tick, 0.5e18);
        _holds(tick, "carol closes half");
        _close(maker, tick, WAD);
        _holds(tick, "maker leaves");
        _close(carol, tick, WAD);
        _holds(tick, "carol leaves");
        _close(alice, tick, WAD);
        _holds(tick, "the last redeemer leaves");
        assertEq(_cell(tick).totalShares, 0, "the cell has no supply");
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0 + x1, 0, "and holds nothing");
    }
}

contract UniPoolPairLiquidityCellRestartWalkTest is RegisteredWeightFixture {
    using FixedPointMathLib for uint256;

    function setUp() public {
        _deploy(18, 8, 1e30, 1e9);
    }

    function _holders() internal view returns (address[] memory holders_) {
        holders_ = new address[](3);
        (holders_[0], holders_[1], holders_[2]) = (makerA, makerB, makerC);
    }

    function _holds(int24 tick, string memory step) internal view {
        (bool ok0, bool ok1) = CellWalkChecks.potsInDomain(_view(), tick);
        assertTrue(ok0, string.concat("the token0 pot leaves its domain or rests as a sliver @", step));
        assertTrue(ok1, string.concat("the token1 pot leaves its domain or rests as a sliver @", step));
        assertEq(
            CellWalkChecks.liveShares(_view(), _holders(), tick),
            _cell(tick).totalShares,
            string.concat("live shares != supply @", step)
        );
        _assertPoolNotShort();
    }

    function _legsEmpty(int24 tick) internal view returns (bool empty_) {
        empty_ = _cell(tick).idle0 + _cell(tick).idle1 + _view().getExecBucketDead(tick, true).potNorm
                + _view().getExecBucketDead(tick, false).potNorm == 0;
    }

    function test_cellWalk_aValuelessCellRestartsItsGeneration_theDomainAndSupplyHoldingAfterEveryStep() public {
        int24 tick = _spotTick();
        uint256 sat = uint256(1e10).fullMulDiv(TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1e18);

        _placeLiquidity(makerA, uint128(sat * 3 / 2), 0, tick);
        _holds(tick, "makerA opens the cell");
        _place(makerB, uint128(sat * 1000), tick, false);
        _holds(tick, "a plain member joins the pot's slot");
        _fillDeadFraction(tick, 4000);
        _holds(tick, "a fill floors the pot's tranche");
        _fill(tick, uint128(2000));
        assertGt(_cell(tick).totalShares, 0, "the cell keeps its shares");
        assertTrue(_legsEmpty(tick), "while it holds nothing");
        _holds(tick, "a fill consumes the slot");

        uint64 generation = _cell(tick).generation;
        uint256 minted = _placeLiquidity(makerC, uint128(sat * 2), 0, tick);
        assertEq(_cell(tick).generation, generation + 1, "the deposit restarts the generation");
        assertEq(_cell(tick).totalShares, minted, "the new generation holds only its own shares");
        _holds(tick, "a deposit restarts the valueless cell");

        _placeLiquidity(makerA, uint128(sat * 2), 0, tick);
        _holds(tick, "the voided holder joins the new generation");
        uint128 moved = _view().getLiquidityPosition(makerC, tick).shares / 4;
        vm.prank(makerC);
        pair.transferLiquidity(tick, moved, makerB, "");
        _holds(tick, "makerC transfers a quarter to makerB");
        vm.prank(makerA);
        pair.closeLiquidity(tick, 0.5e18, address(0));
        _holds(tick, "makerA closes half");
        _close(makerB, tick);
        _holds(tick, "makerB leaves");
        _close(makerC, tick);
        _holds(tick, "makerC leaves");
        _close(makerA, tick);
        _holds(tick, "the last redeemer leaves");
        assertEq(_cell(tick).totalShares, 0, "the cell has no supply");
        assertTrue(_legsEmpty(tick), "and holds nothing");
    }
}
