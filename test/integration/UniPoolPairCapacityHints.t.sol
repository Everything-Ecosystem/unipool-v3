// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowMultipleParams,
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { CapacityContextSpy } from "../utils/CapacityContextSpy.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @dev Capacity hints through the pair: a borrow, a multi-loan borrow, a loan-tick move and a lent placement
/// hinted with the points the model records on the pair's own context book exactly what the unhinted call books,
/// the preview's MAX borrows with and without the hint, and a stale, garbage or misrouted hint leaves the search.
contract UniPoolPairCapacityHintsTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    address internal lender = address(0x1E1D);

    IUniPoolCapacityModelCurve internal model;
    IUniPoolPair internal p;

    function setUp() public override {
        super.setUp();
        p = IUniPoolPair(address(pair));
        model = IUniPoolCapacityModelCurve(address(p.getCapacityModel()));
        address[4] memory who = [taker, borrower, maker, lender];
        for (uint256 i; i < who.length; ++i) {
            token0.mint(who[i], 1e30);
            token1.mint(who[i], 1e30);
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
        // seasoning: debt on both sides, lent supply, accrued interest, two-way flow, one idle block
        _borrowAt(true, 4000e18, 30);
        _borrowAt(false, 2000e18, 30);
        vm.startPrank(lender);
        pair.lendAssets(true, 50_000e18, address(0));
        pair.lendAssets(false, 25_000e18, address(0));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);
        _swapAs(5000e18, true);
        _swapAs(10_000e18, false);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.roll(vm.getBlockNumber() + 300);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.roll(vm.getBlockNumber() + 1);
    }

    // ------------------------------------------------------------------ helpers

    function _swapAs(uint128 amountIn, bool isToken0Out) internal {
        vm.prank(taker);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
    }

    function _liqTick(bool isToken0, int16 offset) internal returns (int24 liqTick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = p.getReserves();
        liqTick_ = isToken0
            ? p.calcTickAtPrice((r1 * 1e18) / r0, p.getInterestMultiplier0(), p.previewYieldAccumulator(true), true)
            : p.calcTickAtPrice((r0 * 1e18) / r1, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true);
        liqTick_ += p.getTickBuffer() + offset;
    }

    function _borrowParams(bool isToken0, uint128 amount, int24 liqTick)
        internal
        view
        returns (BorrowParams memory params_)
    {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _borrowAt(bool isToken0, uint128 amount, int16 offset) internal returns (LoanId id_) {
        BorrowParams memory params = _borrowParams(isToken0, amount, _liqTick(isToken0, offset));
        vm.prank(borrower);
        (id_,) = pair.borrowTracked(params);
    }

    function _maxBorrow(int24 tick, bool isToken0) internal view returns (uint128 max_) {
        (uint256 onTick, uint256 inRange) = p.getAvailableBorrow(tick, isToken0);
        max_ = uint128(FixedPointMathLib.min(onTick, inRange));
    }

    function _setHints(address forPair, IUniPoolCapacityModelCurve.CapacityHint[] memory hints) internal {
        vm.prank(borrower);
        model.setCapacityHints(forPair, hints);
    }

    /// @dev The exact context the pair builds for a borrow at `tick`: a spy model reverts with it, the real model
    /// comes back.
    function _borrowCtx(bool isToken0, int24 tick) internal returns (ICapacityModel.BorrowCapacityContext memory ctx) {
        uint256 snap = vm.snapshotState();
        _spyOn(tick);
        vm.prank(borrower);
        try pair.borrow(_borrowParams(isToken0, 1e18, tick)) returns (LoanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            revert("the spy did not capture the borrow");
        } catch (bytes memory ret) {
            ctx = _decodeBorrow(ret);
        }
        vm.revertToState(snap);
    }

    function _moveCtx(LoanId loanId, int24 tick) internal returns (ICapacityModel.BorrowCapacityContext memory ctx) {
        uint256 snap = vm.snapshotState();
        _spyOn(tick);
        vm.prank(borrower);
        MoveLoanTickParams memory lbMove2 = _moveParams(loanId, tick);
        try pair.moveLoanTick(lbMove2, LoanBook.batchOf(address(pair), lbMove2.loanId)) returns (
            uint128, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            revert("the spy did not capture the move");
        } catch (bytes memory ret) {
            ctx = _decodeBorrow(ret);
        }
        vm.revertToState(snap);
    }

    function _orderCtx(bool inputIsToken0, int24 tick)
        internal
        returns (ICapacityModel.OrderCapacityContext memory ctx)
    {
        uint256 snap = vm.snapshotState();
        _spyOn(tick);
        vm.prank(maker);
        try pair.placeOrder(inputIsToken0, tick, 1e18, true, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            revert("the spy did not capture the placement");
        } catch (bytes memory ret) {
            assertEq(bytes4(ret), CapacityContextSpy.CapturedOrder.selector, "spy capture");
            ctx = abi.decode(_tail(ret), (ICapacityModel.OrderCapacityContext));
        }
        vm.revertToState(snap);
    }

    function _spyOn(int24 captureTick) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setCapacityModel(address(new CapacityContextSpy(captureTick)), pairs);
    }

    function _decodeBorrow(bytes memory ret) internal pure returns (ICapacityModel.BorrowCapacityContext memory ctx) {
        assertEq(bytes4(ret), CapacityContextSpy.CapturedBorrow.selector, "spy capture");
        ctx = abi.decode(_tail(ret), (ICapacityModel.BorrowCapacityContext));
    }

    function _tail(bytes memory ret) internal pure returns (bytes memory tail_) {
        tail_ = new bytes(ret.length - 4);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = ret[i + 4];
        }
    }

    /// @dev One hint per loan tick, each recorded on the pair's context re-aimed at that tick (its range truncated
    /// at the lending frontier as the pair truncates it).
    function _borrowHints(ICapacityModel.BorrowCapacityContext memory ctx, int24[] memory ticks)
        internal
        view
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(ticks[i], OnePercentGrid.GRID);
            if (ctx.currentTick + 1 > lower) lower = ctx.currentTick + 1;
            (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (ticks[i], lower, upper);
            hints_[i] = IUniPoolCapacityModelCurve.CapacityHint({
                isOrder: false, isToken0: ctx.isToken0, tick: ticks[i], legs: model.curveBorrowHints(ctx)
            });
        }
    }

    function _one(int24 tick) internal pure returns (int24[] memory ticks_) {
        ticks_ = new int24[](1);
        ticks_[0] = tick;
    }

    function _moveParams(LoanId loanId, int24 tick) internal view returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: borrower, callbackData: ""
        });
    }

    function _book(LoanId id) internal view returns (bytes memory book_) {
        LoanInfo memory info = p.getLoan(id);
        (uint256 r0, uint256 r1) = p.getReserves();
        book_ = abi.encode(info.tick, info.amount, info.collateral, info.scaledDebt, r0, r1);
    }

    // ------------------------------------------------------------------ tests

    function test_borrow_theMaxPreviewBorrowsHintedAndUnhinted_oneMoreReverts() public {
        int24 tick = _liqTick(true, 60);
        uint128 max = _maxBorrow(tick, true);
        assertGt(max, 0, "the tick has capacity");
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(_borrowCtx(true, tick), _one(tick));

        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (LoanId unhinted,) = pair.borrowTracked(_borrowParams(true, max, tick));
        bytes memory unhintedBook = _book(unhinted);
        vm.revertToState(snap);

        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, true, tick, max + 1, max)
        );
        pair.borrow(_borrowParams(true, max + 1, tick));

        _setHints(address(pair), hints);
        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, true, tick, max + 1, max)
        );
        pair.borrow(_borrowParams(true, max + 1, tick));

        vm.prank(borrower);
        (LoanId hinted,) = pair.borrowTracked(_borrowParams(true, max, tick));
        assertEq(_book(hinted), unhintedBook, "the hinted MAX borrow books exactly the unhinted one");
    }

    function test_borrow_token1Side_hintedBooksTheUnhintedLoan() public {
        int24 tick = _liqTick(false, 45);
        uint128 max = _maxBorrow(tick, false);
        assertGt(max, 0, "the tick has capacity");
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(_borrowCtx(false, tick), _one(tick));

        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (LoanId unhinted,) = pair.borrowTracked(_borrowParams(false, max, tick));
        bytes memory unhintedBook = _book(unhinted);
        vm.revertToState(snap);

        _setHints(address(pair), hints);
        vm.prank(borrower);
        (LoanId hinted,) = pair.borrowTracked(_borrowParams(false, max, tick));
        assertEq(_book(hinted), unhintedBook, "the hinted token1 borrow books exactly the unhinted one");
    }

    function test_borrowMultiple_oneHintPerLoan_booksTheUnhintedLoans() public {
        int24 first = _liqTick(true, 60);
        int24[] memory ticks = new int24[](6);
        LoanParams[] memory loans = new LoanParams[](6);
        for (uint256 i; i < 6; ++i) {
            // the front's shape: three adjacent ticks per range, the next range ten ticks up
            ticks[i] = first + int24(int256((i / 3) * 10 + (i % 3)));
            loans[i] = LoanParams({ amountOut: 300e18, liquidationTick: ticks[i], maxCollateralIn: type(uint128).max });
        }
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(_borrowCtx(true, first), ticks);

        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (LoanId[] memory unhinted,) = pair.borrowTracked(params);
        bytes[] memory books = new bytes[](6);
        for (uint256 i; i < 6; ++i) {
            books[i] = _book(unhinted[i]);
        }
        vm.revertToState(snap);

        _setHints(address(pair), hints);
        vm.prank(borrower);
        (LoanId[] memory hinted,) = pair.borrowTracked(params);
        for (uint256 i; i < 6; ++i) {
            assertEq(_book(hinted[i]), books[i], "every hinted loan books exactly its unhinted twin");
        }
    }

    function test_moveLoanTick_hintedMovesExactlyAsUnhinted() public {
        LoanId loan = _borrowAt(true, 1500e18, 50);
        int24 destination = p.getLoan(loan).tick + 10;
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
            _borrowHints(_moveCtx(loan, destination), _one(destination));

        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        uint128 unhintedCollateral = pair.moveLoanTick(_moveParams(loan, destination));
        bytes memory unhintedBook = _book(loan);
        vm.revertToState(snap);

        _setHints(address(pair), hints);
        vm.prank(borrower);
        uint128 hintedCollateral = pair.moveLoanTick(_moveParams(loan, destination));
        assertEq(hintedCollateral, unhintedCollateral, "the hinted move asks the same collateral");
        assertEq(_book(loan), unhintedBook, "and leaves the same loan");
    }

    function test_placeOrder_lent_theMaxPreviewRestsHintedAndUnhinted_aNotchMoreReverts() public {
        // the fixture's caps let the global lend budget bind first; the default caps let the tick leg bind
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setMaxBorrowPerTickAndRange(2000, 5250, pairs);
        int24 tick = _spotTick() - 3;
        (uint256 onTick, uint256 inRange) = p.getAvailableLentOrder(tick, true);
        uint128 max = uint128(FixedPointMathLib.min(onTick, inRange));
        assertGt(max, 0, "the tick has lent capacity");
        ICapacityModel.OrderCapacityContext memory ctx = _orderCtx(true, tick);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints[0] = IUniPoolCapacityModelCurve.CapacityHint({
            isOrder: true, isToken0: true, tick: tick, legs: model.curveOrderHints(ctx)
        });

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        (uint256 unhinted,) = pair.placeOrderTracked(true, tick, max, true, address(0));
        bytes memory unhintedOrder = abi.encode(p.getOrder(unhinted));
        vm.revertToState(snap);

        // the lent image is floored, so the first amount past the MAX that cannot rest is a notch above it
        uint128 over = max + max / 1000 + 1;
        vm.prank(maker);
        vm.expectPartialRevert(IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector);
        pair.placeOrderTracked(true, tick, over, true, address(0));

        vm.prank(maker);
        model.setCapacityHints(address(pair), hints);
        vm.prank(maker);
        vm.expectPartialRevert(IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector);
        pair.placeOrderTracked(true, tick, over, true, address(0));

        vm.prank(maker);
        (uint256 hinted,) = pair.placeOrderTracked(true, tick, max, true, address(0));
        assertEq(abi.encode(p.getOrder(hinted)), unhintedOrder, "the hinted MAX placement rests the unhinted one");
    }

    function test_borrow_aStaleOrGarbageOrMisroutedHintLeavesTheSearch() public {
        int24 tick = _liqTick(true, 60);
        uint128 max = _maxBorrow(tick, true);
        ICapacityModel.BorrowCapacityContext memory ctx = _borrowCtx(true, tick);
        IUniPoolCapacityModelCurve.CapacityHint[] memory fresh = _borrowHints(ctx, _one(tick));
        bytes memory unhintedBook = _unhintedBook(tick, max);

        // stale: recorded on targets a day of interest away
        ctx.interestMultiplier = ctx.interestMultiplier + ctx.interestMultiplier / 1000;
        IUniPoolCapacityModelCurve.CapacityHint[] memory stale = _borrowHints(ctx, _one(tick));
        assertNotEq(stale[0].legs, fresh[0].legs, "the stale hint differs");
        _assertHintedBooks(address(pair), stale, tick, max, unhintedBook);
        // garbage: every lane off the lattice
        stale[0].legs = uint256(keccak256("garbage"));
        _assertHintedBooks(address(pair), stale, tick, max, unhintedBook);
        // misrouted: a fresh hint stored for another pair
        _assertHintedBooks(address(0xDEAD), fresh, tick, max, unhintedBook);
    }

    function _unhintedBook(int24 tick, uint128 amount) internal returns (bytes memory book_) {
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (LoanId id,) = pair.borrowTracked(_borrowParams(true, amount, tick));
        book_ = _book(id);
        vm.revertToState(snap);
    }

    function _assertHintedBooks(
        address forPair,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        int24 tick,
        uint128 amount,
        bytes memory expected
    ) internal {
        uint256 snap = vm.snapshotState();
        _setHints(forPair, hints);
        vm.prank(borrower);
        (LoanId id,) = pair.borrowTracked(_borrowParams(true, amount, tick));
        assertEq(_book(id), expected, "the search answers, the MAX still borrows");
        vm.revertToState(snap);
    }

    /// forge-config: default.isolate = false
    function test_borrow_aStoredHintLeavesThePreviewExact_theMaxBorrowsAndOneMoreRevertsAsUnhinted() public {
        int24 tick = _liqTick(true, 60);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(_borrowCtx(true, tick), _one(tick));
        uint256[3] memory delays = [uint256(12), 2 hours, 30 days];
        for (uint256 i; i < delays.length; ++i) {
            uint256 snap = vm.snapshotState();
            vm.warp(vm.getBlockTimestamp() + delays[i]);
            vm.roll(vm.getBlockNumber() + delays[i] / 12);
            uint128 unhintedMax = _maxBorrow(tick, true);
            bytes memory unhintedBook = _unhintedBook(tick, unhintedMax);
            _setHints(address(pair), hints);
            assertEq(_maxBorrow(tick, true), unhintedMax, "the preview never reads a stored hint");
            vm.prank(borrower);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, true, tick, unhintedMax + 1, unhintedMax
                )
            );
            pair.borrow(_borrowParams(true, unhintedMax + 1, tick));
            vm.prank(borrower);
            (LoanId id,) = pair.borrowTracked(_borrowParams(true, unhintedMax, tick));
            assertEq(_book(id), unhintedBook, "the hinted MAX books the unhinted MAX");
            vm.revertToState(snap);
        }
    }
}
