// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { BeaconProxy } from "@openzeppelin-contracts-5/proxy/beacon/BeaconProxy.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    InitPairParams,
    InterestParams,
    PairBorrowRiskConfig,
    PairCreationConfig,
    PairCurveConfig,
    PairFeeConfig,
    PairInterestConfig,
    PairOrderConfig,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS_TO_PIPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import {
    deployBeaconProxy,
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolPairCreationDefaultsTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal attacker = address(0xBAD);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UpgradeableBeacon internal beacon;
    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        uint128 genesis0 = 2_000_000e18;
        uint128 genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPair(address(p));
    }

    function _newToken(string memory name) internal returns (MockERC20 token) {
        token = new MockERC20(name, name);
        token.mint(owner, 10_000_000e18);
        token.approve(address(factory), type(uint256).max);
    }

    function _createWith(PairCreationConfig memory config) internal returns (IUniPoolPair newPair) {
        MockERC20 tokenC = _newToken("MCKC");
        token0.mint(owner, 1_000_000e18);
        (newPair,) = createOpenPairWithConfig(
            factory, address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp, config
        );
    }

    function _expectCreateRevert(PairCreationConfig memory config, bytes4 selector) internal {
        vm.expectRevert(selector);
        factory.createPairWithConfig(address(token0), address(0xDEAD), 10_000, 1_000_000e18, 1_000_000e18, lp, config);
    }

    function test_createPairWithConfig_wiresTheDefaultTestConfig() public view {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) =
            IUniPoolPair(address(pair)).getFeesPips();
        assertEq(lpSwapFeePips, DefaultPairConfig.LP_SWAP_FEE_PIPS);
        assertEq(protocolSwapFeePips, DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS);
        assertEq(burnFeePips, DefaultPairConfig.BURN_FEE_PIPS);
        assertEq(IUniPoolPair(address(pair)).getLendBorrowBps(), DefaultPairConfig.LEND_BORROW_BPS);
        assertEq(IUniPoolPair(address(pair)).getLiquidationPenaltyBps(), DefaultPairConfig.LIQUIDATION_PENALTY_BPS);
        (uint256 ann, uint256 gamma,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertEq(ann, DefaultPairConfig.ANN);
        assertEq(gamma, DefaultPairConfig.GAMMA);
        (uint256 extraProfit, uint256 step, uint256 maTime) = IUniPoolPair(address(pair)).getRepegParams();
        assertEq(extraProfit, DefaultPairConfig.ALLOWED_EXTRA_PROFIT);
        assertEq(step, DefaultPairConfig.ADJUSTMENT_STEP);
        assertEq(maTime, DefaultPairConfig.MA_TIME);
        assertEq(IUniPoolPair(address(pair)).getPriceDecay(), DefaultPairConfig.PRICE_DECAY);
        assertEq(IUniPoolPair(address(pair)).getLendFactor(true), DefaultPairConfig.LEND_FACTOR_BPS);
        assertEq(IUniPoolPair(address(pair)).getLendFactor(false), DefaultPairConfig.LEND_FACTOR_BPS);
        (uint128 min0, uint128 min1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertEq(min0, DefaultPairConfig.MIN_TOKEN_AMOUNT_VALUE);
        assertEq(min1, DefaultPairConfig.MIN_TOKEN_AMOUNT_VALUE);
        (uint16 minFillTicks, uint16 maxFillTicks) = IUniPoolPair(address(pair)).getFillTicks();
        assertEq(minFillTicks, 0);
        assertEq(maxFillTicks, DefaultPairConfig.MAX_FILL_TICKS);
        assertEq(IUniPoolPair(address(pair)).getTickBuffer(), DefaultPairConfig.TICK_BUFFER);
        (,,, uint16 tickRangeSize) = IUniPoolPair(address(pair)).getTickGrid();
        assertEq(tickRangeSize, DefaultPairConfig.TICK_RANGE_SIZE);
    }

    function test_createPairWithConfig_isBornWithItsFillCap_noGovernanceCallInBetween() public {
        MockERC20 tokenC = _newToken("MCKC");
        MockERC20 tokenD = _newToken("MCKD");
        (MockERC20 lo, MockERC20 hi) = address(tokenC) < address(tokenD) ? (tokenC, tokenD) : (tokenD, tokenC);
        (IUniPoolPair fresh,) =
            createOpenPair(factory, address(lo), address(hi), 10_000, 2_000_000e18, 1_000_000e18, lp);

        (uint16 minFillTicks, uint16 maxFillTicks) = fresh.getFillTicks();
        assertEq(minFillTicks, 0, "a fresh pair has no fill floor");
        assertEq(maxFillTicks, DefaultPairConfig.MAX_FILL_TICKS, "a fresh pair is not born at its measured cap");
        assertGt(maxFillTicks, 0, "a zero born cap would make the no-arg swap fill nothing");
        assertLt(
            maxFillTicks,
            PairConstants.HARD_MAX_FILL_TICKS,
            "the default equals the ceiling - being born capped would then buy nothing"
        );

        lo.mint(attacker, 100_000e18);
        vm.startPrank(attacker);
        lo.approve(address(fresh), type(uint256).max);
        (, uint256 priceSell) = fresh.getPriceBand(); // <= the true marginal spot, same axis as the order tick grid
        int24 tick = TickMath._calcTickAtPrice(priceSell, TickMath.Rounding.Down, OnePercentGrid.GRID) - 1;
        fresh.placeOrderTracked(true, tick, 5000e18, false, address(0));
        vm.stopPrank();
        (, uint16 stillCapped) = fresh.getFillTicks();
        assertEq(stillCapped, DefaultPairConfig.MAX_FILL_TICKS, "placing an order must not move the cap");
    }

    function test_createPairWithConfig_wiresTheFillCap() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.orders.maxFillTicks = 23;
        IUniPoolPair newPair = _createWith(config);
        (uint16 minFillTicks, uint16 maxFillTicks) = newPair.getFillTicks();
        assertEq(minFillTicks, 0, "the floor is not a creation input");
        assertEq(maxFillTicks, 23, "the configured cap must reach storage");
        assertTrue(23 != DefaultPairConfig.MAX_FILL_TICKS, "the probe value must not be the default");
    }

    function test_createPairWithConfig_fillCapIsPinnedBothSides() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.orders.maxFillTicks = 0;
        _expectCreateRevert(config, IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);

        config = defaultPairCreationConfig();
        config.orders.maxFillTicks = PairConstants.HARD_MAX_FILL_TICKS + 1;
        _expectCreateRevert(config, IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);

        config = defaultPairCreationConfig();
        config.orders.maxFillTicks = PairConstants.HARD_MAX_FILL_TICKS;
        IUniPoolPair atCeiling = _createWith(config);
        (, uint16 maxFillTicks) = atCeiling.getFillTicks();
        assertEq(maxFillTicks, PairConstants.HARD_MAX_FILL_TICKS, "the governance ceiling stays creatable");

        config = defaultPairCreationConfig();
        config.orders.maxFillTicks = 1;
        IUniPoolPair atOne = _createWith(config);
        (, maxFillTicks) = atOne.getFillTicks();
        assertEq(maxFillTicks, 1, "the tightest legal cap stays creatable");
    }

    function test_initialize_enforcesTheSameFillCapPredicate() public {
        InitPairParams memory params = _initParams();
        params.config.orders.maxFillTicks = 0;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        deployBeaconProxy(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (params)));

        params = _initParams();
        params.config.orders.maxFillTicks = PairConstants.HARD_MAX_FILL_TICKS + 1;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        deployBeaconProxy(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (params)));

        params = _initParams();
        params.config.orders.maxFillTicks = PairConstants.HARD_MAX_FILL_TICKS;
        deployBeaconProxy(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (params)));
    }

    function test_createPairWithConfig_wiresEveryField() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = 30_000;
        config.fees.protocolSwapFeePips = 5000;
        config.fees.burnFeePips = 2000;
        config.fees.lpSwapOutFeePips = 140_000;
        config.fees.swapFeeGamma = 23e14;
        config.fees.makerFeeLentPips = 100_700;
        config.fees.makerFeeNonLentPips = 901_100;
        config.fees.utilizationFeeMaxPips = 1700;
        config.fees.utilizationKinkBps = 10_009;
        config.fees.protocolLoanFeePips = 700;
        config.interest.protocolInterestFeePips = 151_100;
        config.interest.optimalPointBps = 8003;
        config.interest.interestRateBaseBps = 13;
        config.interest.interestRateOptimalBps = 1519;
        config.interest.interestRateAddBps = 18_503;
        config.interest.lendFactorBps = 20_000;
        config.borrowRisk.borrowLimitBps = 8501;
        config.borrowRisk.lendBorrowBps = 9007;
        config.borrowRisk.liquidationPenaltyBps = 2000;
        config.borrowRisk.maxBorrowPerTickBps = 20_017;
        config.borrowRisk.maxBorrowPerTickRangeBps = 5261;
        config.borrowRisk.tickBuffer = 39;
        config.borrowRisk.tickRangeSize = 23;
        config.curve.swapPriceToleranceBps = 1013;
        config.curve.ann = 400_000;
        config.curve.gamma = 5e15;
        config.curve.allowedExtraProfit = 1e12;
        config.curve.adjustmentStep = 1e15;
        config.curve.maTime = 433;
        config.curve.priceDecay = 240;
        config.orders.minTokenAmountValue = 6e15;
        config.orders.maxFillTicks = 23;

        IUniPoolPair newPair = _createWith(config);

        _assertFeesWired(newPair, config.fees);
        _assertInterestWired(newPair, config.interest);
        _assertBorrowRiskWired(newPair, config.borrowRisk);
        _assertCurveWired(newPair, config.curve);
        _assertOrdersWired(newPair, config.orders);
    }

    function _assertFeesWired(IUniPoolPair newPair, PairFeeConfig memory fees) private view {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) = newPair.getFeesPips();
        assertEq(lpSwapFeePips, fees.lpSwapFeePips);
        assertEq(protocolSwapFeePips, fees.protocolSwapFeePips);
        assertEq(burnFeePips, fees.burnFeePips);
        (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = newPair.getDynamicFeeParams();
        assertEq(lpSwapOutFeePips, fees.lpSwapOutFeePips);
        assertEq(swapFeeGamma, fees.swapFeeGamma);
        (uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) = newPair.getMakerFeesPips();
        assertEq(makerFeeLentPips, fees.makerFeeLentPips);
        assertEq(makerFeeNonLentPips, fees.makerFeeNonLentPips);
        (uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps) = newPair.getUtilizationFee();
        assertEq(utilizationFeeMaxPips, fees.utilizationFeeMaxPips);
        assertEq(utilizationKinkBps, fees.utilizationKinkBps);
        (uint24 protocolLoanFee0, uint24 protocolLoanFee1) = newPair.getProtocolLoanFeesPips();
        assertEq(protocolLoanFee0, fees.protocolLoanFeePips);
        assertEq(protocolLoanFee1, fees.protocolLoanFeePips);
    }

    function _assertInterestWired(IUniPoolPair newPair, PairInterestConfig memory interest) private view {
        (InterestParams memory params0, InterestParams memory params1) = newPair.getInterestParams();
        _assertInterestParams(params0, interest);
        _assertInterestParams(params1, interest);
        assertEq(newPair.getLendFactor(true), interest.lendFactorBps);
        assertEq(newPair.getLendFactor(false), interest.lendFactorBps);
    }

    function _assertInterestParams(InterestParams memory params, PairInterestConfig memory interest) private pure {
        assertEq(params.protocolInterestFeePips, interest.protocolInterestFeePips);
        assertEq(params.optimalPointBps, interest.optimalPointBps);
        assertEq(params.interestRateBaseBps, interest.interestRateBaseBps);
        assertEq(params.interestRateOptimalBps, interest.interestRateOptimalBps);
        assertEq(params.interestRateAddBps, interest.interestRateAddBps);
    }

    function _assertBorrowRiskWired(IUniPoolPair newPair, PairBorrowRiskConfig memory borrowRisk) private view {
        assertEq(newPair.getBorrowLimitBps(), borrowRisk.borrowLimitBps);
        assertEq(newPair.getLendBorrowBps(), borrowRisk.lendBorrowBps);
        assertEq(newPair.getLiquidationPenaltyBps(), borrowRisk.liquidationPenaltyBps);
        (uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) = newPair.getMaxBorrowPerTickAndRange();
        assertEq(maxBorrowPerTickBps, borrowRisk.maxBorrowPerTickBps);
        assertEq(maxBorrowPerTickRangeBps, borrowRisk.maxBorrowPerTickRangeBps);
        assertEq(newPair.getTickBuffer(), borrowRisk.tickBuffer);
        (,,, uint16 tickRangeSize) = newPair.getTickGrid();
        assertEq(tickRangeSize, borrowRisk.tickRangeSize);
    }

    function _assertCurveWired(IUniPoolPair newPair, PairCurveConfig memory curve) private view {
        assertEq(newPair.getSwapPriceToleranceBps(), curve.swapPriceToleranceBps);
        (uint64 ann, uint64 gamma,,,,) = newPair.getCurveParams();
        assertEq(ann, curve.ann);
        assertEq(gamma, curve.gamma);
        (uint64 allowedExtraProfit, uint64 adjustmentStep, uint64 maTime) = newPair.getRepegParams();
        assertEq(allowedExtraProfit, curve.allowedExtraProfit);
        assertEq(adjustmentStep, curve.adjustmentStep);
        assertEq(maTime, curve.maTime);
        assertEq(newPair.getPriceDecay(), curve.priceDecay);
    }

    function _assertOrdersWired(IUniPoolPair newPair, PairOrderConfig memory orders) private view {
        (uint128 min0, uint128 min1) = newPair.getMinTokenAmounts();
        assertEq(min0, orders.minTokenAmountValue);
        assertEq(min1, orders.minTokenAmountValue);
        (, uint16 maxFillTicks) = newPair.getFillTicks();
        assertEq(maxFillTicks, orders.maxFillTicks);
    }

    function test_createPairWithConfig_pairsKeepDistinctConfigs() public {
        PairCreationConfig memory configB = defaultPairCreationConfig();
        configB.fees.lpSwapFeePips = 30_000;
        configB.curve.ann = 400_000;
        configB.curve.maTime = 433;
        IUniPoolPair pairB = _createWith(configB);

        PairCreationConfig memory configC = defaultPairCreationConfig();
        configC.fees.lpSwapFeePips = 10_000;
        configC.curve.ann = 4_000_000;
        configC.curve.maTime = 1732;
        MockERC20 tokenD = _newToken("MCKD");
        token0.mint(owner, 1_000_000e18);
        (IUniPoolPair pairC,) = createOpenPairWithConfig(
            factory, address(token0), address(tokenD), 10_000, 1_000_000e18, 1_000_000e18, lp, configC
        );

        (uint24 lpFeeB,,) = pairB.getFeesPips();
        (uint24 lpFeeC,,) = pairC.getFeesPips();
        assertEq(lpFeeB, 30_000);
        assertEq(lpFeeC, 10_000);
        (uint256 annB,,,,,) = pairB.getCurveParams();
        (uint256 annC,,,,,) = pairC.getCurveParams();
        assertEq(annB, 400_000);
        assertEq(annC, 4_000_000);
        (,, uint256 maTimeB) = pairB.getRepegParams();
        (,, uint256 maTimeC) = pairC.getRepegParams();
        assertEq(maTimeB, 433);
        assertEq(maTimeC, 1732);
        (uint24 lpFeeOld,,) = IUniPoolPair(address(pair)).getFeesPips();
        assertEq(lpFeeOld, DefaultPairConfig.LP_SWAP_FEE_PIPS);
    }

    function test_createPairWithConfig_revertsWhenAGammaOutOfBounds() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = uint64(MIN_A - 1);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryAGammaOutOfBounds.selector);
        config = defaultPairCreationConfig();
        config.curve.ann = uint64(MAX_A + 1);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryAGammaOutOfBounds.selector);
        config = defaultPairCreationConfig();
        config.curve.gamma = uint64(MIN_GAMMA - 1);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryAGammaOutOfBounds.selector);
        config = defaultPairCreationConfig();
        config.curve.gamma = uint64(MAX_GAMMA + 1);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryAGammaOutOfBounds.selector);
    }

    function test_createPairWithConfig_revertsWhenRepegParamsOutOfRange() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.allowedExtraProfit = uint64(WAD);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);
        config = defaultPairCreationConfig();
        config.curve.adjustmentStep = uint64(WAD);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);
        config = defaultPairCreationConfig();
        config.curve.maTime = 0;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);
        config = defaultPairCreationConfig();
        config.curve.maTime = uint64(Constants.MIN_MA_TIME - 1);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);
        config = defaultPairCreationConfig();
        config.curve.maTime = uint64(Constants.MAX_MA_TIME + 1);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);
    }

    function test_createPairWithConfig_acceptsMinMaTimeBoundary() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.maTime = uint64(Constants.MIN_MA_TIME);
        IUniPoolPair newPair = _createWith(config);
        (,, uint64 maTime) = newPair.getRepegParams();
        assertEq(maTime, Constants.MIN_MA_TIME);
    }

    function _wideMaTimes() internal pure returns (uint64[4] memory wide_) {
        wide_ = [uint64(Constants.MAX_MA_TIME + 1), type(uint48).max, uint64(type(uint48).max) + 1, type(uint64).max];
    }

    function test_maTime_creationTakesTheCapAndRefusesEveryWiderValue() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.maTime = uint64(Constants.MAX_MA_TIME);
        (,, uint64 maTime) = _createWith(config).getRepegParams();
        assertEq(maTime, Constants.MAX_MA_TIME, "the cap is stored exactly");
        uint64[4] memory wide = _wideMaTimes();
        for (uint256 i; i < wide.length; ++i) {
            config.curve.maTime = wide[i];
            _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidRepegParams.selector);
        }
    }

    function test_maTime_initializeTakesTheCapAndRefusesEveryWiderValue() public {
        InitPairParams memory params = _initParams();
        params.config.curve.maTime = uint64(Constants.MAX_MA_TIME);
        BeaconProxy proxy = deployBeaconProxy(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (params)));
        (,, uint64 maTime) = IUniPoolPair(address(proxy)).getRepegParams();
        assertEq(maTime, Constants.MAX_MA_TIME, "the cap is stored exactly");
        uint64[4] memory wide = _wideMaTimes();
        for (uint256 i; i < wide.length; ++i) {
            params.config.curve.maTime = wide[i];
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
            deployBeaconProxy(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (params)));
        }
    }

    function test_maTime_bothSettersTakeTheCapAndRefuseEveryWiderValue() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        (uint64 allowedExtraProfit, uint64 adjustmentStep,) = pairs[0].getRepegParams();
        factory.setRepegParams(allowedExtraProfit, adjustmentStep, uint64(Constants.MAX_MA_TIME), pairs);
        (,, uint64 maTime) = pairs[0].getRepegParams();
        assertEq(maTime, Constants.MAX_MA_TIME, "the factory's setter stores the cap exactly");
        vm.prank(address(factory));
        pair.setRepegParams(allowedExtraProfit, adjustmentStep, uint64(Constants.MIN_MA_TIME));
        (,, maTime) = pairs[0].getRepegParams();
        assertEq(maTime, Constants.MIN_MA_TIME, "the pair's setter stores its value exactly");
        uint64[4] memory wide = _wideMaTimes();
        for (uint256 i; i < wide.length; ++i) {
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
            factory.setRepegParams(allowedExtraProfit, adjustmentStep, wide[i], pairs);
            vm.prank(address(factory));
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
            pair.setRepegParams(allowedExtraProfit, adjustmentStep, wide[i]);
        }
        (,, maTime) = pairs[0].getRepegParams();
        assertEq(maTime, Constants.MIN_MA_TIME, "no refused value reached storage");
    }

    function test_createPairWithConfig_revertsWhenBandOrderLendOutOfRange() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.priceDecay = 0;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidPriceDecay.selector);
        config = defaultPairCreationConfig();
        config.curve.priceDecay = Constants.MAX_PRICE_DECAY + 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidPriceDecay.selector);
        config = defaultPairCreationConfig();
        config.orders.minTokenAmountValue = 0;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryMinTokenAmountBelowFloor.selector);
        config = defaultPairCreationConfig();
        config.orders.minTokenAmountValue = Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR - 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryMinTokenAmountBelowFloor.selector);
        config = defaultPairCreationConfig();
        config.interest.lendFactorBps = 1_000_001;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);
        config = defaultPairCreationConfig();
        config.borrowRisk.lendBorrowBps = 10_001;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);
    }

    /// @notice The static LP fee is floored at `MIN_LP_SWAP_FEE_PIPS`: one pip under it is refused, exactly at it is
    /// accepted and stored.
    function test_createPairWithConfig_lpSwapFeeFloor() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = Constants.MIN_LP_SWAP_FEE_PIPS - 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryLpSwapFeeBelowFloor.selector);
        config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = 0;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryLpSwapFeeBelowFloor.selector);

        config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = Constants.MIN_LP_SWAP_FEE_PIPS;
        IUniPoolPair created = _createWith(config);
        (uint24 lpSwapFeePips,,) = created.getFeesPips();
        assertEq(lpSwapFeePips, Constants.MIN_LP_SWAP_FEE_PIPS, "floor value accepted verbatim");
    }

    function test_createPairWithConfig_revertsWhenFeesOutOfRange() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = 390_000;
        config.fees.protocolSwapFeePips = 20_000;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMaxFees.selector);
        config = defaultPairCreationConfig();
        config.fees.burnFeePips = 200_001;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);
        config = defaultPairCreationConfig();
        config.fees.protocolLoanFeePips = 100_001;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);
        config = defaultPairCreationConfig();
        config.fees.swapFeeGamma = uint64(1e18) + 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        config = defaultPairCreationConfig();
        config.fees.swapFeeGamma = 23e14;
        config.fees.lpSwapOutFeePips = DefaultPairConfig.LP_SWAP_FEE_PIPS - 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        config = defaultPairCreationConfig();
        config.borrowRisk.liquidationPenaltyBps =
            uint16((DefaultPairConfig.LP_SWAP_FEE_PIPS + DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS) / BPS_TO_PIPS);
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
    }

    function test_createPairWithConfig_revertsWhenRiskParamsOutOfRange() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.liquidationPenaltyBps = 4001;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolMaxPenaltyExceeded.selector);
        config = defaultPairCreationConfig();
        config.borrowRisk.borrowLimitBps = 10_000;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);
        config = defaultPairCreationConfig();
        config.interest.optimalPointBps = 0;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolZeroOptimalPoint.selector);
        config = defaultPairCreationConfig();
        config.interest.optimalPointBps = 10_000;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);
        config = defaultPairCreationConfig();
        config.interest.interestRateAddBps = 2_000_001;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMaxInterest.selector);
        config = defaultPairCreationConfig();
        config.curve.swapPriceToleranceBps = 99;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidSwapPriceTolerance.selector);
        config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = -1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactoryInvalidTickBuffer.selector);
    }

    function test_createPairWithConfig_revertsWhenNotPairCreator() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, attacker, keccak256("PAIR_CREATOR_ROLE")
            )
        );
        factory.createPairWithConfig(address(token0), address(token1), 10_000, 1e18, 1e18, lp, config);
    }

    function test_createPairWithConfig_announcesCreationBaseline() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = 400_000;
        config.curve.gamma = 5e15;
        config.curve.allowedExtraProfit = 1e12;
        config.curve.adjustmentStep = 1e15;
        config.curve.maTime = 433;
        config.curve.priceDecay = 240;
        MockERC20 tokenC = _newToken("MCKC");
        token0.mint(owner, 1_000_000e18);

        vm.expectEmit(false, false, false, true);
        emit IUniPoolPairCore.AGammaRampStopped(400_000, 5e15);
        vm.expectEmit(false, false, false, true);
        emit IUniPoolPairCore.RepegParamsUpdated(1e12, 1e15, 433);
        vm.expectEmit(false, false, false, true);
        emit IUniPoolPairCore.PriceDecayUpdated(240);
        createOpenPairWithConfig(
            factory, address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp, config
        );
    }

    function test_createPairWithConfig_revertsEarlyWhenToZero() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        factory.createPairWithConfig(
            address(token0), address(token1), 10_000, 1e18, 1e18, address(0), defaultPairCreationConfig()
        );
    }

    function test_setFeeCollector_revertsOnZeroAddress() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        factory.setFeeCollector(address(0), new IUniPoolPair[](0));

        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        pair.setFeeCollector(address(0));
    }

    function _pairAsArray() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function test_setRepegParams_revertsOutOfBounds() public {
        IUniPoolPair[] memory targets = _pairAsArray();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(uint64(WAD), 1e15, 600, targets);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(1e12, uint64(WAD), 600, targets);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(1e12, 1e15, 0, targets);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(1e12, 1e15, uint64(Constants.MIN_MA_TIME - 1), targets);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(1e12, 1e15, uint64(Constants.MAX_MA_TIME + 1), targets);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setRepegParams(1e12, 1e15, 600, new IUniPoolPair[](0));
    }

    function test_setRepegParams_onlyConfiguratorAndOnlyFactory() public {
        IUniPoolPair[] memory targets = _pairAsArray();
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, attacker, keccak256("CONFIGURATOR_ROLE")
            )
        );
        factory.setRepegParams(1e12, 1e15, 600, targets);

        vm.prank(attacker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setRepegParams(1e12, 1e15, 600);
    }

    function test_setRepegParams_emitsAndReadsBack() public {
        vm.expectEmit(false, false, false, true, address(pair));
        emit IUniPoolPairCore.RepegParamsUpdated(2e12, 2e15, uint64(Constants.MAX_MA_TIME));
        factory.setRepegParams(2e12, 2e15, uint64(Constants.MAX_MA_TIME), _pairAsArray());
        (uint256 extraProfit, uint256 step, uint256 maTime) = IUniPoolPair(address(pair)).getRepegParams();
        assertEq(extraProfit, 2e12);
        assertEq(step, 2e15);
        assertEq(maTime, Constants.MAX_MA_TIME);
    }

    function test_setRepegParams_acceptsMinMaTime() public {
        factory.setRepegParams(2e12, 2e15, uint64(Constants.MIN_MA_TIME), _pairAsArray());
        (,, uint256 maTime) = IUniPoolPair(address(pair)).getRepegParams();
        assertEq(maTime, Constants.MIN_MA_TIME);
    }

    function test_setPriceDecay_revertsOutOfBounds() public {
        IUniPoolPair[] memory targets = _pairAsArray();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPriceDecay.selector);
        factory.setPriceDecay(0, targets);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPriceDecay.selector);
        factory.setPriceDecay(Constants.MAX_PRICE_DECAY + 1, targets);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setPriceDecay(600, new IUniPoolPair[](0));
    }

    function test_setPriceDecay_onlyFactoryEmitsAndReadsBack() public {
        vm.prank(attacker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setPriceDecay(300);

        vm.expectEmit(false, false, false, true, address(pair));
        emit IUniPoolPairCore.PriceDecayUpdated(Constants.MAX_PRICE_DECAY);
        factory.setPriceDecay(Constants.MAX_PRICE_DECAY, _pairAsArray());
        assertEq(IUniPoolPair(address(pair)).getPriceDecay(), Constants.MAX_PRICE_DECAY);
    }

    function test_setPriceDecay_alwaysSettlesPendingWindowFirst() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        assertLt(IUniPoolPair(address(pair)).getLastUpdateTimestamp(), vm.getBlockTimestamp(), "a window is pending");
        factory.setPriceDecay(900, _pairAsArray());
        assertEq(
            IUniPoolPair(address(pair)).getLastUpdateTimestamp(), vm.getBlockTimestamp(), "settled by the preamble"
        );
        assertEq(IUniPoolPair(address(pair)).getPriceDecay(), 900);
    }

    function test_getOracleState_genesisInitAndPreMintZeros() public {
        (uint256 priceOracle, uint256 lastPrices, uint256 priceTimestamp, uint256 xcpProfit, uint256 virtualPrice) =
            IUniPoolPair(address(pair)).getOracleState();
        (,, uint256 priceScale,,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertEq(priceOracle, priceScale);
        assertEq(lastPrices, priceScale);
        assertEq(priceTimestamp, vm.getBlockTimestamp());
        assertEq(xcpProfit, WAD);
        assertEq(virtualPrice, WAD);

        UniPoolPair fresh = UniPoolPair(
            address(deployBeaconProxy(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (_initParams()))))
        );
        (priceOracle, lastPrices, priceTimestamp, xcpProfit, virtualPrice) =
            IUniPoolPair(address(fresh)).getOracleState();
        assertEq(priceOracle, 0);
        assertEq(lastPrices, 0);
        assertEq(priceTimestamp, 0);
        assertEq(xcpProfit, 0);
        assertEq(virtualPrice, 0);
    }

    function _initParams() internal view returns (InitPairParams memory params) {
        params = InitPairParams({
            token0: IERC20(address(token0)),
            token1: IERC20(address(token1)),
            factory: IUniPoolFactory(address(factory)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: defaultPairCreationConfig(),
            tier: 10_000
        });
    }

    function test_initialize_revertsWhenTimeWindowZero() public {
        InitPairParams memory params = _initParams();
        params.config.curve.maTime = 0;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroTimeWindow.selector);
        deployBeaconProxy(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (params)));

        params = _initParams();
        params.config.curve.priceDecay = 0;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroTimeWindow.selector);
        deployBeaconProxy(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (params)));
    }

    function test_createPairWithConfig_acceptsMaxGammaBoundary() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.gamma = uint64(MAX_GAMMA);
        IUniPoolPair newPair = _createWith(config);
        (, uint256 gamma,,,,) = newPair.getCurveParams();
        assertEq(gamma, MAX_GAMMA, "gamma at the ceiling is accepted");

        (IERC20 t0, IERC20 t1) = newPair.getTokens();
        MockERC20(address(t0)).mint(address(this), 10_000e18);
        MockERC20(address(t1)).mint(address(this), 10_000e18);
        t0.approve(address(newPair), type(uint256).max);
        t1.approve(address(newPair), type(uint256).max);

        newPair.quoteAmountOut(true, 1000e18);
        newPair.swap(
            SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
        );
        newPair.swap(
            SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: false, to: address(this), callBackData: "" })
        );
        newPair.quoteAmountOut(true, 1000e18);
    }

    function _assertSwapsAndQuotesBothWays(uint64 ann, uint64 gamma) internal {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = ann;
        config.curve.gamma = gamma;
        IUniPoolPair newPair = _createWith(config);
        (uint256 annBack, uint256 gammaBack,,,,) = newPair.getCurveParams();
        assertEq(annBack, ann, "ann stored");
        assertEq(gammaBack, gamma, "gamma stored");

        (IERC20 t0, IERC20 t1) = newPair.getTokens();
        MockERC20(address(t0)).mint(address(this), 200_000e18);
        MockERC20(address(t1)).mint(address(this), 200_000e18);
        t0.approve(address(newPair), type(uint256).max);
        t1.approve(address(newPair), type(uint256).max);

        uint256[3] memory sizes = [uint256(1e18), 1000e18, 50_000e18];
        for (uint256 i; i < sizes.length; ++i) {
            vm.warp(vm.getBlockTimestamp() + newPair.getPriceDecay());
            vm.roll(vm.getBlockNumber() + 1);
            uint128 amountIn = uint128(sizes[i]);
            for (uint256 dir; dir < 2; ++dir) {
                bool isToken0Out = dir == 0;
                (uint128 quoted,,,) = newPair.quoteAmountOut(isToken0Out, amountIn);
                IERC20 tokenOut = isToken0Out ? t0 : t1;
                uint256 before = tokenOut.balanceOf(address(this));
                newPair.swap(
                    SwapParams({
                        amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
                    })
                );
                uint256 out = tokenOut.balanceOf(address(this)) - before;
                assertEq(out, quoted, "the swap pays its quote");
                assertGt(out, 0, "the swap pays");
            }
        }
        newPair.quoteAmountIn(true, 1000e18);
        newPair.quoteAmountIn(false, 1000e18);
    }

    function test_createPairWithConfig_everyCornerOfTheBoxSwapsAndQuotesBothWays() public {
        _assertSwapsAndQuotesBothWays(uint64(MAX_A), uint64(MAX_GAMMA));
        _assertSwapsAndQuotesBothWays(uint64(MAX_A), uint64(MIN_GAMMA));
        _assertSwapsAndQuotesBothWays(uint64(MIN_A), uint64(MAX_GAMMA));
        _assertSwapsAndQuotesBothWays(uint64(MIN_A), uint64(MIN_GAMMA));
    }

    function test_createPairWithConfig_stablePairConfigSwapsAndQuotesBothWays() public {
        _assertSwapsAndQuotesBothWays(uint64(4 * 10_000 * 10_000), 1e17);
    }

    function _usdPair(uint64 ann, uint64 gamma) internal returns (IUniPoolPair pair_) {
        MockERC20Flex a = new MockERC20Flex("USD Coin", "USDC", 6);
        MockERC20Flex b = new MockERC20Flex("Tether USD", "USDT", 6);
        (MockERC20Flex lo, MockERC20Flex hi) = address(a) < address(b) ? (a, b) : (b, a);
        lo.mint(owner, 1_000_000e6);
        hi.mint(owner, 1_000_000e6);
        lo.approve(address(factory), type(uint256).max);
        hi.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = ann;
        config.curve.gamma = gamma;
        (pair_,) =
            createOpenPairWithConfig(factory, address(lo), address(hi), 10_000, 1_000_000e6, 1_000_000e6, lp, config);
        lo.mint(address(this), 10_000_000e6);
        hi.mint(address(this), 10_000_000e6);
        lo.approve(address(pair_), type(uint256).max);
        hi.approve(address(pair_), type(uint256).max);
    }

    function _spotMovePpm(IUniPoolPair p, bool isToken0Out, uint128 amountIn) internal returns (uint256 ppm_) {
        (, uint256 before,,,) = p.getOracleState();
        p.swap(
            SwapParams({
                amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        );
        (, uint256 after_,,,) = p.getOracleState();
        uint256 move = after_ > before ? after_ - before : before - after_;
        ppm_ = move * 1e6 / before;
    }

    function test_createPairWithConfig_stableSettingHoldsTheSpotWhereTheDefaultCurveSlips() public {
        IUniPoolPair stable = _usdPair(uint64(4 * 10_000 * 10_000), 1e17);
        IUniPoolPair plain = _usdPair(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        for (uint256 dir; dir < 2; ++dir) {
            uint256 stableMove = _spotMovePpm(stable, dir == 0, 200_000e6);
            uint256 plainMove = _spotMovePpm(plain, dir == 0, 200_000e6);
            assertLt(stableMove, 100, "a fifth of a side moves the stable spot by under one basis point");
            assertGt(plainMove, 100 * stableMove, "the default curve slips over a hundred times as far");
        }
    }

    function testFuzz_createPairWithConfig_anyAdmittedCurveSwapsAndQuotesBothWays(uint64 ann, uint64 gamma) public {
        _assertSwapsAndQuotesBothWays(uint64(bound(ann, MIN_A, MAX_A)), uint64(bound(gamma, MIN_GAMMA, MAX_GAMMA)));
    }

    /// The creation seed obeys the same value floor `setMinTokenAmount` enforces: exactly
    /// `MIN_TOKEN_AMOUNT_VALUE_FLOOR` is accepted and lands as the per-side raw floor on an 18-dec pair, and re-setting
    /// that floor through the
    /// setter (the pair-side predicate) does not revert — the seeded configuration is setter-reachable.
    function test_createPairWithConfig_acceptsMinTokenAmountValueAtFloor() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.orders.minTokenAmountValue = Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR;
        IUniPoolPair newPair = _createWith(config);

        (uint128 min0, uint128 min1) = newPair.getMinTokenAmounts();
        assertEq(min0, Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR, "18-dec token0 raw floor equals the value floor");
        assertEq(min1, Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR, "18-dec token1 raw floor equals the value floor");

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = newPair;
        factory.setMinTokenAmount(true, min0, pairs);
        factory.setMinTokenAmount(false, min1, pairs);
    }

    /// The SHIPPING defaults are healthy and stay creatable: at `DefaultPairConfig.MIN_TOKEN_AMOUNT_VALUE` the three
    /// decimals the protocol lists (6, 8, 18) all clear the raw floor with headroom, so the bound condemns the broken
    /// FLOOR and not the configuration that runs.
    function test_createPairWithConfig_defaultValueStaysCreatableAtShippingDecimals() public {
        uint8[3] memory shipping = [6, 8, 18];
        uint128[3] memory expectedRaw = [uint128(1e3), uint128(1e5), uint128(1e15)];

        for (uint256 i; i < shipping.length; i++) {
            uint8 d = shipping[i];
            MockERC20Flex tokenD = new MockERC20Flex("Mock D", "MCKD", d);
            uint128 amountD = uint128(1_000_000 * 10 ** uint256(d));
            tokenD.mint(owner, amountD);
            tokenD.approve(address(factory), type(uint256).max);
            token0.mint(owner, 1_000_000e18);

            PairCreationConfig memory config = defaultPairCreationConfig();
            config.orders.minTokenAmountValue = DefaultPairConfig.MIN_TOKEN_AMOUNT_VALUE;
            (IUniPoolPair newPair,) = createOpenPairWithConfig(
                factory, address(token0), address(tokenD), 10_000, 1_000_000e18, amountD, lp, config
            );

            (uint128 min0, uint128 min1) = newPair.getMinTokenAmounts();
            (IERC20 newToken0,) = newPair.getTokens();
            uint256 rawD = address(newToken0) == address(tokenD) ? min0 : min1;
            assertEq(rawD, expectedRaw[i], "the default seeds the documented raw floor at this decimals");
            assertGe(rawD, Constants.MIN_TOKEN_AMOUNT_RAW_UNITS, "the shipping default clears the raw floor");
        }
    }

    /// For every supported decimals `d in [0, 18]` the creation seed must clear BOTH floors on the raw count it
    /// derives: the VALUE floor (`raw · 10^(18-d)`, decimals-scaling) and the RAW floor (`raw`, decimals-INDEPENDENT).
    /// The two cross at 9 decimals — above it the value floor sets the smallest usable `minTokenAmountValue` and the
    /// factory rejects one below; at or under it the raw floor does and `initialize` rejects one below.
    function test_createPairWithConfig_seededFloorsHonorBothFloorsAcrossDecimals() public {
        for (uint8 d = Constants.MIN_TOKEN_DECIMALS; d <= Constants.MAX_TOKEN_DECIMALS; d++) {
            _assertSeededFloorsAtDecimals(d);
        }
    }

    /// @param d The d-decimal side's token decimals.
    function _assertSeededFloorsAtDecimals(uint8 d) private {
        uint256 precisionD = 10 ** (18 - uint256(d));
        uint256 minValue = Constants.MIN_TOKEN_AMOUNT_RAW_UNITS * precisionD;
        if (minValue < Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR) minValue = Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR;
        assertEq(
            minValue == Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR,
            d >= 9,
            "the value floor dominates exactly at and above 9 decimals"
        );

        MockERC20Flex tokenD = new MockERC20Flex("Mock D", "MCKD", d);
        uint128 amountD = uint128(1_000_000 * 10 ** uint256(d));
        tokenD.mint(owner, uint256(amountD) * 2);
        tokenD.approve(address(factory), type(uint256).max);
        token0.mint(owner, 2_000_000e18);

        PairCreationConfig memory config = defaultPairCreationConfig();
        config.orders.minTokenAmountValue = uint128(minValue - 1);
        vm.expectRevert(
            d < 9
                ? IUniPoolPairCore.UniPoolPairMinTokenAmountBelowRawFloor.selector
                : IUniPoolFactory.UniPoolFactoryMinTokenAmountBelowFloor.selector
        );
        factory.createPairWithConfig(address(token0), address(tokenD), 10_000, 1_000_000e18, amountD, lp, config);

        config.orders.minTokenAmountValue = uint128(minValue);
        (IUniPoolPair newPair,) = createOpenPairWithConfig(
            factory, address(token0), address(tokenD), 10_000, 1_000_000e18, amountD, lp, config
        );
        (IERC20 newToken0,) = newPair.getTokens();
        _assertBothFloorsHold(newPair, address(newToken0) == address(tokenD), precisionD, minValue);
    }

    /// @param newPair The freshly created pair.
    /// @param dIsToken0 Whether the d-decimal token is the pair's token0.
    /// @param precisionD The d-decimal side's raw-to-value scale.
    /// @param minValue The seeded `minTokenAmountValue`.
    function _assertBothFloorsHold(IUniPoolPair newPair, bool dIsToken0, uint256 precisionD, uint256 minValue) private {
        (uint128 min0, uint128 min1) = newPair.getMinTokenAmounts();
        uint256 rawD = dIsToken0 ? min0 : min1;
        uint256 raw18 = dIsToken0 ? min1 : min0;
        assertGe(rawD * precisionD, Constants.MIN_TOKEN_AMOUNT_VALUE_FLOOR, "d-dec side value-equivalent below floor");
        assertGe(rawD, Constants.MIN_TOKEN_AMOUNT_RAW_UNITS, "d-dec side raw count below the raw floor");
        assertEq(raw18, minValue, "18-dec side raw floor equals the seeded value");

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = newPair;
        factory.setMinTokenAmount(dIsToken0, uint128(rawD), pairs);
        factory.setMinTokenAmount(!dIsToken0, uint128(raw18), pairs);
    }
}
