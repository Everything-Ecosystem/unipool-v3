// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolFactoryFeeEnvelopeCapTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;
    uint24 internal constant CAP = FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS;
    uint24 internal constant LP_FEE = DefaultPairConfig.LP_SWAP_FEE_PIPS;
    uint24 internal constant PROTOCOL_FEE = DefaultPairConfig.PROTOCOL_SWAP_FEE_PIPS;
    uint24 internal constant OUT_FEE = 300_000;
    uint24 internal constant SURCHARGE = 100_000;
    uint64 internal constant FEE_GAMMA = 1e15;
    uint16 internal constant KINK = 10_000;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = unguardedPairCreationConfig();
        config_.borrowRisk.liquidationPenaltyBps = FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS;
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _fundGenesis() internal {
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
    }

    function _create(PairCreationConfig memory config) internal returns (IUniPoolPair created_) {
        _fundGenesis();
        (created_,) = factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, config
        );
    }

    function _expectCreateRevert(PairCreationConfig memory config, bytes4 selector) internal {
        _fundGenesis();
        vm.expectRevert(selector);
        factory.createPairWithConfig(
            address(token0), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, config
        );
    }

    function _setFees(uint24 protocolSwapFeePips) internal {
        factory.setFees(LP_FEE, protocolSwapFeePips, 0, 0, 0, 0, 0, _pairs());
    }

    function test_createPairWithConfig_revertsWhenTheOutFeeLiftsTheWorstCasePastTheCombinedCap() public {
        PairCreationConfig memory config = _pairConfig();
        config.fees.swapFeeGamma = FEE_GAMMA;
        config.fees.lpSwapOutFeePips = CAP - PROTOCOL_FEE + 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMaxFees.selector);

        config.fees.lpSwapOutFeePips = CAP - PROTOCOL_FEE;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);

        config.fees.lpSwapOutFeePips = CAP - PROTOCOL_FEE - 1;
        (uint24 lpSwapOutFeePips,) = _create(config).getDynamicFeeParams();
        assertEq(lpSwapOutFeePips, CAP - PROTOCOL_FEE - 1);
    }

    function test_createPairWithConfig_revertsWhenTheSurchargeLiftsTheWorstCasePastTheCombinedCap() public {
        PairCreationConfig memory config = _pairConfig();
        config.fees.utilizationFeeMaxPips = CAP - LP_FEE - PROTOCOL_FEE + 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMaxFees.selector);

        config.fees.utilizationFeeMaxPips = CAP - LP_FEE - PROTOCOL_FEE;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);

        config.fees.utilizationFeeMaxPips = CAP - LP_FEE - PROTOCOL_FEE - 1;
        (uint24 utilizationFeeMaxPips,) = _create(config).getUtilizationFee();
        assertEq(utilizationFeeMaxPips, CAP - LP_FEE - PROTOCOL_FEE - 1);
    }

    function test_setFees_revertsWhenTheOutFeeLiftsTheWorstCasePastTheCombinedCap() public {
        factory.setDynamicFee(OUT_FEE, FEE_GAMMA, _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxFees.selector);
        _setFees(CAP - OUT_FEE + 1);

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        _setFees(CAP - OUT_FEE);

        _setFees(CAP - OUT_FEE - 1);
        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        assertEq(protocolSwapFeePips, CAP - OUT_FEE - 1);
    }

    function test_setFees_revertsWhenTheSurchargeLiftsTheWorstCasePastTheCombinedCap() public {
        factory.setUtilizationFee(SURCHARGE, KINK, _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxFees.selector);
        _setFees(CAP - LP_FEE - SURCHARGE + 1);

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        _setFees(CAP - LP_FEE - SURCHARGE);

        _setFees(CAP - LP_FEE - SURCHARGE - 1);
        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        assertEq(protocolSwapFeePips, CAP - LP_FEE - SURCHARGE - 1);
    }

    function test_setDynamicFee_revertsWhenTheOutFeeLiftsTheWorstCasePastTheCombinedCap() public {
        factory.setUtilizationFee(SURCHARGE, KINK, _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxFees.selector);
        factory.setDynamicFee(CAP - PROTOCOL_FEE - SURCHARGE + 1, FEE_GAMMA, _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setDynamicFee(CAP - PROTOCOL_FEE - SURCHARGE, FEE_GAMMA, _pairs());

        factory.setDynamicFee(CAP - PROTOCOL_FEE - SURCHARGE - 1, FEE_GAMMA, _pairs());
        (uint24 lpSwapOutFeePips,) = IUniPoolPair(address(pair)).getDynamicFeeParams();
        assertEq(lpSwapOutFeePips, CAP - PROTOCOL_FEE - SURCHARGE - 1);
    }

    function test_setUtilizationFee_revertsWhenTheSurchargeLiftsTheStaticWorstCasePastTheCombinedCap() public {
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxFees.selector);
        factory.setUtilizationFee(CAP - LP_FEE - PROTOCOL_FEE + 1, KINK, _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setUtilizationFee(CAP - LP_FEE - PROTOCOL_FEE, KINK, _pairs());

        factory.setUtilizationFee(CAP - LP_FEE - PROTOCOL_FEE - 1, KINK, _pairs());
        (uint24 utilizationFeeMaxPips,) = IUniPoolPair(address(pair)).getUtilizationFee();
        assertEq(utilizationFeeMaxPips, CAP - LP_FEE - PROTOCOL_FEE - 1);
    }

    function test_setUtilizationFee_revertsWhenTheSurchargeLiftsTheDynamicWorstCasePastTheCombinedCap() public {
        factory.setDynamicFee(OUT_FEE, FEE_GAMMA, _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxFees.selector);
        factory.setUtilizationFee(CAP - OUT_FEE - PROTOCOL_FEE + 1, KINK, _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setUtilizationFee(CAP - OUT_FEE - PROTOCOL_FEE, KINK, _pairs());

        factory.setUtilizationFee(CAP - OUT_FEE - PROTOCOL_FEE - 1, KINK, _pairs());
        (uint24 utilizationFeeMaxPips,) = IUniPoolPair(address(pair)).getUtilizationFee();
        assertEq(utilizationFeeMaxPips, CAP - OUT_FEE - PROTOCOL_FEE - 1);
    }
}
