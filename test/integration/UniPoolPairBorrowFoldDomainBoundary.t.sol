// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowMultipleParams, BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_D } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairBorrow } from "../../src/libraries/UniPoolPairBorrow.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { deployGuardFactory } from "./UniPoolPairBorrowGuardToken1Floors.t.sol";
import { MockCapacityModelUnlimited } from "./UniPoolPairCapacityModel.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

abstract contract BorrowFoldDomainBase is Test {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    int24 internal constant FAR_TICK = 4000;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    function _genesis() internal pure virtual returns (uint128 genesis0_, uint128 genesis1_);

    function setUp() public {
        factory = deployGuardFactory(owner, address(deployUniPoolPairFillHarness()), feeCollector);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        (uint128 genesis0, uint128 genesis1) = _genesis();
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairFillHarness(address(p));
        MockCapacityModelUnlimited unlimitedModel = new MockCapacityModelUnlimited();
        vm.prank(address(factory));
        pair.setCapacityModel(unlimitedModel);

        token0.mint(borrower, type(uint256).max / 4);
        token1.mint(borrower, type(uint256).max / 4);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _v() internal view returns (IUniPoolPair) {
        return IUniPoolPair(address(pair));
    }

    function _collateral(bool isToken0, uint256 amount, int24 tick) internal view returns (uint256 collateral_) {
        collateral_ = UniPoolPairBorrow._calcCollateralAmount(
            uint128(amount),
            tick,
            isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1(),
            _v().previewYieldAccumulator(isToken0),
            _v().getLiquidationPenaltyBps(),
            1,
            1,
            OnePercentGrid.GRID
        );
    }

    function _amountFor(bool isToken0, uint256 collateral, int24 tick) internal view returns (uint256 amount_) {
        uint256 price = _v()
            .calcPriceAtTick(
                tick,
                isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1(),
                _v().previewYieldAccumulator(isToken0),
                true
            );
        amount_ = collateral * BPS * WAD / ((BPS + _v().getLiquidationPenaltyBps()) * price);
    }

    function _largestAmountWithin(bool isToken0, uint256 allowed, int24 tick) internal view returns (uint128 amount_) {
        uint256 estimate = _amountFor(isToken0, allowed, tick);
        uint256 lo = estimate > 1000 ? estimate - 1000 : 0;
        uint256 hi = estimate + 1000;
        assertLe(_collateral(isToken0, lo, tick), allowed, "setup: the search floor already overshoots");
        assertGt(_collateral(isToken0, hi, tick), allowed, "setup: the search ceiling still fits");
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (_collateral(isToken0, mid, tick) <= allowed) lo = mid;
            else hi = mid - 1;
        }
        amount_ = uint128(lo);
    }

    function _foldedSum() internal view returns (uint256 sum_) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        sum_ = uint256(l0.pricingReserve) + l0.collateralBalance + uint256(l1.pricingReserve) + l1.collateralBalance;
    }

    function _params(bool isToken0, uint128 amount, int24 tick) internal view returns (BorrowParams memory bp_) {
        bp_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }
}

