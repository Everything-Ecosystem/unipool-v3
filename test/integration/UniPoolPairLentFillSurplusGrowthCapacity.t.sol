// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    FillTickParams,
    FrontReason,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderFilledData,
    OrderValue,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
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

/// @title Companion of {UniPoolPairLentOrderFillCapacityClampTest} for the SURPLUS-FUNDED arm of the lent-fill
/// capacity charge. {UniPoolPairSweep._consumeFillBudgets} debited `Pass.capacityBudget` by `fronted +
/// principal·lendBorrowBps/BPS` while {UniPoolPairSweep._fillOrderLegs} hands `fronted + growthFunded` to
/// {UniPoolPairClaim._applyFillCustody}, which books the WHOLE delivered growth onto `frontedYield`. Growth the
/// REALIZED SURPLUS funds carries `fronted == 0`, so its booking was charged nothing: one pass crossing several grown
/// lent walls spent `growth + lendBorrowBps·principal` of two-bucket headroom against a `lendBorrowBps·principal`
/// charge, pushing `totalBorrowed + frontedYield` past the post-fill `sideCap` and bricking every voluntary lent exit
/// ({UniPoolPairClaim._requireLentExitCapacity}) — the exact accounting the clamp exists to prevent. The charge now
/// carries `growthFunded` too, so the pass's charge basis and the ledger's booking basis are the same quantity.
/// The reference cap holds the RESERVE term at its pre-swap value: a swap's curve leg legitimately shrinks
/// `borrowLimitBps·pricingReserve` (the documented inert over-region, see {UniPoolPairAvailability._calcSideCap}), so
/// only the lent term may move for the fill's own consumption to be isolated. A swap whose curve leg drains the
/// reserve can still leave the side in that over-region and block the voluntary exits — accepted, self-resolving
/// behaviour this fixture does not assert away; what it pins is that the FILLS no longer contribute to it.
contract UniPoolPairLentFillSurplusGrowthCapacityTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant BPS = 10_000;
    uint256 constant BORROW_LIMIT_BPS = 8500;
    uint256 constant LEND_BORROW_BPS = 9000;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    uint128[4] internal walls = [uint128(444e18), 50e18, 5_600_000_000_000_000_000, 700_000_000_000_000_000];
    uint256[4] internal orderIds;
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

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, ps);
        factory.setLendBorrowBps(uint16(LEND_BORROW_BPS), ps);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _placeLentToken0Order(uint128 principal, int24 tick) internal returns (uint256 orderId) {
        token0.mint(maker, principal);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, principal, true, address(0));
        vm.stopPrank();
    }

    function _borrowOneToken0(uint128 amount, int16 offset) internal returns (bool ok) {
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
                amountOut: amount,
                liquidationTick: currentTick + IUniPoolPair(address(pair)).getTickBuffer() + offset,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId loanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            loanIds.push(loanId);
            ok = true;
        } catch {
            ok = false;
        }
        vm.stopPrank();
    }

    function _borrowToken0Toward(uint256 targetGross, uint128 chunk) internal {
        for (uint256 k = 0; k < 80; ++k) {
            Ledger memory l = pair.ledger0();
            uint256 cur = uint256(l.totalBorrowed) + l.frontedYield;
            if (cur >= targetGross) break;
            uint256 remaining = targetGross - cur;
            uint128 amt = remaining < chunk ? uint128(remaining) : chunk;
            if (amt == 0) break;
            if (!_borrowOneToken0(amt, int16(int256(6 + k)))) {
                if (!_borrowOneToken0(amt / 4 + 1, int16(int256(6 + k)))) break;
            }
        }
    }

    function _swapToken0Out(uint128 amountIn) internal returns (bool ok) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok = true;
        } catch {
            ok = false;
        }
        vm.stopPrank();
    }

    struct FillLog {
        uint256 fills;
        uint256 lentFills;
        uint256 bookings;
        uint256 booked;
        int128 frontedAfter;
    }

    function _decodeFills() internal returns (FillLog memory log_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                log_.fills++;
                if (abi.decode(logs[i].data, (OrderFilledData)).isLent) log_.lentFills++;
            } else if (logs[i].topics[0] == IUniPoolPairCore.YieldFronted.selector) {
                (,, uint128 fronted, int128 frontedAfter) =
                    abi.decode(logs[i].data, (bool, FrontReason, uint128, int128));
                (log_.bookings, log_.booked, log_.frontedAfter) =
                (log_.bookings + 1, log_.booked + fronted, frontedAfter);
            }
        }
    }

    function _headroom0() internal view returns (uint256) {
        Ledger memory l = pair.ledger0();
        return IUniPoolPair(address(pair)).getSideCap(true) - uint256(l.totalBorrowed) - l.frontedYield;
    }

    function _reserveNeutralCap(Ledger memory pre, Ledger memory post) internal pure returns (uint256) {
        return uint256(pre.pricingReserve) * BORROW_LIMIT_BPS / BPS
            + (uint256(post.lentOrderTotal) + post.lentCollatTotal + post.supplyBalance) * LEND_BORROW_BPS / BPS;
    }

    /// @dev Last first: a repay moves the owner's last loan into the closed one's list slot.
    function _repayAllToken0() internal {
        for (uint256 i = loanIds.length; i > 0; --i) {
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanIds[i - 1]);
            uint256 due =
                Repay._calcAmountToRepay(loan.scaledDebt, IUniPoolPair(address(pair)).getInterestMultiplier0());
            token0.mint(borrower, due + 1e18);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            pair.repay(
                RepayParams({
                    loanId: loanIds[i - 1],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
            vm.stopPrank();
        }
        delete loanIds;
    }

    function _orderSpill0() internal view returns (uint256) {
        (uint256 availOrder,,) = pair.committedEscrowAvailability(true);
        return uint256(pair.ledger0().orderBalance) - availOrder;
    }

    function _arm(uint256 warpSecs, uint256 donation) internal {
        int24 st = _spotTick();
        for (uint256 i; i < walls.length; ++i) {
            orderIds[i] = _placeLentToken0Order(walls[i], st - int16(int256(i)));
        }
        _borrowToken0Toward(850e18, 40e18);
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        pair.updateState();
        if (donation != 0) {
            token0.mint(address(this), donation);
            token0.transfer(address(pair), donation);
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentFill_surplusFundedGrowth_chargedAgainstCapacityBudget() public {
        _arm(90 days, 1200e18);

        Ledger memory pre = pair.ledger0();
        uint256 headroom = _headroom0();
        assertEq(pre.frontedYield, 0, "regime: the ledger starts flat");
        assertGt(pre.supplyIndex, 1e27, "regime: the walls grew above raw principal");
        assertGt(pair.flipOrderEscrowBase(true), pre.orderBalance, "regime: a realized surplus is present");

        vm.recordLogs();
        assertTrue(_swapToken0Out(335e18), "swap reverted");
        FillLog memory fills = _decodeFills();

        Ledger memory post = pair.ledger0();
        assertGe(fills.lentFills, 2, "regime: a multi-wall pass");
        assertEq(fills.bookings, 1, "one FILL booking for the whole pass");
        assertGt(fills.booked, 0, "regime: the fills delivered growth");
        uint256 booked = fills.booked;
        assertEq(uint256(post.frontedYield), booked, "the ledger books every wei of the delivered growth");
        assertEq(int256(fills.frontedAfter), int256(uint256(post.frontedYield)), "the booking reports the ledger");

        uint256 principalFilled = uint256(pre.lentOrderTotal) - post.lentOrderTotal;
        assertGt(principalFilled, 0, "regime: lent principal exited through the fills");
        assertLe(
            booked + principalFilled * LEND_BORROW_BPS / BPS,
            headroom,
            "the pass spent more capacity than the budget it was handed"
        );
        assertLe(
            uint256(post.totalBorrowed) + post.frontedYield,
            _reserveNeutralCap(pre, post),
            "the fills breached the two-bucket cap"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lentFill_neverBreachesReserveNeutralCap(
        uint256 warpSeed,
        uint256 donationSeed,
        uint128 amountInSeed
    ) public {
        _arm(bound(warpSeed, 1 days, 120 days), bound(donationSeed, 0, 4000e18));

        Ledger memory pre = pair.ledger0();
        uint256 headroom = _headroom0();
        int256 frontPre = IUniPoolPair(address(pair)).getFrontedYield(true);

        vm.recordLogs();
        _swapToken0Out(uint128(bound(amountInSeed, 1e15, 340e18)));
        FillLog memory fills = _decodeFills();

        Ledger memory post = pair.ledger0();
        if (post.lentOrderTotal == pre.lentOrderTotal && post.frontedYield == pre.frontedYield) return;

        assertLe(fills.bookings, 1, "at most one FILL booking per pass");
        uint256 booked = fills.booked;
        assertEq(
            IUniPoolPair(address(pair)).getFrontedYield(true) - frontPre,
            int256(booked),
            "the booking is the ledger's rise"
        );
        uint256 principalFilled = uint256(pre.lentOrderTotal) - post.lentOrderTotal;
        assertLe(
            booked + principalFilled * LEND_BORROW_BPS / BPS,
            headroom,
            "the pass spent more capacity than the budget it was handed"
        );
        assertLe(
            uint256(post.totalBorrowed) + post.frontedYield,
            _reserveNeutralCap(pre, post),
            "the fills breached the two-bucket cap"
        );
        assertLe(post.lentOrderTotal, pre.lentOrderTotal, "a fill grew the lent order principal");
    }

    /// @dev Borrowers repay in full, which leaves their interest as cash past every reservation and the side with no
    /// receivable to front against; new borrowers then take part of the wall's escrow back out. The payout base nets
    /// that spill off `orderBalance` once, and the surplus is what it adds past the order class's availability. Netting
    /// the spill a second time (`base − orderBalance`) read no surplus here, so the growth cap refused the wall and
    /// the fill reverted with nothing to deliver.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lentFill_borrowedOutWall_surplusPastTheSpillFundsTheGrowth() public {
        int24 st = _spotTick();
        uint256 orderId = _placeLentToken0Order(50e18, st);
        _borrowToken0Toward(300e18, 40e18);
        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();
        _repayAllToken0();
        assertEq(_orderSpill0(), 0, "regime: the repay returned the borrowed-out escrow");
        uint256 cash = pair.flipOrderEscrowBase(true) - pair.ledger0().orderBalance;
        for (uint256 k; k < 40 && 2 * _orderSpill0() < cash; ++k) {
            _borrowOneToken0(10e18, int16(int256(6 + k)));
        }

        OrderValue memory wall = IUniPoolPair(address(pair)).getOrderValue(orderId);
        (uint256 availOrder,,) = pair.committedEscrowAvailability(true);
        uint256 base = pair.flipOrderEscrowBase(true);
        assertEq(pair.frontableCeilingOf(true), 0, "regime: nothing accrued to front against");
        assertLe(base, pair.ledger0().orderBalance, "regime: netting the spill twice leaves no surplus");
        assertGe(base - availOrder, wall.value - wall.principal, "regime: the surplus covers the wall's growth");

        uint256 snap = vm.snapshotState();
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, true, address(0));
        vm.revertToState(snap);

        uint256 lentBefore = pair.ledger0().lentOrderTotal;
        token1.mint(taker, 100e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        (uint128 out,) =
            pair.fillTick(FillTickParams({ isToken0Out: true, tick: st, amountIn: 100e18, amountOut: 0, to: taker }));
        vm.stopPrank();
        FillLog memory fills = _decodeFills();

        assertEq(fills.fills, 1, "the wall filled");
        assertEq(fills.lentFills, 1, "the lent wall filled");
        assertLe(fills.bookings, 1, "one FILL booking at most for the call");
        assertGt(
            out, lentBefore - pair.ledger0().lentOrderTotal, "the wall delivered growth past the principal it consumed"
        );
        assertEq(cancelled, wall.value, "regime: a cash cancel of the wall pays its whole grown value");
        assertEq(out, cancelled, "the wall delivers what its cash cancel pays: its principal plus the surplus");
    }
}
