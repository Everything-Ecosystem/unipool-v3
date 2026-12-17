// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { SafeTransferLib } from "solady-0.1/utils/SafeTransferLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import {
    NonPayableRecipient,
    ZeroTransferFalseToken,
    ZeroTransferRevertingToken,
    ZeroValueEthRejector
} from "./SweepZeroBalance.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract RouterPaymentsEdgesTest is UniPoolRouterFixture {
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;
    address internal constant ADDRESS_THIS = ActionConstants.ADDRESS_THIS;
    uint256 internal constant CONTRACT_BALANCE = ActionConstants.CONTRACT_BALANCE;
    address internal constant ETH = SweepModule.ETH;

    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant TRANSFER = abi.encodePacked(bytes1(uint8(Commands.TRANSFER)));
    bytes internal constant WRAP = abi.encodePacked(bytes1(uint8(Commands.WRAP_ETH)));
    bytes internal constant UNWRAP = abi.encodePacked(bytes1(uint8(Commands.UNWRAP_ETH)));

    address internal recipient = makeAddr("recipient");

    function _run(bytes memory command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        vm.prank(trader);
        router.execute(command, inputs);
    }

    function _holdWeth(uint256 amount) internal {
        vm.deal(address(this), amount);
        weth.deposit{ value: amount }();
        weth.transfer(address(router), amount);
    }

    function test_transfer_eth_theContractBalanceSentinelIsPassedRawAndReverts() public {
        vm.deal(address(router), 3 ether);

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(TRANSFER, abi.encode(ETH, recipient, CONTRACT_BALANCE));

        assertEq(address(router).balance, 3 ether, "the ETH stayed on the router");
    }

    function test_transfer_eth_oneWeiMoreThanTheRouterHoldsRevertsWhereTheWholeBalanceIsPaid() public {
        vm.deal(address(router), 3 ether);

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(TRANSFER, abi.encode(ETH, recipient, uint256(3 ether + 1)));

        _run(TRANSFER, abi.encode(ETH, recipient, uint256(3 ether)));
        assertEq(recipient.balance, 3 ether, "the whole balance was paid");
        assertEq(address(router).balance, 0, "the router is empty");
    }

    function test_transfer_eth_toTheRouterItselfIsRefusedByItsReceive() public {
        vm.deal(address(router), 1 ether);

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(TRANSFER, abi.encode(ETH, ADDRESS_THIS, uint256(1 ether)));

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(TRANSFER, abi.encode(ETH, address(router), uint256(1 ether)));

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(TRANSFER, abi.encode(ETH, ADDRESS_THIS, uint256(0)));
    }

    function test_sweep_eth_toTheRouterItselfIsRefusedByItsReceiveOnceItHoldsAny() public {
        _run(SWEEP, abi.encode(ETH, ADDRESS_THIS, uint256(0), uint256(0)));

        vm.deal(address(router), 1);
        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(SWEEP, abi.encode(ETH, ADDRESS_THIS, uint256(0), uint256(0)));
    }

    function test_transfer_eth_aZeroValueIsSentNotSkipped() public {
        address rejector = address(new ZeroValueEthRejector());
        address nonPayable = address(new NonPayableRecipient());

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(TRANSFER, abi.encode(ETH, rejector, uint256(0)));

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(TRANSFER, abi.encode(ETH, nonPayable, uint256(0)));

        _run(SWEEP, abi.encode(ETH, rejector, uint256(0), uint256(0)));
        _run(TRANSFER, abi.encode(ETH, recipient, uint256(0)));
        assertEq(recipient.balance, 0, "a zero value moves nothing");
    }

    function test_transfer_aZeroTokenValueIsSentNotSkipped() public {
        vm.expectEmit(true, true, true, true, address(token0));
        emit IERC20.Transfer(address(router), recipient, 0);
        _run(TRANSFER, abi.encode(address(token0), recipient, uint256(0)));
    }

    function test_transfer_aZeroValueOfATokenThatRefusesZeroTransfersReverts() public {
        address reverting = address(new ZeroTransferRevertingToken());
        address returningFalse = address(new ZeroTransferFalseToken());

        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        _run(TRANSFER, abi.encode(reverting, recipient, uint256(0)));

        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        _run(TRANSFER, abi.encode(returningFalse, recipient, uint256(0)));

        _run(SWEEP, abi.encode(reverting, recipient, uint256(0), uint256(0)));
        _run(SWEEP, abi.encode(returningFalse, recipient, uint256(0), uint256(0)));
    }

    function test_transfer_theContractBalanceSentinelOfAnEmptyBalanceSendsAZeroTransfer() public {
        address reverting = address(new ZeroTransferRevertingToken());

        vm.expectEmit(true, true, true, true, address(token0));
        emit IERC20.Transfer(address(router), recipient, 0);
        _run(TRANSFER, abi.encode(address(token0), recipient, CONTRACT_BALANCE));

        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        _run(TRANSFER, abi.encode(reverting, recipient, CONTRACT_BALANCE));
    }

    function test_wrapEth_ofZeroCallsNoOneAndMovesNothing() public {
        vm.deal(address(router), 1 ether);

        vm.expectCall(address(weth), abi.encodeWithSelector(weth.deposit.selector), 0);
        _run(WRAP, abi.encode(recipient, uint256(0)));

        assertEq(address(router).balance, 1 ether, "the ETH stayed on the router");
        assertEq(weth.balanceOf(recipient), 0, "no WETH was minted");
    }

    function test_wrapEth_theContractBalanceSentinelOfAnEmptyRouterCallsNoOne() public {
        vm.expectCall(address(weth), abi.encodeWithSelector(weth.deposit.selector), 0);
        _run(WRAP, abi.encode(recipient, CONTRACT_BALANCE));

        assertEq(weth.balanceOf(recipient), 0, "no WETH was minted");
    }

    function test_wrapEth_ofAPartOfTheBalanceWrapsThatPartAndKeepsTheRestAsEth() public {
        vm.deal(address(router), 3 ether);

        _run(WRAP, abi.encode(recipient, uint256(1 ether)));

        assertEq(weth.balanceOf(recipient), 1 ether, "the part was wrapped for the recipient");
        assertEq(address(router).balance, 2 ether, "the rest is still ETH on the router");
        assertEq(weth.balanceOf(address(router)), 0, "no WETH stays on the router");
    }

    function test_wrapEth_oneWeiMoreThanTheBalanceRevertsWhereTheWholeBalanceWraps() public {
        vm.deal(address(router), 3 ether);

        vm.expectRevert(IUniPoolRouter.RouterInsufficientETH.selector);
        _run(WRAP, abi.encode(recipient, uint256(3 ether + 1)));

        _run(WRAP, abi.encode(recipient, uint256(3 ether)));
        assertEq(weth.balanceOf(recipient), 3 ether, "the whole balance was wrapped");
    }

    function test_wrapEth_forTheRouterItselfKeepsTheWethInPlaceWithoutATransfer() public {
        vm.deal(address(router), 3 ether);

        vm.expectCall(address(weth), abi.encodeWithSelector(weth.transfer.selector), 0);
        _run(WRAP, abi.encode(ADDRESS_THIS, uint256(1 ether)));

        assertEq(weth.balanceOf(address(router)), 1 ether, "the WETH stays on the router");
        assertEq(address(router).balance, 2 ether, "the rest is still ETH");
    }

    function test_unwrapEth_withNoWethAndAValidRecipientCallsNoOneAndPaysNothing() public {
        vm.expectCall(address(weth), abi.encodeWithSelector(weth.withdraw.selector), 0);
        _run(UNWRAP, abi.encode(recipient, uint256(0)));

        assertEq(recipient.balance, 0, "nothing was paid");
    }

    function test_unwrapEth_withNoWethToARecipientThatRefusesEthIsStillANoOp() public {
        address nonPayable = address(new NonPayableRecipient());

        _run(UNWRAP, abi.encode(nonPayable, uint256(0)));

        assertEq(nonPayable.balance, 0, "nothing was paid");
    }

    function test_unwrapEth_withNoWethAndAMinimumOfOneWeiReverts() public {
        vm.expectRevert(IUniPoolRouter.RouterInsufficientETH.selector);
        _run(UNWRAP, abi.encode(recipient, uint256(1)));
    }

    function test_unwrapEth_toARecipientThatRefusesEthReverts() public {
        _holdWeth(1 ether);
        address nonPayable = address(new NonPayableRecipient());

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        _run(UNWRAP, abi.encode(nonPayable, uint256(0)));

        assertEq(weth.balanceOf(address(router)), 1 ether, "the WETH stayed wrapped");
    }

    function test_unwrapEth_forTheRouterItselfKeepsTheEthInPlace() public {
        _holdWeth(1 ether);

        _run(UNWRAP, abi.encode(ADDRESS_THIS, uint256(1 ether)));

        assertEq(address(router).balance, 1 ether, "the ETH stays on the router");
        assertEq(weth.balanceOf(address(router)), 0, "the WETH was unwrapped");
    }
}
