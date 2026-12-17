// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";

contract SweepDustWindowTest is Test {
    bytes internal constant SWEEP_COMMAND = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    address internal constant ETH = address(0);
    uint256 internal constant BALANCE = 5;

    UniPoolRouter internal router;
    MockERC20 internal token;
    address internal recipient = makeAddr("recipient");

    function setUp() public {
        router = deployRouter(
            address(this), address(0xDEAD), address(0xDEAD), address(0xDEAD), address(0xDEAD), address(0), address(0)
        );
        token = new MockERC20("Mock A", "MCKA");
    }

    function test_sweep_ethBalanceAtTheMinimumAndOneBelowTheThreshold_movesNothingAndDoesNotRevert() public {
        vm.deal(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(ETH, BALANCE, BALANCE + 1));

        _assertEthStayed();
    }

    function test_sweep_tokenBalanceAtTheMinimumAndOneBelowTheThreshold_movesNothingAndDoesNotRevert() public {
        token.mint(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(address(token), BALANCE, BALANCE + 1));

        _assertTokenStayed();
    }

    function test_sweep_ethBalanceStrictlyBetweenTheMinimumAndTheThreshold_movesNothingAndDoesNotRevert() public {
        vm.deal(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(ETH, 1, type(uint256).max));

        _assertEthStayed();
    }

    function test_sweep_tokenBalanceStrictlyBetweenTheMinimumAndTheThreshold_movesNothingAndDoesNotRevert() public {
        token.mint(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(address(token), 1, type(uint256).max));

        _assertTokenStayed();
    }

    function test_sweep_ethBalanceBelowTheThresholdWithNoMinimum_movesNothingAndDoesNotRevert() public {
        vm.deal(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(ETH, 0, BALANCE + 1));

        _assertEthStayed();
    }

    function test_sweep_tokenBalanceBelowTheThresholdWithNoMinimum_movesNothingAndDoesNotRevert() public {
        token.mint(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(address(token), 0, BALANCE + 1));

        _assertTokenStayed();
    }

    function test_sweep_ethBalanceEqualToTheMinimumAndTheThreshold_sweepsTheWholeBalance() public {
        vm.deal(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(ETH, BALANCE, BALANCE));

        _assertEthSwept();
    }

    function test_sweep_tokenBalanceEqualToTheMinimumAndTheThreshold_sweepsTheWholeBalance() public {
        token.mint(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(address(token), BALANCE, BALANCE));

        _assertTokenSwept();
    }

    function test_sweep_ethBalanceEqualToTheThresholdAboveTheMinimum_sweepsTheWholeBalance() public {
        vm.deal(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(ETH, 1, BALANCE));

        _assertEthSwept();
    }

    function test_sweep_tokenBalanceEqualToTheThresholdAboveTheMinimum_sweepsTheWholeBalance() public {
        token.mint(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(address(token), 1, BALANCE));

        _assertTokenSwept();
    }

    function test_sweep_ethBalanceEqualToTheMinimumAboveTheThreshold_sweepsTheWholeBalance() public {
        vm.deal(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(ETH, BALANCE, 1));

        _assertEthSwept();
    }

    function test_sweep_tokenBalanceEqualToTheMinimumAboveTheThreshold_sweepsTheWholeBalance() public {
        token.mint(address(router), BALANCE);

        router.execute(SWEEP_COMMAND, _sweep(address(token), BALANCE, 1));

        _assertTokenSwept();
    }

    function test_sweep_ethBalanceOneBelowTheMinimum_revertsInsufficientEthWhateverTheThreshold() public {
        vm.deal(address(router), BALANCE);

        vm.expectRevert(SweepModule.SweepModuleInsufficientETH.selector);
        router.execute(SWEEP_COMMAND, _sweep(ETH, BALANCE + 1, 0));

        vm.expectRevert(SweepModule.SweepModuleInsufficientETH.selector);
        router.execute(SWEEP_COMMAND, _sweep(ETH, BALANCE + 1, BALANCE + 2));

        _assertEthStayed();
    }

    function test_sweep_tokenBalanceOneBelowTheMinimum_revertsInsufficientTokenWhateverTheThreshold() public {
        token.mint(address(router), BALANCE);

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        router.execute(SWEEP_COMMAND, _sweep(address(token), BALANCE + 1, 0));

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        router.execute(SWEEP_COMMAND, _sweep(address(token), BALANCE + 1, BALANCE + 2));

        _assertTokenStayed();
    }

    function test_sweep_aDustBalanceLeftInPlace_doesNotAbortTheCommandsThatFollow() public {
        vm.deal(address(router), BALANCE);
        token.mint(address(router), BALANCE);
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = abi.encode(ETH, recipient, uint256(0), BALANCE + 1);
        inputs[1] = abi.encode(address(token), recipient, uint256(0), BALANCE + 1);
        inputs[2] = abi.encode(address(token), recipient, BALANCE, BALANCE);

        router.execute(abi.encodePacked(SWEEP_COMMAND, SWEEP_COMMAND, SWEEP_COMMAND), inputs);

        _assertEthStayed();
        _assertTokenSwept();
    }

    function _assertEthStayed() internal view {
        assertEq(address(router).balance, BALANCE, "the ETH stays on the router");
        assertEq(recipient.balance, 0, "the recipient is paid no ETH");
    }

    function _assertEthSwept() internal view {
        assertEq(address(router).balance, 0, "the router keeps no ETH");
        assertEq(recipient.balance, BALANCE, "the recipient is paid the whole ETH balance");
    }

    function _assertTokenStayed() internal view {
        assertEq(token.balanceOf(address(router)), BALANCE, "the tokens stay on the router");
        assertEq(token.balanceOf(recipient), 0, "the recipient is paid no token");
    }

    function _assertTokenSwept() internal view {
        assertEq(token.balanceOf(address(router)), 0, "the router keeps no token");
        assertEq(token.balanceOf(recipient), BALANCE, "the recipient is paid the whole token balance");
    }

    function _sweep(address swept, uint256 amountOutMin, uint256 amountOutThreshold)
        internal
        view
        returns (bytes[] memory inputs_)
    {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(swept, recipient, amountOutMin, amountOutThreshold);
    }
}
