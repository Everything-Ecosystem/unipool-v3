// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { stdError } from "forge-std/Test.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { AggregatorLib } from "../../../src/UniPoolRouter/libraries/AggregatorLib.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { LyingToken, RouteRunningAggregator, SelfDestructingPayer } from "./NordsternSwap.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract AggregatorBalanceUnderflowTest is UniPoolRouterFixture {
    address internal constant NATIVE = AggregatorLib.NATIVE_ASSET;

    bytes internal constant NORDSTERN = abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP)));
    bytes internal constant ENSO = abi.encodePacked(bytes1(uint8(Commands.ENSO_SWAP)));
    bytes internal constant NORDSTERN_TOLERATED =
        abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP)) | Commands.FLAG_ALLOW_REVERT);
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint256 internal constant HELD = 10e18;
    uint256 internal constant STOCK = 1000e18;

    RouteRunningAggregator internal venue;
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        venue = new RouteRunningAggregator();
        router.setNordstern(address(venue));
        token0.mint(trader, STOCK);
        token1.mint(trader, STOCK);
        vm.startPrank(trader);
        token0.approve(address(venue), type(uint256).max);
        token1.approve(address(venue), type(uint256).max);
        vm.stopPrank();
    }

    function _leg(address tokenIn, address tokenOut, address[] memory targets, bytes[] memory calls)
        internal
        pure
        returns (bytes memory input_)
    {
        input_ = abi.encode(tokenIn, tokenOut, uint256(0), abi.encodeCall(RouteRunningAggregator.run, (targets, calls)));
    }

    function _one(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _returnsToken0(uint256 pulled, uint256 returned) internal view returns (bytes memory input_) {
        address[] memory targets = new address[](2);
        bytes[] memory calls = new bytes[](2);
        targets[0] = address(token0);
        calls[0] = abi.encodeCall(token0.transferFrom, (address(router), address(venue), pulled));
        targets[1] = address(token0);
        calls[1] = abi.encodeCall(token0.transferFrom, (trader, address(router), returned));
        input_ = _leg(address(token0), address(token1), targets, calls);
    }

    function _lowersTheBalanceOf(LyingToken lying, uint256 to) internal view returns (bytes memory input_) {
        address[] memory targets = new address[](1);
        bytes[] memory calls = new bytes[](1);
        targets[0] = address(lying);
        calls[0] = abi.encodeCall(LyingToken.setBalance, (to));
        input_ = _leg(address(token0), address(lying), targets, calls);
    }

    function test_nordsternSwap_aRouteThatSendsTokenInToTheRouterReverts() public {
        vm.expectRevert(stdError.arithmeticError);
        vm.prank(trader);
        router.execute(NORDSTERN, _one(_returnsToken0(0, 1)));

        assertEq(token0.balanceOf(trader), STOCK, "the route's transfer was rolled back");
    }

    function test_nordsternSwap_aRouteThatReturnsOneWeiMoreTokenInThanItPulledReverts() public {
        token0.mint(address(router), HELD);

        vm.expectRevert(stdError.arithmeticError);
        vm.prank(trader);
        router.execute(NORDSTERN, _one(_returnsToken0(HELD, HELD + 1)));

        assertEq(token0.balanceOf(address(router)), HELD, "the router's balance is as it was");
        assertEq(token0.allowance(address(router), address(venue)), 0, "no approval survives the refused leg");
    }

    function test_nordsternSwap_aRouteThatReturnsExactlyTheTokenInItPulledMeasuresAZeroInput() public {
        token0.mint(address(router), HELD);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(venue), 0, 0);
        vm.prank(trader);
        router.execute(NORDSTERN, _one(_returnsToken0(HELD, HELD)));

        assertEq(token0.balanceOf(address(router)), HELD, "the router's balance is as it was");
        assertEq(token0.allowance(address(router), address(venue)), 0, "the approval was reset");
    }

    function test_nordsternSwap_aRouteThatReturnsOneWeiLessTokenInThanItPulledMeasuresOneWei() public {
        token0.mint(address(router), HELD);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(token1), address(venue), 1, 0);
        vm.prank(trader);
        router.execute(NORDSTERN, _one(_returnsToken0(HELD, HELD - 1)));
    }

    function test_nordsternSwap_aTokenOutWhoseRouterBalanceFallsDuringTheLegReverts() public {
        LyingToken lying = new LyingToken();
        lying.setBalance(HELD);

        vm.expectRevert(stdError.arithmeticError);
        vm.prank(trader);
        router.execute(NORDSTERN, _one(_lowersTheBalanceOf(lying, HELD - 1)));
    }

    function test_nordsternSwap_aTokenOutWhoseRouterBalanceIsUnchangedMeasuresAZeroOutput() public {
        LyingToken lying = new LyingToken();
        lying.setBalance(HELD);

        vm.expectEmit(true, true, true, true, address(router));
        emit IUniPoolRouter.AggregatorSwap(trader, address(token0), address(lying), address(venue), 0, 0);
        vm.prank(trader);
        router.execute(NORDSTERN, _one(_lowersTheBalanceOf(lying, HELD)));
    }

    function test_nordsternSwap_ethForcedOntoTheRouterDuringANativeInLegReverts() public {
        SelfDestructingPayer payer = new SelfDestructingPayer();
        vm.deal(address(payer), 1 ether);
        address[] memory targets = new address[](1);
        bytes[] memory calls = new bytes[](1);
        targets[0] = address(payer);
        calls[0] = abi.encodeCall(SelfDestructingPayer.pay, (address(router)));

        vm.expectRevert(stdError.arithmeticError);
        vm.prank(trader);
        router.execute(NORDSTERN, _one(_leg(NATIVE, address(token1), targets, calls)));

        assertEq(address(payer).balance, 1 ether, "the forced payment was rolled back");
    }

    function test_ensoSwap_aRouteThatSendsTokenInToTheRouterRevertsOnTheOtherVenueToo() public {
        router.setEnso(address(venue));

        vm.expectRevert(stdError.arithmeticError);
        vm.prank(trader);
        router.execute(ENSO, _one(_returnsToken0(0, 1)));
    }

    function test_nordsternSwap_anUnderflowingLegUnderTheAllowRevertFlagIsSkippedWholeAndTheBatchGoesOn() public {
        token0.mint(address(router), HELD);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _returnsToken0(HELD, HELD + 1);
        inputs[1] = abi.encode(address(token0), recipient, HELD, uint256(0));

        vm.prank(trader);
        router.execute(abi.encodePacked(NORDSTERN_TOLERATED, SWEEP), inputs);

        assertEq(token0.balanceOf(trader), STOCK, "the skipped leg moved nothing of the initiator's");
        assertEq(token0.balanceOf(recipient), HELD, "the command after the skipped leg ran on the untouched balance");
        assertEq(token0.allowance(address(router), address(venue)), 0, "no approval survives the skipped leg");
    }
}
