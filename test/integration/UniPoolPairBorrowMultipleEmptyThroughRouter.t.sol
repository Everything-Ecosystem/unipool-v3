// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { BorrowMultipleParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairBorrowMultipleEmptyThroughRouterTest is UniPoolPairFillFixture {
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant BORROW_ALLOW_REVERT =
        abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE) | uint8(Commands.FLAG_ALLOW_REVERT)));

    UniPoolRouter internal router;

    function setUp() public override {
        super.setUp();
        router = deployRouter(
            owner,
            address(factory),
            address(new DeployPermit2().deployPermit2()),
            address(new WETH9()),
            address(0xE450),
            address(0),
            address(0)
        );
        token0.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        token0.approve(address(router), type(uint256).max);
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _emptyBorrow() internal view returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(
            address(pair),
            BorrowMultipleParams({
                isToken0: false,
                loanParams: new LoanParams[](0),
                owner: ActionConstants.MSG_SENDER,
                to: borrower,
                callbackData: ""
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _assertNothingBorrowed(LoanId nextLoan, uint256 held0, uint256 held1) internal view {
        assertEq(LoanId.unwrap(_v().getNextLoanId()), LoanId.unwrap(nextLoan), "no loan id was taken");
        assertEq(_v().getTotalBorrowed1(), 0, "nothing was borrowed");
        assertEq(token0.balanceOf(borrower), held0, "no collateral left the borrower");
        assertEq(token1.balanceOf(borrower), held1, "no loan reached the borrower");
    }

    function test_routerBorrowMultiple_withNoLoans_isRefusedByThePairAsEmpty() public {
        LoanId nextLoan = _v().getNextLoanId();
        (uint256 held0, uint256 held1) = (token0.balanceOf(borrower), token1.balanceOf(borrower));

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairEmptyLoanParams.selector);
        router.execute(BORROW, _emptyBorrow());

        _assertNothingBorrowed(nextLoan, held0, held1);
    }

    function test_routerBorrowMultiple_withNoLoansAllowedToRevert_runsNothingAndKeepsTheExecute() public {
        LoanId nextLoan = _v().getNextLoanId();
        (uint256 held0, uint256 held1) = (token0.balanceOf(borrower), token1.balanceOf(borrower));

        vm.prank(borrower);
        router.execute(BORROW_ALLOW_REVERT, _emptyBorrow());

        _assertNothingBorrowed(nextLoan, held0, held1);
    }

    function test_routerBorrowMultiple_withNoLoansUnderItsPause_answersToThePauseFirst() public {
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = _v();
        factory.pause(Constants.PAUSE_BORROW_MULTIPLE, only);

        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_BORROW_MULTIPLE)
        );
        router.execute(BORROW, _emptyBorrow());
    }
}
