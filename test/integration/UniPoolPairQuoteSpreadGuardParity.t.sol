// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @title Quote/execution parity for the spread guard ({UniPoolPairFees.validateSpreads}).
/// @notice {UniPoolPairSwap.quoteAmountOut} and {UniPoolPairState.quoteFillTick} are specified as bit-identical to a
/// same-state {UniPoolPair.swap} / {UniPoolPair.fillTick}. Both commits end on the spread guard — the swap at
/// {UniPoolPairSwap._swap}, the fill inside {UniPoolPairLimitOrder._settleTickFill} after `_applyFillFee` — so a
/// quote that does not model it hands out a success quote for an amount the pair refuses with
/// {IUniPoolPairCore.UniPoolPairExcessiveSpread}. The direction matters: the guard is a live MEV bound, so parity is
/// restored by making the QUOTE refuse, never by relaxing the execution. {UniPoolPairSwapSpreadGuard} pins the
/// execution side of these same pools; this suite is its quote-side twin, and each refusal case is paired with its
/// executing control so a guard that refused everything could not pass.
contract UniPoolPairQuoteSpreadGuardParityTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal maker = address(0x1A4E);
    address internal filler = address(0xF177);

    // the nominals {UniPoolPairSwapSpreadGuard} proved move the spot past the 10% default tolerance, and the one that
    // stays well inside it
    uint128 internal constant LARGE_BUY_IN = 400_000e18; // token1 in (token0 out) → >10% spot move
    uint128 internal constant LARGE_SELL_IN = 1_200_000e18; // token0 in (token1 out) → >10% spot move
    uint128 internal constant SMALL_IN = 1000e18; // ~0.1% of a reserve → within tolerance

    // a fill moves the spot only through its retained fee, so tipping the guard needs either a minimal tolerance or a
    // high fee on a large wall
    uint128 internal constant WALL_MIN_TOL = 26_500_000e18;
    uint128 internal constant OFFER_MIN_TOL = 14_000_000e18;
    uint128 internal constant WALL_HIGH_FEE = 2_000_000e18;
    uint128 internal constant OFFER_HIGH_FEE = 1_400_000e18;

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;

    UniPoolPairFillHarness internal pair; // factory default tolerance (1000 bps)
    UniPoolPairFillHarness internal pairMinTol; // 100 bps
    UniPoolPairFillHarness internal pairHighFee; // default tolerance, high swap fee
    UniPoolPairFillHarness internal pairGuardOff; // type(uint16).max sentinel — guard disabled

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        // four generations of ONE token pair, so the salted registry keeps them all reachable
        pair = _createPair();
        pairMinTol = _createPair();
        pairHighFee = _createPair();
        pairGuardOff = _createPair();

        factory.setSwapPriceToleranceBps(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, _list(pairMinTol));
        factory.setLiquidationPenaltyBps(3900, _list(pairHighFee));
        factory.setTickBuffer(171, _list(pairHighFee));
        factory.setFees(379_900, 10_000, 1000, 0, 0, 0, 0, _list(pairHighFee));
        factory.setSwapPriceToleranceBps(type(uint16).max, _list(pairGuardOff));

        token0.mint(trader, 20_000_000e18);
        token1.mint(trader, 20_000_000e18);
        token1.mint(filler, 40_000_000e18);
        _approveAll(trader);
        _approveAll(filler);
    }

    function _createPair() internal returns (UniPoolPairFillHarness p_) {
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        (IUniPoolPair created,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        p_ = UniPoolPairFillHarness(address(created));
    }

    function _list(UniPoolPairFillHarness p) internal pure returns (IUniPoolPair[] memory ps_) {
        ps_ = new IUniPoolPair[](1);
        ps_[0] = IUniPoolPair(address(p));
    }

    function _approveAll(address who) internal {
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        token0.approve(address(pairMinTol), type(uint256).max);
        token1.approve(address(pairMinTol), type(uint256).max);
        token0.approve(address(pairHighFee), type(uint256).max);
        token1.approve(address(pairHighFee), type(uint256).max);
        token0.approve(address(pairGuardOff), type(uint256).max);
        token1.approve(address(pairGuardOff), type(uint256).max);
        vm.stopPrank();
    }

    function _swapParams(uint128 amountIn, bool isToken0Out) internal view returns (SwapParams memory) {
        return SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" });
    }

    function _placeToken0Wall(UniPoolPairFillHarness p, uint128 wall) internal returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(p.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
        token0.mint(maker, wall);
        vm.startPrank(maker);
        token0.approve(address(p), type(uint256).max);
        p.placeOrderTracked(true, tick_, wall, false, address(0));
        vm.stopPrank();
    }

    /// @dev The quote refuses, and the same-state execution refuses identically — the pairing is what proves the
    /// quote tracks the guard instead of merely being stricter than it.
    function _assertBothRefuseSwap(UniPoolPairFillHarness p, uint128 amountIn, bool isToken0Out) internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        IUniPoolPair(address(p)).quoteAmountOut(isToken0Out, amountIn);

        vm.prank(trader);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        p.swap(_swapParams(amountIn, isToken0Out));
    }

    function _assertSwapDeliversQuote(UniPoolPairFillHarness p, uint128 amountIn, bool isToken0Out) internal {
        (uint128 quoted,,,) = IUniPoolPair(address(p)).quoteAmountOut(isToken0Out, amountIn);
        assertGt(quoted, 0, "quote succeeds where the guard does not bind");

        MockERC20 outToken = isToken0Out ? token0 : token1;
        uint256 before = outToken.balanceOf(trader);
        vm.prank(trader);
        p.swap(_swapParams(amountIn, isToken0Out));
        assertEq(outToken.balanceOf(trader) - before, quoted, "same-state swap delivers the quoted amountOut");
    }

    function _assertBothRefuseFill(UniPoolPairFillHarness p, uint128 wall, uint128 offer) internal {
        int24 tick = _placeToken0Wall(p, wall);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        IUniPoolPair(address(p)).quoteFillTick(true, tick, offer);

        vm.prank(filler);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        p.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: offer, amountOut: 0, to: filler }));
    }

    function _assertFillDeliversQuote(UniPoolPairFillHarness p, uint128 wall, uint128 offer) internal {
        int24 tick = _placeToken0Wall(p, wall);
        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(p)).quoteFillTick(true, tick, offer);
        assertGt(quotedOut, 0, "quote succeeds where the guard does not bind");

        vm.prank(filler);
        (uint128 out, uint128 used) =
            p.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: offer, amountOut: 0, to: filler }));
        assertEq(out, quotedOut, "same-state fillTick delivers the quoted amountOut");
        assertEq(used, quotedUsed, "same-state fillTick charges the quoted amountInUsed");
    }

    /* ------------------------------- quoteAmountOut ------------------------------ */

    /// @custom:scenario A token0-OUT swap past the default tolerance: the quote refuses with the error the swap
    /// raises, instead of quoting an amount the pair will not settle.
    function test_quoteAmountOut_refusesLargeBuyLikeExecution() public {
        _assertBothRefuseSwap(pair, LARGE_BUY_IN, true);
    }

    /// @custom:scenario The token1-OUT direction reads the opposite band anchor, and refuses on the same terms.
    function test_quoteAmountOut_refusesLargeSellLikeExecution() public {
        _assertBothRefuseSwap(pair, LARGE_SELL_IN, false);
    }

    /// @custom:scenario A swap inside the tolerance still quotes, and to the wei — the guard did not turn into a
    /// blanket refusal.
    function test_quoteAmountOut_withinToleranceStillMatchesExecution() public {
        _assertSwapDeliversQuote(pair, SMALL_IN, true);
        _assertSwapDeliversQuote(pair, SMALL_IN, false);
    }

    /// @custom:scenario The `type(uint16).max` sentinel disables the guard, and the quote honours the sentinel: the
    /// same large swap quotes and executes.
    function test_quoteAmountOut_guardDisabledQuotesLargeSwap() public {
        _assertSwapDeliversQuote(pairGuardOff, LARGE_BUY_IN, true);
    }

    /* ----------------------------- quoteFillTick ---------------------------- */

    /// @custom:scenario A fill whose retained fee tips the spot past a 100 bps tolerance: the quote refuses where
    /// `_settleTickFill` refuses.
    function test_quoteFillTick_refusesLikeExecution_minTolerance() public {
        _assertBothRefuseFill(pairMinTol, WALL_MIN_TOL, OFFER_MIN_TOL);
    }

    /// @custom:scenario The same parity at the default tolerance, reached through a high swap fee rather than a tight
    /// band — the fee is the fill's only curve move.
    function test_quoteFillTick_refusesLikeExecution_defaultToleranceHighFee() public {
        _assertBothRefuseFill(pairHighFee, WALL_HIGH_FEE, OFFER_HIGH_FEE);
    }

    /// @custom:scenario A fill inside the tolerance still quotes both legs exactly.
    function test_quoteFillTick_withinToleranceStillMatchesExecution() public {
        _assertFillDeliversQuote(pairMinTol, WALL_MIN_TOL, SMALL_IN);
    }

    /// @custom:scenario The sentinel disables the fill-side guard too: the large fill quotes and executes.
    function test_quoteFillTick_guardDisabledQuotesLargeFill() public {
        _assertFillDeliversQuote(pairGuardOff, WALL_MIN_TOL, OFFER_MIN_TOL);
    }
}
