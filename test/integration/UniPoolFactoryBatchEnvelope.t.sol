// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactoryBatchEnvelopeTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;
    int16 internal constant WIDE_BUFFER = 60;
    uint16 internal constant TIGHT_PENALTY_BPS = 1000;
    uint24 internal constant SURCHARGE_PIPS = 30_000;
    uint24 internal constant DYNAMIC_OUT_FEE_PIPS = 50_000;
    uint64 internal constant FEE_GAMMA = 2.3e14;

    IUniPoolPair internal roomy;
    IUniPoolPair internal tight;
    IUniPoolPair internal dynamic;

    function setUp() public override {
        super.setUp();
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = WIDE_BUFFER;
        roomy = _create(config);

        config.borrowRisk.liquidationPenaltyBps = TIGHT_PENALTY_BPS;
        config.fees.utilizationFeeMaxPips = SURCHARGE_PIPS;
        tight = _create(config);

        config = defaultPairCreationConfig();
        config.borrowRisk.tickBuffer = WIDE_BUFFER;
        config.fees.lpSwapOutFeePips = DYNAMIC_OUT_FEE_PIPS;
        config.fees.swapFeeGamma = FEE_GAMMA;
        dynamic = _create(config);
    }

    function _create(PairCreationConfig memory config) internal returns (IUniPoolPair created_) {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        (created_,) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, config
        );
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

    function _lpSwapFee(IUniPoolPair target) internal view returns (uint24 lpSwapFeePips_) {
        (lpSwapFeePips_,,) = target.getFeesPips();
    }

    function _outFee(IUniPoolPair target) internal view returns (uint24 lpSwapOutFeePips_) {
        (lpSwapOutFeePips_,) = target.getDynamicFeeParams();
    }

    function _surcharge(IUniPoolPair target) internal view returns (uint24 utilizationFeeMaxPips_) {
        (utilizationFeeMaxPips_,) = target.getUtilizationFee();
    }

    function _expectPenaltyRefusal() internal {
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
    }

    function test_setFees_batchRevertsWhenOneListedPairBreaksItsOwnEnvelope() public {
        _expectPenaltyRefusal();
        factory.setFees(70_000, 7500, 1000, 0, 0, 0, 0, _list(roomy, tight));
        _expectPenaltyRefusal();
        factory.setFees(70_000, 7500, 1000, 0, 0, 0, 0, _list(tight, roomy));
        assertEq(_lpSwapFee(roomy), DefaultPairConfig.LP_SWAP_FEE_PIPS, "a refused batch leaves the roomy pair");
        assertEq(_lpSwapFee(tight), DefaultPairConfig.LP_SWAP_FEE_PIPS, "a refused batch leaves the tight pair");

        factory.setFees(70_000, 7500, 1000, 0, 0, 0, 0, _list(roomy));
        assertEq(_lpSwapFee(roomy), 70_000, "the roomy pair admits the fee on its own");
        assertEq(_lpSwapFee(tight), DefaultPairConfig.LP_SWAP_FEE_PIPS, "the tight pair was not listed");
    }

    function test_setFees_batchRevertsWhenOneListedPairHasADynamicFeeBoundUnderTheNewFee() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setFees(60_000, 7500, 1000, 0, 0, 0, 0, _list(roomy, dynamic));
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setFees(60_000, 7500, 1000, 0, 0, 0, 0, _list(dynamic, roomy));
        assertEq(_lpSwapFee(roomy), DefaultPairConfig.LP_SWAP_FEE_PIPS, "a refused batch leaves the static pair");
        assertEq(_lpSwapFee(dynamic), DefaultPairConfig.LP_SWAP_FEE_PIPS, "a refused batch leaves the dynamic pair");

        factory.setFees(DYNAMIC_OUT_FEE_PIPS, 7500, 1000, 0, 0, 0, 0, _list(roomy, dynamic));
        assertEq(_lpSwapFee(roomy), DYNAMIC_OUT_FEE_PIPS, "a fee at the out bound passes the static pair");
        assertEq(_lpSwapFee(dynamic), DYNAMIC_OUT_FEE_PIPS, "a fee at the out bound passes the dynamic pair");
    }

    function test_setDynamicFee_batchRevertsWhenOneListedPairBreaksItsOwnEnvelope() public {
        _expectPenaltyRefusal();
        factory.setDynamicFee(80_000, FEE_GAMMA, _list(roomy, tight));
        _expectPenaltyRefusal();
        factory.setDynamicFee(80_000, FEE_GAMMA, _list(tight, roomy));
        assertEq(_outFee(roomy), 0, "a refused batch leaves the roomy pair");
        assertEq(_outFee(tight), 0, "a refused batch leaves the tight pair");

        factory.setDynamicFee(80_000, FEE_GAMMA, _list(roomy));
        assertEq(_outFee(roomy), 80_000, "the roomy pair admits the out fee on its own");
        assertEq(_outFee(tight), 0, "the tight pair was not listed");
    }

    function test_setDynamicFee_batchRevertsWhenOneListedPairHasAStaticFeeOverTheNewOutBound() public {
        factory.setFees(90_000, 7500, 1000, 0, 0, 0, 0, _list(roomy));

        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setDynamicFee(60_000, FEE_GAMMA, _list(dynamic, roomy));
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setDynamicFee(60_000, FEE_GAMMA, _list(roomy, dynamic));
        assertEq(_outFee(dynamic), DYNAMIC_OUT_FEE_PIPS, "a refused batch leaves the dynamic pair");
        assertEq(_outFee(roomy), 0, "a refused batch leaves the static pair");

        factory.setDynamicFee(60_000, FEE_GAMMA, _list(dynamic));
        assertEq(_outFee(dynamic), 60_000, "the pair whose static fee sits under the bound admits it");
    }

    function test_setUtilizationFee_batchRevertsWhenOneListedPairBreaksItsOwnEnvelope() public {
        _expectPenaltyRefusal();
        factory.setUtilizationFee(60_000, 10_000, _list(roomy, tight));
        _expectPenaltyRefusal();
        factory.setUtilizationFee(60_000, 10_000, _list(tight, roomy));
        assertEq(_surcharge(roomy), 0, "a refused batch leaves the roomy pair");
        assertEq(_surcharge(tight), SURCHARGE_PIPS, "a refused batch leaves the tight pair");

        factory.setUtilizationFee(60_000, 10_000, _list(roomy));
        assertEq(_surcharge(roomy), 60_000, "the roomy pair admits the surcharge on its own");
        assertEq(_surcharge(tight), SURCHARGE_PIPS, "the tight pair was not listed");
    }

    function test_setLiquidationPenaltyBps_batchRevertsWhenOneListedPairCarriesASurchargeOverThePenalty() public {
        _expectPenaltyRefusal();
        factory.setLiquidationPenaltyBps(700, _list(roomy, tight));
        _expectPenaltyRefusal();
        factory.setLiquidationPenaltyBps(700, _list(tight, roomy));
        assertEq(roomy.getLiquidationPenaltyBps(), DefaultPairConfig.LIQUIDATION_PENALTY_BPS, "roomy pair unchanged");
        assertEq(tight.getLiquidationPenaltyBps(), TIGHT_PENALTY_BPS, "tight pair unchanged");

        factory.setLiquidationPenaltyBps(700, _list(roomy));
        assertEq(roomy.getLiquidationPenaltyBps(), 700, "the pair without a surcharge admits the penalty");
        assertEq(tight.getLiquidationPenaltyBps(), TIGHT_PENALTY_BPS, "the tight pair was not listed");
    }

    function test_setLiquidationPenaltyBps_readsEachListedPairsOwnFees() public {
        factory.setFees(120_000, 7500, 1000, 0, 0, 0, 0, _list(roomy));

        _expectPenaltyRefusal();
        factory.setLiquidationPenaltyBps(1200, _list(dynamic, roomy));
        _expectPenaltyRefusal();
        factory.setLiquidationPenaltyBps(1200, _list(roomy, dynamic));
        assertEq(
            dynamic.getLiquidationPenaltyBps(), DefaultPairConfig.LIQUIDATION_PENALTY_BPS, "dynamic pair unchanged"
        );
        assertEq(roomy.getLiquidationPenaltyBps(), DefaultPairConfig.LIQUIDATION_PENALTY_BPS, "roomy pair unchanged");

        factory.setLiquidationPenaltyBps(1200, _list(dynamic, tight));
        assertEq(dynamic.getLiquidationPenaltyBps(), 1200, "the lower-fee pairs admit the penalty");
        assertEq(tight.getLiquidationPenaltyBps(), 1200, "the surcharge pair admits a penalty over its worst case");
    }
}
