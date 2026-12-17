// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Ownable } from "@openzeppelin-contracts-5/access/Ownable.sol";
import { IERC5267 } from "@openzeppelin-contracts-5/interfaces/IERC5267.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { Delegation, InitPairParams, LoanId, LoanInfo, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    UniPoolPairViewsNextGeneration,
    deployUniPoolPairViewsNextGeneration
} from "../harness/UniPoolPairViewsNextGeneration.t.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { deployUniPoolPair } from "../utils/DeployArtifact.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { GenericCalldata } from "./UniPoolPairBatchSettledPreambleAbi.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairBeaconSwitchTest is UniPoolPairFillFixture {
    uint256 internal constant PROFILES = 4;
    uint256 internal constant CALL_GAS = 30_000_000;
    uint128 internal constant LOAN = 5000e18;

    address internal stranger = address(0x57A6);

    IUniPoolPair internal first;
    IUniPoolPair internal second;
    UpgradeableBeacon internal beacon;
    UniPoolPair internal next;
    LoanId internal loanId;

    function setUp() public override {
        super.setUp();
        first = IUniPoolPair(address(pair));
        beacon = UpgradeableBeacon(factory.getPairBeacon());
        token0.mint(owner, 200_000e18);
        token1.mint(owner, 100_000e18);
        (second,) = createOpenPair(factory, address(token0), address(token1), _tier(), 200_000e18, 100_000e18, lp);
        next = deployUniPoolPair(address(deployUniPoolPairViewsNextGeneration()));

        (loanId,) = _openToken1Loan(borrower, LOAN, 6);
        _swapToken0Out(20_000e18);
        _crashToken0In(30_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
    }

    function _switch() internal {
        beacon.upgradeTo(address(next));
    }

    function _initParams() internal view returns (InitPairParams memory params_) {
        params_ = InitPairParams({
            token0: IERC20(address(token0)),
            token1: IERC20(address(token1)),
            factory: IUniPoolFactory(address(factory)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: defaultPairCreationConfig(),
            tier: OnePercentGrid.TIER
        });
    }

    function _readings(address target, string[] memory signatures)
        internal
        view
        returns (bytes32[] memory readings_, uint256 answered_)
    {
        readings_ = new bytes32[](signatures.length);
        for (uint256 i; i < signatures.length; ++i) {
            for (uint256 profile; profile < PROFILES; ++profile) {
                (bool ok, bytes memory ret) = target.staticcall{ gas: CALL_GAS }(
                    GenericCalldata.encode(signatures[i], profile, target, stranger)
                );
                readings_[i] = keccak256(abi.encode(readings_[i], ok, ret));
                if (ok) ++answered_;
            }
        }
    }

    function _ownViews(IUniPoolPair target) internal view returns (bytes memory encoded_) {
        Delegation memory delegation;
        delegation.executor = stranger;
        delegation.nonce = 7;
        delegation.deadline = uint40(vm.getBlockTimestamp() + 1 days);
        (, bytes memory domain) = address(target).staticcall(abi.encodeCall(IERC5267.eip712Domain, ()));
        encoded_ = abi.encode(
            target.DOMAIN_SEPARATOR(),
            domain,
            target.hashDelegation(stranger, delegation),
            target.maxFlashLoan(address(token0)),
            target.maxFlashLoan(address(token1)),
            target.flashFee(address(token0), 1e18)
        );
    }

    function _generationOf(address target) internal view returns (bool ok_, uint256 generation_) {
        bytes memory ret;
        (ok_, ret) = target.staticcall(abi.encodeCall(UniPoolPairViewsNextGeneration.generation, ()));
        if (ok_) generation_ = abi.decode(ret, (uint256));
    }

    function test_beaconSwitch_everyViewOfAPopulatedPairReadsTheSameThroughTheNewSatellite() public {
        string[] memory signatures =
            BuildArtifact.signatures(type(UniPoolPairViews).creationCode, address(new UniPoolPairViews()).code);
        (bytes32[] memory before, uint256 answeredBefore) = _readings(address(first), signatures);
        (bytes32[] memory secondBefore,) = _readings(address(second), signatures);
        assertGt(answeredBefore, signatures.length, "the views answered before the switch");

        _switch();

        (bytes32[] memory afterwards, uint256 answeredAfter) = _readings(address(first), signatures);
        (bytes32[] memory secondAfter,) = _readings(address(second), signatures);
        for (uint256 i; i < signatures.length; ++i) {
            assertEq(afterwards[i], before[i], signatures[i]);
            assertEq(secondAfter[i], secondBefore[i], string.concat("on the second pair: ", signatures[i]));
        }
        assertEq(answeredAfter, answeredBefore, "the same calls answer");
    }

    function test_beaconSwitch_writesNoPairStorageAndKeepsTheSigningDomain() public {
        bytes memory firstBefore = _ownViews(first);
        bytes memory secondBefore = _ownViews(second);
        assertTrue(first.DOMAIN_SEPARATOR() != second.DOMAIN_SEPARATOR(), "each pair signs under its own domain");

        vm.record();
        _switch();
        (, bytes32[] memory firstWrites) = vm.accesses(address(first));
        (, bytes32[] memory secondWrites) = vm.accesses(address(second));
        (, bytes32[] memory beaconWrites) = vm.accesses(address(beacon));

        assertEq(firstWrites.length, 0, "the switch wrote the first pair's storage");
        assertEq(secondWrites.length, 0, "the switch wrote the second pair's storage");
        assertEq(beaconWrites.length, 1, "the switch is one write on the beacon");
        assertEq(beacon.implementation(), address(next), "the beacon names the new implementation");
        assertEq(_ownViews(first), firstBefore, "the first pair's domain, digest and flash views");
        assertEq(_ownViews(second), secondBefore, "the second pair's domain, digest and flash views");
    }

    function test_beaconSwitch_leavesEveryPairAndTheNewImplementationInitialized() public {
        _switch();
        InitPairParams memory params = _initParams();
        params.factory = IUniPoolFactory(stranger);

        address[3] memory callers = [address(factory), owner, stranger];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(Initializable.InvalidInitialization.selector);
            first.initialize(params);
            vm.expectRevert(Initializable.InvalidInitialization.selector);
            second.initialize(params);
            vm.expectRevert(Initializable.InvalidInitialization.selector);
            next.initialize(params);
            vm.stopPrank();
        }

        assertEq(address(first.getFactory()), address(factory), "the first pair's factory");
        assertEq(address(second.getFactory()), address(factory), "the second pair's factory");
    }

    function test_beaconSwitch_servesANewSatelliteFunctionToEveryPairOfTheBeaconAtOnce() public {
        (bool firstOk,) = _generationOf(address(first));
        (bool secondOk,) = _generationOf(address(second));
        assertFalse(firstOk, "the first pair answered before the switch");
        assertFalse(secondOk, "the second pair answered before the switch");

        _switch();

        uint256 generation;
        (firstOk, generation) = _generationOf(address(first));
        assertTrue(firstOk, "the first pair reads through the new satellite");
        assertEq(generation, 2, "the first pair's answer");
        (secondOk, generation) = _generationOf(address(second));
        assertTrue(secondOk, "the second pair reads through the new satellite");
        assertEq(generation, 2, "the second pair's answer");

        token0.mint(owner, 200_000e18);
        token1.mint(owner, 100_000e18);
        (IUniPoolPair third,) =
            createOpenPair(factory, address(token0), address(token1), _tier(), 200_000e18, 100_000e18, lp);
        (bool thirdOk,) = _generationOf(address(third));
        assertTrue(thirdOk, "a pair created after the switch reads through it too");
    }

    function test_beaconSwitch_aLoanOpenedBeforeIsRepaidAndASwapSettlesAfter() public {
        LoanInfo memory loan = first.getLoan(loanId);
        uint256 debtBefore = first.getTotalBorrowed1();
        assertEq(loan.amount, LOAN, "the loan as opened");

        _switch();

        assertEq(abi.encode(first.getLoan(loanId)), abi.encode(loan), "the loan reads the same");
        token1.mint(borrower, LOAN);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (bool repaid, uint256 remaining) = first.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(repaid, "the loan is repaid");
        assertEq(remaining, 0, "nothing is left of it");
        assertLt(first.getTotalBorrowed1(), debtBefore, "the debt left the side");

        (uint256 reserve0Before,) = first.getReserves();
        token1.mint(taker, 1000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        (uint256 reserve0After,) = first.getReserves();
        assertLt(reserve0After, reserve0Before, "the swap paid token0 out of the carried reserves");
    }

    function test_beaconSwitch_revertsForAnyoneButTheBeaconOwner() public {
        address[3] memory callers = [stranger, address(factory), lp];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, callers[i]));
            beacon.upgradeTo(address(next));
        }
        assertTrue(beacon.implementation() != address(next), "the implementation moved");

        vm.expectRevert(abi.encodeWithSelector(UpgradeableBeacon.BeaconInvalidImplementation.selector, stranger));
        beacon.upgradeTo(stranger);
    }
}
