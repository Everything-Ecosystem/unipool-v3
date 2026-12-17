// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { MockAggregator } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract CommandByteLayoutTest is UniPoolRouterFixture {
    bytes1 internal constant UNUSED_BIT = 0x40;
    uint256 internal constant HELD = 1000e18;

    address internal recipient = makeAddr("recipient");

    function _byte(uint256 command) internal pure returns (bytes1 byte_) {
        byte_ = bytes1(uint8(command));
    }

    function _one(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _sweep(address token, uint256 amountOutMin) internal view returns (bytes memory input_) {
        input_ = abi.encode(token, recipient, amountOutMin, uint256(0));
    }

    function _hintTheModelCannotDecode() internal view returns (bytes memory input_) {
        input_ = abi.encode(address(pair));
    }

    function test_commandTable_pinsTheCapacityHintAndFillTicksOpcodes() public pure {
        assertEq(Commands.UNIPOOL_CAPACITY_HINT, 0x19);
        assertEq(Commands.UNIPOOL_FILL_TICKS, 0x1a);
    }

    function test_commandTable_pinsTheFlagAndTheTypeMask() public pure {
        assertEq(Commands.FLAG_ALLOW_REVERT, bytes1(0x80));
        assertEq(Commands.COMMAND_TYPE_MASK, bytes1(0x3f));
        assertEq(Commands.FLAG_ALLOW_REVERT | UNUSED_BIT | Commands.COMMAND_TYPE_MASK, bytes1(0xff));
    }

    function test_execute_aSweepWithTheUnusedBitSetSweepsAsThePlainByteDoes() public {
        token0.mint(address(router), HELD);

        router.execute(abi.encodePacked(_byte(Commands.SWEEP) | UNUSED_BIT), _one(_sweep(address(token0), HELD)));

        assertEq(token0.balanceOf(recipient), HELD, "the byte 0x60 swept");
        assertEq(token0.balanceOf(address(router)), 0, "the router is empty");
    }

    function test_execute_aFailingSweepWithTheUnusedBitSetStillAbortsTheBatch() public {
        token0.mint(address(router), HELD);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _sweep(address(tokenC), 1);
        inputs[1] = _sweep(address(token0), HELD);

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        router.execute(abi.encodePacked(_byte(Commands.SWEEP) | UNUSED_BIT, _byte(Commands.SWEEP)), inputs);
    }

    function test_execute_aFailingSweepWithTheUnusedBitAndTheAllowRevertFlagIsSkipped() public {
        token0.mint(address(router), HELD);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _sweep(address(tokenC), 1);
        inputs[1] = _sweep(address(token0), HELD);

        router.execute(
            abi.encodePacked(
                _byte(Commands.SWEEP) | UNUSED_BIT | Commands.FLAG_ALLOW_REVERT, _byte(Commands.SWEEP) | UNUSED_BIT
            ),
            inputs
        );

        assertEq(token0.balanceOf(recipient), HELD, "the byte 0xe0 was tolerated and the byte 0x60 swept");
    }

    function test_execute_anUndefinedOpcodeWithTheUnusedBitSetIsReportedWithoutTheBit() public {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, uint256(0x29)));
        router.execute(abi.encodePacked(bytes1(0x29) | UNUSED_BIT), _one(""));

        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, uint256(0x29)));
        router.execute(abi.encodePacked(bytes1(0x29) | UNUSED_BIT | Commands.FLAG_ALLOW_REVERT), _one(""));
    }

    function test_execute_aSwapWithTheUnusedBitSetSwaps() public {
        token0.mint(trader, HELD);
        vm.prank(trader);
        token0.approve(address(router), HELD);
        bytes memory input = abi.encode(
            HELD,
            uint128(0),
            _path(address(token0), address(token1)),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );

        vm.prank(trader);
        router.execute(abi.encodePacked(_byte(Commands.UNIPOOL_SWAP_EXACT_IN) | UNUSED_BIT), _one(input));

        assertEq(token0.balanceOf(trader), 0, "the byte 0x40 took the input");
        assertGt(token1.balanceOf(trader), 0, "and paid the output");
    }

    function test_execute_aLiquidateWithTheUnusedBitSetCallsThePair() public {
        vm.expectCall(address(pair), abi.encodeWithSignature("liquidate()"), 1);
        router.execute(
            abi.encodePacked(_byte(Commands.UNIPOOL_LIQUIDATE) | UNUSED_BIT), _one(abi.encode(address(pair)))
        );
    }

    function test_execute_anAggregatorLegWithTheUnusedBitSetReachesTheWiredVenue() public {
        bytes memory input =
            abi.encode(address(token0), address(token1), uint256(0), abi.encodeCall(MockAggregator.noopSwap, ()));

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(enso), 0, 0);
        vm.prank(trader);
        router.execute(abi.encodePacked(_byte(Commands.ENSO_SWAP) | UNUSED_BIT), _one(input));
    }

    function test_execute_aCommandThatReportsFailureIsNamedByItsIndexInTheBatch() public {
        for (uint256 index; index < 3; ++index) {
            bytes memory commands;
            bytes[] memory inputs = new bytes[](index + 1);
            for (uint256 i; i < index; ++i) {
                commands = abi.encodePacked(commands, _byte(Commands.SWEEP));
                inputs[i] = _sweep(address(token0), 0);
            }
            commands = abi.encodePacked(commands, _byte(Commands.UNIPOOL_CAPACITY_HINT));
            inputs[index] = _hintTheModelCannotDecode();

            vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterExecutionFailed.selector, index, bytes("")));
            router.execute(commands, inputs);
        }
    }

    function test_execute_aCommandThatReportsFailureUnderTheAllowRevertFlagLetsTheBatchGoOn() public {
        token0.mint(address(router), HELD);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _hintTheModelCannotDecode();
        inputs[1] = _sweep(address(token0), HELD);

        router.execute(
            abi.encodePacked(_byte(Commands.UNIPOOL_CAPACITY_HINT) | Commands.FLAG_ALLOW_REVERT, _byte(Commands.SWEEP)),
            inputs
        );

        assertEq(token0.balanceOf(recipient), HELD, "the command after the tolerated one ran");
    }

    function test_execute_aCommandThatRevertsBubblesItsOwnErrorUnwrappedWhateverItsIndex() public {
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _sweep(address(token0), 0);
        inputs[1] = _sweep(address(token1), 0);
        inputs[2] = _sweep(address(tokenC), 1);
        bytes1 sweep = _byte(Commands.SWEEP);

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        router.execute(abi.encodePacked(sweep, sweep, sweep), inputs);
    }
}
