// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairBorrow } from "../../src/libraries/UniPoolPairBorrow.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { deployGuardFactory } from "./UniPoolPairBorrowGuardToken1Floors.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

abstract contract BorrowGuardDecimalsBase is Test {
    int16 internal constant MAX_OFFSET = 45;
    uint256 internal constant SWEEP_WHOLE = 60_000;
    uint16 internal constant SIDE_LIMIT_BPS = 500;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolQuoter internal quoter;

    struct Sweep {
        uint256 belowTickFloor;
        uint256 admitted;
        uint256 refused;
        int16 firstAdmitted;
        int16 lastRefused;
    }

    function _decimals() internal pure virtual returns (uint8 dec0_, uint8 dec1_);

    function setUp() public {
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        factory = deployGuardFactory(owner, address(impl), feeCollector);
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        (uint8 dec0, uint8 dec1) = _decimals();
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);
        uint128 genesis0 = uint128(2_000_000 * 10 ** dec0);
        uint128 genesis1 = uint128(1_000_000 * 10 ** dec1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            OnePercentGrid.TIER,
            genesis0,
            genesis1,
            lp,
            atMinTickBuffer(factory, OnePercentGrid.TIER, unguardedPairCreationConfig())
        );
        quoter = deployQuoter(address(this), address(factory));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setFees(140_000, 9900, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, pairs);
        factory.setTickBuffer(0, pairs);

        token0.mint(borrower, 50_000_000 * 10 ** dec0);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
    }

    function _precisions() internal pure returns (uint256 precision0_, uint256 precision1_) {
        (uint8 dec0, uint8 dec1) = _decimals();
        (precision0_, precision1_) = (10 ** (18 - dec0), 10 ** (18 - dec1));
    }

    function _token1Params(uint128 amount, int16 offset) internal returns (BorrowParams memory bp_) {
        pair.updateState();
        (uint256 priceBuy,) = pair.getPriceBand();
        int24 currentTick =
            pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), pair.previewYieldAccumulator(false), true);
        bp_ = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: currentTick + pair.getTickBuffer() + offset,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _expectedCollateral(uint128 amount, int24 liqTick) internal view returns (uint128 collateral_) {
        (uint256 precision0, uint256 precision1) = _precisions();
        collateral_ = UniPoolPairBorrow._calcCollateralAmount(
            amount,
            liqTick,
            pair.getInterestMultiplier1(),
            pair.previewYieldAccumulator(false),
            pair.getLiquidationPenaltyBps(),
            precision1,
            precision0,
            OnePercentGrid.GRID
        );
    }

    function _sweepSingleLoans(uint128 amount) internal returns (Sweep memory sweep_) {
        for (int16 offset = 1; offset <= MAX_OFFSET; ++offset) {
            uint256 snap = vm.snapshotState();
            BorrowParams memory bp = _token1Params(amount, offset);
            uint128 quote = quoter.getAmountIn(address(pair), address(token0), amount);
            uint128 expected = _expectedCollateral(amount, bp.loanParams.liquidationTick);

            vm.prank(borrower);
            try pair.borrow(bp) returns (LoanId, uint128 collateral, bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                assertEq(collateral, expected, "the loan's collateral is not the formula's at these decimals");
                assertGe(collateral, quote, "a loan under the public quote was admitted");
                if (sweep_.admitted == 0) sweep_.firstAdmitted = offset;
                sweep_.admitted++;
            } catch (bytes memory err) {
                if (bytes4(err) == IUniPoolPairCore.UniPoolPairInvalidTick.selector) {
                    assertEq(sweep_.admitted + sweep_.refused, 0, "the tick gate refused a tick above an open one");
                    sweep_.belowTickFloor++;
                    vm.revertToState(snap);
                    continue;
                }
                assertEq(
                    bytes4(err),
                    IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector,
                    "a loan was refused by a gate other than the tick floor and the cost floor"
                );
                assertLt(expected, quote, "a loan covering the public quote was refused");
                sweep_.refused++;
                sweep_.lastRefused = offset;
            }
            vm.revertToState(snap);
        }
    }

    function _sweepAmount() internal pure returns (uint128 amount_) {
        (, uint8 dec1) = _decimals();
        amount_ = uint128(SWEEP_WHOLE * 10 ** dec1);
    }

    function test_borrow_costFloorBindsExactlyAtThePublicQuoteAtTheseDecimals() public {
        Sweep memory sweep = _sweepSingleLoans(_sweepAmount());
        assertGt(sweep.refused, 0);
        assertGt(sweep.admitted, 0);
        assertLt(sweep.lastRefused, sweep.firstAdmitted);
    }

    function test_borrow_collateralIsTheCeiledPenaltyWeightedTickPriceAcrossThePrecisionBridge() public {
        (uint256 precision0, uint256 precision1) = _precisions();
        uint128 amount = _sweepAmount() + 7;
        BorrowParams memory bp = _token1Params(amount, MAX_OFFSET);
        uint256 price = pair.calcPriceAtTick(
            bp.loanParams.liquidationTick, pair.getInterestMultiplier1(), pair.previewYieldAccumulator(false), true
        );
        uint256 weighted = (BPS + pair.getLiquidationPenaltyBps()) * uint256(amount) * precision1;
        assertGt(
            mulmod(weighted, price, BPS * WAD * precision0),
            0,
            "setup: the product divides evenly, the ceiling is hidden"
        );

        vm.prank(borrower);
        (, uint128 posted) = pair.borrowTracked(bp);
        assertEq(
            posted,
            FixedPointMathLib.fullMulDivUp(weighted, price, BPS * WAD * precision0),
            "the collateral is not one ceiling of the penalty-weighted tick value across the precision bridge"
        );
    }

    function test_borrow_sideCapBindsToTheWeiAtTheseDecimals() public {
        BorrowParams memory bp = _token1Params(1, 40);
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(bp.loanParams.liquidationTick, false);
        vm.prank(address(factory));
        pair.setBorrowLimitBps(SIDE_LIMIT_BPS);
        uint256 room = pair.getSideCap(false) - pair.getTotalBorrowed1();
        assertGt(room, 0, "setup: the side has no room, the probe is vacuous");
        assertGt(onTick, room, "setup: the tick cap binds before the side cap");
        assertGt(inRange, room, "setup: the range cap binds before the side cap");
        (uint256 clampedOnTick, uint256 clampedInRange) = pair.getAvailableBorrow(bp.loanParams.liquidationTick, false);
        assertEq(clampedOnTick, room, "the view is not clamped to the side room on the tick");
        assertEq(clampedInRange, room, "the view is not clamped to the side room in the range");

        bp.loanParams.amountOut = uint128(room + 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(bp);

        bp.loanParams.amountOut = uint128(room);
        vm.prank(borrower);
        pair.borrowTracked(bp);
        assertEq(pair.getTotalBorrowed1(), pair.getSideCap(false), "the side room is not filled to the wei");
    }
}

