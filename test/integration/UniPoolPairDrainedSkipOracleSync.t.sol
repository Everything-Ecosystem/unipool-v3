// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, InterestParams, LiquidationResult, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairDrainHarness, deployUniPoolPairDrainHarness } from "./UniPoolPairOutOfRatioTerminal.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairDrainHarness;

/// @dev Pins the oracle group's dirty bit to what {UniPoolPairRepeg.refreshCheckpoint} actually wrote. The
/// drained-domain skip's only persistent write is the checkpoint's unsolved flag, which no event carries, so the
/// liquidation commit must publish its reserves and NOT an {IUniPoolPairCore.OracleSync} snapshot of a group it left
/// unchanged.
contract UniPoolPairDrainedSkipOracleSyncTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairDrainHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairDrainHarness impl = deployUniPoolPairDrainHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairDrainHarness(address(p));
    }

    function _openToken0Loan() internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice((r1 * 1e18) / r0, IUniPoolPair(address(pair)).getInterestMultiplier0(), 1e27, true)
        + IUniPoolPair(address(pair)).getTickBuffer() + 3;
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 1e21, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _seasonUntilLiquidatable() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 80_000,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            tokens
        );
        vm.warp(vm.getBlockTimestamp() + 30 days);
    }

    function _emitted(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) return true;
        }
    }

    /// @custom:scenario A liquidation whose commit leaves the curve out of the solver's domain: the checkpoint
    /// keeps its stale baseline, so the reserves are published and the oracle group is not.
    function test_drainedSkip_publishesReservesButNoOracleSync() public {
        _openToken0Loan();
        pair.drainPricingReserve(true);

        vm.recordLogs();
        LiquidationResult memory res = pair.liquidate();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertGt(res.liquidatedTicks0, 0, "the walk settled a tick, so the checkpoint refresh ran");
        assertTrue(_emitted(logs, IUniPoolPairCore.ReserveSync.selector), "the commit publishes its reserves");
        assertFalse(
            _emitted(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector), "the drained skip writes no checkpoint"
        );
        assertFalse(_emitted(logs, IUniPoolPairCore.OracleSync.selector), "so the oracle group stays clean");
    }

    /// @custom:scenario The priceable twin: the checkpoint refresh writes, so the same commit publishes both groups.
    function test_pricedLiquidation_publishesBothGroups() public {
        _openToken0Loan();
        _seasonUntilLiquidatable();

        vm.recordLogs();
        LiquidationResult memory res = pair.liquidate();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertGt(res.liquidatedTicks0, 0, "the walk settled a tick");
        assertTrue(_emitted(logs, IUniPoolPairCore.ReserveSync.selector), "the commit publishes its reserves");
        assertTrue(_emitted(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector), "the checkpoint refresh wrote");
        assertTrue(_emitted(logs, IUniPoolPairCore.OracleSync.selector), "so the oracle group is published");
    }
}
