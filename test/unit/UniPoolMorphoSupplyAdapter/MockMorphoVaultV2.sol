// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { IMorphoVaultV2Adapter } from "../../../src/interfaces/IMorphoVaultV2Adapter.sol";

contract MockMorphoVaultV2 {
    address public asset;
    address public curator;
    mapping(address => bool) public isSentinel;
    mapping(bytes32 => uint256) public allocation;

    constructor(address asset_, address curator_) {
        asset = asset_;
        curator = curator_;
    }

    function setIsSentinel(address account, bool value) external {
        isSentinel[account] = value;
    }

    function allocate(IMorphoVaultV2Adapter adapter, bytes memory data, uint256 assets)
        external
        returns (bytes32[] memory ids, int256 change)
    {
        IERC20(asset).transfer(address(adapter), assets);
        (ids, change) = adapter.allocate(data, assets, msg.sig, msg.sender);
        _apply(ids, change);
    }

    function deallocate(IMorphoVaultV2Adapter adapter, bytes memory data, uint256 assets)
        external
        returns (bytes32[] memory ids, int256 change)
    {
        (ids, change) = adapter.deallocate(data, assets, msg.sig, msg.sender);
        _apply(ids, change);
        IERC20(asset).transferFrom(address(adapter), address(this), assets);
    }

    function _apply(bytes32[] memory ids, int256 change) internal {
        for (uint256 i; i < ids.length; ++i) {
            allocation[ids[i]] = uint256(int256(allocation[ids[i]]) + change);
        }
    }
}
