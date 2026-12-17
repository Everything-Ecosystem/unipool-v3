// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { logsHash } from "../utils/StateDiff.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairAnnounceParamsStatelessTest is UniPoolPairFillFixture {
    uint256 internal constant ANNOUNCED = 29;

    IUniPoolPair internal views;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        _openToken1Loan(borrower, 90_000e18, 4);
        _swapToken0Out(20_000e18);
        vm.warp(vm.getBlockTimestamp() + 7 days);
    }

    function _announce() internal returns (Vm.Log[] memory logs_) {
        vm.recordLogs();
        vm.prank(address(factory));
        pair.announceParams();
        logs_ = vm.getRecordedLogs();
    }

    function test_announceParams_writesNoStorageAndSettlesNoPendingWindow() public {
        uint256 lastUpdate = views.getLastUpdateTimestamp();
        uint256 multiplier = views.getInterestMultiplier1();
        uint256 balance0 = token0.balanceOf(address(pair));
        uint256 balance1 = token1.balanceOf(address(pair));
        assertLt(lastUpdate, vm.getBlockTimestamp(), "a window is pending");
        assertGt(views.previewInterestMultiplier1(vm.getBlockTimestamp()), multiplier, "the window would accrue");

        vm.record();
        vm.prank(address(factory));
        pair.announceParams();
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(pair));

        assertEq(writes.length, 0, "the announcement wrote the pair's storage");
        assertGt(reads.length, 10, "the announcement read the stored parameters");
        assertEq(views.getLastUpdateTimestamp(), lastUpdate, "the accrual clock");
        assertEq(views.getInterestMultiplier1(), multiplier, "the multiplier");
        assertEq(token0.balanceOf(address(pair)), balance0, "token0");
        assertEq(token1.balanceOf(address(pair)), balance1, "token1");
    }

    function test_announceParams_emitsItsTwentyNineLogsFromThePairGridFirstAndMaskLast() public {
        Vm.Log[] memory logs = _announce();

        assertEq(logs.length, ANNOUNCED, "the announcement's log count");
        for (uint256 i; i < logs.length; ++i) {
            assertEq(logs[i].emitter, address(pair), "a log from another contract");
        }
        assertEq(logs[0].topics[0], IUniPoolPairCore.TickGridSet.selector, "the grid opens the announcement");
        assertEq(
            logs[ANNOUNCED - 1].topics[0],
            IUniPoolPairCore.PausedMaskUpdated.selector,
            "the mask closes the announcement"
        );
    }

    function test_announceParams_aSecondCallAndACallAWeekLaterEmitTheSameLogs() public {
        bytes32 first = logsHash(_announce());

        assertEq(logsHash(_announce()), first, "a second call in the same block");

        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertEq(logsHash(_announce()), first, "a call a week later, the window still unsettled");
    }

    function test_announceParams_followsASetterWithItsNewValueOnly() public {
        Vm.Log[] memory before = _announce();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = views;
        uint16 penalty = views.getLiquidationPenaltyBps() + 100;
        factory.setLiquidationPenaltyBps(penalty, pairs);

        Vm.Log[] memory afterwards = _announce();

        uint256 moved;
        for (uint256 i; i < ANNOUNCED; ++i) {
            if (keccak256(afterwards[i].data) == keccak256(before[i].data)) continue;
            ++moved;
            assertEq(
                afterwards[i].topics[0], IUniPoolPairCore.LiquidationPenaltyBpsUpdated.selector, "another log moved"
            );
            assertEq(afterwards[i].data, abi.encode(penalty), "the new penalty");
        }
        assertEq(moved, 1, "one log carries the change");
    }
}
