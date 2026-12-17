// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

/**
 * @title IMorphoVaultV2Factory
 * @notice The Morpho Vault V2 factory surface the adapter factory creates vaults through.
 */
interface IMorphoVaultV2Factory {
    /**
     * @notice Deploys a Vault V2 at a CREATE2 address derived from its owner, asset and salt.
     * @param owner The vault's initial owner.
     * @param asset The vault's underlying asset.
     * @param salt The CREATE2 salt.
     * @return newVaultV2_ The new vault.
     */
    function createVaultV2(address owner, address asset, bytes32 salt) external returns (address newVaultV2_);

    /**
     * @notice Gets whether this factory deployed `account`.
     * @param account The account to check.
     * @return isVaultV2_ True when `account` is a Vault V2 of this factory.
     */
    function isVaultV2(address account) external view returns (bool isVaultV2_);
}
