// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams, SwapFlowData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairMoneyFlowEventsTest is UniPoolPairFillFixture {
    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _swapEvents(Vm.Log[] memory logs) internal view returns (Vm.Log[] memory found) {
        uint256 n;
        found = new Vm.Log[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                found[n++] = logs[i];
            }
        }
        assembly {
            mstore(found, n)
        }
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * WAD) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount,
                liquidationTick: currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function test_swap_withWall_emitsRouteSplit() public {
        int24 tick = _spotTick() - 1;
        token0.mint(maker, 50_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, 50_000e18, false, address(0));
        vm.stopPrank();

        vm.recordLogs();
        uint256 out = _swapToken0Out(300_000e18);

        Vm.Log[] memory swaps = _swapEvents(vm.getRecordedLogs());
        assertEq(swaps.length, 1, "one Swap");
        SwapFlowData memory d = abi.decode(swaps[0].data, (SwapFlowData));
        assertTrue(d.isToken0Out, "direction");
        assertEq(d.amountIn, 300_000e18, "gross input");
        assertEq(d.amountOut, out, "delivered output");
        assertGt(d.wallOut, 0, "the wall participated");
        assertEq(d.wallOut + d.residualOut, d.amountOut, "route split conserves the output");
        assertGt(d.totalSwapFeePips, 0, "whole-input fee rate resolved");
        assertGt(d.lpFee, 0, "LP fee retained");
        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        assertEq(d.protocolFee, uint256(300_000e18) * protocolSwapFeePips / PIPS, "pool fee floored on the gross");
    }

    function test_mint_genesisAndNormalFlags() public {
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        t0.mint(owner, 200_000e18);
        t1.mint(owner, 100_000e18);
        t0.approve(address(factory), type(uint256).max);
        t1.approve(address(factory), type(uint256).max);
        vm.recordLogs();
        (IUniPoolPair fresh,) = createOpenPair(factory, address(t0), address(t1), 10_000, 200_000e18, 100_000e18, lp);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawGenesis;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(fresh) || logs[i].topics[0] != IUniPoolPairCore.Mint.selector) continue;
            sawGenesis = true;
            (uint128 a0, uint128 a1, uint256 lpMinted, bool isGenesis) =
                abi.decode(logs[i].data, (uint128, uint128, uint256, bool));
            assertEq(a0, 200_000e18, "amount0");
            assertEq(a1, 100_000e18, "amount1");
            assertEq(lpMinted, lpOf(address(fresh)).balanceOf(lp), "lpMinted excludes the genesis lock");
            assertTrue(isGenesis, "first deposit");
        }
        assertTrue(sawGenesis, "genesis Mint emitted");

        uint256 lpBefore = lpOf(address(pair)).balanceOf(owner);
        token0.mint(owner, 20_000e18);
        token1.mint(owner, 10_000e18);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.mint(20_000e18, 10_000e18, owner, "");
        logs = vm.getRecordedLogs();
        bool sawNormal;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.Mint.selector) continue;
            sawNormal = true;
            (uint128 m0, uint128 m1, uint256 lpMinted, bool isGenesis) =
                abi.decode(logs[i].data, (uint128, uint128, uint256, bool));
            assertEq(m0, 20_000e18, "normal-mint amount0");
            assertEq(m1, 10_000e18, "normal-mint amount1");
            assertEq(lpMinted, lpOf(address(pair)).balanceOf(owner) - lpBefore, "lpMinted == LP delta");
            assertFalse(isGenesis, "not genesis");
        }
        assertTrue(sawNormal, "normal Mint emitted");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_lastLpFeeExemptAndFrontedYield() public {
        LoanId loanId = _openToken0Loan(15_000e18, 8);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        vm.startPrank(lp);
        vm.recordLogs();
        pair.burn(lpBal / 10, lp);
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawPartial;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.Burn.selector) continue;
            sawPartial = true;
            (uint256 lpBurned,,, uint128 fronted0, uint128 fronted1, bool feeExempt) =
                abi.decode(logs[i].data, (uint256, uint128, uint128, uint128, uint128, bool));
            assertEq(lpBurned, lpBal / 10, "lpBurned");
            assertGt(fronted0, 0, "the unrealized token0 interest leg was fronted");
            assertEq(fronted1, 0, "no token1 accrual");
            assertFalse(feeExempt, "not the last LP");
        }
        assertTrue(sawPartial, "partial Burn emitted");

        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, IUniPoolPair(address(pair)).getInterestMultiplier0());
        token0.mint(borrower, owed + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        vm.startPrank(lp);
        vm.recordLogs();
        pair.burn(lpOf(address(pair)).balanceOf(lp), lp);
        vm.stopPrank();
        logs = vm.getRecordedLogs();
        bool sawLast;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.Burn.selector) continue;
            sawLast = true;
            (,,,,, bool feeExempt) = abi.decode(logs[i].data, (uint256, uint128, uint128, uint128, uint128, bool));
            assertTrue(feeExempt, "last-LP burn pays no burn fee");
        }
        assertTrue(sawLast, "last-LP Burn emitted");
    }

    function test_distributeProtocolFees_emitsAmountsAndRemainder() public {
        _swapToken0Out(50_000e18);
        uint128 pot1 = pair.ledger1().protocolFeesAccumulated;
        assertGt(pot1, 0, "the swap accrued a token1 pool fee (fixture sanity)");

        vm.recordLogs();
        pair.distributeProtocolFees();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool saw;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter != address(pair)
                    || logs[i].topics[0] != IUniPoolPairCore.ProtocolFeesDistributed.selector
            ) {
                continue;
            }
            saw = true;
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(feeCollector))), "collector topic");
            (uint128 a0, uint128 a1, uint128 rem0, uint128 rem1) =
                abi.decode(logs[i].data, (uint128, uint128, uint128, uint128));
            assertEq(a0, 0, "no token0 fees");
            assertGt(a1, 0, "realized token1 fees paid");
            assertEq(a1, token1.balanceOf(feeCollector), "transfer matches the event");
            assertEq(rem0, pair.ledger0().protocolFeesAccumulated, "token0 remainder snapshot");
            assertEq(rem1, pair.ledger1().protocolFeesAccumulated, "token1 remainder snapshot");
        }
        assertTrue(saw, "ProtocolFeesDistributed emitted");

        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 add0 = uint128(r0 / 1000);
        uint128 add1 = uint128(r1 / 1000);
        token0.mint(owner, add0);
        token1.mint(owner, add1);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.mint(add0, add1, owner, "");
        logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair)) {
                assertTrue(
                    logs[i].topics[0] != IUniPoolPairCore.ProtocolFeesDistributed.selector,
                    "empty-pot distribution stays silent"
                );
            }
        }
    }
}