contract UniPoolPairBorrowGuardDecimals6x18Test is BorrowGuardDecimalsBase {
    function _decimals() internal pure override returns (uint8 dec0_, uint8 dec1_) {
        (dec0_, dec1_) = (6, 18);
    }

    function test_borrow_collateralBridgesThePrecisionInsideOneCeiling() public {
        (uint256 precision0, uint256 precision1) = _precisions();
        uint128 amount = _sweepAmount();
        BorrowParams memory bp = _token1Params(amount, MAX_OFFSET);
        uint256 price = pair.calcPriceAtTick(
            bp.loanParams.liquidationTick, pair.getInterestMultiplier1(), pair.previewYieldAccumulator(false), true
        );
        uint256 penaltyWeight = BPS + pair.getLiquidationPenaltyBps();
        uint256 once;
        uint256 twice;
        uint256 step = precision0;
        amount += uint128((precision0 - 1) / (penaltyWeight * precision1));
        for (uint256 k; k < 200_000; ++k) {
            uint256 weighted = penaltyWeight * (uint256(amount) + k * step) * precision1;
            once = FixedPointMathLib.fullMulDivUp(weighted, price, BPS * WAD * precision0);
            twice = FixedPointMathLib.fullMulDivUp(weighted / precision0, price, BPS * WAD);
            if (once != twice) {
                amount += uint128(k * step);
                break;
            }
        }
        assertTrue(once != twice, "setup: no principal separates one ceiling from two");

        bp.loanParams.amountOut = amount;
        vm.prank(borrower);
        (, uint128 posted) = pair.borrowTracked(bp);
        assertEq(posted, once, "the collateral rounds the precision bridge on its own");
    }
}

contract UniPoolPairBorrowGuardDecimals18x6Test is BorrowGuardDecimalsBase {
    function _decimals() internal pure override returns (uint8 dec0_, uint8 dec1_) {
        (dec0_, dec1_) = (18, 6);
    }
}
