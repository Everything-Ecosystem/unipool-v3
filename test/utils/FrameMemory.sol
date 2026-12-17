// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

library FrameMemory {
    function mark() internal pure returns (uint256 freePointer_) {
        assembly ("memory-safe") {
            freePointer_ := mload(0x40)
        }
    }

    function release(uint256 freePointer) internal pure {
        assembly ("memory-safe") {
            mstore(0x40, freePointer)
        }
    }
}
