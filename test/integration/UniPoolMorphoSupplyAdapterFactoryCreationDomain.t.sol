// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";

import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolMorphoSupplyAdapterFactory } from "../../src/interfaces/IUniPoolMorphoSupplyAdapterFactory.sol";
import {
    deployUniPoolMorphoSupplyAdapterFactory,
    uniPoolMorphoSupplyAdapterCreationCode
} from "../utils/MorphoSupplyAdapter.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolMorphoSupplyAdapterFactoryCreationDomainTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant MIN_TIMELOCK = 3 days;
    uint256 internal constant FLOORED = 14;

    address internal vaultOwner = address(0x0A11);
    address internal vaultCurator = address(0xC04A);

    VaultV2Factory internal vaultFactory;
    UniPoolMorphoSupplyAdapterFactory internal adapterFactory;

    function setUp() public override {
        super.setUp();
        vaultFactory = new VaultV2Factory();
        adapterFactory = _newAdapterFactory(MIN_TIMELOCK);
    }

    function _newAdapterFactory(uint256 floor) internal returns (UniPoolMorphoSupplyAdapterFactory factory_) {
        factory_ = deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(vaultFactory)), floor);
    }

    function _flooredSelectors() internal pure returns (bytes4[FLOORED] memory selectors_) {
        selectors_ = [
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

    function _isOnTheAllowlist(bytes4 selector) internal pure returns (bool allowed_) {
        if (
            selector == IMorphoVaultV2.setIsSentinel.selector || selector == IMorphoVaultV2.setName.selector
                || selector == IMorphoVaultV2.setSymbol.selector || selector == IMorphoVaultV2.setMaxRate.selector
                || selector == IERC4626.deposit.selector || selector == IMorphoVaultV2.increaseTimelock.selector
        ) return true;
        if (selector == IMorphoVaultV2.removeAdapter.selector || selector == IMorphoVaultV2.abdicate.selector) {
            return false;
        }
        bytes4[FLOORED] memory floored = _flooredSelectors();
        for (uint256 i; i < FLOORED; ++i) {
            if (floored[i] == selector) return true;
        }
    }

    function _predictVault(UniPoolMorphoSupplyAdapterFactory from, address caller, bytes32 salt)
        internal
        view
        returns (address vault_)
    {
        bytes32 initCodeHash =
            keccak256(abi.encodePacked(type(VaultV2).creationCode, abi.encode(address(from), address(token0))));
        vault_ = vm.computeCreate2Address(keccak256(abi.encode(caller, salt)), initCodeHash, address(vaultFactory));
    }

    function _predictAdapter(UniPoolMorphoSupplyAdapterFactory from, address vault)
        internal
        returns (address adapter_)
    {
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(uniPoolMorphoSupplyAdapterCreationCode(), abi.encode(vault, factory))
        );
        adapter_ = vm.computeCreate2Address(bytes32(0), initCodeHash, address(from));
    }

    function _assertFloored(
        VaultV2 vault,
        IUniPoolMorphoSupplyAdapter adapter,
        uint256 floor,
        uint256 raisedIndex,
        uint256 raised
    ) internal view {
        bytes4[FLOORED] memory selectors = _flooredSelectors();
        for (uint256 i; i < FLOORED; ++i) {
            if (i == raisedIndex && raised > floor) {
                assertEq(vault.timelock(selectors[i]), raised, "a higher setup timelock was not kept");
            } else {
                assertGe(vault.timelock(selectors[i]), floor, "a floored vault selector is under its floor");
            }
        }
        assertEq(vault.timelock(IMorphoVaultV2.increaseTimelock.selector), 0, "increaseTimelock stays instant");
        assertEq(vault.timelock(IMorphoVaultV2.addAdapter.selector), 0, "addAdapter stays instant");
        assertGe(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.writeOff.selector), floor, "adapter writeOff");
        assertGe(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.restore.selector), floor, "adapter restore");
        assertGe(adapter.getTimelock(IUniPoolMorphoSupplyAdapter.abdicate.selector), floor, "adapter abdicate");
        assertEq(
            adapter.getTimelock(IUniPoolMorphoSupplyAdapter.increaseTimelock.selector),
            0,
            "the adapter's increaseTimelock stays instant"
        );
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_createVault_refusesEverySetupSelectorOffTheAllowlist(bytes4 selector, bytes calldata tail)
        public
    {
        vm.assume(!_isOnTheAllowlist(selector));
        bytes[] memory setup = new bytes[](1);
        setup[0] = bytes.concat(selector, tail);

        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolMorphoSupplyAdapterFactory.UniPoolMorphoSupplyAdapterFactorySetupCallRefused.selector, selector
            )
        );
        adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_createVault_floorsEveryTimelockAtTheMinimumOrTheHigherOneSetupSet(
        uint256 floor,
        uint256 raised,
        uint256 raisedIndex
    ) public {
        floor = bound(floor, 0, 3650 days);
        raised = bound(raised, 0, 2 * floor + 1 days);
        raisedIndex = bound(raisedIndex, 0, FLOORED - 1);
        UniPoolMorphoSupplyAdapterFactory from = _newAdapterFactory(floor);
        bytes[] memory setup = new bytes[](1);
        setup[0] = abi.encodeCall(IMorphoVaultV2.increaseTimelock, (_flooredSelectors()[raisedIndex], raised));

        (IMorphoVaultV2 created, IUniPoolMorphoSupplyAdapter adapter) =
            from.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);

        _assertFloored(VaultV2(address(created)), adapter, floor, raisedIndex, raised);
        assertEq(VaultV2(address(created)).executableAt(setup[0]), 0, "the setup call was left pending");
        assertEq(from.getMinTimelock(), floor, "the factory reports its floor");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_createVault_landsAtTheAddressesItsCallerAndSaltDeriveAndHandsTheRolesOver(
        address caller,
        bytes32 salt,
        address owner,
        address curator
    ) public {
        vm.assume(owner != address(0) && curator != address(0));
        address expectedVault = _predictVault(adapterFactory, caller, salt);
        address expectedAdapter = _predictAdapter(adapterFactory, expectedVault);
        vm.assume(expectedVault.code.length == 0);

        vm.prank(caller);
        (IMorphoVaultV2 created, IUniPoolMorphoSupplyAdapter adapter) =
            adapterFactory.createVault(address(token0), salt, owner, curator, new bytes[](0));
        VaultV2 vault = VaultV2(address(created));

        assertEq(address(vault), expectedVault, "the vault is off its caller-and-salt address");
        assertEq(address(adapter), expectedAdapter, "the adapter is off its vault-derived address");
        assertEq(vault.owner(), owner, "the owner was not handed over");
        assertEq(vault.curator(), curator, "the curator was not handed over");
        assertFalse(vault.isAllocator(address(adapterFactory)), "the factory kept the allocator role");
        assertTrue(adapterFactory.isVault(address(vault)), "the vault is not registered");
        assertTrue(adapterFactory.isAdapter(address(adapter)), "the adapter is not registered");
        assertEq(address(adapterFactory.getAdapter(created)), address(adapter), "the registry names another adapter");
        assertEq(vault.adaptersLength(), 1, "the vault holds other than its own adapter");
        assertEq(vault.adapters(0), address(adapter), "the vault's adapter is another one");
        assertEq(vault.adapterRegistry(), address(adapterFactory), "the registry is not the factory");
        assertTrue(vault.abdicated(IMorphoVaultV2.setAdapterRegistry.selector), "the registry can still move");
        _assertFloored(vault, adapter, MIN_TIMELOCK, FLOORED, 0);
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_isInRegistry_isTrueOnlyForTheCallingVaultsOwnAdapter(address caller, address account) public {
        (IMorphoVaultV2 first, IUniPoolMorphoSupplyAdapter firstAdapter) =
            adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, new bytes[](0));
        (IMorphoVaultV2 second, IUniPoolMorphoSupplyAdapter secondAdapter) =
            adapterFactory.createVault(address(token0), bytes32(uint256(1)), vaultOwner, vaultCurator, new bytes[](0));
        address[4] memory callers = [caller, address(first), address(second), caller];
        address[4] memory accounts = [account, account, address(firstAdapter), address(secondAdapter)];

        for (uint256 i; i < callers.length; ++i) {
            address own = address(adapterFactory.getAdapter(IMorphoVaultV2(callers[i])));
            vm.prank(callers[i]);
            assertEq(
                adapterFactory.isInRegistry(accounts[i]),
                own != address(0) && own == accounts[i],
                "the registry answered for an adapter that is not the calling vault's own"
            );
        }
        vm.prank(address(first));
        assertTrue(adapterFactory.isInRegistry(address(firstAdapter)), "a vault's own adapter is refused");
        vm.prank(address(first));
        assertFalse(adapterFactory.isInRegistry(address(secondAdapter)), "another vault's adapter is admitted");
    }

    function test_createVault_withAFloorOfOneSecondRaisesEveryFlooredTimelockToAtLeastOneSecond() public {
        UniPoolMorphoSupplyAdapterFactory from = _newAdapterFactory(1);
        (IMorphoVaultV2 created, IUniPoolMorphoSupplyAdapter adapter) =
            from.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, new bytes[](0));

        _assertFloored(VaultV2(address(created)), adapter, 1, FLOORED, 0);
    }

    function test_createVault_aSetupRaiseOneSecondAboveTheFloorIsKeptAndOneAtTheFloorStaysAtLeastTheFloor() public {
        bytes4 raisedSelector = _flooredSelectors()[7];
        bytes4 atFloorSelector = _flooredSelectors()[8];
        bytes[] memory setup = new bytes[](2);
        setup[0] = abi.encodeCall(IMorphoVaultV2.increaseTimelock, (raisedSelector, MIN_TIMELOCK + 1));
        setup[1] = abi.encodeCall(IMorphoVaultV2.increaseTimelock, (atFloorSelector, MIN_TIMELOCK));

        (IMorphoVaultV2 created,) =
            adapterFactory.createVault(address(token0), bytes32(0), vaultOwner, vaultCurator, setup);
        VaultV2 vault = VaultV2(address(created));

        assertEq(vault.timelock(raisedSelector), MIN_TIMELOCK + 1, "the higher setup timelock was lowered");
        assertGe(vault.timelock(atFloorSelector), MIN_TIMELOCK, "the setup timelock at the floor is under it");
        assertGe(vault.timelock(_flooredSelectors()[0]), MIN_TIMELOCK, "an untouched selector is under the floor");
    }
}
