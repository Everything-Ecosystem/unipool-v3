// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract UnusedCommandBytesTest is UniPoolRouterFixture {
    bytes1 internal constant UNUSED_BIT = 0x40;
    uint256 internal constant MASKED_BYTES = 64;
    uint256 internal constant OPCODES = 29;

    function test_execute_everyMaskedByteOutsideTheTwentyNineOpcodes_revertsInvalidCommandType_flaggedOrNot() public {
        bytes[] memory inputs = new bytes[](1);
        uint256 unused;
        for (uint256 command; command < MASKED_BYTES; ++command) {
            if (_isOpcode(command)) continue;
            ++unused;
            bytes1 plain = bytes1(uint8(command));
            bytes1[4] memory variants = [
                plain,
                plain | Commands.FLAG_ALLOW_REVERT,
                plain | UNUSED_BIT,
                plain | UNUSED_BIT | Commands.FLAG_ALLOW_REVERT
            ];
            for (uint256 v; v < variants.length; ++v) {
                vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, command));
                router.execute(abi.encodePacked(variants[v]), inputs);
            }
        }
        assertEq(unused, MASKED_BYTES - OPCODES, "thirty-five masked bytes are unused");
    }

    function test_execute_noneOfTheTwentyNineOpcodes_revertsInvalidCommandType() public {
        bytes[] memory inputs = new bytes[](1);
        uint256[OPCODES] memory opcodes = _opcodes();
        for (uint256 i; i < opcodes.length; ++i) {
            for (uint256 j; j < i; ++j) {
                assertTrue(opcodes[i] != opcodes[j], "the twenty-nine opcodes are distinct");
            }
            assertLt(opcodes[i], MASKED_BYTES, "every opcode fits the type mask");
            bytes memory reason = _revertOf(abi.encodePacked(bytes1(uint8(opcodes[i]))), inputs);
            assertTrue(
                reason.length < 4 || bytes4(reason) != IUniPoolRouter.InvalidCommandType.selector,
                string.concat("opcode ", vm.toString(opcodes[i]), " dispatches")
            );
        }
    }

    function _revertOf(bytes memory commands, bytes[] memory inputs) internal returns (bytes memory reason_) {
        (bool ok, bytes memory ret) =
            address(router).call(abi.encodeWithSignature("execute(bytes,bytes[])", commands, inputs));
        assertFalse(ok, "an empty input never runs a command");
        reason_ = ret;
    }

    function _isOpcode(uint256 command) internal pure returns (bool isOpcode_) {
        uint256[OPCODES] memory opcodes = _opcodes();
        for (uint256 i; i < opcodes.length; ++i) {
            if (opcodes[i] == command) return true;
        }
    }

    function _opcodes() internal pure returns (uint256[OPCODES] memory opcodes_) {
        opcodes_ = [
            Commands.UNIPOOL_SWAP_EXACT_IN,
            Commands.UNIPOOL_SWAP_EXACT_OUT,
            Commands.UNIPOOL_ADD_LIQUIDITY,
            Commands.UNIPOOL_REMOVE_LIQUIDITY,
            Commands.UNIPOOL_SWAP_EXACT_IN_HINTED,
            Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED,
            Commands.UNIPOOL_BORROW_MULTIPLE,
            Commands.UNIPOOL_EXECUTE_FOR,
            Commands.UNIPOOL_LIQUIDATE,
            Commands.UNIPOOL_FLASH,
            Commands.UNIPOOL_LEND,
            Commands.UNIPOOL_PLACE_ORDER,
            Commands.UNIPOOL_PLACE_LIQUIDITY,
            Commands.UNIPOOL_FILL_TICK,
            Commands.UNIPOOL_PLACE_ORDERS,
            Commands.UNIPOOL_CAPACITY_HINT,
            Commands.UNIPOOL_FILL_TICKS,
            Commands.SWEEP,
            Commands.TRANSFER,
            Commands.WRAP_ETH,
            Commands.UNWRAP_ETH,
            Commands.PERMIT2_PERMIT,
            Commands.PERMIT2_PERMIT_BATCH,
            Commands.PERMIT2_TRANSFER_FROM,
            Commands.PERMIT2_TRANSFER_FROM_BATCH,
            Commands.PERMIT2_TOP_UP,
            Commands.ENSO_SWAP,
            Commands.NORDSTERN_SWAP,
            Commands.KYBER_SWAP
        ];
    }
}
