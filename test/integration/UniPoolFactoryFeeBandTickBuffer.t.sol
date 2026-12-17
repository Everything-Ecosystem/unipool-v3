// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanId, LoanParams, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolFactoryFeeBandTickBufferTest is Test {
    uint24 internal constant ONE_PERCENT = 10_000;
    uint24 internal constant TENTH_PERCENT = 1000;
    uint24 internal constant BASIS_POINT = 100;
    uint24 internal constant FINEST = 17;
    uint24 internal constant COARSEST = 1_718_281;
    uint256 internal constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0x7AD3);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;

    function setUp() public {
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 100_000_000e18);
        token1.mint(owner, 100_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
    }

    function test_minTickBuffer_coversTheSameFeeBandOnEveryTier() public view {
        PairCreationConfig memory config = defaultPairCreationConfig();
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 12, "1% tier");
        assertEq(factory.minTickBuffer(TENTH_PERCENT, config), 119, "0.1% tier");
        assertEq(factory.minTickBuffer(BASIS_POINT, config), 1181, "0.01% tier");
        assertEq(factory.minTickBuffer(FINEST, config), 6944, "finest tier");
        assertEq(factory.minTickBuffer(COARSEST, config), 1, "coarsest tier");
    }

    function test_minTickBuffer_chargesTheWholeToleranceWhenTheBandDecaysWithinOneBlock() public view {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.priceDecay = 60;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 13, "a fifth of the tolerance per block");
        config.curve.priceDecay = 12;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 21, "the whole tolerance in one block");
        config.curve.priceDecay = 1;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 21, "never more than the whole tolerance");
    }

    function test_minTickBuffer_countsTheWorstCaseFee() public view {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.utilizationFeeMaxPips = 20_000;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 17, "the utilization surcharge at its max");
        config.fees.utilizationFeeMaxPips = 0;
        config.fees.lpSwapOutFeePips = 62_500;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 12, "an out fee the static fee shadows");
        config.fees.swapFeeGamma = 2.3e14;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 17, "the dynamic fee at its out bound");
    }

    function test_minTickBuffer_isZeroWithTheSpreadGuardOff() public view {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.swapPriceToleranceBps = type(uint16).max;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 0, "1% tier");
        assertEq(factory.minTickBuffer(FINEST, config), 0, "finest tier");
    }

    function test_minTickBuffer_ignoresTheConfigTickBuffer() public view {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = type(int16).max;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 12, "a wide buffer");
        config.borrowRisk.tickBuffer = -1;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 12, "a negative buffer");
    }

    function test_minTickBuffer_shrinksWithAShorterCorrectionDelay() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        factory.setCorrectionDelay(2);
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 12, "1% tier, 2 s");
        assertEq(factory.minTickBuffer(BASIS_POINT, config), 1098, "0.01% tier, 2 s");
        factory.setCorrectionDelay(1);
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 11, "1% tier, 1 s");
        assertEq(factory.minTickBuffer(BASIS_POINT, config), 1089, "0.01% tier, 1 s");
        factory.setCorrectionDelay(FactoryConstants.MAX_PRICE_DECAY);
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 21, "a delay past the decay window charges it all");
    }

    function test_setCorrectionDelay_storesTheDelayAndEmits() public {
        vm.expectEmit(address(factory));
        emit IUniPoolFactory.CorrectionDelayUpdated(1);
        factory.setCorrectionDelay(1);
        assertEq(factory.getCorrectionDelay(), 1);
    }

    function test_setCorrectionDelay_takesItsBoundsAndRefusesPastThem() public {
        factory.setCorrectionDelay(FactoryConstants.MIN_CORRECTION_DELAY);
        assertEq(factory.getCorrectionDelay(), 1, "the floor");
        factory.setCorrectionDelay(FactoryConstants.MAX_PRICE_DECAY);
        assertEq(factory.getCorrectionDelay(), FactoryConstants.MAX_PRICE_DECAY, "the ceiling");
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidCorrectionDelay.selector);
        factory.setCorrectionDelay(0);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidCorrectionDelay.selector);
        factory.setCorrectionDelay(FactoryConstants.MAX_PRICE_DECAY + 1);
        assertEq(factory.getCorrectionDelay(), FactoryConstants.MAX_PRICE_DECAY, "a refused delay leaves the last");
    }

    function test_setCorrectionDelay_revertsWithoutTheConfiguratorRole() public {
        address stranger = address(0x5157);
        bytes32 role = factory.CONFIGURATOR_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, role)
        );
        vm.prank(stranger);
        factory.setCorrectionDelay(1);
    }

    function test_setCorrectionDelay_leavesLivePairsUntilTheirNextCheckedWrite() public {
        IUniPoolPair pair = _createDefault();
        factory.setCorrectionDelay(FactoryConstants.MAX_PRICE_DECAY);
        assertEq(pair.getTickBuffer(), DefaultPairConfig.TICK_BUFFER, "a live pair is not re-checked");
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setTickBuffer(DefaultPairConfig.TICK_BUFFER, _list(pair));
        factory.setTickBuffer(21, _list(pair));
        assertEq(pair.getTickBuffer(), 21, "its next write takes the longer delay's minimum");
    }

    function test_minTickBuffer_revertsOnATierNoGridTakes() public {
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.minTickBuffer(FINEST - 1, defaultPairCreationConfig());
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.minTickBuffer(0, defaultPairCreationConfig());
    }

    function test_createPairWithConfig_revertsBelowTheMinTickBuffer() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = 11;
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.createPairWithConfig(
            address(token0), address(token1), ONE_PERCENT, 1_000_000e18, 1_000_000e18, lp, config
        );
        config.borrowRisk.tickBuffer = 1180;
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.createPairWithConfig(
            address(token0), address(token1), BASIS_POINT, 1_000_000e18, 1_000_000e18, lp, config
        );
        assertEq(factory.getAllPairsLength(), 0, "a refused creation registers nothing");
    }

    function test_createPairWithConfig_acceptsTheMinTickBuffer() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        assertEq(_createWith(ONE_PERCENT, config).getTickBuffer(), 12, "1% pair");
        config.borrowRisk.tickBuffer = 1181;
        assertEq(_createWith(BASIS_POINT, config).getTickBuffer(), 1181, "0.01% pair");
    }

    function test_createPairWithConfig_admitsTheMinimumOfAShorterCorrectionDelay() public {
        factory.setCorrectionDelay(1);
        PairCreationConfig memory config = _withBuffer(1088);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.createPairWithConfig(
            address(token0), address(token1), BASIS_POINT, 1_000_000e18, 1_000_000e18, lp, config
        );
        config.borrowRisk.tickBuffer = 1089;
        assertEq(_createWith(BASIS_POINT, config).getTickBuffer(), 1089, "0.01% pair at 1 s");
    }

    function test_createPairWithConfig_acceptsAnyTickBufferWithTheSpreadGuardOff() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.swapPriceToleranceBps = type(uint16).max;
        config.borrowRisk.tickBuffer = 0;
        assertEq(_createWith(FINEST, config).getTickBuffer(), 0, "no buffer");
    }

    function test_setTickBuffer_revertsBelowTheFeeBand() public {
        IUniPoolPair coarse = _createDefault();
        IUniPoolPair fine = _createWith(BASIS_POINT, _withBuffer(1181));

        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setTickBuffer(11, _list(coarse));
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setTickBuffer(1180, _list(coarse, fine));
        assertEq(coarse.getTickBuffer(), DefaultPairConfig.TICK_BUFFER, "a refused batch leaves the 1% pair");
        assertEq(fine.getTickBuffer(), 1181, "a refused batch leaves the 0.01% pair");

        factory.setTickBuffer(1181, _list(coarse, fine));
        assertEq(coarse.getTickBuffer(), 1181, "1% pair");
        assertEq(fine.getTickBuffer(), 1181, "0.01% pair");
    }

    function test_setTickBuffer_acceptsAnyBufferWhileTheSpreadGuardIsOff() public {
        IUniPoolPair pair = _createDefault();
        factory.setSwapPriceToleranceBps(type(uint16).max, _list(pair));
        factory.setTickBuffer(0, _list(pair));
        assertEq(pair.getTickBuffer(), 0, "no buffer while the guard is off");

        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setSwapPriceToleranceBps(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, _list(pair));
        factory.setTickBuffer(DefaultPairConfig.TICK_BUFFER, _list(pair));
        factory.setSwapPriceToleranceBps(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, _list(pair));
        assertEq(pair.getSwapPriceToleranceBps(), DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, "guard back on");
    }

    function test_setTickBuffer_admitsTheMinimumOfAShorterCorrectionDelay() public {
        IUniPoolPair pair = _createDefault();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setTickBuffer(11, _list(pair));
        factory.setCorrectionDelay(1);
        factory.setTickBuffer(11, _list(pair));
        assertEq(pair.getTickBuffer(), 11, "1% pair at 1 s");
    }

    function test_setFees_revertsWhenTheFeeBandOutgrowsTheBuffer() public {
        IUniPoolPair pair = _createDefault();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setFees(50_000, 7500, 1000, 0, 0, 0, 0, _list(pair));

        factory.setFees(43_000, 7500, 1000, 0, 0, 0, 0, _list(pair));
        (uint24 lpSwapFeePips,,) = pair.getFeesPips();
        assertEq(lpSwapFeePips, 43_000, "a fee the buffer still covers");

        factory.setTickBuffer(14, _list(pair));
        factory.setFees(50_000, 7500, 1000, 0, 0, 0, 0, _list(pair));
        (lpSwapFeePips,,) = pair.getFeesPips();
        assertEq(lpSwapFeePips, 50_000, "the buffer widened first");
    }

    function test_setDynamicFee_revertsWhenTheOutFeeOutgrowsTheBuffer() public {
        IUniPoolPair pair = _createDefault();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setDynamicFee(62_500, 2.3e14, _list(pair));

        factory.setTickBuffer(17, _list(pair));
        factory.setDynamicFee(62_500, 2.3e14, _list(pair));
        (uint24 lpSwapOutFeePips,) = pair.getDynamicFeeParams();
        assertEq(lpSwapOutFeePips, 62_500, "enabled once the buffer covers it");
    }

    function test_setUtilizationFee_revertsWhenTheSurchargeOutgrowsTheBuffer() public {
        IUniPoolPair pair = _createDefault();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setUtilizationFee(20_000, 10_000, _list(pair));

        factory.setTickBuffer(17, _list(pair));
        factory.setUtilizationFee(20_000, 10_000, _list(pair));
        (uint24 utilizationFeeMaxPips,) = pair.getUtilizationFee();
        assertEq(utilizationFeeMaxPips, 20_000, "enabled once the buffer covers it");
    }

    function test_setSwapPriceToleranceBps_revertsWhenOneBlockOfDecayOutgrowsTheBuffer() public {
        IUniPoolPair pair = _createDefault();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setSwapPriceToleranceBps(1200, _list(pair));

        factory.setSwapPriceToleranceBps(1100, _list(pair));
        assertEq(pair.getSwapPriceToleranceBps(), 1100, "a tolerance the buffer still covers");
    }

    function test_setPriceDecay_revertsWhenTheBandDecaysTooFastForTheBuffer() public {
        IUniPoolPair pair = _createDefault();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
        factory.setPriceDecay(105, _list(pair));

        factory.setPriceDecay(106, _list(pair));
        assertEq(pair.getPriceDecay(), 106, "a window the buffer still covers");
    }

    function test_liquidate_minBufferLoanOutlivesAPushToTheSpreadTolerance() public {
        _assertMinBufferLoanOutlivesAPush(defaultPairCreationConfig(), 12, 60);
    }

    function test_liquidate_minBufferLoanOutlivesAPushCapturedInOneBlock() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.priceDecay = 12;
        config.borrowRisk.tickBuffer = 21;
        _assertMinBufferLoanOutlivesAPush(config, 12, 60);
    }

    function test_liquidate_minBufferLoanOutlivesAPushOnOneSecondBlocks() public {
        factory.setCorrectionDelay(1);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = 11;
        assertEq(factory.minTickBuffer(ONE_PERCENT, config), 11, "the 1 s minimum");
        _assertMinBufferLoanOutlivesAPush(config, 1, 240);
    }

    function test_liquidate_minBufferLoanOutlivesAPushFromTheFarEdgeOfTheFeeBand() public {
        IUniPoolPair pair = _createDefault();
        (, uint256 p0) = pair.getPriceBand();
        uint256 market =
            p0 * 1e6 / (1e6 - DefaultPairConfig.LP_SWAP_FEE_PIPS - DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS);
        LoanId id = _openMinBufferLoan(pair, p0);

        _swap(pair, _largestPush(pair), false);
        for (uint256 blockNo; blockNo < 60; ++blockNo) {
            vm.warp(vm.getBlockTimestamp() + 12);
            vm.roll(vm.getBlockNumber() + 1);
            pair.stabilize();
            assertTrue(pair.getIsLoanActive(id), "the minimum-buffer loan was liquidated");
            (uint128 healOut,,,) = pair.quoteAmountOut(true, 1e18);
            assertLe(healOut, market, "undoing the push paid at the market");
        }
    }

    function probePush(IUniPoolPair pair, uint128 amountIn) external {
        _swap(pair, amountIn, false);
    }

    function probeBorrow(IUniPoolPair pair, int24 liquidationTick, uint128 debt) external returns (LoanId id_) {
        vm.prank(borrower);
        (id_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: debt, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }

    function _assertMinBufferLoanOutlivesAPush(PairCreationConfig memory config, uint256 blockTime, uint256 blocks)
        internal
    {
        IUniPoolPair pair = _createWith(ONE_PERCENT, config);
        (, uint256 p0) = pair.getPriceBand();
        LoanId id = _openMinBufferLoan(pair, p0);

        uint128 pushOut = _swap(pair, _largestPush(pair), false);
        bool healed;
        for (uint256 blockNo; blockNo < blocks; ++blockNo) {
            vm.warp(vm.getBlockTimestamp() + blockTime);
            vm.roll(vm.getBlockNumber() + 1);
            pair.stabilize();
            assertTrue(pair.getIsLoanActive(id), "the minimum-buffer loan was liquidated");
            (uint128 healOut,,,) = pair.quoteAmountOut(true, 1e18);
            if (!healed && healOut > p0) {
                _swap(pair, pushOut / 2, true);
                healed = true;
            }
        }
        assertTrue(healed, "undoing the push never paid");
    }

    function _openMinBufferLoan(IUniPoolPair pair, uint256 price) internal returns (LoanId id_) {
        token0.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
        int24 tick = pair.calcTickAtPrice(price, RAY, RAY, true) + pair.getTickBuffer() - 1;
        for (uint256 i; i < 4; ++i) {
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, false);
            uint128 debt = uint128((onTick < inRange ? onTick : inRange) / 2);
            if (debt == 0) {
                ++tick;
                continue;
            }
            try this.probeBorrow(pair, tick, debt) returns (LoanId id) {
                return id;
            } catch (bytes memory reason) {
                assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairInvalidTick.selector, "only the buffer refuses");
                ++tick;
            }
        }
        revert("no minimum-buffer loan");
    }

    function _largestPush(IUniPoolPair pair) internal returns (uint128 amountIn_) {
        uint128 hi = 1_000_000e18;
        for (uint256 i; i < 60; ++i) {
            uint128 mid = uint128((uint256(amountIn_) + hi) / 2);
            if (mid == amountIn_) break;
            uint256 snapshot = vm.snapshotState();
            bool passes;
            try this.probePush(pair, mid) {
                passes = true;
            } catch { }
            vm.revertToState(snapshot);
            if (passes) amountIn_ = mid;
            else hi = mid;
        }
    }

    function _swap(IUniPoolPair pair, uint128 amountIn, bool isToken0Out) internal returns (uint128 out_) {
        (MockERC20 tokenIn, MockERC20 tokenOut) = isToken0Out ? (token1, token0) : (token0, token1);
        tokenIn.mint(trader, amountIn);
        uint256 balanceBefore = tokenOut.balanceOf(trader);
        vm.startPrank(trader);
        tokenIn.approve(address(pair), amountIn);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" })
        );
        vm.stopPrank();
        out_ = uint128(tokenOut.balanceOf(trader) - balanceBefore);
    }

    function _createDefault() internal returns (IUniPoolPair pair_) {
        pair_ = _createWith(ONE_PERCENT, defaultPairCreationConfig());
    }

    function _createWith(uint24 tier, PairCreationConfig memory config) internal returns (IUniPoolPair pair_) {
        (pair_,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), tier, 1_990_000e18, 1_000_000e18, lp, config
        );
    }

    function _withBuffer(int16 tickBuffer) internal pure returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        config_.borrowRisk.tickBuffer = tickBuffer;
    }

    function _list(IUniPoolPair a) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = a;
    }

    function _list(IUniPoolPair a, IUniPoolPair b) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](2);
        pairs_[0] = a;
        pairs_[1] = b;
    }
}
