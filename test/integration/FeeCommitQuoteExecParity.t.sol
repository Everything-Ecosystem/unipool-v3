// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowParams, FillTickParams, LoanParams, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA, MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { ceilingCurvePairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import {
    MockERC20Dec6,
    UniPoolPairFillTickFixture,
    UniPoolPairFillTickFixture,
    UniPoolPairFillTickFixture,
    UniPoolPairFillTickFixture
} from "./UniPoolPairFillTick.t.sol";
import { MockERC20, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPairViews;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract FeeCommitQuoteExecParity is UniPoolPairFillTickFixture {
    function _ps() internal view returns (IUniPoolPair[] memory list) {
        list = new IUniPoolPair[](1);
        list[0] = IUniPoolPair(address(pair));
    }

    function _applyFeeMode(uint8 mode) internal {
        IUniPoolPair[] memory ps = _ps();
        uint8 m = mode % 3;
        if (m == 1) {
            factory.setLiquidationPenaltyBps(3900, ps);
            factory.setFees(300_000, 40_000, 1000, 0, 0, 0, 0, ps);
        } else if (m == 2) {
            factory.setLiquidationPenaltyBps(3900, ps);
            factory.setFees(20_000, 20_000, 1000, 0, 0, 0, 0, ps);
            factory.setDynamicFee(300_000, 5e15, ps);
        }
    }

    function extPlace(bool inputIsToken0, uint128 amt, uint16 off) external {
        int24 st = _spotTick();
        int24 tick = inputIsToken0 ? st - int16(uint16(off % 32)) : st + 1 + int16(uint16(off % 32));
        _place(maker, inputIsToken0, amt, tick, false);
    }

    function extSwapIn(bool isToken0Out, uint128 amt) external {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amt);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _randomizeState(uint256 seed) internal {
        for (uint256 i; i < 4; ++i) {
            uint256 op = seed % 3;
            seed /= 3;
            uint128 mag = uint128((seed % 250_000 + 1) * 1e18);
            seed /= 250_000;
            uint16 off = uint16(seed % 32);
            seed /= 32;
            bool d = (seed & 1) == 1;
            seed >>= 1;
            if (op == 0) {
                try this.extPlace(d, mag, off) { } catch { }
            } else {
                try this.extSwapIn(d, mag) { } catch { }
            }
        }
    }

    function _priceable() internal view returns (bool ok) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        if (r0 == 0) return false;
        (uint256 ann, uint256 gamma, uint256 ps,,,) = IUniPoolPairViews(address(pair)).getCurveParams();
        uint256 value1 = (r1 * ps) / WAD;
        (, ok) = CryptoSwapMath._tryGetD(ann, gamma, r0, value1);
    }

    function _assertSwapParity(bool dir, uint128 amt) internal {
        bool okQ;
        uint128 qOut;
        bytes memory rQ;
        try IUniPoolPairViews(address(pair)).quoteAmountOut(dir, amt) returns (uint128 a, uint256, uint256, uint256) {
            okQ = true;
            qOut = a;
        } catch (bytes memory r) {
            okQ = false;
            rQ = r;
        }

        MockERC20 tin = dir ? token1 : token0;
        MockERC20 tout = dir ? token0 : token1;
        tin.mint(taker, amt);
        vm.prank(taker);
        tin.approve(address(pair), type(uint256).max);
        uint256 balBefore = tout.balanceOf(taker);

        bool okF;
        bytes memory rF;
        vm.prank(taker);
        try pair.swap(SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: dir, to: taker, callBackData: "" })) {
            okF = true;
        } catch (bytes memory r) {
            okF = false;
            rF = r;
        }

        assertEq(okQ, okF, "swap quote/exec success parity");
        if (okF) {
            assertEq(qOut, uint128(tout.balanceOf(taker) - balBefore), "swap quote/exec out parity");
        } else {
            assertEq(keccak256(rQ), keccak256(rF), "swap quote/exec revert-reason parity");
        }
    }

    function _assertFillTickParity(bool dir, int24 tick, uint128 offer) internal {
        bool okQ;
        uint128 qOut;
        uint128 qUsed;
        bytes memory rQ;
        try IUniPoolPairViews(address(pair)).quoteFillTick(dir, tick, offer) returns (uint128 a, uint128 b) {
            okQ = true;
            qOut = a;
            qUsed = b;
        } catch (bytes memory r) {
            okQ = false;
            rQ = r;
        }

        MockERC20 tin = dir ? token1 : token0;
        tin.mint(filler, offer);
        vm.prank(filler);
        tin.approve(address(pair), type(uint256).max);

        bool okF;
        uint128 eOut;
        uint128 eUsed;
        bytes memory rF;
        vm.prank(filler);
        try pair.fillTick(
            FillTickParams({ isToken0Out: dir, tick: tick, amountIn: offer, amountOut: 0, to: filler })
        ) returns (
            uint128 a, uint128 b
        ) {
            okF = true;
            eOut = a;
            eUsed = b;
        } catch (bytes memory r) {
            okF = false;
            rF = r;
        }

        assertEq(okQ, okF, "fillTick quote/exec success parity");
        if (okF) {
            assertEq(qOut, eOut, "fillTick quote/exec out parity");
            assertEq(qUsed, eUsed, "fillTick quote/exec used parity");
        } else {
            assertEq(keccak256(rQ), keccak256(rF), "fillTick quote/exec revert-reason parity");
        }
    }

    function testFuzz_swapParity_randomStateFees(uint256 seed, uint128 amt, bool dir, uint8 feeMode) public {
        _applyFeeMode(feeMode);
        _randomizeState(seed);
        amt = uint128(bound(amt, 1e15, 2e24));
        _assertSwapParity(dir, amt);
    }

    function testFuzz_fillTickParity_randomStateFeesTicks(
        uint256 seed,
        uint128 wall,
        uint128 offer,
        uint16 off,
        bool dir,
        uint8 feeMode
    ) public {
        _applyFeeMode(feeMode);
        _randomizeState(seed);
        if (!_priceable()) return;
        wall = uint128(bound(wall, 1e18, 5e23));
        offer = uint128(bound(offer, 1e15, 5e23));
        int24 st = _spotTick();
        int24 tick = dir ? st - int16(uint16(off % 40)) : st + 1 + int16(uint16(off % 40));
        MockERC20 tin = dir ? token0 : token1;
        tin.mint(maker, wall);
        vm.startPrank(maker);
        tin.approve(address(pair), type(uint256).max);
        try pair.placeOrder(dir, tick, wall, false, address(0)) returns (uint256, uint128, bytes memory bookBatch) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
        } catch {
            vm.stopPrank();
            return;
        }
        vm.stopPrank();
        _assertFillTickParity(dir, tick, offer);
    }

    function test_quoteFillTick_freezingRegime_revertsLikeExec() public {
        int24 tick = _spotTick();
        _place(maker, true, 1e32, tick, false);
        uint128 amountIn = 1e34;

        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler }));
        vm.stopPrank();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        IUniPoolPairViews(address(pair)).quoteFillTick(true, tick, amountIn);
    }

    function testFuzz_fillTickParity_freezingRegime(uint128 wall, uint128 offer) public {
        wall = uint128(bound(wall, 1e30, 1e33));
        offer = uint128(bound(offer, 1e30, 1e35));
        int24 tick = _spotTick();
        _place(maker, true, wall, tick, false);
        _assertFillTickParity(true, tick, offer);
    }

    function test_fillFee_freezingFillReverts() public {
        int24 tick = _spotTick();
        _place(maker, true, 1e32, tick, false);

        uint128 amountIn = 1e34;
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler }));
        vm.stopPrank();

        assertFalse(_unpriceable(), "the freezing fill was rejected, the curve still quotes");
    }

    function test_fillFee_normalFillStillWorks() public {
        int24 tick = _spotTick();
        _place(maker, true, 1e32, tick, false);

        (uint128 out,) = _fill(filler, true, tick, 1e18, 0);
        assertGt(out, 0, "a normally-sized fill still fills");
        assertFalse(_unpriceable(), "the curve still quotes after a normal fill");
    }

    function testFuzz_fillFee_neverFreezesPriceablePool(uint128 amountIn) public {
        amountIn = uint128(bound(amountIn, 1e18, 1e34));
        int24 tick = _spotTick();
        _place(maker, true, 1e32, tick, false);

        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler })
        ) { }
            catch { }
        vm.stopPrank();

        assertFalse(_unpriceable(), "no fill leaves a priceable pool unpriceable");
    }

    function testFuzz_swapWallHarvest_neverFreezesPriceablePool(uint128 amountIn, bool withWall) public {
        amountIn = uint128(bound(amountIn, 1e15, 1e32));
        if (withWall) _place(maker, true, 1e30, _spotTick(), false);

        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) { }
            catch { }
        vm.stopPrank();

        assertFalse(_unpriceable(), "no swap leaves a priceable pool unpriceable");
    }

    function _unpriceable() internal view returns (bool) {
        try IUniPoolPairViews(address(pair)).quoteAmountOut(true, uint128(1e18)) returns (
            uint128, uint256, uint256, uint256
        ) {
            return false;
        } catch {
            return true;
        }
    }

    function extCommit(bool isFill, bool dir, uint128 amt) external {
        if (isFill) {
            int24 st = _spotTick();
            int24 tick = dir ? st - 2 : st + 3;
            _place(maker, dir, amt, tick, false);
            _fill(filler, dir, tick, amt, 0);
        } else {
            MockERC20 tin = dir ? token1 : token0;
            tin.mint(taker, amt);
            vm.startPrank(taker);
            tin.approve(address(pair), type(uint256).max);
            pair.swap(SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: dir, to: taker, callBackData: "" }));
            vm.stopPrank();
        }
    }

    function testFuzz_nearBoundaryThenFeeCommitStaysPriceable(uint128 commitAmt, bool commitIsFill, bool dir) public {
        for (uint256 i; i < 48; ++i) {
            (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
            if (r0 == 0) break;
            uint128 step = uint128(r1 / 2 + 1e18);
            token1.mint(taker, step);
            vm.startPrank(taker);
            token1.approve(address(pair), type(uint256).max);
            try pair.swap(
                SwapParams({ amountIn: step, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
            ) {
                vm.stopPrank();
            } catch {
                vm.stopPrank();
                break;
            }
            if (!_priceable()) break;
        }

        bool priceableBefore = _priceable();
        commitAmt = uint128(bound(commitAmt, 1e15, 1e30));
        try this.extCommit(commitIsFill, dir, commitAmt) { } catch { }

        if (priceableBefore) {
            assertTrue(_priceable(), "a fee-commit turned a priceable pool unpriceable near the boundary");
        }
    }

    function testFuzz_rampActive_feeCommitNeverFreezes(uint64 futAnn, uint64 futGamma, uint256 warp, uint128 amountIn)
        public
    {
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        (uint256 ann0, uint256 gamma0,,,,) = IUniPoolPairViews(address(pair)).getCurveParams();
        futAnn = uint64(bound(futAnn, _lo(ann0, MIN_A), _hi(ann0, MAX_A)));
        futGamma = uint64(bound(futGamma, _lo(gamma0, MIN_GAMMA), _hi(gamma0, MAX_GAMMA)));
        factory.rampAGamma(futAnn, futGamma, uint64(vm.getBlockTimestamp() + 2 days), ps);
        vm.warp(vm.getBlockTimestamp() + bound(warp, 1, 2 days));

        int24 tick = _spotTick();
        _place(maker, true, 1e32, tick, false);
        amountIn = uint128(bound(amountIn, 1e18, 1e34));
        bool preOk = _priceable();

        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler })
        ) { }
            catch { }
        vm.stopPrank();

        if (preOk) assertTrue(_priceable(), "a mid-ramp accepted fee-commit left the curve unpriceable");
    }

    function _lo(uint256 cur, uint256 floor) internal pure returns (uint256) {
        uint256 lo = cur / 9;
        return lo < floor ? floor : lo;
    }

    function _hi(uint256 cur, uint256 ceil) internal pure returns (uint256) {
        uint256 hi = cur * 9;
        return hi > ceil ? ceil : hi;
    }

    function _deploy6() internal returns (UniPoolPairFillHarness p6_, MockERC20Dec6 t0_, MockERC20Dec6 t1_) {
        MockERC20Dec6 a = new MockERC20Dec6();
        MockERC20Dec6 b = new MockERC20Dec6();
        (t0_, t1_) = address(a) < address(b) ? (a, b) : (b, a);
        t0_.mint(owner, 2_000_000e6);
        t1_.mint(owner, 1_000_000e6);
        t0_.approve(address(factory), type(uint256).max);
        t1_.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(t0_), address(t1_), 10_000, 2_000_000e6, 1_000_000e6, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        p6_ = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
    }

    function testFuzz_fillTickParity_mixedDecimals(uint128 wall, uint128 offer, bool dir, uint16 off) public {
        (UniPoolPairFillHarness p6, MockERC20Dec6 t0, MockERC20Dec6 t1) = _deploy6();
        wall = uint128(bound(wall, 1e6, 500_000e6));
        offer = uint128(bound(offer, 1e6, 500_000e6));
        int24 st = TickMath._calcTickAtPrice(p6.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
        int24 tick = dir ? st - int16(uint16(off % 20)) : st + 1 + int16(uint16(off % 20));

        MockERC20Dec6 pin = dir ? t0 : t1;
        pin.mint(maker, wall);
        vm.startPrank(maker);
        pin.approve(address(p6), type(uint256).max);
        try p6.placeOrder(dir, tick, wall, false, address(0)) returns (uint256, uint128, bytes memory bookBatch) {
            OrderBook.keep(OrderBook.BOOK, address(p6), bookBatch);
        } catch {
            vm.stopPrank();
            return;
        }
        vm.stopPrank();

        (dir ? t1 : t0).mint(filler, offer);
        vm.prank(filler);
        (dir ? t1 : t0).approve(address(p6), type(uint256).max);
        _assert6Parity(p6, dir, tick, offer);
    }

    function _assert6Parity(UniPoolPairFillHarness p6, bool dir, int24 tick, uint128 offer) internal {
        (bool okQ, uint128 qOut, uint128 qUsed, bytes32 rQ) = _quote6(p6, dir, tick, offer);
        (bool okF, uint128 eOut, uint128 eUsed, bytes32 rF) = _exec6(p6, dir, tick, offer);
        assertEq(okQ, okF, "6dec fillTick success parity");
        if (okF) {
            assertEq(qOut, eOut, "6dec fillTick out parity");
            assertEq(qUsed, eUsed, "6dec fillTick used parity");
        } else {
            assertEq(rQ, rF, "6dec fillTick revert-reason parity");
        }
    }

    function _quote6(UniPoolPairFillHarness p6, bool dir, int24 tick, uint128 offer)
        internal
        view
        returns (bool ok_, uint128 out_, uint128 used_, bytes32 reason_)
    {
        try IUniPoolPairViews(address(p6)).quoteFillTick(dir, tick, offer) returns (uint128 a, uint128 b) {
            return (true, a, b, bytes32(0));
        } catch (bytes memory r) {
            return (false, 0, 0, keccak256(r));
        }
    }

    function _exec6(UniPoolPairFillHarness p6, bool dir, int24 tick, uint128 offer)
        internal
        returns (bool ok_, uint128 out_, uint128 used_, bytes32 reason_)
    {
        vm.prank(filler);
        try p6.fillTick(
            FillTickParams({ isToken0Out: dir, tick: tick, amountIn: offer, amountOut: 0, to: filler })
        ) returns (
            uint128 a, uint128 b
        ) {
            return (true, a, b, bytes32(0));
        } catch (bytes memory r) {
            return (false, 0, 0, keccak256(r));
        }
    }
}

