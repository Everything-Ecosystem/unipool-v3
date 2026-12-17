// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";

contract ZeroValueEthRejector {
    receive() external payable {
        require(msg.value > 0, "zero-value ETH rejected");
    }
}

contract NonPayableRecipient { }

contract ZeroTransferRevertingToken is IERC20 {
    error ZeroTransfer();

    string public name = "Zero Reverting";
    string public symbol = "ZRV";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (amount == 0) revert ZeroTransfer();
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (amount == 0) revert ZeroTransfer();
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

contract ZeroTransferFalseToken is IERC20 {
    string public name = "Zero False";
    string public symbol = "ZRF";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (amount == 0) return false;
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (amount == 0) return false;
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

contract SweepZeroBalanceTest is Test {
    bytes internal constant SWEEP_COMMAND = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    address internal constant ETH = address(0);
    address internal constant EOA_RECIPIENT = address(0xBEEF);

    UniPoolRouter internal router;
    ZeroValueEthRejector internal rejector;
    NonPayableRecipient internal nonPayable;
    ZeroTransferRevertingToken internal revertingToken;
    ZeroTransferFalseToken internal falseToken;

    function setUp() public {
        router = deployRouter(
            address(this), address(0xDEAD), address(0xDEAD), address(0xDEAD), address(0xDEAD), address(0), address(0)
        );
        rejector = new ZeroValueEthRejector();
        nonPayable = new NonPayableRecipient();
        revertingToken = new ZeroTransferRevertingToken();
        falseToken = new ZeroTransferFalseToken();
        assertEq(address(router).balance, 0, "the router starts without ETH");
    }

    function test_sweep_zeroEthBalanceZeroThresholdToARejectingContractIsANoOp() public {
        router.execute(SWEEP_COMMAND, _sweep(ETH, address(rejector), 0, 0));

        assertEq(address(rejector).balance, 0, "nothing was swept");
    }

    function test_sweep_zeroEthBalanceZeroThresholdToANonPayableContractIsANoOp() public {
        router.execute(SWEEP_COMMAND, _sweep(ETH, address(nonPayable), 0, 0));

        assertEq(address(nonPayable).balance, 0, "nothing was swept");
    }

    function test_sweep_zeroTokenBalanceZeroThresholdOnAZeroRevertingTokenIsANoOp() public {
        router.execute(SWEEP_COMMAND, _sweep(address(revertingToken), EOA_RECIPIENT, 0, 0));

        assertEq(revertingToken.balanceOf(EOA_RECIPIENT), 0, "nothing was swept");
    }

    function test_sweep_zeroTokenBalanceZeroThresholdOnAFalseReturningTokenIsANoOp() public {
        router.execute(SWEEP_COMMAND, _sweep(address(falseToken), EOA_RECIPIENT, 0, 0));

        assertEq(falseToken.balanceOf(EOA_RECIPIENT), 0, "nothing was swept");
    }

    function test_sweep_zeroEthBalanceZeroThresholdToAnEoaIsANoOp() public {
        router.execute(SWEEP_COMMAND, _sweep(ETH, EOA_RECIPIENT, 0, 0));

        assertEq(EOA_RECIPIENT.balance, 0, "nothing was swept");
    }

    function test_sweep_oneWeiZeroThresholdReachesTheRejectingContract() public {
        vm.deal(address(router), 1);

        router.execute(SWEEP_COMMAND, _sweep(ETH, address(rejector), 0, 0));

        assertEq(address(router).balance, 0, "the router is empty");
        assertEq(address(rejector).balance, 1, "the wei reached the recipient");
    }

    function test_sweep_zeroEthBalanceNonzeroThresholdToARejectingContractIsANoOp() public {
        router.execute(SWEEP_COMMAND, _sweep(ETH, address(rejector), 0, 1));

        assertEq(address(rejector).balance, 0, "nothing was swept");
    }

    function test_sweep_tokenBalanceZeroThresholdSweepsTheZeroRevertingToken() public {
        revertingToken.mint(address(router), 5e18);

        router.execute(SWEEP_COMMAND, _sweep(address(revertingToken), EOA_RECIPIENT, 0, 0));

        assertEq(revertingToken.balanceOf(address(router)), 0, "the router is empty");
        assertEq(revertingToken.balanceOf(EOA_RECIPIENT), 5e18, "the balance reached the recipient");
    }

    function test_sweep_zeroEthBalanceBelowMinReverts() public {
        vm.expectRevert(SweepModule.SweepModuleInsufficientETH.selector);
        router.execute(SWEEP_COMMAND, _sweep(ETH, address(rejector), 1, 0));
    }

    function test_sweep_toAThirdParty_pays() public {
        vm.deal(address(router), 1);

        router.execute(SWEEP_COMMAND, _sweep(ETH, EOA_RECIPIENT, 0, 0));

        assertEq(address(router).balance, 0, "the router is empty");
        assertEq(EOA_RECIPIENT.balance, 1, "a recipient other than the initiator is paid");
    }

    function test_sweep_toTheInitiator_bySentinelOrAddress_pays() public {
        vm.deal(address(router), 2);

        vm.prank(EOA_RECIPIENT);
        router.execute(SWEEP_COMMAND, _sweep(ETH, address(1), 0, 0));
        assertEq(EOA_RECIPIENT.balance, 2, "MSG_SENDER resolves to the initiator");

        vm.deal(address(router), 3);
        vm.prank(EOA_RECIPIENT);
        router.execute(SWEEP_COMMAND, _sweep(ETH, EOA_RECIPIENT, 0, 0));
        assertEq(EOA_RECIPIENT.balance, 5, "the initiator's own address too");
    }

    function _sweep(address token, address recipient, uint256 amountOutMin, uint256 amountOutThreshold)
        internal
        pure
        returns (bytes[] memory inputs_)
    {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(token, recipient, amountOutMin, amountOutThreshold);
    }
}
