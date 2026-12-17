// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Ownable } from "@openzeppelin-contracts-5/access/Ownable.sol";
import { ERC20 } from "@openzeppelin-contracts-5/token/ERC20/ERC20.sol";

/**
 * @title TestERC20
 * @notice Development token, not part of the protocol: configurable decimals, the whole initial supply minted to
 * the owner, who alone can mint more.
 */
contract TestERC20 is ERC20, Ownable {
    uint8 private immutable DECIMALS;

    /**
     * @param tokenName The ERC20 name.
     * @param tokenSymbol The ERC20 symbol.
     * @param tokenDecimals The value `decimals()` reports.
     * @param initialSupply The amount minted to `initialOwner`, in raw units.
     * @param initialOwner The owner, and holder of the initial supply.
     */
    constructor(
        string memory tokenName,
        string memory tokenSymbol,
        uint8 tokenDecimals,
        uint256 initialSupply,
        address initialOwner
    ) ERC20(tokenName, tokenSymbol) Ownable(initialOwner) {
        DECIMALS = tokenDecimals;
        _mint(initialOwner, initialSupply);
    }

    /**
     * @notice Mints new tokens.
     * @param to The recipient.
     * @param amount The amount to mint, in raw units.
     */
    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    /// @inheritdoc ERC20
    function decimals() public view override returns (uint8 decimals_) {
        decimals_ = DECIMALS;
    }
}
