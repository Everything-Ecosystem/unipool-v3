// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { Vm } from "forge-std/Test.sol";

import { InterestParams, PairToken, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { deployUniPoolCapacityModelCurve } from "../utils/DeployArtifact.sol";
import { lpOf } from "../utils/LPToken.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolFactoryPairBornPausedTest is UniPoolPairFillFixture {
    bytes4 internal constant RETIRED_CONFIGLESS_CREATION = 0xbf6df8ef;
    uint128 internal constant GENESIS0 = 2_000_000e18;
    uint128 internal constant GENESIS1 = 1_000_000e18;
    uint256 internal constant GENESIS_LP = 1_414_213_562_373_095_049_589_234;

    address internal stranger = address(0x5712);
    address internal opener = address(0x09E7);
    address internal ops = address(0x0B5);
    address internal trader = address(0x7AD3);

    MockERC20 internal tokenC;
    IUniPoolPair internal born;
    uint256 internal bornLp;

    function setUp() public override {
        super.setUp();
        tokenC = new MockERC20("Mock C", "MCKC");
        (born, bornLp) = _create(tokenC, 10_000, GENESIS0, GENESIS1);
    }

    function _create(MockERC20 other, uint24 tier, uint128 amount0, uint128 amount1)
        internal
        returns (IUniPoolPair pair_, uint256 lpAmount_)
    {
        token0.mint(owner, amount0);
        other.mint(owner, amount1);
        other.approve(address(factory), type(uint256).max);
        (pair_, lpAmount_) = factory.createPairWithConfig(
            address(token0), address(other), tier, amount0, amount1, lp, defaultPairCreationConfig()
        );
    }

    function _born() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = born;
    }

    function _token0OfBorn() internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](1);
        tokens_[0] = PairToken({ pair: born, isToken0: true });
    }

    function _swapParams(uint128 amountIn) internal view returns (SwapParams memory params_) {
        params_ = SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" });
    }

    function _fundTrader(uint128 amount) internal {
        token0.mint(trader, amount);
        vm.prank(trader);
        token0.approve(address(born), type(uint256).max);
    }

    function _expectPaused(uint64 flag) internal {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag));
    }

    function _expectDenied(address who, bytes32 role) internal {
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, who, role));
    }

    function test_createPairWithConfig_leavesEveryEntryPointPaused() public view {
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL);
        assertEq(born.getPausedMask(), type(uint64).max);
        assertTrue(factory.isPair(address(born)));
    }

    function test_createPairWithConfig_emitsThePausedMaskAfterTheGenesisMint() public {
        MockERC20 tokenD = new MockERC20("Mock D", "MCKD");
        vm.recordLogs();
        (IUniPoolPair created,) = _create(tokenD, 10_000, GENESIS0, GENESIS1);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 announcedAt = type(uint256).max;
        uint256 mintedAt = type(uint256).max;
        uint256 pausedAt = type(uint256).max;
        uint256 maskEvents;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(created)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.Mint.selector) mintedAt = i;
            if (logs[i].topics[0] != IUniPoolPairCore.PausedMaskUpdated.selector) continue;
            ++maskEvents;
            uint64 mask = abi.decode(logs[i].data, (uint64));
            if (mask == 0) announcedAt = i;
            if (mask == PairConstants.PAUSE_ALL) pausedAt = i;
        }

        assertEq(maskEvents, 2);
        assertLt(announcedAt, mintedAt);
        assertLt(mintedAt, pausedAt);
        assertEq(pausedAt, logs.length - 1);
    }

    function test_createPairWithConfig_mintsTheGenesisLpToTheRecipient() public view {
        assertEq(bornLp, GENESIS_LP);
        assertEq(bornLp, lpOf(address(pair)).balanceOf(lp));
        assertEq(lpOf(address(born)).balanceOf(lp), bornLp);
        assertEq(lpOf(address(born)).balanceOf(owner), 0);
        assertEq(lpOf(address(born)).totalSupply(), lpOf(address(pair)).totalSupply());
        (uint256 reserve0, uint256 reserve1) = born.getReserves();
        assertEq(reserve0, GENESIS0);
        assertEq(reserve1, GENESIS1);
        assertEq(token0.balanceOf(address(born)), GENESIS0);
        assertEq(tokenC.balanceOf(address(born)), GENESIS1);
    }

    function test_createPairWithConfig_wiresTheConfigurationOfThePausedPair() public view {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) = born.getFeesPips();
        assertEq(lpSwapFeePips, DefaultPairConfig.LP_SWAP_FEE_PIPS);
        assertEq(protocolSwapFeePips, DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS);
        assertEq(burnFeePips, DefaultPairConfig.BURN_FEE_PIPS);
        (uint16 minFillTicks, uint16 maxFillTicks) = born.getFillTicks();
        assertEq(minFillTicks, 0);
        assertEq(maxFillTicks, DefaultPairConfig.MAX_FILL_TICKS);
    }

    function test_createPairWithConfig_refusesEveryUserOfThePausedPair() public {
        _fundTrader(1e18);
        vm.prank(trader);
        _expectPaused(PairConstants.PAUSE_SWAP);
        born.swap(_swapParams(1e18));

        vm.prank(lp);
        _expectPaused(PairConstants.PAUSE_BURN);
        born.burn(bornLp / 10, lp);

        vm.prank(lp);
        _expectPaused(PairConstants.PAUSE_MINT);
        born.mint(2e18, 1e18, lp, "");

        _expectPaused(PairConstants.PAUSE_LIQUIDATE);
        born.liquidate(1);
        assertEq(IUniPoolPair(address(pair)).getPausedMask(), 0);
    }

    function test_factorySetters_addressGroupConfiguresThePausedPair() public {
        address model = address(deployUniPoolCapacityModelCurve());
        factory.setCapacityModel(model, _born());
        factory.setFeeCollector(ops, _born());

        assertEq(address(born.getCapacityModel()), model);
        assertEq(born.getFeeCollector(), ops);
        assertTrue(address(IUniPoolPair(address(pair)).getCapacityModel()) != model);
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL);
    }

    function test_factorySetters_feeGroupConfiguresThePausedPair() public {
        factory.setTickBuffer(18, _born());
        factory.setFees(30_000, 5000, 2000, 0, 0, 0, 0, _born());
        factory.setDynamicFee(60_000, 23e14, _born());
        factory.setMakerFees(100_000, 900_000, _born());
        factory.setUtilizationFee(10_000, 12_000, _born());
        factory.setProtocolLoanFeePips(500, _token0OfBorn());

        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) = born.getFeesPips();
        assertEq(lpSwapFeePips, 30_000);
        assertEq(protocolSwapFeePips, 5000);
        assertEq(burnFeePips, 2000);
        (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = born.getDynamicFeeParams();
        assertEq(lpSwapOutFeePips, 60_000);
        assertEq(swapFeeGamma, 23e14);
        (uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) = born.getMakerFeesPips();
        assertEq(makerFeeLentPips, 100_000);
        assertEq(makerFeeNonLentPips, 900_000);
        (uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps) = born.getUtilizationFee();
        assertEq(utilizationFeeMaxPips, 10_000);
        assertEq(utilizationKinkBps, 12_000);
        (uint24 loanFee0, uint24 loanFee1) = born.getProtocolLoanFeesPips();
        assertEq(loanFee0, 500);
        assertEq(loanFee1, DefaultPairConfig.PROTOCOL_LOAN_FEE_PIPS);
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL);
    }

    function test_factorySetters_interestGroupConfiguresThePausedPair() public {
        InterestParams memory rates = InterestParams({
            protocolInterestFeePips: 200_000,
            optimalPointBps: 8000,
            interestRateBaseBps: 100,
            interestRateOptimalBps: 1000,
            interestRateAddBps: 10_000
        });
        factory.setInterestRates(rates, _token0OfBorn());
        factory.setLendFactor(5000, _token0OfBorn());

        (InterestParams memory rates0, InterestParams memory rates1) = born.getInterestParams();
        assertEq(keccak256(abi.encode(rates0)), keccak256(abi.encode(rates)));
        assertEq(rates1.protocolInterestFeePips, DefaultPairConfig.PROTOCOL_INTEREST_FEE_PIPS);
        assertEq(rates1.optimalPointBps, DefaultPairConfig.OPTIMAL_POINT_BPS);
        assertEq(rates1.interestRateBaseBps, DefaultPairConfig.INTEREST_RATE_BASE_BPS);
        assertEq(rates1.interestRateOptimalBps, DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS);
        assertEq(rates1.interestRateAddBps, DefaultPairConfig.INTEREST_RATE_ADD_BPS);
        assertEq(born.getLendFactor(true), 5000);
        assertEq(born.getLendFactor(false), DefaultPairConfig.LEND_FACTOR_BPS);
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL);
    }

    function test_factorySetters_borrowRiskGroupConfiguresThePausedPair() public {
        factory.setBorrowLimitBps(8000, _born());
        factory.setLendBorrowBps(8000, _born());
        factory.setLiquidationPenaltyBps(2000, _born());
        factory.setMaxBorrowPerTickAndRange(10_000, 4000, _born());
        factory.setTickBuffer(13, _born());
        factory.setTickRangeSize(20, _born());

        assertEq(born.getBorrowLimitBps(), 8000);
        assertEq(born.getLendBorrowBps(), 8000);
        assertEq(born.getLiquidationPenaltyBps(), 2000);
        (uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) = born.getMaxBorrowPerTickAndRange();
        assertEq(maxBorrowPerTickBps, 10_000);
        assertEq(maxBorrowPerTickRangeBps, 4000);
        assertEq(born.getTickBuffer(), 13);
        (,,, uint16 rangeSize) = born.getTickGrid();
        assertEq(rangeSize, 20);
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL);
    }

    function test_factorySetters_swapAndCurveGroupConfiguresThePausedPair() public {
        factory.setSwapPriceToleranceBps(500, _born());
        factory.setRepegParams(1e12, 1e15, 433, _born());
        factory.setPriceDecay(240, _born());

        assertEq(born.getSwapPriceToleranceBps(), 500);
        (uint64 allowedExtraProfit, uint64 adjustmentStep, uint64 maTime) = born.getRepegParams();
        assertEq(allowedExtraProfit, 1e12);
        assertEq(adjustmentStep, 1e15);
        assertEq(maTime, 433);
        assertEq(born.getPriceDecay(), 240);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint64 futureTime = uint64(vm.getBlockTimestamp() + 2 days);
        factory.rampAGamma(DefaultPairConfig.ANN * 2, DefaultPairConfig.GAMMA / 2, futureTime, _born());
        (,, uint64 futureAnn, uint64 futureGamma,, uint64 futureAGammaTime) = born.getAGammaRampState();
        assertEq(futureAnn, DefaultPairConfig.ANN * 2);
        assertEq(futureGamma, DefaultPairConfig.GAMMA / 2);
        assertEq(futureAGammaTime, futureTime);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        factory.stopRampAGamma(_born());
        (uint64 ann,,,,,) = born.getCurveParams();
        (,, futureAnn,,, futureAGammaTime) = born.getAGammaRampState();
        assertGt(ann, DefaultPairConfig.ANN);
        assertLt(ann, DefaultPairConfig.ANN * 2);
        assertEq(futureAnn, ann);
        assertEq(futureAGammaTime, vm.getBlockTimestamp());
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL);
    }

    function test_factorySetters_orderGroupConfiguresThePausedPair() public {
        factory.setMinTokenAmount(true, 2e15, _born());
        factory.setLentOrderFactor(20_000, _born());
        factory.setFillTicks(1, 16, _born());

        (uint128 minTokenAmount0, uint128 minTokenAmount1) = born.getMinTokenAmounts();
        assertEq(minTokenAmount0, 2e15);
        assertEq(minTokenAmount1, DefaultPairConfig.MIN_TOKEN_AMOUNT_VALUE);
        assertEq(born.getLentOrderFactor(), 20_000);
        (uint16 minFillTicks, uint16 maxFillTicks) = born.getFillTicks();
        assertEq(minFillTicks, 1);
        assertEq(maxFillTicks, 16);
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL);
    }

    function test_factorySetters_leaveThePairPausedUntilItIsOpened() public {
        factory.setFees(30_000, 5000, 2000, 0, 0, 0, 0, _born());
        factory.setLentOrderFactor(20_000, _born());
        _fundTrader(2e18);

        vm.prank(trader);
        _expectPaused(PairConstants.PAUSE_SWAP);
        born.swap(_swapParams(1e18));
        _expectPaused(PairConstants.PAUSE_PLACE_LIQUIDITY);
        born.placeLiquidity(0, 1, 0, 0, maker);

        factory.unpause(PairConstants.PAUSE_ALL, _born());

        vm.prank(trader);
        born.swap(_swapParams(1e18));
        assertGt(tokenC.balanceOf(trader), 0);
        (uint24 lpSwapFeePips,,) = born.getFeesPips();
        assertEq(lpSwapFeePips, 30_000);
        assertEq(born.getLentOrderFactor(), 20_000);
    }

    function test_unpause_opensThePair() public {
        _fundTrader(1e18);
        vm.expectEmit(address(born));
        emit IUniPoolPairCore.PausedMaskUpdated(0);
        factory.unpause(PairConstants.PAUSE_ALL, _born());

        assertEq(born.getPausedMask(), 0);
        vm.prank(trader);
        born.swap(_swapParams(1e18));
        assertGt(tokenC.balanceOf(trader), 0);
        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = born.burn(bornLp / 10, lp);
        assertGt(amount0, 0);
        assertGt(amount1, 0);
    }

    function test_unpause_byAnAccountHoldingTheUnpauserRoleAlone() public {
        bytes32 unpauser = factory.UNPAUSER_ROLE();
        factory.grantRole(unpauser, opener);

        vm.prank(opener);
        factory.unpause(PairConstants.PAUSE_ALL, _born());

        assertEq(born.getPausedMask(), 0);
    }

    function test_unpause_revertsForAnAccountWithoutTheUnpauserRole() public {
        bytes32 unpauser = factory.UNPAUSER_ROLE();
        IUniPoolPair[] memory pairs = _born();

        _expectDenied(stranger, unpauser);
        vm.prank(stranger);
        factory.unpause(PairConstants.PAUSE_ALL, pairs);

        factory.grantRole(factory.PAIR_CREATOR_ROLE(), ops);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), ops);
        factory.grantRole(factory.PAUSER_ROLE(), ops);
        factory.grantRole(factory.UPGRADER_ROLE(), ops);
        _expectDenied(ops, unpauser);
        vm.prank(ops);
        factory.unpause(PairConstants.PAUSE_ALL, pairs);

        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        born.setPaused(PairConstants.PAUSE_ALL, false);
        assertEq(born.getPausedMask(), PairConstants.PAUSE_ALL);
    }

    function test_factory_hasNoCreationWithoutAConfiguration() public {
        token0.mint(owner, 1e18);
        tokenC.mint(owner, 1e18);
        (bool ok, bytes memory ret) = address(factory)
            .call(
                abi.encodeWithSelector(
                    RETIRED_CONFIGLESS_CREATION,
                    address(token0),
                    address(tokenC),
                    uint24(10_000),
                    uint128(1e18),
                    uint128(1e18),
                    lp
                )
            );

        assertFalse(ok);
        assertEq(ret.length, 0);
        assertEq(factory.getPairCount(address(token0), address(tokenC)), 1);
    }

    function testFuzz_createPairWithConfig_leavesAnyCreatedPairPaused(uint24 tier, uint128 amount0, uint128 amount1)
        public
    {
        tier = uint24(bound(tier, 17, 1_718_281));
        amount0 = uint128(bound(amount0, 1e18, 1e27));
        amount1 = uint128(bound(amount1, 1e18, 1e27));
        MockERC20 tokenD = new MockERC20("Mock D", "MCKD");
        token0.mint(owner, amount0);
        tokenD.mint(owner, amount1);
        tokenD.approve(address(factory), type(uint256).max);

        try factory.createPairWithConfig(
            address(token0), address(tokenD), tier, amount0, amount1, lp, defaultPairCreationConfig()
        ) returns (
            IUniPoolPair created, uint256 lpAmount
        ) {
            assertEq(created.getPausedMask(), PairConstants.PAUSE_ALL);
            assertEq(lpOf(address(created)).balanceOf(lp), lpAmount);
            assertGt(lpAmount, 0);
            assertEq(factory.getPairTier(address(created)), tier);
        } catch {
            assertEq(factory.getPairCount(address(token0), address(tokenD)), 0);
        }
    }
}
