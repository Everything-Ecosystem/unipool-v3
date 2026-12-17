// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

contract DelegatecallShell {
    function run(address target, bytes calldata data) external returns (bool ok_, bytes memory ret_) {
        (ok_, ret_) = target.delegatecall(data);
    }
}

contract UniPoolLibraryDirectCallTest is Test {
    address internal stateLib;
    address internal liqLib;
    address internal gettersLib;

    function setUp() public {
        stateLib = deployCode("UniPoolPairState.sol:UniPoolPairState");
        liqLib = deployCode("UniPoolPairLiquidate.sol:UniPoolPairLiquidate");
        gettersLib = deployCode("UniPoolPairGetters.sol:UniPoolPairGetters");
    }

    function test_directCall_revertsOnStateModifyingLibraryFunctions() public {
        (bool okUpdate,) = stateLib.call(abi.encodeWithSignature("updateStateExternal()"));
        (bool okFees,) = stateLib.call(abi.encodeWithSignature("distributeProtocolFeesExternal()"));
        (bool okStabilize,) = liqLib.call(abi.encodeWithSignature("stabilize()"));
        (bool okLiquidate,) = liqLib.call(abi.encodeWithSignature("liquidateExternal(uint256)", uint256(10)));
        (bool okUpdateState,) = stateLib.call(abi.encodeWithSignature("updateState()"));

        assertFalse(okUpdate);
        assertFalse(okFees);
        assertFalse(okStabilize);
        assertFalse(okLiquidate);
        assertFalse(okUpdateState);
    }

    function test_directCall_viewLibraryFunctionRunsOnLibraryOwnEmptyStorage() public {
        (bool ok, bytes memory ret) =
            gettersLib.call(abi.encodeWithSignature("getSupplyPositionSharesOf(address,bool)", address(this), true));

        assertTrue(ok);
        assertEq(abi.decode(ret, (uint256)), 0);
    }

    function test_delegatecall_fromForeignContextNeverTouchesLibraryStorage() public {
        DelegatecallShell shell = new DelegatecallShell();

        (bool ok,) = shell.run(stateLib, abi.encodeWithSignature("updateStateExternal()"));

        assertTrue(ok);
        assertEq(vm.load(stateLib, bytes32(uint256(0))), bytes32(0));
        assertEq(vm.load(stateLib, 0x437b3950e7479785ca551c4cb45c62a70cbd1a37f13845eeab0b7f480290cd00), bytes32(0));
    }
}
