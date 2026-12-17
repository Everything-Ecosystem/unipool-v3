// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { BorrowMultipleParams, LoanParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract BorrowCallbackDataOverwrittenTest is UniPoolRouterFixture {
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));

    uint128 internal constant LOAN = 4000e18;
    uint256 internal constant FUNDS = 1_000_000e18;

    address internal user = makeAddr("user");
    address internal victim = makeAddr("victim");

    function setUp() public override {
        super.setUp();
        _fundAndApproveEveryPullPath(user);
        _fundAndApproveEveryPullPath(victim);
    }

    function _fundAndApproveEveryPullPath(address who) internal {
        token1.mint(who, FUNDS);
        vm.startPrank(who);
        token1.approve(address(router), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function _params(bytes memory callbackData) internal returns (BorrowMultipleParams memory params_) {
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = _buildToken0Borrow(user, LOAN, 6).loanParams;
        params_ = BorrowMultipleParams({
            isToken0: true,
            loanParams: loans,
            owner: ActionConstants.MSG_SENDER,
            to: ActionConstants.MSG_SENDER,
            callbackData: callbackData
        });
    }

    function _borrow(bytes memory callbackData, IUniPoolModule.PaymentType payment) internal returns (uint256 pulled_) {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), _params(callbackData), payment);
        uint256 pairBefore = token1.balanceOf(address(pair));
        vm.prank(user);
        LoanBook.routerExecute(router, BORROW, inputs);
        pulled_ = token1.balanceOf(address(pair)) - pairBefore;
        assertGt(pulled_, 0, "the pair pulled the collateral");
        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), 1, "the initiator owns the loan");
        assertEq(token0.balanceOf(user), LOAN, "the initiator received the borrow");
    }

    function _assertTheLockerPaid(uint256 pulled) internal view {
        assertEq(token1.balanceOf(victim), FUNDS, "the account the blob named paid nothing");
        assertEq(FUNDS - token1.balanceOf(user), pulled, "the locker paid the whole pull");
        assertEq(token1.balanceOf(address(router)), 0, "the router holds nothing");
    }

    function test_borrowMultiple_aCallbackDataNamingAnotherAccountAsTransferFromPayerIsOverwritten() public {
        uint256 pulled = _borrow(
            abi.encode(IUniPoolModule.PaymentType.TransferFrom, victim), IUniPoolModule.PaymentType.TransferFrom
        );

        _assertTheLockerPaid(pulled);
    }

    function test_borrowMultiple_aCallbackDataNamingAnotherAccountAsPermit2PayerIsOverwritten() public {
        uint256 pulled =
            _borrow(abi.encode(IUniPoolModule.PaymentType.Permit2, victim), IUniPoolModule.PaymentType.Permit2);

        _assertTheLockerPaid(pulled);
    }

    function test_borrowMultiple_aCallbackDataNamingAnotherPaymentTypeIsOverwrittenByTheCommands() public {
        vm.prank(user);
        token1.approve(address(router), 0);

        uint256 pulled =
            _borrow(abi.encode(IUniPoolModule.PaymentType.TransferFrom, victim), IUniPoolModule.PaymentType.Permit2);

        _assertTheLockerPaid(pulled);
        assertEq(token1.allowance(victim, address(router)), type(uint256).max, "the victim's approval is unspent");
    }

    function test_borrowMultiple_transferPayment_aCallbackDataNamingAPullFromAnotherAccountIsOverwritten() public {
        token1.mint(address(router), FUNDS);

        uint256 pulled =
            _borrow(abi.encode(IUniPoolModule.PaymentType.TransferFrom, victim), IUniPoolModule.PaymentType.Transfer);

        assertEq(token1.balanceOf(victim), FUNDS, "the account the blob named paid nothing");
        assertEq(token1.balanceOf(user), FUNDS, "the locker paid nothing");
        assertEq(FUNDS - token1.balanceOf(address(router)), pulled, "the router's own balance paid the whole pull");
    }

    function test_borrowMultiple_aCallbackDataThatIsNotAPaymentEncodingIsOverwritten() public {
        uint256 pulled = _borrow(hex"deadbeef", IUniPoolModule.PaymentType.TransferFrom);

        _assertTheLockerPaid(pulled);
    }

    function test_borrowMultiple_anEmptyCallbackDataPullsTheSameCollateralFromTheLocker() public {
        uint256 snapshot = vm.snapshotState();
        uint256 hostile = _borrow(
            abi.encode(IUniPoolModule.PaymentType.TransferFrom, victim), IUniPoolModule.PaymentType.TransferFrom
        );
        vm.revertToState(snapshot);

        uint256 plain = _borrow("", IUniPoolModule.PaymentType.TransferFrom);

        assertEq(plain, hostile, "the blob changes nothing the pair pulls");
        _assertTheLockerPaid(plain);
    }
}
