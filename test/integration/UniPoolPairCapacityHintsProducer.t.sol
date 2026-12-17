// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std-1.11.0/console.sol";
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
import { CapacityContextSpy } from "../utils/CapacityContextSpy.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @dev A client's capacity-hint producer, run here with the cheats that stand in for an `eth_call` state override:
/// the capacity model's code is replaced by a nine-byte spy that reverts with its calldata, so the pair's own
/// `getAvailableBorrow` / `getAvailableLentOrder` views hand back the exact `grossBorrowCapacity` /
/// `grossOrderCapacity` query they build, which the real model's `curveBorrowHints` / `curveOrderHints` turn into
/// hints. The hints so produced certify on every leg of the execution they serve and book what the unhinted call
/// books.
contract UniPoolPairCapacityHintsProducerTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    /// @dev `calldatacopy(0, 0, calldatasize()); revert(0, calldatasize())`.
    bytes internal constant SPY_CODE = hex"366000600037366000fd";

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

    // ------------------------------------------------------------------ the recipe

    /// @dev The client's capture: the model's code replaced by the spy for one `eth_call` of a view, the revert data
    /// being the query the pair built. The cheats play the state override; the code is put back.
    function _capture(bytes memory viewCall) internal returns (bytes memory query_) {
        assertEq(address(p.getCapacityModel()), address(model), "the pair names the capacity model");
        bytes memory code = address(model).code;
        vm.etch(address(model), SPY_CODE);
        (bool ok, bytes memory ret) = address(pair).staticcall(viewCall);
        vm.etch(address(model), code);
        assertFalse(ok, "the spy reverts the view");
        query_ = ret;
    }

    function _borrowQuery(int24 tick, bool isToken0)
        internal
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        bytes memory query = _capture(abi.encodeCall(p.getAvailableBorrow, (tick, isToken0)));
        assertEq(bytes4(query), ICapacityModel.grossBorrowCapacity.selector, "a borrow query");
        ctx_ = abi.decode(_tail(query), (ICapacityModel.BorrowCapacityContext));
    }

    function _orderQuery(int24 tick, bool inputIsToken0)
        internal
        returns (ICapacityModel.OrderCapacityContext memory ctx_)
    {
        bytes memory query = _capture(abi.encodeCall(p.getAvailableLentOrder, (tick, inputIsToken0)));
        assertEq(bytes4(query), ICapacityModel.grossOrderCapacity.selector, "an order query");
        ctx_ = abi.decode(_tail(query), (ICapacityModel.OrderCapacityContext));
    }

    /// @dev One hint per tick, each from its own view capture: what a client sends with a multi-loan borrow.
    function _produceBorrowHints(int24[] memory ticks, bool isToken0)
        internal
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            hints_[i] = IUniPoolCapacityModelCurve.CapacityHint({
                isOrder: false,
                isToken0: isToken0,
                tick: ticks[i],
                legs: model.curveBorrowHints(_borrowQuery(ticks[i], isToken0))
            });
        }
    }

    function _assertLowerBound(uint256 hintedTick, uint256 hintedRange, uint256 tickCap, uint256 rangeCap)
        internal
        pure
    {
        assertLe(hintedTick, tickCap, "the hinted tick cap never above the unhinted one");
        assertLe(hintedRange, rangeCap, "the hinted range cap never above the unhinted one");
        assertGt(hintedTick, tickCap - tickCap / 100, "within a hundredth of it");
    }

    // ------------------------------------------------------------------ tests

    function test_producer_theViewCaptureIsTheQueryTheBorrowPrices() public {
        int24 tick = _liqTick(true, 60);
        ICapacityModel.BorrowCapacityContext memory fromView = _borrowQuery(tick, true);
        ICapacityModel.BorrowCapacityContext memory fromBorrow = _executionCtx(_single(tick, true, 1e18), tick);

        assertEq(fromView.tick, tick, "the view queries the tick asked");
        assertTrue(fromView.isToken0, "and the side asked");
        assertEq(
            keccak256(abi.encode(fromView)), keccak256(abi.encode(fromBorrow)), "the view builds the borrow's query"
        );
    }

    function test_producer_viewHintsCertifyOnEveryLegOfTheBatchAndBookTheUnhintedLoans() public {
        int24[] memory ticks = _frontTicks(9, _liqTick(true, 60));
        BorrowMultipleParams memory params = _multi(ticks, 300e18);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _produceBorrowHints(ticks, true);

        for (uint256 i; i < ticks.length; ++i) {
            ICapacityModel.BorrowCapacityContext memory ctx = _executionCtx(params, ticks[i]);
            (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctx);
            (uint256 hintedTick, uint256 hintedRange) = model.curveBorrowCapacitiesHinted(ctx, hints[i].legs);
            _assertLowerBound(hintedTick, hintedRange, tickCap, rangeCap);
        }

        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (LoanId[] memory unhinted,) = pair.borrowTracked(params);
        bytes memory books = _books(unhinted);
        vm.revertToState(snap);

        vm.prank(borrower);
        model.setCapacityHints(address(pair), hints);
        vm.prank(borrower);
        (LoanId[] memory hinted,) = pair.borrowTracked(params);
        assertEq(_books(hinted), books, "the hinted batch books the unhinted loans");
    }

    function test_producer_viewHintsBorrowTheMaxAndRefuseOneMore() public {
        int24 tick = _liqTick(true, 60);
        uint128 max = _maxBorrow(tick, true);
        assertGt(max, 0, "the tick has capacity");
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _produceBorrowHints(_one(tick), true);

        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (LoanId[] memory unhinted,) = pair.borrowTracked(_single(tick, true, max));
        bytes memory book = _book(unhinted[0]);
        vm.revertToState(snap);

        vm.prank(borrower);
        model.setCapacityHints(address(pair), hints);
        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, true, tick, max + 1, max)
        );
        pair.borrow(_single(tick, true, max + 1));

        vm.prank(borrower);
        (LoanId[] memory hinted,) = pair.borrowTracked(_single(tick, true, max));
        assertEq(_book(hinted[0]), book, "the hinted MAX borrow books the unhinted one");
    }

    function test_producer_viewHintsServeTheOtherSideAndAMove() public {
        int24 tick = _liqTick(false, 45);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _produceBorrowHints(_one(tick), false);
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (LoanId[] memory unhinted,) = pair.borrowTracked(_single(tick, false, 700e18));
        bytes memory book = _book(unhinted[0]);
        vm.revertToState(snap);
        vm.prank(borrower);
        model.setCapacityHints(address(pair), hints);
        vm.prank(borrower);
        (LoanId[] memory hinted,) = pair.borrowTracked(_single(tick, false, 700e18));
        assertEq(_book(hinted[0]), book, "the hinted token1 borrow books the unhinted one");

        LoanId loan = _borrowAt(true, 1500e18, 50);
        int24 destination = p.getLoan(loan).tick + 10;
        hints = _produceBorrowHints(_one(destination), true);
        snap = vm.snapshotState();
        vm.prank(borrower);
        uint128 unhintedCollateral = pair.moveLoanTick(_move(loan, destination));
        book = _book(loan);
        vm.revertToState(snap);
        vm.prank(borrower);
        model.setCapacityHints(address(pair), hints);
        vm.prank(borrower);
        assertEq(pair.moveLoanTick(_move(loan, destination)), unhintedCollateral, "the hinted move asks the same");
        assertEq(_book(loan), book, "and leaves the same loan");
    }

    function test_producer_viewHintsRestTheMaxLentOrder() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setMaxBorrowPerTickAndRange(2000, 5250, pairs);
        int24 tick = _spotTick() - 3;
        (uint256 onTick, uint256 inRange) = p.getAvailableLentOrder(tick, true);
        uint128 max = uint128(FixedPointMathLib.min(onTick, inRange));
        assertGt(max, 0, "the tick has lent capacity");
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints[0] = IUniPoolCapacityModelCurve.CapacityHint({
            isOrder: true, isToken0: true, tick: tick, legs: model.curveOrderHints(_orderQuery(tick, true))
        });

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        (uint256 unhinted,) = pair.placeOrderTracked(true, tick, max, true, address(0));
        bytes memory order = abi.encode(p.getOrder(unhinted));
        vm.revertToState(snap);

        vm.prank(maker);
        model.setCapacityHints(address(pair), hints);
        uint128 over = max + max / 1000 + 1;
        vm.prank(maker);
        vm.expectPartialRevert(IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector);
        pair.placeOrderTracked(true, tick, over, true, address(0));
        vm.prank(maker);
        (uint256 hinted,) = pair.placeOrderTracked(true, tick, max, true, address(0));
        assertEq(abi.encode(p.getOrder(hinted)), order, "the hinted MAX placement rests the unhinted one");
    }

    /// @dev Reference vectors for clients: a capture, the hint call the model answers it with and its
    /// answer, on both sides, a tick in a frontier-truncated range, a move and a lent order. Each hint certifies on
    /// the query it was read from. Printed with `-vv`.
    function test_producer_theSdkVectorsCertify() public {
        int24 first = _liqTick(true, 60);
        int24[] memory borrowTicks = new int24[](3);
        (borrowTicks[0], borrowTicks[1], borrowTicks[2]) = (first, first + 10, _liqTick(true, 3));
        string[3] memory labels = ["token0 tick", "token0 next range", "token0 truncated range"];
        for (uint256 i; i < 3; ++i) {
            _logBorrowVector(labels[i], borrowTicks[i], true);
        }
        _logBorrowVector("token1 tick", _liqTick(false, 45), false);
        LoanId loan = _borrowAt(true, 1500e18, 50);
        _logBorrowVector("move destination", p.getLoan(loan).tick + 10, true);
        _logOrderVector("token0 lent order", _spotTick() - 3, true);
        _logOrderVector("token1 lent order", _spotTick() + 3, false);
    }

    function _logBorrowVector(string memory label, int24 tick, bool isToken0) internal {
        bytes memory capture = _capture(abi.encodeCall(p.getAvailableBorrow, (tick, isToken0)));
        ICapacityModel.BorrowCapacityContext memory ctx =
            abi.decode(_tail(capture), (ICapacityModel.BorrowCapacityContext));
        uint256 legs = model.curveBorrowHints(ctx);
        (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctx);
        (uint256 hintedTick, uint256 hintedRange) = model.curveBorrowCapacitiesHinted(ctx, legs);
        _assertLowerBound(hintedTick, hintedRange, tickCap, rangeCap);
        _logVector(label, false, isToken0, tick, capture, abi.encodeCall(model.curveBorrowHints, (ctx)), legs);
    }

    function _logOrderVector(string memory label, int24 tick, bool inputIsToken0) internal {
        bytes memory capture = _capture(abi.encodeCall(p.getAvailableLentOrder, (tick, inputIsToken0)));
        ICapacityModel.OrderCapacityContext memory ctx =
            abi.decode(_tail(capture), (ICapacityModel.OrderCapacityContext));
        uint256 legs = model.curveOrderHints(ctx);
        (uint256 tickCap, uint256 rangeCap) = model.curveOrderCapacities(ctx);
        (uint256 hintedTick, uint256 hintedRange) = model.curveOrderCapacitiesHinted(ctx, legs);
        _assertLowerBound(hintedTick, hintedRange, tickCap, rangeCap);
        _logVector(label, true, inputIsToken0, tick, capture, abi.encodeCall(model.curveOrderHints, (ctx)), legs);
    }

    function _logVector(
        string memory label,
        bool isOrder,
        bool isToken0,
        int24 tick,
        bytes memory capture,
        bytes memory hintCall,
        uint256 legs
    ) internal pure {
        console.log(
            string.concat(
                "VECTOR|",
                label,
                "|",
                vm.toString(isOrder),
                "|",
                vm.toString(isToken0),
                "|",
                vm.toString(tick),
                "|",
                vm.toString(capture),
                "|",
                vm.toString(hintCall),
                "|",
                vm.toString(legs)
            )
        );
    }

    // ------------------------------------------------------------------ helpers

    /// @dev The query leg `tick` of `params` builds at execution: a spy at that tick reverts with it once the legs
    /// before it are booked.
    function _executionCtx(BorrowMultipleParams memory params, int24 tick)
        internal
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        uint256 snap = vm.snapshotState();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setCapacityModel(address(new CapacityContextSpy(tick)), pairs);
        vm.prank(borrower);
        try pair.borrow(params) returns (LoanId[] memory, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            revert("the spy did not capture the borrow");
        } catch (bytes memory ret) {
            assertEq(bytes4(ret), CapacityContextSpy.CapturedBorrow.selector, "spy capture");
            ctx_ = abi.decode(_tail(ret), (ICapacityModel.BorrowCapacityContext));
        }
        vm.revertToState(snap);
    }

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

    function _single(int24 tick, bool isToken0, uint128 amount)
        internal
        view
        returns (BorrowMultipleParams memory params_)
    {
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        params_ = BorrowMultipleParams({
            isToken0: isToken0, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
    }

    function _multi(int24[] memory ticks, uint128 amount) internal view returns (BorrowMultipleParams memory params_) {
        LoanParams[] memory loans = new LoanParams[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            loans[i] = LoanParams({ amountOut: amount, liquidationTick: ticks[i], maxCollateralIn: type(uint128).max });
        }
        params_ = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
    }

    /// @dev The front's shape: three adjacent ticks per range, the next range ten ticks up.
    function _frontTicks(uint256 n, int24 first) internal pure returns (int24[] memory ticks_) {
        ticks_ = new int24[](n);
        for (uint256 i; i < n; ++i) {
            ticks_[i] = first + int24(int256((i / 3) * 10 + (i % 3)));
        }
    }

    function _borrowAt(bool isToken0, uint128 amount, int16 offset) internal returns (LoanId id_) {
        BorrowParams memory params = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: amount, liquidationTick: _liqTick(isToken0, offset), maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        (id_,) = pair.borrowTracked(params);
    }

    function _maxBorrow(int24 tick, bool isToken0) internal view returns (uint128 max_) {
        (uint256 onTick, uint256 inRange) = p.getAvailableBorrow(tick, isToken0);
        max_ = uint128(FixedPointMathLib.min(onTick, inRange));
    }

    function _move(LoanId loanId, int24 tick) internal view returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: borrower, callbackData: ""
        });
    }

    function _one(int24 tick) internal pure returns (int24[] memory ticks_) {
        ticks_ = new int24[](1);
        ticks_[0] = tick;
    }

    function _book(LoanId id) internal view returns (bytes memory book_) {
        LoanInfo memory info = p.getLoan(id);
        (uint256 r0, uint256 r1) = p.getReserves();
        book_ = abi.encode(info.tick, info.amount, info.collateral, info.scaledDebt, r0, r1);
    }

    function _books(LoanId[] memory ids) internal view returns (bytes memory books_) {
        for (uint256 i; i < ids.length; ++i) {
            books_ = abi.encodePacked(books_, _book(ids[i]));
        }
    }

    function _tail(bytes memory ret) internal pure returns (bytes memory tail_) {
        tail_ = new bytes(ret.length - 4);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = ret[i + 4];
        }
    }
}
