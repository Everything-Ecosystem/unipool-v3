// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract Permit2BatchForeignOwnerTest is UniPoolRouterFixture {
    bytes1 internal constant PULL_BATCH = bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM_BATCH));
    bytes1 internal constant FLASH = bytes1(uint8(Commands.UNIPOOL_FLASH));

    uint160 internal constant OWN = 5e18;
    uint160 internal constant FOREIGN = 3e18;
    uint256 internal constant AMOUNT = 20_000e18;

    address internal victim = makeAddr("victim");

    function setUp() public override {
        super.setUp();
        _fund(trader);
        _fund(victim);
    }

    function test_permit2TransferFromBatch_aForeignEntryAfterTheInitiatorsOwn_refusesTheWholeBatch() public {
        IAllowanceTransfer.AllowanceTransferDetails[] memory batch =
            new IAllowanceTransfer.AllowanceTransferDetails[](3);
        batch[0] = _entry(trader, address(router), OWN, address(token0));
        batch[1] = _entry(trader, borrower, OWN, address(token1));
        batch[2] = _entry(victim, trader, FOREIGN, address(token0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(batch);

        vm.expectCall(address(permit2), "", 0);
        vm.expectRevert(IUniPoolRouter.RouterInvalidPermit2From.selector);
        vm.prank(trader);
        router.execute(abi.encodePacked(PULL_BATCH), inputs);
    }

    function test_permit2TransferFromBatch_insideAFlashSubBatch_pullsOnlyFromTheInitiatorNeverFromTheRouter() public {
        uint256 pairBefore = token1.balanceOf(address(pair));
        IAllowanceTransfer.AllowanceTransferDetails[] memory batch =
            new IAllowanceTransfer.AllowanceTransferDetails[](2);
        batch[0] = _entry(trader, address(router), OWN, address(token0));
        batch[1] = _entry(trader, borrower, OWN, address(token1));
        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH), _flashOf(batch));
        assertEq(token0.balanceOf(address(router)), OWN, "inside the flash the initiator's own entry lands");
        assertEq(token1.balanceOf(borrower), OWN, "inside the flash the initiator's own entry lands");
        assertEq(token1.balanceOf(address(pair)), pairBefore, "the source is whole");

        batch[1] = _entry(address(router), trader, FOREIGN, address(token1));
        vm.expectCall(address(permit2), "", 0);
        vm.expectRevert(IUniPoolRouter.RouterInvalidPermit2From.selector);
        vm.prank(trader);
        router.execute(abi.encodePacked(FLASH), _flashOf(batch));
    }

    function _flashOf(IAllowanceTransfer.AllowanceTransferDetails[] memory batch)
        internal
        view
        returns (bytes[] memory inputs_)
    {
        bytes[] memory subInputs = new bytes[](1);
        subInputs[0] = abi.encode(batch);
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(address(pair), address(token1), AMOUNT, abi.encodePacked(PULL_BATCH), subInputs);
    }

    function _entry(address from, address to, uint160 amount, address token)
        internal
        pure
        returns (IAllowanceTransfer.AllowanceTransferDetails memory entry_)
    {
        entry_ = IAllowanceTransfer.AllowanceTransferDetails({ from: from, to: to, amount: amount, token: token });
    }

    function _fund(address account) internal {
        token0.mint(account, 100e18);
        token1.mint(account, 100e18);
        vm.startPrank(account);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }
}
