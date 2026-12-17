// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { atMinTickBuffer } from "../utils/OpenPair.sol";
import { GridPreset, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract CoupledSettersHandler is CommonBase, StdUtils {
    uint256 public constant ACTIONS = 8;
    uint16 internal constant GUARD_OFF = type(uint16).max;

    UniPoolFactory internal factory;
    IUniPoolPair internal coarse;
    IUniPoolPair internal fine;

    mapping(address pair => uint64 delay) public checkedDelay;
    mapping(uint256 action => uint256 count) public accepted;
    mapping(uint256 action => uint256 count) public refused;
    mapping(bytes4 selector => uint256 count) public refusals;

    constructor(UniPoolFactory theFactory, IUniPoolPair coarsePair, IUniPoolPair finePair) {
        factory = theFactory;
        coarse = coarsePair;
        fine = finePair;
        checkedDelay[address(coarsePair)] = theFactory.getCorrectionDelay();
        checkedDelay[address(finePair)] = theFactory.getCorrectionDelay();
    }

    function setFees(uint256 lpSeed, uint256 protocolSeed, uint256 listSeed) external {
        IUniPoolPair[] memory pairs = _targets(listSeed);
        uint24 lpSwapFeePips = uint24(bound(lpSeed, 1, lpSeed % 3 == 0 ? 400_000 : 120_000));
        uint24 protocolSwapFeePips = uint24(bound(protocolSeed, 0, protocolSeed % 3 == 0 ? 400_000 : 30_000));
        try factory.setFees(lpSwapFeePips, protocolSwapFeePips, 1000, 0, 0, 0, 0, pairs) {
            _accept(0, pairs, true);
        } catch (bytes memory err) {
            _refuse(0, err);
        }
    }

    function setDynamicFee(uint256 outSeed, uint256 gammaSeed, uint256 listSeed) external {
        IUniPoolPair[] memory pairs = _targets(listSeed);
        uint64 swapFeeGamma = gammaSeed % 4 == 0 ? 0 : uint64(bound(gammaSeed, 1, 1e18));
        uint24 lpSwapOutFeePips = uint24(bound(outSeed, 0, outSeed % 3 == 0 ? 450_000 : 150_000));
        try factory.setDynamicFee(lpSwapOutFeePips, swapFeeGamma, pairs) {
            _accept(1, pairs, swapFeeGamma != 0);
        } catch (bytes memory err) {
            _refuse(1, err);
        }
    }

    function setUtilizationFee(uint256 maxSeed, uint256 kinkSeed, uint256 listSeed) external {
        IUniPoolPair[] memory pairs = _targets(listSeed);
        uint24 utilizationFeeMaxPips =
            maxSeed % 4 == 0 ? 0 : uint24(bound(maxSeed, 1, maxSeed % 3 == 0 ? 450_000 : 100_000));
        uint16 utilizationKinkBps = uint16(bound(kinkSeed, 10_000, type(uint16).max));
        try factory.setUtilizationFee(utilizationFeeMaxPips, utilizationKinkBps, pairs) {
            _accept(2, pairs, utilizationFeeMaxPips != 0);
        } catch (bytes memory err) {
            _refuse(2, err);
        }
    }

    function setLiquidationPenaltyBps(uint256 penaltySeed, uint256 listSeed) external {
        IUniPoolPair[] memory pairs = _targets(listSeed);
        uint16 penaltyBps = uint16(bound(penaltySeed, 1, FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS));
        try factory.setLiquidationPenaltyBps(penaltyBps, pairs) {
            _accept(3, pairs, false);
        } catch (bytes memory err) {
            _refuse(3, err);
        }
    }

    function setTickBuffer(uint256 bufferSeed, uint256 listSeed) external {
        IUniPoolPair[] memory pairs = _targets(listSeed);
        int16 tickBuffer = int16(uint16(bound(bufferSeed, 0, bufferSeed % 7 == 0 ? 32_767 : 2000)));
        try factory.setTickBuffer(tickBuffer, pairs) {
            _accept(4, pairs, true);
        } catch (bytes memory err) {
            _refuse(4, err);
        }
    }

    function setSwapPriceToleranceBps(uint256 toleranceSeed, uint256 listSeed) external {
        IUniPoolPair[] memory pairs = _targets(listSeed);
        uint16 toleranceBps = toleranceSeed % 8 == 0 ? GUARD_OFF : uint16(bound(toleranceSeed, 100, 5000));
        try factory.setSwapPriceToleranceBps(toleranceBps, pairs) {
            _accept(5, pairs, true);
        } catch (bytes memory err) {
            _refuse(5, err);
        }
    }

    function setPriceDecay(uint256 decaySeed, uint256 listSeed) external {
        IUniPoolPair[] memory pairs = _targets(listSeed);
        uint64 priceDecay = uint64(bound(decaySeed, 1, FactoryConstants.MAX_PRICE_DECAY));
        try factory.setPriceDecay(priceDecay, pairs) {
            _accept(6, pairs, true);
        } catch (bytes memory err) {
            _refuse(6, err);
        }
    }

    function setCorrectionDelay(uint256 delaySeed) external {
        uint64 delay = uint64(bound(delaySeed, 1, delaySeed % 3 == 0 ? FactoryConstants.MAX_PRICE_DECAY : 60));
        factory.setCorrectionDelay(delay);
        ++accepted[7];
    }

    function act(uint256 seed) external {
        uint256 a = uint256(keccak256(abi.encode(seed, "a")));
        uint256 b = uint256(keccak256(abi.encode(seed, "b")));
        uint256 list = uint256(keccak256(abi.encode(seed, "list")));
        uint256 action = seed % ACTIONS;
        if (action == 0) this.setFees(a, b, list);
        else if (action == 1) this.setDynamicFee(a, b, list);
        else if (action == 2) this.setUtilizationFee(a, b, list);
        else if (action == 3) this.setLiquidationPenaltyBps(a, list);
        else if (action == 4) this.setTickBuffer(a, list);
        else if (action == 5) this.setSwapPriceToleranceBps(a, list);
        else if (action == 6) this.setPriceDecay(a, list);
        else this.setCorrectionDelay(a);
    }

    function _targets(uint256 listSeed) internal view returns (IUniPoolPair[] memory pairs_) {
        uint256 shape = listSeed % 4;
        if (shape < 2) {
            pairs_ = new IUniPoolPair[](1);
            pairs_[0] = shape == 0 ? coarse : fine;
            return pairs_;
        }
        pairs_ = new IUniPoolPair[](2);
        (pairs_[0], pairs_[1]) = shape == 2 ? (coarse, fine) : (fine, coarse);
    }

    function _accept(uint256 action, IUniPoolPair[] memory pairs, bool checked) internal {
        ++accepted[action];
        if (!checked) return;
        uint64 delay = factory.getCorrectionDelay();
        for (uint256 i; i < pairs.length; ++i) {
            checkedDelay[address(pairs[i])] = delay;
        }
    }

    function _refuse(uint256 action, bytes memory err) internal {
        bytes4 selector = bytes4(err);
        bool documented = selector == IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector
            || selector == IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector
            || selector == IUniPoolFactory.UniPoolExceedMaxFees.selector
            || selector == IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector;
        if (!documented || err.length != 4) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
        ++refused[action];
        ++refusals[selector];
    }
}

contract UniPoolFactoryCoupledSettersInvariantTest is UniPoolPairFillFixture {
    uint128 internal constant GENESIS = 1_000_000e18;
    uint256 internal constant GUARD_OFF = type(uint16).max;
    uint256 internal constant PIPS_PER_BPS = 100;
    uint256 internal constant FULL_FEE_PIPS = 1_000_000;

    CoupledSettersHandler internal handler;
    IUniPoolPair internal coarse;
    IUniPoolPair internal fine;

    function setUp() public override {
        super.setUp();
        coarse = IUniPoolPair(address(pair));
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        (fine,) = factory.createPairWithConfig(
            address(token0),
            address(token1),
            GridPreset.BASIS_POINT_TIER,
            GENESIS,
            GENESIS,
            lp,
            atMinTickBuffer(factory, GridPreset.BASIS_POINT_TIER, defaultPairCreationConfig())
        );
        handler = new CoupledSettersHandler(factory, coarse, fine);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), address(handler));

        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = CoupledSettersHandler.setFees.selector;
        selectors[1] = CoupledSettersHandler.setDynamicFee.selector;
        selectors[2] = CoupledSettersHandler.setUtilizationFee.selector;
        selectors[3] = CoupledSettersHandler.setLiquidationPenaltyBps.selector;
        selectors[4] = CoupledSettersHandler.setTickBuffer.selector;
        selectors[5] = CoupledSettersHandler.setSwapPriceToleranceBps.selector;
        selectors[6] = CoupledSettersHandler.setPriceDecay.selector;
        selectors[7] = CoupledSettersHandler.setCorrectionDelay.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function _ceilDiv(uint256 x, uint256 y) internal pure returns (uint256 z_) {
        z_ = x / y + (x % y == 0 ? 0 : 1);
    }

    function _worstCaseFeePips(IUniPoolPair target) internal view returns (uint256 worst_, bool dynamicOrdered_) {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = target.getFeesPips();
        (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = target.getDynamicFeeParams();
        (uint24 utilizationFeeMaxPips,) = target.getUtilizationFee();
        worst_ =
            uint256(swapFeeGamma == 0 ? lpSwapFeePips : lpSwapOutFeePips) + protocolSwapFeePips + utilizationFeeMaxPips;
        dynamicOrdered_ = swapFeeGamma == 0 || lpSwapFeePips <= lpSwapOutFeePips;
    }

    function _modelMinTickBuffer(IUniPoolPair target, uint256 worstPips, uint256 delay)
        internal
        view
        returns (uint256 minTickBuffer_)
    {
        uint256 toleranceBps = target.getSwapPriceToleranceBps();
        if (toleranceBps == GUARD_OFF) return 0;
        (uint64 lnBase,,,) = target.getTickGrid();
        uint256 decay = target.getPriceDecay();
        uint256 widened = _ceilDiv(worstPips * (2 * FULL_FEE_PIPS - worstPips) * 1e12, FULL_FEE_PIPS - worstPips);
        uint256 band = _ceilDiv(widened * FULL_FEE_PIPS, FULL_FEE_PIPS - worstPips);
        uint256 tolerance = toleranceBps * 1e14;
        uint256 step = decay <= delay ? tolerance : _ceilDiv(tolerance * delay, decay);
        minTickBuffer_ = _ceilDiv(band + step, lnBase);
    }

    function _assertEnvelopeAndCoupling(IUniPoolPair target, string memory which) internal view {
        (uint256 worst, bool dynamicOrdered) = _worstCaseFeePips(target);
        assertLe(worst, FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS, string.concat(which, ": worst fee over 40%"));
        assertLt(
            worst,
            uint256(target.getLiquidationPenaltyBps()) * PIPS_PER_BPS,
            string.concat(which, ": worst fee not under the penalty")
        );
        assertTrue(dynamicOrdered, string.concat(which, ": static fee over the dynamic bound"));
        int16 tickBuffer = target.getTickBuffer();
        assertGe(tickBuffer, 0, string.concat(which, ": negative buffer"));
        assertGe(
            uint256(uint16(tickBuffer)),
            _modelMinTickBuffer(target, worst, handler.checkedDelay(address(target))),
            string.concat(which, ": buffer under the fee band of its last checked write")
        );
    }

    function _assertBoth() internal view {
        _assertEnvelopeAndCoupling(coarse, "1% pair");
        _assertEnvelopeAndCoupling(fine, "0.01% pair");
    }

    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 64
    function invariant_everyAcceptedSetterSequenceKeepsTheEnvelopeAndTheBufferCoupling() public view {
        _assertBoth();
    }

    function test_coupledSetters_aSeededSequenceKeepsTheEnvelopeAndTheBufferCoupling() public {
        uint256 seed = 1;
        for (uint256 i; i < 600; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            handler.act(seed);
            _assertBoth();
        }

        for (uint256 action; action < handler.ACTIONS(); ++action) {
            assertGt(handler.accepted(action), 0, "an action was never accepted");
        }
        for (uint256 action; action < handler.ACTIONS() - 1; ++action) {
            assertGt(handler.refused(action), 0, "a coupled setter was never refused");
        }
        assertGt(
            handler.refusals(IUniPoolFactory.UniPoolFactoryTickBufferBelowFeeBand.selector), 0, "no buffer refusal"
        );
        assertGt(
            handler.refusals(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector), 0, "no penalty refusal"
        );
        assertGt(handler.refusals(IUniPoolFactory.UniPoolExceedMaxFees.selector), 0, "no combined-cap refusal");
        assertGt(
            handler.refusals(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector), 0, "no dynamic-order refusal"
        );
    }

    function test_coupledSetters_theModelAgreesWithTheFactoryOnTheLivePairs() public {
        uint256 seed = 7;
        for (uint256 i; i < 200; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            handler.act(seed);
            _assertTheModelIsTheFactorys(coarse, GridPreset.ONE_PERCENT_TIER);
            _assertTheModelIsTheFactorys(fine, GridPreset.BASIS_POINT_TIER);
        }
    }

    function _assertTheModelIsTheFactorys(IUniPoolPair target, uint24 tier) internal view {
        (uint256 worst,) = _worstCaseFeePips(target);
        assertEq(
            _modelMinTickBuffer(target, worst, factory.getCorrectionDelay()),
            factory.minTickBuffer(tier, _liveConfig(target)),
            "the model and the factory's view disagree"
        );
    }

    function _liveConfig(IUniPoolPair target) internal view returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        (config_.fees.lpSwapFeePips, config_.fees.protocolSwapFeePips,) = target.getFeesPips();
        (config_.fees.lpSwapOutFeePips, config_.fees.swapFeeGamma) = target.getDynamicFeeParams();
        (config_.fees.utilizationFeeMaxPips,) = target.getUtilizationFee();
        config_.curve.swapPriceToleranceBps = target.getSwapPriceToleranceBps();
        config_.curve.priceDecay = target.getPriceDecay();
    }
}
