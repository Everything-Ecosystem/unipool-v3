// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";

/**
 * @title Upgrade
 * @notice Points a UUPS proxy or an upgradeable beacon at an already-deployed implementation (from
 * {DeployFactoryImpl} / {DeployPairImpl}). The sender must hold the factory's `UPGRADER_ROLE` for the factory,
 * and be the owner of any other proxy or beacon.
 */
contract Upgrade is Script {
    error ImplementationNotLive(address expected, address live);

    /**
     * @notice Switches a UUPS proxy to `impl`.
     * @param proxy The ERC-1967 proxy (the factory).
     * @param impl The implementation to switch to.
     */
    function upgradeUups(address proxy, address impl) external {
        _upgradeUups(proxy, impl, "");
    }

    /**
     * @notice Switches a UUPS proxy to `impl` and has the proxy run `data` on it, in the same `upgradeToAndCall`.
     * @param proxy The ERC-1967 proxy (the router).
     * @param impl The implementation to switch to.
     * @param data The call the proxy runs on `impl` with the sender as caller (the router's `setKyber`).
     */
    function upgradeUupsAndCall(address proxy, address impl, bytes calldata data) external {
        _upgradeUups(proxy, impl, data);
    }

    /**
     * @notice Switches an upgradeable beacon to `impl`, upgrading every proxy behind it at once.
     * @param beacon The beacon (the pair beacon).
     * @param impl The implementation to switch to.
     */
    function upgradeBeacon(address beacon, address impl) external {
        vm.startBroadcast(msg.sender);
        UpgradeableBeacon(beacon).upgradeTo(impl);
        vm.stopBroadcast();

        address live = UpgradeableBeacon(beacon).implementation();
        require(live == impl, ImplementationNotLive(impl, live));
    }

    /**
     * @notice Sends `upgradeToAndCall(impl, data)` to a UUPS proxy, then checks the proxy runs `impl`.
     * @param proxy The ERC-1967 proxy.
     * @param impl The implementation to switch to.
     * @param data The call run on `impl` in the switch; empty runs none.
     */
    function _upgradeUups(address proxy, address impl, bytes memory data) internal {
        vm.startBroadcast(msg.sender);
        UUPSUpgradeable(proxy).upgradeToAndCall(impl, data);
        vm.stopBroadcast();

        address live = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
        require(live == impl, ImplementationNotLive(impl, live));
    }
}
