// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    LiquidationCommittedData,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams,
    TickData,
    TickId
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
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
import { LiquidationEventsHarness, deployLiquidationEventsHarness } from "./UniPoolPairLiquidationEvents.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for LiquidationEventsHarness;

contract UniPoolPairTickShareSnapshotEventsTest is Test {
    struct TickSnapshot {
        bool isToken0;
        uint256 loans;
        uint128 amount;
        uint128 collateral;
        uint128 lentCollateral;
        uint128 collateralShares;
        uint256 scaledDebt;
    }

    struct SeizedTick {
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
    uint256 internal constant WORD = 32;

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
        token0.mint(borrower, 1_000_000e18);
        token1.mint(borrower, 1_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_tickDataUpdated_carriesTheTickShareAggregate_onBorrowAndLend() public {
        vm.recordLogs();
        (LoanId loanId, LoanInfo memory loan) = _open(800e18, 2, false);
        TickSnapshot memory afterBorrow = _lastTickSnapshot(vm.getRecordedLogs());
        assertEq(afterBorrow.lentCollateral, 0, "a borrow admits pure custody: nothing lent");
        assertEq(afterBorrow.collateralShares, 0, "a borrow mints no shares: the tick aggregate is zero");
        assertEq(afterBorrow.scaledDebt, loan.scaledDebt, "the entry-basis scaled debt still closes the snapshot");

        vm.recordLogs();
        vm.prank(borrower);
        pair.lendCollateral(loanId);
        TickSnapshot memory afterLend = _lastTickSnapshot(vm.getRecordedLogs());
        LoanInfo memory lent = IUniPoolPair(address(pair)).getLoan(loanId);
        assertGt(lent.collateralShares, 0, "the lend booked the loan's owned shares (fixture sanity)");
        assertEq(afterLend.lentCollateral, lent.collateral, "the tick's lent subset after the toggle");
        assertEq(afterLend.collateralShares, lent.collateralShares, "the tick's share aggregate: the only lent loan");
        assertEq(afterLend.collateralShares, _tickShares(lent), "the snapshot equals the tick the toggle wrote");
    }

    function test_tickDataUpdated_carriesTheTickShareAggregate_onPartialRepay() public {
        (LoanId loanId, LoanInfo memory loan) = _open(800e18, 2, true);
        assertGt(loan.collateralShares, 0, "the lent loan owns shares (fixture sanity)");

        vm.recordLogs();
        vm.prank(borrower);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: 300e18,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        TickSnapshot memory snap = _lastTickSnapshot(vm.getRecordedLogs());
        LoanInfo memory remaining = IUniPoolPair(address(pair)).getLoan(loanId);
        assertLt(remaining.collateralShares, loan.collateralShares, "the repaid slice released shares (sanity)");
        assertGt(remaining.collateralShares, 0, "a partial repay keeps the loan lent (sanity)");
        assertEq(snap.lentCollateral, remaining.collateral, "the tick's lent subset follows the remainder");
        assertEq(snap.collateralShares, remaining.collateralShares, "the tick's share aggregate follows the remainder");
        assertEq(snap.collateralShares, _tickShares(remaining), "the snapshot equals the tick the repay wrote");
    }

    function test_tickDataUpdated_carriesTheTickShareAggregate_onUnlend() public {
        (LoanId loanId, LoanInfo memory loan) = _open(800e18, 2, true);
        assertEq(_tickShares(loan), loan.collateralShares, "the lent loan is the tick's whole aggregate (sanity)");

        vm.recordLogs();
        vm.prank(borrower);
        pair.unlendCollateral(loanId);
        TickSnapshot memory snap = _lastTickSnapshot(vm.getRecordedLogs());
        assertEq(snap.lentCollateral, 0, "the tick's lent subset is released");
        assertEq(snap.collateralShares, 0, "the tick's share aggregate is released with it");
        assertEq(snap.collateralShares, _tickShares(loan), "the snapshot equals the tick the toggle wrote");
    }

    function test_liquidatedTick_carriesEachSeizedTicksShareAggregate() public {
        (, LoanInfo memory loanA) = _open(800e18, 2, true);
        (, LoanInfo memory loanB) = _open(100e18, 4, true);
        assertTrue(loanA.tick != loanB.tick, "distinct ticks (fixture sanity)");
        TickData memory tdA = _tick(loanA);
        TickData memory tdB = _tick(loanB);
        assertGt(tdA.collateralShares, 0, "tick A holds lent shares (fixture sanity)");
        assertGt(tdB.collateralShares, 0, "tick B holds lent shares (fixture sanity)");

        pair.forceInterestMultiplier(true, 2 * RAY);
        vm.recordLogs();
        pair.liquidate(10);

        Vm.Log[] memory seized = _findLogs(vm.getRecordedLogs(), IUniPoolPairCore.LiquidatedTick.selector);
        assertEq(seized.length, 2, "one LiquidatedTick per seized tick");
        for (uint256 i; i < seized.length; ++i) {
            TickData memory td = seized[i].topics[1] == _tickIdTopic(loanA) ? tdA : tdB;
            assertEq(seized[i].data.length, 8 * WORD, "LiquidatedTick carries the seized TickData: eight data words");
            SeizedTick memory e = abi.decode(seized[i].data, (SeizedTick));
            assertTrue(e.isToken0, "the borrowed side");
            assertEq(e.loans, td.loans, "the positions closed in the tick");
            assertEq(e.principal, td.amount, "the tick's written-off principal");
            assertEq(e.collateralSeized, td.collateral, "the seized collateral");
            assertEq(e.lentCollateralSeized, td.lentCollateral, "the seized lent subset");
            assertEq(e.collateralSharesSeized, td.collateralShares, "the seized share aggregate of that tick");
            assertEq(e.scaledDebtRemoved, td.scaledDebt, "the entry-basis scaled debt still follows");
            assertEq(e.protocolFeeWriteOff, 0, "no fee accrued in the fixture, the last word is the write-off");
        }
    }

    function test_liquidationCommitted_carriesTheSharesReHomedIntoTheCollateralReserve() public {
        (, LoanInfo memory loanA) = _open(800e18, 2, true);
        (, LoanInfo memory loanB) = _open(100e18, 4, true);
        TickData memory tdA = _tick(loanA);
        TickData memory tdB = _tick(loanB);
        uint128 collatReserveSharesBefore = pair.ledger1().reserveShares;

        pair.forceInterestMultiplier(true, 2 * RAY);
        vm.recordLogs();
        pair.liquidate(10);

        Vm.Log[] memory commits = _findLogs(vm.getRecordedLogs(), IUniPoolPairCore.LiquidationCommitted.selector);
        assertEq(commits.length, 1, "one commit for the one moved side");
        assertEq(commits[0].data.length, 15 * WORD, "LiquidationCommitted carries the seized shares: 15 data words");
        (LiquidationCommittedData memory d, uint128 sharesSeized) =
            abi.decode(commits[0].data, (LiquidationCommittedData, uint128));
        assertEq(d.ticksLiquidated, 2, "both ticks in the pass (sanity)");
        assertEq(d.lentCollateralSeized, tdA.lentCollateral + tdB.lentCollateral, "the pass's lent subset");
        assertEq(sharesSeized, tdA.collateralShares + tdB.collateralShares, "the pass's seized share sum");
        assertEq(
            sharesSeized,
            pair.ledger1().reserveShares - collatReserveSharesBefore,
            "exactly the shares re-homed into the collateral side's reserveShares"
        );
        assertEq(d.collatReserveSharesAfter, pair.ledger1().reserveShares, "the post-commit snapshot still closes it");
    }

    function _open(uint128 amount, int16 extraTicks, bool lent)
        internal
        returns (LoanId loanId_, LoanInfo memory loan_)
    {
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
        if (lent) {
            vm.prank(borrower);
            pair.lendCollateral(loanId_);
        }
        loan_ = IUniPoolPair(address(pair)).getLoan(loanId_);
    }

    function _tick(LoanInfo memory loan) internal view returns (TickData memory td_) {
        td_ = IUniPoolPair(address(pair)).getTickData0(loan.tick, loan.tickVersion);
    }

    function _tickShares(LoanInfo memory loan) internal view returns (uint128 shares_) {
        shares_ = _tick(loan).collateralShares;
    }

    function _tickIdTopic(LoanInfo memory loan) internal pure returns (bytes32 topic_) {
        topic_ = bytes32(TickId.unwrap(Ticks._calcTickId(loan.tick, loan.tickVersion)));
    }

    function _lastTickSnapshot(Vm.Log[] memory logs) internal view returns (TickSnapshot memory snap_) {
        Vm.Log[] memory snapshots = _findLogs(logs, IUniPoolPairCore.TickDataUpdated.selector);
        assertGt(snapshots.length, 0, "a tick snapshot was emitted");
        Vm.Log memory last = snapshots[snapshots.length - 1];
        assertEq(last.data.length, 7 * WORD, "TickDataUpdated carries every TickData field: seven data words");
        snap_ = abi.decode(last.data, (TickSnapshot));
    }

    function _findLogs(Vm.Log[] memory logs, bytes32 selector) internal view returns (Vm.Log[] memory found_) {
        uint256 n;
        found_ = new Vm.Log[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) {
                found_[n++] = logs[i];
            }
        }
        assembly {
            mstore(found_, n)
        }
    }
}
