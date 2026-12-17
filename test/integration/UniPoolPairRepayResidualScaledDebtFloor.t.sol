// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_SCALED_DEBT } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairRepayResidualFixture } from "./UniPoolPairRepayResidualFixture.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairRepayResidualScaledDebtFloorTest is UniPoolPairRepayResidualFixture {
    uint256 internal constant COARSE_MULTIPLIER = 1e10 * RAY;

    LoanId internal id;
    LoanInfo internal loan;

    function setUp() public override {
        super.setUp();
        _deployPair(18, 18, 100_000, 100_000);
        _seasonToken0At(COARSE_MULTIPLIER);
        _setMinTokenAmount0(UniPoolFactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR);
        (id, loan) = _borrow(true, 1e18 + 7, 1000);
    }

    function test_partialRepay_residualOneScaledUnitUnderTheFloor_revertsInvalidAmount() public {
        uint128 residual = _residualFor(MIN_SCALED_DEBT - 1);
        (uint128 min0,) = ipair.getMinTokenAmounts();
        assertGe(residual, min0, "the principal floor admits the residual");
        assertGt(loan.scaledDebt - _survivorScaled(loan, residual), 0, "the repay removes scaled debt");

        _expectRepayRevert(id, loan.amount - residual, IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
    }

    function test_partialRepay_residualExactlyOnTheScaledFloor_lands() public {
        uint128 residual = _residualFor(MIN_SCALED_DEBT);

        _repay(borrower, id, loan.amount - residual);

        LoanInfo memory survivor = ipair.getLoan(id);
        assertEq(survivor.scaledDebt, MIN_SCALED_DEBT, "the survivor keeps exactly the minimum scaled debt");
        assertEq(survivor.amount, residual, "the survivor keeps the residual principal");
    }

    function test_partialRepay_residualOneScaledUnitOverTheFloor_lands() public {
        uint128 residual = _residualFor(MIN_SCALED_DEBT + 1);

        _repay(borrower, id, loan.amount - residual);

        assertEq(ipair.getLoan(id).scaledDebt, MIN_SCALED_DEBT + 1, "one scaled unit over the floor survives");
    }

    function _residualFor(uint256 survivorScaled) internal view returns (uint128 residual_) {
        residual_ = uint128(FixedPointMathLib.fullMulDiv(survivorScaled, loan.amount, loan.scaledDebt));
        assertEq(_survivorScaled(loan, residual_), survivorScaled, "the residual leaves the targeted scaled debt");
    }
}
