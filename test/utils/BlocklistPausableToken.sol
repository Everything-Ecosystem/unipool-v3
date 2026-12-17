// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

contract BlocklistPausableToken is IERC20 {
    error BlocklistPausableTokenBlocked(address account);
    error BlocklistPausableTokenPaused();

    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    bool public paused;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public blocked;

    constructor(string memory tokenName, string memory tokenSymbol) {
        name = tokenName;
        symbol = tokenSymbol;
    }

    function setBlocked(address account, bool isBlocked) external {
        blocked[account] = isBlocked;
    }

    function setPaused(bool isPaused) external {
        paused = isPaused;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool approved_) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        approved_ = true;
    }

    function transfer(address to, uint256 amount) external returns (bool transferred_) {
        _transfer(msg.sender, to, amount);
        transferred_ = true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool transferred_) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        transferred_ = true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(!paused, BlocklistPausableTokenPaused());
        require(!blocked[from], BlocklistPausableTokenBlocked(from));
        require(!blocked[to], BlocklistPausableTokenBlocked(to));
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}
