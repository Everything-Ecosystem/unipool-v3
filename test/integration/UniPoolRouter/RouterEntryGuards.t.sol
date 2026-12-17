// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { AggregatorLib } from "../../../src/UniPoolRouter/libraries/AggregatorLib.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { RouteRunningAggregator } from "./NordsternSwap.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract RouterEntryGuardsTest is UniPoolRouterFixture {
    bytes1 internal constant SWEEP = bytes1(uint8(Commands.SWEEP));
    bytes1 internal constant ENSO = bytes1(uint8(Commands.ENSO_SWAP));
    bytes1 internal constant FLASH = bytes1(uint8(Commands.UNIPOOL_FLASH));

    uint256 internal constant HELD = 55e18;
    uint256 internal constant AMOUNT = 20_000e18;

    address internal recipient = makeAddr("recipient");
    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        token0.mint(address(router), HELD);
    }

    function test_dispatch_calledByAWiredVenueInTheMiddleOfABatch_revertsInvalidSelfCall() public {
        RouteRunningAggregator venue = new RouteRunningAggregator();
        router.setEnso(address(venue));
        address[] memory targets = new address[](1);
        bytes[] memory calls = new bytes[](1);
        targets[0] = address(router);
        calls[0] = abi.encodeCall(IUniPoolRouter.dispatch, (SWEEP, _sweepHeldTo(stranger)));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            address(token1), address(token0), uint256(0), abi.encodeCall(RouteRunningAggregator.run, (targets, calls))
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                AggregatorLib.AggregatorLibSwapFailed.selector,
                abi.encodeWithSelector(IUniPoolRouter.RouterInvalidSelfCall.selector)
            )
        );
        vm.prank(trader);
        router.execute(abi.encodePacked(ENSO), inputs);
    }

    function test_execute_moreInputsThanCommands_revertsLengthMismatch() public {
        bytes[] memory two = new bytes[](2);
        (two[0], two[1]) = (_sweepHeldTo(recipient), _sweepHeldTo(recipient));
        bytes[] memory one = new bytes[](1);
        one[0] = _sweepHeldTo(recipient);

        vm.expectRevert(IUniPoolRouter.RouterLengthMismatch.selector);
        router.execute(abi.encodePacked(SWEEP), two);

        vm.expectRevert(IUniPoolRouter.RouterLengthMismatch.selector);
        router.execute("", one);

        vm.expectRevert(IUniPoolRouter.RouterLengthMismatch.selector);
        router.execute(abi.encodePacked(SWEEP), two, vm.getBlockTimestamp());

        router.execute(abi.encodePacked(SWEEP), one);
        assertEq(token0.balanceOf(recipient), HELD, "the matched batch runs");
    }

    function test_flash_aSubBatchOfMismatchedLengths_revertsLengthMismatch() public {
        bytes[] memory subInputs = new bytes[](1);
        subInputs[0] = _sweepHeldTo(recipient);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), address(token1), AMOUNT, abi.encodePacked(SWEEP, SWEEP), subInputs);

        vm.expectRevert(IUniPoolRouter.RouterLengthMismatch.selector);
        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH), inputs);
    }

    function test_execute_pastTheDeadline_refusesABatchOfAllowRevertCommandsBeforeItsLengthCheck() public {
        bytes[] memory one = new bytes[](1);
        one[0] = _sweepHeldTo(recipient);
        bytes1 tolerated = SWEEP | Commands.FLAG_ALLOW_REVERT;
        uint256 past = vm.getBlockTimestamp() - 1;

        vm.expectRevert(IUniPoolRouter.RouterTransactionDeadlinePassed.selector);
        router.execute(abi.encodePacked(tolerated), one, past);

        vm.expectRevert(IUniPoolRouter.RouterTransactionDeadlinePassed.selector);
        router.execute(abi.encodePacked(tolerated, tolerated), one, past);
    }

    function test_execute_aDeadlineTimeReaches_landsAtItsSecondAndIsRefusedOneSecondLater() public {
        bytes[] memory one = new bytes[](1);
        one[0] = _sweepHeldTo(recipient);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        uint256 snapshot = vm.snapshotState();

        vm.warp(deadline + 1);
        vm.expectRevert(IUniPoolRouter.RouterTransactionDeadlinePassed.selector);
        router.execute(abi.encodePacked(SWEEP), one, deadline);

        vm.revertToState(snapshot);
        vm.warp(deadline);
        router.execute(abi.encodePacked(SWEEP), one, deadline);
        assertEq(token0.balanceOf(recipient), HELD, "a batch at its deadline's second runs");
    }

    function test_receive_plainEthFromAnyoneButWeth9_revertsInvalidEthSender_whateverTheValue() public {
        address[4] memory senders = [stranger, owner, address(pair), trader];
        uint256[2] memory values = [uint256(0), uint256(1 ether)];
        for (uint256 i; i < senders.length; ++i) {
            for (uint256 j; j < values.length; ++j) {
                vm.deal(senders[i], values[j]);
                vm.prank(senders[i]);
                (bool ok, bytes memory reason) = address(router).call{ value: values[j] }("");
                assertFalse(ok, "plain ETH is refused");
                assertEq(
                    reason,
                    abi.encodeWithSelector(IUniPoolRouter.RouterInvalidEthSender.selector),
                    "refused as an invalid ETH sender"
                );
            }
        }
        assertEq(address(router).balance, 0, "the router holds no ETH");
    }

    function _sweepHeldTo(address to) internal view returns (bytes memory input_) {
        input_ = abi.encode(address(token0), to, uint256(0), uint256(0));
    }
}
