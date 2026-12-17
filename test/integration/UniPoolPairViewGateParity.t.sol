// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD as WAD_ } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { PreviewBudgetFixture, PreviewBudgetHarness } from "./UniPoolPairViewCascadeAdversarial.t.sol";
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for PreviewBudgetHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

/// @title Every availability view against the gate that executes it, with the cascade the gate settles left standing.
/// @notice The oracle is the gate: either the door itself, bisected by snapshot/revert, or — for a view that quotes
/// a slice rather than a size — the production operand the gate reads, evaluated after exactly one preamble. No
/// assertion re-derives a production formula, and every probe asserts the gate actually bound.
abstract contract ViewGateParityBase is PreviewBudgetFixture {
    using FixedPointMathLib for uint256;

    address internal maker = address(0x9A4E);

    function _onePreamble() internal {
        pair.distributeProtocolFees();
    }

    function _assertCascadeIsPending(string memory where) internal view {
        (uint256 previewed0, uint256 previewed1) = _v().previewReserves();
        assertTrue(
            previewed0 != pair.ledger0().pricingReserve || previewed1 != pair.ledger1().pricingReserve,
            string.concat("setup: no liquidation cascade is pending @", where)
        );
    }

    function _tickTheDoorWillJudge(int16 margin) internal returns (int24 tick_) {
        uint256 snap = vm.snapshotState();
        _onePreamble();
        (uint256 r0, uint256 r1) = _v().getReserves();
        tick_ = _v()
            .calcTickAtPrice((r1 * WAD_) / r0, _v().getInterestMultiplier0(), _v().previewYieldAccumulator(true), true)
        + _v().getTickBuffer() + margin;
        vm.revertToState(snap);
    }

    function _borrowTakes(int24 tick, uint256 amount) internal returns (bool ok_) {
        if (amount == 0 || amount > type(uint128).max) return false;
        uint256 snap = vm.snapshotState();
        token1.mint(borrower, 1_000_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        ) returns (
            LoanId, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            ok_ = true;
        } catch {
            ok_ = false;
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _doorMaxBorrow(int24 tick, uint256 hi) internal returns (uint256 max_) {
        if (hi == 0 || _borrowTakes(tick, hi)) return hi;
        uint256 lo = 1;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_borrowTakes(tick, mid)) lo = mid + 1;
            else hi = mid;
        }
        max_ = lo - 1;
    }

    function _placeLentVerdict(bool inputIsToken0, int24 tick, uint256 amount)
        internal
        returns (bool ok_, bytes4 selector_)
    {
        if (amount == 0 || amount > type(uint128).max) return (false, bytes4(0));
        MockERC20 input = inputIsToken0 ? token0 : token1;
        uint256 snap = vm.snapshotState();
        input.mint(maker, amount);
        vm.startPrank(maker);
        input.approve(address(pair), type(uint256).max);
        try pair.placeOrder(inputIsToken0, tick, uint128(amount), true, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            ok_ = true;
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
        vm.stopPrank();
        if (ok_) _check("lent placement / after the door took it");
        vm.revertToState(snap);
    }

    function _placeLentTakes(bool inputIsToken0, int24 tick, uint256 amount) internal returns (bool ok_) {
        (ok_,) = _placeLentVerdict(inputIsToken0, tick, amount);
    }

    function _doorMaxLentOrder(bool inputIsToken0, int24 tick, uint256 hi) internal returns (uint256 max_) {
        if (hi == 0 || _placeLentTakes(inputIsToken0, tick, hi)) return hi;
        uint256 lo = 1;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_placeLentTakes(inputIsToken0, tick, mid)) lo = mid + 1;
            else hi = mid;
        }
        max_ = lo - 1;
    }

    function _postPreambleSpot() internal returns (uint256 spot_) {
        uint256 snap = vm.snapshotState();
        _onePreamble();
        spot_ = pair.spotWad();
        vm.revertToState(snap);
    }

    function _restingOrderTick(int16 above) internal returns (int24 tick_) {
        tick_ = _v().calcTickAtPrice(_postPreambleSpot(), RAY, RAY, true) + above;
    }

    function _supplyIndex(bool isToken0) internal view returns (uint256 index_) {
        index_ = isToken0 ? pair.ledger0().supplyIndex : pair.ledger1().supplyIndex;
    }

    function _minTokenAmount(bool isToken0) internal view returns (uint256 min_) {
        (uint128 min0, uint128 min1) = _v().getMinTokenAmounts();
        min_ = isToken0 ? min0 : min1;
    }

    function _assertTraversedTickQuotesNothingAndIsRefused(bool inputIsToken0, int24 tick, uint256 onTick) internal {
        assertEq(onTick, 0, "the tick leg quotes capacity on a tick traversed at the post-preamble spot");
        (bool ok, bytes4 selector) = _placeLentVerdict(inputIsToken0, tick, 1e18);
        assertFalse(ok, "placeOrder took a lent order on a traversed tick");
        assertTrue(
            selector == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                || selector == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector,
            "a traversed tick was refused by a gate other than the crossing or the zero-proceeds one"
        );
    }

    function _assertQuotedSizeIsPlaceable(bool inputIsToken0, int24 tick, uint256 quoted, uint256 sizeSeed) internal {
        uint256 floor = _minTokenAmount(inputIsToken0);
        if (quoted < floor) return;
        (bool ok, bytes4 selector) = _placeLentVerdict(inputIsToken0, tick, bound(sizeSeed, floor, quoted));
        assertTrue(
            selector != IUniPoolPairCore.UniPoolPairOrderWouldCross.selector,
            "placeOrder refused as crossed a tick the view quotes"
        );
        assertTrue(
            ok
                || (selector == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    && _supplyIndex(inputIsToken0) != RAY),
            "placeOrder refused a size the view admits"
        );
    }

    function _assertLentQuoteReadsZeroExactlyWherePlaceOrderCrosses(bool inputIsToken0) internal {
        _setLendFactors(500);
        _seedUnderwaterToken0Backlog(8);
        _assertCascadeIsPending("lent-order-cross");
        _check("lent-order-cross / before the preamble");

        int24 spotTick = _restingOrderTick(0);
        int24 restingAtSpot = type(int24).min;
        int24 crossedAtSpot = type(int24).min;
        uint256 transitions;
        bool previousCrossed;
        for (int24 tick = spotTick - 6; tick <= spotTick + 6; ++tick) {
            (uint256 onTick, uint256 inRange) = _v().getAvailableLentOrder(tick, inputIsToken0);
            uint256 quoted = FixedPointMathLib.min(onTick, inRange);
            (bool ok, bytes4 selector) = _placeLentVerdict(inputIsToken0, tick, FixedPointMathLib.max(quoted, 1e18));
            bool crossed = selector == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector;
            if (tick != spotTick - 6 && crossed != previousCrossed) ++transitions;
            previousCrossed = crossed;
            if (crossed) {
                assertEq(onTick, 0, "the tick leg quotes capacity on a tick placeOrder refuses as crossed");
                assertGt(inRange, 0, "the range leg stopped pricing the containing range of a crossed tick");
                if (!inputIsToken0 || crossedAtSpot == type(int24).min) crossedAtSpot = tick;
            } else {
                assertGt(onTick, 0, "setup: a resting tick near the spot quotes nothing, the probe is vacuous");
                assertTrue(ok, "placeOrder refused the quote on a resting tick");
                if (inputIsToken0 || restingAtSpot == type(int24).min) restingAtSpot = tick;
            }
        }
        assertEq(transitions, 1, "the crossed ticks are not one contiguous run on the traversed side");
        assertEq(
            crossedAtSpot,
            inputIsToken0 ? restingAtSpot + 1 : restingAtSpot - 1,
            "the crossed and resting runs do not meet at the spot"
        );

        (uint256 boundaryOnTick, uint256 boundaryInRange) = _v().getAvailableLentOrder(restingAtSpot, inputIsToken0);
        uint256 boundaryQuote = FixedPointMathLib.min(boundaryOnTick, boundaryInRange);
        uint256 doorMax = _doorMaxLentOrder(inputIsToken0, restingAtSpot, boundaryQuote * 4);
        assertGe(doorMax, boundaryQuote, "the view over-quotes the resting tick right at the spot");
        if (_supplyIndex(inputIsToken0) == RAY) {
            assertEq(doorMax, boundaryQuote, "the view != the size placeOrder accepts right at the spot");
        } else {
            assertLt(
                doorMax - boundaryQuote,
                _supplyIndex(inputIsToken0) / RAY + 1,
                "the view under-quotes the resting tick right at the spot by more than one share"
            );
        }
        _check("lent-order-cross / after the probe");
    }

    function _setLendFactors(uint32 bps) internal {
        vm.startPrank(address(factory));
        pair.setLendFactor(true, bps);
        pair.setLendFactor(false, bps);
        vm.stopPrank();
    }

    function _sellToken1(uint128 amountIn) internal {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _lowestTickTheDoorAccepts() internal returns (int24 tick_) {
        tick_ = _tickTheDoorWillJudge(1);
        // probe at a real loan size: one wei sits under the borrow minimum, so it would never step down
        while (_borrowTakes(tick_ - 1, LOAN)) {
            tick_ -= 1;
        }
    }

    function _borrowRevertSelector(int24 tick, uint256 amount) internal returns (bytes4 selector_) {
        uint256 snap = vm.snapshotState();
        token1.mint(borrower, 1_000_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        ) returns (
            LoanId, uint128, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            selector_ = bytes4(0);
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _tickGateRefuses(int256 tick) internal returns (bool refused_) {
        refused_ = _borrowRevertSelector(int16(tick), LOAN) == IUniPoolPairCore.UniPoolPairInvalidTick.selector;
    }

    function _tickGateFrontier(int24 admitted) internal returns (int256 tick_) {
        int256 lo = OnePercentGrid.MIN_TICK;
        int256 hi = admitted;
        while (lo + 1 < hi) {
            int256 mid = lo + (hi - lo) / 2;
            if (_tickGateRefuses(mid)) lo = mid;
            else hi = mid;
        }
        tick_ = lo;
    }

    function _setBorrowRatios(uint32 tickBps, uint32 rangeBps) internal {
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(tickBps, rangeBps, only);
    }

    function _setTickBuffer(int16 buffer) internal {
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setTickBuffer(buffer, only);
    }

    function _setBorrowLimit(uint16 bps) internal {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(bps);
    }

    function _tightenSideHeadroomTo(uint256 target) internal {
        uint16 lo = 1;
        uint16 hi = 10_000;
        while (lo < hi) {
            uint16 mid = uint16((uint256(lo) + hi) / 2);
            _setBorrowLimit(mid);
            if (pair.committedSideCap(true) < target) lo = mid + 1;
            else hi = mid;
        }
        _setBorrowLimit(lo);
    }

    function _borrowAtTick(int24 tick, uint256 amount) internal {
        token1.mint(borrower, 1_000_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }
}

contract UniPoolPairViewGateParityTest is ViewGateParityBase {
    function test_getSideCap_matchesTheCapTheBorrowGateReads() public {
        _seedUnderwaterToken0Backlog(CAP + 16);
        _assertCascadeIsPending("side-cap");
        _check("side-cap / before the preamble");

        uint256 stale = pair.committedSideCap(true);
        uint256 quoted = _v().getSideCap(true);

        uint256 snap = vm.snapshotState();
        _onePreamble();
        uint256 gate = pair.committedSideCap(true);
        _check("side-cap / after the preamble");
        vm.revertToState(snap);

        assertEq(quoted, gate, "getSideCap != the cap the borrow gate reads after its own preamble");
        assertTrue(stale != gate, "the preamble moved no capacity: the probe is vacuous");
    }

    function test_getAvailableBorrow_matchesWhatBorrowAccepts() public {
        _seedUnderwaterToken0Backlog(8);
        _assertCascadeIsPending("borrow-door");
        _check("borrow-door / before the preamble");

        int24 tick = _tickTheDoorWillJudge(6);
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, true);
        uint256 quoted = FixedPointMathLib.min(onTick, inRange);
        assertGt(quoted, 0, "setup: the quote admits nothing, the boundary probe is vacuous");

        assertEq(quoted, _doorMaxBorrow(tick, quoted * 4), "getAvailableBorrow != the size borrow accepts");
        assertTrue(_borrowTakes(tick, quoted), "borrow refused its own quote");
        assertFalse(_borrowTakes(tick, quoted + 1), "borrow accepted one wei past the quote");
        _check("borrow-door / after the probe");
    }

    function test_getAvailableBorrow_matchesWhatBorrowAcceptsUnderAnAdvancedBand() public {
        _seedUnderwaterToken0Backlog(8);
        _onePreamble();
        // the RANGE leg is the only one the band reaches (it alone is truncated at the liquidation frontier), so
        // starve the range ratio until it, not the per-tick shape, is what a borrow runs into
        _setBorrowRatios(200_000, 1000);
        _sellToken1(400_000e18);
        vm.warp(vm.getBlockTimestamp() + _v().getPriceDecay() + 1);

        (uint256 previewBuy,) = pair.previewedBand();
        (uint256 storedBuy,) = pair.committedBand();
        assertLt(previewBuy, storedBuy, "setup: the advance does not lower the upper anchor, the probe is vacuous");

        // the LOWEST tick the door still admits: the only place its range block can also contain the liquidation
        // frontier, and so the only place the frontier's position is observable at all
        int24 tick = _lowestTickTheDoorAccepts();
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, true);
        assertLt(inRange, onTick, "setup: the range leg does not bind, so the frontier cannot be observed");
        assertGt(inRange, 0, "setup: the quote admits nothing, the boundary probe is vacuous");

        assertEq(inRange, _doorMaxBorrow(tick, inRange * 4), "getAvailableBorrow != the size borrow accepts");
        assertTrue(_borrowTakes(tick, inRange), "borrow refused its own quote");
        assertFalse(_borrowTakes(tick, inRange + 1), "borrow accepted one wei past the quote");
        _check("advanced-band / after the probe");
    }

    function test_getAvailableBorrow_truncatesItsRangeAtTheAdvancedBandsFrontier() public {
        _seedUnderwaterToken0Backlog(8);
        _onePreamble();
        _setBorrowRatios(200_000, 1000);
        // a zero buffer admits the tick right above the liquidation frontier, inside the frontier's own range block:
        // the only place the frontier truncates a range the view still quotes
        _setTickBuffer(0);
        _sellToken1(400_000e18);
        vm.warp(vm.getBlockTimestamp() + _v().getPriceDecay() + 1);

        (uint256 previewBuy,) = pair.previewedBand();
        (uint256 storedBuy,) = pair.committedBand();
        assertLt(previewBuy, storedBuy, "setup: the advance does not lower the upper anchor, the probe is vacuous");

        int24 tick = _lowestTickTheDoorAccepts();
        (int24 lower,) = Ticks._calcTickRangeBounds(tick, OnePercentGrid.GRID);
        assertLt(lower, tick, "setup: the tick opens its range block, so no frontier can fall inside it");
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, true);
        assertLt(inRange, onTick, "setup: the range leg does not bind, so the frontier cannot be observed");
        assertGt(inRange, 0, "setup: the quote admits nothing, the boundary probe is vacuous");

        assertEq(inRange, _doorMaxBorrow(tick, inRange * 4), "getAvailableBorrow != the size borrow accepts");
        assertTrue(_borrowTakes(tick, inRange), "borrow refused its own quote");
        assertFalse(_borrowTakes(tick, inRange + 1), "borrow accepted one wei past the quote");
        _check("frontier-in-block / after the probe");
    }

    function test_getAvailableBorrow_alreadyModelsTheBandAdvanceItsGateRuns() public {
        _seedUnderwaterToken0Backlog(8);
        _onePreamble();
        _setBorrowRatios(200_000, 1000);
        _sellToken1(400_000e18);
        vm.warp(vm.getBlockTimestamp() + _v().getPriceDecay() + 1);

        (uint256 previewBuy,) = pair.previewedBand();
        (uint256 storedBuy,) = pair.committedBand();
        assertLt(previewBuy, storedBuy, "setup: the advance does not lower the upper anchor, the probe is vacuous");

        // sweep the frontier's own neighbourhood: the liquidation frontier the range leg is truncated at sits
        // BELOW every tick `borrow` will judge, so its position is only ever visible from a tick the door itself
        // refuses — the view still answers there, and it must answer what the post-advance state says
        int24 top = _lowestTickTheDoorAccepts();
        bool rangeBinds;
        uint256[] memory before = new uint256[](40);
        for (uint256 i; i < 40; ++i) {
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(top - int16(int256(i)), true);
            before[i] = inRange;
            if (inRange < onTick) rangeBinds = true;
        }
        assertTrue(rangeBinds, "setup: the range leg never binds, so the frontier cannot be observed");

        pair.updateState();
        for (uint256 i; i < 40; ++i) {
            (, uint256 inRange) = _v().getAvailableBorrow(top - int16(int256(i)), true);
            assertEq(before[i], inRange, "the quote moved across the band advance its own gate runs first");
        }
        _check("band-advance / after the probe");
    }

    function test_getAvailableBorrow_isClampedByTheSideGateTheSameCallApplies() public {
        _seedUnderwaterToken0Backlog(8);
        _onePreamble();

        int24 farTick = _tickTheDoorWillJudge(30);
        (uint256 farOnTick, uint256 farInRange) = _v().getAvailableBorrow(farTick, true);
        uint256 taken = FixedPointMathLib.min(farOnTick, farInRange) / 2;
        _borrowAtTick(farTick, taken);
        // shrink the reserve bucket until the side gate, not the tick shape, is the binding one at every tick
        _tightenSideHeadroomTo(taken + 1e15);

        int24 tick = _tickTheDoorWillJudge(45);
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, true);
        uint256 quoted = FixedPointMathLib.min(onTick, inRange);
        assertGt(quoted, 0, "setup: the quote admits nothing, the boundary probe is vacuous");
        assertEq(
            _borrowRevertSelector(tick, quoted + 1),
            IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector,
            "the SIDE gate is not what refuses one past the quote: the clamp probe is vacuous"
        );

        assertEq(quoted, _doorMaxBorrow(tick, quoted * 4), "getAvailableBorrow != the size borrow accepts");
        assertTrue(_borrowTakes(tick, quoted), "borrow refused its own quote");
        _check("side-clamp / after the probe");
    }

    function test_getAvailableBorrow_quotesZeroOnEveryTickTheTickGateRefuses() public {
        _seedUnderwaterToken0Backlog(8);
        _onePreamble();
        _setBorrowRatios(200_000, 1000);
        _sellToken1(400_000e18);
        vm.warp(vm.getBlockTimestamp() + _v().getPriceDecay() + 1);

        (uint256 previewBuy,) = pair.previewedBand();
        (uint256 storedBuy,) = pair.committedBand();
        assertLt(previewBuy, storedBuy, "setup: the advance does not lower the upper anchor, the probe is vacuous");

        int24 top = _lowestTickTheDoorAccepts();
        assertTrue(
            _tickGateRefuses(OnePercentGrid.MIN_TICK), "setup: the tick gate admits MIN_TICK, the search has no floor"
        );
        assertFalse(_tickGateRefuses(top), "setup: the tick gate refuses the search ceiling too, the probe is vacuous");

        int256 frontier = _tickGateFrontier(top);
        assertTrue(_tickGateRefuses(frontier), "the located frontier is not refused by the tick gate");
        assertFalse(_tickGateRefuses(frontier + 1), "the tick above the frontier is still refused: not the boundary");

        for (int256 i; i < 5; ++i) {
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(int16(frontier - i), true);
            assertEq(onTick, 0, "the view quotes per-tick capacity where the tick gate reverts");
            assertEq(inRange, 0, "the view quotes range capacity where the tick gate reverts");
        }
        _check("tick-validity / after the probe");
    }

    function test_getAvailableLentOrder_matchesWhatPlaceOrderAccepts() public {
        _setLendFactors(500);
        _seedUnderwaterToken0Backlog(8);
        _assertCascadeIsPending("lent-order-door");
        assertEq(pair.ledger1().supplyIndex, RAY, "setup: a grown token1 index makes the share quantization fuzzy");
        _check("lent-order-door / before the preamble");

        int24 tick = _restingOrderTick(4);
        (uint256 onTick, uint256 inRange) = _v().getAvailableLentOrder(tick, false);
        uint256 quoted = FixedPointMathLib.min(onTick, inRange);
        assertGt(quoted, 0, "setup: the quote admits nothing, the boundary probe is vacuous");

        assertEq(
            quoted, _doorMaxLentOrder(false, tick, quoted * 4), "getAvailableLentOrder != the size placeOrder accepts"
        );
        assertTrue(_placeLentTakes(false, tick, quoted), "placeOrder refused its own quote");
        assertFalse(_placeLentTakes(false, tick, quoted + 1), "placeOrder accepted one wei past the quote");
        _check("lent-order-door / after the probe");
    }

    function test_getAvailableLentOrder_matchesWhatPlaceOrderAcceptsWhereTheModelBinds() public {
        _setLendFactors(20_000);
        _seedUnderwaterToken0Backlog(8);
        _assertCascadeIsPending("model-bound lent-order-door");
        assertEq(pair.ledger1().supplyIndex, RAY, "setup: a grown token1 index makes the share quantization fuzzy");
        _check("model-bound lent-order-door / before the preamble");

        uint256 snap = vm.snapshotState();
        uint256 previous = type(uint256).max;
        for (int16 above = 4; above <= 9; ++above) {
            vm.revertToState(snap);
            int24 tick = _restingOrderTick(above);
            (uint256 onTick, uint256 inRange) = _v().getAvailableLentOrder(tick, false);
            uint256 quoted = FixedPointMathLib.min(onTick, inRange);
            assertLt(quoted, previous, "setup: a flat quote means the lend budget binds, not the model");
            previous = quoted;
            assertEq(
                quoted,
                _doorMaxLentOrder(false, tick, quoted * 4),
                "getAvailableLentOrder != the size placeOrder accepts"
            );
        }
        _check("model-bound lent-order-door / after the probe");
    }

    function test_getAvailableLentOrder_isClampedByTheGlobalLendBudget() public {
        _setLendFactors(50);
        _seedUnderwaterToken0Backlog(8);
        assertEq(pair.ledger1().supplyIndex, RAY, "setup: a grown token1 index makes the share quantization fuzzy");

        int24 tick = _restingOrderTick(4);
        (uint256 onTick, uint256 inRange) = _v().getAvailableLentOrder(tick, false);
        uint256 quoted = FixedPointMathLib.min(onTick, inRange);
        assertGt(quoted, 0, "setup: the quote admits nothing, the boundary probe is vacuous");

        _setLendFactors(5000);
        (uint256 wideOnTick, uint256 wideInRange) = _v().getAvailableLentOrder(tick, false);
        assertGt(
            FixedPointMathLib.min(wideOnTick, wideInRange),
            quoted,
            "the lend budget never bound: the clamp probe is vacuous"
        );

        _setLendFactors(50);
        assertEq(
            quoted, _doorMaxLentOrder(false, tick, quoted * 4), "getAvailableLentOrder != the size placeOrder accepts"
        );
        assertFalse(
            _placeLentTakes(false, tick, quoted + 1), "placeOrder accepted one wei past the budget-clamped quote"
        );
        _check("lend-budget / after the probe");
    }

    function test_getAvailableLentOrder_token0SellReadsZeroExactlyWherePlaceOrderWouldCross() public {
        _assertLentQuoteReadsZeroExactlyWherePlaceOrderCrosses(true);
    }

    function test_getAvailableLentOrder_token1SellReadsZeroExactlyWherePlaceOrderWouldCross() public {
        _assertLentQuoteReadsZeroExactlyWherePlaceOrderCrosses(false);
    }

    function testFuzz_getAvailableLentOrder_neverQuotesATickPlaceOrderRefusesAsCrossed(
        int16 tickSeed,
        bool inputIsToken0,
        bool nearSpot,
        bool withBacklog,
        uint256 sizeSeed
    ) public {
        _setLendFactors(500);
        if (withBacklog) _seedUnderwaterToken0Backlog(8);
        int24 tick = nearSpot
            ? int16(bound(int256(tickSeed), int256(_restingOrderTick(-8)), int256(_restingOrderTick(8))))
            : int16(bound(int256(tickSeed), int256(OnePercentGrid.MIN_TICK), int256(OnePercentGrid.MAX_TICK) - 1));
        (uint256 onTick, uint256 inRange) = _v().getAvailableLentOrder(tick, inputIsToken0);
        if (pair.isTraversedAt(
                inputIsToken0, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), _postPreambleSpot()
            )) {
            _assertTraversedTickQuotesNothingAndIsRefused(inputIsToken0, tick, onTick);
        } else {
            _assertQuotedSizeIsPlaceable(inputIsToken0, tick, FixedPointMathLib.min(onTick, inRange), sizeSeed);
        }
    }
}

