// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_SCALED_DEBT } from "../../src/libraries/UniPoolConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairRepayResidualFixture } from "./UniPoolPairRepayResidualFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairRepayResidualFloorPerSideTest is UniPoolPairRepayResidualFixture {
    uint128 internal min0;
    uint128 internal min1;

    function setUp() public override {
        super.setUp();
        _deployPair(6, 18, 1_000_000, 1_000_000);
        (min0, min1) = ipair.getMinTokenAmounts();
        assertGt(min1, min0, "the 18-decimal side's raw floor is above the 6-decimal side's");
        assertGe(min0, MIN_SCALED_DEBT, "the 6-decimal floor still clears the scaled-debt floor at genesis");
    }

    function test_partialRepay_token1Loan_residualUnderItsOwnFloor_revertsBorrowBelowMinimum() public {
        (LoanId id, LoanInfo memory loan) = _borrow(false, 1e18, 100);
        uint128 residual = min1 - 1;
        assertGe(residual, min0, "the token0 floor would admit this residual");

        _expectRepayRevert(id, loan.amount - residual, IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
    }

    function test_partialRepay_token1Loan_residualOnItsOwnFloor_lands() public {
        (LoanId id, LoanInfo memory loan) = _borrow(false, 1e18, 100);

        _repay(borrower, id, loan.amount - min1);

        assertEq(ipair.getLoan(id).amount, min1, "a token1 residual exactly on the token1 floor survives");
    }

    function test_partialRepay_token0Loan_residualOnItsOwnFloor_lands() public {
        (LoanId id, LoanInfo memory loan) = _borrow(true, 1e6, 100);
        assertLt(min0, min1, "the token1 floor would refuse this residual");

        _repay(borrower, id, loan.amount - min0);

        assertEq(ipair.getLoan(id).amount, min0, "a token0 residual exactly on the token0 floor survives");
    }

    function test_partialRepay_token0Loan_residualUnderItsOwnFloor_revertsBorrowBelowMinimum() public {
        (LoanId id, LoanInfo memory loan) = _borrow(true, 1e6, 100);

        _expectRepayRevert(id, loan.amount - (min0 - 1), IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
    }
}
