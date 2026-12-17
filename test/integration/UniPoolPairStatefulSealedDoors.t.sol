// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";

import { BorrowParams, FillTickParams, LoanData, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LoanLists, LoanListsLib } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { SealableMintToken } from "../utils/SealableMintToken.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { ClosedGain, ClosedSystemActions } from "./UniPoolPairStatefulClosedSystem.t.sol";
import { BucketKey, LoanTickKey, UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

struct DoorBalances {
    uint256 pair0;
    uint256 pair1;
    uint256 fee0;
    uint256 fee1;
    uint256 user0;
    uint256 user1;
}

struct DoorReport {
    bool ran;
    int256 moved0;
    int256 moved1;
}

struct OrderExitPick {
    uint256 orderId;
    uint256 amountOut;
    bool inputIsToken0;
    bool isLent;
    bytes batch;
}

abstract contract SealedDoorActions is ClosedSystemActions, IUniPoolFlashBorrower {
    using OrderListsLib for OrderLists;
    using LoanListsLib for LoanLists;

    uint8 internal constant DOOR_SWAP_TOKEN0_OUT = 0;
    uint8 internal constant DOOR_SWAP_TOKEN1_OUT = 1;
    uint8 internal constant DOOR_FILL = 2;
    uint8 internal constant DOOR_PLACE_ORDER = 3;
    uint8 internal constant DOOR_CANCEL_ORDER = 4;
    uint8 internal constant DOOR_COLLECT_ORDER = 5;
    uint8 internal constant DOOR_BORROW = 6;
    uint8 internal constant DOOR_LEND = 7;
    uint8 internal constant DOOR_UNLEND = 8;
    uint8 internal constant NESTABLE_DOORS = 9;
    uint8 internal constant DOOR_PLACE_LENT_ORDER = 9;
    uint8 internal constant DOOR_CANCEL_LENT_ORDER = 10;
    uint8 internal constant DOOR_PLACE_LIQUIDITY = 11;
    uint8 internal constant DOOR_CLOSE_LIQUIDITY = 12;
    uint8 internal constant DOOR_MINT = 13;
    uint8 internal constant DOOR_BURN = 14;

    address internal feeCollectorOfThePair;
    uint8 internal flashDoor;
    uint256 internal flashDoorSeed;
    DoorReport internal flashNested;

    uint256 public swapsAtTheirQuote;
    uint256 public swapQuotesRefusedAsTheSwap;
    uint256 public fillsAtTheirQuote;
    uint256 public fillQuotesRefusedAsTheFill;
    uint256 public refusalsTheQuotesLeaveOut;
    uint256 public tradesLandedOnTheirOwnRepeg;
    uint256 public refusalsAsDocumented;
    uint256 public doorsCheckedAgainstTheirReport;
    uint256 public flashesWithADoorInside;
    uint256 public flashesWhoseDoorRan;
    mapping(uint8 => uint256) public doorRuns;

    function swapAtItsQuote(bool isToken0Out, uint256 amountSeed) external {
        pairViews.stabilize();
        _swapAtItsQuote(isToken0Out, amountSeed);
        _snap();
    }

    function fillAtItsQuote(uint256 bucketSeed, uint256 amountSeed) external {
        pairViews.stabilize();
        _fillAtItsQuote(bucketSeed, amountSeed);
        _snap();
    }

    function placeOrderAsReported(bool inputIsToken0, bool wantsLent, uint256 tickSeed, uint256 amountSeed) external {
        _placeOrderAsReported(inputIsToken0, wantsLent, tickSeed, amountSeed);
        _snap();
    }

    function cancelOrderAsReported(uint256 orderSeed, uint256 amountSeed) external {
        _cancelOrderAsReported(orderSeed, amountSeed);
        _snap();
    }

    function collectOrderAsReported(uint256 orderSeed) external {
        _collectOrderAsReported(orderSeed);
        _snap();
    }

    function borrowAsReported(bool isToken0, uint256 amountSeed, uint256 tickSeed) external {
        _borrowAsReported(isToken0, amountSeed, tickSeed);
        _snap();
    }

    function lendAsReported(bool isToken0, uint256 amountSeed) external {
        _lendAsReported(isToken0, amountSeed);
        _snap();
    }

    function unlendAsReported(bool isToken0, uint256 shareSeed) external {
        _unlendAsReported(isToken0, shareSeed);
        _snap();
    }

    function placeLiquidityAsReported(uint256 tickSeed, uint256 amountSeed) external {
        (bool ok, int24 tick, uint128 amount0, uint128 amount1) = _liquidityDeposit(tickSeed, amountSeed);
        if (!ok) return;
        _placeLiquidityAsReported(tick, amount0, amount1);
        _snap();
    }

    function _placeLiquidityAsReported(int24 tick, uint128 amount0, uint128 amount1) internal {
        DoorBalances memory before = _doorBalances(address(this));
        try pair.placeLiquidity(tick, amount0, amount1, 0, address(0)) returns (
            uint128, uint128 pulled0, uint128 pulled1
        ) {
            assertLe(pulled0, amount0, "the deposit pulled more token0 than offered");
            assertLe(pulled1, amount1, "the deposit pulled more token1 than offered");
            _assertMovedAsReported(before, address(this), int256(uint256(pulled0)), int256(uint256(pulled1)), "deposit");
            _recordLiquidityCell(tick);
            liquidityDeposits++;
        } catch (bytes memory err) {
            _refusedAsDocumented(DOOR_PLACE_LIQUIDITY, err);
        }
    }

    function closeLiquidityAsReported(uint256 actorSeed, uint256 cellSeed, uint256 fractionSeed) external {
        (bool found, address actor, int24 tick,) = _pickLivePosition(actorSeed, cellSeed);
        if (!found) return;
        _closeLiquidityAsReported(actor, tick, fractionSeed % 3 == 0 ? WAD : bound(fractionSeed, 1, WAD));
        _snap();
    }

    function _closeLiquidityAsReported(address actor, int24 tick, uint256 fraction) internal {
        DoorBalances memory before = _doorBalances(actor);
        vm.prank(actor);
        try pair.closeLiquidity(tick, fraction, address(0)) returns (uint256 paid0, uint256 paid1) {
            _assertMovedAsReported(before, actor, -int256(paid0), -int256(paid1), "close of a position");
            liquidityCloses++;
        } catch (bytes memory err) {
            _refusedAsDocumented(DOOR_CLOSE_LIQUIDITY, err);
        }
    }

    function mintAsReported(uint256 amountSeed) external {
        (uint256 basis0, uint256 basis1) = pairViews.previewMintBasis();
        if (basis0 == 0 || basis1 == 0) return;
        uint128 amount0 = uint128(bound(amountSeed, 1e15, basis0 / 5 + 1e15));
        uint128 amount1 = uint128(uint256(amount0) * basis1 / basis0);
        if (amount1 == 0) return;
        DoorBalances memory before = _doorBalances(address(this));
        try pair.mint(amount0, amount1, address(this), "") {
            _assertMovedAsReported(before, address(this), int256(uint256(amount0)), int256(uint256(amount1)), "mint");
            lpMints++;
        } catch (bytes memory err) {
            _refusedAsDocumented(DOOR_MINT, err);
        }
        _snap();
    }

    function burnAsReported(uint256 lpSeed) external {
        uint256 balance = lpOf(address(pair)).balanceOf(address(this));
        if (balance == 0) return;
        DoorBalances memory before = _doorBalances(address(this));
        try pair.burn(bound(lpSeed, 1, balance), address(this)) returns (uint128 paid0, uint128 paid1) {
            _assertMovedAsReported(before, address(this), -int256(uint256(paid0)), -int256(uint256(paid1)), "burn");
            lpBurns++;
        } catch (bytes memory err) {
            _refusedAsDocumented(DOOR_BURN, err);
        }
        _snap();
    }

    function flashWithADoorInside(bool flashToken0, uint256 amountSeed, uint8 door, uint256 seed) external {
        MockERC20 token = flashToken0 ? token0 : token1;
        uint256 cash = token.balanceOf(address(pair));
        if (cash < 4) return;
        uint256 amount = bound(amountSeed, 1, cash / 4);
        pairViews.stabilize();
        _snap();
        flashDoor = door % NESTABLE_DOORS;
        flashDoorSeed = seed;
        delete flashNested;
        DoorBalances memory before = _doorBalances(address(this));
        pair.flashLoan(address(token), amount, abi.encode(before.pair0, before.pair1));
        uint256 fee = pairViews.flashFee(address(token), amount);
        assertEq(fee, 0, "a flash charged a fee");
        _assertMovedAsReported(before, address(this), flashNested.moved0, flashNested.moved1, "flash");
        flashesWithADoorInside++;
        if (flashNested.ran) flashesWhoseDoorRan++;
        _snap();
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256, bytes calldata data) external {
        assertEq(msg.sender, address(pair), "a stranger called the flash callback");
        (uint256 pair0, uint256 pair1) = abi.decode(data, (uint256, uint256));
        bool isToken0 = token == address(token0);
        assertEq(
            token0.balanceOf(address(pair)), isToken0 ? pair0 - amount : pair0, "the principal out moved token0 else"
        );
        assertEq(
            token1.balanceOf(address(pair)), isToken0 ? pair1 : pair1 - amount, "the principal out moved token1 else"
        );
        flashNested = _door(flashDoor, flashDoorSeed);
    }

    function _door(uint8 door, uint256 seed) internal returns (DoorReport memory report_) {
        uint256 word = uint256(keccak256(abi.encode(seed, door)));
        if (door == DOOR_SWAP_TOKEN0_OUT) return _swapAtItsQuote(true, seed);
        if (door == DOOR_SWAP_TOKEN1_OUT) return _swapAtItsQuote(false, seed);
        if (door == DOOR_FILL) return _fillAtItsQuote(seed, word);
        if (door == DOOR_PLACE_ORDER) return _placeOrderAsReported(seed & 1 == 0, seed & 2 == 0, word, seed >> 8);
        if (door == DOOR_CANCEL_ORDER) return _cancelOrderAsReported(seed, word);
        if (door == DOOR_COLLECT_ORDER) return _collectOrderAsReported(seed);
        if (door == DOOR_BORROW) return _borrowAsReported(seed & 1 == 0, word, seed >> 8);
        if (door == DOOR_LEND) return _lendAsReported(seed & 1 == 0, word);
        return _unlendAsReported(seed & 1 == 0, word);
    }

    function _swapAtItsQuote(bool isToken0Out, uint256 amountSeed) internal returns (DoorReport memory report_) {
        uint128 amountIn = _swapAmount(isToken0Out, amountSeed);
        if (amountIn == 0) return report_;
        SwapParams memory params = SwapParams({
            amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
        });
        try pairViews.quoteAmountOut(isToken0Out, amountIn) returns (uint128 quoted, uint256, uint256, uint256) {
            params.amountOut = quoted;
            report_ = _swapQuoted(params, quoted);
        } catch (bytes memory quoteErr) {
            report_ = _expectTheSwapRefusedAsQuoted(params, quoteErr);
        }
    }

    function _swapAmount(bool isToken0Out, uint256 amountSeed) internal view returns (uint128 amountIn_) {
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        uint256 reserveIn = isToken0Out ? r1 : r0;
        uint256 smallest = _smallestTrade(!isToken0Out);
        if (reserveIn < 3 * smallest) return 0;
        amountIn_ = uint128(bound(amountSeed, smallest, reserveIn / 3));
    }

    function _swapQuoted(SwapParams memory params, uint128 quoted) internal returns (DoorReport memory report_) {
        uint16 plan = pairViews.quoteSwapPlan(params.isToken0Out, params.amountIn);
        DoorBalances memory before = _doorBalances(address(this));
        vm.recordLogs();
        try pairViews.swapWithHint(params, plan) returns (uint128 out) {
            assertEq(out, quoted, "in the block of its quote, a swap delivers other than the quote");
            report_ = _bookSwap(params, out, before);
            swapsAtTheirQuote++;
        } catch (bytes memory err) {
            assertTrue(
                _theSpreadVerdictOfItsOwnRepeg(err),
                "a swap its quote prices was refused other than by the spread verdict of its own repeg"
            );
            refusalsTheQuotesLeaveOut++;
        }
    }

    function _expectTheSwapRefusedAsQuoted(SwapParams memory params, bytes memory quoteErr)
        internal
        returns (DoorReport memory report_)
    {
        _refusedAsDocumented(params.isToken0Out ? DOOR_SWAP_TOKEN0_OUT : DOOR_SWAP_TOKEN1_OUT, quoteErr);
        DoorBalances memory before = _doorBalances(address(this));
        vm.recordLogs();
        try pairViews.swapWithHint(params, 0) returns (uint128 out) {
            assertTrue(
                _theSpreadVerdictOfItsOwnRepeg(quoteErr),
                "a swap its quote refused landed without a repeg moving the spread verdict"
            );
            report_ = _bookSwap(params, out, before);
            tradesLandedOnTheirOwnRepeg++;
        } catch (bytes memory err) {
            assertEq(bytes4(err), bytes4(quoteErr), "the swap was refused with another error than its quote");
            swapQuotesRefusedAsTheSwap++;
        }
    }

    function _bookSwap(SwapParams memory params, uint128 out, DoorBalances memory before)
        internal
        returns (DoorReport memory report_)
    {
        report_ = _reported(params.isToken0Out, out, params.amountIn);
        _assertMovedAsReported(before, address(this), report_.moved0, report_.moved1, "swap");
        doorRuns[params.isToken0Out ? DOOR_SWAP_TOKEN0_OUT : DOOR_SWAP_TOKEN1_OUT]++;
    }

    function _fillAtItsQuote(uint256 bucketSeed, uint256 amountSeed) internal returns (DoorReport memory report_) {
        if (buckets.length == 0) return report_;
        BucketKey memory key = buckets[bound(bucketSeed, 0, buckets.length - 1)];
        FillTickParams memory params = FillTickParams({
            isToken0Out: key.inputIsToken0,
            tick: key.tick,
            amountIn: uint128(bound(amountSeed, _smallestTrade(!key.inputIsToken0), _largestFill(!key.inputIsToken0))),
            amountOut: 0,
            to: address(this)
        });
        try pairViews.quoteFillTick(params.isToken0Out, params.tick, params.amountIn) returns (
            uint128 quotedOut, uint128 quotedUsed
        ) {
            params.amountOut = quotedOut;
            report_ = _fillQuoted(params, quotedOut, quotedUsed);
        } catch (bytes memory quoteErr) {
            report_ = _expectTheFillRefusedAsQuoted(params, quoteErr);
        }
    }

    function _fillQuoted(FillTickParams memory params, uint128 quotedOut, uint128 quotedUsed)
        internal
        returns (DoorReport memory report_)
    {
        DoorBalances memory before = _doorBalances(address(this));
        vm.recordLogs();
        try pair.fillTick(params) returns (uint128 out, uint128 used) {
            assertEq(out, quotedOut, "in the block of its quote, a fill delivers other than the quote");
            assertEq(used, quotedUsed, "in the block of its quote, a fill takes other than the quoted input");
            report_ = _bookFill(params.isToken0Out, out, used, before);
            fillsAtTheirQuote++;
        } catch (bytes memory err) {
            assertTrue(
                _theSpreadVerdictOfItsOwnRepeg(err),
                "a fill its quote prices was refused other than by the spread verdict of its own repeg"
            );
            refusalsTheQuotesLeaveOut++;
        }
    }

    function _expectTheFillRefusedAsQuoted(FillTickParams memory params, bytes memory quoteErr)
        internal
        returns (DoorReport memory report_)
    {
        _refusedAsDocumented(DOOR_FILL, quoteErr);
        DoorBalances memory before = _doorBalances(address(this));
        vm.recordLogs();
        try pair.fillTick(params) returns (uint128 out, uint128 used) {
            assertTrue(
                _theSpreadVerdictOfItsOwnRepeg(quoteErr),
                "a fill its quote refused landed without a repeg moving the spread verdict"
            );
            report_ = _bookFill(params.isToken0Out, out, used, before);
            tradesLandedOnTheirOwnRepeg++;
        } catch (bytes memory err) {
            assertEq(bytes4(err), bytes4(quoteErr), "the fill was refused with another error than its quote");
            fillQuotesRefusedAsTheFill++;
        }
    }

    function _bookFill(bool isToken0Out, uint128 out, uint128 used, DoorBalances memory before)
        internal
        returns (DoorReport memory report_)
    {
        report_ = _reported(isToken0Out, out, used);
        _assertMovedAsReported(before, address(this), report_.moved0, report_.moved1, "fill");
        doorRuns[DOOR_FILL]++;
        wallFills++;
    }

    function _placeOrderAsReported(bool inputIsToken0, bool wantsLent, uint256 tickSeed, uint256 amountSeed)
        internal
        returns (DoorReport memory report_)
    {
        (bool ok, int24 tick) = _orderTick(inputIsToken0, tickSeed);
        if (!ok) return report_;
        report_ = _placeOrderAt(
            BucketKey({ inputIsToken0: inputIsToken0, isLent: wantsLent, tick: tick, version: 0 }),
            _orderAmount(inputIsToken0, wantsLent, tick, amountSeed)
        );
    }

    function _placeOrderAt(BucketKey memory key, uint128 amount) internal returns (DoorReport memory report_) {
        DoorBalances memory before = _doorBalances(address(this));
        try pair.placeOrder(key.inputIsToken0, key.tick, amount, key.isLent, address(0)) returns (
            uint256 id, uint128 rested, bytes memory batch
        ) {
            assertLe(rested, amount, "an order rested more than it was given");
            report_ = _oneSided(key.inputIsToken0, int256(uint256(amount)));
            _assertMovedAsReported(before, address(this), report_.moved0, report_.moved1, "placement");
            _bookPlacement(key, id, batch);
        } catch (bytes memory err) {
            _refusedAsDocumented(key.isLent ? DOOR_PLACE_LENT_ORDER : DOOR_PLACE_ORDER, err);
        }
    }

    function _orderAmount(bool inputIsToken0, bool wantsLent, int24 tick, uint256 amountSeed)
        internal
        view
        returns (uint128 amount_)
    {
        (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
        amount_ = uint128(bound(amountSeed, inputIsToken0 ? min0 : min1, _largestOffer(inputIsToken0)));
        if (wantsLent) amount_ = _withinLentCapacity(tick, inputIsToken0, amount_);
    }

    function _bookPlacement(BucketKey memory key, uint256 id, bytes memory batch) internal {
        OrderBook.keep(OrderBook.BOOK, address(pair), batch);
        orderLists.add(address(this), id);
        key.version = key.isLent
            ? pairViews.getExecTickVersion(key.tick, key.inputIsToken0)
            : pairViews.getExecTickVersionDead(key.tick, key.inputIsToken0);
        _recordBucket(key);
        ordersPlaced++;
        doorRuns[DOOR_PLACE_ORDER]++;
    }

    function _oneSided(bool isToken0, int256 moved) internal pure returns (DoorReport memory report_) {
        report_ = DoorReport({ ran: true, moved0: isToken0 ? moved : int256(0), moved1: isToken0 ? int256(0) : moved });
    }

    function _cancelOrderAsReported(uint256 orderSeed, uint256 amountSeed)
        internal
        returns (DoorReport memory report_)
    {
        (bool found, uint256 orderId) = _pickOwnOrder(orderSeed);
        if (!found) return report_;
        report_ = _cancelPicked(
            OrderExitPick({
                orderId: orderId,
                amountOut: amountSeed % 3 == 0
                    ? 0
                    : bound(amountSeed, 1, uint256(pairViews.getOrder(orderId).inputAmount) + 1),
                inputIsToken0: pairViews.getOrder(orderId).inputIsToken0,
                isLent: pairViews.getOrder(orderId).isLent,
                batch: OrderBook.batchOf(address(pair), orderId)
            })
        );
    }

    function _cancelPicked(OrderExitPick memory pick) internal returns (DoorReport memory report_) {
        DoorBalances memory before = _doorBalances(address(this));
        try pair.cancelOrder(pick.orderId, pick.amountOut, true, address(0), pick.batch) returns (
            uint256 cancelled, bytes memory kept
        ) {
            report_ = _cancelReport(before, pick.inputIsToken0, cancelled);
            _assertMovedAsReported(before, address(this), report_.moved0, report_.moved1, "cancel");
            _bookExit(pick.orderId, kept);
            if (pick.amountOut == 0) ordersCancelled++;
            else ordersSliced++;
            doorRuns[DOOR_CANCEL_ORDER]++;
        } catch (bytes memory err) {
            _refusedAsDocumented(pick.isLent ? DOOR_CANCEL_LENT_ORDER : DOOR_CANCEL_ORDER, err);
        }
    }

    function _pickOwnOrder(uint256 orderSeed) internal view returns (bool found_, uint256 orderId_) {
        uint256 count = orderLists.count(address(this));
        if (count == 0) return (false, 0);
        (found_, orderId_) = (true, orderLists.at(address(this), bound(orderSeed, 0, count - 1)));
    }

    function _bookExit(uint256 orderId, bytes memory kept) internal {
        OrderBook.keep(OrderBook.BOOK, address(pair), kept);
        orderLists.sync(pairViews, address(this), orderId);
    }

    function _cancelReport(DoorBalances memory before, bool inputIsToken0, uint256 cancelled)
        internal
        view
        returns (DoorReport memory report_)
    {
        DoorBalances memory now_ = _doorBalances(address(this));
        int256 filled0 = int256(now_.user0) - int256(before.user0);
        int256 filled1 = int256(now_.user1) - int256(before.user1);
        if (inputIsToken0) {
            assertGe(filled1, 0, "a cancel took the output token from its maker");
            report_ = DoorReport({ ran: true, moved0: -int256(cancelled), moved1: -filled1 });
        } else {
            assertGe(filled0, 0, "a cancel took the output token from its maker");
            report_ = DoorReport({ ran: true, moved0: -filled0, moved1: -int256(cancelled) });
        }
    }

    function _collectOrderAsReported(uint256 orderSeed) internal returns (DoorReport memory report_) {
        (bool found, uint256 orderId) = _pickOwnOrder(orderSeed);
        if (!found) return report_;
        bool outputIsToken0 = !pairViews.getOrder(orderId).inputIsToken0;
        DoorBalances memory before = _doorBalances(address(this));
        try pair.collectOrder(orderId, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256 collected, uint256 claimed, bytes memory kept
        ) {
            assertEq(claimed, 0, "a collect claimed a shortfall");
            report_ = _oneSided(outputIsToken0, -int256(collected));
            _assertMovedAsReported(before, address(this), report_.moved0, report_.moved1, "collect");
            _bookExit(orderId, kept);
            ordersCollected++;
            doorRuns[DOOR_COLLECT_ORDER]++;
        } catch (bytes memory err) {
            _refusedAsDocumented(DOOR_COLLECT_ORDER, err);
        }
    }

    function _borrowAsReported(bool isToken0, uint256 amountSeed, uint256 tickSeed)
        internal
        returns (DoorReport memory report_)
    {
        (bool inDomain, int24 liqTick) = loanTick(isToken0, tickSeed);
        if (!inDomain) return report_;
        BorrowParams memory params = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: _borrowable(isToken0, liqTick, amountSeed),
                liquidationTick: liqTick,
                maxCollateralIn: type(uint128).max
            }),
            owner: address(this),
            to: address(this),
            callbackData: ""
        });
        if (params.loanParams.amountOut == 0) return report_;
        report_ = _borrowWith(params);
    }

    function _borrowWith(BorrowParams memory params) internal returns (DoorReport memory report_) {
        DoorBalances memory before = _doorBalances(address(this));
        vm.recordLogs();
        try pair.borrow(params) returns (LoanId id, uint128 collateral, bytes memory batch) {
            LoanData memory booked = _bookedLoan(id);
            assertEq(booked.collateral, collateral, "the loan's event books other collateral than the borrow returns");
            assertEq(booked.amount, params.loanParams.amountOut, "the loan's event books another amount than borrowed");
            report_ = _oneSided(params.isToken0, -int256(uint256(booked.amount)));
            if (params.isToken0) report_.moved1 = int256(uint256(collateral) + booked.loanFeeAsCollat);
            else report_.moved0 = int256(uint256(collateral) + booked.loanFeeAsCollat);
            _assertMovedAsReported(before, address(this), report_.moved0, report_.moved1, "borrow");
            _bookLoan(params, id, batch);
        } catch (bytes memory err) {
            _refusedAsDocumented(DOOR_BORROW, err);
        }
    }

    function _bookedLoan(LoanId id) internal returns (LoanData memory booked_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length != 4) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.Loan.selector) continue;
            if (logs[i].topics[3] != bytes32(LoanId.unwrap(id))) continue;
            return abi.decode(logs[i].data, (LoanData));
        }
        fail("a borrow emitted no Loan event for its loan");
    }

    function _bookLoan(BorrowParams memory params, LoanId id, bytes memory batch) internal {
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        loanLists.add(address(this), id);
        int24 tick = params.loanParams.liquidationTick;
        _recordLoanTick(
            LoanTickKey({
                isToken0: params.isToken0, tick: tick, version: pairViews.getTickVersion(tick, params.isToken0)
            })
        );
        loansOpened++;
        doorRuns[DOOR_BORROW]++;
    }

    function _lendAsReported(bool isToken0, uint256 amountSeed) internal returns (DoorReport memory report_) {
        uint128 assets = uint128(bound(amountSeed, _smallestSupply(isToken0), _largestOffer(isToken0)));
        DoorBalances memory before = _doorBalances(address(this));
        try pair.lendAssets(isToken0, assets, address(0)) returns (uint128, uint128 credited) {
            assertLe(credited, assets, "a supply credited more than it pulled");
            report_ = _oneSided(isToken0, int256(uint256(assets)));
            _assertMovedAsReported(before, address(this), report_.moved0, report_.moved1, "supply");
            doorRuns[DOOR_LEND]++;
        } catch (bytes memory err) {
            _refusedAsDocumented(DOOR_LEND, err);
        }
    }

    function _unlendAsReported(bool isToken0, uint256 shareSeed) internal returns (DoorReport memory report_) {
        (, uint128 held,) = pairViews.getSupplyPosition(address(this), isToken0);
        if (held == 0) return report_;
        DoorBalances memory before = _doorBalances(address(this));
        try pair.unlendShares(isToken0, uint128(bound(shareSeed, 1, held)), address(0)) returns (
            uint256 withdrawn, uint128
        ) {
            report_ = _oneSided(isToken0, -int256(withdrawn));
            _assertMovedAsReported(before, address(this), report_.moved0, report_.moved1, "withdrawal");
            doorRuns[DOOR_UNLEND]++;
        } catch (bytes memory err) {
            _refusedAsDocumented(DOOR_UNLEND, err);
        }
    }

    function _theSpreadVerdictOfItsOwnRepeg(bytes memory err) internal returns (bool repegged_) {
        repegged_ = bytes4(err) == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector && _aRepegCommitted();
    }

    function _aRepegCommitted() internal returns (bool committed_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.RepegCommitted.selector) return true;
        }
    }

    function _refusedAsDocumented(uint8 door, bytes memory err) internal {
        if (_documents(door, bytes4(err))) {
            refusalsAsDocumented++;
            return;
        }
        fail(
            string.concat(
                "door ",
                vm.toString(uint256(door)),
                " was refused with ",
                vm.toString(err),
                ", which its spec does not name"
            )
        );
    }

    function _documents(uint8 door, bytes4 refusal) internal pure returns (bool documented_) {
        if (door == DOOR_SWAP_TOKEN0_OUT || door == DOOR_SWAP_TOKEN1_OUT) {
            return refusal == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                || refusal == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
                || refusal == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector
                || refusal == IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector
                || refusal == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector
                || refusal == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector;
        }
        if (door == DOOR_FILL) {
            return refusal == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                || refusal == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector
                || refusal == IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector
                || refusal == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector;
        }
        if (door == DOOR_PLACE_ORDER || door == DOOR_PLACE_LENT_ORDER) {
            if (
                refusal == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || refusal == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector
            ) return true;
            return door == DOOR_PLACE_LENT_ORDER
                && (refusal == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || refusal == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || refusal == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                    || refusal == IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector
                    || refusal == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        }
        if (door == DOOR_CANCEL_ORDER || door == DOOR_CANCEL_LENT_ORDER) {
            if (
                refusal == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                    || refusal == IUniPoolPairCore.UniPoolPairOrderFilled.selector
                    || refusal == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
            ) return true;
            return door == DOOR_CANCEL_LENT_ORDER
                && (refusal == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || refusal == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        }
        if (door == DOOR_COLLECT_ORDER) return refusal == IUniPoolPairCore.UniPoolPairNothingToCollect.selector;
        if (door == DOOR_BORROW) {
            return refusal == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                || refusal == IUniPoolPairCore.UniPoolPairInvalidTick.selector
                || refusal == IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector
                || refusal == IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector
                || refusal == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector
                || refusal == IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector
                || refusal == IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector
                || refusal == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                || refusal == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector
                || refusal == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
                || refusal == CryptoSwapMath.CryptoSwapInvalidSolve.selector;
        }
        if (door == DOOR_LEND) {
            return refusal == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                || refusal == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector;
        }
        if (door == DOOR_UNLEND) {
            return refusal == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                || refusal == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector;
        }
        if (door == DOOR_PLACE_LIQUIDITY) {
            return refusal == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                || refusal == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                || refusal == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector;
        }
        if (door == DOOR_CLOSE_LIQUIDITY) {
            return refusal == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                || refusal == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector;
        }
        if (door == DOOR_MINT) {
            return refusal == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                || refusal == IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector
                || refusal == IUniPoolPairCore.UniPoolPairMintNotProportional.selector
                || refusal == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector;
        }
        if (door == DOOR_BURN) {
            return refusal == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector
                || refusal == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                || refusal == IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector
                || refusal == IUniPoolPairCore.UniPoolPairImpairedBurn.selector
                || refusal == IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector
                || refusal == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector;
        }
    }

    function _orderTick(bool inputIsToken0, uint256 tickSeed) internal view returns (bool ok_, int24 tick_) {
        (bool priced, int24 spotTick) = _trySpotTick();
        if (!priced) return (false, 0);
        int256 offset = int256(bound(tickSeed, 1, 60));
        int256 tickWide = inputIsToken0 ? int256(spotTick) - offset : int256(spotTick) + offset;
        if (tickWide <= TickMath._minTick(grid) || tickWide >= TickMath._maxTick(grid)) return (false, 0);
        (ok_, tick_) = (true, int24(tickWide));
    }

    function _borrowable(bool isToken0, int24 liqTick, uint256 amountSeed) internal view returns (uint128 amount_) {
        try pairViews.getAvailableBorrow(liqTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            uint256 cap = onTick < inRange ? onTick : inRange;
            if (cap > _largestLoan(isToken0)) cap = _largestLoan(isToken0);
            if (cap < _smallestTrade(isToken0)) return 0;
            amount_ = uint128(bound(amountSeed, _smallestTrade(isToken0), cap));
        } catch { }
    }

    function _reported(bool isToken0Out, uint256 out, uint256 used) internal pure returns (DoorReport memory report_) {
        report_ = DoorReport({
            ran: true,
            moved0: isToken0Out ? -int256(out) : int256(used),
            moved1: isToken0Out ? int256(used) : -int256(out)
        });
    }

    function _doorBalances(address user) internal view returns (DoorBalances memory balances_) {
        balances_ = DoorBalances({
            pair0: token0.balanceOf(address(pair)),
            pair1: token1.balanceOf(address(pair)),
            fee0: token0.balanceOf(feeCollectorOfThePair),
            fee1: token1.balanceOf(feeCollectorOfThePair),
            user0: token0.balanceOf(user),
            user1: token1.balanceOf(user)
        });
    }

    function _assertMovedAsReported(
        DoorBalances memory before,
        address user,
        int256 moved0,
        int256 moved1,
        string memory door
    ) internal {
        DoorBalances memory now_ = _doorBalances(user);
        assertEq(
            int256(now_.pair0) - int256(before.pair0) + int256(now_.fee0) - int256(before.fee0),
            moved0,
            string.concat(door, ": the pair's token0 moved other than the door reports")
        );
        assertEq(
            int256(now_.pair1) - int256(before.pair1) + int256(now_.fee1) - int256(before.fee1),
            moved1,
            string.concat(door, ": the pair's token1 moved other than the door reports")
        );
        assertEq(
            int256(now_.user0) - int256(before.user0),
            -moved0,
            string.concat(door, ": the caller's token0 moved other than the door reports")
        );
        assertEq(
            int256(now_.user1) - int256(before.user1),
            -moved1,
            string.concat(door, ": the caller's token1 moved other than the door reports")
        );
        doorsCheckedAgainstTheirReport++;
    }
}

contract SealedDoorHandler is SealedDoorActions {
    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1, address collector)
        UniPoolPairInvariantHandler(harness, mockToken0, mockToken1)
    {
        feeCollectorOfThePair = collector;
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairStatefulSealedDoorsTest is UniPoolPairStatefulWalk {
    uint256 internal constant FUNDING = 1e33;

    SealedDoorHandler internal doors;
    uint256 internal sealedSupply0;
    uint256 internal sealedSupply1;

    function setUp() public override {
        super.setUp();
        _register(ClosedSystemActions.windDown.selector, "u");
        _register(SealedDoorActions.swapAtItsQuote.selector, "bu");
        _register(SealedDoorActions.fillAtItsQuote.selector, "uu");
        _register(SealedDoorActions.placeOrderAsReported.selector, "bbuu");
        _register(SealedDoorActions.cancelOrderAsReported.selector, "uu");
        _register(SealedDoorActions.collectOrderAsReported.selector, "u");
        _register(SealedDoorActions.borrowAsReported.selector, "buu");
        _register(SealedDoorActions.lendAsReported.selector, "bu");
        _register(SealedDoorActions.unlendAsReported.selector, "bu");
        _register(SealedDoorActions.placeLiquidityAsReported.selector, "uu");
        _register(SealedDoorActions.closeLiquidityAsReported.selector, "uuu");
        _register(SealedDoorActions.mintAsReported.selector, "u");
        _register(SealedDoorActions.burnAsReported.selector, "u");
        _register(SealedDoorActions.flashWithADoorInside.selector, "busu");
        token0.mint(address(doors), FUNDING);
        token1.mint(address(doors), FUNDING);
        SealableMintToken(address(token0)).seal();
        SealableMintToken(address(token1)).seal();
        sealedSupply0 = token0.totalSupply();
        sealedSupply1 = token1.totalSupply();
        doors.windDown(0);
    }

    function invariant_everyDoorMovesThePairAsItReports_quotesHold_andTheSystemStaysClosed() public view {
        _assertEveryStatefulIdentity();
        _assertTheSealHolds();
        _assertNoMeasuredRoundLeftTheUsersRicher();
    }

    function afterInvariant() external view override {
        console.log("doors checked against their report:", doors.doorsCheckedAgainstTheirReport());
        console.log("swaps / fills at their quote:", doors.swapsAtTheirQuote(), doors.fillsAtTheirQuote());
        console.log(
            "quotes refused as the swap / the fill:",
            doors.swapQuotesRefusedAsTheSwap(),
            doors.fillQuotesRefusedAsTheFill()
        );
        console.log("flashes / with their door run:", doors.flashesWithADoorInside(), doors.flashesWhoseDoorRan());
        console.log("refusals the quotes leave out:", doors.refusalsTheQuotesLeaveOut());
        console.log("trades landed past their quote's spread refusal:", doors.tradesLandedOnTheirOwnRepeg());
        console.log("refusals as their door's spec documents:", doors.refusalsAsDocumented());
        console.log("loan moves / liquidity deposits:", doors.loanMoves(), doors.liquidityDeposits());
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_tour_everyDoorMovesThePairByWhatItReports_andEverySwapAndFillPaysItsQuote() public {
        _tour();

        assertGe(doors.swapsAtTheirQuote(), 2, "a swap each way paid its quote");
        assertGe(doors.fillsAtTheirQuote(), 1, "a fill paid its quote");
        assertGt(doors.doorRuns(4), 0, "a cancel was checked");
        assertGt(doors.doorRuns(5), 0, "a collect was checked");
        assertGt(doors.doorRuns(6), 0, "a borrow was checked");
        assertGt(doors.doorRuns(7), 0, "a supply was checked");
        assertGt(doors.doorRuns(8), 0, "a withdrawal was checked");
        assertGe(doors.flashesWhoseDoorRan(), 3, "flashes ran a swap, a borrow and a supply inside");
        assertGt(doors.loanMoves(), 0, "a loan moved before the quotes were compared");
        assertGt(doors.liquidityDeposits(), 0, "a cell rested on the path");
        assertGt(doors.lpBurns(), 0, "a burn was checked");
        _assertTheSealHolds();
        _assertEveryStatefulIdentity();

        doors.windDown(0);

        assertEq(doors.closedRoundsIncomplete(), 0, "an exit of the wind-down was refused");
        _assertNoMeasuredRoundLeftTheUsersRicher();
        _assertTheSealHolds();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_everyDoorMovesThePairAsItReportsAndEveryQuoteHolds() public {
        _walk(71, 96, 16);
        doors.windDown(0);
        _assertAlongTheWalk();
        assertGt(doors.doorsCheckedAgainstTheirReport(), 0, "the walk checked no door");
        assertGt(doors.refusalsAsDocumented(), 0, "the walk met no refusal: the documented lists were not exercised");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_secondSeed_everyDoorMovesThePairAsItReportsAndEveryQuoteHolds() public {
        _walk(72, 96, 16);
        doors.windDown(0);
        _assertAlongTheWalk();
        assertGt(doors.doorsCheckedAgainstTheirReport(), 0, "the walk checked no door");
        assertGt(doors.refusalsAsDocumented(), 0, "the walk met no refusal: the documented lists were not exercised");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_flash_aBorrowInsideOpensOnTheBookTheFlashsOwnPassCleared_andTheResetMultiplierIsJudgedOnIt() public {
        doors.openLoanBatch(
            true, 118_118_410_075_620_538_044_642_421_988_601, 645_201_329_582_499_403_890_679_356_919_383, 101
        );
        doors.crashPastTheLowestLoan(true);
        assertGt(pair.ledger0().totalBorrowed, 0, "no token0 debt stands before the flash");
        assertGt(pair.ledger0().interestMultiplier, RAY, "the debt accrued nothing before the flash");
        doors.flashWithADoorInside(
            false,
            4_981_698_306_472_744_877_769_357_617_077_739_124_490_727_797_474_621,
            60,
            80_242_049_329_180_114_899_942_804_330_497_769_165_077_606_206_234_844_625_524_820_478_826_229_424
        );
        assertEq(doors.flashesWhoseDoorRan(), 1, "the borrow inside the flash did not run");
        assertGt(pair.ledger0().totalBorrowed, 0, "the borrow inside the flash opened no loan");
        assertEq(pair.ledger0().interestMultiplier, RAY, "the new loan did not open on a reset multiplier");
        _assertAlongTheWalk();
    }

    function _tour() internal {
        doors.placeOrderAsReported(true, false, 3, 20_000e18);
        doors.placeOrderAsReported(false, true, 4, 20_000e18);
        doors.placeLiquidityAsReported(4, 3);
        doors.lendAsReported(true, 50_000e18);
        doors.lendAsReported(false, 50_000e18);
        doors.borrowAsReported(false, 200_001e18, 40);
        doors.borrowAsReported(true, 200_000e18, 40);
        doors.moveLoan(0, 5);
        doors.warpAndAccrue(1 days);
        doors.swapAtItsQuote(false, 60_000e18);
        doors.swapAtItsQuote(true, 30_000e18);
        for (uint256 i; i < 4; ++i) {
            doors.fillAtItsQuote(i, 5000e18);
        }
        for (uint256 i; i < 2; ++i) {
            doors.collectOrderAsReported(i);
            doors.cancelOrderAsReported(i, 0);
        }
        doors.unlendAsReported(true, type(uint256).max);
        _flashUntilItsDoorRuns(true, 0);
        _flashUntilItsDoorRuns(true, 6);
        _flashUntilItsDoorRuns(true, 7);
        doors.mintAsReported(1e22);
        doors.burnAsReported(type(uint256).max);
    }

    function _flashUntilItsDoorRuns(bool flashToken0, uint8 door) internal {
        uint256 ran = doors.flashesWhoseDoorRan();
        for (uint256 i; i < 6 && doors.flashesWhoseDoorRan() == ran; ++i) {
            doors.flashWithADoorInside(flashToken0, 1e23 + i, door, (40_000e18 << 8) | i);
        }
    }

    function _genesisTokens() internal override returns (MockERC20 a_, MockERC20 b_) {
        a_ = MockERC20(address(new SealableMintToken("Sealed A", "SLDA", 18)));
        b_ = MockERC20(address(new SealableMintToken("Sealed B", "SLDB", 18)));
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        doors = new SealedDoorHandler(pair, token0, token1, feeCollector);
        handler_ = doors;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory base = super._handlerSelectors();
        bytes4[] memory added = _doorSelectors();
        selectors_ = new bytes4[](base.length + added.length);
        for (uint256 i; i < base.length; ++i) {
            selectors_[i] = base[i];
        }
        for (uint256 i; i < added.length; ++i) {
            selectors_[base.length + i] = added[i];
        }
    }

    function _doorSelectors() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](19);
        selectors_[0] = ClosedSystemActions.windDown.selector;
        selectors_[1] = SealedDoorActions.swapAtItsQuote.selector;
        selectors_[2] = SealedDoorActions.swapAtItsQuote.selector;
        selectors_[3] = SealedDoorActions.swapAtItsQuote.selector;
        selectors_[4] = SealedDoorActions.fillAtItsQuote.selector;
        selectors_[5] = SealedDoorActions.fillAtItsQuote.selector;
        selectors_[6] = SealedDoorActions.placeOrderAsReported.selector;
        selectors_[7] = SealedDoorActions.cancelOrderAsReported.selector;
        selectors_[8] = SealedDoorActions.collectOrderAsReported.selector;
        selectors_[9] = SealedDoorActions.borrowAsReported.selector;
        selectors_[10] = SealedDoorActions.lendAsReported.selector;
        selectors_[11] = SealedDoorActions.unlendAsReported.selector;
        selectors_[12] = SealedDoorActions.placeLiquidityAsReported.selector;
        selectors_[13] = SealedDoorActions.closeLiquidityAsReported.selector;
        selectors_[14] = SealedDoorActions.mintAsReported.selector;
        selectors_[15] = SealedDoorActions.burnAsReported.selector;
        selectors_[16] = SealedDoorActions.flashWithADoorInside.selector;
        selectors_[17] = SealedDoorActions.flashWithADoorInside.selector;
        selectors_[18] = SealedDoorActions.flashWithADoorInside.selector;
    }

    function _assertAlongTheWalk() internal override {
        _assertEveryStatefulIdentity();
        _assertTheSealHolds();
        _assertNoMeasuredRoundLeftTheUsersRicher();
    }

    function _assertTheSealHolds() internal view {
        assertEq(token0.totalSupply(), sealedSupply0, "token0 was created or destroyed after the seal");
        assertEq(token1.totalSupply(), sealedSupply1, "token1 was created or destroyed after the seal");
        assertEq(_heldByTheKnownHolders(token0), sealedSupply0, "token0 left the sealed system");
        assertEq(_heldByTheKnownHolders(token1), sealedSupply1, "token1 left the sealed system");
    }

    function _heldByTheKnownHolders(MockERC20 token) internal view returns (uint256 held_) {
        held_ = token.balanceOf(address(pair)) + token.balanceOf(feeCollector) + token.balanceOf(owner)
            + token.balanceOf(lp);
        for (uint256 a; a < 3; ++a) {
            held_ += token.balanceOf(doors.liquidityActor(a));
        }
    }

    function _assertNoMeasuredRoundLeftTheUsersRicher() internal view {
        if (doors.closedRoundsThatLeftTheUsersRicher() != 0) {
            ClosedGain memory gain = doors.closedFirstGainOf();
            console.log("first round that left the users richer:", gain.round);
            console.log("token0 held before / after:", gain.held0Before, gain.held0After);
            console.log("token1 held before / after:", gain.held1Before, gain.held1After);
        }
        assertEq(doors.closedRoundsThatLeftTheUsersRicher(), 0, "a round on a fixed curve left the users richer");
    }
}
