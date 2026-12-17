// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolMorphoSupplyAdapter } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairSupplyExitDriver } from "../../integration/UniPoolPairSupplyExitDriver.t.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../../utils/MorphoSupplyAdapter.sol";
import { MockMorphoVaultV2 } from "./MockMorphoVaultV2.sol";

contract UniPoolMorphoSupplyAdapterPendingAndAbdicatedBoundsTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant WAIT = 1 days;
    uint128 internal constant ALLOCATED = 10_000e18;
    uint128 internal constant PART = 1000e18;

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
        vault.allocate(adapter, abi.encode(p), ALLOCATED);
    }

    function test_submit_ofCalldataPendingPastItsMaturityRevertsDataAlreadyPendingAndKeepsTheFirstMaturity() public {
        _run(abi.encodeCall(adapter.increaseTimelock, (adapter.writeOff.selector, WAIT)));
        bytes memory data = abi.encodeCall(adapter.writeOff, (p, PART));
        _submit(data);
        uint256 maturity = adapter.getExecutableAt(data);
        assertEq(maturity, vm.getBlockTimestamp() + WAIT, "setup: the write-off waits for its timelock");

        vm.warp(maturity + 7 days);
        vm.prank(curator);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataAlreadyPending.selector);
        adapter.submit(data);
        assertEq(adapter.getExecutableAt(data), maturity, "a refused resubmission moved the maturity");

        adapter.writeOff(p, PART);
        assertEq(adapter.getWrittenOffShares(p), PART, "the first entry still runs at its own maturity");
    }

    function test_submit_ofTheSameCalldataIsAdmittedAgainOnceItsEntryIsRevokedOrExecuted() public {
        _run(abi.encodeCall(adapter.increaseTimelock, (adapter.writeOff.selector, WAIT)));
        bytes memory data = abi.encodeCall(adapter.writeOff, (p, PART));
        _submit(data);

        vm.prank(sentinel);
        adapter.revoke(data);
        assertEq(adapter.getExecutableAt(data), 0, "the revoke cleared the entry");

        vm.warp(vm.getBlockTimestamp() + 3 hours);
        _submit(data);
        assertEq(adapter.getExecutableAt(data), vm.getBlockTimestamp() + WAIT, "a revoked entry is submitted afresh");

        vm.warp(adapter.getExecutableAt(data));
        adapter.writeOff(p, PART);
        assertEq(adapter.getExecutableAt(data), 0, "the execution consumed the entry");

        _submit(data);
        assertEq(adapter.getExecutableAt(data), vm.getBlockTimestamp() + WAIT, "an executed entry is submitted afresh");
    }

    function test_submit_ofCalldataOneArgumentApartFromAPendingEntryIsAdmitted() public {
        _run(abi.encodeCall(adapter.increaseTimelock, (adapter.writeOff.selector, WAIT)));
        bytes memory pending = abi.encodeCall(adapter.writeOff, (p, PART));
        bytes memory sibling = abi.encodeCall(adapter.writeOff, (p, PART + 1));
        _submit(pending);
        _submit(sibling);

        assertEq(adapter.getExecutableAt(pending), vm.getBlockTimestamp() + WAIT, "the first entry is pending");
        assertEq(adapter.getExecutableAt(sibling), vm.getBlockTimestamp() + WAIT, "its sibling is pending apart");
        vm.prank(curator);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataAlreadyPending.selector);
        adapter.submit(sibling);
    }

    function test_abdicate_ofOneSelectorRefusesItsPendingCallAndLeavesEveryOtherTimelockedCallRunnable() public {
        bytes memory writeOff = abi.encodeCall(adapter.writeOff, (p, PART));
        _submit(writeOff);
        _run(abi.encodeCall(adapter.abdicate, (adapter.writeOff.selector)));

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAbdicated.selector);
        adapter.writeOff(p, PART);
        assertEq(adapter.getExecutableAt(writeOff), vm.getBlockTimestamp(), "the refused entry stays pending");
        assertEq(adapter.getWrittenOffShares(p), 0, "nothing was written off");
        assertEq(adapter.getSupplyShares(p), ALLOCATED, "the count is whole");

        _run(abi.encodeCall(adapter.increaseTimelock, (adapter.restore.selector, WAIT)));
        assertEq(adapter.getTimelock(adapter.restore.selector), WAIT, "increaseTimelock still runs");
        bytes memory decrease = abi.encodeCall(adapter.decreaseTimelock, (adapter.restore.selector, 0));
        _submit(decrease);
        vm.warp(vm.getBlockTimestamp() + WAIT);
        adapter.decreaseTimelock(adapter.restore.selector, 0);
        assertEq(adapter.getTimelock(adapter.restore.selector), 0, "decreaseTimelock still runs");
        _run(abi.encodeCall(adapter.abdicate, (adapter.restore.selector)));
        assertTrue(adapter.isAbdicated(adapter.restore.selector), "abdicate still runs on another selector");
    }

    function test_abdicated_callRevertsTimelockNotExpiredBeforeItsMaturityAndAbdicatedFromItsMaturity() public {
        _run(abi.encodeCall(adapter.increaseTimelock, (adapter.writeOff.selector, WAIT)));
        _run(abi.encodeCall(adapter.abdicate, (adapter.writeOff.selector)));
        bytes memory data = abi.encodeCall(adapter.writeOff, (p, PART));
        _submit(data);
        uint256 maturity = adapter.getExecutableAt(data);
        assertEq(maturity, vm.getBlockTimestamp() + WAIT, "an abdicated selector is still submitted");

        vm.warp(maturity - 1);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotExpired.selector);
        adapter.writeOff(p, PART);

        vm.warp(maturity);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAbdicated.selector);
        adapter.writeOff(p, PART);
        assertEq(adapter.getWrittenOffShares(p), 0, "nothing was written off at maturity");
    }

    function test_abdicate_ofAbdicateItselfRefusesEveryLaterAbdication() public {
        _run(abi.encodeCall(adapter.abdicate, (adapter.abdicate.selector)));
        assertTrue(adapter.isAbdicated(adapter.abdicate.selector), "abdicate is abdicated");

        _submit(abi.encodeCall(adapter.abdicate, (adapter.writeOff.selector)));
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAbdicated.selector);
        adapter.abdicate(adapter.writeOff.selector);
        assertFalse(adapter.isAbdicated(adapter.writeOff.selector), "the later abdication did not land");

        _run(abi.encodeCall(adapter.writeOff, (p, PART)));
        assertEq(adapter.getWrittenOffShares(p), PART, "the selector it would have abdicated still runs");
    }

    function _submit(bytes memory data) internal {
        vm.prank(curator);
        adapter.submit(data);
    }

    function _run(bytes memory data) internal {
        _submit(data);
        (bool ok,) = address(adapter).call(data);
        assertTrue(ok, "timelocked call failed");
    }
}
