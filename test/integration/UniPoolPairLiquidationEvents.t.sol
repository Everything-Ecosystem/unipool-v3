// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    LiquidationCommittedData,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    TickData,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { LiquidationEventsHarness, deployLiquidationEventsHarness } from "../harness/LiquidationEventsHarness.t.sol";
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
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for LiquidationEventsHarness;

contract UniPoolPairLiquidationEventsTest is Test {
    struct TickEvt {
        bool isToken0;
        uint256 loans;
        uint128 principal;
        uint128 collateralSeized;
        uint128 lentCollateralSeized;
        uint128 collateralSharesSeized;
        uint256 scaledDebtRemoved;
        uint128 protocolFeeWriteOff;
    }

    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    LiquidationEventsHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        LiquidationEventsHarness impl = deployLiquidationEventsHarness();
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
        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 100_000e18, 100_000e18, lp);
        pair = LiquidationEventsHarness(address(p));
    }

    function _open(uint128 amount, int16 extraTicks, bool lent)
        internal
        returns (LoanId loanId_, LoanInfo memory loan_)
    {
        token1.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + extraTicks;
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(bp);
        // `borrow` admits pure custody; the lend opt-in is the separate owner-only call
        if (lent) {
            vm.prank(borrower);
            pair.lendCollateral(loanId_);
        }
        loan_ = IUniPoolPair(address(pair)).getLoan(loanId_);
    }

    function _openT1(uint128 amount, int16 extraTicks, bool lent)
        internal
        returns (LoanId loanId_, LoanInfo memory loan_)
    {
        token0.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r0 * WAD) / r1,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            );
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + extraTicks;
        BorrowParams memory bp = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(bp);
        // `borrow` admits pure custody; the lend opt-in is the separate owner-only call
        if (lent) {
            vm.prank(borrower);
            pair.lendCollateral(loanId_);
        }
        loan_ = IUniPoolPair(address(pair)).getLoan(loanId_);
    }

    function _findLogs(Vm.Log[] memory logs, bytes32 selector) internal view returns (Vm.Log[] memory found) {
        uint256 n;
        found = new Vm.Log[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) {
                found[n++] = logs[i];
            }
        }
        assembly {
            mstore(found, n)
        }
    }

    function test_getIsLoanActive_liquidationFlipsToFalseRecordPersists() public {
        (LoanId loanId,) = _open(800e18, 2, false);
        assertTrue(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "live loan is active");
        assertFalse(IUniPoolPair(address(pair)).getIsLoanActive(LoanId.wrap(999_999)), "unknown id inactive");

        pair.forceInterestMultiplier(true, 2 * RAY);
        pair.liquidate(10);

        assertFalse(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "liquidated loan inactive");
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, borrower, "record persists after liquidation");
    }

    function test_liquidate_emitsLiquidatedTickWithFullTickSnapshot() public {
        (, LoanInfo memory loan) = _open(800e18, 2, false);
        TickData memory td = IUniPoolPair(address(pair)).getTickData0(loan.tick, loan.tickVersion);
        uint128 feeBefore = pair.ledger0().protocolFeesAccumulated;

        pair.forceInterestMultiplier(true, 2 * RAY);
        vm.recordLogs();
        pair.liquidate(10);

        Vm.Log[] memory liqs = _findLogs(vm.getRecordedLogs(), IUniPoolPairCore.LiquidatedTick.selector);
        assertEq(liqs.length, 1, "one LiquidatedTick for the one closed tick");
        assertEq(
            liqs[0].topics[1],
            bytes32(TickId.unwrap(Ticks._calcTickId(loan.tick, loan.tickVersion))),
            "tickId topic packs the PRE-bump version"
        );
        TickEvt memory e = abi.decode(liqs[0].data, (TickEvt));
        assertTrue(e.isToken0, "borrowed side");
        assertEq(e.loans, td.loans, "positions closed");
        assertEq(e.principal, td.amount, "written-off principal");
        assertEq(e.collateralSeized, td.collateral, "seized collateral");
        assertEq(e.lentCollateralSeized, 0, "nothing lent in the tick");
        assertEq(e.scaledDebtRemoved, td.scaledDebt, "entry-basis scaled debt");
        assertEq(
            e.protocolFeeWriteOff, feeBefore - pair.ledger0().protocolFeesAccumulated, "actual protocolFee decrement"
        );
    }

    function test_liquidate_emitsLiquidationCommittedMatchingLedger() public {
        (, LoanInfo memory loan) = _open(800e18, 2, false);
        TickData memory td = IUniPoolPair(address(pair)).getTickData0(loan.tick, loan.tickVersion);
        uint128 rsBefore = pair.ledger0().reserveShares;

        pair.forceInterestMultiplier(true, 2 * RAY);
        vm.recordLogs();
        pair.liquidate(10);

        Vm.Log[] memory commits = _findLogs(vm.getRecordedLogs(), IUniPoolPairCore.LiquidationCommitted.selector);
        assertEq(commits.length, 1, "one commit for the one moved side");
        LiquidationCommittedData memory d = abi.decode(commits[0].data, (LiquidationCommittedData));
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertTrue(d.isToken0, "borrowed side");
        assertEq(d.ticksLiquidated, 1, "one tick this pass");
        assertEq(d.positionsLiquidated, 1, "one position this pass");
        assertEq(d.principalWrittenOff, td.amount, "pass principal");
        assertEq(d.collateralSeized, td.collateral, "pass seizure");
        assertEq(d.lentCollateralSeized, 0, "non-lent fixture");
        assertEq(d.reserveSharesAbsorbed, rsBefore - l0.reserveShares, "junior write-down equals the ledger delta");
        assertEq(d.reserveSharesAfter, l0.reserveShares, "borrowed-side reserveShares snapshot");
        assertEq(d.totalSupplySharesAfter, l0.totalSupplyShares, "borrowed-side totalSupplyShares snapshot");
        assertEq(d.collatReserveSharesAfter, l1.reserveShares, "collateral-side reserveShares snapshot");
        assertEq(d.collatTotalSupplySharesAfter, l1.totalSupplyShares, "collateral-side totalSupplyShares snapshot");
        assertEq(d.collateralBalanceAfter, l1.collateralBalance, "collateral-side escrow snapshot");
        assertEq(d.lentCollatTotalAfter, l1.lentCollatTotal, "collateral-side occupancy snapshot");
        assertEq(d.frontLossWrittenOff, 0, "no front outstanding");
    }

    function test_liquidate_lentCollateralSeizureSplit() public {
        (, LoanInfo memory loan) = _open(800e18, 2, true);
        TickData memory td = IUniPoolPair(address(pair)).getTickData0(loan.tick, loan.tickVersion);
        assertEq(td.lentCollateral, td.collateral, "whole tick collateral is lent (fixture sanity)");

        pair.forceInterestMultiplier(true, 2 * RAY);
        vm.recordLogs();
        pair.liquidate(10);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory liqs = _findLogs(logs, IUniPoolPairCore.LiquidatedTick.selector);
        assertEq(liqs.length, 1, "one LiquidatedTick");
        TickEvt memory e = abi.decode(liqs[0].data, (TickEvt));
        assertEq(e.collateralSeized, td.collateral, "seized collateral");
        assertEq(e.lentCollateralSeized, td.lentCollateral, "lent subset reported");

        Vm.Log[] memory commits = _findLogs(logs, IUniPoolPairCore.LiquidationCommitted.selector);
        assertEq(commits.length, 1, "one commit");
        LiquidationCommittedData memory d = abi.decode(commits[0].data, (LiquidationCommittedData));
        assertEq(d.lentCollateralSeized, td.lentCollateral, "pass lent subset");
        assertEq(d.lentCollatTotalAfter, 0, "occupancy released by the seize");
        assertEq(d.lentCollatTotalAfter, pair.ledger1().lentCollatTotal, "occupancy snapshot matches ledger");
    }

    function test_liquidate_onePassAggregatesTicksInOneCommit() public {
        (, LoanInfo memory loanA) = _open(800e18, 2, false);
        (, LoanInfo memory loanB) = _open(100e18, 4, false);
        assertTrue(loanA.tick != loanB.tick, "distinct ticks (fixture sanity)");
        TickData memory tdA = IUniPoolPair(address(pair)).getTickData0(loanA.tick, loanA.tickVersion);
        TickData memory tdB = IUniPoolPair(address(pair)).getTickData0(loanB.tick, loanB.tickVersion);

        pair.forceInterestMultiplier(true, 2 * RAY);
        vm.recordLogs();
        pair.liquidate(10);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_findLogs(logs, IUniPoolPairCore.LiquidatedTick.selector).length, 2, "one LiquidatedTick per tick");
        Vm.Log[] memory commits = _findLogs(logs, IUniPoolPairCore.LiquidationCommitted.selector);
        assertEq(commits.length, 1, "ONE commit aggregates the whole pass");
        LiquidationCommittedData memory d = abi.decode(commits[0].data, (LiquidationCommittedData));
        assertEq(d.ticksLiquidated, 2, "both ticks in the pass");
        assertEq(d.positionsLiquidated, 2, "both positions in the pass");
        assertEq(d.principalWrittenOff, tdA.amount + tdB.amount, "summed principal");
        assertEq(d.collateralSeized, tdA.collateral + tdB.collateral, "summed seizure");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_writesOffFrontLossAndAccruedFees() public {
        (LoanId lentLoanId,) = _openT1(500e18, 60, true);
        _open(800e18, 7, false);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        vm.prank(borrower);
        pair.unlendCollateral(lentLoanId);

        uint128 frontedBefore = pair.ledger0().frontedYield;
        uint128 feeBefore = pair.ledger0().protocolFeesAccumulated;
        assertGt(frontedBefore, 0, "front admitted (fixture sanity)");
        assertGt(feeBefore, 0, "interest cut accrued (fixture sanity)");

        pair.forceInterestMultiplier(true, IUniPoolPair(address(pair)).getInterestMultiplier0() * 4);
        vm.recordLogs();
        LiquidationResult memory result = pair.liquidate(10);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log[] memory liqs = _findLogs(logs, IUniPoolPairCore.LiquidatedTick.selector);
        assertEq(liqs.length, 1, "one LiquidatedTick");
        TickEvt memory e = abi.decode(liqs[0].data, (TickEvt));
        assertGt(e.protocolFeeWriteOff, 0, "the accrued fee pot actually decremented");
        assertEq(
            e.protocolFeeWriteOff, feeBefore - pair.ledger0().protocolFeesAccumulated, "actual protocolFee decrement"
        );

        Vm.Log[] memory commits = _findLogs(logs, IUniPoolPairCore.LiquidationCommitted.selector);
        assertEq(commits.length, 1, "one commit");
        assertEq(uint256(commits[0].topics[1]), 1, "isToken0 topic");
        LiquidationCommittedData memory d = abi.decode(commits[0].data, (LiquidationCommittedData));
        assertEq(d.frontLossWrittenOff, frontedBefore, "full unwind writes off the whole front");
        assertEq(result.reserve0, pair.ledger0().pricingReserve, "returned reserve must match committed reserve");
        assertEq(pair.ledger0().frontedYield, 0, "no phantom front carried");
        assertEq(pair.ledger0().totalBorrowed, 0, "the borrowed side fully unwound (fixture sanity)");

        Vm.Log[] memory unwinds = _findLogs(logs, IUniPoolPairCore.FrontingUnwound.selector);
        assertEq(unwinds.length, 1, "one FrontingUnwound");
        (bool isToken0, uint128 unwound, uint128 frontedAfter, bool isLoss) =
            abi.decode(unwinds[0].data, (bool, uint128, uint128, bool));
        assertTrue(isToken0, "borrowed side ledger");
        assertEq(unwound, frontedBefore, "mirrors frontLossWrittenOff");
        assertEq(frontedAfter, 0, "ledger zeroed");
        assertTrue(isLoss, "a reserve-impairing write-off");
    }

    function test_liquidate_bothSidesOnePassCommitPerSideLastWins() public {
        _open(800e18, 2, false);
        _openT1(700e18, 2, false);

        pair.forceInterestMultiplier(true, 2 * RAY);
        pair.forceInterestMultiplier(false, 2 * RAY);
        vm.recordLogs();
        pair.liquidate(10);

        Vm.Log[] memory commits = _findLogs(vm.getRecordedLogs(), IUniPoolPairCore.LiquidationCommitted.selector);
        assertEq(commits.length, 2, "one commit per moved side");
        assertEq(uint256(commits[0].topics[1]), 1, "token0 side committed first");
        assertEq(uint256(commits[1].topics[1]), 0, "token1 side committed second");
        LiquidationCommittedData memory d2 = abi.decode(commits[1].data, (LiquidationCommittedData));
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertEq(d2.reserveSharesAfter, l1.reserveShares, "final token1 borrowed-side snapshot");
        assertEq(d2.totalSupplySharesAfter, l1.totalSupplyShares, "final token1 supply-shares snapshot");
        assertEq(d2.collatReserveSharesAfter, l0.reserveShares, "last commit's token0 snapshot is final (Rule A)");
        assertEq(d2.collatTotalSupplySharesAfter, l0.totalSupplyShares, "final token0 supply-shares snapshot");
        assertEq(d2.collateralBalanceAfter, l0.collateralBalance, "final token0 escrow snapshot");
        assertEq(d2.lentCollatTotalAfter, l0.lentCollatTotal, "final token0 occupancy snapshot");
    }

    function test_liquidate_boundedPassesEmitOneCommitEach() public {
        _open(800e18, 2, false);
        _open(100e18, 4, false);

        pair.forceInterestMultiplier(true, 2 * RAY);
        vm.recordLogs();
        pair.liquidate(1);
        Vm.Log[] memory firstPass = vm.getRecordedLogs();
        vm.recordLogs();
        pair.liquidate(1);
        Vm.Log[] memory secondPass = vm.getRecordedLogs();

        Vm.Log[] memory firstCommits = _findLogs(firstPass, IUniPoolPairCore.LiquidationCommitted.selector);
        Vm.Log[] memory secondCommits = _findLogs(secondPass, IUniPoolPairCore.LiquidationCommitted.selector);
        assertEq(firstCommits.length, 1, "first bounded pass commits once");
        assertEq(secondCommits.length, 1, "second bounded pass commits once");
        LiquidationCommittedData memory d1 = abi.decode(firstCommits[0].data, (LiquidationCommittedData));
        LiquidationCommittedData memory d2 = abi.decode(secondCommits[0].data, (LiquidationCommittedData));
        assertEq(d1.ticksLiquidated, 1, "first pass closed one tick");
        assertEq(d2.ticksLiquidated, 1, "second pass closed one tick");
        assertEq(pair.ledger0().totalBorrowed, 0, "both loans gone after the two passes");
    }
}
