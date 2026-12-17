// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { PermitHash } from "permit2/src/libraries/PermitHash.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";

contract Permit2PermitFailureTest is Test {
    bytes1 internal constant PERMIT = bytes1(uint8(Commands.PERMIT2_PERMIT));
    bytes1 internal constant PERMIT_BATCH = bytes1(uint8(Commands.PERMIT2_PERMIT_BATCH));
    bytes1 internal constant PULL = bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM));
    bytes1 internal constant PULL_BATCH = bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM_BATCH));

    uint160 internal constant AMOUNT = 1000e18;

    IAllowanceTransfer internal permit2;
    UniPoolRouter internal router;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    address internal user;
    uint256 internal userKey;
    address internal frontRunner = makeAddr("front runner");
    address internal recipient = makeAddr("recipient");

    function setUp() public {
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        router = deployRouter(
            address(this), address(0xDEAD), address(permit2), address(0xDEAD), address(0xDEAD), address(0), address(0)
        );
        tokenA = new MockERC20("Mock A", "MCKA");
        tokenB = new MockERC20("Mock B", "MCKB");
        (user, userKey) = makeAddrAndKey("user");
        tokenA.mint(user, AMOUNT);
        tokenB.mint(user, AMOUNT);
        vm.startPrank(user);
        tokenA.approve(address(permit2), type(uint256).max);
        tokenB.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function test_permit2Permit_frontRunUnflagged_revertsExecutionFailedWithPermit2sInvalidNonce() public {
        bytes[] memory inputs = _permitThenPull();
        bytes memory commands = abi.encodePacked(PERMIT, PULL);
        _assertLandsWhenNobodyFrontRuns(commands, inputs);
        _frontRunThePermit();

        vm.prank(user);
        vm.expectRevert(_executionFailedAtTheFirstCommandWithInvalidNonce());
        router.execute(commands, inputs);
    }

    function test_permit2Permit_frontRunFlagged_theBatchContinuesAndPullsOnTheAllowanceInPlace() public {
        bytes[] memory inputs = _permitThenPull();
        _frontRunThePermit();

        vm.prank(user);
        router.execute(abi.encodePacked(PERMIT | Commands.FLAG_ALLOW_REVERT, PULL), inputs);

        _assertPulledOnTheFrontRunAllowance(tokenA);
    }

    function test_permit2PermitBatch_frontRunUnflagged_revertsExecutionFailedWithPermit2sInvalidNonce() public {
        bytes[] memory inputs = _permitBatchThenPullBatch();
        bytes memory commands = abi.encodePacked(PERMIT_BATCH, PULL_BATCH);
        _assertLandsWhenNobodyFrontRuns(commands, inputs);
        _frontRunTheBatchPermit();

        vm.prank(user);
        vm.expectRevert(_executionFailedAtTheFirstCommandWithInvalidNonce());
        router.execute(commands, inputs);
    }

    function test_permit2PermitBatch_frontRunFlagged_theBatchContinuesAndPullsOnTheAllowancesInPlace() public {
        bytes[] memory inputs = _permitBatchThenPullBatch();
        _frontRunTheBatchPermit();

        vm.prank(user);
        router.execute(abi.encodePacked(PERMIT_BATCH | Commands.FLAG_ALLOW_REVERT, PULL_BATCH), inputs);

        _assertPulledOnTheFrontRunAllowance(tokenA);
        _assertPulledOnTheFrontRunAllowance(tokenB);
    }

    function _assertLandsWhenNobodyFrontRuns(bytes memory commands, bytes[] memory inputs) internal {
        uint256 snapshot = vm.snapshotState();
        vm.prank(user);
        router.execute(commands, inputs);
        assertEq(tokenA.balanceOf(recipient), AMOUNT, "setup: the unflagged batch lands when nobody front-runs it");
        vm.revertToState(snapshot);
    }

    function _assertPulledOnTheFrontRunAllowance(MockERC20 token) internal view {
        assertEq(token.balanceOf(recipient), AMOUNT, "the pull that follows the failed permit paid the recipient");
        assertEq(token.balanceOf(user), 0, "from the initiator");
        (uint160 left,, uint48 nonce) = permit2.allowance(user, address(token), address(router));
        assertEq(left, 0, "on the allowance the front-runner's submission set");
        assertEq(nonce, 1, "the permit was accepted once, from the front-runner");
    }

    function _frontRunThePermit() internal {
        (IAllowanceTransfer.PermitSingle memory permitSingle, bytes memory signature) = _signedPermit();
        vm.prank(frontRunner);
        permit2.permit(user, permitSingle, signature);
        _assertAllowanceInPlace(tokenA);
    }

    function _frontRunTheBatchPermit() internal {
        (IAllowanceTransfer.PermitBatch memory permitBatch, bytes memory signature) = _signedPermitBatch();
        vm.prank(frontRunner);
        permit2.permit(user, permitBatch, signature);
        _assertAllowanceInPlace(tokenA);
        _assertAllowanceInPlace(tokenB);
    }

    function _assertAllowanceInPlace(MockERC20 token) internal view {
        (uint160 allowed,, uint48 nonce) = permit2.allowance(user, address(token), address(router));
        assertEq(allowed, AMOUNT, "setup: the front-run permit set the allowance");
        assertEq(nonce, 1, "setup: and consumed the permit's nonce");
    }

    function _permitThenPull() internal view returns (bytes[] memory inputs_) {
        (IAllowanceTransfer.PermitSingle memory permitSingle, bytes memory signature) = _signedPermit();
        inputs_ = new bytes[](2);
        inputs_[0] = abi.encode(permitSingle, signature);
        inputs_[1] = abi.encode(address(tokenA), recipient, AMOUNT);
    }

    function _permitBatchThenPullBatch() internal view returns (bytes[] memory inputs_) {
        (IAllowanceTransfer.PermitBatch memory permitBatch, bytes memory signature) = _signedPermitBatch();
        IAllowanceTransfer.AllowanceTransferDetails[] memory pulls =
            new IAllowanceTransfer.AllowanceTransferDetails[](2);
        pulls[0] = IAllowanceTransfer.AllowanceTransferDetails({
            from: user, to: recipient, amount: AMOUNT, token: address(tokenA)
        });
        pulls[1] = IAllowanceTransfer.AllowanceTransferDetails({
            from: user, to: recipient, amount: AMOUNT, token: address(tokenB)
        });
        inputs_ = new bytes[](2);
        inputs_[0] = abi.encode(permitBatch, signature);
        inputs_[1] = abi.encode(pulls);
    }

    function _signedPermit()
        internal
        view
        returns (IAllowanceTransfer.PermitSingle memory permitSingle_, bytes memory signature_)
    {
        permitSingle_ = IAllowanceTransfer.PermitSingle({
            details: _details(tokenA), spender: address(router), sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        signature_ = _sign(PermitHash.hash(permitSingle_));
    }

    function _signedPermitBatch()
        internal
        view
        returns (IAllowanceTransfer.PermitBatch memory permitBatch_, bytes memory signature_)
    {
        IAllowanceTransfer.PermitDetails[] memory details = new IAllowanceTransfer.PermitDetails[](2);
        details[0] = _details(tokenA);
        details[1] = _details(tokenB);
        permitBatch_ = IAllowanceTransfer.PermitBatch({
            details: details, spender: address(router), sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        signature_ = _sign(PermitHash.hash(permitBatch_));
    }

    function _details(MockERC20 token) internal view returns (IAllowanceTransfer.PermitDetails memory details_) {
        details_ = IAllowanceTransfer.PermitDetails({
            token: address(token), amount: AMOUNT, expiration: uint48(vm.getBlockTimestamp() + 1 days), nonce: 0
        });
    }

    function _sign(bytes32 permitHash) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(userKey, keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), permitHash)));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _executionFailedAtTheFirstCommandWithInvalidNonce() internal pure returns (bytes memory error_) {
        error_ = abi.encodeWithSelector(
            IUniPoolRouter.RouterExecutionFailed.selector, 0, abi.encodeWithSignature("InvalidNonce()")
        );
    }
}
