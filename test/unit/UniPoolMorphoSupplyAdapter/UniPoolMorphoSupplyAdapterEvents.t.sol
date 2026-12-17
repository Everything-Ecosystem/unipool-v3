// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { UniPoolMorphoSupplyAdapter } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairSupplyExitDriver } from "../../integration/UniPoolPairSupplyExitDriver.t.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../../utils/MorphoSupplyAdapter.sol";
import { MockMorphoVaultV2 } from "./MockMorphoVaultV2.sol";

contract UniPoolMorphoSupplyAdapterEventsTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant WAIT = 2 days;

    address internal curator = address(0xC04A);
    address internal sentinel = address(0x5E47);

    MockMorphoVaultV2 internal vault;
    UniPoolMorphoSupplyAdapter internal adapter;
    IUniPoolPair internal p;

    function setUp() public override {
        super.setUp();
        vault = new MockMorphoVaultV2(address(token0), curator);
        vault.setIsSentinel(sentinel, true);
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(makeAddr("vaultFactory")), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        p = IUniPoolPair(address(pair));
        token0.mint(address(vault), 1_000_000e18);
    }

    function _submit(bytes memory data) internal {
        vm.prank(curator);
        adapter.submit(data);
    }

    function _run(bytes memory data) internal {
        (bool ok,) = address(adapter).call(data);
        assertTrue(ok, "timelocked call failed");
    }

    function _raise(bytes4 selector, uint256 duration) internal {
        bytes memory data = abi.encodeCall(adapter.increaseTimelock, (selector, duration));
        _submit(data);
        _run(data);
    }

    function _value() internal view returns (uint256 value_) {
        (,, value_) = p.getSupplyPosition(address(adapter), true);
    }

    function _adapterLogs(Vm.Log[] memory logs) internal view returns (Vm.Log[] memory own_) {
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(adapter)) ++count;
        }
        own_ = new Vm.Log[](count);
        count = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(adapter)) own_[count++] = logs[i];
        }
    }

    function _assertSettled(Vm.Log memory log, bytes32 topic0, uint256 assets) internal view {
        assertEq(log.topics.length, 2, "the pair is the only indexed field");
        assertEq(log.topics[0], topic0, "the settlement's own event");
        assertEq(address(uint160(uint256(log.topics[1]))), address(p), "the pair settled");
        (uint256 newAllocation, uint256 moved) = abi.decode(log.data, (uint256, uint256));
        assertEq(newAllocation, _value(), "the position value after the call");
        assertEq(newAllocation, adapter.realAssets(), "the only listed pair is the whole of realAssets");
        assertEq(moved, assets, "the assets the vault named");
    }

    function test_submit_emitsTheSelectorTheCalldataAndTheTimeItBecomesExecutable() public {
        bytes memory instant = abi.encodeCall(adapter.writeOff, (p, 7));
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Submit(adapter.writeOff.selector, instant, vm.getBlockTimestamp());
        _submit(instant);

        _raise(adapter.writeOff.selector, WAIT);
        bytes memory delayed = abi.encodeCall(adapter.writeOff, (p, 8));
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Submit(adapter.writeOff.selector, delayed, vm.getBlockTimestamp() + WAIT);
        _submit(delayed);
    }

    function test_submit_ofADecreaseTimelockEmitsTheWaitOfTheSelectorItShortens() public {
        _raise(adapter.abdicate.selector, WAIT);
        bytes memory data = abi.encodeCall(adapter.decreaseTimelock, (adapter.abdicate.selector, 0));

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Submit(adapter.decreaseTimelock.selector, data, vm.getBlockTimestamp() + WAIT);
        _submit(data);
    }

    function test_submit_emitsOnceAndNothingElse() public {
        bytes memory data = abi.encodeCall(adapter.abdicate, (adapter.restore.selector));
        vm.recordLogs();
        _submit(data);

        Vm.Log[] memory own = _adapterLogs(vm.getRecordedLogs());
        assertEq(own.length, 1, "one log per submission");
        assertEq(own[0].topics[0], IUniPoolMorphoSupplyAdapter.Submit.selector, "the submission");
    }

    function test_revoke_emitsTheSenderForTheCuratorAndForASentinel() public {
        bytes memory data = abi.encodeCall(adapter.writeOff, (p, 7));
        _submit(data);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Revoke(curator, adapter.writeOff.selector, data);
        vm.prank(curator);
        adapter.revoke(data);

        _submit(data);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Revoke(sentinel, adapter.writeOff.selector, data);
        vm.prank(sentinel);
        adapter.revoke(data);
    }

    function test_increaseTimelock_emitsAcceptThenTheSelectorAndItsNewDuration() public {
        bytes memory data = abi.encodeCall(adapter.increaseTimelock, (adapter.restore.selector, WAIT));
        _submit(data);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Accept(adapter.increaseTimelock.selector, data);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.IncreaseTimelock(adapter.restore.selector, WAIT);
        adapter.increaseTimelock(adapter.restore.selector, WAIT);
    }

    function test_decreaseTimelock_emitsAcceptThenTheSelectorAndItsNewDuration() public {
        _raise(adapter.restore.selector, WAIT);
        bytes memory data = abi.encodeCall(adapter.decreaseTimelock, (adapter.restore.selector, WAIT / 2));
        _submit(data);
        vm.warp(vm.getBlockTimestamp() + WAIT);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Accept(adapter.decreaseTimelock.selector, data);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.DecreaseTimelock(adapter.restore.selector, WAIT / 2);
        adapter.decreaseTimelock(adapter.restore.selector, WAIT / 2);
    }

    function test_abdicate_emitsAcceptThenTheSelector() public {
        bytes memory data = abi.encodeCall(adapter.abdicate, (adapter.writeOff.selector));
        _submit(data);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Accept(adapter.abdicate.selector, data);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Abdicate(adapter.writeOff.selector);
        adapter.abdicate(adapter.writeOff.selector);
    }

    function test_timelockedCall_emitsTwoLogsAndARefusedOneEmitsNone() public {
        bytes memory data = abi.encodeCall(adapter.abdicate, (adapter.writeOff.selector));
        vm.recordLogs();
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.abdicate(adapter.writeOff.selector);
        assertEq(_adapterLogs(vm.getRecordedLogs()).length, 0, "a refused call logs nothing");
        _submit(data);
        vm.getRecordedLogs();

        adapter.abdicate(adapter.writeOff.selector);
        Vm.Log[] memory own = _adapterLogs(vm.getRecordedLogs());
        assertEq(own.length, 2, "Accept and the change");
        assertEq(own[0].topics[0], IUniPoolMorphoSupplyAdapter.Accept.selector, "Accept comes first");
        assertEq(own[1].topics[0], IUniPoolMorphoSupplyAdapter.Abdicate.selector, "the change follows");
    }

    function test_allocate_emitsThePairThePositionValueAndTheAssetsSent() public {
        assertEq(pair.ledger0().supplyIndex, RAY, "an unseasoned index values a deposit at par");

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Allocate(p, 10_000e18, 10_000e18);
        vault.allocate(adapter, abi.encode(p), 10_000e18);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Allocate(p, 14_000e18, 4000e18);
        vault.allocate(adapter, abi.encode(p), 4000e18);
    }

    function test_allocate_ofZeroAssetsAfterInterestEmitsTheGrownPositionValue() public {
        vault.allocate(adapter, abi.encode(p), 10_000e18);
        _growToken0Index(1000e18, 30 days, 1000);
        uint256 grown = _value();
        assertGt(grown, 10_000e18, "interest reached the position");

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Allocate(p, grown, 0);
        vault.allocate(adapter, abi.encode(p), 0);
    }

    function test_allocate_atAGrownIndexEmitsTheValueTheVaultThenRecords() public {
        vault.allocate(adapter, abi.encode(p), 10_000e18);
        _growToken0Index(1000e18, 30 days, 1000);

        vm.recordLogs();
        vault.allocate(adapter, abi.encode(p), 3333e18 + 7);

        Vm.Log[] memory own = _adapterLogs(vm.getRecordedLogs());
        assertEq(own.length, 1, "one log per allocation");
        _assertSettled(own[0], IUniPoolMorphoSupplyAdapter.Allocate.selector, 3333e18 + 7);
        assertEq(vault.allocation(adapter.getPairId(p)), _value(), "the vault records the emitted value");
    }

    function test_deallocate_emitsThePairTheRemainingPositionValueAndTheAssetsPaid() public {
        vault.allocate(adapter, abi.encode(p), 10_000e18);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Deallocate(p, 6000e18, 4000e18);
        vault.deallocate(adapter, abi.encode(p), 4000e18);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Deallocate(p, 0, 6000e18);
        vault.deallocate(adapter, abi.encode(p), 6000e18);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_deallocate_atAGrownIndexEmitsTheValueTheVaultThenRecords() public {
        vault.allocate(adapter, abi.encode(p), 10_000e18);
        _growToken0Index(1000e18, 30 days, 1000);

        vm.recordLogs();
        vault.deallocate(adapter, abi.encode(p), 2222e18 + 5);

        Vm.Log[] memory own = _adapterLogs(vm.getRecordedLogs());
        assertEq(own.length, 1, "one log per deallocation");
        _assertSettled(own[0], IUniPoolMorphoSupplyAdapter.Deallocate.selector, 2222e18 + 5);
        assertEq(vault.allocation(adapter.getPairId(p)), _value(), "the vault records the emitted value");
    }

    function test_deallocate_ofZeroAssetsEmitsTheUnchangedPositionValue() public {
        vault.allocate(adapter, abi.encode(p), 10_000e18);

        vm.expectEmit(true, true, true, true, address(adapter));
        emit IUniPoolMorphoSupplyAdapter.Deallocate(p, 10_000e18, 0);
        vault.deallocate(adapter, abi.encode(p), 0);
    }
}
