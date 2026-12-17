// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { BorrowMultipleParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { deployRouter } from "../utils/RouterProxy.sol";

contract MockPair {
    address public lastOwner;
    address public lastTo;

    function borrow(BorrowMultipleParams calldata params)
        external
        returns (LoanId[] memory loanIds_, uint128 collateral_, bytes memory batch_)
    {
        lastOwner = params.owner;
        lastTo = params.to;
        loanIds_ = new LoanId[](1);
        loanIds_[0] = LoanId.wrap(1);
        return (loanIds_, 0, batch_);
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

contract UniPoolRouterBorrowOwnerTest is Test {
    address internal constant MSG_SENDER = address(1);
    address internal constant ADDRESS_THIS = address(2);
    address internal constant USER = address(0xBEEF);

    bytes internal constant BORROW_MULTIPLE_COMMAND = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));

    MockPair internal pair;
    UniPoolRouter internal router;

    function setUp() public {
        pair = new MockPair();
        MockFactory factory = new MockFactory(address(pair));
        router = deployRouter(
            address(this), address(factory), address(0xDEAD), address(0xDEAD), address(0xDEAD), address(0), address(0)
        );
    }

    function test_borrowMultiple_recipientAddressThis_stillAllowed() public {
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] = LoanParams({ amountOut: 1, liquidationTick: 0, maxCollateralIn: type(uint128).max });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: true, loanParams: loanParams, owner: USER, to: ADDRESS_THIS, callbackData: bytes("")
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), params, IUniPoolModule.PaymentType.Transfer);

        LoanBook.routerExecute(router, BORROW_MULTIPLE_COMMAND, inputs);

        assertEq(pair.lastOwner(), USER);
        assertEq(pair.lastTo(), address(router));
    }

    function test_borrowMultiple_ownerAddressThis_reverts() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _borrowMultipleInput(ADDRESS_THIS);

        vm.expectRevert(IUniPoolRouter.RouterInvalidOwner.selector);
        LoanBook.routerExecute(router, BORROW_MULTIPLE_COMMAND, inputs);
    }

    function test_borrowMultiple_ownerRouterAddress_reverts() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _borrowMultipleInput(address(router));

        vm.expectRevert(IUniPoolRouter.RouterInvalidOwner.selector);
        LoanBook.routerExecute(router, BORROW_MULTIPLE_COMMAND, inputs);
    }

    function test_borrowMultiple_ownerZero_reverts() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _borrowMultipleInput(address(0));

        vm.expectRevert(IUniPoolRouter.RouterInvalidOwner.selector);
        LoanBook.routerExecute(router, BORROW_MULTIPLE_COMMAND, inputs);
    }

    function test_borrowMultiple_ownerEoa_passesOwnerGuard() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _borrowMultipleInput(USER);

        LoanBook.routerExecute(router, BORROW_MULTIPLE_COMMAND, inputs);

        assertEq(pair.lastOwner(), USER);
    }

    function test_borrowMultiple_ownerMsgSender_resolvesToLocker() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _borrowMultipleInput(MSG_SENDER);

        vm.prank(USER);
        LoanBook.routerExecute(router, BORROW_MULTIPLE_COMMAND, inputs);

        assertEq(pair.lastOwner(), USER);
    }

    function _borrowMultipleInput(address owner) internal view returns (bytes memory) {
        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] = LoanParams({ amountOut: 1, liquidationTick: 0, maxCollateralIn: type(uint128).max });
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: true, loanParams: loanParams, owner: owner, to: USER, callbackData: bytes("")
        });
        return abi.encode(address(pair), params, IUniPoolModule.PaymentType.Transfer);
    }
}
