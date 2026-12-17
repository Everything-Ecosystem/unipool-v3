// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";

import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolMorphoSupplyAdapterFactory } from "../../src/interfaces/IUniPoolMorphoSupplyAdapterFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    deployUniPoolMorphoSupplyAdapterFactory,
    uniPoolMorphoSupplyAdapterCreationCode
} from "../utils/MorphoSupplyAdapter.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { IVaultV2 } from "../vendor/morpho-vault-v2/interfaces/IVaultV2.sol";
import { MAX_MAX_RATE, WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { ErrorsLib } from "../vendor/morpho-vault-v2/libraries/ErrorsLib.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolMorphoSupplyAdapterFactoryVaultV2Test is UniPoolPairSupplyExitDriver {
    uint256 internal constant MIN_TIMELOCK = 3 days;

    address internal vaultOwner = address(0x0A11);
    address internal vaultCurator = address(0xC04A);
    address internal allocator = address(0xA110);
    address internal sentinel = address(0x5E47);
    address internal feeRecipient = address(0xFEE5);
    address internal depositor = address(0xDE90);

    VaultV2Factory internal vaultFactory;
    UniPoolMorphoSupplyAdapterFactory internal adapterFactory;
    IUniPoolPair internal p;

    function setUp() public override {
        super.setUp();
        vaultFactory = new VaultV2Factory();
        adapterFactory = deployUniPoolMorphoSupplyAdapterFactory(
            factory, IMorphoVaultV2Factory(address(vaultFactory)), MIN_TIMELOCK
        );
        p = IUniPoolPair(address(pair));
        token0.mint(depositor, 1_000_000e18);
        vm.prank(depositor);
        token0.approve(address(_predictVault(address(this), bytes32(0))), type(uint256).max);
    }

    function _predictVault(address caller, bytes32 salt) internal view returns (address vault) {
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(type(VaultV2).creationCode, abi.encode(address(adapterFactory), address(token0)))
        );
        vault = vm.computeCreate2Address(keccak256(abi.encode(caller, salt)), initCodeHash, address(vaultFactory));
    }

    function _predictAdapter(address vault) internal returns (address adapter) {
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(uniPoolMorphoSupplyAdapterCreationCode(), abi.encode(vault, factory)));
        adapter = vm.computeCreate2Address(bytes32(0), initCodeHash, address(adapterFactory));
    }

    function _create(bytes32 salt, bytes[] memory setup)
        internal
        returns (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter)
    {
        (IMorphoVaultV2 v, IUniPoolMorphoSupplyAdapter a) =
            adapterFactory.createVault(address(token0), salt, vaultOwner, vaultCurator, setup);
        vault = VaultV2(address(v));
        adapter = UniPoolMorphoSupplyAdapter(address(a));
    }

    function _create() internal returns (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) {
        return _create(bytes32(0), new bytes[](0));
    }

    function _fullSetup(address adapter) internal view returns (bytes[] memory setup) {
        bytes[3] memory idData = [
            abi.encode("this", adapter),
            abi.encode("collateralToken", address(token1)),
            abi.encode("this/pair", adapter, p)
        ];
        setup = new bytes[](12);
        setup[0] = abi.encodeCall(IMorphoVaultV2.setIsSentinel, (sentinel, true));
        setup[1] = abi.encodeCall(IMorphoVaultV2.setName, ("UniPool token0"));
        setup[2] = abi.encodeCall(IMorphoVaultV2.setSymbol, ("upT0"));
        setup[3] = abi.encodeCall(IMorphoVaultV2.setIsAllocator, (allocator, true));
        for (uint256 i; i < 3; ++i) {
            setup[4 + 2 * i] = abi.encodeCall(IMorphoVaultV2.increaseAbsoluteCap, (idData[i], type(uint128).max));
            setup[5 + 2 * i] = abi.encodeCall(IMorphoVaultV2.increaseRelativeCap, (idData[i], VAULT_WAD));
        }
        setup[10] = abi.encodeCall(IMorphoVaultV2.setPerformanceFeeRecipient, (feeRecipient));
        setup[11] = abi.encodeCall(IMorphoVaultV2.setPerformanceFee, (0.1e18));
    }

    function _flooredSelectors() internal pure returns (bytes4[14] memory selectors) {
        selectors = [
            IMorphoVaultV2.setIsAllocator.selector,
            IMorphoVaultV2.setReceiveSharesGate.selector,
            IMorphoVaultV2.setSendSharesGate.selector,
            IMorphoVaultV2.setReceiveAssetsGate.selector,
            IMorphoVaultV2.setSendAssetsGate.selector,
            IMorphoVaultV2.removeAdapter.selector,
            IMorphoVaultV2.abdicate.selector,
            IMorphoVaultV2.setPerformanceFee.selector,
            IMorphoVaultV2.setManagementFee.selector,
            IMorphoVaultV2.setPerformanceFeeRecipient.selector,
            IMorphoVaultV2.setManagementFeeRecipient.selector,
            IMorphoVaultV2.increaseAbsoluteCap.selector,
            IMorphoVaultV2.increaseRelativeCap.selector,
            IMorphoVaultV2.setForceDeallocatePenalty.selector
        ];
    }

    function _curatorExec(VaultV2 vault, bytes memory data) internal returns (bool ok, bytes memory ret) {
        vm.prank(vaultCurator);
        vault.submit(data);
        (ok, ret) = address(vault).call(data);
    }

    function test_createVault_deploysAtThePredictedAddressesAndEmits() public {
        address expectedVault = _predictVault(address(this), bytes32(0));
        address expectedAdapter = _predictAdapter(expectedVault);

        vm.expectEmit(address(adapterFactory));
        emit IUniPoolMorphoSupplyAdapterFactory.CreateAdapter(expectedVault, expectedAdapter);
        vm.expectEmit(address(adapterFactory));
        emit IUniPoolMorphoSupplyAdapterFactory.CreateVault(
            expectedVault, expectedAdapter, address(token0), vaultOwner, vaultCurator
        );
        (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) = _create();

        assertEq(address(vault), expectedVault);
        assertEq(address(adapter), expectedAdapter);
        assertTrue(vaultFactory.isVaultV2(address(vault)));
        assertEq(vault.asset(), address(token0));
    }

    function test_createVault_locksTheVaultToItsOwnAdapter() public {
        (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) = _create();

        assertEq(vault.adapterRegistry(), address(adapterFactory));
        assertTrue(vault.abdicated(IMorphoVaultV2.setAdapterRegistry.selector));
        assertEq(vault.adaptersLength(), 1);
        assertEq(vault.adapters(0), address(adapter));
        assertTrue(adapterFactory.isVault(address(vault)));
        assertTrue(adapterFactory.isAdapter(address(adapter)));
        assertEq(address(adapterFactory.getAdapter(IMorphoVaultV2(address(vault)))), address(adapter));
        assertEq(address(adapter.getParentVault()), address(vault));
    }

    function test_createVault_handsTheRolesOver() public {
        (VaultV2 vault,) = _create();

        assertEq(vault.owner(), vaultOwner);
        assertEq(vault.curator(), vaultCurator);
        assertFalse(vault.isSentinel(address(adapterFactory)));
        assertFalse(vault.isAllocator(address(adapterFactory)));
    }

    function test_createVault_floorsEveryTimelockThatCanCostADepositor() public {
        (VaultV2 vault,) = _create();

        bytes4[14] memory selectors = _flooredSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            assertEq(vault.timelock(selectors[i]), MIN_TIMELOCK);
        }
        assertEq(vault.timelock(IMorphoVaultV2.increaseTimelock.selector), 0);
        assertEq(vault.timelock(IMorphoVaultV2.addAdapter.selector), 0);
    }

    function test_createVault_keepsASetupTimelockAboveTheFloor() public {
        bytes[] memory setup = new bytes[](1);
        setup[0] = abi.encodeCall(IMorphoVaultV2.increaseTimelock, (IMorphoVaultV2.setIsAllocator.selector, 7 days));
        (VaultV2 vault,) = _create(bytes32(0), setup);

        assertEq(vault.timelock(IMorphoVaultV2.setIsAllocator.selector), 7 days);
        assertEq(vault.timelock(IMorphoVaultV2.setSendSharesGate.selector), MIN_TIMELOCK);
    }

    function test_createVault_runsTheSetupBeforeTheFloorAndLeavesNothingPending() public {
        address adapterAddress = _predictAdapter(_predictVault(address(this), bytes32(0)));
        bytes[] memory setup = _fullSetup(adapterAddress);
        (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) = _create(bytes32(0), setup);

        assertEq(address(adapter), adapterAddress);
        assertTrue(vault.isSentinel(sentinel));
        assertEq(vault.name(), "UniPool token0");
        assertEq(vault.symbol(), "upT0");
        assertTrue(vault.isAllocator(allocator));
        bytes32[] memory ids = adapter.getIds(p);
        for (uint256 i; i < ids.length; ++i) {
            assertEq(vault.absoluteCap(ids[i]), type(uint128).max);
            assertEq(vault.relativeCap(ids[i]), VAULT_WAD);
        }
        assertEq(vault.performanceFeeRecipient(), feeRecipient);
        assertEq(vault.performanceFee(), 0.1e18);
        for (uint256 i; i < setup.length; ++i) {
            assertEq(vault.executableAt(setup[i]), 0);
        }
    }

    function test_createVault_refusesASetupCallOutsideTheAllowlist() public {
        address someone = address(0xBEEF);
        bytes[] memory refused = new bytes[](13);
        refused[0] =
            abi.encodeCall(IMorphoVaultV2.submit, (abi.encodeCall(IMorphoVaultV2.setIsAllocator, (someone, true))));
        refused[1] = abi.encodeCall(IVaultV2.multicall, (new bytes[](0)));
        refused[2] = abi.encodeCall(IVaultV2.revoke, (""));
        refused[3] = abi.encodeCall(IMorphoVaultV2.setOwner, (someone));
        refused[4] = abi.encodeCall(IMorphoVaultV2.setCurator, (someone));
        refused[5] = abi.encodeCall(IMorphoVaultV2.addAdapter, (someone));
        refused[6] = abi.encodeCall(IMorphoVaultV2.removeAdapter, (someone));
        refused[7] = abi.encodeCall(IMorphoVaultV2.abdicate, (IMorphoVaultV2.removeAdapter.selector));
        refused[8] = abi.encodeCall(IMorphoVaultV2.setAdapterRegistry, (address(0)));
        refused[9] = abi.encodeCall(IVaultV2.decreaseTimelock, (IMorphoVaultV2.setIsAllocator.selector, 0));
        refused[10] = abi.encodeCall(IVaultV2.decreaseAbsoluteCap, ("", 0));
        refused[11] = abi.encodeCall(IVaultV2.allocate, (someone, "", 0));
        refused[12] = abi.encodeCall(IVaultV2.setLiquidityAdapterAndData, (someone, ""));

        bytes[] memory setup = new bytes[](1);
        for (uint256 i; i < refused.length; ++i) {
            setup[0] = refused[i];
            vm.expectRevert(
                abi.encodeWithSelector(
                    IUniPoolMorphoSupplyAdapterFactory.UniPoolMorphoSupplyAdapterFactorySetupCallRefused.selector,
                    bytes4(refused[i])
                )
            );
            adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
        }
    }

    function test_createVault_setsTheMaxRateAsAPassingAllocator() public {
        bytes[] memory setup = new bytes[](1);
        setup[0] = abi.encodeCall(IMorphoVaultV2.setMaxRate, (MAX_MAX_RATE));
        (VaultV2 vault,) = _create(bytes32(0), setup);

        assertEq(vault.maxRate(), MAX_MAX_RATE);
        assertFalse(vault.isAllocator(address(adapterFactory)));
        assertEq(vault.timelock(IMorphoVaultV2.setIsAllocator.selector), MIN_TIMELOCK);
    }

    function test_createVault_refusesTheMaxRateOnceSetupDelaysAllocators() public {
        bytes[] memory setup = new bytes[](2);
        setup[0] = abi.encodeCall(IMorphoVaultV2.increaseTimelock, (IMorphoVaultV2.setIsAllocator.selector, 1 days));
        setup[1] = abi.encodeCall(IMorphoVaultV2.setMaxRate, (MAX_MAX_RATE));

        vm.expectRevert(ErrorsLib.TimelockNotExpired.selector);
        _create(bytes32(0), setup);
    }

    function test_createVault_seedsADepositTheCallerFunds() public {
        address dead = 0x000000000000000000000000000000000000dEaD;
        token0.mint(address(this), 1e9);
        token0.approve(address(adapterFactory), 1e9);
        bytes[] memory setup = new bytes[](1);
        setup[0] = abi.encodeCall(IERC4626.deposit, (1e9, dead));
        (VaultV2 vault,) = _create(bytes32(0), setup);

        assertEq(vault.totalAssets(), 1e9);
        assertGt(vault.balanceOf(dead), 0);
        assertEq(vault.balanceOf(dead), vault.totalSupply());
        assertEq(token0.balanceOf(address(this)), 0);
        assertEq(token0.balanceOf(address(adapterFactory)), 0);
        assertEq(token0.allowance(address(adapterFactory), address(vault)), 0);
    }

    function test_createVault_floorsTheAdapterWriteOffRestoreAndAbdicate() public {
        (, UniPoolMorphoSupplyAdapter adapter) = _create();

        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.writeOff.selector), MIN_TIMELOCK);
        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.restore.selector), MIN_TIMELOCK);
        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.abdicate.selector), MIN_TIMELOCK);
        assertEq(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.increaseTimelock.selector), 0);

        bytes memory data = abi.encodeCall(IUniPoolMorphoSupplyAdapter.writeOff, (p, 0));
        vm.prank(vaultCurator);
        adapter.submit(data);
        assertEq(adapter.getExecutableAt(data), vm.getBlockTimestamp() + MIN_TIMELOCK);
    }

    function test_createVault_bubblesTheRevertOfAFailingSetupCall() public {
        bytes[] memory setup = new bytes[](1);
        setup[0] = abi.encodeCall(IMorphoVaultV2.setPerformanceFee, (0.1e18));

        vm.expectRevert(ErrorsLib.FeeInvariantBroken.selector);
        _create(bytes32(0), setup);
    }

    function test_createVault_givesEachCallerItsOwnSaltSpace() public {
        (VaultV2 vault,) = _create();
        vm.prank(address(0xBEEF));
        (IMorphoVaultV2 otherVault,) =
            adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, new bytes[](0));

        assertEq(address(otherVault), _predictVault(address(0xBEEF), bytes32(0)));
        assertTrue(address(otherVault) != address(vault));
        assertTrue(adapterFactory.isVault(address(otherVault)));
    }

    function test_createVault_revertsOnZeroOwnerOrCurator() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapterFactory.UniPoolMorphoSupplyAdapterFactoryZeroAddress.selector);
        adapterFactory.createVault(address(token0), bytes32(0), address(0), vaultCurator, new bytes[](0));
        vm.expectRevert(IUniPoolMorphoSupplyAdapterFactory.UniPoolMorphoSupplyAdapterFactoryZeroAddress.selector);
        adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, address(0), new bytes[](0));
    }

    function test_lockedVault_refusesAnotherVaultsAdapter() public {
        (VaultV2 vault,) = _create(bytes32(0), new bytes[](0));
        (, UniPoolMorphoSupplyAdapter otherAdapter) = _create(bytes32(uint256(1)), new bytes[](0));

        (bool ok, bytes memory ret) =
            _curatorExec(vault, abi.encodeCall(IMorphoVaultV2.addAdapter, (address(otherAdapter))));
        assertFalse(ok);
        assertEq(bytes4(ret), ErrorsLib.NotInAdapterRegistry.selector);
        assertEq(vault.adaptersLength(), 1);
    }

    function test_lockedVault_refusesAnAdapterRegistryChange() public {
        (VaultV2 vault,) = _create();

        (bool ok, bytes memory ret) =
            _curatorExec(vault, abi.encodeCall(IMorphoVaultV2.setAdapterRegistry, (address(0))));
        assertFalse(ok);
        assertEq(bytes4(ret), ErrorsLib.Abdicated.selector);
        assertEq(vault.adapterRegistry(), address(adapterFactory));
    }

    function test_lockedVault_holdsAFlooredChangeForTheFloor() public {
        (VaultV2 vault,) = _create();
        bytes memory data = abi.encodeCall(IMorphoVaultV2.setIsAllocator, (allocator, true));

        (bool ok, bytes memory ret) = _curatorExec(vault, data);
        assertFalse(ok);
        assertEq(bytes4(ret), ErrorsLib.TimelockNotExpired.selector);

        vm.warp(vm.getBlockTimestamp() + MIN_TIMELOCK);
        (ok,) = address(vault).call(data);
        assertTrue(ok);
        assertTrue(vault.isAllocator(allocator));
    }

    function test_lockedVault_reAddsItsOwnAdapterAfterARemoval() public {
        (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) = _create();
        bytes memory removal = abi.encodeCall(IMorphoVaultV2.removeAdapter, (address(adapter)));
        vm.prank(vaultCurator);
        vault.submit(removal);
        vm.warp(vm.getBlockTimestamp() + MIN_TIMELOCK);
        (bool ok,) = address(vault).call(removal);
        assertTrue(ok);
        assertEq(vault.adaptersLength(), 0);

        (ok,) = _curatorExec(vault, abi.encodeCall(IMorphoVaultV2.addAdapter, (address(adapter))));
        assertTrue(ok);
        assertEq(vault.adapters(0), address(adapter));
    }

    /// forge-config: default.isolate = true
    function test_lockedVault_letsADepositorExitThroughForceDeallocateInOneMulticall() public {
        address adapterAddress = _predictAdapter(_predictVault(address(this), bytes32(0)));
        (VaultV2 vault, UniPoolMorphoSupplyAdapter adapter) = _create(bytes32(0), _fullSetup(adapterAddress));
        vm.prank(depositor);
        vault.deposit(100_000e18, depositor);
        vm.prank(allocator);
        vault.allocate(address(adapter), abi.encode(p), 100_000e18);
        assertEq(token0.balanceOf(address(vault)), 0);

        bytes[] memory exit = new bytes[](2);
        exit[0] = abi.encodeCall(vault.forceDeallocate, (address(adapter), abi.encode(p), 40_000e18, depositor));
        exit[1] = abi.encodeCall(vault.withdraw, (40_000e18, depositor, depositor));
        uint256 walletBefore = token0.balanceOf(depositor);
        vm.prank(depositor);
        vault.multicall(exit);

        assertEq(token0.balanceOf(depositor) - walletBefore, 40_000e18);
    }
}
