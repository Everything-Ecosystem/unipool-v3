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
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidationSecondPassDrainedParkTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BUDGET = UniPoolPairConstants.PREAMBLE_LIQUIDATION_ITER;
    uint128 internal constant DUST_LOAN = 2e15;
    uint128 internal constant LIFT_LOAN = 1000e18;
    int16 internal constant FIRST_PASS_START = 65;
    int24 internal constant SECOND_PASS_TICK = 132;
    uint256 internal constant KEEPER_TICKS = 3;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal lp2 = address(0x11F2);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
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
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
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

    // the walk is the oracle for "due": one keeper pass at the current threshold, with a budget the ladder cannot
    // exhaust, leaves exactly the ticks that sit above it
    function _probeLoansLeft() internal returns (uint256 left_) {
        uint256 snap = vm.snapshotState();
        pair.liquidate(4 * BUDGET);
        left_ = _loans0();
        vm.revertToState(snap);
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

    function _dumpToken0In(uint128 amountIn) internal {
        vm.prank(taker);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
    }

    function _loans0() internal view returns (uint256 loans0_) {
        (loans0_,) = LiveLoans.count(_view());
    }

    function _firstBorrowableTick() internal returns (int24 base_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        base_ = _view()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _view().getInterestMultiplier0(), _view().previewYieldAccumulator(true), true
            ) + _view().getTickBuffer();
    }

    function _seedBacklog(uint256 firstPassTicks, bool withSecondPassTick) internal returns (int24 base_) {
        base_ = _firstBorrowableTick();
        for (int16 i = 1; i <= int16(int256(BUDGET)); ++i) {
            _borrowToken0(DUST_LOAN, base_ + i);
        }
        for (int16 i; i < int16(int256(firstPassTicks)); ++i) {
            _borrowToken0(LIFT_LOAN, base_ + FIRST_PASS_START + i);
        }
        if (withSecondPassTick) {
            _borrowToken0(DUST_LOAN, base_ + SECOND_PASS_TICK);
        }
        assertEq(_loans0(), BUDGET + firstPassTicks + (withSecondPassTick ? 1 : 0), "seeded ladder");
    }

    function _seedDueDustTicks(uint256 count) internal {
        int24 base = _firstBorrowableTick();
        for (int16 i = 1; i <= int16(int256(count)); ++i) {
            _borrowToken0(DUST_LOAN, base + i);
        }
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        assertEq(_probeLoansLeft(), 0, "the interest shift makes every seeded tick due");
    }

    function _warpAndDumpBelowTheSecondPassTick() internal {
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        assertEq(_probeLoansLeft(), 0, "the interest shift makes every seeded tick due (pre-condition)");

        uint128 lo;
        uint128 hi = 600_000e18;
        for (uint256 i; i < 32; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            _dumpToken0In(mid);
            uint256 left = _probeLoansLeft();
            vm.revertToState(snap);
            if (left == 0) lo = mid;
            else hi = mid;
        }
        _dumpToken0In(hi);
        assertEq(_probeLoansLeft(), 1, "only the second-pass tick sits above pass one's threshold");
    }

    function _mintProportionalAsLp2() internal {
        (uint256 r0, uint256 r1) = _view().previewReserves();
        uint128 amount0 = 2000e18;
        uint128 amount1 = uint128((uint256(amount0) * r1) / r0);
        vm.prank(lp2);
        pair.mint(amount0, amount1, lp2, "");
    }

    function test_liquidate_exactFitBudgetDrainsWithoutParking() public {
        _seedDueDustTicks(KEEPER_TICKS);

        LiquidationResult memory res = pair.liquidate(KEEPER_TICKS);

        assertEq(res.liquidatedTicks0, KEEPER_TICKS, "the budget covered every due tick");
        assertEq(_loans0(), 0, "backlog drained");
        assertFalse(res.parked0, "a drained backlog is not parked");
    }

    function test_liquidate_budgetOneShortParks() public {
        _seedDueDustTicks(KEEPER_TICKS);

        LiquidationResult memory res = pair.liquidate(KEEPER_TICKS - 1);

        assertEq(res.liquidatedTicks0, KEEPER_TICKS - 1, "the budget was spent");
        assertEq(_loans0(), 1, "one due tick remains");
        assertTrue(res.parked0, "work left behind is parked");
    }

    function test_mint_succeedsWhenTheFlipPassDrainsExactlyItsRemainingBudget() public {
        _seedBacklog(BUDGET - 1, true);
        _warpAndDumpBelowTheSecondPassTick();
        assertEq(_loans0(), BUDGET, "the dump's preamble drained the 64 lowest ticks; 63 + 1 remain");

        _mintProportionalAsLp2();

        assertEq(_loans0(), 0, "the fenced entry settled the whole backlog");
    }

    function test_stabilizePreamble_drainsTheSameBacklogInOneCall() public {
        _seedBacklog(BUDGET - 1, true);
        _warpAndDumpBelowTheSecondPassTick();
        assertEq(_loans0(), BUDGET, "63 + 1 remain");

        pair.distributeProtocolFees();

        assertEq(_loans0(), 0, "one non-fenced preamble drains 63 ticks in pass one and the last tick in pass two");
        _mintProportionalAsLp2();
        assertGt(lpOf(address(pair)).balanceOf(lp2), 0, "mint succeeds once the backlog is drained");
    }

    function test_mint_succeedsWhenTheFlipPassIsOneTickShortOfItsRemainingBudget() public {
        _seedBacklog(BUDGET - 2, true);
        _warpAndDumpBelowTheSecondPassTick();
        assertEq(_loans0(), BUDGET - 1, "62 + 1 remain");

        _mintProportionalAsLp2();

        assertEq(_loans0(), 0, "the fenced entry settled the whole backlog");
    }
}
