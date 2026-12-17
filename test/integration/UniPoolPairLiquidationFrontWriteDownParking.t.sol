// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanParams,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairLiquidationFrontWriteDownParkingTest is UniPoolPairFillFixture {
    address internal exitingSupplier = address(0x5A01);
    address internal stayingSupplier = address(0x5A02);

    uint128 internal constant GENESIS_RESERVE0 = 2_000_000e18;
    uint128 internal constant EXITING_SUPPLY = 30_000_000e18;
    uint128 internal constant STAYING_SUPPLY = 4_000_000e18;
    uint128 internal constant UNDERWATER_LOAN = 70_000e18;
    uint128 internal constant DEEP_LOAN = 10_000e18;
    uint256 internal constant UNDERWATER_TICKS = 8;
    int16 internal constant UNDERWATER_OFFSET = 109;
    int16 internal constant DEEP_OFFSET = 200;

    function setUp() public virtual override {
        super.setUp();
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        factory.setLendFactor(170_000, tokens);
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _supply(address who, uint128 assets) internal {
        token0.mint(who, assets);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, assets, address(0));
        vm.stopPrank();
    }

    function _openToken0Loan(address who, uint128 amount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        token1.mint(who, 1_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _seedLoans() internal {
        for (uint256 i; i < UNDERWATER_TICKS; ++i) {
            _openToken0Loan(borrower, UNDERWATER_LOAN, UNDERWATER_OFFSET + int16(uint16(i)));
        }
        _openToken0Loan(borrower, DEEP_LOAN, DEEP_OFFSET);
    }

    function _accrue(uint256 duration) internal {
        vm.warp(vm.getBlockTimestamp() + duration);
        pair.updateState();
    }

    function _exitSupplier() internal {
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(exitingSupplier, true);
        vm.prank(exitingSupplier);
        pair.unlendShares(true, held, address(0));
    }

    function _seedUnderwaterLoansWithFront() internal {
        _supply(exitingSupplier, EXITING_SUPPLY);
        _supply(stayingSupplier, STAYING_SUPPLY);
        _seedLoans();
        _accrue(73 days);
        _exitSupplier();
        _accrue(5 days);
    }

    function _burnTenth() internal returns (uint128 amount0, uint128 amount1) {
        uint256 bal = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        (amount0, amount1) = pair.burn(bal / 10, lp);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_frontLossParksInsteadOfClampingReserve() public {
        _seedUnderwaterLoansWithFront();

        Ledger memory before = pair.ledger0();
        assertGt(before.frontedYield, 0, "the supplier exit books a front");
        assertEq(before.pricingReserve, GENESIS_RESERVE0, "fronting never debits the reserve");
        uint256 grossDebt = before.totalBorrowed * before.interestMultiplier / RAY;
        assertLe(grossDebt, before.pricingReserve, "principal plus gross dead interest fit the reserve");
        assertGt(grossDebt + before.frontedYield, before.pricingReserve, "the outstanding front does not fit on top");

        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        Ledger memory post = pair.ledger0();

        assertGt(post.pricingReserve, 0, "the front write-down must not clamp the reserve to zero");
        assertTrue(res.parked0, "a walk the reserve cannot absorb must park");
        assertLt(res.liquidatedTicks0, UNDERWATER_TICKS, "the gate stops the walk before the front loss clamps");
        assertLt(res.frontLoss0, before.frontedYield, "the retained front survives the pass");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_parkedFrontWalkKeepsTheSideLive() public {
        _seedUnderwaterLoansWithFront();
        pair.liquidate(type(uint256).max);

        assertGt(IUniPoolPair(address(pair)).getFreeReserve(true), 0, "a parked side keeps residual swap liquidity");
        Ledger memory post = pair.ledger0();
        assertGt(post.reserveShares, 0, "the junior book is not fully absorbed");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_parkedFrontWalkDrainsAfterReserveInflow() public {
        _seedUnderwaterLoansWithFront();
        LiquidationResult memory first = pair.liquidate(type(uint256).max);
        assertTrue(first.parked0, "the first walk parks");
        while (pair.liquidate(type(uint256).max).liquidatedTicks0 != 0) { }

        token0.mint(taker, 3_000_000e18);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 3_000_000e18, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();

        LiquidationResult memory drained = pair.liquidate(type(uint256).max);
        assertFalse(drained.parked0, "the replenished reserve absorbs the deferred walk");
        assertGt(pair.ledger0().pricingReserve, 0, "the reserve survives the drained walk");

        (uint128 amount0, uint128 amount1) = _burnTenth();
        assertGt(uint256(amount0) + amount1, 0, "LP exits are live once the backlog drains");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_liquidate_frontLossNeverZeroesTheReserveUnparked(uint128 exitingSupply, uint16 accrualDays)
        public
    {
        uint128 supply = uint128(bound(exitingSupply, 1_000_000e18, EXITING_SUPPLY));
        uint256 firstLeg = bound(accrualDays, 60, 100);

        _supply(exitingSupplier, supply);
        _supply(stayingSupplier, STAYING_SUPPLY);
        _seedLoans();
        _accrue(firstLeg * 1 days);
        _exitSupplier();
        _accrue(5 days);

        Ledger memory before = pair.ledger0();
        vm.assume(before.frontedYield > 0);

        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        Ledger memory post = pair.ledger0();

        assertFalse(
            post.frontedYield < before.frontedYield && post.pricingReserve == 0 && !res.parked0,
            "a front write-down zeroed the reserve on a walk the gate did not park"
        );
    }

    function test_liquidate_withoutFrontSettlesWithReserveIntact() public {
        _supply(exitingSupplier, EXITING_SUPPLY);
        _supply(stayingSupplier, STAYING_SUPPLY);
        _seedLoans();
        _accrue(73 days);
        _accrue(5 days);

        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        Ledger memory post = pair.ledger0();
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));

        assertEq(res.liquidatedTicks0, UNDERWATER_TICKS, "every underwater tick settles");
        assertEq(loans0, 1, "the deep loan survives the pass");
        assertEq(post.frontedYield, 0, "no front without an exit");
        assertFalse(res.parked0, "principal plus dead interest fit the reserve");
        assertGt(post.pricingReserve, 0, "the reserve survives the write-down without a front");
    }
}
