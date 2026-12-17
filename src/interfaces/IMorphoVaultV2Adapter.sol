// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

/**
 * @title IMorphoVaultV2Adapter
 * @notice The adapter contract a Morpho Vault V2 drives. The vault transfers `assets` to the adapter BEFORE calling
 * {allocate}, and pulls `assets` back from the adapter with `transferFrom` AFTER {deallocate} returns.
 */
interface IMorphoVaultV2Adapter {
    /**
     * @notice Invests the `assets` the parent vault has just transferred to the adapter.
     * @param data Adapter-specific market selector.
     * @param assets The underlying to invest; zero only refreshes the reported allocation.
     * @param selector The vault entry point that triggered the call (`msg.sig` on the vault).
     * @param sender The caller of that vault entry point.
     * @return ids_ The cap ids the allocation is charged against; never repeating.
     * @return change_ The signed change of the adapter's position on this market, in underlying.
     */
    function allocate(bytes memory data, uint256 assets, bytes4 selector, address sender)
        external
        returns (bytes32[] memory ids_, int256 change_);

    /**
     * @notice Divests `assets` so the parent vault can pull them back from the adapter.
     * @param data Adapter-specific market selector.
     * @param assets The underlying to divest; zero only refreshes the reported allocation.
     * @param selector The vault entry point that triggered the call (`msg.sig` on the vault).
     * @param sender The caller of that vault entry point.
     * @return ids_ The cap ids the deallocation is credited against; never repeating.
     * @return change_ The signed change of the adapter's position on this market, in underlying.
     */
    function deallocate(bytes memory data, uint256 assets, bytes4 selector, address sender)
        external
        returns (bytes32[] memory ids_, int256 change_);

    /**
     * @notice Gets the current value of the adapter's investments.
     * @return assets_ The value, in underlying.
     */
    function realAssets() external view returns (uint256 assets_);
}
