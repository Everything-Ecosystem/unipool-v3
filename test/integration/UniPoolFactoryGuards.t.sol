// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import {
    IAccessControlDefaultAdminRules
} from "@openzeppelin-contracts-5/access/extensions/IAccessControlDefaultAdminRules.sol";
import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { InterestParams, PairCreationConfig, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { deployERC1967Proxy, deployUniPoolFactory } from "../utils/DeployArtifact.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { stdError } from "forge-std/Test.sol";

contract UniPoolFactoryGuardsTest is UniPoolPairFillFixture {
    struct RoleCall {
        string name;
        bytes data;
        bytes32 role;
    }

    address internal stranger = address(0x5712);

    address internal bot = address(0xB07);

    address internal ops = address(0x0B5);

    uint128 internal constant GENESIS = 1_000_000e18;

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _roles() internal view returns (bytes32[5] memory roles_) {
        roles_ = [
            factory.UPGRADER_ROLE(),
            factory.CONFIGURATOR_ROLE(),
            factory.PAIR_CREATOR_ROLE(),
            factory.PAUSER_ROLE(),
            factory.UNPAUSER_ROLE()
        ];
    }

    function _expectDenied(address who, bytes32 role) internal {
        vm.prank(who);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, who, role));
    }

    function _assertDenied(address who, RoleCall[] memory calls) internal {
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(who);
            (bool ok, bytes memory ret) = address(factory).call(calls[i].data);
            assertFalse(ok, calls[i].name);
            assertEq(
                ret,
                abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, who, calls[i].role),
                calls[i].name
            );
        }
    }

    function _operationalCalls() internal returns (RoleCall[] memory calls_) {
        IUniPoolPair[] memory pairs = _pairs();
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: pairs[0], isToken0: true });
        InterestParams memory rates;
        PairCreationConfig memory config;
        bytes32 configurator = factory.CONFIGURATOR_ROLE();
        address impl = address(deployUniPoolFactory());

        calls_ = new RoleCall[](30);
        calls_[0] = RoleCall({
            name: "upgradeToAndCall",
            data: abi.encodeCall(factory.upgradeToAndCall, (impl, "")),
            role: factory.UPGRADER_ROLE()
        });
        calls_[1] = RoleCall({
            name: "createPairWithConfig",
            data: abi.encodeCall(
                IUniPoolFactory.createPairWithConfig, (address(token0), address(token1), 10_000, 1, 1, lp, config)
            ),
            role: factory.PAIR_CREATOR_ROLE()
        });
        calls_[2] = RoleCall({
            name: "setCapacityModel",
            data: abi.encodeCall(IUniPoolFactory.setCapacityModel, (address(1), pairs)),
            role: configurator
        });
        calls_[3] = RoleCall({
            name: "setFeeCollector",
            data: abi.encodeCall(IUniPoolFactory.setFeeCollector, (address(1), pairs)),
            role: configurator
        });
        calls_[4] = RoleCall({
            name: "setFees",
            data: abi.encodeCall(IUniPoolFactory.setFees, (1, 1, 1, 0, 0, 0, 0, pairs)),
            role: configurator
        });
        calls_[5] = RoleCall({
            name: "setDynamicFee",
            data: abi.encodeCall(IUniPoolFactory.setDynamicFee, (1, 1, pairs)),
            role: configurator
        });
        calls_[6] = RoleCall({
            name: "setMakerFees", data: abi.encodeCall(IUniPoolFactory.setMakerFees, (1, 1, pairs)), role: configurator
        });
        calls_[7] = RoleCall({
            name: "setUtilizationFee",
            data: abi.encodeCall(IUniPoolFactory.setUtilizationFee, (1, 1, pairs)),
            role: configurator
        });
        calls_[8] = RoleCall({
            name: "setProtocolLoanFeePips",
            data: abi.encodeCall(IUniPoolFactory.setProtocolLoanFeePips, (1, tokens)),
            role: configurator
        });
        calls_[9] = RoleCall({
            name: "setInterestRates",
            data: abi.encodeCall(IUniPoolFactory.setInterestRates, (rates, tokens)),
            role: configurator
        });
        calls_[10] = RoleCall({
            name: "setLendFactor", data: abi.encodeCall(IUniPoolFactory.setLendFactor, (1, tokens)), role: configurator
        });
        calls_[11] = RoleCall({
            name: "setBorrowLimitBps",
            data: abi.encodeCall(IUniPoolFactory.setBorrowLimitBps, (1, pairs)),
            role: configurator
        });
        calls_[12] = RoleCall({
            name: "setLendBorrowBps",
            data: abi.encodeCall(IUniPoolFactory.setLendBorrowBps, (1, pairs)),
            role: configurator
        });
        calls_[13] = RoleCall({
            name: "setLiquidationPenaltyBps",
            data: abi.encodeCall(IUniPoolFactory.setLiquidationPenaltyBps, (1, pairs)),
            role: configurator
        });
        calls_[14] = RoleCall({
            name: "setMaxBorrowPerTickAndRange",
            data: abi.encodeCall(IUniPoolFactory.setMaxBorrowPerTickAndRange, (1, 1, pairs)),
            role: configurator
        });
        calls_[15] = RoleCall({
            name: "setTickBuffer", data: abi.encodeCall(IUniPoolFactory.setTickBuffer, (1, pairs)), role: configurator
        });
        calls_[16] = RoleCall({
            name: "setSwapPriceToleranceBps",
            data: abi.encodeCall(IUniPoolFactory.setSwapPriceToleranceBps, (1, pairs)),
            role: configurator
        });
        calls_[17] = RoleCall({
            name: "rampAGamma", data: abi.encodeCall(IUniPoolFactory.rampAGamma, (1, 1, 1, pairs)), role: configurator
        });
        calls_[18] = RoleCall({
            name: "stopRampAGamma", data: abi.encodeCall(IUniPoolFactory.stopRampAGamma, (pairs)), role: configurator
        });
        calls_[19] = RoleCall({
            name: "setRepegParams",
            data: abi.encodeCall(IUniPoolFactory.setRepegParams, (1, 1, 1, pairs)),
            role: configurator
        });
        calls_[20] = RoleCall({
            name: "setPriceDecay", data: abi.encodeCall(IUniPoolFactory.setPriceDecay, (1, pairs)), role: configurator
        });
        calls_[21] = RoleCall({
            name: "setMinTokenAmount",
            data: abi.encodeCall(IUniPoolFactory.setMinTokenAmount, (true, 1, pairs)),
            role: configurator
        });
        calls_[22] = RoleCall({
            name: "setLentOrderFactor",
            data: abi.encodeCall(IUniPoolFactory.setLentOrderFactor, (1, pairs)),
            role: configurator
        });
        calls_[23] = RoleCall({
            name: "setFillTicks", data: abi.encodeCall(IUniPoolFactory.setFillTicks, (1, 1, pairs)), role: configurator
        });
        calls_[24] = RoleCall({
            name: "pause",
            data: abi.encodeCall(IUniPoolFactory.pause, (PairConstants.PAUSE_ALL, pairs)),
            role: factory.PAUSER_ROLE()
        });
        calls_[25] = RoleCall({
            name: "unpause",
            data: abi.encodeCall(IUniPoolFactory.unpause, (PairConstants.PAUSE_ALL, pairs)),
            role: factory.UNPAUSER_ROLE()
        });
        calls_[26] = RoleCall({
            name: "skimSurplus",
            data: abi.encodeCall(IUniPoolFactory.skimSurplus, (pairs[0], true, lp, 1)),
            role: configurator
        });
        calls_[27] = RoleCall({
            name: "forceRepeg", data: abi.encodeCall(IUniPoolFactory.forceRepeg, (pairs)), role: configurator
        });
        calls_[28] = RoleCall({
            name: "setTickRangeSize",
            data: abi.encodeCall(IUniPoolFactory.setTickRangeSize, (1, pairs)),
            role: configurator
        });
        calls_[29] = RoleCall({
            name: "setCorrectionDelay",
            data: abi.encodeCall(IUniPoolFactory.setCorrectionDelay, (1)),
            role: configurator
        });
    }

    function _adminCalls() internal view returns (RoleCall[] memory calls_) {
        bytes32 admin = factory.DEFAULT_ADMIN_ROLE();
        bytes32 pauser = factory.PAUSER_ROLE();
        calls_ = new RoleCall[](6);
        calls_[0] =
            RoleCall({ name: "grantRole", data: abi.encodeCall(IAccessControl.grantRole, (pauser, bot)), role: admin });
        calls_[1] = RoleCall({
            name: "revokeRole", data: abi.encodeCall(IAccessControl.revokeRole, (pauser, bot)), role: admin
        });
        calls_[2] = RoleCall({
            name: "beginDefaultAdminTransfer",
            data: abi.encodeCall(IAccessControlDefaultAdminRules.beginDefaultAdminTransfer, (bot)),
            role: admin
        });
        calls_[3] = RoleCall({
            name: "cancelDefaultAdminTransfer",
            data: abi.encodeCall(IAccessControlDefaultAdminRules.cancelDefaultAdminTransfer, ()),
            role: admin
        });
        calls_[4] = RoleCall({
            name: "changeDefaultAdminDelay",
            data: abi.encodeCall(IAccessControlDefaultAdminRules.changeDefaultAdminDelay, (2 days)),
            role: admin
        });
        calls_[5] = RoleCall({
            name: "rollbackDefaultAdminDelay",
            data: abi.encodeCall(IAccessControlDefaultAdminRules.rollbackDefaultAdminDelay, ()),
            role: admin
        });
    }

    function _openSelectors() internal view returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](34);
        selectors_[0] = factory.initialize.selector;
        selectors_[1] = factory.renounceRole.selector;
        selectors_[2] = factory.acceptDefaultAdminTransfer.selector;
        selectors_[3] = factory.DEFAULT_ADMIN_ROLE.selector;
        selectors_[4] = factory.UPGRADER_ROLE.selector;
        selectors_[5] = factory.CONFIGURATOR_ROLE.selector;
        selectors_[6] = factory.PAIR_CREATOR_ROLE.selector;
        selectors_[7] = factory.PAUSER_ROLE.selector;
        selectors_[8] = factory.UNPAUSER_ROLE.selector;
        selectors_[9] = factory.UPGRADE_INTERFACE_VERSION.selector;
        selectors_[10] = factory.proxiableUUID.selector;
        selectors_[11] = factory.supportsInterface.selector;
        selectors_[12] = factory.owner.selector;
        selectors_[13] = factory.hasRole.selector;
        selectors_[14] = factory.getRoleAdmin.selector;
        selectors_[15] = factory.defaultAdmin.selector;
        selectors_[16] = factory.pendingDefaultAdmin.selector;
        selectors_[17] = factory.defaultAdminDelay.selector;
        selectors_[18] = factory.pendingDefaultAdminDelay.selector;
        selectors_[19] = factory.defaultAdminDelayIncreaseWait.selector;
        selectors_[20] = factory.getPairBeacon.selector;
        selectors_[21] = factory.getSupplyTokenBeacon.selector;
        selectors_[22] = factory.getLPTokenBeacon.selector;
        selectors_[23] = factory.getCapacityModel.selector;
        selectors_[24] = factory.getFeeCollector.selector;
        selectors_[25] = factory.isPair.selector;
        selectors_[26] = factory.getPairCount.selector;
        selectors_[27] = factory.getPairBySalt.selector;
        selectors_[28] = factory.getPairsOf.selector;
        selectors_[29] = factory.getPairAtIndex.selector;
        selectors_[30] = factory.getAllPairsLength.selector;
        selectors_[31] = factory.getPairTier.selector;
        selectors_[32] = factory.minTickBuffer.selector;
        selectors_[33] = factory.getCorrectionDelay.selector;
    }

    function _assertEveryOperationalFunctionDenies(address who) internal {
        _assertDenied(who, _operationalCalls());
    }

    function test_initialize_grantsTheAdminAndEveryRoleToTheBootstrapAdmin() public view {
        assertEq(factory.defaultAdmin(), owner);
        assertEq(factory.owner(), owner);
        assertEq(factory.defaultAdminDelay(), 1 days);
        bytes32[5] memory roles = _roles();
        for (uint256 i; i < roles.length; ++i) {
            assertTrue(factory.hasRole(roles[i], owner));
        }
        for (uint256 i; i < roles.length; ++i) {
            assertEq(factory.getRoleAdmin(roles[i]), factory.DEFAULT_ADMIN_ROLE());
        }
    }

    function test_factorySelectors_areEachClassifiedExactlyOnce() public {
        // the factory's ABI as this build compiled it, checked against a freshly deployed factory
        string[] memory signatures =
            BuildArtifact.signatures(type(UniPoolFactory).creationCode, address(new UniPoolFactory()).code);
        RoleCall[] memory operational = _operationalCalls();
        RoleCall[] memory admin = _adminCalls();
        bytes4[] memory open = _openSelectors();

        for (uint256 i; i < signatures.length; ++i) {
            bytes4 selector = bytes4(keccak256(bytes(signatures[i])));
            uint256 classes;
            for (uint256 j; j < operational.length; ++j) {
                if (bytes4(operational[j].data) == selector) ++classes;
            }
            for (uint256 j; j < admin.length; ++j) {
                if (bytes4(admin[j].data) == selector) ++classes;
            }
            for (uint256 j; j < open.length; ++j) {
                if (open[j] == selector) ++classes;
            }
            assertEq(classes, 1, signatures[i]);
        }
        assertEq(operational.length + admin.length + open.length, signatures.length);
    }

    function test_roleGatedFunctions_revertForAStranger() public {
        _assertEveryOperationalFunctionDenies(stranger);
        _assertDenied(stranger, _adminCalls());
    }

    function test_defaultAdmin_cannotCallOperationalFunctionsWithoutTheirRoles() public {
        bytes32[5] memory roles = _roles();
        for (uint256 i; i < roles.length; ++i) {
            factory.revokeRole(roles[i], owner);
        }
        assertEq(factory.defaultAdmin(), owner);
        _assertEveryOperationalFunctionDenies(owner);
    }

    function test_pauser_cannotUnpause() public {
        factory.grantRole(factory.PAUSER_ROLE(), bot);

        vm.prank(bot);
        factory.pause(PairConstants.PAUSE_SWAP, _pairs());
        assertEq(IUniPoolPair(address(pair)).getPausedMask(), PairConstants.PAUSE_SWAP);

        _expectDenied(bot, factory.UNPAUSER_ROLE());
        factory.unpause(PairConstants.PAUSE_SWAP, _pairs());
    }

    function test_unpauser_cannotPause() public {
        factory.grantRole(factory.UNPAUSER_ROLE(), ops);
        factory.pause(PairConstants.PAUSE_SWAP, _pairs());

        vm.prank(ops);
        factory.unpause(PairConstants.PAUSE_SWAP, _pairs());
        assertEq(IUniPoolPair(address(pair)).getPausedMask(), 0);

        _expectDenied(ops, factory.PAUSER_ROLE());
        factory.pause(PairConstants.PAUSE_SWAP, _pairs());
    }

    function test_grantRole_revertsForAnOperationalRoleHolder() public {
        bytes32 pauser = factory.PAUSER_ROLE();
        factory.grantRole(factory.UNPAUSER_ROLE(), ops);

        _expectDenied(ops, factory.DEFAULT_ADMIN_ROLE());
        factory.grantRole(pauser, bot);

        factory.grantRole(pauser, bot);
        _expectDenied(ops, factory.DEFAULT_ADMIN_ROLE());
        factory.revokeRole(pauser, bot);
        assertTrue(factory.hasRole(pauser, bot));
    }

    function test_upgradeToAndCall_succeedsForTheUpgrader() public {
        factory.grantRole(factory.UPGRADER_ROLE(), ops);
        factory.revokeRole(factory.UPGRADER_ROLE(), owner);
        address impl = address(deployUniPoolFactory());

        vm.prank(ops);
        factory.upgradeToAndCall(impl, "");

        assertEq(address(uint160(uint256(vm.load(address(factory), ERC1967Utils.IMPLEMENTATION_SLOT)))), impl);
        assertEq(factory.getPairAtIndex(0), address(pair));
        assertEq(factory.defaultAdmin(), owner);
    }

    function test_grantRole_revertsForTheDefaultAdminRole() public {
        bytes32 adminRole = factory.DEFAULT_ADMIN_ROLE();
        vm.expectRevert(IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminRules.selector);
        factory.grantRole(adminRole, stranger);
    }

    function test_defaultAdminTransfer_waitsForTheDelay() public {
        address newAdmin = address(0xAD);
        factory.beginDefaultAdminTransfer(newAdmin);
        (, uint48 schedule) = factory.pendingDefaultAdmin();

        vm.prank(newAdmin);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector, schedule
            )
        );
        factory.acceptDefaultAdminTransfer();

        vm.warp(uint256(schedule) + 1);
        vm.prank(newAdmin);
        factory.acceptDefaultAdminTransfer();

        assertEq(factory.defaultAdmin(), newAdmin);
        assertEq(factory.owner(), newAdmin);
        assertFalse(factory.hasRole(factory.DEFAULT_ADMIN_ROLE(), owner));
    }

    function test_initialize_revertsOnASecondCall() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        factory.initialize(
            stranger, address(1), address(1), address(1), address(1), address(1), DefaultPairConfig.CORRECTION_DELAY
        );
    }

    function test_initialize_revertsOnAZeroAdmin() public {
        address impl = address(deployUniPoolFactory());
        bytes memory init = abi.encodeCall(
            UniPoolFactory.initialize,
            (address(0), address(1), address(1), address(1), address(1), address(1), DefaultPairConfig.CORRECTION_DELAY)
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector, address(0)
            )
        );
        deployERC1967Proxy(impl, init);
    }

    function test_initialize_revertsOnAZeroCapacityModel() public {
        address impl = address(deployUniPoolFactory());
        bytes memory init = abi.encodeCall(
            UniPoolFactory.initialize,
            (owner, address(1), address(1), address(1), address(1), address(0), DefaultPairConfig.CORRECTION_DELAY)
        );
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        deployERC1967Proxy(impl, init);
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _noPairs() internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](0);
    }

    function _noSides() internal pure returns (PairToken[] memory sides_) {
        sides_ = new PairToken[](0);
    }

    function _side(bool isToken0) internal view returns (PairToken[] memory sides_) {
        sides_ = new PairToken[](1);
        sides_[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: isToken0 });
    }

    function _rampEnd() internal returns (uint64 futureTime_) {
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
        futureTime_ = uint64(vm.getBlockTimestamp() + MIN_RAMP_TIME);
    }

    function test_setFees_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setFees(3000, 1000, 500, 0, 0, 0, 0, _noPairs());

        factory.setFees(3000, 1000, 500, 0, 0, 0, 0, _pairs());
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) = _views().getFeesPips();
        assertEq(lpSwapFeePips, 3000);
        assertEq(protocolSwapFeePips, 1000);
        assertEq(burnFeePips, 500);
    }

    function test_setProtocolLoanFeePips_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setProtocolLoanFeePips(250, _noSides());

        factory.setProtocolLoanFeePips(250, _side(true));
        (uint24 protocolLoanFee0,) = _views().getProtocolLoanFeesPips();
        assertEq(protocolLoanFee0, 250);
    }

    function test_setInterestRates_revertsOnAnEmptyList() public {
        InterestParams memory params = InterestParams({
            protocolInterestFeePips: 200_000,
            optimalPointBps: 8000,
            interestRateBaseBps: 100,
            interestRateOptimalBps: 2000,
            interestRateAddBps: 30_000
        });
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setInterestRates(params, _noSides());

        factory.setInterestRates(params, _side(false));
        (, InterestParams memory paramsToken1) = _views().getInterestParams();
        assertEq(abi.encode(paramsToken1), abi.encode(params));
    }

    function test_setBorrowLimitBps_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setBorrowLimitBps(8000, _noPairs());

        factory.setBorrowLimitBps(8000, _pairs());
        assertEq(_views().getBorrowLimitBps(), 8000);
    }

    function test_setLendBorrowBps_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setLendBorrowBps(8000, _noPairs());

        factory.setLendBorrowBps(8000, _pairs());
        assertEq(_views().getLendBorrowBps(), 8000);
    }

    function test_setLiquidationPenaltyBps_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setLiquidationPenaltyBps(2000, _noPairs());

        factory.setLiquidationPenaltyBps(2000, _pairs());
        assertEq(_views().getLiquidationPenaltyBps(), 2000);
    }

    function test_setMaxBorrowPerTickAndRange_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setMaxBorrowPerTickAndRange(10_000, 5000, _noPairs());

        factory.setMaxBorrowPerTickAndRange(10_000, 5000, _pairs());
        (uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) = _views().getMaxBorrowPerTickAndRange();
        assertEq(maxBorrowPerTickBps, 10_000);
        assertEq(maxBorrowPerTickRangeBps, 5000);
    }

    function test_setSwapPriceToleranceBps_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setSwapPriceToleranceBps(500, _noPairs());

        factory.setSwapPriceToleranceBps(500, _pairs());
        assertEq(_views().getSwapPriceToleranceBps(), 500);
    }

    function test_rampAGamma_revertsOnAnEmptyList() public {
        (uint64 ann, uint64 gamma,,,,) = _views().getCurveParams();
        uint64 futureTime = _rampEnd();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.rampAGamma(ann, gamma, futureTime, _noPairs());

        factory.rampAGamma(ann, gamma, futureTime, _pairs());
        (,,,,, uint64 futureAGammaTime) = _views().getAGammaRampState();
        assertEq(futureAGammaTime, futureTime);
    }

    function test_stopRampAGamma_revertsOnAnEmptyList() public {
        (uint64 ann, uint64 gamma,,,,) = _views().getCurveParams();
        factory.rampAGamma(ann, gamma, _rampEnd(), _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.stopRampAGamma(_noPairs());

        factory.stopRampAGamma(_pairs());
        (,,,,, uint64 futureAGammaTime) = _views().getAGammaRampState();
        assertEq(futureAGammaTime, vm.getBlockTimestamp());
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

    function test_createPairWithConfig_revertsOnIdenticalTokens() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        token0.mint(owner, 2 * GENESIS);
        token1.mint(owner, 2 * GENESIS);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryIdenticalAddresses.selector);
        factory.createPairWithConfig(
            address(token0), address(token0), OnePercentGrid.TIER, GENESIS, GENESIS, lp, config
        );
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryIdenticalAddresses.selector);
        factory.createPairWithConfig(
            address(token1), address(token1), OnePercentGrid.TIER, GENESIS, GENESIS, lp, config
        );
    }

    function test_createPairWithConfig_revertsOnePastTheProtocolInterestFeeCapAndCreatesAtIt() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.interest.protocolInterestFeePips = FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS + 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);

        config.interest.protocolInterestFeePips = FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS;
        (InterestParams memory paramsToken0, InterestParams memory paramsToken1) = _create(config).getInterestParams();
        assertEq(paramsToken0.protocolInterestFeePips, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS);
        assertEq(paramsToken1.protocolInterestFeePips, FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS);
    }

    function test_createPairWithConfig_revertsOnePastTheBorrowPerTickCapAndCreatesAtIt() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.maxBorrowPerTickBps = FactoryConstants.MAX_BORROW_PER_TICK_BPS + 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);

        config.borrowRisk.maxBorrowPerTickBps = FactoryConstants.MAX_BORROW_PER_TICK_BPS;
        (uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) = _create(config).getMaxBorrowPerTickAndRange();
        assertEq(maxBorrowPerTickBps, FactoryConstants.MAX_BORROW_PER_TICK_BPS);
        assertEq(maxBorrowPerTickRangeBps, config.borrowRisk.maxBorrowPerTickRangeBps);
    }

    function test_createPairWithConfig_revertsOnePastTheBorrowPerTickRangeCapAndCreatesAtIt() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.maxBorrowPerTickRangeBps = FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS + 1;
        _expectCreateRevert(config, IUniPoolFactory.UniPoolExceedMax.selector);

        config.borrowRisk.maxBorrowPerTickRangeBps = FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS;
        (uint32 maxBorrowPerTickBps, uint32 maxBorrowPerTickRangeBps) = _create(config).getMaxBorrowPerTickAndRange();
        assertEq(maxBorrowPerTickBps, config.borrowRisk.maxBorrowPerTickBps);
        assertEq(maxBorrowPerTickRangeBps, FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS);
    }

    function test_createPairWithConfig_revertsOnePastTheLentMakerShareCapAndCreatesAtIt() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.makerFeeLentPips = uint24(PIPS) + 1;
        _expectCreateRevert(config, IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax.selector);

        config.fees.makerFeeLentPips = uint24(PIPS);
        (uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) = _create(config).getMakerFeesPips();
        assertEq(makerFeeLentPips, PIPS);
        assertEq(makerFeeNonLentPips, config.fees.makerFeeNonLentPips);
    }

    function test_createPairWithConfig_revertsOnePastTheNonLentMakerShareCapAndCreatesAtIt() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.makerFeeNonLentPips = uint24(PIPS) + 1;
        _expectCreateRevert(config, IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax.selector);

        config.fees.makerFeeNonLentPips = uint24(PIPS);
        (uint24 makerFeeLentPips, uint24 makerFeeNonLentPips) = _create(config).getMakerFeesPips();
        assertEq(makerFeeLentPips, config.fees.makerFeeLentPips);
        assertEq(makerFeeNonLentPips, PIPS);
    }

    function test_getPairAtIndex_pastTheLastPairRevertsIndexOutOfBounds() public {
        uint256 length = factory.getAllPairsLength();
        assertEq(factory.getPairAtIndex(length - 1), address(pair), "the last index reads the last pair");

        vm.expectRevert(stdError.indexOOBError);
        factory.getPairAtIndex(length);
    }
}
