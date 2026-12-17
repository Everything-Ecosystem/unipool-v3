// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { MAX_D } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans, OwnedLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

/// @title The standing collateral-fold domain invariant: a loan's collateral is
/// escrowed in the collateral side's `collateralBalance`, and a later liquidation folds the seized collateral INTO
/// that side's `pricingReserve` (`result.reserve += increaseCollateralReserve`, checked uint128, then a curve
/// checkpoint re-solve). A bound on `pricingReserve + collateralBalance` taken at borrow time only, against
/// `uint128.max`, would not hold: any later reserve growth (mint, swap fees, a repeg re-valuing token1) could push the
/// folded balances past what the fold's uint128 add and the curve's priceable domain (`MAX_X`/`MAX_D`) accept. Because
/// every entry point runs `liquidateUntilStable` in its preamble, one such state would brick the whole pair.
/// {UniPoolPairUtils._collateralFoldWithinDomain} caps the value-unit folded sum of both sides at
/// `MAX_D` and is re-asserted at every growth site — borrow, unlend re-admit, mint (all branches), the three swap
/// reserve-growth paths, and the repeg scale step (which skips instead of reverting) — so the poisoned state can
/// never form; {UniPoolPairRepeg.refreshCheckpoint} additionally skips (never reverts) on any reserves/`D`
/// outside the priceable domain.
contract UniPoolPairCollateralEscrowBoundTest is Test {
    address internal owner = address(this);

    address internal feeCollector = address(0xFEE);

    address internal lp = address(0xA11CE);

    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;

    MockERC20 internal token1;

    UniPoolFactory internal factory;

    UniPoolPairFillHarness internal pair;

    uint256 internal constant BPS = 10_000;

    uint256 internal constant WAD = 1e18;

    uint256 internal constant PENALTY = 1500;

    uint128 internal constant GENESIS = 2e32;

    address internal maker = address(0x1A4E);

    address internal filler = address(0xF111);

    uint128 internal constant SWAP_IN = 1.5e32;

    uint128 internal constant WALL = 1e34;

    uint128 internal constant FILL_IN = 5e33;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPairFillHarness pairImpl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);
        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS, GENESIS, lp);
        pair = UniPoolPairFillHarness(address(p));

        vm.prank(address(factory));
        pair.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            true
        );

        token1.mint(borrower, type(uint256).max / 2);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
    }

    function _borrowForCollateral(uint256 targetCollateral, int16 liqTick) internal returns (uint128 amountOut) {
        pair.updateState();
        uint256 priceWad = IUniPoolPair(address(pair))
            .calcPriceAtTick(
                liqTick,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        amountOut = uint128((targetCollateral * BPS * WAD) / ((BPS + PENALTY) * priceWad));

        vm.prank(borrower);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }

    function _foldedValueSum() internal view returns (uint256 sum) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        sum = uint256(l0.pricingReserve) + l0.collateralBalance + uint256(l1.pricingReserve) + l1.collateralBalance;
    }

    function test_borrowRejectedWhenCollateralFoldWouldOverflowReserve() public {
        uint256 target = 7e32;
        pair.updateState();
        uint256 priceWad = IUniPoolPair(address(pair))
            .calcPriceAtTick(
                2000,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        uint128 amountOut = uint128((target * BPS * WAD) / ((BPS + PENALTY) * priceWad));

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: 2000, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }

    function test_borrowUpToTheBoundStillSucceeds() public {
        uint128 amountOut = _borrowForCollateral(5.5e32, 2000);
        assertGt(amountOut, 0, "a positive amount was borrowed");

        Ledger memory l1 = pair.ledger1();
        assertEq(l1.pricingReserve, GENESIS, "the collateral side reserve is untouched by the borrow");
        assertLe(_foldedValueSum(), MAX_D, "the folded balances stay inside the curve's priceable domain");
    }

    function test_moveLoanTick_up_rejectedWhenTheTopUpWouldLeaveTheFoldDomain() public {
        _borrowForCollateral(5.5e32, 2000);
        LoanId id = OwnedLoans.ids(IUniPoolPair(address(pair)), borrower)[0];
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: id, tick: loan.tick + 30, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.moveLoanTick(params);
        assertLe(_foldedValueSum(), MAX_D, "the folded balances stay inside the curve's priceable domain");
    }

    function test_mint_revertsWhenCollateralFoldWouldLeaveDomain() public {
        _borrowForCollateral(5.5e32, 2000);

        token0.mint(owner, 1e32);
        token1.mint(owner, 1e32);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);

        pair.mint(2e31, 2e31, lp, "");
        assertLe(_foldedValueSum(), MAX_D, "a mint inside the folded headroom is admitted");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.mint(3e31, 3e31, lp, "");
    }

    function test_swap_revertsWhenCollateralFoldWouldLeaveDomain() public {
        _borrowForCollateral(5.9e32, 2000);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.swap(SwapParams({ amountIn: 1.5e32, amountOut: 0, isToken0Out: true, to: borrower, callBackData: "" }));
    }

    function test_liquidate_nearBoundCollateralSettlesWithoutFoldPanic() public {
        _borrowForCollateral(5.5e32, 2000);
        (uint256 loansBefore,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loansBefore, 1, "the loan was created");
        uint128 escrowed = pair.ledger1().collateralBalance;

        for (uint256 i; i < 45; ++i) {
            vm.warp(vm.getBlockTimestamp() + 730 days);
            pair.updateState();
        }

        LiquidationResult memory res;
        uint256 guard;
        do {
            res = pair.liquidate(type(uint256).max);
            guard++;
        } while (res.liquidatedTicks0 + res.liquidatedTicks1 > 0 && guard < 20);
        assertLt(guard, 20, "the walk terminates without a fold panic");
        assertFalse(res.parked0, "the LP-only book absorbs the write-off, so the tick settles");
        (uint256 loansAfter,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loansAfter, 0, "the near-bound loan is settled");

        Ledger memory l1 = pair.ledger1();
        assertEq(l1.collateralBalance, 0, "the settled tick folded its whole escrow into the reserve");
        assertGe(pair.ledger1().pricingReserve, escrowed, "the seized collateral landed in the reserve");
        assertLe(_foldedValueSum(), MAX_D, "the committed reserves stay priceable");

        pair.updateState();
        (uint256 p0, uint256 p1) = IUniPoolPair(address(pair)).previewReserves();
        assertGt(p0, 0, "the pair stays alive at the parked state");
        assertGt(p1, 0, "the collateral side stays alive");
    }

    function test_liquidate_saturatedModestBorrowSettlesWithoutPanic() public {
        _borrowForCollateral(5e31, 2000);
        (uint256 loansBefore,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loansBefore, 1, "the loan was created");

        for (uint256 i; i < 45; ++i) {
            vm.warp(vm.getBlockTimestamp() + 730 days);
            pair.updateState();
        }

        LiquidationResult memory res;
        uint256 guard;
        do {
            res = pair.liquidate(type(uint256).max);
            guard++;
        } while (res.liquidatedTicks0 + res.liquidatedTicks1 > 0 && guard < 20);
        assertLt(guard, 20, "the walk terminates without a panic");
        assertFalse(res.parked0, "the LP-only book absorbs the write-off, so the tick settles");
        (uint256 loansAfter,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loansAfter, 0, "the saturated loan is settled");
        assertLe(_foldedValueSum(), MAX_D, "the committed reserves stay priceable");
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function test_quoteAmountOut_refusesTheSwapTheCollateralFoldRejects() public {
        _borrowForCollateral(5.9e32, 2000);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.swap(SwapParams({ amountIn: SWAP_IN, amountOut: 0, isToken0Out: true, to: borrower, callBackData: "" }));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        IUniPoolPairViews(address(pair)).quoteAmountOut(true, SWAP_IN);
    }

    function test_quoteFillTick_refusesTheFillTheCollateralFoldRejects() public {
        _borrowForCollateral(5.99e32, 2000);
        int24 tick = _spotTick() - 5;

        token0.mint(maker, WALL);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, WALL, false, address(0));
        vm.stopPrank();

        token1.mint(filler, FILL_IN);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: FILL_IN, amountOut: 0, to: filler }));
        vm.stopPrank();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        IUniPoolPairViews(address(pair)).quoteFillTick(true, tick, FILL_IN);
    }
}
