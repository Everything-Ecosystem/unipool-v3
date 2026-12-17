// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapterFactory } from "../../src/interfaces/IUniPoolMorphoSupplyAdapterFactory.sol";
import {
    deployUniPoolMorphoSupplyAdapterFactory,
    uniPoolMorphoSupplyAdapterCreationCode
} from "../utils/MorphoSupplyAdapter.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolMorphoSupplyAdapterFactorySetupAllowlistTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant MIN_TIMELOCK = 3 days;

    address internal vaultOwner = address(0x0A11);
    address internal vaultCurator = address(0xC04A);
    address internal gate = address(0x6A7E);
    address internal allocator = address(0xA110);
    address internal feeRecipient = address(0xFEE5);

    VaultV2Factory internal vaultFactory;
    UniPoolMorphoSupplyAdapterFactory internal adapterFactory;

    function setUp() public override {
        super.setUp();
        vaultFactory = new VaultV2Factory();
        adapterFactory = deployUniPoolMorphoSupplyAdapterFactory(
            factory, IMorphoVaultV2Factory(address(vaultFactory)), MIN_TIMELOCK
        );
    }

    function _predictVault(bytes32 salt) internal view returns (address vault_) {
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(type(VaultV2).creationCode, abi.encode(address(adapterFactory), address(token0)))
        );
        vault_ =
            vm.computeCreate2Address(keccak256(abi.encode(address(this), salt)), initCodeHash, address(vaultFactory));
    }

    function _predictAdapter(address vault) internal returns (address adapter_) {
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(uniPoolMorphoSupplyAdapterCreationCode(), abi.encode(vault, factory)));
        adapter_ = vm.computeCreate2Address(bytes32(0), initCodeHash, address(adapterFactory));
    }

    function _everyAdmittedCuratorCall(address adapter) internal view returns (bytes[] memory setup_) {
        bytes memory idData = abi.encode("this", adapter);
        setup_ = new bytes[](13);
        setup_[0] = abi.encodeCall(IMorphoVaultV2.setIsAllocator, (allocator, true));
        setup_[1] = abi.encodeCall(IMorphoVaultV2.setReceiveSharesGate, (gate));
        setup_[2] = abi.encodeCall(IMorphoVaultV2.setSendSharesGate, (gate));
        setup_[3] = abi.encodeCall(IMorphoVaultV2.setReceiveAssetsGate, (gate));
        setup_[4] = abi.encodeCall(IMorphoVaultV2.setSendAssetsGate, (gate));
        setup_[5] = abi.encodeCall(IMorphoVaultV2.setPerformanceFeeRecipient, (feeRecipient));
        setup_[6] = abi.encodeCall(IMorphoVaultV2.setPerformanceFee, (0.1e18));
        setup_[7] = abi.encodeCall(IMorphoVaultV2.setManagementFeeRecipient, (feeRecipient));
        setup_[8] = abi.encodeCall(IMorphoVaultV2.setManagementFee, (1e9));
        setup_[9] = abi.encodeCall(IMorphoVaultV2.increaseAbsoluteCap, (idData, 1e30));
        setup_[10] = abi.encodeCall(IMorphoVaultV2.increaseRelativeCap, (idData, VAULT_WAD));
        setup_[11] = abi.encodeCall(IMorphoVaultV2.setForceDeallocatePenalty, (adapter, 0.01e18));
        setup_[12] = abi.encodeCall(IMorphoVaultV2.increaseTimelock, (IMorphoVaultV2.setIsAllocator.selector, 5 days));
    }

    function test_createVault_admitsEveryCuratorSetupCallOnTheAllowlistAndRunsEachOnce() public {
        address adapter = _predictAdapter(_predictVault(bytes32(0)));
        bytes[] memory setup = _everyAdmittedCuratorCall(adapter);

        (IMorphoVaultV2 created,) =
            adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
        VaultV2 vault = VaultV2(address(created));

        assertTrue(vault.isAllocator(allocator), "setIsAllocator ran");
        assertEq(vault.receiveSharesGate(), gate, "setReceiveSharesGate ran");
        assertEq(vault.sendSharesGate(), gate, "setSendSharesGate ran");
        assertEq(vault.receiveAssetsGate(), gate, "setReceiveAssetsGate ran");
        assertEq(vault.sendAssetsGate(), gate, "setSendAssetsGate ran");
        assertEq(vault.performanceFeeRecipient(), feeRecipient, "setPerformanceFeeRecipient ran");
        assertEq(vault.performanceFee(), 0.1e18, "setPerformanceFee ran");
        assertEq(vault.managementFeeRecipient(), feeRecipient, "setManagementFeeRecipient ran");
        assertEq(vault.managementFee(), 1e9, "setManagementFee ran");
        assertEq(vault.absoluteCap(keccak256(abi.encode("this", adapter))), 1e30, "increaseAbsoluteCap ran");
        assertEq(vault.relativeCap(keccak256(abi.encode("this", adapter))), VAULT_WAD, "increaseRelativeCap ran");
        assertEq(vault.forceDeallocatePenalty(adapter), 0.01e18, "setForceDeallocatePenalty ran");
        assertEq(vault.timelock(IMorphoVaultV2.setIsAllocator.selector), 5 days, "increaseTimelock ran");
        for (uint256 i; i < setup.length; ++i) {
            assertEq(vault.executableAt(setup[i]), 0, "a setup call was left pending");
        }
    }

    function test_createVault_refusesASetupCallShorterThanASelector() public {
        bytes[2] memory short = [bytes(""), bytes(hex"e8a1b3")];
        bytes[] memory setup = new bytes[](1);
        for (uint256 i; i < short.length; ++i) {
            setup[0] = short[i];
            vm.expectPartialRevert(
                IUniPoolMorphoSupplyAdapterFactory.UniPoolMorphoSupplyAdapterFactorySetupCallRefused.selector
            );
            adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
        }
    }

    function test_createVault_refusedAfterAdmittedSetupCallsLeavesNoVaultAndNoRegistration() public {
        address vault = _predictVault(bytes32(0));
        address adapter = _predictAdapter(vault);
        bytes[] memory admitted = _everyAdmittedCuratorCall(adapter);
        bytes[] memory setup = new bytes[](admitted.length + 1);
        for (uint256 i; i < admitted.length; ++i) {
            setup[i] = admitted[i];
        }
        setup[admitted.length] = abi.encodeCall(IMorphoVaultV2.removeAdapter, (adapter));

        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolMorphoSupplyAdapterFactory.UniPoolMorphoSupplyAdapterFactorySetupCallRefused.selector,
                IMorphoVaultV2.removeAdapter.selector
            )
        );
        adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);

        setup[admitted.length] = abi.encodeCall(IMorphoVaultV2.setName, ("after the refusal"));
        (IMorphoVaultV2 created,) =
            adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
        assertEq(address(created), vault, "the same salt creates the vault once the refused call is gone");
    }
}