contract HardenedFeeCommitHandler {
    UniPoolPairFillHarness internal immutable PAIR;
    MockERC20 internal immutable T0;
    MockERC20 internal immutable T1;

    constructor(UniPoolPairFillHarness pair, MockERC20 t0, MockERC20 t1) {
        PAIR = pair;
        T0 = t0;
        T1 = t1;
        t0.approve(address(pair), type(uint256).max);
        t1.approve(address(pair), type(uint256).max);
    }

    function _bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        return lo + (x % (hi - lo + 1));
    }

    function _spotTick() internal view returns (int24) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(PAIR)).getReserves();
        return IUniPoolPair(address(PAIR))
            .calcTickAtPrice(
                (r1 * 1e18) / r0,
                IUniPoolPair(address(PAIR)).getInterestMultiplier0(),
                IUniPoolPair(address(PAIR)).previewYieldAccumulator(true),
                true
            );
    }

    function placeWall(uint96 amt, uint16 off, bool inputIsToken0) external {
        uint128 amount = uint128(_bound(amt, 1e15, 1e30));
        int24 st = _spotTick();
        int24 tick = inputIsToken0 ? st - int16(uint16(off % 48)) : st + 1 + int16(uint16(off % 48));
        (inputIsToken0 ? T0 : T1).mint(address(this), amount);
        try PAIR.placeOrder(inputIsToken0, tick, amount, false, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(PAIR), bookBatch);
        } catch { }
    }

    function fill(uint96 amt, uint16 off, bool isToken0Out) external {
        uint128 amountIn = uint128(_bound(amt, 1e15, 1e31));
        int24 st = _spotTick();
        int24 tick = isToken0Out ? st - int16(uint16(off % 48)) : st + 1 + int16(uint16(off % 48));
        (isToken0Out ? T1 : T0).mint(address(this), amountIn);
        try PAIR.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: address(this)
            })
        ) { }
            catch { }
    }

    function swap(uint96 amt, bool t0Out) external {
        uint128 amountIn = uint128(_bound(amt, 1e15, 1e31));
        (t0Out ? T1 : T0).mint(address(this), amountIn);
        try PAIR.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: t0Out, to: address(this), callBackData: "" })
        ) { }
            catch { }
    }

    function mintProportional(uint96 amt) external {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(PAIR)).previewMintBasis();
        if (basis0 == 0 || basis1 == 0) return;
        uint256 bps = _bound(amt, 1, 20_000);
        uint128 a0 = uint128(basis0 * bps / 10_000 + 1);
        uint128 a1 = uint128((uint256(a0) * basis1) / basis0);
        T0.mint(address(this), a0);
        T1.mint(address(this), a1);
        try PAIR.mint(a0, a1, address(this), "") { } catch { }
    }

    function borrow(uint96 amt) external {
        if (PAIR.ledger0().pricingReserve == 0) return;
        uint128 want = uint128(_bound(amt, 1e18, 20_000e18));
        T1.mint(address(this), uint256(want) * 8);
        int24 liqTick = IUniPoolPair(address(PAIR))
            .calcTickAtPrice(
                (uint256(PAIR.ledger1().pricingReserve) * WAD) / PAIR.ledger0().pricingReserve,
                IUniPoolPair(address(PAIR)).getInterestMultiplier0(),
                IUniPoolPair(address(PAIR)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(PAIR)).getTickBuffer() + 10;
        try IUniPoolPairCore(address(PAIR))
            .borrow(
                BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                amountOut: want, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
                owner: address(this),
                to: address(this),
                callbackData: ""
            })
            ) { }
            catch { }
    }
}

