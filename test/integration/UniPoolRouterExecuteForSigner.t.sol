// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { Action, Delegation } from "../../src/UniPoolTypes.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { deployRouter } from "../utils/RouterProxy.sol";

contract MockPair {
    address public lastSigner;
    uint256 public calls;
    bool public refuses;

    function setRefuses(bool value) external {
        refuses = value;
    }

    function executeFor(address signer, Delegation calldata, bytes calldata, bytes[] calldata batches)
        external
        returns (bytes[] memory batches_)
    {
        require(!refuses, "refused");
        lastSigner = signer;
        calls++;
        batches_ = batches;
    }
}

contract MockFactory {
    address internal immutable PAIR;

    constructor(address pair) {
        PAIR = pair;
    }

    function isPair(address pair) external view returns (bool) {
        return pair == PAIR;
    }
}

contract UniPoolRouterExecuteForSignerTest is Test {
    address internal constant OWNER = address(0xBEEF);
    address internal constant ATTACKER = address(0xBAD);

    bytes internal constant EXECUTE_FOR_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant TOLERANT_COMMAND =
        abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)) | Commands.FLAG_ALLOW_REVERT);

    MockPair internal pair;
    UniPoolRouter internal router;

    function setUp() public {
        pair = new MockPair();
        MockFactory factory = new MockFactory(address(pair));
        router = deployRouter(
            address(this), address(factory), address(0xDEAD), address(0xDEAD), address(0xDEAD), address(0), address(0)
        );
    }

    function test_executeFor_signerIsTheLocker() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input();

        vm.prank(OWNER);
        LoanBook.routerExecute(router, EXECUTE_FOR_COMMAND, inputs);

        assertEq(pair.lastSigner(), OWNER, "the pair ran the delegation as the locker");
        assertEq(pair.calls(), 1, "one call");
    }

    function test_executeFor_anotherCallerRunsItAsThemselves_neverAsTheOwner() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input();

        vm.prank(ATTACKER);
        LoanBook.routerExecute(router, EXECUTE_FOR_COMMAND, inputs);

        assertEq(pair.lastSigner(), ATTACKER, "the inputs carry no signer: the locker is forced");
    }

    function test_executeFor_pairRefusal_failsTheBatch() public {
        pair.setRefuses(true);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input();

        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolRouter.RouterExecutionFailed.selector, 0, abi.encodeWithSignature("Error(string)", "refused")
            )
        );
        LoanBook.routerExecute(router, EXECUTE_FOR_COMMAND, inputs);

        assertEq(pair.calls(), 0, "nothing ran");
    }

    function test_executeFor_pairRefusal_isToleratedUnderTheAllowRevertFlag() public {
        pair.setRefuses(true);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _input();

        vm.prank(OWNER);
        LoanBook.routerExecute(router, TOLERANT_COMMAND, inputs);

        assertEq(pair.calls(), 0, "the refusal was tolerated, nothing ran");
    }

    function _input() internal view returns (bytes memory input_) {
        Delegation memory delegation = Delegation({
            actions: new Action[](0),
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 days),
            reusable: false
        });
        input_ = abi.encode(address(pair), delegation, bytes(""), LoanBook.batchesFor(address(pair), delegation));
    }
}
