// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolFactorySetters as Setters } from "../../src/libraries/UniPoolFactorySetters.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer } from "../utils/OpenPair.sol";
import { DefaultPairConfig, GridPreset, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactoryMinTickBufferEdgesTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;
    uint256 internal constant WIDEST_BUFFER = 32_767;
    uint16 internal constant WIDE_TOLERANCE_BPS = 44_000;
    uint16 internal constant GUARD_OFF = type(uint16).max;

    function _list(IUniPoolPair a) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = a;
    }

    function _create(uint24 tier, PairCreationConfig memory config) internal returns (IUniPoolPair created_) {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        (created_,) = factory.createPairWithConfig(address(token0), address(token1), tier, GENESIS, GENESIS, lp, config);
    }

    function _withTolerance(uint16 toleranceBps) internal pure returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        config_.curve.swapPriceToleranceBps = toleranceBps;
    }

    function _finestPairPastEveryBuffer() internal returns (IUniPoolPair fine_) {
        fine_ = _create(
            GridPreset.FINEST_TIER, atMinTickBuffer(factory, GridPreset.FINEST_TIER, defaultPairCreationConfig())
        );
        factory.setTickBuffer(type(int16).max, _list(fine_));
        factory.setSwapPriceToleranceBps(WIDE_TOLERANCE_BPS, _list(fine_));
        assertLe(
            factory.minTickBuffer(GridPreset.FINEST_TIER, _withTolerance(WIDE_TOLERANCE_BPS)),
            WIDEST_BUFFER,
            "the tolerance fits the widest buffer at the short delay"
        );
        factory.setCorrectionDelay(FactoryConstants.MAX_PRICE_DECAY);
        assertGt(
            factory.minTickBuffer(GridPreset.FINEST_TIER, _withTolerance(WIDE_TOLERANCE_BPS)),
            WIDEST_BUFFER,
            "the longer delay lifts the minimum past every buffer"
        );
    }

    function _expectBelowFeeBand() internal {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector);
    }

    function _ceilDiv(uint256 x, uint256 y) internal pure returns (uint256 z_) {
        z_ = x / y + (x % y == 0 ? 0 : 1);
    }

    function test_setCorrectionDelay_pastInt16MinimumLeavesTheLivePairAsItWas() public {
        IUniPoolPair fine = _finestPairPastEveryBuffer();

        assertEq(fine.getTickBuffer(), type(int16).max, "the buffer is not re-checked");
        assertEq(fine.getSwapPriceToleranceBps(), WIDE_TOLERANCE_BPS, "the tolerance is not re-checked");
        assertEq(factory.getCorrectionDelay(), FactoryConstants.MAX_PRICE_DECAY, "the delay is stored");
    }

    function test_setCorrectionDelay_pastInt16MinimumBlocksEveryCheckedSetter() public {
        IUniPoolPair fine = _finestPairPastEveryBuffer();
        IUniPoolPair[] memory list = _list(fine);

        _expectBelowFeeBand();
        factory.setFees(
            DefaultPairConfig.LP_SWAP_FEE_PIPS,
            DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS,
            DefaultPairConfig.BURN_FEE_PIPS,
            0,
            0,
            0,
            0,
            list
        );
        _expectBelowFeeBand();
        factory.setFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, 0, 0, 0, 0, 0, list);
        _expectBelowFeeBand();
        factory.setDynamicFee(62_500, 2.3e14, list);
        _expectBelowFeeBand();
        factory.setUtilizationFee(20_000, 10_000, list);
        _expectBelowFeeBand();
        factory.setTickBuffer(type(int16).max, list);
        _expectBelowFeeBand();
        factory.setSwapPriceToleranceBps(WIDE_TOLERANCE_BPS - 1, list);
        _expectBelowFeeBand();
        factory.setPriceDecay(FactoryConstants.MAX_PRICE_DECAY, list);
        _expectBelowFeeBand();
        factory.setPriceDecay(1, list);
    }

    function test_setCorrectionDelay_pastInt16MinimumLeavesTheUncheckedSettersOpen() public {
        IUniPoolPair fine = _finestPairPastEveryBuffer();
        IUniPoolPair[] memory list = _list(fine);

        factory.setDynamicFee(0, 0, list);
        factory.setUtilizationFee(0, 10_000, list);
        factory.setLiquidationPenaltyBps(2000, list);
        factory.setBorrowLimitBps(5000, list);

        assertEq(fine.getLiquidationPenaltyBps(), 2000, "the penalty is not coupled to the buffer");
        assertEq(fine.getBorrowLimitBps(), 5000, "the borrow limit is not coupled to the buffer");
    }

    function test_setSwapPriceToleranceBps_guardOffReopensAPairPastInt16Minimum() public {
        IUniPoolPair fine = _finestPairPastEveryBuffer();
        IUniPoolPair[] memory list = _list(fine);

        factory.setSwapPriceToleranceBps(GUARD_OFF, list);
        assertEq(fine.getSwapPriceToleranceBps(), GUARD_OFF, "the guard-off tolerance passes");

        factory.setTickBuffer(32_600, list);
        assertEq(fine.getTickBuffer(), 32_600, "any buffer passes while the guard is off");

        assertGt(
            factory.minTickBuffer(GridPreset.FINEST_TIER, _withTolerance(4500)), 32_600, "a tolerance the buffer misses"
        );
        _expectBelowFeeBand();
        factory.setSwapPriceToleranceBps(4500, list);

        assertLe(
            factory.minTickBuffer(GridPreset.FINEST_TIER, _withTolerance(4400)), 32_600, "a tolerance the buffer covers"
        );
        factory.setSwapPriceToleranceBps(4400, list);
        assertEq(fine.getSwapPriceToleranceBps(), 4400, "the guard is back on at a fitting tolerance");

        factory.setFees(30_000, 7500, 1000, 0, 0, 0, 0, list);
        (uint24 lpSwapFeePips,,) = fine.getFeesPips();
        assertEq(lpSwapFeePips, 30_000, "a checked setter passes again");
    }

    function test_createPairWithConfig_revertsAtTheWidestBufferWhenNoBufferFits() public {
        factory.setCorrectionDelay(FactoryConstants.MAX_PRICE_DECAY);
        PairCreationConfig memory config = _withTolerance(60_000);
        config.borrowRisk.tickBuffer = type(int16).max;
        assertGt(factory.minTickBuffer(GridPreset.FINEST_TIER, config), WIDEST_BUFFER, "no buffer fits");
        uint256 pairsBefore = factory.getAllPairsLength();

        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        _expectBelowFeeBand();
        factory.createPairWithConfig(
            address(token0), address(token1), GridPreset.FINEST_TIER, GENESIS, GENESIS, lp, config
        );
        assertEq(factory.getAllPairsLength(), pairsBefore, "a refused creation registers nothing");

        assertLe(factory.minTickBuffer(OnePercentGrid.TIER, config), WIDEST_BUFFER, "a coarser tier fits the buffer");
        assertEq(_create(OnePercentGrid.TIER, config).getTickBuffer(), type(int16).max, "the 1% tier takes the config");

        config.curve.swapPriceToleranceBps = GUARD_OFF;
        assertEq(
            _create(GridPreset.FINEST_TIER, config).getSwapPriceToleranceBps(),
            GUARD_OFF,
            "the finest tier takes it with the guard off"
        );
    }

    function test_minTickBuffer_isUnreachableAtAFullWorstCaseFee() public view {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = 600_000;
        config.fees.protocolSwapFeePips = 400_000;
        assertEq(factory.minTickBuffer(OnePercentGrid.TIER, config), type(uint256).max, "static fee of 100%");

        config = defaultPairCreationConfig();
        config.fees.utilizationFeeMaxPips = 950_000;
        assertEq(factory.minTickBuffer(OnePercentGrid.TIER, config), type(uint256).max, "surcharge up to 100%");

        config = defaultPairCreationConfig();
        config.fees.swapFeeGamma = 2.3e14;
        config.fees.lpSwapOutFeePips = type(uint24).max;
        assertEq(factory.minTickBuffer(OnePercentGrid.TIER, config), type(uint256).max, "out fee past 100%");
    }

    function test_minTickBuffer_isFiniteOnePipUnderAFullFee() public view {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = 599_999;
        config.fees.protocolSwapFeePips = 400_000;

        uint256 fee = 999_999e12;
        uint256 step = _ceilDiv(
            uint256(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS) * 1e14 * DefaultPairConfig.CORRECTION_DELAY,
            DefaultPairConfig.PRICE_DECAY
        );
        uint256 band = _ceilDiv(_ceilDiv(fee * (2e18 - fee), 1e18 - fee) * 1e18, 1e18 - fee);
        uint256 expected = _ceilDiv(band + step, OnePercentGrid.LN_BASE);

        assertEq(factory.minTickBuffer(OnePercentGrid.TIER, config), expected, "the band of a 99.9999% fee");
        assertEq(expected, 100_499_170_807_032, "about a hundred trillion ticks of the 1% grid");
    }

    function test_minTickBuffer_roundsTheFeeBandAndTheDecayStepUpIntoTheNextTick() public pure {
        assertEq(Setters._minTickBuffer(10_002_000_003_000_006, 1, 100, 1, 1), 1, "a band and a step filling one tick");
        assertEq(
            Setters._minTickBuffer(10_002_000_003_000_005, 1, 100, 1, 1), 2, "the band's last wei costs a second tick"
        );
        assertEq(
            Setters._minTickBuffer(3_335_333_336_333_340, 1, 100, 3, 1), 1, "a band and a third of a step in one tick"
        );
        assertEq(
            Setters._minTickBuffer(3_335_333_336_333_339, 1, 100, 3, 1), 2, "the step's last wei costs a second tick"
        );
    }

    function test_minTickBuffer_revertsOnARangeSizeNoGridTakes() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickRangeSize = 0;
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.minTickBuffer(OnePercentGrid.TIER, config);

        config.borrowRisk.tickRangeSize = 256;
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        factory.minTickBuffer(OnePercentGrid.TIER, config);

        config.borrowRisk.tickRangeSize = 1;
        assertEq(factory.minTickBuffer(OnePercentGrid.TIER, config), 12, "the narrowest range size");
        config.borrowRisk.tickRangeSize = 255;
        assertEq(factory.minTickBuffer(OnePercentGrid.TIER, config), 12, "the widest range size");
    }
}
