// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { OrderValue } from "../../src/UniPoolTypes.sol";
import { UniPoolPairLentFillGrownFixture } from "./UniPoolPairLentFillGrownDecimals.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentFillToken1RegimesTest is UniPoolPairLentFillGrownFixture {
    using FixedPointMathLib for uint256;

    function _token1Book() internal {
        _book(18, 18, false);
        _grow();
        assertEq(_p().getLendBorrowBps(), 9000, "regime: the lent escrow borrows at lendBorrowBps 9000");
    }

    function _token1BookPastTheLendBudget() internal returns (uint256 uncounted_) {
        _book(18, 18, false);
        uint256 lent = _lentTotal();
        _setLendFactor(uint32((lent - _value(PROBE).principal / 2) * BPS / _reserve()));
        _grow();
        _repayAll();
        uncounted_ = _lentTotal().zeroFloorSub(_p().getLendFactor(false) * _reserve() / BPS);
        assertGt(uncounted_, 0, "regime: the lent total is past the lend budget");
        assertLt(uncounted_, _value(PROBE).principal, "regime: the lent past the budget is less than the probe wall");
        assertEq(_p().getLendBorrowBps(), 9000, "regime: the lent escrow borrows at lendBorrowBps 9000");
    }

    function test_fillTick_token1GrownWallAtTheCapacityEdge_paysItsWholeHandCancel() public {
        _token1Book();
        _repayAll();
        uint256 snap = vm.snapshotState();
        uint256 edge = _settleWholeEdge(PROBE);
        vm.revertToState(snap);
        assertFalse(
            _wholeCancelFitsAt(PROBE, edge - 1),
            "regime: one more unit of token1 debt and the whole cancel no longer fits"
        );
        _borrowToHeadroom(edge);
        vm.deleteStateSnapshot(snap);
        OrderValue memory v = _value(PROBE);
        assertGt(v.value, v.principal * 105 / 100, "regime: a year of debt grew the wall over 5%");
        Exit memory e = _fillAgainstHand(PROBE, "token1 wall at the capacity edge");
        assertEq(e.hand, e.value, "the hand cancel pays the whole grown wall");
        assertEq(e.fill, e.value, "the fill pays the whole grown wall, as its hand cancel");
    }

    function test_fillTick_token1GrownWallPastTheCapacityEdge_paysTheHandSlice() public {
        _token1Book();
        _repayAll();
        _borrowToHeadroom(_counted(PROBE) / 2);
        Exit memory e = _fillAgainstHand(PROBE, "token1 wall past the capacity edge");
        assertGt(e.fill, 0, "regime: the fill pays a slice");
        assertLt(e.fill, e.value, "regime: the capacity cuts the fill");
        assertEq(e.wider, e.value, "regime: a wider side cap fills the whole wall");
        assertEq(e.funded, e.fill, "regime: cash alone lifts nothing, the growth is already cash");
    }

    function test_swap_token1OutPastTheCapacityEdge_paysEachWallItsHandCancel() public {
        _token1Book();
        _repayAll();
        _borrowToHeadroom(_counted(PROBE) / 2);
        SwapLeg memory s = _swapAgainstHands("token1-out swap past the capacity edge");
        assertEq(s.fills[0], _value(0).value, "regime: the swap takes the first wall whole on the prepaid credit");
        assertTrue(_cutsAWallItPasses(s), "regime: the capacity cuts a wall the swap passes after it");
    }

    function test_fillTick_token1GrownWallBookingItsGrowth_paysTheHandCancelWithinTheCap() public {
        _token1Book();
        _borrowToHeadroom(_counted(PROBE) + _growth(PROBE) / 2);
        int256 front = _p().getFrontedYield(false);
        uint256 snap = vm.snapshotState();
        (, uint256 filled,) = _fill(lentTicks[PROBE]);
        assertGt(filled, 0, "regime: the fill pays a slice");
        assertGt(_p().getFrontedYield(false), front, "regime: the fill books delivered growth as a front");
        assertLe(_gross(), _p().getSideCap(false), "the booked growth leaves token1 within its side cap");
        vm.revertToStateAndDelete(snap);
        Exit memory e = _fillAgainstHand(PROBE, "token1 wall booking its growth");
        assertLt(e.fill, e.value, "regime: the headroom books only part of the growth");
        assertEq(e.funded, e.value, "regime: funding the growth in cash fills the whole wall");
    }

    function test_swap_token1OutBookingTheGrowth_paysEachWallItsHandCancel() public {
        _token1Book();
        _borrowToHeadroom(_counted(PROBE) + _growth(PROBE) / 2);
        SwapLeg memory s = _swapAgainstHands("token1-out swap booking the growth");
        assertTrue(_cutsAWallItPasses(s), "regime: the growth booking cuts a wall the swap passes");
    }

    function test_fillTick_token1LentPastTheLendBudgetAtTheFullCap_paysTheHandCancel() public {
        uint256 uncounted = _token1BookPastTheLendBudget();
        _borrowToHeadroom(0);
        Exit memory e = _fillAgainstHand(PROBE, "token1 lent past the budget at the full cap");
        emit log_named_uint("lent past the budget", uncounted);
        assertGt(e.fill, 0, "regime: the lent past the budget leaves at the full cap");
        assertLt(e.fill, e.value, "regime: the counted principal stays");
        assertEq(e.wider, e.value, "regime: a wider side cap fills the whole wall");
        assertGe(e.fill.fullMulDiv(e.principal, e.value) + 1, uncounted, "the fill pays every uncounted unit");
    }

    function test_swap_token1OutLentPastTheLendBudgetAtTheFullCap_paysEachWallItsHandCancel() public {
        _token1BookPastTheLendBudget();
        _borrowToHeadroom(0);
        SwapLeg memory s = _swapAgainstHands("token1-out swap, lent past the budget, full cap");
        assertGt(s.fills[0], 0, "regime: the lent past the budget leaves at the full cap");
        assertTrue(_cutsAWallItPasses(s), "regime: the counted principal stays in a wall the swap passes");
    }
}
