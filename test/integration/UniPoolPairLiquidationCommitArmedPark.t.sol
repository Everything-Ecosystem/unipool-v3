// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanParams,
    PairCreationConfig,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import {
    UniPoolPairCommitArmedHarness,
    deployUniPoolPairCommitArmedHarness
} from "../harness/UniPoolPairCommitArmedHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairCommitArmedHarness;

contract UniPoolPairLiquidationCommitArmedParkTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BUDGET = UniPoolPairConstants.PREAMBLE_LIQUIDATION_ITER;
    uint128 internal constant DUST_LOAN = 2e15;
    uint128 internal constant LIFT_LOAN = 1000e18;
    uint128 internal constant BIG_LOAN = 9000e18;
    uint128 internal constant ARMED_LOAN = 550e18;
    uint256 internal constant ARMED_LOANS = 3;
    int16 internal constant LIFT_START = 65;
    int24 internal constant BIG_TICK = 133;
    int24 internal constant ARMED_TICK = 140;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal lp2 = address(0x11F2);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairCommitArmedHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairCommitArmedHarness impl = deployUniPoolPairCommitArmedHarness();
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
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = 7000;
        config.borrowRisk.tickBuffer = 4;
        config.borrowRisk.maxBorrowPerTickBps = 2 * DefaultPairConfig.MAX_BORROW_PER_TICK_BPS;
        config.borrowRisk.maxBorrowPerTickRangeBps = 2 * DefaultPairConfig.MAX_BORROW_PER_TICK_RANGE_BPS;
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp, config
        );
        pair = UniPoolPairCommitArmedHarness(address(p));

        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: p, isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );

        token1.mint(borrower, 10_000_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
        token0.mint(taker, 10_000_000e18);
        vm.prank(taker);
        token0.approve(address(pair), type(uint256).max);
        token0.mint(lp2, 10_000e18);
        token1.mint(lp2, 10_000e18);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _view() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    function _loans0() internal view returns (uint256 loans0_) {
        (loans0_,) = LiveLoans.count(_view());
    }

    function _borrowToken0(uint128 amount, int24 liqTick) internal {
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        pair.borrowTracked(bp);
    }

    function _tryDumpToken0In(uint128 amountIn) internal returns (bool ok_) {
        vm.prank(taker);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
    }

    function _firstBorrowableTick() internal returns (int24 base_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        base_ = _view()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _view().getInterestMultiplier0(), _view().previewYieldAccumulator(true), true
            ) + _view().getTickBuffer();
    }

    function _probeLoansLeft() internal returns (uint256 left_) {
        uint256 snap = vm.snapshotState();
        pair.liquidate(4 * BUDGET);
        left_ = _loans0();
        vm.revertToState(snap);
    }

    function _dumpToTheSpreadLimit() internal {
        uint128 lo;
        uint128 hi = 600_000e18;
        for (uint256 i; i < 48; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _tryDumpToken0In(mid);
            vm.revertToState(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        assertTrue(_tryDumpToken0In(lo), "the largest dump the spread guard admits");
    }

    function _armTheTopTickBehindTheBudget() internal {
        int24 base = _firstBorrowableTick();
        for (int16 i = 1; i <= int16(int256(BUDGET)); ++i) {
            _borrowToken0(DUST_LOAN, base + i);
        }
        for (int16 i; i < int16(int256(BUDGET - 1)); ++i) {
            _borrowToken0(LIFT_LOAN, base + LIFT_START + i);
        }
        _borrowToken0(BIG_LOAN, base + BIG_TICK);
        for (uint256 i; i < ARMED_LOANS; ++i) {
            _borrowToken0(ARMED_LOAN, base + ARMED_TICK);
        }
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        assertEq(_probeLoansLeft(), 0, "every seeded tick is due at the band cap");

        _dumpToTheSpreadLimit();
        assertEq(_loans0(), BUDGET + ARMED_LOANS, "the dump's preamble settled the dust ladder only");
        uint256 snap = vm.snapshotState();
        pair.liquidate(4 * BUDGET);
        assertEq(_loans0(), 1 + ARMED_LOANS, "the pushed threshold reaches the lift ladder only");
        pair.liquidate(4 * BUDGET);
        assertEq(_loans0(), ARMED_LOANS, "the lift ladder's commit arms the big tick only");
        pair.liquidate(4 * BUDGET);
        assertEq(_loans0(), 0, "the big tick's commit arms the top tick");
        vm.revertToState(snap);
    }

    function _mintAmounts() internal view returns (uint128 amount0_, uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = _view().previewMintBasis();
        amount0_ = 2000e18;
        amount1_ = uint128((uint256(amount0_) * basis1) / basis0);
    }

    function test_liquidateUntilStable_parksTheSideItsLastCommitArmed() public {
        _armTheTopTickBehindTheBudget();

        LiquidationResult memory res = pair.stabilizeWithResult();

        assertEq(res.liquidatedTicks0, BUDGET);
        assertEq(_loans0(), ARMED_LOANS);
        assertTrue(res.parked0);
        assertFalse(res.parked1);
    }

    function test_liquidate_parksTheSideItsCommitArmed() public {
        _armTheTopTickBehindTheBudget();

        LiquidationResult memory res = pair.liquidate(4 * BUDGET);

        assertEq(res.liquidatedTicks0, BUDGET - 1);
        assertEq(_loans0(), 1 + ARMED_LOANS);
        assertTrue(res.parked0);
        assertFalse(res.parked1);
    }

    function test_liquidate_untilBothUnparkedDrainsTheLadderItsCommitsArm() public {
        _armTheTopTickBehindTheBudget();

        uint256 calls;
        LiquidationResult memory res;
        do {
            res = pair.liquidate(4 * BUDGET);
            ++calls;
        } while ((res.parked0 || res.parked1) && calls < 10);

        assertEq(calls, 3);
        assertEq(_loans0(), 0);
    }

    function test_previewPreamble_mirrorsTheParkOfATickTheLastCommitArmed() public {
        _armTheTopTickBehindTheBudget();
        LiquidationResult memory preview = pair.previewPreambleResult();

        LiquidationResult memory executed = pair.stabilizeWithResult();

        assertTrue(preview.parked0);
        (executed.debtBefore0, executed.debtBefore1) = (0, 0);
        assertEq(abi.encode(preview), abi.encode(executed));
    }

    function test_mint_revertsWhileTheLastCommitLeavesATickDue() public {
        _armTheTopTickBehindTheBudget();
        (uint128 amount0, uint128 amount1) = _mintAmounts();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        vm.prank(lp2);
        pair.mint(amount0, amount1, lp2, "");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_revertsWhileTheLastCommitLeavesATickDue() public {
        _armTheTopTickBehindTheBudget();
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 100;

        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        vm.prank(lp);
        pair.burn(lpAmount, lp);
    }

    function test_mint_succeedsOnceTheNextCallSettlesTheArmedTick() public {
        _armTheTopTickBehindTheBudget();
        pair.stabilize();
        assertEq(_loans0(), ARMED_LOANS);
        (uint128 amount0, uint128 amount1) = _mintAmounts();

        vm.prank(lp2);
        pair.mint(amount0, amount1, lp2, "");

        assertEq(_loans0(), 0);
        assertGt(lpOf(address(pair)).balanceOf(lp2), 0);
    }
}
