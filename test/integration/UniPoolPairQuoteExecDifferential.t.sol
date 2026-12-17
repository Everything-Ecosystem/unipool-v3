// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { QuoteExecDiffHarness, deployQuoteExecDiffHarness } from "../harness/QuoteExecDiffHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, logUniform } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for QuoteExecDiffHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for QuoteExecDiffHarness;

contract UniPoolPairQuoteExecDifferentialTest is Test {
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x3A22);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    QuoteExecDiffHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        QuoteExecDiffHarness impl = deployQuoteExecDiffHarness();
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
        pair = QuoteExecDiffHarness(address(p));
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, only);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
        factory.setMakerFees(100_000, 900_000, only);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick, bool wantsLent)
        internal
        returns (uint256 id)
    {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(inputIsToken0, tick, inputAmount, wantsLent, address(0));
        vm.stopPrank();
    }

    function _borrowToken0Margin(uint128 amount, int16 margin) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _accrueUnrealizedYear() internal {
        _borrowToken0Margin(12_000e18, 6);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
    }

    bool internal _makerFeeSeen;

    function _assertTwinsAgree(bool isToken0Out, uint128 amountIn, uint256 boundPrice, uint256 cap, string memory tag)
        internal
    {
        Sweep.SweepResult memory q = pair.quoteSweepAt(isToken0Out, amountIn, boundPrice, cap);
        Sweep.SweepResult memory r = pair.sweepAt(isToken0Out, amountIn, boundPrice, cap);
        assertEq(q.takerOut, r.takerOut, string.concat(tag, ": takerOut"));
        assertEq(q.residualNetIn, r.residualNetIn, string.concat(tag, ": residualNetIn"));
        assertEq(q.residualOut, r.residualOut, string.concat(tag, ": residualOut"));
        assertEq(q.makerFeeReserved, r.makerFeeReserved, string.concat(tag, ": makerFeeReserved"));
        if (r.makerFeeReserved != 0) {
            _makerFeeSeen = true;
        }
    }

    function _inertBound(bool isToken0Out) internal pure returns (uint256) {
        return isToken0Out ? 0 : type(uint256).max;
    }

    function _lentLadder(uint8 n) internal returns (int24 base) {
        base = _spotTick();
        for (uint8 i; i < n; ++i) {
            _place(i % 2 == 0 ? maker : maker2, true, 40_000e18, base - int16(int8(i)), true);
        }
    }

    function testFuzz_quoteSweep_matchesSweepAtEveryTickCap(uint8 rawCap, uint128 rawAmountIn) public {
        _lentLadder(6);
        uint256 cap = bound(rawCap, 1, 6);
        uint128 amountIn = uint128(bound(rawAmountIn, 20_000e18, 900_000e18));
        _assertTwinsAgree(true, amountIn, _inertBound(true), cap, "cap domain");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_quoteSweep_matchesSweepAtEveryTickCapGrownLent(uint8 rawCap, uint128 rawAmountIn) public {
        _lentLadder(5);
        _accrueUnrealizedYear();
        uint256 cap = bound(rawCap, 1, 5);
        uint128 amountIn = uint128(bound(rawAmountIn, 20_000e18, 900_000e18));
        _assertTwinsAgree(true, amountIn, _inertBound(true), cap, "cap domain grown");
    }

    function testFuzz_quoteSweep_matchesSweepAtEveryTickCapRising(uint8 rawCap, uint128 rawAmountIn) public {
        int24 base = _spotTick();
        for (uint8 i; i < 5; ++i) {
            _place(i % 2 == 0 ? maker : maker2, false, 20_000e18, base + 1 + int16(int8(i)), true);
        }
        uint256 cap = bound(rawCap, 1, 5);
        uint128 amountIn = uint128(bound(rawAmountIn, 20_000e18, 900_000e18));
        _assertTwinsAgree(false, amountIn, _inertBound(false), cap, "cap domain rising");
    }

    function _mixedTick(int24 tick, uint128 lentDepth, uint128 deadDepth) internal {
        _place(maker, true, lentDepth, tick, true);
        _place(maker2, true, deadDepth, tick, false);
    }

    function testFuzz_quoteSweep_matchesSweepOnMixedSubBuckets(uint128 rawAmountIn) public {
        _mixedTick(_spotTick(), 100_000e18, 60_000e18);
        uint128 amountIn = uint128(bound(rawAmountIn, 1000e18, 700_000e18));
        _assertTwinsAgree(true, amountIn, _inertBound(true), pair.maxFillTicksOf(), "mixed order");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_quoteSweep_matchesSweepOnMixedSubBucketsGrown(uint128 rawAmountIn) public {
        _mixedTick(_spotTick(), 100_000e18, 60_000e18);
        _accrueUnrealizedYear();
        uint128 amountIn = uint128(bound(rawAmountIn, 1000e18, 700_000e18));
        _assertTwinsAgree(true, amountIn, _inertBound(true), pair.maxFillTicksOf(), "mixed order grown");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_quoteSweep_matchesSweepOnMixedLadder(uint128 rawAmountIn, uint8 rawCap) public {
        int24 base = _spotTick();
        _mixedTick(base, 40_000e18, 30_000e18);
        _mixedTick(base - 1, 40_000e18, 30_000e18);
        _mixedTick(base - 2, 40_000e18, 30_000e18);
        _accrueUnrealizedYear();
        uint128 amountIn = uint128(bound(rawAmountIn, 1000e18, 900_000e18));
        _assertTwinsAgree(true, amountIn, _inertBound(true), bound(rawCap, 1, 3), "mixed ladder");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_quoteSweep_matchesSweepForADustInput(uint8 rawBook, uint8 rawCap, uint256 amountSeed) public {
        uint256 book = rawBook % 4;
        bool isToken0Out = book != 2;
        int24 base = _spotTick();
        if (book == 0) _lentLadder(6);
        if (book == 1) _mixedTick(base, 100_000e18, 60_000e18);
        if (book == 2) {
            for (uint8 i; i < 5; ++i) {
                _place(i % 2 == 0 ? maker : maker2, false, 20_000e18, base + 1 + int16(int8(i)), true);
            }
        }
        if (book == 3) {
            _mixedTick(base, 40_000e18, 30_000e18);
            _mixedTick(base - 1, 40_000e18, 30_000e18);
            _accrueUnrealizedYear();
        }
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 amountIn = uint128(logUniform(amountSeed, 1, (isToken0Out ? r1 : r0) / 10_000));
        _assertDustTwins(isToken0Out, amountIn, bound(rawCap, 1, 6), "dust");
    }

    function test_quoteSweep_matchesSweepForDustInputsAtTheEdges() public {
        _lentLadder(6);
        (, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128[6] memory amounts = [uint128(1), 2, 3, 1e6, uint128(r1 / 10_000 - 1), 1e18 - 1];
        for (uint256 k; k < amounts.length; ++k) {
            _assertDustTwins(true, amounts[k], 6, "dust edge");
            _assertDustTwins(true, amounts[k], 1, "dust edge, one tick");
        }
    }

    function _assertDustTwins(bool isToken0Out, uint128 amountIn, uint256 cap, string memory tag) internal {
        uint256 boundPrice = _inertBound(isToken0Out);
        bytes memory refusal;
        try pair.quoteSweepAt(isToken0Out, amountIn, boundPrice, cap) returns (Sweep.SweepResult memory) {
            _assertTwinsAgree(isToken0Out, amountIn, boundPrice, cap, tag);
            return;
        } catch (bytes memory reason) {
            refusal = reason;
        }
        vm.expectRevert(refusal);
        pair.sweepAt(isToken0Out, amountIn, boundPrice, cap);
    }

    function test_quoteSweep_matchesSweepUnderNonLentFirstPriority() public {
        int24 tick = _spotTick();
        _place(maker, true, 100_000e18, tick, true);
        _place(maker2, true, 3_000_000e18, tick, false);
        _assertTwinsAgree(true, 400_000e18, _inertBound(true), pair.maxFillTicksOf(), "non-lent-first 400k");
        _assertTwinsAgree(true, 250_000e18, _inertBound(true), pair.maxFillTicksOf(), "non-lent-first 250k");
        _assertTwinsAgree(true, 900_000e18, _inertBound(true), pair.maxFillTicksOf(), "non-lent-first 900k");
        assertTrue(_makerFeeSeen, "the maker-fee leg never fired: the parity assertion on it is vacuous");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_quoteSweep_matchesSweepAcrossTheBoundaryBudget(uint128 rawAmountIn) public {
        _lentLadder(4);
        _accrueUnrealizedYear();
        uint128 amountIn = uint128(bound(rawAmountIn, 1e18, 600_000e18));
        _assertTwinsAgree(true, amountIn, _inertBound(true), pair.maxFillTicksOf(), "boundary fine");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_quoteSweep_matchesSweepAfterPartialConsume(uint128 rawSeed, uint128 rawAmountIn) public {
        _lentLadder(5);
        _accrueUnrealizedYear();
        pair.sweepAt(true, uint128(bound(rawSeed, 1e18, 200_000e18)), _inertBound(true), pair.maxFillTicksOf());
        uint128 amountIn = uint128(bound(rawAmountIn, 1e18, 600_000e18));
        _assertTwinsAgree(true, amountIn, _inertBound(true), pair.maxFillTicksOf(), "boundary after partial");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_quoteSweep_matchesSweepUnderAPriceBound(uint16 rawOffset, uint128 rawAmountIn) public {
        int24 base = _lentLadder(5);
        _accrueUnrealizedYear();
        int24 boundTick = base - int16(int256(bound(rawOffset, 0, 6)));
        uint256 boundPrice = TickMath._calcPriceAtTick(boundTick, OnePercentGrid.GRID);
        uint128 amountIn = uint128(bound(rawAmountIn, 1e18, 900_000e18));
        _assertTwinsAgree(true, amountIn, boundPrice, pair.maxFillTicksOf(), "bounded split");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_quoteSweep_matchesSweepAcrossCapBoundAndBudget(
        uint8 rawCap,
        uint16 rawOffset,
        uint128 rawA,
        uint128 rawB
    ) public {
        int24 base = _spotTick();
        _mixedTick(base, 40_000e18, 25_000e18);
        _mixedTick(base - 1, 40_000e18, 25_000e18);
        _place(maker, true, 40_000e18, base - 2, true);
        _place(maker2, true, 25_000e18, base - 3, false);
        _accrueUnrealizedYear();

        uint256 cap = bound(rawCap, 1, 4);
        uint256 boundPrice =
            TickMath._calcPriceAtTick(base - int16(int256(bound(rawOffset, 0, 5))), OnePercentGrid.GRID);
        _assertTwinsAgree(true, uint128(bound(rawA, 1e18, 500_000e18)), boundPrice, cap, "all pass 1");
        _assertTwinsAgree(true, uint128(bound(rawB, 1e18, 500_000e18)), boundPrice, cap, "all pass 2");
    }
}
