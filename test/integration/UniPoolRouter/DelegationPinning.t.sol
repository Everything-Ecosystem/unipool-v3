// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { Action, Delegation, LoanId, RepayParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolRouterDelegationPinningTest is UniPoolRouterFixture {
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant TOLERANT_EXECUTE_FOR =
        abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)) | Commands.FLAG_ALLOW_REVERT);

    uint128 internal constant DEBT = 10_000e18;
    uint128 internal constant SUPPLY = 5000e18;

    address internal user;
    uint256 internal userKey;
    address internal mallory;

    LoanId internal loanId;
    uint128 internal collateral;

    function setUp() public override {
        super.setUp();
        (user, userKey) = makeAddrAndKey("user");
        mallory = makeAddr("mallory");
        loanId = _openToken0Loan(user, DEBT, 40);
        collateral = IUniPoolPair(address(pair)).getLoan(loanId).collateral;
        token0.mint(mallory, 2 * DEBT);
        vm.prank(mallory);
        token0.approve(address(pair), type(uint256).max);
    }

    function test_executeFor_unpinnedCloseIsRefusedByTheRouter() public {
        Delegation memory delegation = _closeDelegation(address(0));
        bytes[] memory batch = _closeBatch(delegation, _sign(delegation), DEBT);

        vm.prank(user);
        vm.expectRevert(IUniPoolRouter.RouterInvalidExecutor.selector);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP, SWEEP), batch);

        _assertLoanUntouched();
    }

    function test_executeFor_delegationPinnedToAnotherExecutorIsRefusedByTheRouter() public {
        Delegation memory delegation = _closeDelegation(mallory);
        bytes[] memory batch = _closeBatch(delegation, _sign(delegation), DEBT);

        vm.prank(user);
        vm.expectRevert(IUniPoolRouter.RouterInvalidExecutor.selector);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP, SWEEP), batch);

        _assertLoanUntouched();
    }

    function test_executeFor_unpinnedDelegationUnderTheAllowRevertFlagRunsNothing() public {
        Delegation memory delegation = _closeDelegation(address(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));

        vm.prank(user);
        LoanBook.routerExecute(router, TOLERANT_EXECUTE_FOR, inputs);

        _assertLoanUntouched();
    }

    function test_executeFor_unpinnedCloseReplayedOnThePairIsRefused() public {
        Delegation memory delegation = _closeDelegation(address(0));
        bytes memory signature = _sign(delegation);
        bytes[] memory batch = _closeBatch(delegation, signature, DEBT);
        vm.prank(user);
        vm.expectRevert(IUniPoolRouter.RouterInvalidExecutor.selector);
        LoanBook.routerExecute(router, abi.encodePacked(FLASH, SWEEP, SWEEP), batch);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        IUniPoolPairCore(address(pair)).executeFor(user, delegation, signature);

        bytes[] memory sweep = new bytes[](1);
        sweep[0] = abi.encode(address(token1), mallory, uint256(0), uint256(0));
        vm.prank(mallory);
        LoanBook.routerExecute(router, SWEEP, sweep);

        assertEq(token1.balanceOf(mallory), 0, "mallory swept nothing");
        assertEq(token0.balanceOf(mallory), 2 * DEBT, "mallory paid nothing");
        _assertLoanUntouched();
    }

    function test_executeFor_routerPinnedDelegationReplayedOnThePairIsRefused() public {
        Delegation memory delegation = _closeDelegation(address(router));
        bytes memory signature = _sign(delegation);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        IUniPoolPairCore(address(pair)).executeFor(user, delegation, signature);

        _assertLoanUntouched();
    }

    function test_executeFor_unpinnedSupplyExitToTheRouterReplayedOnThePairIsRefused() public {
        token0.mint(user, SUPPLY);
        vm.startPrank(user);
        token0.approve(address(pair), SUPPLY);
        (uint128 shares,) = IUniPoolPair(address(pair)).lendAssets(true, SUPPLY, address(0));
        vm.stopPrank();
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_ASSETS), data: abi.encode(true, SUPPLY, address(router))
        });
        Delegation memory delegation = _delegation(actions, address(0));
        bytes memory signature = _sign(delegation);

        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairDelegationUnpinned.selector);
        IUniPoolPairCore(address(pair)).executeFor(user, delegation, signature);

        (, uint128 positionShares,) = IUniPoolPair(address(pair)).getSupplyPosition(user, true);
        assertEq(positionShares, shares, "the supply position is untouched");
        assertEq(token0.balanceOf(address(router)), 0, "nothing reached the router");
    }

    function test_executeFor_unpinnedRepayPayingItsSignerStillRunsOnThePair() public {
        uint256 userToken1Before = token1.balanceOf(user);
        Action[] memory actions = new Action[](1);
        actions[0] = _repayAction(user, "");
        Delegation memory delegation = _delegation(actions, address(0));
        bytes memory signature = _sign(delegation);

        vm.prank(mallory);
        IUniPoolPairCore(address(pair)).executeFor(user, delegation, signature);

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 0, "the loan is closed");
        assertEq(token1.balanceOf(user) - userToken1Before, collateral, "the collateral went to the signer");
        assertEq(2 * DEBT - token0.balanceOf(mallory), DEBT, "the submitter paid the same-block debt");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function _assertLoanUntouched() internal view {
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 1, "the loan is still open");
        assertEq(IUniPoolPair(address(pair)).getNonceBitmap(user, 0), 0, "the signature is still unused");
        assertEq(token0.balanceOf(address(router)), 0, "the router holds no token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router holds no token1");
    }

    function _closeDelegation(address executor) internal view returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] = _repayAction(address(router), abi.encode(IUniPoolModule.PaymentType.Transfer, address(router)));
        delegation_ = _delegation(actions, executor);
    }

    function _repayAction(address to, bytes memory callbackData) internal view returns (Action memory action_) {
        action_ = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: DEBT,
                    to: to,
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: true,
                    callbackData: callbackData
                })
            )
        });
    }

    function _delegation(Action[] memory actions, address executor)
        internal
        view
        returns (Delegation memory delegation_)
    {
        delegation_ = Delegation({
            actions: actions,
            executor: executor,
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _closeBatch(Delegation memory delegation, bytes memory signature, uint256 flashAmount)
        internal
        view
        returns (bytes[] memory outer_)
    {
        address[] memory path = _path(address(token1), address(token0));
        bytes[] memory sub = new bytes[](2);
        sub[0] = abi.encode(address(pair), delegation, signature, LoanBook.batchesFor(address(pair), delegation));
        sub[1] = abi.encode(
            collateral, uint128(0), path, ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.Transfer
        );
        outer_ = new bytes[](3);
        outer_[0] = abi.encode(address(pair), address(token0), flashAmount, abi.encodePacked(EXECUTE_FOR, SWAP_IN), sub);
        outer_[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        outer_[2] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(userKey, IUniPoolPair(address(pair)).hashDelegation(user, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }
}
