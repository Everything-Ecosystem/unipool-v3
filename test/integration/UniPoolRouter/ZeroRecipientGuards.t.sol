// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { SweepModule } from "../../../src/UniPoolRouter/SweepModule.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract ZeroRecipientGuardsTest is UniPoolRouterFixture {
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant SWAP_IN_HINTED = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED)));

    uint128 internal constant AMOUNT_IN = 1000e18;
    uint256 internal constant SWEPT = 10e18;
    address internal constant CODELESS_TOKEN = address(0xC0DE);

    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        token0.mint(trader, 2 * AMOUNT_IN);
        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);
    }

    function test_sweep_tokenToTheZeroAddress_revertsZeroAddress() public {
        token0.mint(address(router), SWEPT);

        vm.expectRevert(SweepModule.SweepModuleZeroAddress.selector);
        _run(SWEEP, _sweepInput(address(token0), address(0)));

        _run(SWEEP, _sweepInput(address(token0), recipient));
        assertEq(token0.balanceOf(recipient), SWEPT, "a named recipient is paid the same balance");
    }

    function test_sweep_ethToTheZeroAddress_revertsZeroAddress() public {
        vm.deal(address(router), SWEPT);

        vm.expectRevert(SweepModule.SweepModuleZeroAddress.selector);
        _run(SWEEP, _sweepInput(SweepModule.ETH, address(0)));

        _run(SWEEP, _sweepInput(SweepModule.ETH, recipient));
        assertEq(recipient.balance, SWEPT, "a named recipient is paid the same balance");
    }

    function test_sweep_nothingToSweepToTheZeroAddress_revertsZeroAddressForATokenAndForEth() public {
        assertEq(token0.balanceOf(address(router)), 0, "setup: the router holds no token0");
        assertEq(address(router).balance, 0, "setup: the router holds no ETH");

        vm.expectRevert(SweepModule.SweepModuleZeroAddress.selector);
        _run(SWEEP, _sweepInput(address(token0), address(0)));

        vm.expectRevert(SweepModule.SweepModuleZeroAddress.selector);
        _run(SWEEP, _sweepInput(SweepModule.ETH, address(0)));
    }

    function test_sweep_zeroRecipientRevertsZeroAddressBeforeAnyBalanceIsRead() public {
        token0.mint(address(router), SWEPT);
        vm.deal(address(router), SWEPT);

        vm.expectRevert(SweepModule.SweepModuleZeroAddress.selector);
        _run(SWEEP, abi.encode(address(token0), address(0), SWEPT + 1, uint256(0)));
        vm.expectRevert(SweepModule.SweepModuleZeroAddress.selector);
        _run(SWEEP, abi.encode(SweepModule.ETH, address(0), SWEPT + 1, uint256(0)));
        vm.expectRevert(SweepModule.SweepModuleZeroAddress.selector);
        _run(SWEEP, abi.encode(CODELESS_TOKEN, address(0), uint256(0), uint256(0)));

        vm.expectRevert(SweepModule.SweepModuleInsufficientToken.selector);
        _run(SWEEP, abi.encode(address(token0), recipient, SWEPT + 1, uint256(0)));
        vm.expectRevert(SweepModule.SweepModuleInsufficientETH.selector);
        _run(SWEEP, abi.encode(SweepModule.ETH, recipient, SWEPT + 1, uint256(0)));
    }

    function test_swapExactIn_zeroRecipient_revertsZeroAddress() public {
        vm.expectRevert(IUniPoolModule.UniPoolModuleZeroAddress.selector);
        _run(SWAP_IN, _swapInput(address(0)));

        _run(SWAP_IN, _swapInput(recipient));
        assertGt(token1.balanceOf(recipient), 0, "the same swap pays a named recipient");
    }

    function test_swapExactInHinted_zeroRecipient_revertsZeroAddress() public {
        vm.expectRevert(IUniPoolModule.UniPoolModuleZeroAddress.selector);
        _run(SWAP_IN_HINTED, abi.encodePacked(_swapInput(address(0)), uint256(1)));

        _run(SWAP_IN_HINTED, abi.encodePacked(_swapInput(recipient), uint256(1)));
        assertGt(token1.balanceOf(recipient), 0, "the same swap pays a named recipient");
    }

    function _run(bytes memory command, bytes memory input) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = input;
        vm.prank(trader);
        router.execute(command, inputs);
    }

    function _sweepInput(address token, address to) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, to, uint256(0), uint256(0));
    }

    function _swapInput(address to) internal view returns (bytes memory input_) {
        input_ = abi.encode(
            uint256(AMOUNT_IN),
            uint128(0),
            _path(address(token0), address(token1)),
            to,
            IUniPoolModule.PaymentType.TransferFrom
        );
    }
}
