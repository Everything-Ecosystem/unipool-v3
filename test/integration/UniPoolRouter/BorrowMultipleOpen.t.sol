// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { BorrowMultipleParams, LoanId, LoanParams, PairToken } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract ShortPayingBorrower is IUniPoolPairBorrowCallback {
    function borrow(IUniPoolPair pair, BorrowMultipleParams calldata params) external {
        pair.borrowTracked(params);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address,
        bytes calldata
    ) external {
        token.transfer(to, amount + loanFee - 1);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool supports_) {
        supports_ =
            interfaceId == type(IUniPoolPairBorrowCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract UniPoolRouterBorrowMultipleOpenTest is UniPoolRouterFixture {
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));

    uint128 internal constant LOAN = 4000e18;
    uint256 internal constant LOANS = 3;

    address internal user = makeAddr("user");

    function setUp() public override {
        super.setUp();
        token1.mint(user, 1_000_000e18);
        vm.prank(user);
        token1.approve(address(router), type(uint256).max);
    }

    function test_borrowMultiple_sendsEveryBorrowedTokenToTheRecipient() public {
        uint256 userToken0Before = token0.balanceOf(user);
        uint256 pairToken0Before = token0.balanceOf(address(pair));

        _borrowRouted(_loans(user, ActionConstants.MSG_SENDER));

        assertEq(OwnedLoans.countActive(IUniPoolPair(address(pair)), user), LOANS, "the initiator owns every loan");
        assertEq(token0.balanceOf(user) - userToken0Before, LOANS * LOAN, "the recipient receives the whole borrow");
        assertEq(pairToken0Before - token0.balanceOf(address(pair)), LOANS * LOAN, "the pair keeps none of it");
        assertEq(token0.balanceOf(address(router)), 0, "the router keeps none of it");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_borrowMultiple_escrowsExactlyEachLoansCollateralAndPullsItWithTheFee() public {
        _setLoanFeePips(1000);
        (, uint128 escrowBefore,,,,) = IUniPoolPair(address(pair)).getSideLedger(false);
        (, uint256 feesBefore) = IUniPoolPair(address(pair)).getAccumulatedProtocolFees();
        uint256 pairToken1Before = token1.balanceOf(address(pair));
        uint256 userToken1Before = token1.balanceOf(user);

        _borrowRouted(_loans(user, ActionConstants.MSG_SENDER));

        uint256 collateral;
        LoanId[] memory owned = OwnedLoans.ids(IUniPoolPair(address(pair)), user);
        for (uint256 i; i < LOANS; ++i) {
            collateral += IUniPoolPair(address(pair)).getLoan(owned[i]).collateral;
        }
        (, uint128 escrowAfter,,,,) = IUniPoolPair(address(pair)).getSideLedger(false);
        (, uint256 feesAfter) = IUniPoolPair(address(pair)).getAccumulatedProtocolFees();
        uint256 fee = feesAfter - feesBefore;
        assertGt(fee, 0, "a nonzero rate books a fee");
        assertEq(escrowAfter - escrowBefore, collateral, "the escrow is credited by exactly the loans' collateral");
        assertEq(token1.balanceOf(address(pair)) - pairToken1Before, collateral + fee, "the pull is collateral + fee");
        assertEq(userToken1Before - token1.balanceOf(user), collateral + fee, "the initiator paid exactly that");
        assertEq(token1.balanceOf(address(router)), 0, "the router keeps no collateral");
        _assertPairNotShort(IUniPoolPair(address(pair)), token0, true, "pair token0");
        _assertPairNotShort(IUniPoolPair(address(pair)), token1, false, "pair token1");
    }

    function test_borrowMultiple_aCollateralPullOneWeiShortReverts() public {
        ShortPayingBorrower borrowerContract = new ShortPayingBorrower();
        token1.mint(address(borrowerContract), 1_000_000e18);
        BorrowMultipleParams memory params = _loans(address(borrowerContract), address(borrowerContract));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLoanFee.selector);
        borrowerContract.borrow(IUniPoolPair(address(pair)), params);

        assertEq(
            OwnedLoans.countActive(IUniPoolPair(address(pair)), address(borrowerContract)), 0, "no loan was booked"
        );
    }

    function _borrowRouted(BorrowMultipleParams memory params) internal {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), params, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(user);
        LoanBook.routerExecute(router, BORROW, inputs);
    }

    function _loans(address asOwner, address to) internal returns (BorrowMultipleParams memory params_) {
        int24 liquidationTick = _buildToken0Borrow(asOwner, LOAN, 6).loanParams.liquidationTick;
        LoanParams[] memory loans = new LoanParams[](LOANS);
        for (uint256 i; i < LOANS; ++i) {
            loans[i] = LoanParams({
                amountOut: LOAN, liquidationTick: liquidationTick + int16(int256(i)), maxCollateralIn: type(uint128).max
            });
        }
        params_ = BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: asOwner, to: to, callbackData: "" });
    }

    function _setLoanFeePips(uint24 pips) internal {
        PairToken[] memory tokens = new PairToken[](2);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        tokens[1] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setProtocolLoanFeePips(pips, tokens);
    }
}
