// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairLentFillRegimeFixture } from "./UniPoolPairLentFillRegimeQuoteParity.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillLiftThresholdTest is UniPoolPairLentFillRegimeFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant SWEEP_IN = 300e18;
    int16 internal constant LAST_LOAN_MARGIN = 40;
    uint256 internal constant CAPACITY_GAS_PER_LENT_WALL = 1000;

    struct Side {
        uint256 floored;
        uint256 charge;
        uint256 debt;
        uint256 cap;
    }

    function _side() internal view returns (Side memory s_) {
        (s_.floored, s_.charge) = _lift();
        s_.debt = pair.ledger0().totalBorrowed;
        s_.cap = pair.committedSideCap(true);
    }

    function _borrowExactly(uint256 amount) internal {
        uint256 debt = pair.ledger0().totalBorrowed;
        _tryBorrowToken0(uint128(amount), LAST_LOAN_MARGIN);
        assertEq(pair.ledger0().totalBorrowed, debt + amount, "arrangement: the last loan books its exact amount");
    }

    function _passAfter(uint256 amount) internal returns (Side memory s_, Pass memory p_) {
        _borrowExactly(amount);
        s_ = _side();
        p_ = _swapAsQuoted(SWEEP_IN);
        assertTrue(_withinCap(), "the pass leaves the side within its cap");
    }

    function _assertLiftThreshold(uint16 rate, uint256 warp) internal {
        _openBook(rate);
        _settleAt(150e18, warp);
        (uint256 floored, uint256 charge) = _lift();
        uint256 threshold = charge.fullMulDivUp(rate, BPS);
        uint256 room = _headroom() - threshold;
        uint256 root = vm.snapshotState();
        (Side memory atLift, Pass memory lifted) = _passAfter(room);
        vm.revertToState(root);
        (Side memory under, Pass memory bound) = _passAfter(room + 1);
        vm.revertToStateAndDelete(root);
        assertGt(floored, charge, "arrangement: the side opens past the lift threshold");
        assertEq(under.debt, atLift.debt + 1, "regime: the second state carries one more unit of debt");
        assertEq(under.cap, atLift.cap, "regime: the unit of debt leaves the side cap where it is");
        assertEq(under.charge, atLift.charge, "regime: the unit of debt leaves the lent value charge where it is");
        assertGe(atLift.floored, atLift.charge, "regime: the floored headroom covers the charge, the pass is lifted");
        assertLt(under.floored, under.charge, "regime: one unit of debt more leaves it under, the pass is bound");
        if (rate == BPS) assertEq(atLift.floored, atLift.charge, "regime: the floored headroom is the charge");
        assertEq(lifted.out, bound.out, "the lifted and the bound pass deliver the same output");
        for (uint256 k; k < lentIds.length; ++k) {
            assertTrue(lifted.f.whole[k], "the lifted pass fills every lent wall whole");
            assertEq(lifted.f.lent[k], bound.f.lent[k], "the bound pass fills each lent wall as the lifted pass");
            assertEq(lifted.f.whole[k], bound.f.whole[k], "the bound pass closes each lent wall as the lifted pass");
        }
        assertGe(
            bound.gas,
            lifted.gas + CAPACITY_GAS_PER_LENT_WALL * lentIds.length,
            "the lifted pass skips the capacity accounting the bound pass runs on every lent wall"
        );
    }

    function test_swap_growthFreeWallsAtTheLiftThresholdAndOneDebtUnitUnder_fillAlikeWithinTheCap() public {
        _assertLiftThreshold(10_000, 0);
    }

    function test_swap_grownWallsAtTheLiftThresholdAndOneDebtUnitUnder_fillAlikeWithinTheCap() public {
        _assertLiftThreshold(10_000, 30 days);
    }

    function test_swap_flooredLiftThresholdAtLendBorrowBps9000AndOneDebtUnitUnder_fillAlikeWithinTheCap() public {
        _assertLiftThreshold(9000, 30 days);
    }
}