contract UniPoolPairBorrowFoldDomainBoundaryTest is BorrowFoldDomainBase {
    function _genesis() internal pure override returns (uint128 genesis0_, uint128 genesis1_) {
        (genesis0_, genesis1_) = (2e32, 2e32);
    }

    function _assertBoundaryToTheWei(bool isToken0) internal {
        pair.updateState();
        (,, uint256 priceScale,,,) = _v().getCurveParams();
        assertEq(priceScale, WAD, "setup: a non-unit price scale weighs the two sides differently");
        uint256 room = MAX_D - _foldedSum();
        uint128 largest = _largestAmountWithin(isToken0, room, FAR_TICK);

        BorrowParams memory over = _params(isToken0, largest + 1, FAR_TICK);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.borrow(over);

        BorrowParams memory at = _params(isToken0, largest, FAR_TICK);
        vm.prank(borrower);
        (, uint128 posted) = pair.borrowTracked(at);
        assertEq(posted, _collateral(isToken0, largest, FAR_TICK), "the posted collateral is not the formula's");
        assertLe(_foldedSum(), MAX_D, "the admitted loan left the folded domain");
        assertGt(_foldedSum() + _collateral(isToken0, 1, FAR_TICK), MAX_D, "the admitted loan is not the largest");
    }

    function test_borrow_token0FoldBoundAdmitsTheLargestFittingLoanAndRefusesOneWeiMore() public {
        _assertBoundaryToTheWei(true);
    }

    function test_borrow_token1FoldBoundAdmitsTheLargestFittingLoanAndRefusesOneWeiMore() public {
        _assertBoundaryToTheWei(false);
    }

    function test_borrow_token1CollateralPastTheToken0ScaleBoundRevertsTyped() public {
        pair.updateState();
        uint256 reserve0 = pair.ledger0().pricingReserve;
        uint256 target = MAX_D - reserve0 + 1e30;
        uint128 amount = uint128(_amountFor(false, target, FAR_TICK));
        assertGt(reserve0 + _collateral(false, amount, FAR_TICK), MAX_D, "setup: the token0 fold stays under MAX_D");

        BorrowParams memory bp = _params(false, amount, FAR_TICK);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.borrow(bp);
    }

    function test_borrowMultiple_aLaterLoanCrossingTheFoldBoundRevertsAndBooksNothing() public {
        pair.updateState();
        uint256 room = MAX_D - _foldedSum();
        uint128 first = _largestAmountWithin(true, room / 2, FAR_TICK);
        uint256 firstCollateral = _collateral(true, first, FAR_TICK);
        uint128 second = _largestAmountWithin(true, room - firstCollateral, FAR_TICK + 1);

        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = _params(true, first, FAR_TICK).loanParams;
        loans[1] = _params(true, second + 1, FAR_TICK + 1).loanParams;
        BorrowMultipleParams memory batch = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });

        uint256 snap = vm.snapshotState();
        BorrowParams memory alone = _params(true, second + 1, FAR_TICK + 1);
        vm.prank(borrower);
        pair.borrowTracked(alone);
        vm.revertToState(snap);

        uint256 sumBefore = _foldedSum();
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.borrow(batch);
        assertEq(_v().getTotalBorrowed0(), 0, "a refused batch booked debt");
        assertEq(_foldedSum(), sumBefore, "a refused batch booked collateral");

        loans[1].amountOut = second;
        vm.prank(borrower);
        (, uint128 posted) = pair.borrowTracked(batch);
        assertEq(posted, firstCollateral + _collateral(true, second, FAR_TICK + 1), "the batch posted another sum");
        assertLe(_foldedSum(), MAX_D, "the admitted batch left the folded domain");
    }
}

contract UniPoolPairBorrowFoldDomainSubWadScaleTest is BorrowFoldDomainBase {
    function _genesis() internal pure override returns (uint128 genesis0_, uint128 genesis1_) {
        (genesis0_, genesis1_) = (2e32, 2e38);
    }

    function test_borrow_token0FoldPastUint128RevertsTypedAtASubWadPriceScale() public {
        pair.updateState();
        (,, uint256 priceScale,,,) = _v().getCurveParams();
        assertLt(priceScale, WAD, "setup: the price scale is not sub-WAD");
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        uint256 fold0 = uint256(l0.pricingReserve) + l0.collateralBalance;
        assertGt((MAX_D - fold0) * WAD / priceScale, type(uint128).max, "setup: the value cap binds before uint128");

        uint256 room = type(uint128).max - uint256(l1.pricingReserve) - l1.collateralBalance;
        uint128 largest = _largestAmountWithin(true, room, FAR_TICK);

        BorrowParams memory over = _params(true, largest + 1, FAR_TICK);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.borrow(over);

        BorrowParams memory at = _params(true, largest, FAR_TICK);
        vm.prank(borrower);
        pair.borrowTracked(at);
        Ledger memory after1 = pair.ledger1();
        assertLe(
            uint256(after1.pricingReserve) + after1.collateralBalance,
            type(uint128).max,
            "the admitted loan pushed token1's fold past uint128"
        );
    }
}
