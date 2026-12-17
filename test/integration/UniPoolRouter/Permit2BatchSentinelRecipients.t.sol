// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract Permit2BatchSentinelRecipientsTest is UniPoolRouterFixture {
    address internal constant MSG_SENDER = ActionConstants.MSG_SENDER;
    address internal constant ADDRESS_THIS = ActionConstants.ADDRESS_THIS;

    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant PULL_BATCH = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM_BATCH)));

    uint160 internal constant AMOUNT0 = 5e18;
    uint160 internal constant AMOUNT1 = 7e18;

    function setUp() public override {
        super.setUp();
        token0.mint(trader, 2 * AMOUNT0);
        token1.mint(trader, 2 * AMOUNT1);
        vm.startPrank(trader);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function _one(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _batch(address to0, address to1) internal view returns (bytes[] memory inputs_) {
        IAllowanceTransfer.AllowanceTransferDetails[] memory batch =
            new IAllowanceTransfer.AllowanceTransferDetails[](2);
        batch[0] = IAllowanceTransfer.AllowanceTransferDetails({
            from: trader, to: to0, amount: AMOUNT0, token: address(token0)
        });
        batch[1] = IAllowanceTransfer.AllowanceTransferDetails({
            from: trader, to: to1, amount: AMOUNT1, token: address(token1)
        });
        inputs_ = _one(abi.encode(batch));
    }

    function test_sentinels_areTheAddressesOneAndTwo() public pure {
        assertEq(MSG_SENDER, address(1));
        assertEq(ADDRESS_THIS, address(2));
    }

    function test_permit2TransferFromBatch_paysTheMsgSenderSentinelAsTheLiteralAddressOne() public {
        uint256 traderBefore = token0.balanceOf(trader);

        vm.prank(trader);
        router.execute(PULL_BATCH, _batch(MSG_SENDER, borrower));

        assertEq(token0.balanceOf(MSG_SENDER), AMOUNT0, "the batch paid address(1)");
        assertEq(traderBefore - token0.balanceOf(trader), AMOUNT0, "the initiator was not paid back");
        assertEq(token0.balanceOf(address(router)), 0, "nothing landed on the router");
    }

    function test_permit2TransferFromBatch_paysTheAddressThisSentinelAsTheLiteralAddressTwo() public {
        vm.prank(trader);
        router.execute(PULL_BATCH, _batch(borrower, ADDRESS_THIS));

        assertEq(token1.balanceOf(ADDRESS_THIS), AMOUNT1, "the batch paid address(2)");
        assertEq(token1.balanceOf(address(router)), 0, "nothing landed on the router");
    }

    function test_permit2TransferFromBatch_bothSentinelsInOneBatchAreBothPaidLiterally() public {
        vm.prank(trader);
        router.execute(PULL_BATCH, _batch(MSG_SENDER, ADDRESS_THIS));

        assertEq(token0.balanceOf(MSG_SENDER), AMOUNT0, "the batch paid address(1)");
        assertEq(token1.balanceOf(ADDRESS_THIS), AMOUNT1, "the batch paid address(2)");
        assertEq(token0.balanceOf(address(router)) + token1.balanceOf(address(router)), 0, "the router holds nothing");
    }

    function test_permit2TransferFrom_resolvesTheAddressThisSentinelToTheRouterWhereTheBatchDoesNot() public {
        vm.prank(trader);
        router.execute(PULL, _one(abi.encode(address(token1), ADDRESS_THIS, AMOUNT1)));

        assertEq(token1.balanceOf(address(router)), AMOUNT1, "the single pull landed on the router");
        assertEq(token1.balanceOf(ADDRESS_THIS), 0, "address(2) was paid nothing");
    }

    function test_permit2TransferFrom_resolvesTheMsgSenderSentinelToTheInitiatorWhereTheBatchDoesNot() public {
        uint256 traderBefore = token0.balanceOf(trader);

        vm.prank(trader);
        router.execute(PULL, _one(abi.encode(address(token0), MSG_SENDER, AMOUNT0)));

        assertEq(token0.balanceOf(trader), traderBefore, "the single pull paid the initiator back");
        assertEq(token0.balanceOf(MSG_SENDER), 0, "address(1) was paid nothing");
    }
}
