// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowMultipleParams, BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_COLLATERAL_RAW_UNITS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairBorrow } from "../../src/libraries/UniPoolPairBorrow.sol";
import { deployUniPoolPair, deployUniPoolPairViews } from "../utils/DeployArtifact.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { deployGuardFactory } from "./UniPoolPairBorrowGuardToken1Floors.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairBorrowCollateralFloorBoundaryTest is Test {
    int24 internal constant TICKS_ABOVE_BAND = 100;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);

    UniPoolFactory internal factory;

    struct Floor {
        IUniPoolPair pair;
        bool isToken0;
        int24 tick;
        uint128 atFloor;
        uint128 minTokenAmount;
    }

    function setUp() public {
        factory = deployGuardFactory(owner, address(deployUniPoolPair(address(deployUniPoolPairViews()))), feeCollector);
    }

    function _deployPair(uint8 dec0, uint8 dec1, uint256 whole0, uint256 whole1) internal returns (IUniPoolPair pair_) {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (DecimalMockERC20 token0, DecimalMockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);
        uint128 genesis0 = uint128(whole0 * 10 ** dec0);
        uint128 genesis1 = uint128(whole1 * 10 ** dec1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair_,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);

        token0.mint(borrower, 1e36);
        token1.mint(borrower, 1e36);
        vm.startPrank(borrower);
        token0.approve(address(pair_), type(uint256).max);
        token1.approve(address(pair_), type(uint256).max);
        vm.stopPrank();
    }

    function _collateral(Floor memory f, uint256 amount) internal view returns (uint256 collateral_) {
        (,,,, uint64 precision0, uint64 precision1) = f.pair.getCurveParams();
        collateral_ = UniPoolPairBorrow._calcCollateralAmount(
            uint128(amount),
            f.tick,
            f.isToken0 ? f.pair.getInterestMultiplier0() : f.pair.getInterestMultiplier1(),
            f.pair.previewYieldAccumulator(f.isToken0),
            f.pair.getLiquidationPenaltyBps(),
            f.isToken0 ? precision0 : precision1,
            f.isToken0 ? precision1 : precision0,
            OnePercentGrid.GRID
        );
    }

    function _floorOf(IUniPoolPair pair, bool isToken0) internal view returns (Floor memory f_) {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        int24 bandTick = isToken0
            ? pair.calcTickAtPrice(WAD * WAD / priceSell, RAY, RAY, false)
            : pair.calcTickAtPrice(priceBuy, RAY, RAY, true);
        (uint128 min0, uint128 min1) = pair.getMinTokenAmounts();
        f_ = Floor({
            pair: pair,
            isToken0: isToken0,
            tick: bandTick + TICKS_ABOVE_BAND,
            atFloor: 0,
            minTokenAmount: isToken0 ? min0 : min1
        });
        uint256 lo = 1;
        uint256 hi = 2 ** 100;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_collateral(f_, mid) >= MIN_COLLATERAL_RAW_UNITS) hi = mid;
            else lo = mid + 1;
        }
        f_.atFloor = uint128(lo);
        assertEq(_collateral(f_, f_.atFloor), MIN_COLLATERAL_RAW_UNITS, "setup: no principal derives the floor");
        assertEq(_collateral(f_, f_.atFloor - 1), MIN_COLLATERAL_RAW_UNITS - 1, "setup: no principal derives 999");
        assertGt(f_.atFloor - 1, f_.minTokenAmount, "setup: the principal floor would refuse first");
    }

    function _single(Floor memory f, uint128 amount) internal view returns (BorrowParams memory bp_) {
        bp_ = BorrowParams({
            isToken0: f.isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: f.tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _batch(Floor memory f, uint128 first, uint128 second)
        internal
        view
        returns (BorrowMultipleParams memory bp_)
    {
        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = _single(f, first).loanParams;
        loans[1] = _single(f, second).loanParams;
        bp_ = BorrowMultipleParams({
            isToken0: f.isToken0, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
    }

    function _assertFloorBindsAtItsValue(Floor memory f) internal {
        BorrowParams memory under = _single(f, f.atFloor - 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector);
        f.pair.borrow(under);

        BorrowParams memory at = _single(f, f.atFloor);
        vm.prank(borrower);
        (, uint128 posted) = f.pair.borrowTracked(at);
        assertEq(posted, MIN_COLLATERAL_RAW_UNITS, "the loan at the floor did not post exactly the floor");
    }

    function _assertPrincipalFloorWinsFirst(Floor memory f) internal {
        uint128 dust = f.minTokenAmount - 1;
        assertLt(_collateral(f, dust), MIN_COLLATERAL_RAW_UNITS, "setup: the dust borrow clears the collateral floor");
        BorrowParams memory bp = _single(f, dust);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
        f.pair.borrow(bp);
    }

    function _assertBatchFloorBindsPerLoan(Floor memory f) internal {
        BorrowMultipleParams memory crossing = _batch(f, f.atFloor, f.atFloor - 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector);
        f.pair.borrow(crossing);

        BorrowMultipleParams memory dust = _batch(f, f.atFloor, f.minTokenAmount - 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
        f.pair.borrow(dust);

        BorrowMultipleParams memory both = _batch(f, f.atFloor, f.atFloor);
        vm.prank(borrower);
        (, uint128 posted) = f.pair.borrowTracked(both);
        assertEq(posted, 2 * MIN_COLLATERAL_RAW_UNITS, "a batch of two loans at the floor posted another sum");
    }

    function _token0Floor() internal returns (Floor memory f_) {
        f_ = _floorOf(_deployPair(18, 6, 1_000_000_000, 1000), true);
    }

    function _token1Floor() internal returns (Floor memory f_) {
        f_ = _floorOf(_deployPair(6, 18, 1000, 1_000_000_000), false);
    }

    function test_borrow_token0CollateralFloorBindsAt1000RawUnits() public {
        _assertFloorBindsAtItsValue(_token0Floor());
    }

    function test_borrow_token1CollateralFloorBindsAt1000RawUnits() public {
        _assertFloorBindsAtItsValue(_token1Floor());
    }

    function test_borrow_token0PrincipalFloorWinsOverTheCollateralFloor() public {
        _assertPrincipalFloorWinsFirst(_token0Floor());
    }

    function test_borrow_token1PrincipalFloorWinsOverTheCollateralFloor() public {
        _assertPrincipalFloorWinsFirst(_token1Floor());
    }

    function test_borrowMultiple_token0CollateralFloorBindsPerLoan() public {
        _assertBatchFloorBindsPerLoan(_token0Floor());
    }

    function test_borrowMultiple_token1CollateralFloorBindsPerLoan() public {
        _assertBatchFloorBindsPerLoan(_token1Floor());
    }
}
