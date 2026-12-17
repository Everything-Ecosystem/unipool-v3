// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, OrderFilledData, SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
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
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

/// @title End-to-end proof of the per-lend-status MAKER FEE: a filled order's maker earns a share of its fill's
/// LP fee, folded into the reserved-output pool and collected pro-rata; the reserve keeps the complement.
/// @notice Genesis 2:1 ⇒ spot = 2 (token0-per-token1). A token0-sell order (`inputIsToken0 = true`) rests at/below
/// spot and fills on a token0-OUT swap; the taker pays token1, so the maker's output + fee are token1 (the in-side).
contract UniPoolPairMakerFeeTest is Test {
    uint128 constant WALL = 50_000e18;
    uint128 constant BIG_SWAP = 300_000e18; // token1-in, enough to reach spotTick's B and fully fill WALL

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x3A22);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    struct Capture {
        uint256 makerOutput;
        uint256 makerFee;
        uint256 fills;
        SwapFlowData flow;
    }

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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
    }

    /* ───────────────────────────── helpers
    ───────────────────────────── */

    function _setMakerFees(uint24 lentPips, uint24 nonLentPips) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMakerFees(lentPips, nonLentPips, pairs);
    }

    function _place(address who, bool inputIsToken0, uint128 amount, int24 tick, bool wantsLent)
        internal
        returns (uint256 id)
    {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, amount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(inputIsToken0, tick, amount, wantsLent, address(0));
        vm.stopPrank();
    }

    /// @dev A token0-OUT swap (spot falls, fills token0-sell walls); records logs, returns the fill+flow capture.
    function _swapCapture(uint128 amountIn) internal returns (uint256 takerOut, Capture memory cap) {
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.recordLogs();
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        takerOut = token0.balanceOf(taker) - before;
        cap = _decode();
    }

    /// @dev Decode BOTH the OrderFilled sum and the last Swap flow from ONE `getRecordedLogs` drain (calling it twice
    /// would return an empty buffer the second time).
    function _decode() internal returns (Capture memory cap) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 fillSig = IUniPoolPairCore.OrderFilled.selector;
        bytes32 swapSig = IUniPoolPairCore.Swap.selector;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == fillSig) {
                OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
                cap.makerOutput += d.makerOutput;
                cap.makerFee += d.makerFee;
                cap.fills++;
            } else if (logs[i].topics[0] == swapSig) {
                cap.flow = abi.decode(logs[i].data, (SwapFlowData)); // last Swap wins
            }
        }
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    /// @dev Convention-2 expected maker fee: `floor(floor(makerOutput·lpSwapFeePips/PIPS)·sharePips/PIPS)`.
    function _expectedFee(uint256 makerOutput, uint256 sharePips) internal view returns (uint256) {
        (uint24 lpSwapFeePips,,) = IUniPoolPairViews(address(pair)).getFeesPips();
        return ((makerOutput * lpSwapFeePips) / PIPS) * sharePips / PIPS;
    }

    /* ───────────────────────────── setter: bounds + auth +
    event ───────────────────────────── */

    function test_setMakerFees_revertsAbovePips() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax.selector);
        _setMakerFees(uint24(PIPS + 1), 900_000);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax.selector);
        _setMakerFees(100_000, uint24(PIPS + 1));
    }

    function test_setMakerFees_revertsOnEmptyPairs() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setMakerFees(100_000, 900_000, new IUniPoolPair[](0));
    }

    function test_setMakerFees_onlyFactory() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        vm.prank(maker);
        pair.setMakerFees(100_000, 900_000);
    }

    function test_setMakerFees_emitsAndReadsBack() public {
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.MakerFeesUpdated(100_000, 900_000);
        _setMakerFees(100_000, 900_000);
        (uint24 lentPips, uint24 nonLentPips) = IUniPoolPairViews(address(pair)).getMakerFeesPips();
        assertEq(lentPips, 100_000);
        assertEq(nonLentPips, 900_000);
    }

    function test_makerFees_defaultOff() public view {
        (uint24 lentPips, uint24 nonLentPips) = IUniPoolPairViews(address(pair)).getMakerFeesPips();
        assertEq(lentPips, 0, "lent default OFF");
        assertEq(nonLentPips, 0, "non-lent default OFF");
    }

    function test_setMakerFees_pipsBoundaryAllowed() public {
        _setMakerFees(uint24(PIPS), uint24(PIPS));
        (uint24 lentPips, uint24 nonLentPips) = IUniPoolPairViews(address(pair)).getMakerFeesPips();
        assertEq(lentPips, PIPS);
        assertEq(nonLentPips, PIPS);
    }

    /* ───────────────────────────── non-lent / lent fill: the
    class share ───────────────────────────── */

    function test_makerFee_nonLentFillReservesFeeToMaker() public {
        _setMakerFees(100_000, 900_000);
        int24 tick = _spotTick();
        _place(maker, true, WALL, tick, false); // NON-LENT token0-sell wall

        Ledger memory beforeIn = pair.ledger1(); // token1 = taker IN / maker OUT side
        (, Capture memory cap) = _swapCapture(BIG_SWAP);

        assertGt(cap.fills, 0, "no fill happened");
        assertGt(cap.makerOutput, 0, "no maker output");
        assertGt(cap.makerFee, 0, "non-lent maker fee should be nonzero");
        assertEq(cap.makerFee, _expectedFee(cap.makerOutput, 900_000), "non-lent fee != 90% of the fill LP fee");

        Ledger memory afterIn = pair.ledger1();
        assertEq(
            uint256(afterIn.fillClaimsOwed) - beforeIn.fillClaimsOwed,
            cap.makerOutput + cap.makerFee,
            "fillClaimsOwed must grow by makerOutput + makerFee"
        );
    }

    function test_makerFee_lentFillReservesSmallerShare() public {
        _setMakerFees(100_000, 900_000);
        int24 tick = _spotTick();
        _place(maker, true, WALL, tick, true); // LENT token0-sell wall

        (, Capture memory cap) = _swapCapture(BIG_SWAP);
        assertGt(cap.fills, 0, "no fill");
        assertGt(cap.makerFee, 0, "lent maker fee should be nonzero at 10%");
        assertEq(cap.makerFee, _expectedFee(cap.makerOutput, 100_000), "lent fee != 10% of the fill LP fee");
    }

    /* ───────────────────────────── conservation: reserve
    keeps lpFee − makerFee (ON vs OFF) ─────────────────────── */

    function test_makerFee_conservationOnVsOff() public {
        int24 tick = _spotTick();
        _place(maker, true, WALL, tick, false);

        uint256 snap = vm.snapshotState();

        _setMakerFees(0, 0); // OFF: reserve grows by the WHOLE lpFee; fillClaims by makerOutput only
        Ledger memory inBeforeOff = pair.ledger1();
        (uint256 outOff, Capture memory capOff) = _swapCapture(BIG_SWAP);
        Ledger memory inAfterOff = pair.ledger1();
        uint256 reserveDeltaOff = uint256(inAfterOff.pricingReserve) - inBeforeOff.pricingReserve;
        uint256 claimsDeltaOff = uint256(inAfterOff.fillClaimsOwed) - inBeforeOff.fillClaimsOwed;

        vm.revertToState(snap);

        _setMakerFees(100_000, 900_000); // ON: reserve grows by lpFee − makerFee; TAKER OUTPUT IDENTICAL
        Ledger memory inBeforeOn = pair.ledger1();
        (uint256 outOn, Capture memory capOn) = _swapCapture(BIG_SWAP);
        Ledger memory inAfterOn = pair.ledger1();
        uint256 reserveDeltaOn = uint256(inAfterOn.pricingReserve) - inBeforeOn.pricingReserve;
        uint256 claimsDeltaOn = uint256(inAfterOn.fillClaimsOwed) - inBeforeOn.fillClaimsOwed;

        assertGt(capOn.makerFee, 0, "maker fee should be nonzero when on");
        // the taker pays the same and the fill is unchanged either way
        assertEq(outOn, outOff, "taker output must be identical on vs off");
        assertEq(capOn.makerOutput, capOff.makerOutput, "makerOutput must be identical on vs off");
        // EXACT redistribution: what the reserve gives up is exactly what the makers gain
        assertEq(reserveDeltaOff - reserveDeltaOn, capOn.makerFee, "reserve shortfall must equal the maker fee");
        assertEq(claimsDeltaOn - claimsDeltaOff, capOn.makerFee, "fill-claim surplus must equal the maker fee");
    }

    /* ───────────────────────────── collect pays fill + fee
    ───────────────────────────── */

    function test_makerFee_collectPaysFillPlusFee() public {
        _setMakerFees(100_000, 900_000);
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, WALL, tick, false);

        (, Capture memory cap) = _swapCapture(BIG_SWAP);
        assertGt(cap.fills, 0, "no fill");

        uint256 before = token1.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(id, address(0));
        assertEq(claimed, 0, "no deferred claim expected");
        assertEq(uint256(collected), cap.makerOutput + cap.makerFee, "collect must pay makerOutput + makerFee");
        assertEq(token1.balanceOf(maker) - before, cap.makerOutput + cap.makerFee, "maker balance delta");
    }

    /* ───────────────────────────── pro-rata across two
    makers ───────────────────────────── */

    function test_makerFee_proRataAcrossTwoMakers() public {
        _setMakerFees(100_000, 900_000);
        int24 tick = _spotTick();
        uint256 id1 = _place(maker, true, 30_000e18, tick, false);
        uint256 id2 = _place(maker2, true, 10_000e18, tick, false); // 3:1

        (, Capture memory cap) = _swapCapture(400_000e18); // fills both fully
        assertGt(cap.fills, 0, "no fill");

        vm.prank(maker);
        (uint256 c1,) = pair.collectOrder(id1, address(0));
        vm.prank(maker2);
        (uint256 c2,) = pair.collectOrder(id2, address(0));

        assertGt(c1, 0, "maker got nothing");
        assertApproxEqAbs(uint256(c1), 3 * uint256(c2), 4, "maker:maker2 collect ratio should be 3:1");
        assertApproxEqAbs(
            uint256(c1) + uint256(c2), cap.makerOutput + cap.makerFee, 4, "sum collected == fill + protocol fee pot"
        );
    }

    /* ───────────────────────────── fillTick (RFQ) path
    reserves the maker fee ───────────────────────────── */

    function test_makerFee_fillTickReservesFee() public {
        _setMakerFees(100_000, 900_000);
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, 40_000e18, tick, false);

        Ledger memory beforeIn = pair.ledger1();
        token1.mint(taker, 200_000e18); // filler pays token1 (the maker OUT side)
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 200_000e18, amountOut: 0, to: taker }));
        vm.stopPrank();
        Capture memory cap = _decode();

        assertGt(cap.fills, 0, "fillTick did not fill");
        assertGt(cap.makerFee, 0, "fillTick maker fee should be nonzero");
        assertEq(cap.makerFee, _expectedFee(cap.makerOutput, 900_000), "fillTick maker fee != 90% share");
        Ledger memory afterIn = pair.ledger1();
        assertEq(
            uint256(afterIn.fillClaimsOwed) - beforeIn.fillClaimsOwed,
            cap.makerOutput + cap.makerFee,
            "fillTick must reserve makerOutput + makerFee"
        );

        vm.prank(maker);
        (uint256 collected,) = pair.collectOrder(id, address(0));
        assertEq(uint256(collected), cap.makerOutput + cap.makerFee, "fillTick maker collects fill + fee");
    }

    /* ───────────────────────────── quoteAmountOut
    taker-invariance under the fee
    ───────────────────────────── */

    function test_makerFee_quoteAmountOutTakerInvariant() public {
        _setMakerFees(100_000, 900_000);
        int24 tick = _spotTick();
        _place(maker, true, WALL, tick, false);

        (uint128 quoted,,,) = IUniPoolPairViews(address(pair)).quoteAmountOut(true, BIG_SWAP);
        (uint256 realized,) = _swapCapture(BIG_SWAP);
        assertEq(uint256(quoted), realized, "quoteAmountOut must match execution with maker fee on");
    }

    /* ───────────────────────────── the swap-flow split
    conserves the gross (fuzz) ─────────────────────────────
    */

    function testFuzz_makerFee_swapEventSplitConserves(uint128 amountIn, uint24 lentPips, uint24 nonLentPips) public {
        lentPips = uint24(bound(lentPips, 0, PIPS));
        nonLentPips = uint24(bound(nonLentPips, 0, PIPS));
        amountIn = uint128(bound(amountIn, 1e18, 400_000e18));
        _setMakerFees(lentPips, nonLentPips);
        int24 tick = _spotTick();
        _place(maker, true, WALL, tick, false);

        Ledger memory beforeIn = pair.ledger1();
        (, Capture memory cap) = _swapCapture(amountIn);
        Ledger memory afterIn = pair.ledger1();

        uint256 booked = uint256(cap.flow.protocolFee) + cap.flow.lpFee + cap.flow.makerFee + cap.makerOutput
            + cap.flow.residualNetIn;
        assertLe(booked, amountIn, "the swap-flow split never books more than amountIn");
        assertLe(
            amountIn - booked,
            cap.fills * Sweep._outToInCeil(true, 1, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1, 1),
            "swap-flow split conserves amountIn up to the crumbs the pair keeps"
        );
        assertEq(cap.flow.makerFee, cap.makerFee, "Swap.makerFee must equal the sum of OrderFilled.makerFee");

        // the maker fee is a physically-backed senior claim: fillPayoutBase still covers fillClaimsOwed
        assertGe(pair.fillPayoutBase(false), afterIn.fillClaimsOwed, "fillPayoutBase must cover fillClaimsOwed");
        assertEq(
            uint256(afterIn.fillClaimsOwed) - beforeIn.fillClaimsOwed, cap.makerOutput + cap.makerFee, "claims delta"
        );
    }

    /* ───────────────────────────── dynamic-fee partial
    fillTick: no underflow ────────── */

    function _setDynamicFee(uint24 lpSwapOutFeePips, uint64 swapFeeGamma) internal {
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setDynamicFee(lpSwapOutFeePips, swapFeeGamma, one);
    }

    /// @dev The scenario a maker fee at the offered rate would turn into a panic-0x11 DoS: dynamic fee ON +
    /// recommended maker shares + an oversized fillTick offer against a small wall ⇒ a PARTIAL fill whose charged
    /// LP rate (re-resolved low on the small netUsed) would be below the offered rate the maker fee used. The maker fee
    /// is pinned to the static MID rate, so it never exceeds the retained lpFee and the fill lands.
    function test_makerFee_dynamicFeePartialFillTickNoRevert() public {
        _setDynamicFee(140_000, 2.3e15); // lpSwapOutFeePips 140_000 (+7500 pool = 147_500 < 150_000 penalty)
        _setMakerFees(100_000, 900_000); // recommended production shares
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, 2000e18, tick, false); // small NON-LENT wall ⇒ partial fill on a big offer

        Ledger memory beforeIn = pair.ledger1();
        token1.mint(taker, 400_000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        // MUST NOT revert (no Panic(0x11) underflow in _applyFillFee)
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 400_000e18, amountOut: 0, to: taker }));
        vm.stopPrank();
        Capture memory cap = _decode();

        assertGt(cap.fills, 0, "fillTick did not fill");
        assertGt(cap.makerFee, 0, "maker fee should be nonzero");
        // the maker fee is pinned to the MID rate lpSwapFeePips (getFeesPips), NOT the offered dynamic out-rate
        assertEq(cap.makerFee, _expectedFee(cap.makerOutput, 900_000), "maker fee must use the static mid LP rate");
        Ledger memory afterIn = pair.ledger1();
        assertEq(
            uint256(afterIn.fillClaimsOwed) - beforeIn.fillClaimsOwed,
            cap.makerOutput + cap.makerFee,
            "fillClaimsOwed grew by makerOutput + makerFee"
        );
        // and the reserved claim is still physically backed
        assertGe(pair.fillPayoutBase(false), afterIn.fillClaimsOwed, "fillPayoutBase must cover fillClaimsOwed");

        vm.prank(maker);
        (uint256 collected,) = pair.collectOrder(id, address(0));
        assertEq(uint256(collected), cap.makerOutput + cap.makerFee, "maker collects fill + fee");
    }

    function testFuzz_makerFee_dynamicFeeFillTickNeverUnderflows(uint128 offer, uint24 nonLentPips, uint64 swapFeeGamma)
        public
    {
        offer = uint128(bound(offer, 1e18, 900_000e18));
        nonLentPips = uint24(bound(nonLentPips, 0, PIPS));
        swapFeeGamma = uint64(bound(swapFeeGamma, 1, 1e18)); // dynamic fee ON across its whole range
        _setDynamicFee(140_000, swapFeeGamma);
        _setMakerFees(100_000, nonLentPips);
        int24 tick = _spotTick();
        uint256 id = _place(maker, true, 2000e18, tick, false);

        token1.mint(taker, offer);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        // any admissible offer against the wall must settle (partial or full), never underflow-revert
        try pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: offer, amountOut: 0, to: taker })) {
            vm.stopPrank();
            Capture memory cap = _decode();
            if (cap.fills > 0) {
                assertGe(pair.fillPayoutBase(false), pair.ledger1().fillClaimsOwed, "backed after fillTick");
                vm.prank(maker);
                pair.collectOrder(id, address(0)); // must not revert either
            }
        } catch (bytes memory reason) {
            vm.stopPrank();
            // only the typed no-fillable-output gate is acceptable; an arithmetic panic (0x11) is the bug under test
            bytes4 sel = reason.length >= 4 ? bytes4(reason) : bytes4(0);
            assertEq(sel, IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "only InsufficientOutput allowed");
        }
    }
}
