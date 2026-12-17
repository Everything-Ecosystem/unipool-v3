// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    Order,
    PairCreationConfig,
    RepayParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolPairTickTierFlows is UniPoolPairLiquidityPositionFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant MAX_FEE_BPS = 600;

    struct Tier {
        uint24 id;
        uint64 lnBase;
        uint16 rangeSize;
        int16 tickBuffer;
    }

    struct OpenedLoan {
        LoanId id;
        int24 tick;
        uint128 amount;
        uint128 collateral;
    }

    address internal lender = address(0x1E4D);

    function test_getTickGrid_isTheTierGrid() public view {
        Tier memory tier = _tierUnderTest();
        TickGrid grid = TickMath._buildGrid(tier.lnBase, tier.rangeSize);
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = _views().getTickGrid();
        assertEq(lnBase, tier.lnBase, "lnBase");
        assertEq(minTick, TickMath._minTick(grid), "minTick");
        assertEq(maxTick, TickMath._maxTick(grid), "maxTick");
        assertEq(rangeSize, tier.rangeSize, "rangeSize");
        assertEq(factory.getPairTier(address(pair)), tier.id, "pair tier");

        int24 tick = _spotTickOnGrid();
        assertEq(_priceAt(tick), TickMath._calcPriceAtTick(tick, grid), "the pair prices its ticks on its tier grid");
        assertLe(_priceAt(tick), pair.spotWad(), "the spot tick prices at or below the spot");
        assertGt(_priceAt(tick + 1), pair.spotWad(), "the next tick prices above the spot");
        assertEq(_tickAt(_priceAt(tick), false), tick, "a tick's price converts back to the tick");
    }

    function test_swap_crossesSeveralOrderTicksBothWays() public {
        (int24[4] memory bidTicks, int24[4] memory askTicks) = _crossOrderLadders();
        for (uint256 i; i < 3; ++i) {
            assertGt(bidTicks[i], bidTicks[i + 1], "bid ticks descend");
            assertLt(askTicks[i], askTicks[i + 1], "ask ticks ascend");
        }
    }

    function test_cancelOrder_slicesThenExitsAPartiallyFilledOrder() public {
        uint128 unit = _unit0();
        int24 tick = _tickBelowSpot(150);
        uint256 price = _priceAt(tick);
        uint256 id = _place(maker, true, tick, 2 * unit, false);

        uint256 makerBefore = token0.balanceOf(maker);
        uint256 sliced = _cancel(maker, id, unit, false);
        assertApproxEqAbs(sliced, unit, 1, "the slice pays the resting value asked");
        assertEq(token0.balanceOf(maker) - makerBefore, sliced, "the slice is paid in cash");

        (uint128 filled, uint128 used) = _fillQuoted(true, tick, uint128(uint256(unit) * 2 * 1e18 / (5 * price)));
        assertLe(uint256(filled) * 1e18, uint256(used) * price, "the filler pays at least the tick price");
        assertGe(
            uint256(filled) * 1e18 * BPS,
            uint256(used) * price * (BPS - MAX_FEE_BPS),
            "the filler pays the tick price plus fees"
        );

        uint256 collected = _collect(maker, id);
        assertGe(collected * price + 2 * price, uint256(filled) * 1e18, "the maker is paid at the tick price");

        makerBefore = token0.balanceOf(maker);
        uint256 cancelled = _cancel(maker, id, 0, false);
        assertApproxEqAbs(cancelled + filled, unit, 4, "the cancel returns what the fill left resting");
        assertEq(token0.balanceOf(maker) - makerBefore, cancelled, "the cancel is paid in cash");
        assertEq(_views().getOrder(id).owner, address(0), "the order is gone");
    }

    function test_cancelOrder_exitsALentOrderInCash() public {
        int24 tick = _tickAboveSpot(150);
        (uint256 onTick, uint256 inRange) = _views().getAvailableLentOrder(tick, false);
        uint128 amount = uint128(FixedPointMathLib.min(_unit1(), FixedPointMathLib.min(onTick, inRange)));
        assertGt(amount, 0, "the tick admits a lent order");
        uint256 id = _place(maker, false, tick, amount, true);
        Order memory order = _views().getOrder(id);
        assertTrue(order.isLent, "the order is lent");
        assertEq(order.tick, tick, "the order rests at its tick");

        uint256 makerBefore = token1.balanceOf(maker);
        uint256 cancelled = _cancel(maker, id, 0, true);
        assertApproxEqAbs(cancelled, amount, 2, "the lent order exits whole");
        assertEq(token1.balanceOf(maker) - makerBefore, cancelled, "the lent exit is paid in cash");
    }

    function test_fillTick_fillsBothGridsAtTheTickPrice() public {
        uint128 unit0 = _unit0();
        uint128 unit1 = _unit1();
        int24 bidTick = _tickBelowSpot(200);
        int24 askTick = _tickAboveSpot(200);
        uint256 bidPrice = _priceAt(bidTick);
        uint256 askPrice = _priceAt(askTick);
        uint256 bid = _place(maker, true, bidTick, unit0, false);
        uint256 ask = _place(maker, false, askTick, unit1, false);

        (uint128 out0, uint128 used1) = _fillQuoted(true, bidTick, uint128(uint256(unit0) * 2e18 / bidPrice));
        assertApproxEqAbs(out0, unit0, 2, "the whole token0 wall fills");
        assertLe(uint256(out0) * 1e18, uint256(used1) * bidPrice, "token0 costs at least the tick price");

        (uint128 out1, uint128 used0) = _fillQuoted(false, askTick, uint128(uint256(unit1) * askPrice / 0.5e18));
        assertApproxEqAbs(out1, unit1, 2, "the whole token1 wall fills");
        assertLe(uint256(out1) * askPrice, uint256(used0) * 1e18, "token1 costs at least the tick price");

        uint256 collected1 = _collect(maker, bid);
        uint256 collected0 = _collect(maker, ask);
        assertGe(collected1 * bidPrice + 2 * bidPrice, uint256(out0) * 1e18, "the bid maker is paid at the tick price");
        assertGe(collected0 * 1e18 + 2e18, uint256(out1) * askPrice, "the ask maker is paid at the tick price");
        assertEq(_views().getOrder(bid).owner, address(0), "the bid is settled");
        assertEq(_views().getOrder(ask).owner, address(0), "the ask is settled");
    }

    function test_placeLiquidity_flipsBothWaysAndCloses() public {
        uint128 unit = _unit0();
        int24 tick = _tickBelowSpot(150);
        uint256 price = _priceAt(tick);
        (uint128 shares, uint128 used0,) = _deposit(alice, tick, unit, 0);
        assertEq(used0, unit, "the deposit is pulled whole");
        assertGt(shares, 0, "the deposit mints shares");
        assertEq(_views().getLiquidityPosition(alice, tick).shares, shares, "the position holds the mint");

        uint128 out0 = _fill(true, tick, uint128(uint256(unit) * 1e18 / (2 * price)));
        (uint256 x0, uint256 x1) = _legs(tick);
        assertGt(out0, 0, "the token0 leg sells");
        assertGt(x0, 0, "token0 still rests");
        assertGt(x1, 0, "the proceeds rest as the token1 leg");

        uint128 out1 = _fill(false, tick, uint128(x1.mulWad(price) / 2));
        assertGt(out1, 0, "the token1 leg sells back");

        (uint256 half0, uint256 half1) = _close(alice, tick, 0.5e18);
        (uint256 rest0, uint256 rest1) = _close(alice, tick, 1e18);
        assertGt(half0 + half1, 0, "half the position pays out");
        assertGe(
            half0 + rest0 + (half1 + rest1).mulWad(price) + 8,
            unit,
            "the position closes for at least its deposit at the tick price"
        );
        assertEq(_cell(tick).totalShares, 0, "the cell is empty");
        assertEq(_liveShares(alice, tick), 0, "the position is closed");
    }

    function test_lendAssets_earnsBorrowInterestAndExits() public {
        uint128 assets = 20 * _unit1();
        token1.mint(lender, assets);
        vm.startPrank(lender);
        token1.approve(address(pair), type(uint256).max);
        (uint128 shares, uint128 booked) = pair.lendAssets(false, assets, address(0));
        vm.stopPrank();
        _ok("lend");
        assertGt(shares, 0, "the supply mints shares");

        OpenedLoan memory loan = _borrow(false, borrower, 5 * _unit1(), 1000);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        _ok("accrued");
        _repay(borrower, loan.id, loan.amount);
        assertFalse(_views().getIsLoanActive(loan.id), "the loan is repaid");

        assertEq(_views().getMaxUnlendShares(lender, false), shares, "the whole position can exit");
        uint256 lenderBefore = token1.balanceOf(lender);
        vm.prank(lender);
        (uint256 withdrawn, uint128 principal) = pair.unlendShares(false, shares, address(0));
        _ok("unlend");
        assertEq(principal, booked, "the exit removes the booked principal");
        assertGt(withdrawn, booked, "the supplier leaves with interest");
        assertEq(token1.balanceOf(lender) - lenderBefore, withdrawn, "the exit is paid in cash");
    }

    function test_borrow_refusesATickInsideTheTierSizedBuffer() public {
        assertEq(_views().getTickBuffer(), _tierUnderTest().tickBuffer, "the pair runs its creation config's buffer");
        int24 frontier = _loanTickAbove(false, 0);
        (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(frontier, false);
        assertEq(onTick + inRange, 0, "the frontier tick admits nothing");
        assertGt(_borrowable(false, frontier + 1, _unit1()), 0, "the first tick past the buffer admits a loan");

        token0.mint(borrower, _unit0());
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.borrow(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: _unit1() / 100, liquidationTick: frontier, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();

        OpenedLoan memory loan = _borrowAt(false, borrower, frontier + 1, _borrowable(false, frontier + 1, _unit1()));
        assertEq(loan.tick, frontier + 1, "the loan rests one tick past the buffer");
    }

    function test_moveLoanTick_movesBothWaysThenRepays() public {
        int24 start = _loanTickAbove(false, 500);
        int24 higher = start + _ticksFor(300);
        int24 lower = start - _ticksFor(200);
        uint128 amount = _borrowable(false, start, 5 * _unit1());
        amount = _borrowable(false, higher, amount);
        amount = _borrowable(false, lower, amount);
        OpenedLoan memory loan = _borrowAt(false, borrower, start, amount);
        assertEq(_views().getLowestTick1(), start, "the loan's tick is the lowest token1 tick");

        uint128 collateralUp = _move(borrower, loan.id, higher);
        assertEq(_views().getLoan(loan.id).tick, higher, "the loan moved up");
        assertEq(_views().getLowestTick1(), higher, "the lowest tick follows the loan up");
        assertGt(collateralUp, loan.collateral, "a higher liquidation price takes more collateral");

        uint128 collateralDown = _move(borrower, loan.id, lower);
        assertEq(_views().getLoan(loan.id).tick, lower, "the loan moved down");
        assertEq(_views().getLowestTick1(), lower, "the lowest tick follows the loan down");
        assertLt(collateralDown, loan.collateral, "a lower liquidation price releases collateral");

        _repay(borrower, loan.id, loan.amount / 2);
        assertTrue(_views().getIsLoanActive(loan.id), "a partial repay keeps the loan");
        uint256 borrowerBefore = token0.balanceOf(borrower);
        _repay(borrower, loan.id, _views().getLoan(loan.id).amount);
        assertFalse(_views().getIsLoanActive(loan.id), "the loan is closed");
        assertGt(token0.balanceOf(borrower), borrowerBefore, "the collateral comes back");
        (, uint256 loans1) = LiveLoans.count(_views());
        assertEq(loans1, 0, "no token1 loan is left");
    }

    function test_liquidate_singleTickAfterAPriceMove() public {
        OpenedLoan memory loan = _borrow(false, borrower, 5 * _unit1(), 300);

        _pushLoanPriceAbove(false, loan.tick + _ticksFor(100));
        assertTrue(_views().getIsLoanActive(loan.id), "a price move alone liquidates nothing");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        LiquidationResult memory result = pair.liquidate(100);
        _ok("liquidated");

        assertEq(result.liquidatedTicks1, 1, "one tick liquidated");
        assertEq(result.totalPositions1, 1, "one position liquidated");
        assertApproxEqRel(result.totalAmount1, loan.amount, 0.01e18, "the whole loan liquidated");
        assertFalse(_views().getIsLoanActive(loan.id), "the loan is gone");
    }

    function test_liquidate_cascadesOverTheToken1Ladder() public {
        (OpenedLoan[5] memory loans, LiquidationResult memory result) = _cascade(false);
        assertEq(result.liquidatedTicks1, 5, "five ticks liquidated");
        assertEq(result.totalPositions1, 5, "five positions liquidated");
        assertEq(result.liquidatedTicks0, 0, "no token0 tick liquidated");
        for (uint256 i; i < 5; ++i) {
            assertFalse(_views().getIsLoanActive(loans[i].id), "every loan of the ladder is gone");
        }
    }

    function test_liquidate_cascadesOverTheToken0Ladder() public {
        (OpenedLoan[5] memory loans, LiquidationResult memory result) = _cascade(true);
        assertEq(result.liquidatedTicks0, 5, "five ticks liquidated");
        assertEq(result.totalPositions0, 5, "five positions liquidated");
        assertEq(result.liquidatedTicks1, 0, "no token1 tick liquidated");
        for (uint256 i; i < 5; ++i) {
            assertFalse(_views().getIsLoanActive(loans[i].id), "every loan of the ladder is gone");
        }
    }

    function _tierUnderTest() internal pure virtual returns (Tier memory tier_);

    function _swapPriceToleranceBps() internal pure virtual returns (uint16 toleranceBps_) {
        toleranceBps_ = DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS;
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = _tierUnderTest().id;
    }

    function _createGenesisPair(uint128 genesis0, uint128 genesis1) internal override returns (IUniPoolPair pair_) {
        Tier memory tier = _tierUnderTest();
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.borrowRisk.tickRangeSize = tier.rangeSize;
        config.borrowRisk.tickBuffer = tier.tickBuffer;
        config.curve.swapPriceToleranceBps = _swapPriceToleranceBps();
        (pair_,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), tier.id, genesis0, genesis1, lp, config
        );
    }

    function _crossOrderLadders() internal returns (int24[4] memory bidTicks_, int24[4] memory askTicks_) {
        uint128 unit0 = _unit0();
        uint128 unit1 = _unit1();
        uint256[4] memory bids;
        uint256[4] memory asks;
        for (uint256 i; i < 4; ++i) {
            bidTicks_[i] = _tickBelowSpot(150 * (i + 1));
            askTicks_[i] = _tickAboveSpot(150 * (i + 1));
            bids[i] = _place(maker, true, bidTicks_[i], unit0, false);
            asks[i] = _place(maker, false, askTicks_[i], unit1, false);
        }

        _pushSpotBelow(bidTicks_[3]);
        for (uint256 i; i < 4; ++i) {
            uint256 collected = _collect(maker, bids[i]);
            uint256 price = _priceAt(bidTicks_[i]);
            assertGe(collected * price + 2 * price, uint256(unit0) * 1e18, "a crossed bid is paid at its tick price");
            assertLe(
                collected * price * BPS, uint256(unit0) * 1e18 * (BPS + MAX_FEE_BPS), "a crossed bid is paid no more"
            );
        }

        _pushSpotAbove(askTicks_[3]);
        for (uint256 i; i < 4; ++i) {
            uint256 collected = _collect(maker, asks[i]);
            uint256 price = _priceAt(askTicks_[i]);
            assertGe(collected * 1e18 + 2e18, uint256(unit1) * price, "a crossed ask is paid at its tick price");
            assertLe(
                collected * 1e18 * BPS, uint256(unit1) * price * (BPS + MAX_FEE_BPS), "a crossed ask is paid no more"
            );
        }
        for (uint256 i; i < 4; ++i) {
            assertEq(_views().getOrder(bids[i]).owner, address(0), "every bid of the ladder is settled");
            assertEq(_views().getOrder(asks[i]).owner, address(0), "every ask of the ladder is settled");
        }
    }

    function _cascade(bool isToken0) internal returns (OpenedLoan[5] memory loans_, LiquidationResult memory result_) {
        uint128 want = 2 * (isToken0 ? _unit0() : _unit1());
        for (uint256 i; i < 5; ++i) {
            loans_[i] = _borrow(isToken0, borrower, want, 150 * (i + 1));
            if (i != 0) assertGt(loans_[i].tick, loans_[i - 1].tick, "the ladder ascends");
        }
        assertEq(
            isToken0 ? _views().getLowestTick0() : _views().getLowestTick1(),
            loans_[0].tick,
            "the first rung is the lowest tick"
        );

        _pushLoanPriceAbove(isToken0, loans_[4].tick + _ticksFor(100));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        result_ = pair.liquidate(100);
        _ok("cascade");
    }

    function _place(address who, bool inputIsToken0, int24 tick, uint128 amount, bool lent)
        internal
        returns (uint256 id_)
    {
        MockERC20 tokenIn = inputIsToken0 ? token0 : token1;
        tokenIn.mint(who, amount);
        vm.startPrank(who);
        tokenIn.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(inputIsToken0, tick, amount, lent, address(0));
        vm.stopPrank();
        _ok("place");
    }

    function _collect(address who, uint256 id) internal returns (uint256 collected_) {
        vm.prank(who);
        (collected_,) = pair.collectOrder(id, address(0));
        _ok("collect");
    }

    function _cancel(address who, uint256 id, uint256 amountOut, bool requireCash)
        internal
        returns (uint256 cancelled_)
    {
        vm.prank(who);
        cancelled_ = pair.cancelOrder(id, amountOut, requireCash, address(0));
        _ok("cancel");
    }

    function _fillQuoted(bool isToken0Out, int24 tick, uint128 amountIn)
        internal
        returns (uint128 out_, uint128 used_)
    {
        (uint128 quotedOut, uint128 quotedUsed) = _views().quoteFillTick(isToken0Out, tick, amountIn);
        MockERC20 tokenIn = isToken0Out ? token1 : token0;
        tokenIn.mint(taker, quotedUsed);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        (out_, used_) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        _ok("fillTick");
        assertEq(out_, quotedOut, "the fill delivers its quote");
        assertEq(used_, quotedUsed, "the fill charges its quote");
    }

    function _swapQuoted(bool isToken0Out, uint128 amountIn) internal {
        (uint128 quoted,,,) = _views().quoteAmountOut(isToken0Out, amountIn);
        MockERC20 tokenOut = isToken0Out ? token0 : token1;
        uint256 balanceBefore = tokenOut.balanceOf(taker);
        _swapDir(isToken0Out, amountIn);
        assertEq(tokenOut.balanceOf(taker) - balanceBefore, quoted, "the swap delivers its quote");
    }

    function _pushSpotBelow(int24 tick) internal {
        (, uint128 genesis1) = _genesis();
        for (uint256 i; i < 80 && _spotTickOnGrid() >= tick; ++i) {
            _swapQuoted(true, genesis1 / 25);
        }
        assertLt(_spotTickOnGrid(), tick, "the swaps took the spot below the tick");
    }

    function _pushSpotAbove(int24 tick) internal {
        (uint128 genesis0,) = _genesis();
        for (uint256 i; i < 80 && _spotTickOnGrid() <= tick; ++i) {
            _swapQuoted(false, genesis0 / 25);
        }
        assertGt(_spotTickOnGrid(), tick, "the swaps took the spot above the tick");
    }

    function _pushLoanPriceAbove(bool isToken0, int24 tick) internal {
        (uint128 genesis0, uint128 genesis1) = _genesis();
        for (uint256 i; i < 80 && _loanTickAt(isToken0, _loanPrice(isToken0)) <= tick; ++i) {
            _swapDir(isToken0, isToken0 ? genesis1 / 25 : genesis0 / 25);
        }
        assertGt(_loanTickAt(isToken0, _loanPrice(isToken0)), tick, "the swaps took the loan price above the tick");
    }

    function _loanTickAbove(bool isToken0, uint256 bpsAbove) internal returns (int24 tick_) {
        pair.updateState();
        tick_ = _loanTickAt(isToken0, _loanPrice(isToken0) * (BPS + bpsAbove) / BPS) + _views().getTickBuffer();
    }

    function _borrow(bool isToken0, address who, uint128 want, uint256 bpsAbove)
        internal
        returns (OpenedLoan memory loan_)
    {
        int24 tick = _loanTickAbove(isToken0, bpsAbove);
        loan_ = _borrowAt(isToken0, who, tick, _borrowable(isToken0, tick, want));
    }

    function _borrowAt(bool isToken0, address who, int24 tick, uint128 amount)
        internal
        returns (OpenedLoan memory loan_)
    {
        assertGt(amount, 0, "the tick admits a loan");
        loan_.tick = tick;
        loan_.amount = amount;
        MockERC20 collateralToken = isToken0 ? token1 : token0;
        (uint128 genesis0, uint128 genesis1) = _genesis();
        collateralToken.mint(who, isToken0 ? genesis1 : genesis0);
        vm.startPrank(who);
        collateralToken.approve(address(pair), type(uint256).max);
        (loan_.id, loan_.collateral) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
        _ok("borrow");
        assertEq(_views().getLoan(loan_.id).tick, tick, "the loan rests at its liquidation tick");
    }

    function _move(address who, LoanId id, int24 tick) internal returns (uint128 collateral_) {
        vm.prank(who);
        collateral_ = pair.moveLoanTick(
            MoveLoanTickParams({
                loanId: id, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
            })
        );
        _ok("move");
    }

    function _repay(address who, LoanId id, uint128 amount) internal {
        LoanInfo memory loan = _views().getLoan(id);
        MockERC20 debtToken = loan.isToken0 ? token0 : token1;
        debtToken.mint(who, 2 * uint256(loan.amount));
        vm.startPrank(who);
        debtToken.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        _ok("repay");
    }

    function _unit0() internal pure returns (uint128 unit_) {
        (uint128 genesis0,) = _genesis();
        unit_ = genesis0 / 1000;
    }

    function _unit1() internal pure returns (uint128 unit_) {
        (, uint128 genesis1) = _genesis();
        unit_ = genesis1 / 1000;
    }

    function _priceAt(int24 tick) internal view returns (uint256 price_) {
        price_ = _views().calcPriceAtTick(tick, RAY, RAY, false);
    }

    function _tickAt(uint256 price, bool roundUp) internal view returns (int24 tick_) {
        tick_ = _views().calcTickAtPrice(price, RAY, RAY, roundUp);
    }

    function _spotTickOnGrid() internal view returns (int24 tick_) {
        tick_ = _tickAt(pair.spotWad(), false);
    }

    function _tickBelowSpot(uint256 bps) internal view returns (int24 tick_) {
        tick_ = _tickAt(pair.spotWad() * (BPS - bps) / BPS, false);
    }

    function _tickAboveSpot(uint256 bps) internal view returns (int24 tick_) {
        tick_ = _tickAt(pair.spotWad() * (BPS + bps) / BPS, true);
    }

    function _ticksFor(uint256 bps) internal view returns (int24 ticks_) {
        uint256 spot = pair.spotWad();
        ticks_ = _tickAt(spot * (BPS + bps) / BPS, true) - _tickAt(spot, true);
    }

    function _loanPrice(bool isToken0) internal view returns (uint256 price_) {
        uint256 spot = pair.spotWadUp();
        price_ = isToken0 ? uint256(1e36) / spot : spot;
    }

    function _loanTickAt(bool isToken0, uint256 price) internal view returns (int24 tick_) {
        tick_ = _views()
            .calcTickAtPrice(
                price,
                isToken0 ? _views().getInterestMultiplier0() : _views().getInterestMultiplier1(),
                _views().previewYieldAccumulator(isToken0),
                true
            );
    }

    function _borrowable(bool isToken0, int24 tick, uint128 want) internal view returns (uint128 amount_) {
        (uint256 onTick, uint256 inRange) = _views().getAvailableBorrow(tick, isToken0);
        amount_ = uint128(FixedPointMathLib.min(want, FixedPointMathLib.min(onTick, inRange)));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairTickTierFlowsOnePercentTest is UniPoolPairTickTierFlows {
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _tierUnderTest() internal pure override returns (Tier memory tier_) {
        tier_ = Tier({
            id: 10_000, lnBase: OnePercentGrid.LN_BASE, rangeSize: DefaultPairConfig.TICK_RANGE_SIZE, tickBuffer: 12
        });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairTickTierFlowsTenthPercentTest is UniPoolPairTickTierFlows {
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _tierUnderTest() internal pure override returns (Tier memory tier_) {
        tier_ = Tier({ id: 1000, lnBase: 999_500_333_083_533, rangeSize: 25, tickBuffer: 120 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairTickTierFlowsBasisPointTest is UniPoolPairTickTierFlows {
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _tierUnderTest() internal pure override returns (Tier memory tier_) {
        tier_ = Tier({ id: 100, lnBase: 99_995_000_333_308, rangeSize: 100, tickBuffer: 1200 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairTickTierFlowsBeyondInt16Test is UniPoolPairTickTierFlows {
    function test_swap_ordersFillAcrossTheInt16Boundary() public {
        (int24[4] memory bidTicks, int24[4] memory askTicks) = _crossOrderLadders();
        assertGt(bidTicks[0], type(int16).max, "the first bid rests above the int16 range");
        assertLt(bidTicks[3], type(int16).max, "the last bid rests inside the int16 range");
        assertGt(askTicks[0], type(int16).max, "every ask rests above the int16 range");
    }

    function test_liquidate_token1LadderRestsAboveTheInt16Range() public {
        (OpenedLoan[5] memory loans, LiquidationResult memory result) = _cascade(false);
        assertGt(loans[0].tick, type(int16).max, "the whole ladder rests above the int16 range");
        assertEq(result.liquidatedTicks1, 5, "five ticks liquidated");
    }

    function test_liquidate_token0LadderCrossesTheInt16Boundary() public {
        (OpenedLoan[5] memory loans, LiquidationResult memory result) = _cascade(true);
        assertLt(loans[0].tick, type(int16).min, "the first rung rests below the int16 range");
        assertGt(loans[4].tick, type(int16).min, "the last rung rests inside the int16 range");
        assertEq(result.liquidatedTicks0, 5, "five ticks liquidated");
    }

    function test_moveLoanTick_crossesTheInt16Boundary() public {
        int24 outside = _loanTickAbove(true, 150);
        int24 inside = outside + _ticksFor(300);
        assertLt(outside, type(int16).min, "the loan starts below the int16 range");
        assertGt(inside, type(int16).min, "the destination is inside the int16 range");
        uint128 amount = _borrowable(true, inside, _borrowable(true, outside, 2 * _unit0()));
        OpenedLoan memory loan = _borrowAt(true, borrower, outside, amount);
        assertEq(_views().getLowestTick0(), outside, "the lowest token0 tick rests below the int16 range");

        uint128 collateralUp = _move(borrower, loan.id, inside);
        assertEq(_views().getLowestTick0(), inside, "the lowest tick follows the loan into the int16 range");
        assertGt(collateralUp, loan.collateral, "a higher liquidation price takes more collateral");

        uint128 collateralBack = _move(borrower, loan.id, outside);
        assertEq(_views().getLowestTick0(), outside, "the lowest tick follows the loan back out");
        assertLt(collateralBack, collateralUp, "the way back releases collateral");

        _repay(borrower, loan.id, loan.amount);
        assertFalse(_views().getIsLoanActive(loan.id), "the loan is closed");
        (uint256 loans0,) = LiveLoans.count(_views());
        assertEq(loans0, 0, "no token0 loan is left");
    }

    function test_placeOrder_restsARegionAwayAndStaysSearchable() public {
        uint128 unit = _unit0() / 100;
        int24 near = _tickBelowSpot(150);
        int24 far = _tickAt(pair.spotWad() / 1000, false);
        assertLt(far, type(int16).min, "the far order rests below the int16 range");
        uint256 farId = _place(maker, true, far, unit, false);
        uint256 nearId = _place(maker, true, near, unit, false);

        _pushSpotBelow(near);
        assertGt(_collect(maker, nearId), 0, "the near order filled with the far one resting");

        uint256 farPrice = _priceAt(far);
        (uint128 out0,) = _fillQuoted(true, far, uint128(uint256(unit) * 2e18 / farPrice));
        assertApproxEqAbs(out0, unit, 2, "the far wall fills at its own tick");
        assertGe(_collect(maker, farId) * farPrice + 2 * farPrice, uint256(out0) * 1e18, "the far maker is paid");
        assertEq(_views().getOrder(nearId).owner, address(0), "the near order is settled");
        assertEq(_views().getOrder(farId).owner, address(0), "the far order is settled");
    }

    function _tierUnderTest() internal pure override returns (Tier memory tier_) {
        tier_ = Tier({ id: 100, lnBase: 99_995_000_333_308, rangeSize: 100, tickBuffer: 50 });
    }

    function _swapPriceToleranceBps() internal pure override returns (uint16 toleranceBps_) {
        toleranceBps_ = type(uint16).max;
    }

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (2_730_000e18, 100_000e18);
    }
}
