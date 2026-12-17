// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolMorphoSupplyAdapter } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { UniPoolPairSupplyExitDriver } from "../../integration/UniPoolPairSupplyExitDriver.t.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../../utils/MorphoSupplyAdapter.sol";
import { MockMorphoVaultV2 } from "./MockMorphoVaultV2.sol";

contract UniPoolMorphoSupplyAdapterTimelockBoundsTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant WAIT = 1 days;

    address internal curator = address(0xC04A);
    address internal stranger = makeAddr("stranger");

    MockMorphoVaultV2 internal vault;
    UniPoolMorphoSupplyAdapter internal adapter;
    bytes4 internal target;

    function setUp() public override {
        super.setUp();
        vault = new MockMorphoVaultV2(address(token0), curator);
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(makeAddr("vaultFactory")), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        target = adapter.abdicate.selector;
        _submitAndExecute(abi.encodeCall(adapter.increaseTimelock, (target, WAIT)));
        assertEq(adapter.getTimelock(target), WAIT, "setup: the target selector waits");
    }

    function test_decreaseTimelock_ofItsOwnSelectorRevertsAutomaticallyTimelocked() public {
        bytes4 own = adapter.decreaseTimelock.selector;
        _submit(abi.encodeCall(adapter.decreaseTimelock, (own, 0)));

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAutomaticallyTimelocked.selector);
        adapter.decreaseTimelock(own, 0);
    }

    function test_increaseTimelock_toTheCurrentDurationIsAcceptedWhereOneLessRevertsNotIncreasing() public {
        _submit(abi.encodeCall(adapter.increaseTimelock, (target, WAIT - 1)));
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotIncreasing.selector);
        adapter.increaseTimelock(target, WAIT - 1);

        _submit(abi.encodeCall(adapter.increaseTimelock, (target, WAIT)));
        adapter.increaseTimelock(target, WAIT);
        assertEq(adapter.getTimelock(target), WAIT, "the equal duration stands");
    }

    function test_decreaseTimelock_toTheCurrentDurationIsAcceptedWhereOneMoreRevertsNotDecreasing() public {
        _submit(abi.encodeCall(adapter.decreaseTimelock, (target, WAIT + 1)));
        vm.warp(vm.getBlockTimestamp() + WAIT);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotDecreasing.selector);
        adapter.decreaseTimelock(target, WAIT + 1);

        _submit(abi.encodeCall(adapter.decreaseTimelock, (target, WAIT)));
        vm.warp(vm.getBlockTimestamp() + WAIT);
        adapter.decreaseTimelock(target, WAIT);
        assertEq(adapter.getTimelock(target), WAIT, "the equal duration stands");
    }

    function test_revoke_byTheCuratorClearsThePendingSubmissionWhereAStrangerIsRefused() public {
        bytes memory data = abi.encodeCall(adapter.abdicate, (target));
        _submit(data);

        vm.prank(stranger);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterUnauthorized.selector);
        adapter.revoke(data);

        vm.prank(curator);
        adapter.revoke(data);
        assertEq(adapter.getExecutableAt(data), 0, "the submission is cleared");

        vm.warp(vm.getBlockTimestamp() + WAIT);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.abdicate(target);
    }

    function _submit(bytes memory data) internal {
        vm.prank(curator);
        adapter.submit(data);
    }

    function _submitAndExecute(bytes memory data) internal {
        _submit(data);
        (bool ok,) = address(adapter).call(data);
        assertTrue(ok, "timelocked call failed");
    }
}
