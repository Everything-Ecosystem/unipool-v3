// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairLentFillExitsLikeHandCancelFixture } from "./UniPoolPairLentFillExitsLikeHandCancel.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairHandCancelThenCurvePastCapTest is UniPoolPairLentFillExitsLikeHandCancelFixture {
    function _gross0() internal view returns (uint256 gross_) {
        Ledger memory l = pair.ledger0();
        gross_ = uint256(l.totalBorrowed) + l.frontedYield;
    }

    function _curveSwapsPastTheCap() internal returns (uint256 pastCap_) {
        uint128[4] memory ins = [uint128(30e18), 40e18, 45e18, 50e18];
        for (uint256 i; i < 4; ++i) {
            uint256 snap = vm.snapshotState();
            if (_swapTry(ins[i], true)) {
                _check("after the curve swap");
                uint256 cap = _views().getSideCap(true);
                emit log_named_decimal_uint("curve swap in", ins[i], 18);
                emit log_named_decimal_uint("  side cap after", cap, 18);
                emit log_named_decimal_uint("  gross debt after", _gross0(), 18);
                if (cap < _gross0()) {
                    ++pastCap_;
                    assertEq(
                        _views().getMaxUnlendShares(theLender, true),
                        0,
                        "a supply lender unlends from a side past its cap"
                    );
                }
            }
            vm.revertToStateAndDelete(snap);
        }
    }

    function test_swap_curveAfterTheHandCancelsOrTheirFills_canLeaveTheSidePastItsCapWithThePoolNotShort() public {
        _probeState();
        uint256 root = vm.snapshotState();
        for (uint256 k; k < lentIds.length; ++k) {
            assertTrue(_cancel(lentIds[k], lentOwners[k], 0), "Bob's whole hand cancel was refused");
        }
        _check("after the hand cancels");
        assertLe(_gross0(), _views().getSideCap(true), "the hand cancels left the side past its cap");
        uint256 handPast = _curveSwapsPastTheCap();
        vm.revertToStateAndDelete(root);
        Fills memory f = _fillTickEach();
        assertEq(_total(f), 500e18, "the fills did not take Bob's whole 500");
        assertLe(_gross0(), _views().getSideCap(true), "the fills left the side past its cap");
        uint256 fillPast = _curveSwapsPastTheCap();
        assertGt(handPast, 0, "no curve swap after the hand cancels left the side past its cap");
        assertGt(fillPast, 0, "no curve swap after the fills left the side past its cap");
    }
}
