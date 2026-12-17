// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, LoanId, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

contract UniPoolPairBandWalkMatrixFuzzTest is UniPoolPairWallSwapMatrixFixture {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant DISPLACE_BPS = 1000;
    uint256 internal constant MAX_TRADE_BPS = 300;
    uint256 internal constant MAX_CHUNKS = 20;
    uint256 internal constant KEPT_GAIN_NUMERATOR = 3;
    uint256 internal constant KEPT_GAIN_DENOMINATOR = 4;
    uint256 internal constant BLOCK_TIME = 12;
    uint256 internal constant MAX_BLOCKS = 40;
    uint256 internal constant MAX_MARGIN_TICKS = 20;
    uint256 internal constant LOAN_DIVISOR = 200;
    uint256 internal constant MAX_PUSH_BPS = 3000;
    uint256 internal constant PUSH_SEARCH_STEPS = 24;
    uint256 internal constant MIN_DEPTH_PCT = 10;
    uint256 internal constant MAX_DEPTH_PCT = 300;
    uint8 internal constant NOT_RUN = 0;
    uint8 internal constant BORROWED = 1;
    uint8 internal constant FLOOR_REFUSED = 2;

    struct Split {
        bool ran;
        uint256 oneShot;
        uint256 flat;
        uint256 walked;
    }

    struct Delay {
        bool ran;
        uint256 frozen;
        uint256 walked;
        bool frozenIdleDue;
        bool walkedIdleDue;
        uint256 anchor;
        uint256 spot;
    }

    function _bandShape(uint256 seed) internal pure returns (Shape memory s_) {
        s_ = _seededShape(seed);
        if (s_.fee == DYNAMIC_FEE || s_.fee == UTILIZATION_FEE) s_.fee = STATIC_FEE;
    }

    function _openTheBandFor(bool isToken0Out) internal returns (bool ok_) {
        ok_ = _otherSwap(uint128(_reserveIn(!isToken0Out) * DISPLACE_BPS / BPS), !isToken0Out);
        _nextBlock(BLOCK_TIME);
        pair.updateState();
    }

    function _trade(uint256 seed, bool isToken0Out) internal view returns (uint128 amountIn_) {
        amountIn_ = uint128(_reserveIn(isToken0Out) * bound(seed, 1, MAX_TRADE_BPS) / BPS);
    }

    function _take(uint128 amountIn, bool isToken0Out) internal returns (bool ok_, uint256 out_) {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        uint256 before = tout.balanceOf(taker);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ok_ = true;
            out_ = tout.balanceOf(taker) - before;
        } catch { }
        vm.stopPrank();
    }

    function _walks(uint256 walkSeed, uint8 walks, bool isToken0Out) internal returns (bool ok_) {
        ok_ = true;
        for (uint256 i; i < walks && ok_; ++i) {
            (ok_,) = _take(_trade(uint256(keccak256(abi.encode(walkSeed, i))), isToken0Out), isToken0Out);
        }
    }

    function _split(uint128 total, uint256 n, bool isToken0Out, bool flat) internal returns (bool ok_, uint256 out_) {
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        ok_ = true;
        for (uint256 i; i < n && ok_; ++i) {
            uint256 got;
            (ok_, got) = _take(uint128(total / n), isToken0Out);
            out_ += got;
            if (flat) pair.extSetBand(buy, sell);
        }
    }

    function _splitOutcome(Shape memory s, uint256 amountSeed, uint256 n, bool isToken0Out)
        internal
        returns (Split memory o_)
    {
        _openShape(s);
        if (!_openTheBandFor(isToken0Out)) return o_;
        n = bound(n, 2, MAX_CHUNKS);
        uint128 total = _trade(amountSeed, isToken0Out);
        total -= uint128(total % n);
        uint256 snap = vm.snapshotState();
        bool ok;
        (ok, o_.oneShot) = _take(total, isToken0Out);
        vm.revertToState(snap);
        bool okFlat;
        (okFlat, o_.flat) = _split(total, n, isToken0Out, true);
        vm.revertToState(snap);
        bool okWalked;
        (okWalked, o_.walked) = _split(total, n, isToken0Out, false);
        o_.ran = ok && okFlat && okWalked;
    }

    function _splitKeepsUnderThreeQuartersOfTheFlatRestartGain(
        uint256 shapeSeed,
        uint256 amountSeed,
        uint256 n,
        bool isToken0Out
    ) internal returns (bool ran_) {
        Shape memory s = _bandShape(shapeSeed);
        Split memory o = _splitOutcome(s, amountSeed, n, isToken0Out);
        if (!o.ran) return false;
        string memory name = _shapeName(s);
        assertLe(o.walked, o.flat, string.concat(name, ": the walk gives a split more than the flat restart"));
        uint256 flatGain = o.flat > o.oneShot ? o.flat - o.oneShot : 0;
        uint256 walkedGain = o.walked > o.oneShot ? o.walked - o.oneShot : 0;
        assertLe(
            walkedGain * KEPT_GAIN_DENOMINATOR,
            flatGain * KEPT_GAIN_NUMERATOR + KEPT_GAIN_DENOMINATOR,
            string.concat(name, ": the split keeps three quarters of the flat restart gain")
        );
        _check(name);
        ran_ = true;
    }

    function _feeRowSplitNeverGetsMoreThanTheFlatRestart(
        uint256 shapeSeed,
        uint256 amountSeed,
        uint256 n,
        bool isToken0Out,
        bool utilization
    ) internal returns (bool ran_) {
        Shape memory s = _seededShape(shapeSeed);
        s.fee = utilization ? UTILIZATION_FEE : DYNAMIC_FEE;
        Split memory o = _splitOutcome(s, amountSeed, n, isToken0Out);
        if (!o.ran) return false;
        assertLe(o.walked, o.flat, string.concat(_shapeName(s), ": the walk gives a split more than the flat restart"));
        _check(_shapeName(s));
        ran_ = true;
    }

    function _roundTripAndSandwich(
        uint256 shapeSeed,
        uint256 frontSeed,
        uint256 victimSeed,
        bool isToken0Out,
        bool open
    ) internal returns (bool ran_) {
        Shape memory s = _bandShape(shapeSeed);
        _openShape(s);
        if (open && !_openTheBandFor(isToken0Out)) return false;
        uint128 front = _trade(frontSeed, isToken0Out);
        uint256 snap = vm.snapshotState();
        (bool ok, uint256 got) = _take(front, isToken0Out);
        if (!ok) return false;
        (bool okBack, uint256 back) = _take(uint128(got), !isToken0Out);
        if (!okBack) return false;
        assertLt(back, front, string.concat(_shapeName(s), ": the round trip"));
        _check(_shapeName(s));
        vm.revertToState(snap);
        (ok, got) = _take(front, isToken0Out);
        (bool okVictim,) = _take(_trade(victimSeed, isToken0Out), isToken0Out);
        if (!ok || !okVictim) return false;
        (okBack, back) = _take(uint128(got), !isToken0Out);
        if (!okBack) return false;
        assertLt(back, front, string.concat(_shapeName(s), ": the sandwich"));
        _check(_shapeName(s));
        ran_ = true;
    }

    function _quotesBookTheSwapAfterWalks(
        uint256 shapeSeed,
        uint256 walkSeed,
        uint256 amountSeed,
        uint8 walks,
        bool isToken0Out
    ) internal returns (bool ran_) {
        Shape memory s = _seededShape(shapeSeed);
        _openShape(s);
        if (!_openTheBandFor(isToken0Out)) return false;
        if (!_walks(walkSeed, uint8(bound(walks, 1, 3)), isToken0Out)) return false;
        uint128 amountIn = _trade(amountSeed, isToken0Out);
        (bool quoted, uint128 viaPair) = _quotedOut(isToken0Out, amountIn);
        if (quoted) {
            (uint128 viaQuoter,,,) = quoter.quoteAmountOut(address(pair), address(_tokenIn(isToken0Out)), amountIn);
            assertEq(viaQuoter, viaPair, _shapeName(s));
        }
        (ran_,) = _assertWallSwap(isToken0Out, amountIn, 0, _shapeName(s));
    }

    function _aBorrowAfterWalksCoversTheSwapItStandsFor(
        uint256 shapeSeed,
        uint256 walkSeed,
        uint256 amountSeed,
        uint256 margin,
        uint256 penaltyBps,
        uint8 walks,
        bool isToken0
    ) internal returns (uint8 outcome_) {
        Shape memory s = _seededShape(shapeSeed);
        _openShape(s);
        try factory.setLiquidationPenaltyBps(
            uint16(bound(penaltyBps, 0, DefaultPairConfig.LIQUIDATION_PENALTY_BPS)), _pairList()
        ) { }
            catch { }
        if (!_openTheBandFor(isToken0)) return NOT_RUN;
        if (!_walks(walkSeed, uint8(bound(walks, 1, 3)), isToken0)) return NOT_RUN;
        BorrowParams memory bp = _borrowParams(isToken0, 0, int24(int256(bound(margin, 0, MAX_MARGIN_TICKS))));
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(bp.loanParams.liquidationTick, isToken0);
        uint256 capacity = onTick < inRange ? onTick : inRange;
        if (capacity == 0) return NOT_RUN;
        bp.loanParams.amountOut = uint128(bound(amountSeed, 1, capacity));
        uint128 needIn;
        try _p().quoteAmountIn(isToken0, bp.loanParams.amountOut) returns (uint128 quotedIn, uint128) {
            needIn = quotedIn;
        } catch {
            return NOT_RUN;
        }
        MockERC20Flex collateral = _tokenIn(isToken0);
        collateral.mint(borrower, type(uint128).max);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128 paid, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            assertGe(paid, needIn, string.concat(_shapeName(s), ": a borrow after walks costs less than the swap"));
            outcome_ = BORROWED;
        } catch (bytes memory err) {
            if (bytes4(err) == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector) outcome_ = FLOOR_REFUSED;
        }
        vm.stopPrank();
    }

    function _aSellerAfterARawSaleAndAPartBuyBackPricesAsWithoutTheWalk(
        uint256 shapeSeed,
        uint256 saleSeed,
        uint256 backSeed,
        uint256 probeSeed,
        bool isToken0Out
    ) internal returns (bool ran_) {
        Shape memory s = _seededShape(shapeSeed);
        _openShape(s);
        _nextBlock(_p().getPriceDecay() + BLOCK_TIME);
        pair.updateState();
        (uint256 buyBefore, uint256 sellBefore) = _p().getPriceBand();
        if (!_rawSaleAndPartBuyBackKeepTheSellersAnchor(saleSeed, backSeed, isToken0Out, _shapeName(s))) return false;
        ran_ = _nextSalePricesAsWithoutTheWalk(
            _trade(probeSeed, isToken0Out), isToken0Out, buyBefore, sellBefore, _shapeName(s)
        );
    }

    function _rawSaleAndPartBuyBackKeepTheSellersAnchor(
        uint256 saleSeed,
        uint256 backSeed,
        bool isToken0Out,
        string memory name
    ) internal returns (bool ok_) {
        (uint256 buyBefore, uint256 sellBefore) = _p().getPriceBand();
        uint256 got;
        (ok_, got) = _take(_trade(saleSeed, isToken0Out), isToken0Out);
        if (!ok_) return false;
        (ok_,) = _take(uint128(got * bound(backSeed, 1, 99) / 100), !isToken0Out);
        if (!ok_) return false;
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        if (isToken0Out) {
            assertEq(sell, sellBefore, string.concat(name, ": the raw sale or the buy-back moved priceSell"));
        } else {
            assertEq(buy, buyBefore, string.concat(name, ": the raw sale or the buy-back moved priceBuy"));
        }
    }

    function _nextSalePricesAsWithoutTheWalk(
        uint128 probe,
        bool isToken0Out,
        uint256 buyBefore,
        uint256 sellBefore,
        string memory name
    ) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        uint256 next;
        (ok_, next) = _take(probe, isToken0Out);
        vm.revertToState(snap);
        pair.extSetBand(buyBefore, sellBefore);
        (bool okFlat, uint256 flat) = _take(probe, isToken0Out);
        assertEq(ok_, okFlat, string.concat(name, ": the next sale lands as it does without the buy-back's walk"));
        assertEq(next, flat, string.concat(name, ": the buy-back's walk reached the next sale"));
    }

    function _borrowNearTheLendingPrice(bool isToken0) internal returns (LoanId loanId_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        BorrowParams memory bp = _borrowParams(isToken0, uint128((isToken0 ? r0 : r1) / LOAN_DIVISOR), 1);
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(bp.loanParams.liquidationTick, isToken0);
        uint256 capacity = onTick < inRange ? onTick : inRange;
        if (capacity < bp.loanParams.amountOut) bp.loanParams.amountOut = uint128(capacity / 2);
        if (bp.loanParams.amountOut == 0) return loanId_;
        MockERC20Flex collateral = _tokenIn(isToken0);
        collateral.mint(borrower, type(uint128).max);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            loanId_ = id;
        } catch { }
        vm.stopPrank();
    }

    function _blocksUntilLiquidated(LoanId loanId) internal returns (uint256 blocks_) {
        for (; blocks_ < MAX_BLOCKS; ++blocks_) {
            pair.liquidate();
            if (!LoanBook.getIsLoanActive(_p(), loanId)) return blocks_;
            _nextBlock(BLOCK_TIME);
        }
    }

    function _dueOnceTheBandSettles(LoanId loanId) internal returns (bool due_) {
        uint256 snap = vm.snapshotState();
        _nextBlock(_p().getPriceDecay() + BLOCK_TIME);
        pair.liquidate();
        due_ = !LoanBook.getIsLoanActive(_p(), loanId);
        vm.revertToState(snap);
    }

    function _pushes(uint256 amountIn, bool isToken0, LoanId loanId) internal returns (bool due_) {
        uint256 snap = vm.snapshotState();
        (bool ok,) = _take(uint128(amountIn), isToken0);
        due_ = ok && _dueOnceTheBandSettles(loanId);
        vm.revertToState(snap);
    }

    function _pushPastTheLoan(LoanId loanId, bool isToken0, uint256 depth) internal returns (bool ok_, uint256 out_) {
        uint256 hi = _reserveIn(isToken0) * MAX_PUSH_BPS / BPS;
        if (!_pushes(hi, isToken0, loanId)) return (false, 0);
        uint256 lo;
        for (uint256 i; i < PUSH_SEARCH_STEPS; ++i) {
            uint256 mid = (lo + hi) / 2;
            if (_pushes(mid, isToken0, loanId)) hi = mid;
            else lo = mid;
        }
        (ok_, out_) = _take(uint128(hi * (100 + depth) / 100), isToken0);
    }

    function _walkAfterACrash(uint256 shapeSeed, uint256 pushSeed, uint256 walkSeed, bool isToken0, bool roundTrip)
        internal
        returns (Delay memory d_)
    {
        _openShape(_seededShape(shapeSeed));
        LoanId loanId = _borrowNearTheLendingPrice(isToken0);
        if (LoanId.unwrap(loanId) == 0) return d_;
        uint256 depth = bound(pushSeed, MIN_DEPTH_PCT, MAX_DEPTH_PCT);
        (bool ok, uint256 pushed) = _pushPastTheLoan(loanId, isToken0, depth);
        if (!ok) return d_;
        _nextBlock(BLOCK_TIME);
        pair.updateState();
        if (!LoanBook.getIsLoanActive(_p(), loanId)) return d_;
        (uint256 buy, uint256 sell) = _p().getPriceBand();
        uint256 got;
        (ok, got) = _take(uint128(pushed * bound(walkSeed, 1, 100 * depth / (100 + depth)) / 100), !isToken0);
        if (!ok) return d_;
        if (roundTrip) {
            (ok,) = _take(uint128(got), isToken0);
            if (!ok) return d_;
        }
        if (!LoanBook.getIsLoanActive(_p(), loanId)) return d_;
        (uint256 walkedBuy, uint256 walkedSell) = _p().getPriceBand();
        (d_.anchor, d_.spot) = (isToken0 ? walkedBuy : walkedSell, pair.spotWad());
        uint256 snap = vm.snapshotState();
        pair.extSetBand(buy, sell);
        d_.frozenIdleDue = _dueOnceTheBandSettles(loanId);
        d_.frozen = _blocksUntilLiquidated(loanId);
        vm.revertToState(snap);
        d_.walkedIdleDue = _dueOnceTheBandSettles(loanId);
        d_.walked = _blocksUntilLiquidated(loanId);
        d_.ran = d_.frozen < MAX_BLOCKS;
    }

    function _aWalkNeverLiquidatesEarlierAndAnIdlePriceDecayEndsIt(
        uint256 shapeSeed,
        uint256 pushSeed,
        uint256 walkSeed,
        bool isToken0,
        bool roundTrip
    ) internal returns (bool ran_) {
        Delay memory d = _walkAfterACrash(shapeSeed, pushSeed, walkSeed, isToken0, roundTrip);
        if (!d.ran) return false;
        assertGe(d.walked, d.frozen, "the walk liquidated a loan earlier than the flat restart");
        assertEq(d.walkedIdleDue, d.frozenIdleDue, "an idle priceDecay after the walk left its lending effect");
        ran_ = true;
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    /// forge-config: default.isolate = false
    /// forge-config: ci.isolate = false
    function testFuzz_bandWalk_anyMatrixPair_splitInOneTransactionKeepsUnderThreeQuartersOfTheFlatRestartGain(
        uint256 shapeSeed,
        uint256 amountSeed,
        uint256 n,
        bool isToken0Out
    ) public {
        vm.assume(_splitKeepsUnderThreeQuartersOfTheFlatRestartGain(shapeSeed, amountSeed, n, isToken0Out));
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_bandWalk_anyMatrixPair_splitAcrossTransactionsKeepsUnderThreeQuartersOfTheFlatRestartGain(
        uint256 shapeSeed,
        uint256 amountSeed,
        uint256 n,
        bool isToken0Out
    ) public {
        vm.assume(_splitKeepsUnderThreeQuartersOfTheFlatRestartGain(shapeSeed, amountSeed, n, isToken0Out));
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_bandWalk_dynamicAndUtilizationFeeRows_splitNeverGetsMoreThanTheFlatRestart(
        uint256 shapeSeed,
        uint256 amountSeed,
        uint256 n,
        bool isToken0Out,
        bool utilization
    ) public {
        vm.assume(_feeRowSplitNeverGetsMoreThanTheFlatRestart(shapeSeed, amountSeed, n, isToken0Out, utilization));
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_bandWalk_anyMatrixPair_roundTripAndSandwichNeverReturnMoreThanTheyPaid(
        uint256 shapeSeed,
        uint256 frontSeed,
        uint256 victimSeed,
        bool isToken0Out,
        bool open
    ) public {
        vm.assume(_roundTripAndSandwich(shapeSeed, frontSeed, victimSeed, isToken0Out, open));
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_bandWalk_anyMatrixPair_quotesBookTheSwapAfterWalks(
        uint256 shapeSeed,
        uint256 walkSeed,
        uint256 amountSeed,
        uint8 walks,
        bool isToken0Out
    ) public {
        vm.assume(_quotesBookTheSwapAfterWalks(shapeSeed, walkSeed, amountSeed, walks, isToken0Out));
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_bandWalk_anyMatrixPair_aBorrowAfterWalksCoversTheSwapItStandsFor(
        uint256 shapeSeed,
        uint256 walkSeed,
        uint256 amountSeed,
        uint256 margin,
        uint256 penaltyBps,
        uint8 walks,
        bool isToken0
    ) public {
        vm.assume(
            _aBorrowAfterWalksCoversTheSwapItStandsFor(
                shapeSeed, walkSeed, amountSeed, margin, penaltyBps, walks, isToken0
            ) != NOT_RUN
        );
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_bandWalk_anyMatrixPair_aSellerAfterARawSaleAndAPartBuyBackPricesAsWithoutTheWalk(
        uint256 shapeSeed,
        uint256 saleSeed,
        uint256 backSeed,
        uint256 probeSeed,
        bool isToken0Out
    ) public {
        vm.assume(
            _aSellerAfterARawSaleAndAPartBuyBackPricesAsWithoutTheWalk(
                shapeSeed, saleSeed, backSeed, probeSeed, isToken0Out
            )
        );
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_bandWalk_anyMatrixPair_aWalkNeverLiquidatesEarlierAndAnIdlePriceDecayEndsIt(
        uint256 shapeSeed,
        uint256 pushSeed,
        uint256 walkSeed,
        bool isToken0,
        bool roundTrip
    ) public {
        vm.assume(
            _aWalkNeverLiquidatesEarlierAndAnIdlePriceDecayEndsIt(shapeSeed, pushSeed, walkSeed, isToken0, roundTrip)
        );
    }
}
