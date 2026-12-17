// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdAssertions } from "forge-std/StdAssertions.sol";
import { StdCheats } from "forge-std/StdCheats.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    OrderCancelledData,
    OrderExit,
    OrderPlacement,
    PairCreationConfig,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LoanLists, LoanListsLib } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import { ceilingCurvePairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolPairLentConservationHandler is CommonBase, StdAssertions, StdCheats, StdUtils {
    using FixedPointMathLib for uint256;
    using OrderListsLib for OrderLists;
    using LoanListsLib for LoanLists;

    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;

    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal pairViews;
    MockERC20 internal token0;
    MockERC20 internal token1;

    struct TickKey {
        bool inputIsToken0;
        int24 tick;
    }

    TickKey[] internal orderTicks;
    mapping(bytes32 => bool) internal tickSeen;
    OrderLists internal orderLists;
    LoanLists internal loanLists;

    mapping(bool => uint256) public depositedInput;
    mapping(bool => uint256) public withdrawnInput;
    mapping(bool => uint256) public maxIndexSeen;

    uint256 public ordersPlaced;
    uint256 public ordersCancelled;
    uint256 public ordersCollected;
    uint256 public wallFills;
    uint256 public loansOpened;

    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1) {
        pair = harness;
        pairViews = IUniPoolPair(address(harness));
        token0 = mockToken0;
        token1 = mockToken1;
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        maxIndexSeen[true] = pair.ledger0().supplyIndex;
        maxIndexSeen[false] = pair.ledger1().supplyIndex;
    }

    function warpAndAccrue(uint256 secondsSeed) external {
        vm.warp(vm.getBlockTimestamp() + bound(secondsSeed, 1, 3 days));
        pairViews.updateState();
        _snap();
    }

    function placeOrder(bool inputIsToken0, bool wantsLent, uint256 tickSeed, uint256 amountSeed) external {
        (bool ok, int24 spotTick) = _trySpotTick();
        if (!ok) return;
        int256 offset = int256(bound(tickSeed, 1, 60));
        int256 tickWide = inputIsToken0 ? int256(spotTick) - offset : int256(spotTick) + offset;
        if (
            tickWide <= TickMath._minTick(gridOf(IUniPoolPair(address(pair))))
                || tickWide >= TickMath._maxTick(gridOf(IUniPoolPair(address(pair))))
        ) return;
        int24 tick = int24(tickWide);
        uint128 inputAmount;
        {
            (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
            inputAmount = uint128(bound(amountSeed, inputIsToken0 ? min0 : min1, 100_000e18));
        }
        (inputIsToken0 ? token0 : token1).mint(address(this), inputAmount);
        try pair.placeOrder(inputIsToken0, tick, inputAmount, wantsLent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.add(address(this), id);
            depositedInput[inputIsToken0] += inputAmount;
            _recordTick(inputIsToken0, tick);
            ordersPlaced++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function cancelOrder(uint256 orderSeed) external {
        uint256 count = orderLists.count(address(this));
        if (count == 0) return;
        uint256 orderId = orderLists.at(address(this), bound(orderSeed, 0, count - 1));
        Order memory o = pairViews.getOrder(orderId);
        try pair.cancelOrder(orderId, 0, false, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256 cancelled, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.sync(pairViews, address(this), orderId);
            withdrawnInput[o.inputIsToken0] += cancelled;
            ordersCancelled++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function collectOrder(uint256 orderSeed) external {
        uint256 count = orderLists.count(address(this));
        if (count == 0) return;
        uint256 orderId = orderLists.at(address(this), bound(orderSeed, 0, count - 1));
        try pair.collectOrder(orderId, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.sync(pairViews, address(this), orderId);
            ordersCollected++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function fillOrder(uint256 tickSeed, uint256 amountSeed) external {
        if (orderTicks.length == 0) return;
        TickKey memory key = orderTicks[bound(tickSeed, 0, orderTicks.length - 1)];
        uint128 amountIn = uint128(bound(amountSeed, 1e9, 200_000e18));
        (key.inputIsToken0 ? token1 : token0).mint(address(this), amountIn);
        try pair.fillTick(
            FillTickParams({
                isToken0Out: key.inputIsToken0, tick: key.tick, amountIn: amountIn, amountOut: 0, to: address(this)
            })
        ) {
            wallFills++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function swapExactIn(bool isToken0Out, uint256 amountSeed) external {
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        uint256 reserveIn = isToken0Out ? r1 : r0;
        if (reserveIn < 3e9) return;
        uint128 amountIn = uint128(bound(amountSeed, 1e9, reserveIn / 3));
        (isToken0Out ? token1 : token0).mint(address(this), amountIn);
        try pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        ) { }
        catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function openBorrow(bool isToken0, uint256 amountSeed, uint256 tickSeed) external {
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        if (r0 == 0 || r1 == 0) return;
        int24 liqTick;
        {
            uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
            if (price < OnePercentGrid.MIN_PRICE * 2) return;
            uint256 multiplier = isToken0 ? pairViews.getInterestMultiplier0() : pairViews.getInterestMultiplier1();
            int24 currentTick =
                pairViews.calcTickAtPrice(price, multiplier, pairViews.previewYieldAccumulator(isToken0), true);
            int256 tickWide = int256(currentTick) + int256(pairViews.getTickBuffer()) + int256(bound(tickSeed, 1, 80));
            if (
                tickWide <= TickMath._minTick(gridOf(IUniPoolPair(address(pair))))
                    || tickWide >= int256(TickMath._maxTick(gridOf(IUniPoolPair(address(pair))))) - 1
            ) return;
            liqTick = int24(tickWide);
        }
        uint128 amountOut;
        try pairViews.getAvailableBorrow(liqTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            uint256 cap = FixedPointMathLib.min(onTick, FixedPointMathLib.min(inRange, 1e26));
            if (cap < 1e9) return;
            amountOut = uint128(bound(amountSeed, 1e9, cap));
        } catch {
            return;
        }
        (isToken0 ? token1 : token0).mint(address(this), 1e30);
        try pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: address(this),
                to: address(this),
                callbackData: ""
            })
        ) returns (
            LoanId id, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            loanLists.add(address(this), id);
            loansOpened++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function repayAny(uint256 loanSeed, uint256 amountSeed) external {
        uint256 count = loanLists.count(address(this));
        if (count == 0) return;
        uint256 start = bound(loanSeed, 0, count - 1);
        for (uint256 i; i < count; ++i) {
            LoanId loanId = loanLists.at(address(this), (start + i) % count);
            LoanInfo memory loan = pairViews.getLoan(loanId);
            if (loan.amount == 0 || !pairViews.getIsLoanActive(loanId)) continue;
            uint128 amount = uint128(bound(amountSeed, 1, loan.amount));
            uint256 mNow = loan.isToken0
                ? pairViews.previewInterestMultiplier0(vm.getBlockTimestamp())
                : pairViews.previewInterestMultiplier1(vm.getBlockTimestamp());
            uint256 slice = uint256(loan.scaledDebt).fullMulDiv(amount, loan.amount);
            (loan.isToken0 ? token0 : token1).mint(address(this), Repay._calcAmountToRepay(slice, mNow) + 2);
            RepayParams memory lbRepay2 = RepayParams({
                loanId: loanId,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp()),
                requireCash: false,
                callbackData: ""
            });
            try pair.repay(lbRepay2, LoanBook.batchOf(address(pair), lbRepay2.loanId)) returns (
                bool, uint256, bytes memory lbBatch2
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
                loanLists.sync(pairViews, address(this), loanId);
            } catch (bytes memory err) {
                _acceptTypedRevert(err);
            }
            break;
        }
        _snap();
    }

    function placeBatch(uint256 seed) external {
        (bool ok, int24 spotTick) = _trySpotTick();
        if (!ok) return;
        (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
        uint256 n = bound(seed, 1, 4);
        OrderPlacement[] memory orders = new OrderPlacement[](n);
        uint256[2] memory offered;
        for (uint256 i; i < n; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            bool isToken0 = r & 1 == 0;
            int256 offset = int256(bound(r >> 8, 1, 60));
            int256 tickWide = isToken0 ? int256(spotTick) - offset : int256(spotTick) + offset;
            if (
                tickWide <= TickMath._minTick(gridOf(IUniPoolPair(address(pair))))
                    || tickWide >= TickMath._maxTick(gridOf(IUniPoolPair(address(pair))))
            ) return;
            uint128 amount = uint128(bound(r >> 32, isToken0 ? min0 : min1, 100_000e18));
            orders[i] = OrderPlacement({
                isLiquidity: false,
                inputIsToken0: isToken0,
                isLent: (r >> 1) & 1 == 0,
                tick: int24(tickWide),
                inputAmount: amount,
                amount0Max: 0,
                amount1Max: 0,
                minShares: 0
            });
            offered[isToken0 ? 0 : 1] += amount;
        }
        token0.mint(address(this), offered[0]);
        token1.mint(address(this), offered[1]);
        try pair.placeOrders(orders, address(0)) returns (uint256 firstId, bytes[] memory bookBatches) {
            OrderBook.keepAll(address(pair), bookBatches);
            depositedInput[true] += offered[0];
            depositedInput[false] += offered[1];
            for (uint256 i; i < n; i++) {
                orderLists.add(address(this), firstId + i);
                _recordTick(orders[i].inputIsToken0, orders[i].tick);
            }
            ordersPlaced += n;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function exitBatch(uint256 seed) external {
        uint256 count = orderLists.count(address(this));
        if (count == 0) return;
        uint256 n = bound(seed, 1, count < 3 ? count : 3);
        OrderExit[] memory exits = new OrderExit[](n);
        uint256 collects;
        for (uint256 i; i < n; i++) {
            bool collect = (seed >> i) & 1 == 1;
            if (collect) collects++;
            exits[i] = OrderExit({
                kind: uint8(
                    collect ? IUniPoolPairCore.ActionKind.COLLECT_ORDER : IUniPoolPairCore.ActionKind.CANCEL_ORDER
                ),
                orderId: orderLists.at(address(this), count - 1 - i),
                amount: 0,
                requireCash: false,
                tick: 0
            });
        }
        vm.recordLogs();
        try pair.exitOrders(exits, address(0), OrderBook.batchesFor(address(pair), exits)) returns (
            bytes[] memory bookBatches
        ) {
            OrderBook.keepAll(address(pair), bookBatches);
            _bookBatchCancels(vm.getRecordedLogs());
            for (uint256 i; i < n; i++) {
                orderLists.sync(pairViews, address(this), exits[i].orderId);
            }
            ordersCollected += collects;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function orderTickCount() external view returns (uint256 count_) {
        count_ = orderTicks.length;
    }

    /// @dev What {cancelOrder} books off its return, read off a batch's events: each cancel's cash payout, and
    /// nothing for a lent cancel re-homed onto this handler's supply position (its {Supplied} precedes its cancel).
    function _bookBatchCancels(Vm.Log[] memory logs) internal {
        bool[2] memory rehoming;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (
                logs[i].topics[0] == IUniPoolPairCore.Supplied.selector
                    && address(uint160(uint256(logs[i].topics[1]))) == address(this)
            ) {
                (bool isToken0,,) = abi.decode(logs[i].data, (bool, uint128, uint128));
                rehoming[isToken0 ? 0 : 1] = true;
            } else if (logs[i].topics[0] == IUniPoolPairCore.OrderCancelled.selector) {
                OrderCancelledData memory c = abi.decode(logs[i].data, (OrderCancelledData));
                uint256 side = c.inputIsToken0 ? 0 : 1;
                if (rehoming[side]) rehoming[side] = false;
                else withdrawnInput[c.inputIsToken0] += uint256(c.principalReturned) + c.yieldPaid;
                ordersCancelled++;
            }
        }
    }

    function _recordTick(bool inputIsToken0, int24 tick) internal {
        bytes32 id = keccak256(abi.encode(inputIsToken0, tick));
        if (tickSeen[id]) return;
        tickSeen[id] = true;
        orderTicks.push(TickKey({ inputIsToken0: inputIsToken0, tick: tick }));
    }

    function _trySpotTick() internal view returns (bool ok_, int24 spotTick_) {
        try pair.spotWad() returns (uint256 spot) {
            if (spot < OnePercentGrid.MIN_PRICE * 2 || spot > TickMath.MAX_PRICE / 2) return (false, 0);
            return (true, TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair)))));
        } catch {
            return (false, 0);
        }
    }

    function _acceptTypedRevert(bytes memory err) internal pure {
        if (err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }

    function _snap() internal {
        maxIndexSeen[true] = FixedPointMathLib.max(maxIndexSeen[true], pair.ledger0().supplyIndex);
        maxIndexSeen[false] = FixedPointMathLib.max(maxIndexSeen[false], pair.ledger1().supplyIndex);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
contract UniPoolPairLentOrderConservationInvariantTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    UniPoolPairLentConservationHandler internal handler;

    uint256 internal constant CONSERVATION_SLACK = 1e9;

    function setUp() public virtual override {
        super.setUp();
        handler = new UniPoolPairLentConservationHandler(pair, token0, token1);

        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = UniPoolPairLentConservationHandler.warpAndAccrue.selector;
        selectors[1] = UniPoolPairLentConservationHandler.placeOrder.selector;
        selectors[2] = UniPoolPairLentConservationHandler.cancelOrder.selector;
        selectors[3] = UniPoolPairLentConservationHandler.collectOrder.selector;
        selectors[4] = UniPoolPairLentConservationHandler.fillOrder.selector;
        selectors[5] = UniPoolPairLentConservationHandler.swapExactIn.selector;
        selectors[6] = UniPoolPairLentConservationHandler.openBorrow.selector;
        selectors[7] = UniPoolPairLentConservationHandler.repayAny.selector;
        selectors[8] = UniPoolPairLentConservationHandler.placeBatch.selector;
        selectors[9] = UniPoolPairLentConservationHandler.exitBatch.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_handlerDrivesLentOrderLifecycle() public virtual {
        handler.openBorrow(true, 50_000e18, 6);
        handler.placeOrder(true, true, 10, 40_000e18);
        handler.placeOrder(false, false, 10, 40_000e18);
        handler.warpAndAccrue(30 days);
        handler.swapExactIn(true, type(uint128).max);
        handler.fillOrder(0, 80_000e18);
        handler.collectOrder(0);
        handler.warpAndAccrue(30 days);
        handler.cancelOrder(0);

        assertGe(handler.ordersPlaced(), 1, "smoke: no order placed");
        _assertLentOrderConservation();
        _assertWedgeBoth();
    }

    function invariant_lentOrderConservationAndWedge() public view {
        _assertLentOrderConservation();
        _assertWedgeBoth();
    }

    function _assertLentOrderConservation() internal view {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertLe(l0.reserveShares, l0.totalSupplyShares, "reserveShares exceeds totalSupplyShares (token0)");
        assertLe(l1.reserveShares, l1.totalSupplyShares, "reserveShares exceeds totalSupplyShares (token1)");
        _assertInputConservation(true);
        _assertInputConservation(false);
    }

    function _assertInputConservation(bool isToken0) internal view {
        uint256 deposited = handler.depositedInput(isToken0);
        uint256 withdrawn = handler.withdrawnInput(isToken0);
        uint256 maxIndex = handler.maxIndexSeen(isToken0);
        uint256 ceiling = deposited.fullMulDiv(maxIndex, RAY) + CONSERVATION_SLACK;
        assertLe(
            withdrawn,
            ceiling,
            isToken0 ? "token0 maker over-withdrew vs deposit+yield" : "token1 maker over-withdrew vs deposit+yield"
        );
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
contract UniPoolPairLentOrderConservationInvariantCeilingCurveTest is UniPoolPairLentOrderConservationInvariantTest {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}
