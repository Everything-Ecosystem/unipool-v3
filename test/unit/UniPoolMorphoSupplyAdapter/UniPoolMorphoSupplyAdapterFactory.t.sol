// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolMorphoSupplyAdapterFactory } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolMorphoSupplyAdapterFactory } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapterFactory.sol";
import { UniPoolPairFillFixture } from "../../integration/UniPoolPairFillFixture.t.sol";
import {
    deployUniPoolMorphoSupplyAdapterFactory,
    uniPoolMorphoSupplyAdapterCreationCode
} from "../../utils/MorphoSupplyAdapter.sol";
import { MockMorphoVaultV2 } from "./MockMorphoVaultV2.sol";

contract UniPoolMorphoSupplyAdapterFactoryTest is UniPoolPairFillFixture {
    UniPoolMorphoSupplyAdapterFactory internal adapterFactory;
    IMorphoVaultV2Factory internal vaultFactory;
    IMorphoVaultV2 internal vault;

    function setUp() public override {
        super.setUp();
        vaultFactory = IMorphoVaultV2Factory(makeAddr("vaultFactory"));
        adapterFactory = deployUniPoolMorphoSupplyAdapterFactory(factory, vaultFactory, 3 days);
        vault = IMorphoVaultV2(address(new MockMorphoVaultV2(address(token0), address(this))));
    }

    function test_constructor_revertsOnZeroUniPoolFactory() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapterFactory.UniPoolMorphoSupplyAdapterFactoryZeroAddress.selector);
        deployUniPoolMorphoSupplyAdapterFactory(IUniPoolFactory(address(0)), vaultFactory, 3 days);
    }

    function test_constructor_revertsOnZeroVaultFactory() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapterFactory.UniPoolMorphoSupplyAdapterFactoryZeroAddress.selector);
        deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(0)), 3 days);
    }

    function test_constructor_recordsTheVaultFactoryAndTheTimelockFloor() public view {
        assertEq(address(adapterFactory.getVaultFactory()), address(vaultFactory));
        assertEq(adapterFactory.getMinTimelock(), 3 days);
    }

    function test_createAdapter_deploysDeterministicallyAndRegisters() public {
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(uniPoolMorphoSupplyAdapterCreationCode(), abi.encode(vault, factory)));
        address expected = vm.computeCreate2Address(bytes32(0), initCodeHash, address(adapterFactory));

        vm.expectEmit(address(adapterFactory));
        emit IUniPoolMorphoSupplyAdapterFactory.CreateAdapter(address(vault), expected);
        IUniPoolMorphoSupplyAdapter adapter = adapterFactory.createAdapter(vault);

        assertEq(address(adapter), expected);
        assertTrue(adapterFactory.isAdapter(address(adapter)));
        assertFalse(adapterFactory.isVault(address(vault)));
        assertEq(address(adapterFactory.getAdapter(vault)), address(adapter));
        assertEq(address(adapterFactory.getUniPoolFactory()), address(factory));
        assertEq(adapter.getFactory(), address(adapterFactory));
        assertEq(address(adapter.getParentVault()), address(vault));
        assertEq(address(adapter.getAsset()), address(token0));
        assertEq(address(adapter.getUniPoolFactory()), address(factory));
    }

    function test_createAdapter_revertsWhenTheVaultAlreadyHasOne() public {
        adapterFactory.createAdapter(vault);
        vm.expectRevert();
        adapterFactory.createAdapter(vault);
    }

    function test_createAdapter_revertsOnZeroVault() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterZeroAddress.selector);
        adapterFactory.createAdapter(IMorphoVaultV2(address(0)));
    }

    function test_isAdapter_isFalseForForeignAccounts() public view {
        assertFalse(adapterFactory.isAdapter(address(this)));
        assertEq(address(adapterFactory.getAdapter(vault)), address(0));
    }

    function test_isInRegistry_admitsOnlyTheCallingVaultsOwnAdapter() public {
        IMorphoVaultV2 otherVault = IMorphoVaultV2(address(new MockMorphoVaultV2(address(token0), address(this))));
        IUniPoolMorphoSupplyAdapter adapter = adapterFactory.createAdapter(vault);
        IUniPoolMorphoSupplyAdapter otherAdapter = adapterFactory.createAdapter(otherVault);

        vm.startPrank(address(vault));
        assertTrue(adapterFactory.isInRegistry(address(adapter)));
        assertFalse(adapterFactory.isInRegistry(address(otherAdapter)));
        assertFalse(adapterFactory.isInRegistry(address(0)));
        vm.stopPrank();

        assertFalse(adapterFactory.isInRegistry(address(adapter)));
        assertFalse(adapterFactory.isInRegistry(address(0)));
    }
}
