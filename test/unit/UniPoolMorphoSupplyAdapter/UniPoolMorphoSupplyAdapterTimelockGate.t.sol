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

contract UniPoolMorphoSupplyAdapterTimelockGateTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant WAIT = 1 days;

    address internal curator = address(0xC04A);
    address internal stranger = makeAddr("stranger");

    MockMorphoVaultV2 internal vault;
    UniPoolMorphoSupplyAdapter internal adapter;
    IUniPoolPair internal p;
    uint128 internal counted;
    uint128 internal writtenOff;

    function setUp() public override {
        super.setUp();
        vault = new MockMorphoVaultV2(address(token0), curator);
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(makeAddr("vaultFactory")), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        p = IUniPoolPair(address(pair));
        token0.mint(address(vault), 1_000_000e18);
        vault.allocate(adapter, abi.encode(p), 10_000e18);
        _submitAndExecute(abi.encodeCall(adapter.writeOff, (p, adapter.getSupplyShares(p) / 2)));
        counted = adapter.getSupplyShares(p);
        writtenOff = adapter.getWrittenOffShares(p);
        assertGt(writtenOff, 0, "setup: nothing is written off");
    }

    function test_restore_notSubmittedRevertsDataNotTimelockedForAStrangerAndTheCurator() public {
        address[2] memory callers = [stranger, curator];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
            adapter.restore(p, writtenOff);
        }
    }

    function test_restore_submittedBeforeMaturityRevertsTimelockNotExpiredThenRunsOnceAtMaturity() public {
        _submitAndExecute(abi.encodeCall(adapter.increaseTimelock, (adapter.restore.selector, WAIT)));
        uint256 maturity = _submit(abi.encodeCall(adapter.restore, (p, writtenOff)));
        assertEq(maturity, vm.getBlockTimestamp() + WAIT, "setup: the restore waits for its timelock");

        vm.warp(maturity - 1);
        address[2] memory callers = [stranger, curator];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotExpired.selector);
            adapter.restore(p, writtenOff);
        }

        vm.warp(maturity);
        vm.prank(stranger);
        adapter.restore(p, writtenOff);
        assertEq(adapter.getWrittenOffShares(p), 0, "the matured restore moved every written-off share");
        assertEq(adapter.getSupplyShares(p), counted + writtenOff, "back into the count");

        vm.prank(curator);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.restore(p, writtenOff);
    }

    function test_increaseTimelock_notSubmittedRevertsDataNotTimelockedForAStrangerAndTheCurator() public {
        address[2] memory callers = [stranger, curator];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
            adapter.increaseTimelock(adapter.writeOff.selector, WAIT);
        }
    }

    function test_increaseTimelock_submittedBeforeMaturityRevertsTimelockNotExpiredThenRunsOnceAtMaturity() public {
        _submitAndExecute(abi.encodeCall(adapter.increaseTimelock, (adapter.increaseTimelock.selector, WAIT)));
        uint256 maturity = _submit(abi.encodeCall(adapter.increaseTimelock, (adapter.writeOff.selector, 2 * WAIT)));
        assertEq(maturity, vm.getBlockTimestamp() + WAIT, "setup: the increase waits for its own timelock");

        vm.warp(maturity - 1);
        address[2] memory callers = [stranger, curator];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotExpired.selector);
            adapter.increaseTimelock(adapter.writeOff.selector, 2 * WAIT);
        }

        vm.warp(maturity);
        vm.prank(stranger);
        adapter.increaseTimelock(adapter.writeOff.selector, 2 * WAIT);
        assertEq(adapter.getTimelock(adapter.writeOff.selector), 2 * WAIT, "the matured increase took effect");

        vm.prank(curator);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.increaseTimelock(adapter.writeOff.selector, 2 * WAIT);
    }

    function _submit(bytes memory data) internal returns (uint256 executableAt_) {
        vm.prank(curator);
        adapter.submit(data);
        executableAt_ = adapter.getExecutableAt(data);
    }

    function _submitAndExecute(bytes memory data) internal {
        _submit(data);
        (bool ok,) = address(adapter).call(data);
        assertTrue(ok, "timelocked call failed");
    }
}
