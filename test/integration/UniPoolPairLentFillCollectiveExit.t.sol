// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, FillTickParams, LoanId, LoanParams, PairToken, RepayParams } from "../../src/UniPoolTypes.sol";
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
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLentFillCollectiveExitTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant BORROW_MARGIN = 75;
    uint128 internal constant WALL = 950e18;
    uint128 internal constant CO_RESIDENT_WALL = 60e18;
    uint256 internal constant SEASONING = 123 days;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal coResident = address(0x1A4F);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;

    LoanId[] internal loanIds;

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
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 500e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        views = IUniPoolPair(address(pair));

        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = views;
        factory.setSwapPriceToleranceBps(type(uint16).max, only);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
        factory.setLendBorrowBps(uint16(BPS), only);
        factory.setBorrowLimitBps(9000, only);
        PairToken[] memory t0 = new PairToken[](1);
        t0[0] = PairToken({ pair: views, isToken0: true });
        factory.setLendFactor(100_000, t0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentFill_deliversPrincipalPastThePresentEscrowUpToTheCapacityHeadroom() public {
        int24 tick = _arrangeFreshWall();

        Ledger memory pre = pair.ledger0();
        (uint256 lentBudget, uint256 frontBudget, uint256 capacityBudget) = _budgets();
        uint256 freePre = views.getFreeReserve(true);

        _fillTick(tick, WALL);

        Ledger memory post = pair.ledger0();
        uint256 filledInput = uint256(pre.orderBalance) - post.orderBalance;

        assertGt(frontBudget, 0, "arrangement: the fronting ceiling is empty, the cap cannot be extended");
        assertGt(filledInput, lentBudget, "arrangement: the fill stayed inside the present escrow");
        assertEq(
            filledInput,
            FixedPointMathLib.min(lentBudget + frontBudget, capacityBudget),
            "the fill is not min(lentBudget + frontBudget, capacityBudget)"
        );
        assertEq(post.frontedYield, pre.frontedYield, "the principal exit booked a front");
        assertEq(freePre - views.getFreeReserve(true), filledInput - lentBudget, "the collective paid a different sum");
        assertLe(
            uint256(post.totalBorrowed) + post.frontedYield,
            views.getSideCap(true),
            "the exit pushed the side past the two-bucket cap"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentFill_isTheConservativeTwinOfTheCancelExit() public {
        int24 tick = _arrangeFreshWall();
        uint256 orderId = 1;
        Ledger memory pre = pair.ledger0();
        (uint256 lentBudget,,) = _budgets();

        uint256 branch = vm.snapshotState();
        _fillTick(tick, WALL);
        uint256 filledInput = uint256(pre.orderBalance) - pair.ledger0().orderBalance;
        uint256 frontedAfterFill = pair.ledger0().frontedYield;
        uint256 freeAfterFill = views.getFreeReserve(true);
        vm.revertToState(branch);

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));

        assertGt(filledInput, lentBudget, "the fill did not exit past the present escrow, so it bounds nothing");
        assertGt(cancelled, lentBudget, "the cancel did not exit past the present escrow");
        assertGe(cancelled, filledInput, "the cancel exit is tighter than the fill it is supposed to bound");
        assertEq(pair.ledger0().frontedYield, pre.frontedYield, "the cancel exit booked a front");
        assertEq(frontedAfterFill, pre.frontedYield, "the fill exit booked a front");
        assertLe(views.getFreeReserve(true), freeAfterFill, "the cancel left more collective liquidity than the fill");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentCancel_exitsPastThePresentEscrowWithoutBookingAFront() public {
        _arrangeFreshWall();
        (uint256 lentBudget,,) = _budgets();
        Ledger memory pre = pair.ledger0();
        uint256 makerPre = token0.balanceOf(maker);

        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(1, 0, false, address(0));

        assertEq(token0.balanceOf(maker) - makerPre, cancelled, "the reported exit is not what the maker received");
        assertGt(cancelled, lentBudget, "the cancel stayed inside the present escrow");
        assertEq(pair.ledger0().frontedYield, pre.frontedYield, "the cancel booked a front for exited principal");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_principalRepaymentRestoresTheCollective() public {
        int24 tick = _arrangeFreshWall();
        uint256 pricingReserve = pair.ledger0().pricingReserve;
        _fillTick(tick, WALL);
        assertLt(views.getFreeReserve(true), pricingReserve, "arrangement: the fill did not draw the collective");

        _repayAllLoans();

        Ledger memory post = pair.ledger0();
        assertEq(post.totalBorrowed, 0, "the arrangement did not clear its debt");
        assertEq(post.frontedYield, 0, "a front survived the repayment");
        assertEq(views.getFreeReserve(true), post.pricingReserve, "the collective was not made whole");
        (uint256 balance, uint256 booked) = _claims();
        assertGe(balance, booked, "the pair holds less than the claims it books");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_theCoResidentBlockFollowsAnyLargeLentExitNotTheFillPath() public {
        (uint256 coId, int24 tick, uint256 megaId) = _arrangeCoResident();

        uint256 branch = vm.snapshotState();
        _fillTick(tick, WALL);
        vm.prank(coResident);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(coId, 0, true, address(0));
        vm.revertToState(branch);

        vm.prank(maker);
        pair.cancelOrder(megaId, 0, false, address(0));
        vm.prank(coResident);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(coId, 0, true, address(0));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_theCoResidentBlockClearsOnPrincipalRepaymentAtTheSamePayout() public {
        (uint256 coId, int24 tick,) = _arrangeCoResident();

        uint256 branch = vm.snapshotState();
        vm.prank(coResident);
        uint256 unblockedPayout = pair.cancelOrder(coId, 0, false, address(0));
        vm.revertToState(branch);

        _fillTick(tick, WALL);
        vm.prank(coResident);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(coId, 0, true, address(0));

        uint256 repaid;
        for (uint256 i; i < loanIds.length && repaid == 0; ++i) {
            repaid += _repayLastLoan();
            uint256 retry = vm.snapshotState();
            vm.prank(coResident);
            try pair.cancelOrder(coId, 0, true, address(0), OrderBook.batchOf(address(pair), coId)) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                vm.revertToState(retry);
                break;
            } catch {
                vm.revertToState(retry);
                repaid = 0;
            }
        }

        vm.prank(coResident);
        uint256 payoutAfterRepay = pair.cancelOrder(coId, 0, false, address(0));
        assertEq(payoutAfterRepay, unblockedPayout, "the block cost the co-resident value rather than time");
    }

    function _arrangeFreshWall() internal returns (int24 tick_) {
        _borrowToken0Toward(900e18);
        vm.warp(vm.getBlockTimestamp() + SEASONING);
        pair.updateState();
        tick_ = _spotTick() - 1;
        _placeLentToken0Wall(maker, WALL, tick_);
    }

    function _arrangeCoResident() internal returns (uint256 coId_, int24 wallTick_, uint256 megaId_) {
        coId_ = _placeLentToken0Wall(coResident, CO_RESIDENT_WALL, _spotTick() - 6);
        _borrowToken0Toward(900e18 + CO_RESIDENT_WALL);
        vm.warp(vm.getBlockTimestamp() + SEASONING);
        pair.updateState();
        wallTick_ = _spotTick() - 1;
        megaId_ = _placeLentToken0Wall(maker, WALL, wallTick_);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _liqTick(int16 margin) internal returns (int24 liqTick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = views.getReserves();
        liqTick_ = views.calcTickAtPrice(
            (r1 * WAD) / r0, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        ) + views.getTickBuffer() + margin;
    }

    function _borrowToken0(uint128 amount, int16 margin) internal returns (bool ok_) {
        int24 liqTick = _liqTick(margin);
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId id, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            loanIds.push(id);
            ok_ = true;
        } catch {
            ok_ = false;
        }
        vm.stopPrank();
    }

    function _borrowToken0Toward(uint256 targetGross) internal {
        for (uint256 i; i < 40; ++i) {
            Ledger memory l = pair.ledger0();
            uint256 cur = uint256(l.totalBorrowed) + l.frontedYield;
            if (cur >= targetGross) break;
            int16 margin = int16(int256(BORROW_MARGIN) - int256(i));
            (uint256 onTick, uint256 inRange) = views.getAvailableBorrow(_liqTick(margin), true);
            uint128 amt = uint128(FixedPointMathLib.min(targetGross - cur, FixedPointMathLib.min(onTick, inRange)));
            if (amt != 0 && !_borrowToken0(amt, margin)) _borrowToken0(amt / 4 + 1, margin);
        }
    }

    function _placeLentToken0Wall(address who, uint128 principal, int24 tick) internal returns (uint256 id_) {
        token0.mint(who, principal);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, tick, principal, true, address(0));
        vm.stopPrank();
    }

    function _fillTick(int24 tick, uint128 amountIn) internal returns (uint128 out_, uint128 used_) {
        FillTickParams memory fp =
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker });
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        (out_, used_) = pair.fillTick(fp);
        vm.stopPrank();
    }

    function _budgets() internal view returns (uint256 lentBudget_, uint256 frontBudget_, uint256 capacityBudget_) {
        Ledger memory l = pair.ledger0();
        uint256 escrowBudget = pair.flipOrderEscrowBase(true);
        uint256 nonLentFloor = uint256(l.orderBalance).zeroFloorSub(l.lentOrderTotal);
        uint256 deadBudget = FixedPointMathLib.min(escrowBudget, nonLentFloor);
        lentBudget_ = escrowBudget - deadBudget;
        frontBudget_ = pair.frontableCeilingOf(true);
        capacityBudget_ = views.getSideCap(true).zeroFloorSub(uint256(l.totalBorrowed) + l.frontedYield);
    }

    function _claims() internal view returns (uint256 balance_, uint256 booked_) {
        Ledger memory l = pair.ledger0();
        balance_ = token0.balanceOf(address(pair));
        booked_ = views.getFreeReserve(true) + views.getRealizedFeeReserve(true) + views.getAvailableOrderEscrow(true)
            + views.getAvailableCollateralEscrow(true) + views.getAvailableSupplyEscrow(true) + l.fillClaimsOwed;
    }

    function _repayAllLoans() internal {
        token0.mint(borrower, 50_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        for (uint256 i = loanIds.length; i > 0; --i) {
            RepayParams memory rp = RepayParams({
                loanId: loanIds[i - 1],
                amount: views.getLoan(loanIds[i - 1]).amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            });
            pair.repay(rp);
        }
        vm.stopPrank();
    }

    function _repayLastLoan() internal returns (uint256 repaid_) {
        uint256 idx = loanIds.length - 1;
        RepayParams memory rp = RepayParams({
            loanId: loanIds[idx],
            amount: views.getLoan(loanIds[idx]).amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: false,
            callbackData: ""
        });
        uint256 debtBefore = pair.ledger0().totalBorrowed;
        token0.mint(borrower, 50_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool ok,) = pair.repay(rp);
        vm.stopPrank();
        require(ok, "repay failed");
        repaid_ = debtBefore - pair.ledger0().totalBorrowed;
        loanIds.pop();
    }
}
