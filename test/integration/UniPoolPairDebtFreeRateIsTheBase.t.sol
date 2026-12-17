// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { InterestParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { BPS_TO_RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";

contract UniPoolPairDebtFreeRateIsTheBaseTest is UniPoolPairAvailabilityFixture {
    function _setRates(bool isToken0, uint32 base, uint32 optimal, uint32 add) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: base,
                interestRateOptimalBps: optimal,
                interestRateAddBps: add
            }),
            tokens
        );
    }

    function test_calcVariableInterestRate_debtFreePairPricesEachSideAtItsBase() public {
        _setRates(true, 2500, 1500, 18_500);
        _setRates(false, 700, 1500, 18_500);
        IUniPoolPair p = IUniPoolPair(address(pair));
        assertEq(pair.ledger0().totalBorrowed, 0, "token0 has no debt");
        assertEq(pair.ledger1().totalBorrowed, 0, "token1 has no debt");
        assertEq(p.calcVariableInterestRate0(), 2500 * BPS_TO_RAY, "token0 prices at its base");
        assertEq(p.calcVariableInterestRate1(), 700 * BPS_TO_RAY, "token1 prices at its base");
    }

    function test_calcVariableInterestRate_debtFreePairAtAMaximalBasePricesAtTheMaximum() public {
        _setRates(true, uint32(FactoryConstants.MAX_INTEREST_RATE_BPS), 0, 0);
        assertEq(
            IUniPoolPair(address(pair)).calcVariableInterestRate0(),
            uint256(FactoryConstants.MAX_INTEREST_RATE_BPS) * BPS_TO_RAY,
            "a base at the governance maximum is the maximum"
        );
    }

    function test_calcVariableInterestRate_debtFreeSideAccruesNothingAtANonZeroBase() public {
        _setRates(true, 2500, 1500, 18_500);
        IUniPoolPair p = IUniPoolPair(address(pair));
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(p.calcVariableInterestRate0(), 2500 * BPS_TO_RAY, "the quoted rate is the base");
        assertEq(p.previewInterestMultiplier0(vm.getBlockTimestamp()), RAY, "but no debt compounds nothing");
        p.updateState();
        assertEq(p.getInterestMultiplier0(), RAY, "and the committed accrual leaves the multiplier at RAY");
    }
}
