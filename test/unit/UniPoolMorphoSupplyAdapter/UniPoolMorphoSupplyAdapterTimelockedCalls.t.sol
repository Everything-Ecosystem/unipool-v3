// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { stdError } from "forge-std/StdError.sol";

import { UniPoolMorphoSupplyAdapter } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairSupplyExitDriver } from "../../integration/UniPoolPairSupplyExitDriver.t.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../../utils/MorphoSupplyAdapter.sol";
import { MockMorphoVaultV2 } from "./MockMorphoVaultV2.sol";

contract UniPoolMorphoSupplyAdapterTimelockedCallsTest is UniPoolPairSupplyExitDriver {
    error PairViewBroken();

    uint256 internal constant WAIT = 1 days;
    uint128 internal constant ALLOCATED = 10_000e18;
    uint128 internal constant PART = 1000e18;

    address internal _curator = address(0xC04A);
    address internal _stranger = makeAddr("stranger");

    MockMorphoVaultV2 internal _vault;
    UniPoolMorphoSupplyAdapter internal _adapter;
    IUniPoolPair internal _p;
    IUniPoolPair internal _otherPair = IUniPoolPair(makeAddr("other pair"));
    uint128 internal _counted;

    function setUp() public override {
        super.setUp();
        _vault = new MockMorphoVaultV2(address(token0), _curator);
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(makeAddr("vaultFactory")), 0);
        _adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(_vault)))));
        _p = IUniPoolPair(address(pair));
        token0.mint(address(_vault), 1_000_000e18);
        _vault.allocate(_adapter, abi.encode(_p), ALLOCATED);
        _counted = _adapter.getSupplyShares(_p);
        assertEq(_counted, ALLOCATED, "setup: one share per asset at the starting index");
    }

    function test_increaseTimelock_toTheLargestDurationRunsInTheBlockItIsSubmitted() public {
        bytes4 target = _adapter.writeOff.selector;
        bytes memory data = abi.encodeCall(_adapter.increaseTimelock, (target, type(uint256).max));
        assertEq(_adapter.getTimelock(_adapter.increaseTimelock.selector), 0, "setup: the increase waits for nothing");

        _submit(data);
        assertEq(_adapter.getExecutableAt(data), vm.getBlockTimestamp(), "executable in the block it is submitted");
        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.Accept(_adapter.increaseTimelock.selector, data);
        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.IncreaseTimelock(target, type(uint256).max);
        vm.prank(_stranger);
        _adapter.increaseTimelock(target, type(uint256).max);

        assertEq(_adapter.getTimelock(target), type(uint256).max, "the largest duration is accepted");
        assertFalse(_adapter.isAbdicated(target), "the selector does not read as abdicated");
    }

    function test_submit_ofAWriteOffWhoseTimelockIsOutOfReachRevertsWithTheArithmeticPanic() public {
        _putOutOfReach(_adapter.writeOff.selector);
        uint128[3] memory amounts = [uint128(1), _counted, type(uint128).max];

        for (uint256 i; i < amounts.length; ++i) {
            bytes memory data = abi.encodeCall(_adapter.writeOff, (_p, amounts[i]));
            vm.prank(_curator);
            vm.expectRevert(stdError.arithmeticError);
            _adapter.submit(data);
            assertEq(_adapter.getExecutableAt(data), 0, "nothing is pending");
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
            _adapter.writeOff(_p, amounts[i]);
        }

        assertEq(_adapter.getSupplyShares(_p), _counted, "no share can be written off any more");
        assertEq(_adapter.getWrittenOffShares(_p), 0, "none was");
        assertFalse(_adapter.isAbdicated(_adapter.writeOff.selector), "closed without reading as abdicated");
    }

    function test_submit_ofARestoreWhoseTimelockIsOutOfReachRevertsWithTheArithmeticPanic() public {
        _run(abi.encodeCall(_adapter.writeOff, (_p, PART)));
        _putOutOfReach(_adapter.restore.selector);
        uint128[2] memory amounts = [uint128(1), PART];

        for (uint256 i; i < amounts.length; ++i) {
            bytes memory data = abi.encodeCall(_adapter.restore, (_p, amounts[i]));
            vm.prank(_curator);
            vm.expectRevert(stdError.arithmeticError);
            _adapter.submit(data);
            assertEq(_adapter.getExecutableAt(data), 0, "nothing is pending");
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
            _adapter.restore(_p, amounts[i]);
        }

        assertEq(_adapter.getWrittenOffShares(_p), PART, "the write-off is final");
        assertEq(_adapter.getSupplyShares(_p), _counted - PART, "nothing came back into the count");
        assertFalse(_adapter.isAbdicated(_adapter.restore.selector), "closed without reading as abdicated");
    }

    function test_submit_ofADecreaseTimelockForASelectorOutOfReachRevertsWithTheArithmeticPanic() public {
        bytes4 closed = _adapter.writeOff.selector;
        bytes4 open = _adapter.restore.selector;
        _run(abi.encodeCall(_adapter.increaseTimelock, (open, WAIT)));
        _putOutOfReach(closed);
        uint256[3] memory durations = [uint256(0), WAIT, type(uint256).max];

        for (uint256 i; i < durations.length; ++i) {
            bytes memory data = abi.encodeCall(_adapter.decreaseTimelock, (closed, durations[i]));
            vm.prank(_curator);
            vm.expectRevert(stdError.arithmeticError);
            _adapter.submit(data);
            assertEq(_adapter.getExecutableAt(data), 0, "nothing is pending");
        }
        assertEq(_adapter.getTimelock(closed), type(uint256).max, "the timelock cannot be lowered");

        bytes memory lowerTheOpenOne = abi.encodeCall(_adapter.decreaseTimelock, (open, 0));
        _submit(lowerTheOpenOne);
        assertEq(
            _adapter.getExecutableAt(lowerTheOpenOne),
            vm.getBlockTimestamp() + WAIT,
            "a decrease of another selector still waits for that selector's own timelock"
        );
    }

    function test_writeOff_pendingBeforeItsTimelockWentOutOfReachStaysExecutable() public {
        bytes4 target = _adapter.writeOff.selector;
        _run(abi.encodeCall(_adapter.increaseTimelock, (target, WAIT)));
        bytes memory pending = abi.encodeCall(_adapter.writeOff, (_p, PART));
        _submit(pending);
        uint256 maturity = vm.getBlockTimestamp() + WAIT;
        assertEq(_adapter.getExecutableAt(pending), maturity, "setup: the write-off waits for its timelock");

        _putOutOfReach(target);
        assertEq(_adapter.getExecutableAt(pending), maturity, "the pending call keeps the wait of its submission");

        vm.warp(maturity - 1);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotExpired.selector);
        _adapter.writeOff(_p, PART);

        vm.warp(maturity);
        vm.prank(_stranger);
        _adapter.writeOff(_p, PART);
        assertEq(_adapter.getWrittenOffShares(_p), PART, "the pending write-off ran");
        assertEq(_adapter.getSupplyShares(_p), _counted - PART, "out of the count");
        assertFalse(_adapter.isAbdicated(target), "the selector does not read as abdicated");

        vm.prank(_curator);
        vm.expectRevert(stdError.arithmeticError);
        _adapter.submit(pending);
    }

    function test_submit_atTheLargestDurationThatStillFitsIsAcceptedAndOverflowsOneSecondLater() public {
        bytes4 target = _adapter.writeOff.selector;
        _run(abi.encodeCall(_adapter.increaseTimelock, (target, type(uint256).max - vm.getBlockTimestamp())));

        bytes memory fits = abi.encodeCall(_adapter.writeOff, (_p, 1));
        _submit(fits);
        assertEq(_adapter.getExecutableAt(fits), type(uint256).max, "the sum lands on the last timestamp");

        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(_curator);
        vm.expectRevert(stdError.arithmeticError);
        _adapter.submit(abi.encodeCall(_adapter.writeOff, (_p, 2)));
    }

    function test_writeOff_outOfReachLeavesNoWayToStopCallingAPairWhoseViewReverts() public {
        _putOutOfReach(_adapter.writeOff.selector);
        vm.mockCallRevert(
            address(_p),
            abi.encodeWithSelector(_p.previewYieldAccumulator.selector),
            abi.encodeWithSelector(PairViewBroken.selector)
        );
        vm.expectRevert(PairViewBroken.selector);
        _adapter.realAssets();

        vm.prank(_curator);
        vm.expectRevert(stdError.arithmeticError);
        _adapter.submit(abi.encodeCall(_adapter.writeOff, (_p, type(uint128).max)));

        assertEq(_adapter.getSupplyShares(_p), _counted, "the pair stays counted");
        vm.expectRevert(PairViewBroken.selector);
        _adapter.realAssets();
    }

    function test_writeOff_runsOnlyOnTheSubmittedPairAndAmount() public {
        bytes memory data = abi.encodeCall(_adapter.writeOff, (_p, PART));
        _submit(data);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.writeOff(_p, PART + 1);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.writeOff(_p, PART - 1);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.writeOff(_p, type(uint128).max);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.writeOff(_otherPair, PART);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.restore(_p, PART);
        _assertRefusedAsNotTimelocked(bytes.concat(data, bytes1(0)));
        assertEq(_adapter.getWrittenOffShares(_p), 0, "no other calldata moved a share");
        assertEq(_adapter.getExecutableAt(data), vm.getBlockTimestamp(), "the submission is still pending");

        vm.prank(_stranger);
        _adapter.writeOff(_p, PART);
        assertEq(_adapter.getWrittenOffShares(_p), PART, "the submitted amount is written off");
        assertEq(_adapter.getSupplyShares(_p), _counted - PART, "and left the count");
    }

    function test_writeOff_runsOnceThenNeedsANewSubmission() public {
        bytes memory data = abi.encodeCall(_adapter.writeOff, (_p, PART));
        _submit(data);
        _adapter.writeOff(_p, PART);
        assertEq(_adapter.getExecutableAt(data), 0, "the entry is consumed");

        address[2] memory callers = [_stranger, _curator];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
            _adapter.writeOff(_p, PART);
        }
        assertEq(_adapter.getWrittenOffShares(_p), PART, "one submission wrote the amount off once");

        _submit(data);
        _adapter.writeOff(_p, PART);
        assertEq(_adapter.getWrittenOffShares(_p), 2 * PART, "a second submission runs it a second time");
    }

    function test_restore_runsOnlyOnTheSubmittedPairAndAmount() public {
        _run(abi.encodeCall(_adapter.writeOff, (_p, 2 * PART)));
        bytes memory data = abi.encodeCall(_adapter.restore, (_p, PART));
        _submit(data);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.restore(_p, PART + 1);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.restore(_p, PART - 1);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.restore(_otherPair, PART);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.writeOff(_p, PART);
        _assertRefusedAsNotTimelocked(bytes.concat(data, bytes1(0)));
        assertEq(_adapter.getWrittenOffShares(_p), 2 * PART, "no other calldata moved a share");

        vm.prank(_stranger);
        _adapter.restore(_p, PART);
        assertEq(_adapter.getWrittenOffShares(_p), PART, "the submitted amount is restored");
        assertEq(_adapter.getSupplyShares(_p), _counted - PART, "back into the count");
    }

    function test_increaseTimelock_runsOnlyOnTheSubmittedSelectorAndDuration() public {
        bytes4 target = _adapter.writeOff.selector;
        bytes4 other = _adapter.restore.selector;
        bytes memory data = abi.encodeCall(_adapter.increaseTimelock, (target, WAIT));
        _submit(data);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.increaseTimelock(target, WAIT + 1);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.increaseTimelock(target, type(uint256).max);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.increaseTimelock(other, WAIT);
        _assertRefusedAsNotTimelocked(bytes.concat(data, bytes1(0)));
        assertEq(_adapter.getTimelock(target), 0, "no other calldata raised the timelock");

        _adapter.increaseTimelock(target, WAIT);
        assertEq(_adapter.getTimelock(target), WAIT, "the submitted duration is set");
        assertEq(_adapter.getTimelock(other), 0, "on the submitted selector alone");
    }

    function test_decreaseTimelock_runsOnceAndOnlyOnTheSubmittedSelectorAndDuration() public {
        bytes4 target = _adapter.writeOff.selector;
        bytes4 other = _adapter.restore.selector;
        _run(abi.encodeCall(_adapter.increaseTimelock, (target, WAIT)));
        _run(abi.encodeCall(_adapter.increaseTimelock, (other, WAIT)));
        bytes memory data = abi.encodeCall(_adapter.decreaseTimelock, (target, 1 hours));
        _submit(data);
        vm.warp(vm.getBlockTimestamp() + WAIT);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.decreaseTimelock(target, 0);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.decreaseTimelock(target, 1 hours - 1);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.decreaseTimelock(other, 1 hours);
        _assertRefusedAsNotTimelocked(bytes.concat(data, bytes1(0)));
        assertEq(_adapter.getTimelock(target), WAIT, "no other calldata lowered the timelock");

        _adapter.decreaseTimelock(target, 1 hours);
        assertEq(_adapter.getTimelock(target), 1 hours, "the submitted duration is set");
        assertEq(_adapter.getTimelock(other), WAIT, "on the submitted selector alone");

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.decreaseTimelock(target, 1 hours);
    }

    function test_abdicate_runsOnceAndOnlyOnTheSubmittedSelector() public {
        bytes4 target = _adapter.restore.selector;
        bytes4 other = _adapter.writeOff.selector;
        bytes memory data = abi.encodeCall(_adapter.abdicate, (target));
        _submit(data);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.abdicate(other);
        _assertRefusedAsNotTimelocked(bytes.concat(data, bytes1(0)));
        assertFalse(_adapter.isAbdicated(other), "no other calldata abdicated a selector");
        assertFalse(_adapter.isAbdicated(target), "the submitted one has not run yet");

        _adapter.abdicate(target);
        assertTrue(_adapter.isAbdicated(target), "the submitted selector is abdicated");
        assertFalse(_adapter.isAbdicated(other), "and no other");

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        _adapter.abdicate(target);
    }

    function test_writeOff_emitsAcceptThenTheSharesThatLeftTheCount() public {
        bytes memory data = abi.encodeCall(_adapter.writeOff, (_p, PART));
        _submit(data);

        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.Accept(_adapter.writeOff.selector, data);
        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.WriteOff(_p, PART);
        _adapter.writeOff(_p, PART);
    }

    function test_writeOff_pastTheCountEmitsTheCappedSharesNotTheRequestedOnes() public {
        uint128 given = _give(5000e18);
        assertEq(
            _p.getSupplyPositionSharesOf(address(_adapter), true),
            _counted + given,
            "setup: the position holds more shares than the adapter counts"
        );
        bytes memory data = abi.encodeCall(_adapter.writeOff, (_p, type(uint128).max));
        _submit(data);

        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.Accept(_adapter.writeOff.selector, data);
        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.WriteOff(_p, _counted);
        _adapter.writeOff(_p, type(uint128).max);

        assertEq(_adapter.getWrittenOffShares(_p), _counted, "the event carries what moved");
    }

    function test_writeOff_afterAnExitDuringItsTimelockEmitsTheSharesStillCounted() public {
        _run(abi.encodeCall(_adapter.increaseTimelock, (_adapter.writeOff.selector, WAIT)));
        _submit(abi.encodeCall(_adapter.writeOff, (_p, _counted)));
        _vault.deallocate(_adapter, abi.encode(_p), 4000e18);
        uint128 left = _adapter.getSupplyShares(_p);
        assertEq(left, _counted - 4000e18, "setup: the exit burned counted shares while the write-off waited");
        vm.warp(vm.getBlockTimestamp() + WAIT);

        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.WriteOff(_p, left);
        _adapter.writeOff(_p, _counted);
    }

    function test_writeOff_ofAPairWithNothingCountedEmitsZeroShares() public {
        _run(abi.encodeCall(_adapter.writeOff, (_p, type(uint128).max)));
        assertEq(_adapter.getSupplyShares(_p), 0, "setup: nothing is counted on the pair");
        _submit(abi.encodeCall(_adapter.writeOff, (_p, PART)));

        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.WriteOff(_p, 0);
        _adapter.writeOff(_p, PART);

        _submit(abi.encodeCall(_adapter.writeOff, (_otherPair, PART)));
        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.WriteOff(_otherPair, 0);
        _adapter.writeOff(_otherPair, PART);
    }

    function test_restore_emitsAcceptThenTheSharesMovedBack() public {
        _run(abi.encodeCall(_adapter.writeOff, (_p, 2 * PART)));
        bytes memory data = abi.encodeCall(_adapter.restore, (_p, PART));
        _submit(data);

        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.Accept(_adapter.restore.selector, data);
        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.Restore(_p, PART);
        _adapter.restore(_p, PART);

        _submit(abi.encodeCall(_adapter.restore, (_p, PART)));
        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.Restore(_p, PART);
        _adapter.restore(_p, PART);
        assertEq(_adapter.getWrittenOffShares(_p), 0, "both events together account for every restored share");
    }

    function _submit(bytes memory data) internal {
        vm.prank(_curator);
        _adapter.submit(data);
    }

    function _run(bytes memory data) internal {
        _submit(data);
        (bool ok,) = address(_adapter).call(data);
        assertTrue(ok, "timelocked call failed");
    }

    function _putOutOfReach(bytes4 selector) internal {
        _run(abi.encodeCall(_adapter.increaseTimelock, (selector, type(uint256).max)));
        assertEq(_adapter.getTimelock(selector), type(uint256).max, "setup: the timelock is out of reach");
    }

    function _assertRefusedAsNotTimelocked(bytes memory data) internal {
        (bool ok, bytes memory returned) = address(_adapter).call(data);
        assertFalse(ok, "calldata that was never submitted ran");
        assertEq(
            bytes4(returned),
            IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector,
            "refused for another reason than not being pending"
        );
        assertEq(returned.length, 4, "the refusal carries no argument");
    }

    function _give(uint128 assets) internal returns (uint128 shares_) {
        address donor = makeAddr("donor");
        token0.mint(donor, assets);
        vm.startPrank(donor);
        token0.approve(address(pair), type(uint256).max);
        (shares_,) = pair.lendAssets(true, assets, address(_adapter));
        vm.stopPrank();
    }
}
