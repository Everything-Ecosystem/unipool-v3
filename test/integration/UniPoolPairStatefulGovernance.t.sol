// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { InterestParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory as FactoryErrors } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore as PairErrors } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { deployUniPoolCapacityModelCurve } from "../utils/DeployArtifact.sol";
import { ImplementationSwapActions } from "./UniPoolPairLiveStateImplementationSwap.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

struct GovFees {
    uint24 lpFee;
    uint24 protocolFee;
    uint24 burnFee;
    uint8 digit;
    uint8 exponent;
}

abstract contract GovernanceActions is UniPoolPairInvariantHandler {
    uint64 internal constant GOV_NEVER_HELD_PAUSED = Constants.PAUSE_LIQUIDATION_GROUP;
    uint256 internal constant GOV_PAUSE_BITS = 31;
    uint160 internal constant GOV_FIRST_COLLECTOR = 0xC0111EC7000;

    UniPoolFactory internal govFactory;
    address internal govAdmin;
    address[2] internal govModels;
    mapping(bytes4 => bool) internal govAdmitsRefusal;

    mapping(bytes4 => uint256) public govCommits;
    mapping(bytes4 => uint256) public govRefusals;
    uint256 public govCommitted;
    uint256 public govRefused;
    uint256 public govChecks;
    uint256 public govActionsUnderAPause;
    uint256 public govActionsMidRamp;
    uint256 public govFullPauses;
    uint256 public govUpdatesUnderAFullPause;
    uint256 public govForcedRepegsCommitted;
    uint256 public govSkippedUnderAPause;

    function govSetFees(uint256 seed) external {
        GovFees memory fees = GovFees({
            lpFee: uint24(bound(_bits(seed, 0, 24), 1, 60_000)),
            protocolFee: uint24(bound(_bits(seed, 24, 24), 0, 20_000)),
            burnFee: uint24(bound(_bits(seed, 48, 24), 0, 5000)),
            digit: uint8(bound(_bits(seed, 72, 8), 0, 9)),
            exponent: uint8(bound(_bits(seed, 80, 8), 0, 18))
        });
        vm.prank(govAdmin);
        try govFactory.setFees(
            fees.lpFee,
            fees.protocolFee,
            fees.burnFee,
            fees.digit,
            fees.exponent,
            fees.digit,
            fees.exponent,
            _govPairs()
        ) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetDynamicFee(uint256 seed) external {
        (uint24 lpFee,,) = pairViews.getFeesPips();
        uint24 outFee = _bits(seed, 0, 8) % 3 == 0 ? 0 : lpFee + uint24(bound(_bits(seed, 8, 32), 0, 100_000));
        uint64 feeGamma = _bits(seed, 0, 8) % 3 == 0 ? 0 : uint64(bound(_bits(seed, 40, 64), 1e12, 1e18));
        vm.prank(govAdmin);
        try govFactory.setDynamicFee(outFee, feeGamma, _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetMakerFees(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setMakerFees(
            uint24(bound(_bits(seed, 0, 24), 0, 1_000_000)),
            uint24(bound(_bits(seed, 24, 24), 0, 1_000_000)),
            _govPairs()
        ) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetUtilizationFee(uint256 seed) external {
        uint24 maxFee = _bits(seed, 0, 8) % 4 == 0 ? 0 : uint24(bound(_bits(seed, 8, 32), 1, 50_000));
        uint16 kink = uint16(bound(_bits(seed, 40, 16), 10_000, 30_000));
        vm.prank(govAdmin);
        try govFactory.setUtilizationFee(maxFee, kink, _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetProtocolLoanFee(bool isToken0, uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setProtocolLoanFeePips(uint24(bound(_bits(seed, 0, 24), 0, 100_000)), _govSide(isToken0)) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetInterestRates(bool isToken0, uint256 seed) external {
        InterestParams memory params = InterestParams({
            protocolInterestFeePips: uint24(bound(_bits(seed, 0, 24), 0, 900_000)),
            optimalPointBps: uint16(bound(_bits(seed, 24, 24), 500, 9900)),
            interestRateBaseBps: uint32(bound(_bits(seed, 48, 24), 0, 1000)),
            interestRateOptimalBps: uint32(bound(_bits(seed, 72, 24), 0, 5000)),
            interestRateAddBps: uint32(bound(_bits(seed, 96, 24), 0, 60_000))
        });
        vm.prank(govAdmin);
        try govFactory.setInterestRates(params, _govSide(isToken0)) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetLendFactor(bool isToken0, uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setLendFactor(uint32(bound(_bits(seed, 0, 32), 0, 1_000_000)), _govSide(isToken0)) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetBorrowLimit(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setBorrowLimitBps(uint16(bound(_bits(seed, 0, 16), 1, 9999)), _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetLendBorrow(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setLendBorrowBps(uint16(bound(_bits(seed, 0, 16), 0, 10_000)), _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetLiquidationPenalty(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setLiquidationPenaltyBps(uint16(bound(_bits(seed, 0, 16), 1, 4000)), _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetMaxBorrowPerTickAndRange(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setMaxBorrowPerTickAndRange(
            uint32(bound(_bits(seed, 0, 32), 1, 200_000)), uint32(bound(_bits(seed, 32, 32), 1, 100_000)), _govPairs()
        ) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetTickBuffer(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setTickBuffer(int16(int256(bound(_bits(seed, 0, 8), 0, 60))), _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetCorrectionDelay(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setCorrectionDelay(uint64(bound(_bits(seed, 0, 16), 1, 3600))) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetTickRangeSize(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setTickRangeSize(uint16(bound(_bits(seed, 0, 8), 1, 255)), _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetSwapPriceTolerance(uint256 seed) external {
        uint16 tolerance = _bits(seed, 0, 8) % 3 == 0 ? type(uint16).max : uint16(bound(_bits(seed, 8, 16), 100, 5000));
        vm.prank(govAdmin);
        try govFactory.setSwapPriceToleranceBps(tolerance, _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govRamp(uint256 seed) external {
        (uint64 ann, uint64 gamma,,,,) = pairViews.getCurveParams();
        uint64 futureAnn = uint64(
            bound(
                _bits(seed, 0, 64),
                FixedPointMathLib.max(MIN_A, ann / 4),
                FixedPointMathLib.min(MAX_A, uint256(ann) * 4)
            )
        );
        uint64 futureGamma = uint64(
            bound(
                _bits(seed, 64, 64),
                FixedPointMathLib.max(MIN_GAMMA, gamma / 4),
                FixedPointMathLib.min(MAX_GAMMA, uint256(gamma) * 4)
            )
        );
        uint64 futureTime = uint64(vm.getBlockTimestamp() + bound(_bits(seed, 128, 32), 1 days, 8 days));
        vm.prank(govAdmin);
        try govFactory.rampAGamma(futureAnn, futureGamma, futureTime, _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govStopRamp() external {
        vm.prank(govAdmin);
        try govFactory.stopRampAGamma(_govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetRepegParams(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setRepegParams(
            uint64(bound(_bits(seed, 0, 64), 0, 1e16)),
            uint64(bound(_bits(seed, 64, 64), 1e12, 5e16)),
            uint64(bound(_bits(seed, 128, 32), 1, 7 days)),
            _govPairs()
        ) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetPriceDecay(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setPriceDecay(uint64(bound(_bits(seed, 0, 16), 1, 3600)), _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govForceRepeg() external {
        vm.prank(govAdmin);
        try govFactory.forceRepeg(_govPairs()) returns (bool[] memory committed) {
            if (committed[0]) govForcedRepegsCommitted++;
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetMinTokenAmount(bool isToken0, uint256 seed) external {
        uint256 precision = isToken0 ? PRECISION0 : PRECISION1;
        uint128 floor = uint128(FixedPointMathLib.max(1e12 / precision, 1000));
        vm.prank(govAdmin);
        try govFactory.setMinTokenAmount(
            isToken0, uint128(bound(_bits(seed, 0, 128), floor, 1e21 / precision)), _govPairs()
        ) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetLentOrderFactor(uint256 seed) external {
        uint32 factor = _bits(seed, 0, 8) % 4 == 0 ? 0 : uint32(bound(_bits(seed, 8, 32), 1, 100_000));
        vm.prank(govAdmin);
        try govFactory.setLentOrderFactor(factor, _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetFillTicks(uint256 seed) external {
        uint16 minTicks = uint16(bound(_bits(seed, 0, 16), 0, 8));
        uint16 maxTicks = uint16(bound(_bits(seed, 16, 16), minTicks == 0 ? 1 : minTicks, 64));
        vm.prank(govAdmin);
        try govFactory.setFillTicks(minTicks, maxTicks, _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetCapacityModel(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setCapacityModel(govModels[seed % 2], _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govSetFeeCollector(uint256 seed) external {
        vm.prank(govAdmin);
        try govFactory.setFeeCollector(address(GOV_FIRST_COLLECTOR + uint160(seed % 3)), _govPairs()) {
            _govCommit();
        } catch (bytes memory err) {
            _govRefuse(err);
        }
        _govLeave();
    }

    function govPause(uint256 seed) external {
        uint64 mask;
        for (uint256 i; i < 3; ++i) {
            mask |= uint64(1) << uint64(uint256(keccak256(abi.encode(seed, i))) % GOV_PAUSE_BITS);
        }
        mask &= ~GOV_NEVER_HELD_PAUSED;
        if (mask == 0) return;
        vm.prank(govAdmin);
        govFactory.pause(mask, _govPairs());
        assertEq(pairViews.getPausedMask() & mask, mask, "a pause left one of its bits clear");
        _govCommit();
        _govLeave();
    }

    function govPauseEntries() external {
        vm.prank(govAdmin);
        govFactory.pause(Constants.PAUSE_ENTRY, _govPairs());
        assertEq(
            pairViews.getPausedMask() & Constants.PAUSE_ENTRY, Constants.PAUSE_ENTRY, "an entry door was left open"
        );
        _govCommit();
        _govLeave();
    }

    function govUnpause() external {
        uint64 mask = pairViews.getPausedMask();
        if (mask == 0) return;
        vm.prank(govAdmin);
        govFactory.unpause(mask, _govPairs());
        assertEq(pairViews.getPausedMask(), 0, "an unpause of the whole mask left a bit set");
        _govCommit();
        _govLeave();
    }

    function govPauseEverythingBriefly(uint256 iterSeed) external {
        uint64 held = pairViews.getPausedMask();
        vm.prank(govAdmin);
        govFactory.pause(Constants.PAUSE_ALL, _govPairs());
        bytes4 refusal;
        try pairViews.liquidate(bound(iterSeed, 1, 25)) { }
        catch (bytes memory err) {
            refusal = bytes4(err);
        }
        assertEq(refusal, PairErrors.UniPoolPairPaused.selector, "a fully paused pair ran a liquidation");
        try pairViews.updateState() {
            govUpdatesUnderAFullPause++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        vm.prank(govAdmin);
        govFactory.unpause(Constants.PAUSE_ALL, _govPairs());
        if (held != 0) {
            vm.prank(govAdmin);
            govFactory.pause(held, _govPairs());
        }
        assertEq(pairViews.getPausedMask(), held, "the mask held before the full pause was not restored");
        govFullPauses++;
        _govCommit();
        _govLeave();
    }

    function govTransferOrderToDelegate(uint256 orderSeed) external {
        if (_govHeldPaused(Constants.PAUSE_TRANSFER_ORDER)) return;
        this.transferOrderToDelegate(orderSeed);
    }

    function govTransferOrderDelegated(uint256 orderSeed) external {
        if (_govHeldPaused(Constants.PAUSE_TRANSFER_ORDER | Constants.PAUSE_EXECUTE_FOR)) return;
        this.transferOrderDelegated(orderSeed);
    }

    function govTransferLiquidityPosition(uint256 fromSeed, uint256 toSeed, uint256 cellSeed, uint256 amountSeed)
        external
    {
        if (_govHeldPaused(Constants.PAUSE_TRANSFER_LIQUIDITY | Constants.PAUSE_EXECUTE_FOR)) return;
        this.transferLiquidityPosition(fromSeed, toSeed, cellSeed, amountSeed);
    }

    function govCrashPastTheLowestLoan(bool isToken0) external {
        if (_govHeldPaused(Constants.PAUSE_SWAP)) return;
        this.crashPastTheLowestLoan(isToken0);
    }

    function govDistributeFees() external {
        if (_govHeldPaused(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES)) return;
        this.distributeFees(0);
    }

    function _initGovernance(UniPoolFactory factory, address admin) internal {
        govFactory = factory;
        govAdmin = admin;
        govModels[0] = address(deployUniPoolCapacityModelCurve());
        govModels[1] = address(deployUniPoolCapacityModelCurve());
        _govAdmit(
            abi.encodePacked(
                FactoryErrors.UniPoolExceedMax.selector,
                FactoryErrors.UniPoolMaxPenaltyExceeded.selector,
                FactoryErrors.UniPoolExceedMaxFees.selector,
                FactoryErrors.UniPoolFactoryLpSwapFeeBelowFloor.selector,
                FactoryErrors.UniPoolFactoryInvalidDynamicFee.selector
            )
        );
        _govAdmit(
            abi.encodePacked(
                FactoryErrors.UniPoolExceedMaxInterest.selector,
                FactoryErrors.UniPoolFactoryInvalidSwapPriceTolerance.selector,
                FactoryErrors.UniPoolFactoryInvalidTickBuffer.selector,
                FactoryErrors.UniPoolFactoryTickBufferBelowFeeBand.selector,
                FactoryErrors.UniPoolFactorySwapFeeExceedsPenalty.selector
            )
        );
        _govAdmit(
            abi.encodePacked(
                FactoryErrors.UniPoolFactoryUtilizationKinkBelowCap.selector,
                FactoryErrors.UniPoolFactoryInvalidRepegParams.selector,
                FactoryErrors.UniPoolFactoryInvalidPriceDecay.selector,
                FactoryErrors.UniPoolFactoryMinTokenAmountBelowFloor.selector,
                FactoryErrors.UniPoolFactoryAGammaOutOfBounds.selector
            )
        );
        _govAdmit(
            abi.encodePacked(
                PairErrors.UniPoolPairRampTimeTooShort.selector,
                PairErrors.UniPoolPairRampTimeTooLong.selector,
                PairErrors.UniPoolPairRampTooSoon.selector,
                PairErrors.UniPoolPairNoRampInProgress.selector,
                PairErrors.UniPoolPairAGammaOutOfBounds.selector
            )
        );
        _govAdmit(
            abi.encodePacked(
                PairErrors.UniPoolPairAGammaChangeTooLarge.selector,
                PairErrors.UniPoolPairLendFactorExceedsMax.selector,
                PairErrors.UniPoolPairMinTokenAmountBelowFloor.selector,
                PairErrors.UniPoolPairMinTokenAmountBelowRawFloor.selector,
                PairErrors.UniPoolPairInvalidFillTicks.selector
            )
        );
        _govAdmit(
            abi.encodePacked(
                PairErrors.UniPoolPairMakerFeeShareExceedsMax.selector,
                PairErrors.UniPoolPairInvalidProtocolFeeThreshold.selector,
                PairErrors.UniPoolPairInvalidRepegParams.selector,
                PairErrors.UniPoolPairInvalidPriceDecay.selector,
                PairErrors.UniPoolPairInvalidLentOrderFactor.selector
            )
        );
        _govAdmit(abi.encodePacked(PairErrors.UniPoolPairFeeExceedsMax.selector));
    }

    function _govAdmit(bytes memory refusals) internal {
        for (uint256 i; i < refusals.length; i += 4) {
            bytes4 refusal;
            assembly ("memory-safe") {
                refusal := mload(add(add(refusals, 0x20), i))
            }
            govAdmitsRefusal[refusal] = true;
        }
    }

    function _govCommit() internal {
        govCommits[msg.sig]++;
        govCommitted++;
    }

    function _govRefuse(bytes memory err) internal {
        if (err.length < 4 || !govAdmitsRefusal[bytes4(err)]) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
        govRefusals[msg.sig]++;
        govRefused++;
    }

    function _govLeave() internal {
        if (pairViews.getPausedMask() != 0) govActionsUnderAPause++;
        (,,,,, uint64 futureTime) = pairViews.getAGammaRampState();
        if (futureTime > vm.getBlockTimestamp()) govActionsMidRamp++;
        pairViews.updateState();
        pairViews.liquidate(4);
        govChecks++;
        _snap();
    }

    function _govHeldPaused(uint64 flags) internal returns (bool paused_) {
        paused_ = pairViews.getPausedMask() & flags != 0;
        if (paused_) govSkippedUnderAPause++;
    }

    function _bits(uint256 seed, uint256 shift, uint256 width) internal pure returns (uint256 field_) {
        field_ = (seed >> shift) & ((uint256(1) << width) - 1);
    }

    function _govPairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = pairViews;
    }

    function _govSide(bool isToken0) internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](1);
        tokens_[0] = PairToken({ pair: pairViews, isToken0: isToken0 });
    }
}

contract GovernanceHandler is GovernanceActions, ImplementationSwapActions {
    constructor(
        UniPoolPairFillHarness harness,
        MockERC20 mockToken0,
        MockERC20 mockToken1,
        UniPoolFactory factory,
        address admin
    ) UniPoolPairInvariantHandler(harness, mockToken0, mockToken1) {
        _initGovernance(factory, admin);
        _initImplementationSwaps(factory, admin);
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 80
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 80
contract UniPoolPairStatefulGovernanceTest is UniPoolPairStatefulWalk {
    GovernanceHandler internal gov;

    function setUp() public override {
        super.setUp();
        bytes4[] memory seeded = _seededGovernance();
        for (uint256 i; i < seeded.length; ++i) {
            _register(seeded[i], "u");
        }
        bytes4[] memory sided = _sidedGovernance();
        for (uint256 i; i < sided.length; ++i) {
            _register(sided[i], "bu");
        }
        bytes4[] memory plain = _plainGovernance();
        for (uint256 i; i < plain.length; ++i) {
            _register(plain[i], "");
        }
        _register(GovernanceActions.govTransferOrderToDelegate.selector, "u");
        _register(GovernanceActions.govTransferOrderDelegated.selector, "u");
        _register(GovernanceActions.govTransferLiquidityPosition.selector, "uuuu");
        _register(GovernanceActions.govCrashPastTheLowestLoan.selector, "b");
    }

    function invariant_everyIdentityHoldsAcrossGovernance_andAccrualAndLiquidationNeverRevert() public view {
        _assertEveryStatefulIdentity();
    }

    function afterInvariant() external view override {
        console.log("governance commits / refusals:", gov.govCommitted(), gov.govRefused());
        console.log(
            "governance actions under a pause / mid-ramp:", gov.govActionsUnderAPause(), gov.govActionsMidRamp()
        );
        console.log("full pauses / updates under one:", gov.govFullPauses(), gov.govUpdatesUnderAFullPause());
        console.log("user actions skipped under a pause:", gov.govSkippedUnderAPause());
        console.log(
            "pair / factory implementation swaps:", gov.pairImplementationSwaps(), gov.factoryImplementationSwaps()
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_everySetter_commitsOnAPairWithEveryPositionKindOpen_andEveryIdentityHolds() public {
        _tour();

        gov.govSetTickBuffer(30);
        gov.govSetFees(_word(30_000, 5000, 1000));
        gov.govSetDynamicFee(1 | (uint256(20_000) << 8) | (uint256(1e15) << 40));
        gov.govSetMakerFees(_word(100_000, 50_000, 0));
        gov.govSetUtilizationFee(1 | (uint256(10_000) << 8) | (uint256(10_000) << 40));
        gov.govSetProtocolLoanFee(true, 500);
        gov.govSetProtocolLoanFee(false, 500);
        gov.govSetInterestRates(true, _rates(100_000, 8000, 100, 2000, 20_000));
        gov.govSetInterestRates(false, _rates(100_000, 8000, 100, 2000, 20_000));
        gov.govSetLendFactor(true, 20_000);
        gov.govSetLendFactor(false, 20_000);
        gov.govSetBorrowLimit(9000);
        gov.govSetLendBorrow(8000);
        gov.govSetLiquidationPenalty(2000);
        gov.govSetMaxBorrowPerTickAndRange(150_000 | (uint256(80_000) << 32));
        gov.govSetCorrectionDelay(12);
        gov.govSetTickRangeSize(12);
        gov.govSetSwapPriceTolerance(1 | (uint256(1000) << 8));
        gov.govSetRepegParams(1e12 | (uint256(1e15) << 64) | (uint256(600) << 128));
        gov.govSetPriceDecay(240);
        gov.govSetMinTokenAmount(true, 1e16);
        gov.govSetMinTokenAmount(false, 1e16);
        gov.govSetLentOrderFactor(1 | (uint256(50_000) << 8));
        gov.govSetFillTicks(2 | (uint256(16) << 16));
        gov.govSetCapacityModel(1);
        gov.govSetFeeCollector(1);
        gov.govForceRepeg();

        bytes4[] memory seeded = _seededGovernance();
        for (uint256 i; i < seeded.length; ++i) {
            if (_isAPauseOrARamp(seeded[i])) continue;
            assertGt(gov.govCommits(seeded[i]), 0, string.concat("a setter never committed: ", vm.toString(i)));
        }
        bytes4[] memory sided = _sidedGovernance();
        for (uint256 i; i < sided.length; ++i) {
            assertEq(gov.govCommits(sided[i]), 2, string.concat("a sided setter missed a side: ", vm.toString(i)));
        }
        assertEq(gov.govCommits(GovernanceActions.govForceRepeg.selector), 1, "the forced repeg was refused");
        assertEq(gov.govRefused(), 0, "a setter was refused");
        _assertEveryStatefulIdentity();

        _settledTour();
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_pause_underAPartialMask_accrualAndLiquidationRun_andTheUnpauseClearsIt() public {
        _tour();

        gov.govPauseEntries();
        gov.govPause(7);
        uint64 mask = _pairViews().getPausedMask();
        assertEq(mask & Constants.PAUSE_ENTRY, Constants.PAUSE_ENTRY, "every entry door is held paused");
        assertEq(mask & Constants.PAUSE_LIQUIDATION_GROUP, 0, "the liquidation doors are never held paused");
        gov.swapExactIn(true, 20_000e18);
        gov.openLoan(false, 100_001e18, 30);
        gov.mintLiquidity(50_000e18);
        assertEq(gov.loansOpened(), 2, "a loan opened through a paused door");
        assertEq(gov.lpMints(), 1, "a mint landed through a paused door");
        gov.warpAndAccrue(1 days);
        gov.liquidateSome(25);
        gov.repayLoan(0, type(uint256).max);
        assertEq(gov.loanRepays(), 1, "a repay was refused while only the entries are paused");
        gov.govSetBorrowLimit(8000);
        gov.warpAndAccrue(1 days);
        gov.liquidateSome(25);
        assertGt(gov.govActionsUnderAPause(), 0, "no setter ran under the pause");
        _assertEveryStatefulIdentity();

        gov.govUnpause();

        assertEq(_pairViews().getPausedMask(), 0, "the unpause left a bit set");
        _settledTour();
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_pauseEverythingBriefly_refusesTheLiquidation_andRestoresTheMaskHeldBefore() public {
        _tour();
        gov.govPause(7);
        uint64 held = _pairViews().getPausedMask();

        gov.govPauseEverythingBriefly(10);

        assertEq(gov.govFullPauses(), 1, "the full pause ran");
        assertEq(_pairViews().getPausedMask(), held, "the mask held before is back");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_ramp_midRamp_loansAccrueAreLiquidatedAndRepaid_andEveryIdentityHolds() public {
        _tour();
        gov.warpAndAccrue(1 days);

        gov.govRamp(_ramp(8_000_000, 2e16, 8 days));

        assertEq(gov.govCommits(GovernanceActions.govRamp.selector), 1, "the ramp was refused");
        gov.warpAndAccrue(1 days);
        (,,,,, uint64 futureTime) = _pairViews().getAGammaRampState();
        assertGt(futureTime, vm.getBlockTimestamp(), "the ramp is over");
        gov.swapExactIn(true, 40_000e18);
        gov.govCrashPastTheLowestLoan(false);
        gov.liquidateSome(25);
        gov.repayLoan(0, type(uint256).max);
        gov.govSetBorrowLimit(8000);
        assertGt(gov.govActionsMidRamp(), 0, "no setter ran mid-ramp");
        _assertEveryStatefulIdentity();

        gov.govStopRamp();

        assertEq(gov.govCommits(GovernanceActions.govStopRamp.selector), 1, "the stop was refused");
        _settledTour();
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_everyIdentityHoldsAcrossGovernance() public {
        _walk(41, 128, 16);
        assertGt(gov.govCommitted(), 0, "the walk committed no governance action");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_secondSeed_everyIdentityHoldsAcrossGovernance() public {
        _walk(42, 128, 16);
        assertGt(gov.govCommitted(), 0, "the walk committed no governance action");
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        gov = new GovernanceHandler(pair, token0, token1, factory, owner);
        handler_ = gov;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory base = super._handlerSelectors();
        bytes4[] memory seeded = _seededGovernance();
        bytes4[] memory sided = _sidedGovernance();
        bytes4[] memory plain = _plainGovernance();
        selectors_ = new bytes4[](2 * base.length + seeded.length + sided.length + plain.length + 2);
        uint256 n;
        for (uint256 i; i < base.length; ++i) {
            bytes4 action = _governed(base[i]);
            selectors_[n++] = action;
            selectors_[n++] = action;
        }
        for (uint256 i; i < seeded.length; ++i) {
            selectors_[n++] = seeded[i];
        }
        for (uint256 i; i < sided.length; ++i) {
            selectors_[n++] = sided[i];
        }
        for (uint256 i; i < plain.length; ++i) {
            selectors_[n++] = plain[i];
        }
        selectors_[n++] = GovernanceActions.govUnpause.selector;
        selectors_[n++] = GovernanceActions.govUnpause.selector;
    }

    function _governed(bytes4 action) internal pure returns (bytes4 governed_) {
        governed_ = action;
        if (action == UniPoolPairInvariantHandler.transferOrderToDelegate.selector) {
            governed_ = GovernanceActions.govTransferOrderToDelegate.selector;
        } else if (action == UniPoolPairInvariantHandler.transferOrderDelegated.selector) {
            governed_ = GovernanceActions.govTransferOrderDelegated.selector;
        } else if (action == UniPoolPairInvariantHandler.transferLiquidityPosition.selector) {
            governed_ = GovernanceActions.govTransferLiquidityPosition.selector;
        } else if (action == UniPoolPairInvariantHandler.crashPastTheLowestLoan.selector) {
            governed_ = GovernanceActions.govCrashPastTheLowestLoan.selector;
        } else if (action == UniPoolPairInvariantHandler.distributeFees.selector) {
            governed_ = GovernanceActions.govDistributeFees.selector;
        }
    }

    function _seededGovernance() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](23);
        selectors_[0] = GovernanceActions.govSetFees.selector;
        selectors_[1] = GovernanceActions.govSetDynamicFee.selector;
        selectors_[2] = GovernanceActions.govSetMakerFees.selector;
        selectors_[3] = GovernanceActions.govSetUtilizationFee.selector;
        selectors_[4] = GovernanceActions.govSetBorrowLimit.selector;
        selectors_[5] = GovernanceActions.govSetLendBorrow.selector;
        selectors_[6] = GovernanceActions.govSetLiquidationPenalty.selector;
        selectors_[7] = GovernanceActions.govSetMaxBorrowPerTickAndRange.selector;
        selectors_[8] = GovernanceActions.govSetTickBuffer.selector;
        selectors_[9] = GovernanceActions.govSetCorrectionDelay.selector;
        selectors_[10] = GovernanceActions.govSetTickRangeSize.selector;
        selectors_[11] = GovernanceActions.govSetSwapPriceTolerance.selector;
        selectors_[12] = GovernanceActions.govSetRepegParams.selector;
        selectors_[13] = GovernanceActions.govSetPriceDecay.selector;
        selectors_[14] = GovernanceActions.govSetLentOrderFactor.selector;
        selectors_[15] = GovernanceActions.govSetFillTicks.selector;
        selectors_[16] = GovernanceActions.govSetCapacityModel.selector;
        selectors_[17] = GovernanceActions.govSetFeeCollector.selector;
        selectors_[18] = GovernanceActions.govRamp.selector;
        selectors_[19] = GovernanceActions.govPause.selector;
        selectors_[20] = GovernanceActions.govPauseEverythingBriefly.selector;
        selectors_[21] = GovernanceActions.govPause.selector;
        selectors_[22] = GovernanceActions.govRamp.selector;
    }

    function _sidedGovernance() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](4);
        selectors_[0] = GovernanceActions.govSetProtocolLoanFee.selector;
        selectors_[1] = GovernanceActions.govSetInterestRates.selector;
        selectors_[2] = GovernanceActions.govSetLendFactor.selector;
        selectors_[3] = GovernanceActions.govSetMinTokenAmount.selector;
    }

    function _plainGovernance() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](8);
        selectors_[0] = GovernanceActions.govStopRamp.selector;
        selectors_[1] = GovernanceActions.govForceRepeg.selector;
        selectors_[2] = GovernanceActions.govUnpause.selector;
        selectors_[3] = GovernanceActions.govDistributeFees.selector;
        selectors_[4] = ImplementationSwapActions.swapPairImplementation.selector;
        selectors_[5] = ImplementationSwapActions.swapFactoryImplementation.selector;
        selectors_[6] = GovernanceActions.govPauseEntries.selector;
        selectors_[7] = GovernanceActions.govUnpause.selector;
    }

    function _isAPauseOrARamp(bytes4 action) internal pure returns (bool is_) {
        is_ = action == GovernanceActions.govRamp.selector || action == GovernanceActions.govPause.selector
            || action == GovernanceActions.govPauseEverythingBriefly.selector;
    }

    function _tour() internal {
        gov.swapExactIn(true, 30_000e18);
        gov.placeLimitOrder(true, false, 5, 10_000e18);
        gov.placeLimitOrder(false, true, 7, 10_000e18);
        gov.supplyLend(true, 50_000e18);
        gov.supplyLend(false, 50_000e18);
        gov.openLoan(false, 200_001e18, 40);
        gov.openLoan(true, 200_000e18, 40);
        gov.placeLiquidityPosition(0, 1, 10_000e18);
        gov.mintLiquidity(100_000e18);
        gov.warpAndAccrue(1 days);
        gov.swapExactIn(false, 60_000e18);
        assertEq(gov.loansOpened(), 2, "the tour opened a loan on either side");
        assertGt(gov.ordersPlaced(), 0, "the tour placed no order");
        assertEq(gov.lpMints(), 1, "the tour minted shares");
    }

    function _settledTour() internal {
        gov.warpAndAccrue(1 days);
        gov.swapExactIn(true, 25_000e18);
        gov.swapExactIn(false, 25_000e18);
        gov.placeLimitOrder(true, false, 11, 30_000e18);
        gov.supplyLend(true, 20_000e18);
        gov.repayLoan(0, type(uint256).max);
        gov.liquidateSome(25);
        gov.burnLiquidity(type(uint256).max / 5);
        gov.govDistributeFees();
    }

    function _word(uint256 low, uint256 middle, uint256 high) internal pure returns (uint256 word_) {
        word_ = low | (middle << 24) | (high << 48);
    }

    function _rates(uint256 fee, uint256 optimalPoint, uint256 base, uint256 optimal, uint256 add)
        internal
        pure
        returns (uint256 word_)
    {
        word_ = fee | (optimalPoint << 24) | (base << 48) | (optimal << 72) | (add << 96);
    }

    function _ramp(uint256 ann, uint256 gamma, uint256 duration) internal pure returns (uint256 word_) {
        word_ = ann | (gamma << 64) | (duration << 128);
    }
}
