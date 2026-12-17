// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0;

import "../UniPoolTypes.sol";

/**
 * @title Loan Transfer Callback
 * @notice Interface implemented by contracts who are expected to be receiving loans.
 * @dev The contract MUST implement ERC-165 interface detection: every call site is gated on
 * `ERC165Checker.supportsInterface` ({UniPoolPairTransferLoan.transferLoan}, and both
 * {UniPoolPairBorrow-borrow} overloads), and unlike the borrow and repay callbacks there is NO fallback — a
 * receiver that does not advertise this interface takes ownership of the loan and is silently never called.
 * Upon receiving a loan, the {uniPoolPairLoanTransferCallback} function is executed.
 * If multiple loans were created at once using the multi-loan {UniPoolPairBorrow-borrow} overload,
 * {uniPoolPairLoansTransferCallback} will be executed instead.
 * It is the responsibility of the implementing contract to make sure only genuine `UniPoolPair` contracts can call
 * those functions.
 */
interface IUniPoolPairLoanTransferCallback {
    /**
     * @notice Triggered by the `UniPoolPair` upon receiving the ownership of a loan.
     * @param loanId The ID of the loan that was received.
     * @param from The previous owner of the loan. If `address(0)`, the call is made at the end of the creation of
     * the loan.
     */
    function uniPoolPairLoanTransferCallback(LoanId loanId, address from) external;

    /**
     * @notice Triggered by the `UniPoolPair` upon receiving the ownership of multiple loans at once.
     * @param loanIds The IDs of the loans that were received.
     * @param from The previous owner of the loans. If `address(0)`, the call is made at the end of the creation of
     * the loans.
     */
    function uniPoolPairLoansTransferCallback(LoanId[] calldata loanIds, address from) external;
}
