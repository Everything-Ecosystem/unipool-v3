// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { InterestParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairSolvencyWedgeStatedFormTest is UniPoolPairFillFixture {
    UniPoolPairInvariantHandler internal handler;
    uint256 internal dustSeen;
    uint256 internal frontSeen;
    uint256 internal highestIndex;

    function setUp() public override {
        super.setUp();
        handler = new UniPoolPairInvariantHandler(pair, token0, token1);
        uint256 lpSeed = lpOf(address(pair)).balanceOf(lp) / 2;
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(address(handler), lpSeed);
        vm.stopPrank();
        _check("genesis");
    }

    function test_genesisIndexWalk_keepsTheWedgeWithZeroSlackAfterEveryReserveMove() public {
        handler.swapExactIn(true, 300_000e18 + 7);
        _check("swap token0 out");
        handler.swapExactIn(false, 450_000e18 + 11);
        _check("swap token1 out");
        handler.mintLiquidity(1e21 + 3);
        _check("mintLiquidity");
        handler.placeLimitOrder(true, false, 3, 40_000e18 + 1);
        _check("placeLimitOrder token0");
        handler.placeLimitOrder(false, true, 5, 30_000e18 + 5);
        _check("placeLimitOrder token1 lent");
        handler.fillWall(0, 7000e18 + 9);
        _check("fillWall token0 wall");
        handler.fillWall(1, 5000e18 + 13);
        _check("fillWall token1 wall");
        handler.placeLiquidityPosition(0, 2, 40_000e18 + 17);
        _check("placeLiquidityPosition");
        handler.swapExactIn(true, 123_456e18 + 19);
        _check("swap token0 out again");
        handler.closeLiquidityPosition(0, 0, 0.37e18);
        _check("closeLiquidityPosition");
        handler.supplyLend(true, 12_345e18 + 23);
        _check("supplyLend");
        handler.supplyUnlendAssets(true, 2345e18 + 29);
        _check("supplyUnlendAssets");
        handler.burnLiquidity(7e20 + 31);
        _check("burnLiquidity");
        handler.swapExactIn(false, 77_777e18 + 37);
        _check("swap token1 out again");
        handler.burnLiquidity(type(uint128).max);
        _check("burnLiquidity rest");

        assertGe(handler.wallFills(), 1, "smoke: no wall fill succeeded");
        assertGe(handler.lpBurns(), 2, "smoke: the burns did not go through");
        assertGe(handler.liquidityDeposits(), 1, "smoke: no liquidity deposit succeeded");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_coreFlowsWalk_keepsTheWedgeWithZeroSlackAfterEveryStep() public {
        handler.supplyLend(true, 10_000e18);
        _check("supplyLend");
        handler.openLoan(true, 500_000e18, 40);
        _check("openLoan token0");
        handler.openLoan(false, 500_000e18, 40);
        _check("openLoan token1");
        handler.openLoan(false, 200_000e18, 1);
        _check("openLoan token1 near");
        handler.placeLimitOrder(true, true, 3, 40_000e18);
        _check("placeLimitOrder lent");
        handler.placeLimitOrder(false, false, 3, 40_000e18);
        _check("placeLimitOrder");
        handler.warpAndAccrue(12 hours);
        _check("warpAndAccrue 12h");
        handler.repayLoan(0, 1e12);
        _check("repayLoan partial");
        handler.swapExactIn(true, type(uint128).max);
        _check("swap token0 out");
        handler.swapExactIn(false, type(uint128).max);
        _check("swap token1 out");
        handler.collectLimitOrder(0);
        _check("collectLimitOrder");
        handler.fillWall(1, 50_000e18);
        _check("fillWall");
        handler.supplyLendShares(true, 1000e18);
        _check("supplyLendShares");
        handler.supplyUnlendAssets(true, 1);
        _check("supplyUnlendAssets");
        handler.supplyUnlend(true, type(uint128).max);
        _check("supplyUnlend");
        for (uint256 i; i < 4; ++i) {
            handler.swapExactIn(false, type(uint128).max);
            _check("swap token1 out (loop)");
            handler.warpAndAccrue(1 days);
            _check("warpAndAccrue 1d (loop)");
        }
        handler.crashPastTheLowestLoan(false);
        _check("crashPastTheLowestLoan");
        handler.liquidateSome(25);
        _check("liquidateSome");
        handler.cancelLimitOrder(0, 1);
        _check("cancelLimitOrder slice");
        handler.cancelLimitOrder(0, 0);
        _check("cancelLimitOrder");
        handler.toggleCollateralLend(0);
        _check("toggleCollateralLend");
        handler.mintLiquidity(1e20);
        _check("mintLiquidity");
        handler.burnLiquidity(type(uint128).max);
        _check("burnLiquidity");
        handler.distributeFees(0);
        _check("distributeFees");

        assertGe(handler.loansOpened(), 2, "smoke: loans were not opened");
        assertGe(handler.loanRepays(), 1, "smoke: no repay succeeded");
        assertGe(handler.lpBurns(), 1, "smoke: the burn after the loans went through");
        assertGt(frontSeen, 0, "smoke: no checked step carried an outstanding front");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_movesTransfersAndLiquidityWalk_keepsTheWedgeWithZeroSlackAfterEveryStep() public {
        handler.openLoan(false, 300_000e18, 40);
        _check("openLoan token1");
        handler.openLoan(true, 300_000e18, 30);
        _check("openLoan token0");
        handler.openLoanBatch(false, 200_000e18, 10, 4);
        _check("openLoanBatch token1");
        handler.moveLoan(0, 9);
        _check("moveLoan");
        handler.moveLoan(1, -12);
        _check("moveLoan back");
        handler.transferLoanToDelegate(0);
        _check("transferLoanToDelegate");
        handler.warpAndAccrue(6 hours);
        _check("warpAndAccrue 6h");
        handler.moveLoanDelegated(0, 7);
        _check("moveLoanDelegated");
        handler.transferLoanDelegated(0);
        _check("transferLoanDelegated");
        handler.toggleCollateralLend(1);
        _check("toggleCollateralLend");
        handler.placeLimitOrder(true, false, 4, 20_000e18 + 7);
        _check("placeLimitOrder token0");
        handler.placeLimitOrder(false, true, 6, 20_000e18 + 13);
        _check("placeLimitOrder token1 lent");
        handler.placeLimitOrderBatch(7);
        _check("placeLimitOrderBatch");
        handler.transferOrderToDelegate(0);
        _check("transferOrderToDelegate");
        handler.fillWall(0, 4000e18);
        _check("fillWall");
        handler.placeLiquidityPosition(0, 2, 40_000e18);
        _check("placeLiquidityPosition");
        handler.placeLiquidityPosition(1, 5, 30_000e18);
        _check("placeLiquidityPosition other");
        handler.swapExactIn(true, 200_000e18);
        _check("swap token0 out");
        handler.warpAndAccrue(1 days);
        _check("warpAndAccrue 1d");
        handler.transferOrderDelegated(0);
        _check("transferOrderDelegated");
        handler.exitLimitOrderBatch(3);
        _check("exitLimitOrderBatch");
        handler.transferLiquidityPosition(0, 1, 0, 5);
        _check("transferLiquidityPosition");
        handler.closeLiquidityPosition(0, 0, 0.4e18);
        _check("closeLiquidityPosition");
        handler.supplyLend(false, 25_000e18);
        _check("supplyLend token1");
        handler.repayLoanDelegated(0, type(uint128).max);
        _check("repayLoanDelegated");
        handler.swapExactIn(false, 300_000e18);
        _check("swap token1 out");
        handler.warpAndAccrue(1 days);
        _check("warpAndAccrue 1d again");
        handler.burnLiquidityDelegated(1e18);
        _check("burnLiquidityDelegated");
        handler.crashPastTheLowestLoan(true);
        _check("crashPastTheLowestLoan token0");
        handler.liquidateSome(25);
        _check("liquidateSome");
        for (uint256 i; i < 6; ++i) {
            handler.swapExactIn(true, 7000e18 + 2 * i + 1);
            _check("swap token0 out after the write-down (loop)");
        }
        handler.swapExactIn(false, 50_000e18 + 3);
        _check("swap token1 out after the write-down");
        handler.swapExactIn(true, 40_000e18 + 5);
        _check("swap token0 out after the write-down");
        handler.mintLiquidity(1e21 + 7);
        _check("mintLiquidity after the write-down");
        handler.swapExactIn(false, 20_000e18 + 11);
        _check("swap token1 out after the mint");
        handler.swapExactIn(true, 30_000e18 + 13);
        _check("swap token0 out after the mint");
        handler.burnLiquidity(5e20 + 17);
        _check("burnLiquidity after the write-down");
        handler.swapExactIn(true, 25_000e18 + 19);
        _check("swap token0 out after the burn");
        handler.repayLoan(1, type(uint256).max);
        _check("repayLoan full");
        handler.supplyUnlend(false, type(uint128).max);
        _check("supplyUnlend token1");
        handler.burnLiquidity(type(uint128).max);
        _check("burnLiquidity");
        handler.distributeFees(0);
        _check("distributeFees");

        assertGe(handler.loanMoves(), 1, "smoke: no loan moved");
        assertGe(handler.delegatedTransfers() + handler.delegatedMoves(), 1, "smoke: no delegated loan door succeeded");
        assertGe(handler.liquidityDeposits(), 1, "smoke: no liquidity deposit succeeded");
        assertGe(handler.wallFills(), 1, "smoke: no wall fill succeeded");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_highIndexWalk_keepsTheWedgeWithZeroSlackWhileTheFoldsBankDust() public {
        _setMaxRates(true);
        _setMaxRates(false);
        _check("setInterestRates");
        handler.supplyLend(true, 50_000e18);
        _check("supplyLend token0");
        handler.supplyLend(false, 50_000e18);
        _check("supplyLend token1");
        handler.openLoan(true, 1e30, 80);
        _check("openLoan token0");
        handler.openLoan(true, 1e30, 70);
        _check("openLoan token0 nearer");
        handler.openLoan(false, 1e30, 80);
        _check("openLoan token1");
        handler.openLoan(false, 1e30, 70);
        _check("openLoan token1 nearer");
        for (uint256 round; round < 6; ++round) {
            for (uint256 day; day < 5; ++day) {
                handler.warpAndAccrue(1 days);
                _check("warpAndAccrue 1d (loop)");
            }
            handler.swapExactIn(true, 30_000e18 + round);
            _check("swap token0 out (loop)");
            handler.swapExactIn(false, 30_000e18 + round);
            _check("swap token1 out (loop)");
            handler.mintLiquidity(1e21 + round);
            _check("mintLiquidity (loop)");
            handler.burnLiquidity(3e20 + round);
            _check("burnLiquidity (loop)");
            handler.placeLimitOrder(round % 2 == 0, true, 4, 9000e18 + round);
            _check("placeLimitOrder lent (loop)");
            handler.supplyUnlendAssets(round % 2 == 1, 1000e18 + round);
            _check("supplyUnlendAssets (loop)");
        }
        handler.crashPastTheLowestLoan(true);
        _check("crashPastTheLowestLoan token0");
        handler.liquidateSome(25);
        _check("liquidateSome token0");
        handler.crashPastTheLowestLoan(false);
        _check("crashPastTheLowestLoan token1");
        handler.liquidateSome(25);
        _check("liquidateSome token1");
        handler.cancelLimitOrder(0, 0);
        _check("cancelLimitOrder");
        handler.burnLiquidity(type(uint128).max);
        _check("burnLiquidity");
        handler.distributeFees(0);
        _check("distributeFees");

        assertGt(highestIndex, 1.05e27, "smoke: the walk never lifted an index past 1.05 RAY");
        assertGt(dustSeen, 0, "smoke: no checked step carried banked reserve dust");
    }

    function _check(string memory step) internal {
        _checkSide(pair.ledger0(), "token0", step);
        _checkSide(pair.ledger1(), "token1", step);
    }

    function _checkSide(Ledger memory l, string memory side, string memory step) internal {
        uint256 value = SupplyIndex._lpPricingBasis(
            l.reserveShares, l.supplyIndex, l.reserveDust, l.reserveDustFraction
        ) + l.frontedYield;
        assertGe(value, l.pricingReserve, string.concat("INV-ACCRUAL-8 inverted on ", side, " after ", step));
        if (l.reserveDust != 0) ++dustSeen;
        if (l.frontedYield != 0) ++frontSeen;
        if (l.supplyIndex > highestIndex) highestIndex = l.supplyIndex;
    }

    function _setMaxRates(bool isToken0) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }
}
