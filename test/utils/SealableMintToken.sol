// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

contract SealableMintToken is IERC20 {
    error SealableMintTokenNotTheSealer();

    string public name;
    string public symbol;
    uint8 public immutable decimals;
    address public immutable SEALER;
    bool public isSealed;
    uint256 public mintsIgnored;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory tokenName, string memory tokenSymbol, uint8 tokenDecimals) {
        name = tokenName;
        symbol = tokenSymbol;
        decimals = tokenDecimals;
        SEALER = msg.sender;
    }

    function seal() external {
        require(msg.sender == SEALER, SealableMintTokenNotTheSealer());
        isSealed = true;
    }

    function mint(address to, uint256 amount) external {
        if (isSealed) {
            mintsIgnored++;
            return;
        }
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool ok_) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        ok_ = true;
    }

    function transfer(address to, uint256 amount) external returns (bool ok_) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        ok_ = true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool ok_) {
        if (allowance[from][msg.sender] != type(uint256).max) allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        ok_ = true;
    }
}
