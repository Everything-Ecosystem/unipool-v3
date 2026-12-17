// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

abstract contract HumanSpecOpenPoints {
    Vm private constant CHEATS = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    modifier openPoint() {
        CHEATS.skip(
            !CHEATS.envOr("HUMAN_SPEC_OPEN_POINTS", false), "open point: run on demand with HUMAN_SPEC_OPEN_POINTS"
        );
        _;
    }
}