/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 48
contract HardenedVoluntaryFeeCommitInvariant is UniPoolPairFillFixture {
    HardenedFeeCommitHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        _configure();
        handler = new HardenedFeeCommitHandler(pair, token0, token1);
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: _selectors() }));
    }

    function _configure() internal virtual { }

    function _selectors() internal view virtual returns (bytes4[] memory sels) {
        sels = new bytes4[](4);
        sels[0] = handler.placeWall.selector;
        sels[1] = handler.fill.selector;
        sels[2] = handler.swap.selector;
        sels[3] = handler.mintProportional.selector;
    }

    function invariant_hardenedVoluntaryFeeCommitsKeepCurvePriceable() public view {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        (uint256 ann, uint256 gamma, uint256 ps,,,) = IUniPoolPairViews(address(pair)).getCurveParams();
        uint256 value1 = (r1 * ps) / WAD;
        (, bool ok) = CryptoSwapMath._tryGetD(ann, gamma, r0, value1);
        assertTrue(ok, "a voluntary fee-commit left the curve unpriceable");
    }
}

/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 48
contract HardenedVoluntaryFeeCommitInvariantExtremeFees is HardenedVoluntaryFeeCommitInvariant {
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _configure() internal override {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setLiquidationPenaltyBps(3900, ps);
        factory.setFees(300_000, 40_000, 1000, 0, 0, 0, 0, ps);
    }
}

/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 48
contract HardenedVoluntaryFeeCommitInvariantDynamicFee is HardenedVoluntaryFeeCommitInvariant {
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _configure() internal override {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setLiquidationPenaltyBps(3900, ps);
        factory.setFees(20_000, 20_000, 1000, 0, 0, 0, 0, ps);
        factory.setDynamicFee(300_000, 5e15, ps);
    }
}

/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 48
contract HardenedVoluntaryFeeCommitInvariantWithLoans is HardenedVoluntaryFeeCommitInvariant {
    function _configure() internal override {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.unpause(PairConstants.PAUSE_BORROW_GROUP, ps);
        factory.setBorrowLimitBps(9000, ps);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, ps);
    }

    function _selectors() internal view override returns (bytes4[] memory sels) {
        sels = new bytes4[](5);
        sels[0] = handler.placeWall.selector;
        sels[1] = handler.fill.selector;
        sels[2] = handler.swap.selector;
        sels[3] = handler.mintProportional.selector;
        sels[4] = handler.borrow.selector;
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 48
/// forge-config: default.invariant.fail-on-revert = false
contract HardenedVoluntaryFeeCommitInvariantCeilingCurve is HardenedVoluntaryFeeCommitInvariant {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}
