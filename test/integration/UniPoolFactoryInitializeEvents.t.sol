// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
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
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

contract UniPoolFactoryInitializeEventsTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);

    UpgradeableBeacon internal beacon;
    address internal capacityModel;

    function setUp() public {
        beacon = deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
        capacityModel = address(deployUniPoolCapacityModelCurve());
    }

    function test_initialize_emitsCapacityModelUpdatedForTheGenesisModel() public {
        (UniPoolFactory factory, Vm.Log[] memory logs) = _deployAndRecord(DefaultPairConfig.CORRECTION_DELAY);

        assertEq(factory.getCapacityModel(), capacityModel, "capacity model stored");
        (uint256 count, address announced) =
            _single(address(factory), logs, IUniPoolFactory.CapacityModelUpdated.selector);
        assertEq(count, 1, "one CapacityModelUpdated from initialize");
        assertEq(announced, capacityModel, "announces the genesis model");
    }

    function test_initialize_emitsFeeCollectorUpdatedForTheGenesisCollector() public {
        (UniPoolFactory factory, Vm.Log[] memory logs) = _deployAndRecord(DefaultPairConfig.CORRECTION_DELAY);

        assertEq(factory.getFeeCollector(), feeCollector, "fee collector stored");
        (uint256 count, address announced) =
            _single(address(factory), logs, IUniPoolFactory.FeeCollectorUpdated.selector);
        assertEq(count, 1, "one FeeCollectorUpdated from initialize");
        assertEq(announced, feeCollector, "announces the genesis collector");
    }

    function test_initialize_storesAndEmitsTheChainsCorrectionDelay() public {
        (UniPoolFactory factory, Vm.Log[] memory logs) = _deployAndRecord(1);

        assertEq(factory.getCorrectionDelay(), 1, "correction delay stored");
        uint256 count;
        uint64 announced;
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter == address(factory)
                    && logs[i].topics[0] == IUniPoolFactory.CorrectionDelayUpdated.selector
            ) {
                count++;
                announced = abi.decode(logs[i].data, (uint64));
            }
        }
        assertEq(count, 1, "one CorrectionDelayUpdated from initialize");
        assertEq(announced, 1, "announces the chain's delay");
    }

    function test_initialize_revertsOnACorrectionDelayOutOfBounds() public {
        UniPoolFactory impl = deployUniPoolFactory();
        bytes memory belowFloor = _initializeCall(FactoryConstants.MIN_CORRECTION_DELAY - 1);
        bytes memory pastCeiling = _initializeCall(FactoryConstants.MAX_PRICE_DECAY + 1);

        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidCorrectionDelay.selector);
        deployERC1967Proxy(address(impl), belowFloor);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidCorrectionDelay.selector);
        deployERC1967Proxy(address(impl), pastCeiling);
    }

    function _deployAndRecord(uint64 correctionDelay)
        internal
        returns (UniPoolFactory factory_, Vm.Log[] memory logs_)
    {
        UniPoolFactory impl = deployUniPoolFactory();
        vm.recordLogs();
        factory_ = UniPoolFactory(address(deployERC1967Proxy(address(impl), _initializeCall(correctionDelay))));
        logs_ = vm.getRecordedLogs();
    }

    function _initializeCall(uint64 correctionDelay) internal returns (bytes memory call_) {
        call_ = abi.encodeCall(
            UniPoolFactory.initialize,
            (
                owner,
                address(beacon),
                feeCollector,
                deploySupplyTokenBeacon(owner),
                deployLPTokenBeacon(owner),
                capacityModel,
                correctionDelay
            )
        );
    }

    function _single(address emitter, Vm.Log[] memory logs, bytes32 topic0)
        internal
        pure
        returns (uint256 count_, address indexedArg_)
    {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic0) {
                count_++;
                indexedArg_ = address(uint160(uint256(logs[i].topics[1])));
            }
        }
    }
}
