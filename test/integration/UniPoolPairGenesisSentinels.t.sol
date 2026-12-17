// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { InitPairParams, LoanId, PairCreationConfig, TickGrid } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { deployBeaconProxy } from "../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairGenesisSentinelsTest is UniPoolPairFillFixture {
    IUniPoolPair internal fresh;
    PairCreationConfig internal config;
    uint256 internal bornAt;

    function setUp() public override {
        super.setUp();
        vm.warp(vm.getBlockTimestamp() + 3 days);
        bornAt = vm.getBlockTimestamp();
        config = defaultPairCreationConfig();
        fresh = IUniPoolPair(
            address(
                deployBeaconProxy(
                    factory.getPairBeacon(),
                    abi.encodeCall(
                        IUniPoolPairCore.initialize,
                        (InitPairParams({
                                token0: IERC20(address(token0)),
                                token1: IERC20(address(token1)),
                                factory: IUniPoolFactory(address(factory)),
                                capacityModel: ICapacityModel(factory.getCapacityModel()),
                                feeCollector: feeCollector,
                                config: defaultPairCreationConfig(),
                                tier: OnePercentGrid.TIER
                            }))
                    )
                )
            )
        );
        vm.warp(bornAt + 1 days);
    }

    function _harness() internal view returns (UniPoolPairFillHarness harness_) {
        harness_ = UniPoolPairFillHarness(address(fresh));
    }

    function _untouchedSide() internal view returns (Ledger memory side_) {
        side_.supplyIndex = RAY;
        side_.interestMultiplier = RAY;
        side_.protocolInterestFeePips = config.interest.protocolInterestFeePips;
    }

    function test_initialize_seedsTheLoanAndOrderCountersAtOneNotAtTheUnsetSentinel() public view {
        assertEq(LoanId.unwrap(fresh.getNextLoanId()), 1, "the first loan id");
        assertEq(fresh.getNextOrderId(), 1, "the first order id");
    }

    function test_initialize_seedsBothSidesAtTheUnitIndexAndMultiplierWithEmptyLedgers() public view {
        assertEq(abi.encode(_harness().ledger0()), abi.encode(_untouchedSide()), "token0's ledger");
        assertEq(abi.encode(_harness().ledger1()), abi.encode(_untouchedSide()), "token1's ledger");
        assertEq(fresh.getInterestMultiplier0(), RAY, "token0's multiplier");
        assertEq(fresh.getInterestMultiplier1(), RAY, "token1's multiplier");
        (uint256 yield0, uint256 yield1) = fresh.getLastYieldAccumulator();
        assertEq(yield0, RAY, "token0's yield accumulator");
        assertEq(yield1, RAY, "token1's yield accumulator");
        assertEq(fresh.getTotalBorrowed0(), 0, "token0's debt");
        assertEq(fresh.getTotalBorrowed1(), 0, "token1's debt");
    }

    function test_initialize_seedsBothLowestTicksAtTheNoLoanSentinel() public view {
        (int24 lowest0,) = _harness().loanPresence(true);
        (int24 lowest1,) = _harness().loanPresence(false);
        assertEq(lowest0, type(int24).max, "token0's stored bound");
        assertEq(lowest1, type(int24).max, "token1's stored bound");
        assertEq(fresh.getLowestTick0(), type(int24).max, "token0's lowest loan tick");
        assertEq(fresh.getLowestTick1(), type(int24).max, "token1's lowest loan tick");
    }

    function test_initialize_leavesTheCurveUnpeggedAndTheRampRestingAtTheCreationCurve() public view {
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 invariantD, uint64 precision0, uint64 precision1) =
            fresh.getCurveParams();
        assertEq(priceScale, 0, "the price scale waits for the first mint");
        assertEq(invariantD, 0, "the invariant waits for the first mint");
        assertEq(ann, config.curve.ann, "the live A");
        assertEq(gamma, config.curve.gamma, "the live gamma");
        assertEq(precision0, 1, "token0's precision");
        assertEq(precision1, 1, "token1's precision");

        (
            uint64 initialAnn,
            uint64 initialGamma,
            uint64 futureAnn,
            uint64 futureGamma,
            uint64 initialTime,
            uint64 futureTime
        ) = fresh.getAGammaRampState();
        assertEq(initialAnn, config.curve.ann, "the ramp starts at the creation A");
        assertEq(futureAnn, config.curve.ann, "the ramp targets the creation A");
        assertEq(initialGamma, config.curve.gamma, "the ramp starts at the creation gamma");
        assertEq(futureGamma, config.curve.gamma, "the ramp targets the creation gamma");
        assertEq(initialTime, bornAt, "the ramp's start is the creation");
        assertEq(futureTime, 0, "no ramp debt at genesis");
    }

    function test_initialize_leavesTheOracleTheBandAndTheReservesEmpty() public view {
        (uint256 priceOracle, uint256 lastPrices, uint64 priceTimestamp, uint256 xcpProfit, uint256 virtualPrice) =
            fresh.getOracleState();
        (uint256 priceBuy, uint256 priceSell) = fresh.getPriceBand();
        (uint256 reserve0, uint256 reserve1) = fresh.getReserves();
        assertEq(priceOracle + lastPrices + priceTimestamp + xcpProfit + virtualPrice, 0, "the repeg oracle");
        assertEq(priceBuy + priceSell, 0, "the lending band");
        assertEq(reserve0 + reserve1, 0, "the reserves");
        assertEq(fresh.getLockedLiquidity(), 0, "the locked liquidity");
    }

    function test_initialize_startsTheAccrualClockAtTheCreationAndBuildsTheGridOfTheTier() public view {
        assertEq(fresh.getLastUpdateTimestamp(), bornAt, "the accrual clock");
        assertLt(bornAt, vm.getBlockTimestamp(), "the clock is the creation's, not the read's");

        TickGrid grid = TickMath._buildGrid(TickMath._calcLnBase(OnePercentGrid.TIER), config.borrowRisk.tickRangeSize);
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = fresh.getTickGrid();
        assertEq(lnBase, TickMath._lnBase(grid), "the grid's base");
        assertEq(minTick, TickMath._minTick(grid), "the grid's lowest tick");
        assertEq(maxTick, TickMath._maxTick(grid), "the grid's highest tick");
        assertEq(rangeSize, config.borrowRisk.tickRangeSize, "the range size");
        assertEq(
            fresh.getLentOrderFactor(), FactoryConstants.DEFAULT_LENT_ORDER_FACTOR_BPS, "the lent-order factor's seed"
        );
    }

    function test_borrowAndPlaceOrder_theFirstLoanAndTheFirstOrderOfAPairAreNumberOne() public {
        IUniPoolPair views = IUniPoolPair(address(pair));
        assertEq(LoanId.unwrap(views.getNextLoanId()), 1, "no loan yet");
        assertEq(views.getNextOrderId(), 1, "no order yet");

        (LoanId loanId,) = _openToken1Loan(borrower, 5000e18, 6);
        token0.mint(maker, 1000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), 1000e18);
        (uint256 orderId,) = pair.placeOrderTracked(true, _spotTick(), 1000e18, false, maker);
        vm.stopPrank();

        assertEq(LoanId.unwrap(loanId), 1, "the first loan");
        assertEq(orderId, 1, "the first order");
        assertEq(LoanId.unwrap(views.getNextLoanId()), 2, "the loan counter moved by one");
        assertEq(views.getNextOrderId(), 2, "the order counter moved by one");
    }
}
