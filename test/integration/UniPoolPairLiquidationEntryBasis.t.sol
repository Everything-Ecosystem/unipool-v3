// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import {
    LiquidationEntryBasisHarness,
    deployLiquidationEntryBasisHarness
} from "../harness/LiquidationEntryBasisHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { Ledger, MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for LiquidationEntryBasisHarness;

/// @title Regression coverage: liquidation must remove a tick's scaled debt at the loans' ENTRY multiplier, not the
/// CURRENT borrow multiplier — otherwise a scaled residual is orphaned in `scaledBorrow` and fabricates
/// supplier yield while any same-side loan survives.
/// @notice Setup: open two same-side loans — a large one at a NEARER liquidation tick and a small one at a FARTHER
/// tick — let interest accrue, then liquidate only the large loan. Because the small loan survives
/// (`totalBorrowed != 0`), the {UniPoolPairState._accrueSupplyIndex} reset guard never runs, so any orphaned residual
/// keeps accruing phantom interest into `supplyIndex`. Here the seasoning is applied directly (`M = 2·RAY`) and
/// `liquidate(1)` sweeps only the lower (large-loan) tick, leaving the small loan live.
contract UniPoolPairLiquidationEntryBasisTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    LiquidationEntryBasisHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        LiquidationEntryBasisHarness impl = deployLiquidationEntryBasisHarness();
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
        pair = LiquidationEntryBasisHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    /// @notice After liquidating one of two same-side loans, `scaledBorrow` must carry ONLY the surviving loan's
    /// entry-scaled contribution — no orphaned residual from the liquidated loan.
    function test_liquidate_leavesNoOrphanScaledDebt() public {
        (LoanId bigLoan, LoanInfo memory big) = _open(800e18, 2);
        (, LoanInfo memory small) = _open(100e18, 120);
        assertTrue(big.tick != small.tick, "loans must rest on distinct ticks");
        assertEq(big.scaledDebt, SupplyIndex._scaledDebt(big.amount, RAY), "big loan entered at genesis multiplier");
        assertEq(
            small.scaledDebt, SupplyIndex._scaledDebt(small.amount, RAY), "small loan entered at genesis multiplier"
        );

        Ledger memory afterBorrow = pair.ledger0();
        assertEq(
            afterBorrow.scaledBorrow,
            uint256(big.scaledDebt) + small.scaledDebt,
            "both loans booked at entry multiplier"
        );

        pair.forceInterestMultiplier(true, 2 * RAY);

        (uint256 totalLoansBefore,) = LiveLoans.count(IUniPoolPair(address(pair)));
        pair.liquidate(1);
        (uint256 totalLoansAfter,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoansAfter, totalLoansBefore - 1, "exactly the big loan was liquidated");
        assertEq(
            IUniPoolPair(address(pair)).getLoan(bigLoan).amount,
            big.amount,
            "the small loan (still stored) is untouched by the sweep"
        );

        Ledger memory l = pair.ledger0();
        assertGt(l.totalBorrowed, 0, "the small loan survives, so the reset guard cannot fire");

        // removing only `bigAmount·RAY/M_now` from `scaledBorrow`, not the big loan's entry-scaled
        // `bigAmount·RAY/M_entry`, would leave a residual. `scaledBorrow` is exactly the surviving small loan's
        // entry-scaled contribution.
        uint256 expectedSurviving = small.scaledDebt;
        assertApproxEqAbs(l.scaledBorrow, expectedSurviving, 1, "orphaned scaled debt left in scaledBorrow");
    }

    /// @notice The downstream impact: with an orphan present, `aggregateDebt(scaledBorrow, M) − totalBorrowed` (the
    /// unpaid interest the pool keeps accruing on) exceeds what the surviving loan can owe — that excess is phantom
    /// supplier yield. The surviving interest matches only the live loan.
    function test_liquidate_noPhantomInterestAccruesAfterPartialLiquidation() public {
        _open(800e18, 2);
        (, LoanInfo memory small) = _open(100e18, 120);

        pair.forceInterestMultiplier(true, 2 * RAY);
        pair.liquidate(1);

        Ledger memory l = pair.ledger0();
        uint256 survivingInterest =
            SupplyIndex._aggregateDebt(l.scaledBorrow, l.interestMultiplier).zeroFloorSub(l.totalBorrowed);
        // the surviving small loan's own accrued interest is `smallAmount·(M/entry − 1)`; anything above that is
        // phantom interest from the deleted big loan.
        uint256 smallOwed = Repay._calcAmountToRepay(small.scaledDebt, l.interestMultiplier);
        uint256 smallInterest = smallOwed.zeroFloorSub(small.amount);
        assertApproxEqAbs(survivingInterest, smallInterest, 2, "phantom interest from the liquidated loan");
    }

    /// @notice The durable guardrail: for ANY seasoning multiplier and loan sizes, liquidating the lower (big) loan of
    /// a same-side pair leaves `scaledBorrow` equal to exactly the surviving loan's entry-scaled contribution — no
    /// orphaned residual, so future accrual credits only what the survivor owes.
    function testFuzz_liquidate_leavesNoOrphan(uint128 bigAmt, uint128 smallAmt, uint256 mMul) public {
        bigAmt = uint128(bound(bigAmt, 100e18, 800e18));
        smallAmt = uint128(bound(smallAmt, 10e18, 100e18));
        uint256 m = bound(mMul, 2 * RAY, 20 * RAY);

        (, LoanInfo memory big) = _open(bigAmt, 2);
        (, LoanInfo memory small) = _open(smallAmt, 120);
        assertTrue(big.tick != small.tick, "loans on distinct ticks");

        pair.forceInterestMultiplier(true, m);

        (uint256 loansBefore,) = LiveLoans.count(IUniPoolPair(address(pair)));
        pair.liquidate(1);
        (uint256 loansAfter,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loansAfter, loansBefore - 1, "only the lower (big) loan liquidated");

        Ledger memory l = pair.ledger0();
        assertGt(l.totalBorrowed, 0, "the small loan survives");
        uint256 expectedSurviving = small.scaledDebt;
        assertApproxEqAbs(l.scaledBorrow, expectedSurviving, 1, "no orphaned scaled debt for any multiplier/size");
    }

    /// @dev Open an `isToken0 == true` loan of `amount` at `currentTick + buffer + extraTicks` for `borrower`.
    function _open(uint128 amount, int16 extraTicks) internal returns (LoanId loanId_, LoanInfo memory loan_) {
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
        loan_ = IUniPoolPair(address(pair)).getLoan(loanId_);
    }
}
