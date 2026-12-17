// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { TestERC20 } from "./utils/TestERC20.sol";

/**
 * @title DeployTestTokens
 * @notice Deploys development {TestERC20}s, one per symbol: name = symbol, ten billion whole tokens minted to the
 * broadcaster, who becomes the owner. The tokens are not deployment data and are not recorded — `create-pair`
 * takes their addresses.
 */
contract DeployTestTokens is Script {
    /// @notice Initial supply of every token, in whole tokens.
    uint256 internal constant WHOLE_SUPPLY = 10_000_000_000;

    error LengthMismatch(uint256 symbols, uint256 decimals);

    /**
     * @notice Deploys one token per entry.
     * @param symbols The symbols, each also used as the token's name.
     * @param decimals The `decimals()` of the token at the same index.
     * @return tokens_ The deployed tokens, in input order.
     */
    function run(string[] calldata symbols, uint8[] calldata decimals) external returns (address[] memory tokens_) {
        require(symbols.length == decimals.length, LengthMismatch(symbols.length, decimals.length));
        tokens_ = new address[](symbols.length);

        vm.startBroadcast(msg.sender);
        for (uint256 i; i < symbols.length; ++i) {
            uint256 supply = WHOLE_SUPPLY * uint256(10) ** decimals[i];
            tokens_[i] = address(new TestERC20(symbols[i], symbols[i], decimals[i], supply, msg.sender));
        }
        vm.stopBroadcast();
    }
}
