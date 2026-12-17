// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairLiquidationRampDebtTest is UniPoolPairAvailabilityFixture {
    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _only() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _views();
    }

    function _rampDebt() internal view returns (uint64 debt_) {
        (,,,,, debt_) = _views().getAGammaRampState();
    }

    function _startRamp(uint256 length) internal returns (uint64 end_) {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (uint64 ann, uint64 gamma,,,,) = _views().getCurveParams();
        end_ = uint64(vm.getBlockTimestamp() + length);
        factory.rampAGamma(ann * 2, gamma, end_, _only());
    }

    function _driveToBacklog() internal {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _only());
        for (uint256 j; j < 8; ++j) {
            _tryBorrowToken0(30e18, int16(int256(1 + j)));
        }
        (uint256 loans0,) = LiveLoans.count(_views());
        assertGt(loans0, 0, "the ladder opened a token0 loan");
        Ledger memory l0 = pair.ledger0();
        uint256 headroom = uint256(l0.pricingReserve) - l0.totalBorrowed;
        uint128 gapIn;
        for (uint128 c = 650e18; c >= 100e18; c -= 25e18) {
            if (pair.pureCurveOut(true, c) < headroom - 10e18) {
                gapIn = c;
                break;
            }
        }
        assertGt(gapIn, 0, "a reserve-admitted gap swap exists");
        _swap(gapIn, true);
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
    }

    function _settle(bool viaStabilize) internal returns (uint256 settledTicks_, uint256 refreshes_) {
        (uint256 before,) = LiveLoans.count(_views());
        vm.recordLogs();
        if (viaStabilize) {
            pair.stabilize();
        } else {
            LiquidationResult memory result = pair.liquidate(type(uint256).max);
            settledTicks_ = result.liquidatedTicks0 + result.liquidatedTicks1;
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(pair)
                    && logs[i].topics[0] == IUniPoolPairCore.CurveCheckpointRefreshed.selector
            ) {
                ++refreshes_;
            }
        }
        (uint256 after_,) = LiveLoans.count(_views());
        if (viaStabilize) settledTicks_ = before - after_;
    }

    function _assertACommitMidRampKeepsTheDebt(bool viaStabilize) internal {
        uint64 end = _startRamp(10 days);
        _driveToBacklog();
        assertLt(vm.getBlockTimestamp(), end, "the ramp is still running");

        (uint256 settled, uint256 refreshes) = _settle(viaStabilize);

        assertGt(settled, 0, "the walk settled a due loan");
        assertGt(refreshes, 0, "the commit re-based the checkpoint");
        assertEq(_rampDebt(), end, "a commit mid-ramp settled the ramp debt");
    }

    function _assertACommitFromTheRampEndSettlesTheDebt(bool viaStabilize, uint256 pastTheEnd) internal {
        uint64 end = _startRamp(2 days);
        _driveToBacklog();
        vm.warp(end + pastTheEnd);
        assertEq(_rampDebt(), end, "no pass has run since the ramp ended");

        (uint256 settled, uint256 refreshes) = _settle(viaStabilize);

        assertGt(settled, 0, "the walk settled a due loan");
        assertGt(refreshes, 0, "the commit re-based the checkpoint");
        assertEq(_rampDebt(), 0, "a commit at or after the ramp end left the ramp debt open");
    }

    function test_liquidate_aCommitMidRampKeepsTheRampDebt() public {
        _assertACommitMidRampKeepsTheDebt(false);
    }

    function test_stabilize_aCommitMidRampKeepsTheRampDebt() public {
        _assertACommitMidRampKeepsTheDebt(true);
    }

    function test_liquidate_aCommitOneSecondBeforeTheRampEndKeepsTheRampDebt() public {
        uint64 end = _startRamp(2 days);
        _driveToBacklog();
        vm.warp(end - 1);

        (uint256 settled, uint256 refreshes) = _settle(false);

        assertGt(settled, 0, "the walk settled a due loan");
        assertGt(refreshes, 0, "the commit re-based the checkpoint");
        assertEq(_rampDebt(), end, "a commit one second before the ramp end settled the ramp debt");
    }

    function test_liquidate_aCommitAtTheRampEndSettlesTheRampDebt() public {
        _assertACommitFromTheRampEndSettlesTheDebt(false, 0);
    }

    function test_liquidate_aCommitAfterTheRampEndSettlesTheRampDebt() public {
        _assertACommitFromTheRampEndSettlesTheDebt(false, 1 days);
    }

    function test_stabilize_aCommitAfterTheRampEndSettlesTheRampDebt() public {
        _assertACommitFromTheRampEndSettlesTheDebt(true, 1 days);
    }

    function test_liquidate_aCallThatCommitsNothingLeavesTheRampDebtToTheNextSwap() public {
        uint64 end = _startRamp(2 days);
        vm.warp(end + 1 days);

        (uint256 settled, uint256 refreshes) = _settle(false);

        assertEq(settled, 0, "no loan is open");
        assertEq(refreshes, 0, "a call with nothing to settle re-based the checkpoint");
        assertEq(_rampDebt(), end, "a call that booked no virtual price settled the ramp debt");

        _swap(1e18, true);
        assertEq(_rampDebt(), 0, "the first swap after the ramp end settles the ramp debt");
    }
}
