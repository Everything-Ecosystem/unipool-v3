// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { BorrowMultipleParams, LoanInfo, LoanParams, PairToken } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { UniPoolFactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { ZeroTransferRevertingERC20 } from "../UniPoolPairBorrowZeroLoanFee.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;

contract UniPoolRouterBorrowZeroLoanFeeTest is UniPoolRouterFixture {
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint128 internal constant AMOUNT_OUT = 15_000e18;
    uint160 internal constant ROUTER_FUNDING = 1_000_000e18;
    uint24 internal constant NONZERO_FEE_PIPS = 1000;

    ZeroTransferRevertingERC20 internal debtToken;
    ZeroTransferRevertingERC20 internal collateralToken;
    IUniPoolPair internal zeroPair;

    function setUp() public override {
        super.setUp();
        ZeroTransferRevertingERC20 a = new ZeroTransferRevertingERC20();
        ZeroTransferRevertingERC20 b = new ZeroTransferRevertingERC20();
        (debtToken, collateralToken) = address(a) < address(b) ? (a, b) : (b, a);
        debtToken.mint(owner, 2_000_000e18);
        collateralToken.mint(owner, 1_000_000e18);
        debtToken.approve(address(factory), type(uint256).max);
        collateralToken.approve(address(factory), type(uint256).max);
        (zeroPair,) = createOpenPair(
            factory, address(debtToken), address(collateralToken), 10_000, 2_000_000e18, 1_000_000e18, lp
        );

        collateralToken.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        collateralToken.approve(address(router), type(uint256).max);
        collateralToken.approve(address(permit2), type(uint256).max);
        collateralToken.approve(address(zeroPair), type(uint256).max);
        vm.stopPrank();
    }

    function test_borrowMultiple_zeroFeeByTransferPaysExactlyTheCollateral() public {
        _assertZeroFeeRoutedBorrow(IUniPoolModule.PaymentType.Transfer);
    }

    function test_borrowMultiple_zeroFeeByTransferFromPaysExactlyTheCollateral() public {
        _assertZeroFeeRoutedBorrow(IUniPoolModule.PaymentType.TransferFrom);
    }

    function test_borrowMultiple_zeroFeeByPermit2PaysExactlyTheCollateral() public {
        _assertZeroFeeRoutedBorrow(IUniPoolModule.PaymentType.Permit2);
    }

    function test_borrowMultiple_nonzeroFeeByTransferChargesExactlyTheBookedFee() public {
        _assertNonzeroFeeRoutedBorrow(IUniPoolModule.PaymentType.Transfer);
    }

    function test_borrowMultiple_nonzeroFeeByTransferFromChargesExactlyTheBookedFee() public {
        _assertNonzeroFeeRoutedBorrow(IUniPoolModule.PaymentType.TransferFrom);
    }

    function test_borrowMultiple_nonzeroFeeByPermit2ChargesExactlyTheBookedFee() public {
        _assertNonzeroFeeRoutedBorrow(IUniPoolModule.PaymentType.Permit2);
    }

    function test_borrow_directZeroFeePullsWhatEveryRoutedModePays() public {
        _setLoanFeePips(0);
        uint256 snapshot = vm.snapshotState();

        (uint256 directSpent, uint256 directCollateral, uint256 directFee) = _borrowDirect();
        assertEq(directFee, 0, "a zero rate books no fee on the direct path");
        assertEq(directSpent, directCollateral, "the direct path pulls exactly the collateral");

        for (uint8 mode = 1; mode <= 3; ++mode) {
            vm.revertToState(snapshot);
            (uint256 spent, uint256 collateral, uint256 fee) = _borrowRouted(IUniPoolModule.PaymentType(mode));
            assertEq(fee, directFee, "the routed borrow books the direct fee");
            assertEq(collateral, directCollateral, "the routed borrow escrows the direct collateral");
            assertEq(spent, directSpent, "the routed borrow costs what the direct borrow costs");
        }
    }

    function testFuzz_borrowMultiple_chargesExactlyTheBookedFeeOnEveryPaymentMode(uint24 feePips, uint8 mode) public {
        feePips = uint24(bound(feePips, 0, UniPoolFactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS));
        IUniPoolModule.PaymentType payment = IUniPoolModule.PaymentType(bound(mode, 1, 3));
        _setLoanFeePips(feePips);

        (uint256 spent, uint256 collateral, uint256 fee) = _borrowRouted(payment);

        assertEq(fee == 0, feePips == 0, "the fee is zero exactly when the rate is");
        assertEq(spent, collateral + fee, "the borrower pays the collateral plus the booked fee");
    }

    function _assertZeroFeeRoutedBorrow(IUniPoolModule.PaymentType payment) internal {
        _setLoanFeePips(0);

        (uint256 spent, uint256 collateral, uint256 fee) = _borrowRouted(payment);

        assertEq(fee, 0, "a zero rate books no fee");
        assertGt(collateral, 0, "the loan escrows collateral");
        assertEq(spent, collateral, "the borrower pays exactly the collateral");
    }

    function _assertNonzeroFeeRoutedBorrow(IUniPoolModule.PaymentType payment) internal {
        _setLoanFeePips(NONZERO_FEE_PIPS);

        (uint256 spent, uint256 collateral, uint256 fee) = _borrowRouted(payment);

        assertGt(fee, 0, "a nonzero rate books a fee");
        assertEq(spent, collateral + fee, "the borrower pays the collateral plus exactly the booked fee");
    }

    function _borrowRouted(IUniPoolModule.PaymentType payment)
        internal
        returns (uint256 spent_, uint256 collateral_, uint256 fee_)
    {
        BorrowMultipleParams memory params = _borrowParams();
        uint256 borrowerBefore = collateralToken.balanceOf(borrower);
        uint256 pairBefore = collateralToken.balanceOf(address(zeroPair));
        (, uint256 feesBefore) = zeroPair.getAccumulatedProtocolFees();

        if (payment == IUniPoolModule.PaymentType.Transfer) {
            bytes[] memory inputs = new bytes[](3);
            inputs[0] = abi.encode(address(collateralToken), ActionConstants.ADDRESS_THIS, ROUTER_FUNDING);
            inputs[1] = abi.encode(address(zeroPair), params, payment);
            inputs[2] = abi.encode(address(collateralToken), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
            vm.prank(borrower);
            LoanBook.routerExecute(router, abi.encodePacked(PULL, BORROW, SWEEP), inputs);
        } else {
            bytes[] memory inputs = new bytes[](1);
            inputs[0] = abi.encode(address(zeroPair), params, payment);
            vm.prank(borrower);
            LoanBook.routerExecute(router, BORROW, inputs);
        }

        (spent_, collateral_, fee_) = _settled(borrowerBefore, pairBefore, feesBefore);
    }

    function _borrowDirect() internal returns (uint256 spent_, uint256 collateral_, uint256 fee_) {
        BorrowMultipleParams memory params = _borrowParams();
        uint256 borrowerBefore = collateralToken.balanceOf(borrower);
        uint256 pairBefore = collateralToken.balanceOf(address(zeroPair));
        (, uint256 feesBefore) = zeroPair.getAccumulatedProtocolFees();

        vm.prank(borrower);
        zeroPair.borrowTracked(params);

        (spent_, collateral_, fee_) = _settled(borrowerBefore, pairBefore, feesBefore);
    }

    function _settled(uint256 borrowerBefore, uint256 pairBefore, uint256 feesBefore)
        internal
        view
        returns (uint256 spent_, uint256 collateral_, uint256 fee_)
    {
        LoanInfo memory loan = zeroPair.getLoan(OwnedLoans.ids(zeroPair, borrower)[0]);
        (, uint256 feesAfter) = zeroPair.getAccumulatedProtocolFees();
        spent_ = borrowerBefore - collateralToken.balanceOf(borrower);
        collateral_ = loan.collateral;
        fee_ = feesAfter - feesBefore;

        assertEq(OwnedLoans.countActive(zeroPair, borrower), 1, "the borrower owns the loan");
        assertEq(debtToken.balanceOf(borrower), AMOUNT_OUT, "the borrowed amount reaches the borrower");
        assertEq(collateralToken.balanceOf(address(zeroPair)) - pairBefore, spent_, "the pair receives the spend");
        assertEq(collateralToken.balanceOf(address(router)), 0, "the router keeps no collateral");
        assertEq(debtToken.balanceOf(address(router)), 0, "the router keeps no borrowed token");
        assertEq(collateralToken.balanceOf(address(permit2)), 0, "permit2 keeps no collateral");
        _assertPairNotShort(zeroPair, debtToken, true, "zero pair debt side");
        _assertPairNotShort(zeroPair, collateralToken, false, "zero pair collateral side");
    }

    function _setLoanFeePips(uint24 pips) internal {
        PairToken[] memory tokens = new PairToken[](2);
        tokens[0] = PairToken({ pair: zeroPair, isToken0: true });
        tokens[1] = PairToken({ pair: zeroPair, isToken0: false });
        factory.setProtocolLoanFeePips(pips, tokens);
    }

    function _borrowParams() internal returns (BorrowMultipleParams memory params_) {
        zeroPair.updateState();
        (uint256 r0, uint256 r1) = zeroPair.getReserves();
        int24 liquidationTick = zeroPair.calcTickAtPrice(
            (r1 * 1e18) / r0, zeroPair.getInterestMultiplier0(), zeroPair.previewYieldAccumulator(true), true
        ) + zeroPair.getTickBuffer() + 6;
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] =
            LoanParams({ amountOut: AMOUNT_OUT, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max });
        params_ = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
    }
}
