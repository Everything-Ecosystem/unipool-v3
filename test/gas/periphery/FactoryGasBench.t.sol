// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { PairCreationConfig } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { MockERC20Flex } from "../../utils/MockERC20Flex.sol";
import { GasBenchFixture } from "../fixtures/GasBenchFixture.sol";

contract FactoryGasBenchTest is GasBenchFixture {
    function _create(uint8 decimals0, uint8 decimals1, uint128 genesis0, uint128 genesis1) internal {
        uint24 tier = _pairTypeTier();
        PairCreationConfig memory config = _pairTypeConfigOn(tier);
        MockERC20Flex a = new MockERC20Flex("Bench A", "BA", decimals0);
        MockERC20Flex b = new MockERC20Flex("Bench B", "BB", decimals1);
        a.mint(owner, genesis0);
        b.mint(owner, genesis1);
        a.approve(address(factory), type(uint256).max);
        b.approve(address(factory), type(uint256).max);
        (uint256 used, bytes memory ret) = _measureCall(
            address(factory),
            abi.encodeCall(
                UniPoolFactory.createPairWithConfig, (address(a), address(b), tier, genesis0, genesis1, lp, config)
            )
        );
        (IUniPoolPair created,) = abi.decode(ret, (IUniPoolPair, uint256));
        assertTrue(factory.isPair(address(created)), "FACTORY-01: the factory registered the pair");
        assertGt(lpOf(address(created)).balanceOf(lp), 0, "FACTORY-01: the genesis LP is minted");
        _record("FACTORY-01", string.concat(vm.toString(decimals0), "/", vm.toString(decimals1)), used);
    }

    function test_gas_createPairWithConfig_mixedDecimals_empty() public {
        _onReferenceOnly();
        _enterState(State.Empty);
        _create(18, 18, 2_000_000e18 + 1, 1_000_000e18 + 3);
        _create(18, 6, 1000e18 + 7, 2_400_000e6 + 3);
        _create(8, 6, 50e8 + 11, 5_000_000e6 + 13);
    }

    function _ageForARamp() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
    }

    function _startRamp() internal returns (uint256 gas_, uint64 futureAnn_, uint64 futureTime_) {
        uint64 gamma;
        (futureAnn_, gamma) = _rampTarget();
        futureTime_ = uint64(vm.getBlockTimestamp() + 60 days);
        (gas_,) = _measureCall(
            address(factory), abi.encodeCall(UniPoolFactory.rampAGamma, (futureAnn_, gamma, futureTime_, _pairs()))
        );
    }

    function test_gas_rampAGamma_oneDayAfterCreation_empty() public {
        _ageForARamp();
        stateName = "empty+1d";
        (uint64 ann,,,,,) = pair.getCurveParams();
        (uint256 used, uint64 futureAnn, uint64 futureTime) = _startRamp();
        (,, uint64 rampAnn,,, uint64 rampTime) = pair.getAGammaRampState();
        assertEq(rampAnn, futureAnn, "FACTORY-02: the ramp targets the new A");
        assertEq(rampTime, futureTime, "FACTORY-02: the ramp ends at its future time");
        _record("FACTORY-02", "rampAGamma over 60 d", used);
        _recordFact("FACTORY-02", "rampAGamma over 60 d", "target A in per mille of A", uint256(futureAnn) * 1000 / ann);
    }

    function test_gas_stopRampAGamma_midRamp_empty() public {
        _ageForARamp();
        _startRamp();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        stateName = "empty+1d, ramp +1d";
        (uint256 used,) = _measureCall(address(factory), abi.encodeCall(UniPoolFactory.stopRampAGamma, (_pairs())));
        (,,,,, uint64 rampTime) = pair.getAGammaRampState();
        assertEq(rampTime, vm.getBlockTimestamp(), "FACTORY-02: the ramp stopped");
        _record("FACTORY-02", "stopRampAGamma, 1 d into a 60 d ramp", used);
    }

    function _forceRepeg(bool expected, string memory variant) internal {
        bytes memory data = abi.encodeCall(UniPoolFactory.forceRepeg, (_pairs()));
        vm.recordLogs();
        (uint256 used, bytes memory ret) = _measureCall(address(factory), data);
        bool[] memory committed = abi.decode(ret, (bool[]));
        assertEq(committed[0], expected, "FACTORY-02: forceRepeg commits as expected");
        assertEq(_hasLog(IUniPoolPairCore.RepegForced.selector), expected, "FACTORY-02: the forced repeg is logged");
        _record("FACTORY-02", variant, used);
    }

    function test_gas_forceRepeg_commitsOrNot_empty() public {
        _enterState(State.Empty);
        uint256 root = vm.snapshotState();
        _forceRepeg(false, "forceRepeg, at peg (no candidate)");
        vm.revertToState(root);
        _swap(taker, true, _amountMovingPrice(true, 200_000e18, 25));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        stateName = "empty+swap+1h";
        _forceRepeg(true, "forceRepeg, oracle drifted (commits)");
    }
}
