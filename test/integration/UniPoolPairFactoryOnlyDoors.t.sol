// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { InterestParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { UniPoolRouterFixture } from "./UniPoolRouter/utils/RouterFixture.sol";

contract UniPoolPairFactoryOnlyDoorsTest is UniPoolRouterFixture {
    address internal stranger = address(0x5712);
    address internal newFeeCollector = address(0xC011EC7);

    IUniPoolPair internal views;
    address[] internal outsiders;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        (address supplyToken0, address supplyToken1) = views.getSupplyTokens();
        outsiders = [stranger, lp, owner, address(router), supplyToken0, supplyToken1, views.getLPToken()];
    }

    function _expectUnauthorized(address caller) internal {
        vm.prank(caller);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
    }

    function _factoryOnlyDoors() internal pure returns (bytes4[] memory doors_) {
        doors_ = new bytes4[](29);
        doors_[0] = IUniPoolPairCore.announceParams.selector;
        doors_[1] = IUniPoolPairCore.setSupplyTokens.selector;
        doors_[2] = IUniPoolPairCore.setLPToken.selector;
        doors_[3] = IUniPoolPairCore.forceRepeg.selector;
        doors_[4] = IUniPoolPairCore.setCapacityModel.selector;
        doors_[5] = IUniPoolPairCore.setFeeCollector.selector;
        doors_[6] = IUniPoolPairCore.setFees.selector;
        doors_[7] = IUniPoolPairCore.setDynamicFee.selector;
        doors_[8] = IUniPoolPairCore.setMakerFees.selector;
        doors_[9] = IUniPoolPairCore.setUtilizationFee.selector;
        doors_[10] = IUniPoolPairCore.setProtocolLoanFeePips.selector;
        doors_[11] = IUniPoolPairCore.skimSurplus.selector;
        doors_[12] = IUniPoolPairCore.setInterestRates.selector;
        doors_[13] = IUniPoolPairCore.setLendFactor.selector;
        doors_[14] = IUniPoolPairCore.setBorrowLimitBps.selector;
        doors_[15] = IUniPoolPairCore.setLendBorrowBps.selector;
        doors_[16] = IUniPoolPairCore.setLiquidationPenaltyBps.selector;
        doors_[17] = IUniPoolPairCore.setMaxBorrowPerTickAndRange.selector;
        doors_[18] = IUniPoolPairCore.setTickBuffer.selector;
        doors_[19] = IUniPoolPairCore.setTickRangeSize.selector;
        doors_[20] = IUniPoolPairCore.setSwapPriceToleranceBps.selector;
        doors_[21] = IUniPoolPairCore.rampAGamma.selector;
        doors_[22] = IUniPoolPairCore.stopRampAGamma.selector;
        doors_[23] = IUniPoolPairCore.setRepegParams.selector;
        doors_[24] = IUniPoolPairCore.setPriceDecay.selector;
        doors_[25] = IUniPoolPairCore.setMinTokenAmount.selector;
        doors_[26] = IUniPoolPairCore.setLentOrderFactor.selector;
        doors_[27] = IUniPoolPairCore.setFillTicks.selector;
        doors_[28] = IUniPoolPairCore.setPaused.selector;
    }

    function _isListed(bytes4[] memory doors, bytes4 selector) internal pure returns (bool listed_) {
        for (uint256 i; i < doors.length; ++i) {
            if (doors[i] == selector) return true;
        }
    }

    function _refusesAStrangerAndAdmitsTheFactory(bytes4 selector) internal returns (bool gated_) {
        bytes memory data = abi.encodePacked(selector, new bytes(32 * 128));
        bytes32 unauthorized = keccak256(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairUnauthorized.selector));
        uint256 snapshot = vm.snapshotState();
        vm.prank(stranger);
        (bool ok, bytes memory ret) = address(pair).call(data);
        bool refused = !ok && keccak256(ret) == unauthorized;
        vm.prank(address(factory));
        (ok, ret) = address(pair).call(data);
        gated_ = refused && (ok || keccak256(ret) != unauthorized);
        vm.revertToState(snapshot);
    }

    function test_announceParams_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.announceParams();
        }
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.FeeCollectorUpdated(feeCollector);
        vm.prank(address(factory));
        pair.announceParams();
    }

    function test_setFeeCollector_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setFeeCollector(newFeeCollector);
        }
        vm.prank(address(factory));
        pair.setFeeCollector(newFeeCollector);
        assertEq(views.getFeeCollector(), newFeeCollector);
    }

    function test_setDynamicFee_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setDynamicFee(100_000, 1e15);
        }
        vm.prank(address(factory));
        pair.setDynamicFee(100_000, 1e15);
        (uint24 lpSwapOutFeePips, uint64 swapFeeGamma) = views.getDynamicFeeParams();
        assertEq(lpSwapOutFeePips, 100_000);
        assertEq(swapFeeGamma, 1e15);
    }

    function test_setUtilizationFee_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setUtilizationFee(1000, 12_000);
        }
        vm.prank(address(factory));
        pair.setUtilizationFee(1000, 12_000);
        (uint24 utilizationFeeMaxPips, uint16 utilizationKinkBps) = views.getUtilizationFee();
        assertEq(utilizationFeeMaxPips, 1000);
        assertEq(utilizationKinkBps, 12_000);
    }

    function test_setProtocolLoanFeePips_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setProtocolLoanFeePips(250, true);
        }
        vm.prank(address(factory));
        pair.setProtocolLoanFeePips(250, true);
        (uint24 protocolLoanFee0,) = views.getProtocolLoanFeesPips();
        assertEq(protocolLoanFee0, 250);
    }

    function test_setInterestRates_revertsUnauthorizedForAnyCallerButTheFactory() public {
        InterestParams memory params = InterestParams({
            protocolInterestFeePips: 200_000,
            optimalPointBps: 8000,
            interestRateBaseBps: 100,
            interestRateOptimalBps: 2000,
            interestRateAddBps: 30_000
        });
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setInterestRates(params, false);
        }
        vm.prank(address(factory));
        pair.setInterestRates(params, false);
        (, InterestParams memory paramsToken1) = views.getInterestParams();
        assertEq(abi.encode(paramsToken1), abi.encode(params));
    }

    function test_setBorrowLimitBps_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setBorrowLimitBps(8000);
        }
        vm.prank(address(factory));
        pair.setBorrowLimitBps(8000);
        assertEq(views.getBorrowLimitBps(), 8000);
    }

    function test_setLendBorrowBps_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setLendBorrowBps(8000);
        }
        vm.prank(address(factory));
        pair.setLendBorrowBps(8000);
        assertEq(views.getLendBorrowBps(), 8000);
    }

    function test_setLiquidationPenaltyBps_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setLiquidationPenaltyBps(2000);
        }
        vm.prank(address(factory));
        pair.setLiquidationPenaltyBps(2000);
        assertEq(views.getLiquidationPenaltyBps(), 2000);
    }

    function test_setMaxBorrowPerTickAndRange_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setMaxBorrowPerTickAndRange(10_000, 5000);
        }
        vm.prank(address(factory));
        pair.setMaxBorrowPerTickAndRange(10_000, 5000);
        (uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) = views.getMaxBorrowPerTickAndRange();
        assertEq(maxBorrowPerTickBps, 10_000);
        assertEq(maxBorrowPerTickRangeBps, 5000);
    }

    function test_setTickBuffer_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setTickBuffer(20);
        }
        vm.prank(address(factory));
        pair.setTickBuffer(20);
        assertEq(views.getTickBuffer(), 20);
    }

    function test_setSwapPriceToleranceBps_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setSwapPriceToleranceBps(500);
        }
        vm.prank(address(factory));
        pair.setSwapPriceToleranceBps(500);
        assertEq(views.getSwapPriceToleranceBps(), 500);
    }

    function test_setLentOrderFactor_revertsUnauthorizedForAnyCallerButTheFactory() public {
        for (uint256 i; i < outsiders.length; ++i) {
            _expectUnauthorized(outsiders[i]);
            pair.setLentOrderFactor(20_000);
        }
        vm.prank(address(factory));
        pair.setLentOrderFactor(20_000);
        assertEq(views.getLentOrderFactor(), 20_000);
    }

    function test_factoryOnlyDoors_areTheSelectorsThatRefuseAStrangerAndAdmitTheFactory() public {
        string[] memory signatures = BuildArtifact.signatures(
            type(UniPoolPair).creationCode, address(new UniPoolPair(address(new UniPoolPairViews()))).code
        );
        bytes4[] memory doors = _factoryOnlyDoors();
        string memory misclassified;
        uint256 gatedCount;
        for (uint256 i; i < signatures.length; ++i) {
            bytes4 selector = bytes4(keccak256(bytes(signatures[i])));
            bool gated = _refusesAStrangerAndAdmitsTheFactory(selector);
            if (gated) ++gatedCount;
            if (gated != _isListed(doors, selector)) misclassified = string.concat(misclassified, signatures[i], " ");
        }
        assertEq(misclassified, "");
        assertEq(gatedCount, doors.length);
    }
}
