// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdAssertions } from "forge-std/StdAssertions.sol";
import { StdCheats } from "forge-std/StdCheats.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    ExecBucket,
    FillTickParams,
    LiquidityPosition,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    OrderExit,
    OrderPlacement,
    PairCreationConfig,
    RepayParams,
    SwapParams,
    TickData,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { lpHeldBy, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans, LoanLists, LoanListsLib } from "../utils/LoanLists.sol";
import { IMintableToken, SpotDriver, borrowRoom, loanDueAtSpot, offsetWithinReach } from "../utils/MatrixReach.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import {
    ceilingCurvePairCreationConfig,
    unguardedCeilingCurvePairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @notice Ghost key of one exec SUB-bucket slot a placement joined; fills accrue `outputOwed` on this exact slot
/// (a full consume bumps the live version but the reserved pots stay here until collected), so the set of ever-joined
/// slots is exactly the set of slots with a nonzero pot.
struct BucketKey {
    bool inputIsToken0;
    bool isLent;
    int24 tick;
    uint232 version;
}

/// @notice Ghost key of one loan-tick slot a borrow joined (liquidation bumps the version and orphans the slot).
struct LoanTickKey {
    bool isToken0;
    int24 tick;
    uint232 version;
}

/// @title Randomized-op handler for the stateful invariant suite: every user-facing pair action, input-bounded so the
/// happy path is reachable, with designed block-and-retry reverts swallowed and everything else (incl. every Panic)
/// rethrown. `updateState`, `liquidate` and `distributeProtocolFees` run UNWRAPPED — "the preamble never bricks" is
/// itself an invariant (the 0x11 brick class).
contract UniPoolPairInvariantHandler is CommonBase, StdAssertions, StdCheats, StdUtils, SpotDriver {
    using FixedPointMathLib for uint256;
    using OrderListsLib for OrderLists;
    using LoanListsLib for LoanLists;

    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;

    // the second actor: loans are transferred to/from it and its EIP-712 delegations are signed with this key
    uint256 internal constant DELEGATE_PK = 0xDE1E647E;

    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal pairViews;
    MockERC20 internal token0;
    MockERC20 internal token1;
    address public delegateOwner;

    BucketKey[] internal buckets;
    mapping(bytes32 => bool) internal bucketSeen;
    LoanTickKey[] internal loanTicks;
    mapping(bytes32 => bool) internal loanTickSeen;
    OrderLists internal orderLists;
    LoanLists internal loanLists;

    uint256 internal lastSupplyIndex0;
    uint256 internal lastSupplyIndex1;
    uint256 internal lastMultiplier0;
    uint256 internal lastMultiplier1;
    uint256 internal lastTotalBorrowed0;
    uint256 internal lastTotalBorrowed1;
    uint256 internal lastUpdateTimestamp;

    uint256 public ordersPlaced;
    uint256 public ordersCancelled;
    uint256 public ordersSliced;
    uint256 public ordersCollected;
    uint256 public wallFills;
    uint256 public loansOpened;
    uint256 public loanBatchesOpened;
    uint256 public loanRepays;
    uint256 public collateralToggles;
    /// @notice Loans that reached the LENT-collateral state in the same call that opened them. Zero means the book
    /// is all pure custody except for whatever `toggleCollateralLend` managed to flip.
    uint256 public loansLentAtBirth;
    uint256 public lpMints;
    uint256 public lpBurns;
    uint256 public fillClaimsHighWater;
    uint256 public frontedHighWater;
    uint256 public loanTransfers;
    uint256 public delegatedTransfers;
    uint256 public orderTransfers;
    uint256 public delegatedOrderTransfers;
    uint256 public delegatedRepays;
    uint256 public delegatedBurns;
    uint256 public loanMoves;
    uint256 public lentLoanMoves;
    uint256 public delegatedMoves;

    address public constant LIQUIDITY_PEER = address(0x9EE4);

    int24[] internal liquidityCells;
    mapping(int24 => bool) internal liquidityCellSeen;

    uint256 public liquidityDeposits;
    uint256 public liquidityCloses;
    uint256 public liquidityTransfers;
    uint256 public delegatedLiquidityTransfers;
    uint256 public liquidityTransfersRefused;
    uint256 public staleLiquidityTransfersRefused;

    TickGrid internal grid;

    uint256 internal immutable PRECISION0;
    uint256 internal immutable PRECISION1;
    uint256 internal immutable SMALLEST_TRADE0;
    uint256 internal immutable SMALLEST_TRADE1;
    uint256 internal immutable SMALLEST_REACH_ROOM;
    uint256 internal immutable SMALLEST_SUPPLY0;
    uint256 internal immutable SMALLEST_SUPPLY1;
    uint256 internal immutable SMALLEST_MINT0;
    uint256 internal immutable LARGEST_OFFER0;
    uint256 internal immutable LARGEST_OFFER1;
    uint256 internal immutable LARGEST_FILL0;
    uint256 internal immutable LARGEST_FILL1;
    uint256 internal immutable LARGEST_LOAN0;
    uint256 internal immutable LARGEST_LOAN1;

    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1) {
        pair = harness;
        pairViews = IUniPoolPair(address(harness));
        (uint64 lnBase,,, uint16 rangeSize) = pairViews.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        token0 = mockToken0;
        token1 = mockToken1;
        uint256 precision0 = 10 ** (18 - mockToken0.decimals());
        uint256 precision1 = 10 ** (18 - mockToken1.decimals());
        PRECISION0 = precision0;
        PRECISION1 = precision1;
        SMALLEST_TRADE0 = _inTokenUnits(1e9, precision0);
        SMALLEST_TRADE1 = _inTokenUnits(1e9, precision1);
        SMALLEST_REACH_ROOM = FixedPointMathLib.min(SMALLEST_TRADE0, SMALLEST_TRADE1);
        SMALLEST_SUPPLY0 = _inTokenUnits(1e12, precision0);
        SMALLEST_SUPPLY1 = _inTokenUnits(1e12, precision1);
        SMALLEST_MINT0 = _inTokenUnits(1e15, precision0);
        LARGEST_OFFER0 = _inTokenUnits(100_000e18, precision0);
        LARGEST_OFFER1 = _inTokenUnits(100_000e18, precision1);
        LARGEST_FILL0 = _inTokenUnits(200_000e18, precision0);
        LARGEST_FILL1 = _inTokenUnits(200_000e18, precision1);
        LARGEST_LOAN0 = _inTokenUnits(1e26, precision0);
        LARGEST_LOAN1 = _inTokenUnits(1e26, precision1);
        delegateOwner = vm.addr(DELEGATE_PK);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        lastSupplyIndex0 = l0.supplyIndex;
        lastSupplyIndex1 = l1.supplyIndex;
        lastMultiplier0 = l0.interestMultiplier;
        lastMultiplier1 = l1.interestMultiplier;
        lastTotalBorrowed0 = l0.totalBorrowed;
        lastTotalBorrowed1 = l1.totalBorrowed;
        lastUpdateTimestamp = pairViews.getLastUpdateTimestamp();
    }

    /* ─────────────────────────────── actions
    ─────────────────────────────── */

    function warpAndAccrue(uint256 secondsSeed) external {
        vm.warp(vm.getBlockTimestamp() + bound(secondsSeed, 1, 1 days));
        pairViews.updateState();
        _snap();
    }

    function swapExactIn(bool isToken0Out, uint256 amountSeed) external {
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        uint256 reserveIn = isToken0Out ? r1 : r0;
        uint256 smallest = _smallestTrade(!isToken0Out);
        if (reserveIn < 3 * smallest) return;
        uint128 amountIn = uint128(bound(amountSeed, smallest, reserveIn / 3));
        MockERC20 tokenIn = isToken0Out ? token1 : token0;
        tokenIn.mint(address(this), amountIn);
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

    function placeLimitOrder(bool inputIsToken0, bool wantsLent, uint256 tickSeed, uint256 amountSeed) external {
        (bool ok, int24 spotTick) = _trySpotTick();
        if (!ok) return;
        int24 tick;
        {
            int256 offset = int256(bound(tickSeed, 1, 60));
            int256 tickWide = inputIsToken0 ? int256(spotTick) - offset : int256(spotTick) + offset;
            if (tickWide <= TickMath._minTick(grid) || tickWide >= TickMath._maxTick(grid)) return;
            tick = int24(tickWide);
        }
        uint128 inputAmount;
        {
            (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
            inputAmount = uint128(bound(amountSeed, inputIsToken0 ? min0 : min1, _largestOffer(inputIsToken0)));
            if (wantsLent) inputAmount = _withinLentCapacity(tick, inputIsToken0, inputAmount);
        }
        (inputIsToken0 ? token0 : token1).mint(address(this), inputAmount);
        try pair.placeOrder(inputIsToken0, tick, inputAmount, wantsLent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.add(address(this), id);
            uint232 version = wantsLent
                ? pairViews.getExecTickVersion(tick, inputIsToken0)
                : pairViews.getExecTickVersionDead(tick, inputIsToken0);
            _recordBucket(BucketKey({ inputIsToken0: inputIsToken0, isLent: wantsLent, tick: tick, version: version }));
            ordersPlaced++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function cancelLimitOrder(uint256 orderSeed, uint256 amountSeed) external {
        uint256 count = orderLists.count(address(this));
        if (count == 0) return;
        uint256 orderId = orderLists.at(address(this), bound(orderSeed, 0, count - 1));
        uint256 amountOut =
            amountSeed % 3 == 0 ? 0 : bound(amountSeed, 1, uint256(pairViews.getOrder(orderId).inputAmount) + 1);
        try pair.cancelOrder(orderId, amountOut, false, address(0), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.sync(pairViews, address(this), orderId);
            if (amountOut == 0) ordersCancelled++;
            else ordersSliced++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function placeLimitOrderBatch(uint256 seed) external {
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
            if (tickWide <= TickMath._minTick(grid) || tickWide >= TickMath._maxTick(grid)) return;
            orders[i] = OrderPlacement({
                isLiquidity: false,
                inputIsToken0: isToken0,
                isLent: (r >> 1) & 1 == 0,
                tick: int24(tickWide),
                inputAmount: uint128(bound(r >> 32, isToken0 ? min0 : min1, _largestOffer(isToken0))),
                amount0Max: 0,
                amount1Max: 0,
                minShares: 0
            });
            offered[isToken0 ? 0 : 1] += orders[i].inputAmount;
        }
        token0.mint(address(this), offered[0]);
        token1.mint(address(this), offered[1]);
        try pair.placeOrders(orders, address(0)) returns (uint256 firstId, bytes[] memory bookBatches) {
            OrderBook.keepAll(address(pair), bookBatches);
            _bookBatch(orders, firstId);
            ordersPlaced += n;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function exitLimitOrderBatch(uint256 seed) external {
        uint256 count = orderLists.count(address(this));
        if (count == 0) return;
        uint256 n = bound(seed, 1, count < 3 ? count : 3);
        OrderExit[] memory exits = new OrderExit[](n);
        for (uint256 i; i < n; i++) {
            uint256 orderId = orderLists.at(address(this), count - 1 - i);
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            exits[i] = OrderExit({
                kind: uint8(
                    r % 3 == 0 ? IUniPoolPairCore.ActionKind.COLLECT_ORDER : IUniPoolPairCore.ActionKind.CANCEL_ORDER
                ),
                orderId: orderId,
                amount: r % 3 == 2 ? bound(r >> 8, 1, uint256(pairViews.getOrder(orderId).inputAmount) + 1) : 0,
                requireCash: false,
                tick: 0
            });
        }
        try pair.exitOrders(exits, address(0), OrderBook.batchesFor(address(pair), exits)) returns (
            bytes[] memory bookBatches
        ) {
            OrderBook.keepAll(address(pair), bookBatches);
            for (uint256 i; i < n; i++) {
                orderLists.sync(pairViews, address(this), exits[i].orderId);
                if (exits[i].kind == uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER)) ordersCollected++;
                else if (exits[i].amount == 0) ordersCancelled++;
                else ordersSliced++;
            }
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function collectLimitOrder(uint256 orderSeed) external {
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

    function transferOrderToDelegate(uint256 orderSeed) external {
        uint256 count = orderLists.count(address(this));
        if (count == 0) return;
        uint256 orderId = orderLists.at(address(this), bound(orderSeed, 0, count - 1));
        pair.transferOrder(orderId, delegateOwner, "");
        orderLists.sync(pairViews, address(this), orderId);
        orderTransfers++;
        _snap();
    }

    function transferOrderDelegated(uint256 orderSeed) external {
        uint256 count = orderLists.count(delegateOwner);
        if (count == 0) return;
        uint256 orderId = orderLists.at(delegateOwner, bound(orderSeed, 0, count - 1));
        Delegation memory delegation = _delegation(
            uint8(IUniPoolPairCore.ActionKind.TRANSFER_ORDER), abi.encode(orderId, address(this), bytes(""))
        );
        bytes memory sig = _signDelegation(pairViews.hashDelegation(delegateOwner, delegation));
        pair.executeFor(delegateOwner, delegation, sig);
        orderLists.sync(pairViews, delegateOwner, orderId);
        delegatedOrderTransfers++;
        _snap();
    }

    function fillWall(uint256 bucketSeed, uint256 amountSeed) external {
        if (buckets.length == 0) return;
        BucketKey memory key = buckets[bound(bucketSeed, 0, buckets.length - 1)];
        uint128 amountIn =
            uint128(bound(amountSeed, _smallestTrade(!key.inputIsToken0), _largestFill(!key.inputIsToken0)));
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

    function openLoan(bool isToken0, uint256 amountSeed, uint256 tickSeed) external {
        (bool inDomain, int24 liqTick) = loanTick(isToken0, tickSeed);
        if (!inDomain) return;
        uint128 amountOut;
        try pairViews.getAvailableBorrow(liqTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            uint256 cap = FixedPointMathLib.min(onTick, FixedPointMathLib.min(inRange, _largestLoan(isToken0)));
            if (cap < _smallestTrade(isToken0)) return;
            amountOut = uint128(bound(amountSeed, _smallestTrade(isToken0), cap));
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
            _recordLoanTick(
                LoanTickKey({ isToken0: isToken0, tick: liqTick, version: pairViews.getTickVersion(liqTick, isToken0) })
            );
            loansOpened++;
            // half the book is born LENT, as it was when `borrow` carried the flag — except the opt-in is now a
            // second, owner-only call ({IUniPoolPairCore.lendCollateral}) that can refuse on a full budget or a
            // parked liquidation. Its own try/catch: a refusal leaves a live NON-LENT loan, never a failed run.
            // `toggleCollateralLend` still walks the book afterwards; this is what makes a MIXED book the norm
            // rather than something the fuzzer has to assemble one toggle at a time.
            if (amountSeed % 2 == 0) {
                try pair.lendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory lbBatch2) {
                    LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
                    loansLentAtBirth++;
                } catch (bytes memory err) {
                    _acceptTypedRevert(err);
                }
            }
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function openLoanBatch(bool isToken0, uint256 amountSeed, uint256 tickSeed, uint8 countSeed) external {
        (bool ok, LoanParams[] memory loans) = _batchLoans(isToken0, amountSeed, tickSeed, bound(countSeed, 1, 4));
        if (!ok) return;
        (isToken0 ? token1 : token0).mint(address(this), 1e30);
        try pair.borrow(
            BorrowMultipleParams({
                isToken0: isToken0, loanParams: loans, owner: address(this), to: address(this), callbackData: ""
            })
        ) returns (
            LoanId[] memory ids, uint128, bytes memory lbBatch3
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch3);
            for (uint256 i; i < loans.length; ++i) {
                loanLists.add(address(this), ids[i]);
                _recordLoanTick(
                    LoanTickKey({
                        isToken0: isToken0,
                        tick: loans[i].liquidationTick,
                        version: pairViews.getTickVersion(loans[i].liquidationTick, isToken0)
                    })
                );
            }
            loansOpened += loans.length;
            loanBatchesOpened++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function repayLoan(uint256 loanSeed, uint256 amountSeed) external {
        (bool ok, LoanId loanId, LoanInfo memory loan) = _pickActiveLoanOf(address(this), loanSeed);
        if (!ok) return;
        uint128 amount = uint128(bound(amountSeed, 1, loan.amount));
        uint256 multiplierNow = loan.isToken0
            ? pairViews.previewInterestMultiplier0(vm.getBlockTimestamp())
            : pairViews.previewInterestMultiplier1(vm.getBlockTimestamp());
        uint256 slice = uint256(loan.scaledDebt).fullMulDiv(amount, loan.amount);
        (loan.isToken0 ? token0 : token1).mint(address(this), Repay._calcAmountToRepay(slice, multiplierNow) + 2);
        RepayParams memory lbRepay4 = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp()),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay4, LoanBook.batchOf(address(pair), lbRepay4.loanId)) returns (
            bool, uint256, bytes memory lbBatch4
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
            loanLists.sync(pairViews, address(this), loanId);
            loanRepays++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function toggleCollateralLend(uint256 loanSeed) external {
        (bool ok, LoanId loanId, LoanInfo memory loan) = _pickActiveLoanOf(address(this), loanSeed);
        if (!ok) return;
        if (loan.isLent) {
            try pair.unlendCollateral(loanId, LoanBook.batchOf(address(pair), loanId)) returns (bytes memory lbBatch5) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch5);
                collateralToggles++;
            } catch (bytes memory err) {
                _acceptTypedRevert(err);
            }
        } else {
            try pair.lendCollateral(loanId, LoanBook.batchOf(address(pair), loanId)) returns (bytes memory lbBatch6) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch6);
                collateralToggles++;
            } catch (bytes memory err) {
                _acceptTypedRevert(err);
            }
        }
        _snap();
    }

    function moveLoan(uint256 loanSeed, int256 deltaSeed) external {
        (bool ok, LoanId loanId, LoanInfo memory loan) = _pickActiveLoanOf(address(this), loanSeed);
        if (!ok) return;
        (bool inDomain, MoveLoanTickParams memory params) = _moveParams(loanId, loan.tick, deltaSeed);
        if (!inDomain) return;
        (loan.isToken0 ? token1 : token0).mint(address(this), 1e30);
        try this.moveLoanAsOwner(loanId, loan.isLent, params) {
            _recordLoanTick(
                LoanTickKey({
                    isToken0: loan.isToken0,
                    tick: params.tick,
                    version: pairViews.getTickVersion(params.tick, loan.isToken0)
                })
            );
            loanMoves++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function moveLoanAsOwner(LoanId loanId, bool isLent, MoveLoanTickParams memory params) external {
        require(msg.sender == address(this));
        if (!isLent) {
            pair.moveLoanTick(params);
            return;
        }
        Action[] memory actions = new Action[](3);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(loanId) });
        actions[1] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(params) });
        actions[2] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(loanId) });
        pair.executeFor(
            address(this),
            Delegation({
                actions: actions,
                executor: address(0),
                nonce: 0,
                deadline: uint40(vm.getBlockTimestamp()),
                reusable: false
            }),
            ""
        );
        lentLoanMoves++;
    }

    function moveLoanDelegated(uint256 loanSeed, int256 deltaSeed) external {
        (bool ok, LoanId loanId, LoanInfo memory loan) = _pickActiveLoanOf(delegateOwner, loanSeed);
        if (!ok) return;
        (bool inDomain, MoveLoanTickParams memory params) = _moveParams(loanId, loan.tick, deltaSeed);
        if (!inDomain) return;
        (loan.isToken0 ? token1 : token0).mint(address(this), 1e30);
        Delegation memory delegation =
            _delegation(uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), abi.encode(params));
        bytes memory sig = _signDelegation(pairViews.hashDelegation(delegateOwner, delegation));
        try pair.executeFor(delegateOwner, delegation, sig, LoanBook.batchesFor(address(pair), delegation)) returns (
            bytes[] memory lbBatches7
        ) {
            LoanBook.keepAll(address(pair), lbBatches7);
            _recordLoanTick(
                LoanTickKey({
                    isToken0: loan.isToken0,
                    tick: params.tick,
                    version: pairViews.getTickVersion(params.tick, loan.isToken0)
                })
            );
            delegatedMoves++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function transferLoanToDelegate(uint256 loanSeed) external {
        (bool ok, LoanId loanId,) = _pickActiveLoanOf(address(this), loanSeed);
        if (!ok) return;
        try pair.transferLoan(loanId, delegateOwner, LoanBook.batchOf(address(pair), loanId)) returns (
            bytes memory lbBatch8, bytes memory lbMoved8
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch8);
            LoanBook.keep(LoanBook.BOOK, address(pair), lbMoved8);
            loanLists.sync(pairViews, address(this), loanId);
            loanTransfers++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function transferLoanDelegated(uint256 loanSeed) external {
        (bool ok, LoanId loanId,) = _pickActiveLoanOf(delegateOwner, loanSeed);
        if (!ok) return;
        Delegation memory delegation =
            _delegation(uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), abi.encode(loanId, address(this)));
        bytes memory sig = _signDelegation(pairViews.hashDelegation(delegateOwner, delegation));
        try pair.executeFor(delegateOwner, delegation, sig, LoanBook.batchesFor(address(pair), delegation)) returns (
            bytes[] memory lbBatches9
        ) {
            LoanBook.keepAll(address(pair), lbBatches9);
            loanLists.sync(pairViews, delegateOwner, loanId);
            delegatedTransfers++;
            assertTrue(
                pairViews.getNonceBitmap(delegateOwner, delegation.nonce >> 8) & (1 << (delegation.nonce & 0xff)) != 0,
                "signed transfer did not consume the nonce"
            );
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function repayLoanDelegated(uint256 loanSeed, uint256 amountSeed) external {
        (bool ok, LoanId loanId, LoanInfo memory loan) = _pickActiveLoanOf(delegateOwner, loanSeed);
        if (!ok) return;
        uint128 amount = uint128(bound(amountSeed, 1, loan.amount));
        uint256 multiplierNow = loan.isToken0
            ? pairViews.previewInterestMultiplier0(vm.getBlockTimestamp())
            : pairViews.previewInterestMultiplier1(vm.getBlockTimestamp());
        uint256 slice = uint256(loan.scaledDebt).fullMulDiv(amount, loan.amount);
        (loan.isToken0 ? token0 : token1).mint(address(this), Repay._calcAmountToRepay(slice, multiplierNow) + 2);
        Delegation memory delegation = _delegation(
            uint8(IUniPoolPairCore.ActionKind.REPAY),
            abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp()),
                    requireCash: false,
                    callbackData: ""
                })
            )
        );
        try pair.executeFor(
            delegateOwner,
            delegation,
            _signDelegation(pairViews.hashDelegation(delegateOwner, delegation)),
            LoanBook.batchesFor(address(pair), delegation)
        ) returns (
            bytes[] memory lbBatches10
        ) {
            LoanBook.keepAll(address(pair), lbBatches10);
            loanLists.sync(pairViews, delegateOwner, loanId);
            delegatedRepays++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function supplyLend(bool isToken0, uint256 amountSeed) external {
        uint128 amount = uint128(bound(amountSeed, _smallestSupply(isToken0), _largestOffer(isToken0)));
        (isToken0 ? token0 : token1).mint(address(this), amount);
        try pair.lendAssets(isToken0, amount, address(0)) { }
        catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function supplyUnlend(bool isToken0, uint256 shareSeed) external {
        (, uint128 held,) = pairViews.getSupplyPosition(address(this), isToken0);
        if (held == 0) return;
        try pair.unlendShares(isToken0, uint128(bound(shareSeed, 1, held)), address(0)) { }
        catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function supplyUnlendAssets(bool isToken0, uint256 amountSeed) external {
        (uint128 raw,, uint256 value) = pairViews.getSupplyPosition(address(this), isToken0);
        if (raw == 0 || value == 0) return;
        try pair.unlendAssets(isToken0, uint128(bound(amountSeed, 1, value)), address(0)) { }
        catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function supplyLendShares(bool isToken0, uint256 shareSeed) external {
        uint128 shares = uint128(bound(shareSeed, _smallestSupply(isToken0), _largestOffer(isToken0)));
        Ledger memory led = isToken0 ? pair.ledger0() : pair.ledger1();
        (isToken0 ? token0 : token1).mint(address(this), (uint256(shares) * led.supplyIndex + RAY - 1) / RAY);
        try pair.lendShares(isToken0, shares, address(0)) { }
        catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    /// @notice Drives the spot just past the lowest live loan on `isToken0` ({SpotDriver}): {swapExactIn}'s third of a
    /// reserve carries the default curve past its loans and leaves a deeper curve short of them. A loan liquidates on
    /// the lesser of the spot and the band's lagging anchor, so a drive that had to move the spot lets a day pass for
    /// the band to follow it.
    function crashPastTheLowestLoan(bool isToken0) external {
        (int24 lowest,) = pair.loanPresence(isToken0);
        if (lowest == type(int24).max || loanDueAtSpot(pairViews, isToken0, lowest, 0)) return;
        _driveLoanTickPast(pairViews, IMintableToken(address(isToken0 ? token1 : token0)), isToken0, lowest, 16);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pairViews.updateState();
        _snap();
    }

    function liquidateSome(uint256 iterSeed) external {
        pairViews.liquidate(bound(iterSeed, 1, 25));
        _snap();
    }

    function mintLiquidity(uint256 amountSeed) external {
        (uint256 basis0, uint256 basis1) = pairViews.previewMintBasis();
        if (basis0 == 0 || basis1 == 0) return;
        uint128 amount0 = uint128(bound(amountSeed, SMALLEST_MINT0, basis0 / 5 + SMALLEST_MINT0));
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        if (amount1 == 0) return;
        token0.mint(address(this), amount0);
        token1.mint(address(this), amount1);
        try pair.mint(amount0, amount1, address(this), "") {
            lpMints++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function burnLiquidity(uint256 lpSeed) external {
        uint256 balance = lpOf(address(pair)).balanceOf(address(this));
        if (balance == 0) return;
        try pair.burn(bound(lpSeed, 1, balance), address(this)) {
            lpBurns++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function burnLiquidityDelegated(uint256 lpSeed) external {
        uint256 held = lpOf(address(pair)).balanceOf(delegateOwner);
        if (held == 0) {
            uint256 balance = lpOf(address(pair)).balanceOf(address(this));
            if (balance == 0) return;
            held = bound(lpSeed, 1, balance);
            lpOf(address(pair)).transfer(delegateOwner, held);
        }
        Delegation memory delegation =
            _delegation(uint8(IUniPoolPairCore.ActionKind.BURN), abi.encode(bound(lpSeed, 1, held), address(this)));
        try pair.executeFor(
            delegateOwner,
            delegation,
            _signDelegation(pairViews.hashDelegation(delegateOwner, delegation)),
            LoanBook.batchesFor(address(pair), delegation)
        ) returns (
            bytes[] memory lbBatches11
        ) {
            LoanBook.keepAll(address(pair), lbBatches11);
            delegatedBurns++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function distributeFees(uint256) external {
        pairViews.distributeProtocolFees();
        _snap();
    }

    function placeLiquidityPosition(uint256 ownerSeed, uint256 tickSeed, uint256 amountSeed) external {
        (bool ok, int24 tick, uint128 amount0, uint128 amount1) = _liquidityDeposit(tickSeed, amountSeed);
        if (!ok) return;
        token0.mint(address(this), amount0);
        token1.mint(address(this), amount1);
        try pair.placeLiquidity(tick, amount0, amount1, 0, liquidityActor(ownerSeed)) {
            _recordLiquidityCell(tick);
            liquidityDeposits++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function closeLiquidityPosition(uint256 actorSeed, uint256 cellSeed, uint256 fractionSeed) external {
        (bool found, address actor, int24 tick,) = _pickLivePosition(actorSeed, cellSeed);
        if (!found) return;
        uint256 fraction = fractionSeed % 3 == 0 ? WAD : bound(fractionSeed, 1, WAD);
        vm.prank(actor);
        try pair.closeLiquidity(tick, fraction, address(0)) {
            liquidityCloses++;
        } catch (bytes memory err) {
            _acceptTypedRevert(err);
        }
        _snap();
    }

    function transferLiquidityPosition(uint256 fromSeed, uint256 toSeed, uint256 cellSeed, uint256 amountSeed)
        external
    {
        if (amountSeed % 8 == 7) {
            _refuseLiquidityTransfer(fromSeed, toSeed, cellSeed, amountSeed >> 3);
            _snap();
            return;
        }
        (bool found, address from, int24 tick, uint256 live) = _pickLivePosition(fromSeed, cellSeed);
        if (!found) return;
        address to = _otherLiquidityActor(from, toSeed);
        uint128 shares = uint128(amountSeed % 4 == 0 ? live : bound(amountSeed, 1, live));
        uint256 toBefore = liveLiquidityShares(to, tick);
        bytes32 untouched = _untouchedByALiquidityTransfer(_thirdLiquidityActor(from, to), tick);
        if (from == delegateOwner && (amountSeed >> 8) % 2 == 0) {
            Delegation memory delegation = _delegation(
                uint8(IUniPoolPairCore.ActionKind.TRANSFER_LIQUIDITY), abi.encode(tick, shares, to, bytes(""))
            );
            pair.executeFor(
                delegateOwner, delegation, _signDelegation(pairViews.hashDelegation(delegateOwner, delegation))
            );
            delegatedLiquidityTransfers++;
        } else {
            vm.prank(from);
            pair.transferLiquidity(tick, shares, to, "");
        }
        liquidityTransfers++;
        assertEq(liveLiquidityShares(from, tick), live - shares, "a liquidity transfer debited other than its shares");
        assertEq(
            liveLiquidityShares(to, tick), toBefore + shares, "a liquidity transfer credited other than its shares"
        );
        assertEq(
            _untouchedByALiquidityTransfer(_thirdLiquidityActor(from, to), tick),
            untouched,
            "a liquidity transfer touched the cell, a pot, a ledger, the custody or a third holder"
        );
        _snap();
    }

    /* ─────────────────────────────── ghost views
    ─────────────────────────────── */

    function bucketCount() external view returns (uint256 count_) {
        count_ = buckets.length;
    }

    function bucketAt(uint256 index) external view returns (BucketKey memory key_) {
        key_ = buckets[index];
    }

    function loansOf(address owner) external view returns (LoanId[] memory ids_) {
        ids_ = loanLists.ids[owner];
    }

    function loanTickCount() external view returns (uint256 count_) {
        count_ = loanTicks.length;
    }

    function loanTickAt(uint256 index) external view returns (LoanTickKey memory key_) {
        key_ = loanTicks[index];
    }

    function ordersOf(address owner) external view returns (uint256[] memory ids_) {
        ids_ = orderLists.ids[owner];
    }

    function liquidityCellCount() external view returns (uint256 count_) {
        count_ = liquidityCells.length;
    }

    function liquidityCellAt(uint256 index) external view returns (int24 tick_) {
        tick_ = liquidityCells[index];
    }

    function liquidityActor(uint256 seed) public view returns (address actor_) {
        uint256 index = seed % 3;
        actor_ = index == 0 ? address(this) : index == 1 ? delegateOwner : LIQUIDITY_PEER;
    }

    function liveLiquidityShares(address owner, int24 tick) public view returns (uint256 shares_) {
        LiquidityPosition memory position = pairViews.getLiquidityPosition(owner, tick);
        if (position.generation == pairViews.getFlipCell(tick).generation) shares_ = position.shares;
    }

    function loanTick(bool isToken0, uint256 tickSeed) public view returns (bool inDomain_, int24 tick_) {
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        if (r0 == 0 || r1 == 0) return (false, 0);
        uint256 price = _valuePrice(isToken0, r0, r1);
        if (price < TickMath._minPrice(grid) * 2) return (false, 0);
        uint256 multiplier = isToken0 ? pairViews.getInterestMultiplier0() : pairViews.getInterestMultiplier1();
        int24 currentTick =
            pairViews.calcTickAtPrice(price, multiplier, pairViews.previewYieldAccumulator(isToken0), true);
        int256 base = int256(currentTick) + int256(pairViews.getTickBuffer());
        int256 tickWide = base
            + offsetWithinReach(pairViews, isToken0, int24(base), int256(bound(tickSeed, 1, 80)), SMALLEST_REACH_ROOM);
        if (tickWide <= TickMath._minTick(grid) || tickWide >= TickMath._maxTick(grid) - 1) return (false, 0);
        (inDomain_, tick_) = (true, int24(tickWide));
    }

    /* ─────────────────────────────── internals
    ─────────────────────────────── */

    function _smallestTrade(bool isToken0) internal view returns (uint256 amount_) {
        amount_ = isToken0 ? SMALLEST_TRADE0 : SMALLEST_TRADE1;
    }

    function _smallestSupply(bool isToken0) internal view returns (uint256 amount_) {
        amount_ = isToken0 ? SMALLEST_SUPPLY0 : SMALLEST_SUPPLY1;
    }

    function _largestOffer(bool isToken0) internal view returns (uint256 amount_) {
        amount_ = isToken0 ? LARGEST_OFFER0 : LARGEST_OFFER1;
    }

    function _largestFill(bool isToken0) internal view returns (uint256 amount_) {
        amount_ = isToken0 ? LARGEST_FILL0 : LARGEST_FILL1;
    }

    function _largestLoan(bool isToken0) internal view returns (uint256 amount_) {
        amount_ = isToken0 ? LARGEST_LOAN0 : LARGEST_LOAN1;
    }

    function _inTokenUnits(uint256 amount18, uint256 precision) internal pure returns (uint256 amount_) {
        amount_ = FixedPointMathLib.max(amount18 / precision, 1);
    }

    function _valuePrice(bool isToken0, uint256 r0, uint256 r1) internal view returns (uint256 price_) {
        (uint256 value0, uint256 value1) = (r0 * PRECISION0, r1 * PRECISION1);
        price_ = isToken0 ? (value1 * WAD) / value0 : (value0 * WAD) / value1;
    }

    function _withinLentCapacity(int24 tick, bool inputIsToken0, uint128 amount)
        internal
        view
        returns (uint128 amount_)
    {
        amount_ = amount;
        try pairViews.getAvailableLentOrder(tick, inputIsToken0) returns (uint256 onTick, uint256 inRange) {
            amount_ = uint128(FixedPointMathLib.min(amount, FixedPointMathLib.min(onTick, inRange)));
        } catch { }
    }

    function _bookBatch(OrderPlacement[] memory orders, uint256 firstId) internal {
        for (uint256 i; i < orders.length; i++) {
            orderLists.add(address(this), firstId + i);
            bool lent = orders[i].isLent;
            bool isToken0 = orders[i].inputIsToken0;
            int24 tick = orders[i].tick;
            uint232 version =
                lent ? pairViews.getExecTickVersion(tick, isToken0) : pairViews.getExecTickVersionDead(tick, isToken0);
            _recordBucket(BucketKey({ inputIsToken0: isToken0, isLent: lent, tick: tick, version: version }));
        }
    }

    function _recordBucket(BucketKey memory key) internal {
        bytes32 id = keccak256(abi.encode(key.inputIsToken0, key.isLent, key.tick, key.version));
        if (bucketSeen[id]) return;
        bucketSeen[id] = true;
        buckets.push(key);
    }

    function _liquidityDeposit(uint256 tickSeed, uint256 amountSeed)
        internal
        view
        returns (bool ok_, int24 tick_, uint128 amount0_, uint128 amount1_)
    {
        (bool priced, int24 spotTick) = _trySpotTick();
        if (!priced) return (false, 0, 0, 0);
        int256 tickWide = int256(spotTick) + int256(bound(tickSeed, 0, 6)) - 3;
        if (tickWide <= TickMath._minTick(grid) || tickWide >= TickMath._maxTick(grid)) return (false, 0, 0, 0);
        tick_ = int24(tickWide);
        (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
        amount0_ = uint128(bound(amountSeed, min0, LARGEST_OFFER0));
        amount1_ = uint128(bound(uint256(keccak256(abi.encode(amountSeed))), min1, LARGEST_OFFER1));
        if (pairViews.getFlipCell(tick_).totalShares == 0 || amountSeed % 3 == 0) {
            if (tick_ <= spotTick) amount1_ = 0;
            else amount0_ = 0;
        }
        ok_ = true;
    }

    function _recordLiquidityCell(int24 tick) internal {
        if (!liquidityCellSeen[tick]) {
            liquidityCellSeen[tick] = true;
            liquidityCells.push(tick);
        }
        _recordBucket(
            BucketKey({
                inputIsToken0: true, isLent: false, tick: tick, version: pairViews.getExecTickVersionDead(tick, true)
            })
        );
        _recordBucket(
            BucketKey({
                inputIsToken0: false, isLent: false, tick: tick, version: pairViews.getExecTickVersionDead(tick, false)
            })
        );
    }

    function _refuseLiquidityTransfer(uint256 fromSeed, uint256 toSeed, uint256 cellSeed, uint256 modeSeed) internal {
        uint256 mode = modeSeed % 5;
        address from = liquidityActor(fromSeed);
        int24 tick;
        uint256 live;
        if (mode == 4) {
            tick = _cellWithoutLiveShares(from, cellSeed);
        } else {
            bool found;
            (found, from, tick, live) = _pickLivePosition(fromSeed, cellSeed);
            if (!found) return;
        }
        address to = mode == 2 ? from : mode == 3 ? address(0) : _otherLiquidityActor(from, toSeed);
        uint256 shares = mode == 0 ? 0 : mode == 1 ? live + 1 : 1;
        bytes4 expected = mode < 2
            ? IUniPoolPairCore.UniPoolPairInvalidAmount.selector
            : mode < 4
                ? IUniPoolPairCore.UniPoolPairInvalidTo.selector
                : IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector;
        LiquidityPosition memory position = pairViews.getLiquidityPosition(from, tick);
        bool stale = mode == 4 && position.shares != 0;
        bytes4 refusal;
        vm.prank(from);
        try pair.transferLiquidity(tick, uint128(shares), to, "") { }
        catch (bytes memory err) {
            refusal = bytes4(err);
        }
        assertEq(refusal, expected, "a faulty liquidity transfer was not refused with its error");
        liquidityTransfersRefused++;
        if (stale) staleLiquidityTransfersRefused++;
    }

    function _pickLivePosition(uint256 actorSeed, uint256 cellSeed)
        internal
        view
        returns (bool found_, address actor_, int24 tick_, uint256 live_)
    {
        uint256 count = liquidityCells.length;
        for (uint256 i; i < 3 * count; ++i) {
            address actor = liquidityActor(actorSeed % 3 + i / count);
            int24 tick = liquidityCells[(cellSeed % count + i) % count];
            uint256 live = liveLiquidityShares(actor, tick);
            if (live != 0) return (true, actor, tick, live);
        }
    }

    function _cellWithoutLiveShares(address owner, uint256 cellSeed) internal view returns (int24 tick_) {
        uint256 count = liquidityCells.length;
        tick_ = TickMath._minTick(grid);
        for (uint256 i; i < count; ++i) {
            int24 tick = liquidityCells[(cellSeed % count + i) % count];
            if (liveLiquidityShares(owner, tick) != 0) continue;
            tick_ = tick;
            if (pairViews.getLiquidityPosition(owner, tick).shares != 0) return tick_;
        }
    }

    function _otherLiquidityActor(address actor, uint256 seed) internal view returns (address other_) {
        uint256 index = actor == address(this) ? 0 : actor == delegateOwner ? 1 : 2;
        other_ = liquidityActor(index + 1 + seed % 2);
    }

    function _thirdLiquidityActor(address from, address to) internal view returns (address third_) {
        for (uint256 i; i < 3; ++i) {
            third_ = liquidityActor(i);
            if (third_ != from && third_ != to) return third_;
        }
    }

    function _untouchedByALiquidityTransfer(address third, int24 tick) internal view returns (bytes32 state_) {
        (uint256 third0, uint256 third1) = pairViews.previewLiquidityClose(third, tick, WAD);
        state_ = keccak256(
            abi.encode(
                pairViews.getFlipCell(tick),
                pairViews.getExecBucketDead(tick, true),
                pairViews.getExecBucketDead(tick, false),
                pair.ledger0(),
                pair.ledger1(),
                token0.balanceOf(address(pair)),
                token1.balanceOf(address(pair)),
                third0,
                third1
            )
        );
    }

    function _batchLoans(bool isToken0, uint256 amountSeed, uint256 tickSeed, uint256 count)
        internal
        view
        returns (bool ok_, LoanParams[] memory loans_)
    {
        (bool priced, int256 base) = _batchBaseTick(isToken0);
        if (!priced) return (false, loans_);
        loans_ = new LoanParams[](count);
        for (uint256 i; i < count; ++i) {
            int256 tickWide = base
                + offsetWithinReach(
                    pairViews, isToken0, int24(base), int256(1 + (tickSeed % 80 + i * 7) % 80), SMALLEST_REACH_ROOM
                );
            if (tickWide <= TickMath._minTick(grid) || tickWide >= TickMath._maxTick(grid) - 1) return (false, loans_);
            bool sized;
            (sized, loans_[i]) = _batchRung(isToken0, int24(tickWide), amountSeed >> i, count);
            if (!sized) return (false, loans_);
        }
        ok_ = true;
    }

    function _batchBaseTick(bool isToken0) internal view returns (bool ok_, int256 base_) {
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        if (r0 == 0 || r1 == 0) return (false, 0);
        uint256 price = _valuePrice(isToken0, r0, r1);
        if (price < TickMath._minPrice(grid) * 2) return (false, 0);
        base_ = int256(
            pairViews.calcTickAtPrice(
                price,
                isToken0 ? pairViews.getInterestMultiplier0() : pairViews.getInterestMultiplier1(),
                pairViews.previewYieldAccumulator(isToken0),
                true
            )
        ) + int256(pairViews.getTickBuffer());
        ok_ = true;
    }

    function _batchRung(bool isToken0, int24 liqTick, uint256 amountSeed, uint256 count)
        internal
        view
        returns (bool ok_, LoanParams memory rung_)
    {
        try pairViews.getAvailableBorrow(liqTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            uint256 cap = FixedPointMathLib.min(onTick, FixedPointMathLib.min(inRange, _largestLoan(isToken0))) / count;
            if (cap < _smallestTrade(isToken0)) return (false, rung_);
            rung_ = LoanParams({
                amountOut: uint128(_smallestTrade(isToken0) + amountSeed % (cap - _smallestTrade(isToken0) + 1)),
                liquidationTick: liqTick,
                maxCollateralIn: type(uint128).max
            });
            ok_ = true;
        } catch { }
    }

    function _recordLoanTick(LoanTickKey memory key) internal {
        bytes32 id = keccak256(abi.encode(key.isToken0, key.tick, key.version));
        if (loanTickSeen[id]) return;
        loanTickSeen[id] = true;
        loanTicks.push(key);
    }

    function _moveParams(LoanId loanId, int24 tick, int256 deltaSeed)
        internal
        view
        returns (bool inDomain_, MoveLoanTickParams memory params_)
    {
        int256 delta = bound(deltaSeed, -50, 50);
        if (delta == 0) delta = 1;
        // a concentrated curve lends only near the spot: a move past its reach, or into the buffer, comes back toward
        // the loan's tick, halving, until the destination holds the loan. Where the default pair lends, it stays.
        LoanInfo memory loan = pairViews.getLoan(loanId);
        while (
            (delta > 1 || delta < -1) && borrowRoom(pairViews, int24(int256(tick) + delta), loan.isToken0) < loan.amount
        ) {
            delta /= 2;
        }
        int256 dest = int256(tick) + delta;
        inDomain_ = dest >= TickMath._minTick(grid) && dest < TickMath._maxTick(grid);
        params_ = MoveLoanTickParams({
            loanId: loanId,
            tick: inDomain_ ? int24(dest) : tick,
            maxCollateralIn: type(uint128).max,
            to: address(0),
            callbackData: ""
        });
    }

    function _pickActiveLoanOf(address owner, uint256 seed)
        internal
        view
        returns (bool ok_, LoanId loanId_, LoanInfo memory loan_)
    {
        uint256 count = loanLists.count(owner);
        if (count == 0) return (false, LoanId.wrap(0), loan_);
        uint256 start = bound(seed, 0, count - 1);
        for (uint256 i; i < count; ++i) {
            LoanId loanId = loanLists.at(owner, (start + i) % count);
            LoanInfo memory loan = pairViews.getLoan(loanId);
            if (loan.amount > 0 && pairViews.getIsLoanActive(loanId)) {
                return (true, loanId, loan);
            }
        }
        return (false, LoanId.wrap(0), loan_);
    }

    uint256 internal intentNonce;

    function _delegation(uint8 kind, bytes memory data) internal returns (Delegation memory delegation_) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: kind, data: data });
        delegation_ = Delegation({
            actions: actions,
            executor: address(this),
            nonce: intentNonce++,
            deadline: uint40(vm.getBlockTimestamp()),
            reusable: false
        });
    }

    function _signDelegation(bytes32 digest) internal pure returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(DELEGATE_PK, digest);
        sig_ = abi.encodePacked(r, s, v);
    }

    function _trySpotTick() internal view returns (bool ok_, int24 spotTick_) {
        try pair.spotWad() returns (uint256 spot) {
            if (spot < TickMath._minPrice(grid) * 2 || spot > TickMath.MAX_PRICE / 2) return (false, 0);
            return (true, TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, grid));
        } catch {
            return (false, 0);
        }
    }

    // designed reverts (block-and-retry gates, budget exhaustion, slippage/dust guards) are swallowed; a Panic is
    // an arithmetic brick and is always rethrown
    function _acceptTypedRevert(bytes memory err) internal virtual {
        if (err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }

    // per-action index monotonicity: L is up-only; M only ever decreases via the totalBorrowed == 0 reset to RAY
    function _snap() internal virtual {
        (Ledger memory l0, Ledger memory l1) = _judgeLedgers();
        fillClaimsHighWater =
            FixedPointMathLib.max(fillClaimsHighWater, FixedPointMathLib.max(l0.fillClaimsOwed, l1.fillClaimsOwed));
        frontedHighWater =
            FixedPointMathLib.max(frontedHighWater, FixedPointMathLib.max(l0.frontedYield, l1.frontedYield));
    }

    function _judgeLedgers() internal returns (Ledger memory l0, Ledger memory l1) {
        l0 = pair.ledger0();
        l1 = pair.ledger1();
        assertGe(l0.supplyIndex, lastSupplyIndex0, "supply index L0 decreased");
        assertGe(l1.supplyIndex, lastSupplyIndex1, "supply index L1 decreased");
        if (l0.interestMultiplier < lastMultiplier0) {
            assertEq(l0.interestMultiplier, RAY, "M0 decreased to a non-RAY value (not the reset)");
            assertTrue(
                lastTotalBorrowed0 == 0 || l0.totalBorrowed == 0,
                "M0 reset on a side whose debt was nonzero before and after the action"
            );
        }
        if (l1.interestMultiplier < lastMultiplier1) {
            assertEq(l1.interestMultiplier, RAY, "M1 decreased to a non-RAY value (not the reset)");
            assertTrue(
                lastTotalBorrowed1 == 0 || l1.totalBorrowed == 0,
                "M1 reset on a side whose debt was nonzero before and after the action"
            );
        }
        _assertAccrualClockAndResets(l0, l1);
        lastSupplyIndex0 = l0.supplyIndex;
        lastSupplyIndex1 = l1.supplyIndex;
        lastMultiplier0 = l0.interestMultiplier;
        lastMultiplier1 = l1.interestMultiplier;
        lastTotalBorrowed0 = l0.totalBorrowed;
        lastTotalBorrowed1 = l1.totalBorrowed;
    }

    function _assertAccrualClockAndResets(Ledger memory l0, Ledger memory l1) internal {
        uint256 updatedAt = pairViews.getLastUpdateTimestamp();
        assertGe(updatedAt, lastUpdateTimestamp, "lastUpdateTimestamp moved backwards");
        assertLe(updatedAt, vm.getBlockTimestamp(), "lastUpdateTimestamp is ahead of the block");
        lastUpdateTimestamp = updatedAt;
        _assertNextAccrualResetsIffDebtFree(true, l0);
        _assertNextAccrualResetsIffDebtFree(false, l1);
    }

    function _assertNextAccrualResetsIffDebtFree(bool isToken0, Ledger memory l) internal view {
        bool debtFree = l.totalBorrowed == 0;
        uint256 at = debtFree ? vm.getBlockTimestamp() : vm.getBlockTimestamp() + 1 days;
        uint256 next = isToken0 ? pairViews.previewInterestMultiplier0(at) : pairViews.previewInterestMultiplier1(at);
        if (debtFree) {
            assertEq(next, RAY, isToken0 ? "a debt-free M0 is not reset to RAY" : "a debt-free M1 is not reset to RAY");
        } else {
            assertGe(
                next,
                l.interestMultiplier,
                isToken0 ? "M0 with live debt drops on its next accrual" : "M1 with live debt drops on its next accrual"
            );
        }
    }
}

abstract contract UniPoolPairStatefulInvariantsBase is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    UniPoolPairInvariantHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = _newHandler();
        uint256 lpSeed = lpOf(address(pair)).balanceOf(lp) / 2;
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(address(handler), lpSeed);
        vm.stopPrank();

        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: _handlerSelectors() }));
    }

    function _newHandler() internal virtual returns (UniPoolPairInvariantHandler handler_) {
        handler_ = new UniPoolPairInvariantHandler(pair, token0, token1);
    }

    function _handlerSelectors() internal view virtual returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](37);
        selectors_[0] = UniPoolPairInvariantHandler.warpAndAccrue.selector;
        selectors_[1] = UniPoolPairInvariantHandler.swapExactIn.selector;
        selectors_[2] = UniPoolPairInvariantHandler.placeLimitOrder.selector;
        selectors_[3] = UniPoolPairInvariantHandler.cancelLimitOrder.selector;
        selectors_[4] = UniPoolPairInvariantHandler.collectLimitOrder.selector;
        selectors_[5] = UniPoolPairInvariantHandler.fillWall.selector;
        selectors_[6] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors_[7] = UniPoolPairInvariantHandler.repayLoan.selector;
        selectors_[8] = UniPoolPairInvariantHandler.toggleCollateralLend.selector;
        selectors_[9] = UniPoolPairInvariantHandler.supplyLend.selector;
        selectors_[10] = UniPoolPairInvariantHandler.supplyUnlend.selector;
        selectors_[11] = UniPoolPairInvariantHandler.liquidateSome.selector;
        selectors_[12] = UniPoolPairInvariantHandler.mintLiquidity.selector;
        selectors_[13] = UniPoolPairInvariantHandler.burnLiquidity.selector;
        selectors_[14] = UniPoolPairInvariantHandler.distributeFees.selector;
        selectors_[15] = UniPoolPairInvariantHandler.transferLoanToDelegate.selector;
        selectors_[16] = UniPoolPairInvariantHandler.transferLoanDelegated.selector;
        selectors_[17] = UniPoolPairInvariantHandler.repayLoanDelegated.selector;
        selectors_[18] = UniPoolPairInvariantHandler.supplyLendShares.selector;
        selectors_[19] = UniPoolPairInvariantHandler.supplyUnlendAssets.selector;
        selectors_[20] = UniPoolPairInvariantHandler.supplyUnlendAssets.selector;
        selectors_[21] = UniPoolPairInvariantHandler.openLoanBatch.selector;
        selectors_[22] = UniPoolPairInvariantHandler.burnLiquidityDelegated.selector;
        selectors_[23] = UniPoolPairInvariantHandler.placeLimitOrderBatch.selector;
        selectors_[24] = UniPoolPairInvariantHandler.exitLimitOrderBatch.selector;
        selectors_[25] = UniPoolPairInvariantHandler.moveLoan.selector;
        selectors_[26] = UniPoolPairInvariantHandler.moveLoanDelegated.selector;
        selectors_[27] = UniPoolPairInvariantHandler.placeLiquidityPosition.selector;
        selectors_[28] = UniPoolPairInvariantHandler.placeLiquidityPosition.selector;
        selectors_[29] = UniPoolPairInvariantHandler.placeLiquidityPosition.selector;
        selectors_[30] = UniPoolPairInvariantHandler.closeLiquidityPosition.selector;
        selectors_[31] = UniPoolPairInvariantHandler.transferLiquidityPosition.selector;
        selectors_[32] = UniPoolPairInvariantHandler.transferLiquidityPosition.selector;
        selectors_[33] = UniPoolPairInvariantHandler.transferLiquidityPosition.selector;
        selectors_[34] = UniPoolPairInvariantHandler.transferOrderToDelegate.selector;
        selectors_[35] = UniPoolPairInvariantHandler.transferOrderDelegated.selector;
        selectors_[36] = UniPoolPairInvariantHandler.crashPastTheLowestLoan.selector;
    }

    function _assertEveryStatefulIdentity() internal view {
        _assertBackingIdentityCoversAllClaims();
        _assertSolvencyWedgeHolds();
        _assertNoReserveAboveDustWithoutShares();
        _assertFillPayoutBaseCoversFillClaims();
        _assertFillClaimsMatchBucketOutputOwed();
        _assertScaledBorrowMatchesTickSlices();
        _assertLoanPresenceMatchesLowestTick();
        _assertAggregateDebtCoversTheBorrowedPrincipal();
        _assertUnrealizedCutWithinTheUnpaidInterest();
        _assertReserveSharesWithinTotalShares();
        _assertLentSubTotalsWithinClassBalances();
        _assertExecBucketRestingWithinOrderBalance();
        _assertLentBucketSharesWithinNonReserveSupply();
        _assertLoanListOwnershipCoherent();
        _assertHeldOrdersOwnershipCoherent();
        _assertLiquidityPositionsSumToTheCellSupply();
        _assertLpBalancesSumToTheSupply();
    }

    function _assertBackingIdentityCoversAllClaims() internal view virtual {
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
    }

    function _assertSolvencyWedgeHolds() internal view virtual {
        _assertWedgeBoth();
    }

    function _assertNoReserveAboveDustWithoutShares() internal view virtual {
        _assertNoReserveAboveDustWithoutShares(pair.ledger0());
        _assertNoReserveAboveDustWithoutShares(pair.ledger1());
    }

    function _assertNoReserveAboveDustWithoutShares(Ledger memory l) internal pure {
        if (l.reserveShares == 0) {
            assertLe(l.pricingReserve, l.reserveDust, "reserve above dust with no reserve shares");
        }
    }

    function _assertFillPayoutBaseCoversFillClaims() internal view virtual {
        assertGe(pair.fillPayoutBase(true), pair.ledger0().fillClaimsOwed, "fill base < fillClaimsOwed on token0");
        assertGe(pair.fillPayoutBase(false), pair.ledger1().fillClaimsOwed, "fill base < fillClaimsOwed on token1");
    }

    function _assertFillClaimsMatchBucketOutputOwed() internal view virtual {
        uint256 owedToken0;
        uint256 owedToken1;
        uint256 count = handler.bucketCount();
        for (uint256 i; i < count; ++i) {
            BucketKey memory key = handler.bucketAt(i);
            ExecBucket memory bucket = key.inputIsToken0
                ? (key.isLent
                        ? pair.getExecBucket0AtVersion(key.tick, key.version)
                        : pair.getExecBucketDead0AtVersion(key.tick, key.version))
                : (key.isLent
                        ? pair.getExecBucket1AtVersion(key.tick, key.version)
                        : pair.getExecBucketDead1AtVersion(key.tick, key.version));
            if (key.inputIsToken0) owedToken1 += bucket.outputOwed;
            else owedToken0 += bucket.outputOwed;
        }
        assertEq(pair.ledger0().fillClaimsOwed, owedToken0, "fillClaimsOwed != sum of bucket outputOwed on token0");
        assertEq(pair.ledger1().fillClaimsOwed, owedToken1, "fillClaimsOwed != sum of bucket outputOwed on token1");
    }

    function _assertScaledBorrowMatchesTickSlices() internal view virtual {
        uint256 slices0;
        uint256 slices1;
        uint256 count = handler.loanTickCount();
        for (uint256 i; i < count; ++i) {
            LoanTickKey memory key = handler.loanTickAt(i);
            if (_pairViews().getTickVersion(key.tick, key.isToken0) != key.version) continue;
            TickData memory data = key.isToken0
                ? _pairViews().getTickData0(key.tick, key.version)
                : _pairViews().getTickData1(key.tick, key.version);
            if (key.isToken0) slices0 += data.scaledDebt;
            else slices1 += data.scaledDebt;
        }
        assertEq(pair.ledger0().scaledBorrow, slices0, "scaledBorrow != sum of live tick scaledDebt on token0");
        assertEq(pair.ledger1().scaledBorrow, slices1, "scaledBorrow != sum of live tick scaledDebt on token1");
    }

    function _assertLoanPresenceMatchesLowestTick() internal view virtual {
        uint256 loans0;
        uint256 loans1;
        uint256 count = handler.loanTickCount();
        for (uint256 i; i < count; ++i) {
            LoanTickKey memory key = handler.loanTickAt(i);
            if (_pairViews().getTickVersion(key.tick, key.isToken0) != key.version) continue;
            TickData memory data = key.isToken0
                ? _pairViews().getTickData0(key.tick, key.version)
                : _pairViews().getTickData1(key.tick, key.version);
            if (key.isToken0) loans0 += data.loans;
            else loans1 += data.loans;
        }
        _assertLoanPresence(true, loans0, " on token0");
        _assertLoanPresence(false, loans1, " on token1");
    }

    function _assertAggregateDebtCoversTheBorrowedPrincipal() internal view virtual {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertGe(_aggregateDebt(l0), l0.totalBorrowed, "aggregate debt < totalBorrowed on token0");
        assertGe(_aggregateDebt(l1), l1.totalBorrowed, "aggregate debt < totalBorrowed on token1");
    }

    function _assertUnrealizedCutWithinTheUnpaidInterest() internal view virtual {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertLe(
            l0.unrealizedInterestCut,
            _aggregateDebt(l0).zeroFloorSub(l0.totalBorrowed),
            "unrealizedInterestCut > unpaid interest on token0"
        );
        assertLe(
            l1.unrealizedInterestCut,
            _aggregateDebt(l1).zeroFloorSub(l1.totalBorrowed),
            "unrealizedInterestCut > unpaid interest on token1"
        );
    }

    function _assertReserveSharesWithinTotalShares() internal view virtual {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertLe(l0.reserveShares, l0.totalSupplyShares, "reserveShares > totalSupplyShares on token0");
        assertLe(l1.reserveShares, l1.totalSupplyShares, "reserveShares > totalSupplyShares on token1");
    }

    /// @notice CLASS CONTAINMENT, zero slack: each escrow class's LENT sub-total stays within the class balance it is
    /// drawn from. The two fronting arms disagree on which total they read — {UniPoolPairAvailability._calcSideCap}
    /// haircuts the RAW `lentOrderTotal + lentCollatTotal + supplyBalance`, while
    /// {UniPoolPairClaim._physicalCollective} reserves the non-lent floors, so it credits the BALANCE-CLAMPED total.
    /// The two agree only while this containment holds: under a breach the envelope credits lent escrow that is not
    /// there, the physical arm drops BELOW the envelope and becomes the binding one, and an unreserved inflow then
    /// widens the exit base AND the fronting ceiling instead of the base alone.
    /// Every write site clamps with `zeroFloorSub`/`min` rather than asserting (liquidation must never revert),
    /// so a breach would be absorbed silently rather than surfaced here.
    /// COVERAGE: both arms bite here — `openLoan` opts the freshly-born loan into the lend at birth, which is what
    /// keeps a MIXED book the norm instead of something the fuzzer must assemble one toggle at a time. Pinned off
    /// the fuzzer by {test_driverReachesBothLentClasses}: the opt-in is a second, owner-only call that refuses on a
    /// full shared budget, so a driver change could turn the collateral arm into `0 <= balance` without a red test.
    function _assertLentSubTotalsWithinClassBalances() internal view virtual {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertLe(l0.lentOrderTotal, l0.orderBalance, "token0 lent order escrow exceeds orderBalance");
        assertLe(l1.lentOrderTotal, l1.orderBalance, "token1 lent order escrow exceeds orderBalance");
        assertLe(l0.lentCollatTotal, l0.collateralBalance, "token0 lent collateral exceeds collateralBalance");
        assertLe(l1.lentCollatTotal, l1.collateralBalance, "token1 lent collateral exceeds collateralBalance");
    }

    /// @notice CUSTODY BACKING, zero slack: Σ over every VERSION-CURRENT sub-bucket of its still-resting principal
    /// (both legs) never exceeds the side's `orderBalance`. This is the ledger the residue-release paths mutate —
    /// {UniPoolPairClaim._releaseSlotResidue} debits `orderBalance` by the custody mirror at a full consume, at a
    /// live total reset and at the flip pot's last exit — so a release that drops MORE custody than the exits left
    /// unowned shows up here as buckets resting on escrow the pair no longer reserves. A fill that debits custody a
    /// member still rests on lands in the same place. The flip cell's idle legs only ADD to `orderBalance` (their
    /// value leaves the pot norm when it flushes), so the inequality is the whole claim.
    function _assertExecBucketRestingWithinOrderBalance() internal view virtual {
        (uint256 resting0, uint256 resting1,,) = _sumLiveBucketLegs();
        assertLe(resting0, pair.ledger0().orderBalance, "token0 buckets rest on more principal than orderBalance");
        assertLe(resting1, pair.ledger1().orderBalance, "token1 buckets rest on more principal than orderBalance");
    }

    /// @notice ORPHAN-BURN BACKING, zero slack: Σ over every VERSION-CURRENT LENT sub-bucket of its still-resting
    /// SHARES never exceeds the side's non-reserve supply shares. The terminal exit
    /// ({UniPoolPairLimitOrder._removeRestingWhole}) sweeps the slot's remaining `restingShares` with its last
    /// member's own burn, clamped against exactly this quantity — an over-burn would walk `totalSupplyShares` into
    /// `reserveShares` and panic the liquidation cascade, which is why the clamp exists.
    /// Nothing else in the suite exercises that clamp against a live liquidation, and this fixture drives both.
    function _assertLentBucketSharesWithinNonReserveSupply() internal view virtual {
        (,, uint256 shares0, uint256 shares1) = _sumLiveBucketLegs();
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertLe(
            shares0,
            l0.totalSupplyShares.zeroFloorSub(l0.reserveShares),
            "token0 lent buckets claim shares beyond the non-reserve supply"
        );
        assertLe(
            shares1,
            l1.totalSupplyShares.zeroFloorSub(l1.reserveShares),
            "token1 lent buckets claim shares beyond the non-reserve supply"
        );
    }

    /// @notice Sums the LIVE (version-current) sub-buckets' resting legs per side. A version-bumped slot is skipped
    /// on purpose: the bump leaves its norms and its pre-fill factor in place (only the reserved pots are meant to
    /// survive there), so reading its `_bucketResting` would report principal that was fully consumed. A drained
    /// slot (a memberless cell pot consumed whole) keeps its version and the same stale words, so the current slot
    /// is read through the pair's getters, which read a drained slot as the empty slot it is.
    /// @return resting0_ Token0-side resting principal (dead + yield legs) across live sub-buckets.
    /// @return resting1_ Token1-side resting principal (dead + yield legs) across live sub-buckets.
    /// @return shares0_ Token0-side exact outstanding supply shares across live sub-buckets.
    /// @return shares1_ Token1-side exact outstanding supply shares across live sub-buckets.
    function _sumLiveBucketLegs()
        internal
        view
        returns (uint256 resting0_, uint256 resting1_, uint256 shares0_, uint256 shares1_)
    {
        uint256 count = handler.bucketCount();
        for (uint256 i; i < count; ++i) {
            BucketKey memory key = handler.bucketAt(i);
            uint232 live = key.isLent
                ? _pairViews().getExecTickVersion(key.tick, key.inputIsToken0)
                : _pairViews().getExecTickVersionDead(key.tick, key.inputIsToken0);
            if (live != key.version) continue;
            ExecBucket memory bucket = key.isLent
                ? _pairViews().getExecBucket(key.tick, key.inputIsToken0)
                : _pairViews().getExecBucketDead(key.tick, key.inputIsToken0);
            uint256 principal = ExecMath._bucketResting(bucket.orderFixedNorm, bucket.remainingFactor)
                + ExecMath._bucketResting(bucket.orderYieldPrincipalNorm, bucket.remainingFactor);
            // the EXACT ledger, not the reconstruction: `restingShares` is what the slot really holds in
            // `totalSupplyShares`, so this bounds the quantity the terminal sweep actually burns
            uint256 shares = bucket.restingShares;
            if (key.inputIsToken0) {
                resting0_ += principal;
                shares0_ += shares;
            } else {
                resting1_ += principal;
                shares1_ += shares;
            }
        }
    }

    function _assertLoanListOwnershipCoherent() internal view virtual {
        _assertHeldLoansOwnership(address(handler));
        _assertHeldLoansOwnership(handler.delegateOwner());
    }

    function _assertHeldOrdersOwnershipCoherent() internal view virtual {
        _assertHeldOrdersOwnership(address(handler));
        _assertHeldOrdersOwnership(handler.delegateOwner());
    }

    function _assertLiquidityPositionsSumToTheCellSupply() internal view virtual {
        uint256 count = handler.liquidityCellCount();
        for (uint256 i; i < count; ++i) {
            int24 tick = handler.liquidityCellAt(i);
            uint256 sum;
            for (uint256 a; a < 3; ++a) {
                sum += handler.liveLiquidityShares(handler.liquidityActor(a), tick);
            }
            assertEq(sum, _pairViews().getFlipCell(tick).totalShares, "live liquidity positions != the cell's supply");
        }
    }

    function _assertLpBalancesSumToTheSupply() internal view virtual {
        address[] memory holders = new address[](4);
        holders[0] = lp;
        holders[1] = address(handler);
        holders[2] = handler.delegateOwner();
        holders[3] = address(0xdead);
        assertEq(
            lpHeldBy(address(pair), holders), lpOf(address(pair)).totalSupply(), "LP balances != the pair's LP supply"
        );
    }

    function afterInvariant() external view virtual {
        console.log("order transfers / delegated:", handler.orderTransfers(), handler.delegatedOrderTransfers());
        console.log("liquidity deposits / closes:", handler.liquidityDeposits(), handler.liquidityCloses());
        console.log(
            "liquidity transfers / delegated:", handler.liquidityTransfers(), handler.delegatedLiquidityTransfers()
        );
        console.log(
            "liquidity transfers refused / stale:",
            handler.liquidityTransfersRefused(),
            handler.staleLiquidityTransfersRefused()
        );
    }

    function _pairViews() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _assertLoanPresence(bool isToken0, uint256 tickLoans, string memory side) internal view {
        (int24 lowestTick, int24 lowestSetTick) = pair.loanPresence(isToken0);
        assertEq(lowestTick, lowestSetTick, string.concat("lowestTick != lowest set loan bit", side));
        assertEq(
            tickLoans == 0,
            lowestTick == type(int24).max,
            string.concat("live tick loans and lowestTick disagree", side)
        );
    }

    uint256 internal constant OWNER_PK = 0xB0B0CAFE;
    uint256 internal constant WRONG_PK = 0xBAADF00D;

    function _openLoanOwnedBy(address loanOwner) internal returns (LoanId loanId_, LoanInfo memory loan_) {
        BorrowParams memory bp = _token1BorrowParams(loanOwner, 2000e18, 2);
        // a finer grid holds less on a tick than the default pair: the loan takes what its tick holds
        uint256 room = borrowRoom(_pairViews(), bp.loanParams.liquidationTick, false);
        if (bp.loanParams.amountOut > room) bp.loanParams.amountOut = uint128(room);
        token0.mint(address(this), 5_000_000e18);
        token0.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(bp);
        loan_ = _pairViews().getLoan(loanId_);
    }

    function _signWith(uint256 pk, bytes32 digest) internal pure returns (bytes memory sig_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        sig_ = abi.encodePacked(r, s, v);
    }

    function _assertHeldLoansOwnership(address holder) internal view {
        LoanId[] memory ids = handler.loansOf(holder);
        for (uint256 i; i < ids.length; ++i) {
            assertEq(_pairViews().getLoan(ids[i]).owner, holder, "a held loan is owned by someone else");
        }
    }

    function _assertHeldOrdersOwnership(address holder) internal view {
        uint256[] memory ids = handler.ordersOf(holder);
        for (uint256 i; i < ids.length; ++i) {
            assertEq(_pairViews().getOrder(ids[i]).owner, holder, "a held order is owned by someone else");
        }
    }

    function _aggregateDebt(Ledger memory l) internal pure returns (uint256 debt_) {
        debt_ = l.scaledBorrow.fullMulDivUp(l.interestMultiplier, RAY);
    }

    // the per-side backing identity: the attribution-agnostic aggregate (whatever the spill attribution), then the
    // PRODUCTION decomposition read through the pair's own views — never a local re-derivation, which would silently
    // decouple this assertion from the code — then the reserve-first floor the pro-rata split must never fall below.
    // Reserve netting reads
    // totalBorrowed + frontedYield: the fronted advance is physically absent cash
    function _assertBackingIdentity(bool isToken0) internal view {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 balance = (isToken0 ? token0 : token1).balanceOf(address(pair));
        uint256 grossBorrowed = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 realizedFees = _pairViews().getRealizedFeeReserve(isToken0);
        string memory side = isToken0 ? "token0" : "token1";

        uint256 spill = grossBorrowed.zeroFloorSub(l.pricingReserve);
        uint256 escrow = uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance;
        assertGe(
            balance,
            uint256(l.pricingReserve).zeroFloorSub(grossBorrowed) + realizedFees + escrow.zeroFloorSub(spill)
                + l.fillClaimsOwed,
            string.concat("aggregate backing identity violated on ", side)
        );

        (uint256 availOrder, uint256 availCollat, uint256 availSupply) = pair.committedEscrowAvailability(isToken0);
        uint256 committedFree = pair.committedFreeReserve(isToken0);
        uint256 reservedAvailability =
            committedFree + realizedFees + availOrder + availCollat + availSupply + l.fillClaimsOwed;
        assertGe(balance, reservedAvailability, string.concat("availability backing identity violated on ", side));
        assertGe(
            committedFree,
            uint256(l.pricingReserve).zeroFloorSub(grossBorrowed),
            string.concat("attribution frees less reserve than reserve-first on ", side)
        );
    }
}

/// @title Stateful invariant suite: the cross-action solvency identities under randomized interleavings of every
/// user-facing pair action — the handler-based generalization of the scripted {UniPoolPairInvariantsTest} net.
contract UniPoolPairStatefulInvariantsTest is UniPoolPairStatefulInvariantsBase {
    /// @notice COVERAGE FLOOR, off the fuzzer so it cannot flake: the driver reaches a non-zero `lentOrderTotal`
    /// AND a non-zero `lentCollatTotal`, so neither arm of {invariant_lentSubTotalsWithinClassBalances} can pass on
    /// an empty class. Measured under the fuzzer at the depth configured above: `lentCollatTotal` reaches 266_808e18
    /// on token0 and 59_694e18 on token1.
    function test_driverReachesBothLentClasses() public virtual {
        handler.supplyLend(true, 10_000e18);
        handler.openLoan(true, 500_000e18, 40);
        handler.openLoan(false, 200_000e18, 12);
        handler.placeLimitOrder(true, true, 3, 40_000e18);
        handler.placeLimitOrder(false, true, 3, 40_000e18);
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertGt(uint256(l0.lentOrderTotal) + l1.lentOrderTotal, 0, "the driver reaches no LENT order escrow");
        assertGt(uint256(l0.lentCollatTotal) + l1.lentCollatTotal, 0, "the driver reaches no LENT collateral");
    }

    function test_handlerOpensLoanBatches() public virtual {
        handler.openLoanBatch(true, 500_000e18, 40, 3);
        handler.openLoanBatch(false, 200_000e18, 10, 4);
        assertEq(handler.loanBatchesOpened(), 2, "the handler opened no loan batch");
        assertEq(handler.loansOpened(), 7, "the handler did not count every batched loan");
    }

    function test_driverBooksAnUnrealizedInterestCut() public virtual {
        handler.openLoan(true, 500_000e18, 40);
        handler.openLoan(false, 200_000e18, 12);
        handler.warpAndAccrue(1 days);
        assertGt(
            uint256(pair.ledger0().unrealizedInterestCut) + pair.ledger1().unrealizedInterestCut,
            0,
            "the driver books no unrealized interest cut"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_handlerDrivesCoreFlows() public virtual {
        _driveCoreFlows();
        assertGt(_liquidatedLoanTicks(), 0, "smoke: the crash liquidated nothing");
        _assertCoreFlowsRan();
    }

    /// @dev The loan ticks the handler booked that a liquidation has since bumped. A swap's preamble liquidates as
    /// surely as {UniPoolPairInvariantHandler.liquidateSome} does, and where the crash carries the spot past the loans
    /// before its last swap, as it does on a deeper curve than the default pair's, the preamble is what does: the walk
    /// counts the ticks, not the handler's calls.
    function _liquidatedLoanTicks() internal view returns (uint256 count_) {
        uint256 n = handler.loanTickCount();
        for (uint256 i; i < n; ++i) {
            LoanTickKey memory key = handler.loanTickAt(i);
            if (_pairViews().getTickVersion(key.tick, key.isToken0) > key.version) ++count_;
        }
    }

    function test_handlerDrivesLoanDelegationFlows() public virtual {
        handler.openLoan(false, 300_000e18, 40);
        handler.openLoan(false, 150_000e18, 50);
        handler.transferLoanToDelegate(0);
        handler.warpAndAccrue(6 hours);
        handler.transferLoanDelegated(0);
        handler.transferLoanToDelegate(0);
        handler.repayLoanDelegated(0, type(uint128).max);

        assertGe(handler.loanTransfers(), 2, "smoke: no owner-direct loan transfer succeeded");
        assertGe(handler.delegatedTransfers(), 1, "smoke: no delegated loan transfer succeeded");
        assertGe(handler.delegatedRepays(), 1, "smoke: no delegated repay succeeded");
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
        _assertWedgeBoth();
    }

    function test_handlerDrivesOrderTransfers() public virtual {
        handler.placeLimitOrder(true, false, 4, 20_000e18 + 7);
        handler.placeLimitOrder(false, true, 6, 20_000e18 + 13);
        handler.placeLimitOrder(true, true, 9, 20_000e18 + 29);
        handler.transferOrderToDelegate(0);
        handler.fillWall(0, 4000e18);
        handler.warpAndAccrue(6 hours);
        handler.transferOrderDelegated(0);
        handler.collectLimitOrder(2);
        handler.transferOrderToDelegate(1);
        handler.cancelLimitOrder(1, 0);

        assertEq(handler.orderTransfers(), 2, "smoke: an owner-direct order transfer failed");
        assertEq(handler.delegatedOrderTransfers(), 1, "smoke: the delegated order transfer failed");
        assertEq(handler.ordersCollected(), 1, "smoke: the order filled while delegated was not collected back home");
        assertEq(handler.ordersCancelled(), 1, "smoke: the returned order was not cancelled");
        assertEq(handler.ordersOf(address(handler)).length, 1, "smoke: the handler keeps one order");
        assertEq(handler.ordersOf(handler.delegateOwner()).length, 1, "smoke: the delegate keeps one order");
        _assertHeldOrdersOwnership(address(handler));
        _assertHeldOrdersOwnership(handler.delegateOwner());
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_handlerDrivesLoanMoves() public virtual {
        handler.openLoan(false, _quarterOfTheCapacity(false, 40, false), 40);
        handler.openLoan(true, _quarterOfTheCapacity(true, 30, false), 30);
        handler.openLoan(false, _quarterOfTheCapacity(false, 45, true), 45);
        handler.moveLoan(0, 9);
        handler.moveLoan(1, -12);
        handler.moveLoan(2, 6);
        handler.transferLoanToDelegate(0);
        handler.warpAndAccrue(6 hours);
        handler.moveLoanDelegated(0, 7);

        assertGe(handler.loanMoves(), 3, "smoke: an owner-direct move failed");
        assertGe(handler.lentLoanMoves(), 1, "smoke: no lent loan moved through unlend, move, lend");
        assertGe(handler.delegatedMoves(), 1, "smoke: no delegated move succeeded");
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
        _assertWedgeBoth();
    }

    function test_lowestTick_returnsToNoneOnceEveryLoanIsRepaid() public virtual {
        invariant_state13_loanPresenceMatchesLowestTick();
        handler.openLoan(false, _quarterOfTheCapacity(false, 40, false), 40);
        handler.openLoan(true, _quarterOfTheCapacity(true, 30, false), 30);
        handler.moveLoan(0, 9);
        handler.moveLoan(1, -12);
        assertEq(handler.loanMoves(), 2, "smoke: a move failed");
        invariant_state13_loanPresenceMatchesLowestTick();
        (int24 lowest0,) = pair.loanPresence(true);
        (int24 lowest1,) = pair.loanPresence(false);
        (uint256 loans0, uint256 loans1) = LiveLoans.count(_pairViews());
        assertEq(loans0 + loans1, 2, "smoke: a loan was not opened");
        assertTrue(lowest0 != type(int24).max && lowest1 != type(int24).max, "an open side reads loan-free");

        handler.warpAndAccrue(1 hours);
        handler.repayLoan(0, type(uint256).max);
        handler.repayLoan(0, type(uint256).max);
        assertEq(handler.loanRepays(), 2, "smoke: a full repay failed");
        invariant_state13_loanPresenceMatchesLowestTick();
        (lowest0,) = pair.loanPresence(true);
        (lowest1,) = pair.loanPresence(false);
        (loans0, loans1) = LiveLoans.count(_pairViews());
        assertEq(loans0 + loans1, 0, "a loan outlived its full repay");
        assertEq(lowest0, type(int24).max, "token0 lowestTick outlived its last loan");
        assertEq(lowest1, type(int24).max, "token1 lowestTick outlived its last loan");
    }

    function test_handlerDrivesLiquidityTransfers() public virtual {
        handler.placeLiquidityPosition(0, 2, 40_000e18);
        handler.placeLiquidityPosition(1, 2, 30_000e18);
        handler.placeLiquidityPosition(2, 5, 20_000e18);
        handler.transferLiquidityPosition(0, 0, 0, 5);
        handler.transferLiquidityPosition(1, 1, 0, 4);
        handler.transferLiquidityPosition(2, 0, 1, 262);
        for (uint256 mode; mode < 5; ++mode) {
            handler.transferLiquidityPosition(mode, mode, mode, 7 + 8 * mode);
        }
        handler.swapExactIn(true, 200_000e18);
        handler.warpAndAccrue(6 hours);
        handler.closeLiquidityPosition(0, 0, 0.4e18);
        handler.transferLiquidityPosition(0, 1, 1, 8);

        assertEq(handler.liquidityDeposits(), 3, "smoke: a liquidity deposit failed");
        assertGe(handler.liquidityTransfers(), 4, "smoke: a liquidity transfer failed");
        assertGe(handler.delegatedLiquidityTransfers(), 1, "smoke: no delegated liquidity transfer succeeded");
        assertEq(handler.liquidityTransfersRefused(), 5, "smoke: a faulty liquidity transfer was not attempted");
        assertGe(handler.liquidityCloses(), 1, "smoke: no liquidity close succeeded");
        invariant_liquidityPositionsSumToTheCellSupply();
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
        _assertWedgeBoth();
    }

    function test_handlerDrivesDelegatedBurn() public virtual {
        handler.burnLiquidityDelegated(1e18);

        assertGe(handler.delegatedBurns(), 1, "smoke: no delegated burn succeeded");
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
        _assertWedgeBoth();
        invariant_lpBalancesSumToTheSupply();
    }

    function test_transferLoan_delegationAuthBoundaries() public virtual {
        address loanOwner = vm.addr(OWNER_PK);
        (LoanId loanId,) = _openLoanOwnedBy(loanOwner);
        uint40 deadline = uint40(vm.getBlockTimestamp());

        {
            Delegation memory expired =
                _transferDelegation(loanId, address(this), address(this), uint40(vm.getBlockTimestamp() - 1));
            bytes memory expiredSig = _signWith(OWNER_PK, _pairViews().hashDelegation(loanOwner, expired));
            vm.expectRevert(IUniPoolPairCore.UniPoolPairDeadline.selector);
            pair.executeFor(loanOwner, expired, expiredSig);
        }
        {
            Delegation memory toZero = _transferDelegation(loanId, address(0), address(this), deadline);
            bytes memory toZeroSig = _signWith(OWNER_PK, _pairViews().hashDelegation(loanOwner, toZero));
            vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
            pair.executeFor(loanOwner, toZero, toZeroSig);
        }

        Delegation memory intent = _transferDelegation(loanId, address(this), address(this), deadline);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(loanOwner, intent, "");

        bytes memory wrongSignerSig = _signWith(WRONG_PK, _pairViews().hashDelegation(loanOwner, intent));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(loanOwner, intent, wrongSignerSig);

        bytes memory sig = _signWith(OWNER_PK, _pairViews().hashDelegation(loanOwner, intent));
        Delegation memory tampered = _transferDelegation(loanId, address(0xBEEF), address(this), deadline);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(loanOwner, tampered, sig);

        pair.executeFor(loanOwner, intent, sig);
        assertEq(_pairViews().getLoan(loanId).owner, address(this), "signed transfer did not move ownership");
        assertEq(_pairViews().getNonceBitmap(loanOwner, 0), 1, "signed transfer did not consume the nonce");

        pair.transferLoan(loanId, loanOwner);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(loanOwner, intent, sig);
    }

    function test_repay_delegationAuthBoundaries() public virtual {
        address loanOwner = vm.addr(OWNER_PK);
        (LoanId loanId, LoanInfo memory loan) = _openLoanOwnedBy(loanOwner);
        uint40 deadline = uint40(vm.getBlockTimestamp());
        uint128 amount = loan.amount / 2;
        Delegation memory intent = _closeDelegation(loanId, amount, address(this), deadline);
        bytes memory sig = _signWith(OWNER_PK, _pairViews().hashDelegation(loanOwner, intent));
        token1.mint(address(this), uint256(loan.amount) * 3);
        token1.approve(address(pair), type(uint256).max);

        Delegation memory tampered = _closeDelegation(loanId, amount + 1, address(this), deadline);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.executeFor(loanOwner, tampered, sig);

        pair.executeFor(loanOwner, intent, sig);
        assertEq(_pairViews().getLoan(loanId).amount, loan.amount - amount, "signed close did not repay");
        assertEq(_pairViews().getNonceBitmap(loanOwner, 0), 1, "signed close did not consume the nonce");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidNonce.selector);
        pair.executeFor(loanOwner, intent, sig);
    }

    function _driveCoreFlows() internal {
        handler.supplyLend(true, 10_000e18);
        handler.openLoan(true, 500_000e18, 40);
        handler.openLoan(false, 500_000e18, 40);
        handler.openLoan(false, 200_000e18, 1);
        handler.placeLimitOrder(true, true, 3, 40_000e18);
        handler.placeLimitOrder(false, false, 3, 40_000e18);
        handler.warpAndAccrue(12 hours);
        handler.repayLoan(0, 1e12);
        handler.swapExactIn(true, type(uint128).max);
        handler.swapExactIn(false, type(uint128).max);
        handler.collectLimitOrder(0);
        handler.fillWall(1, 50_000e18);
        handler.supplyLendShares(true, 1000e18);
        handler.supplyUnlendAssets(true, 1);
        handler.supplyUnlend(true, type(uint128).max);
        for (uint256 i; i < 4; ++i) {
            handler.swapExactIn(false, type(uint128).max);
            handler.warpAndAccrue(1 days);
        }
        _crashPastTheLoans();
        handler.liquidateSome(25);
        handler.cancelLimitOrder(0, 1);
        handler.cancelLimitOrder(0, 0);
        handler.toggleCollateralLend(0);
        handler.mintLiquidity(1e20);
        handler.burnLiquidity(type(uint128).max);
        handler.distributeFees(0);
    }

    /// @dev The loan walks on a curve that opens no loan past its tick buffer: every loan and batch next to the spot
    /// is refused, and the wedge holds.
    function _assertTheCurveOpensNoLoan(string memory why) internal {
        handler.openLoan(true, 500_000e18, 1);
        handler.openLoan(false, 200_000e18, 1);
        handler.openLoanBatch(false, 200_000e18, 1, 4);
        assertEq(handler.loansOpened(), 0, why);
        _assertWedgeBoth();
    }

    /// @dev {_assertTheCurveOpensNoLoan} on a curve that lends at no tick past its tick buffer at all: a lent order
    /// next to the spot is refused too.
    function _assertTheCurveLendsNothingPastTheTickBuffer(string memory why) internal {
        _assertTheCurveOpensNoLoan(why);
        handler.placeLimitOrder(true, true, 1, 40_000e18);
        handler.placeLimitOrder(false, true, 1, 40_000e18);
        assertEq(
            uint256(pair.ledger0().lentOrderTotal) + pair.ledger1().lentOrderTotal,
            0,
            "nor admits a lent order next to the spot"
        );
        _assertWedgeBoth();
    }

    /// @dev The crash's swaps carry the default curve past its loans and leave a deeper curve short of them: the walk
    /// drives the spot the rest of the way ({UniPoolPairInvariantHandler.crashPastTheLowestLoan}), a no-op where the
    /// swaps already did.
    function _crashPastTheLoans() internal virtual {
        handler.crashPastTheLowestLoan(false);
    }

    function _assertCoreFlowsRan() internal view {
        assertGe(handler.ordersPlaced(), 2, "smoke: orders were not placed");
        assertGe(handler.loansOpened(), 2, "smoke: loans were not opened");
        assertGt(handler.loansLentAtBirth(), 0, "smoke: no loan reached the LENT-collateral state");
        assertGt(handler.fillClaimsHighWater(), 0, "smoke: no wall fill reserved maker output");
        assertGe(handler.loanRepays(), 1, "smoke: no repay succeeded");
        assertGe(handler.lpMints() + handler.lpBurns(), 1, "smoke: no LP action succeeded");
        assertGe(handler.lpBurns(), 1, "smoke: the burn after the loans went through");
        assertGt(handler.frontedHighWater(), 0, "smoke: the collective-liquidity front was never exercised");
        assertGt(handler.ordersCancelled() + handler.ordersSliced(), 0, "smoke: no cancel door succeeded");
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
        _assertWedgeBoth();
        invariant_lpBalancesSumToTheSupply();
    }

    function _quarterOfTheCapacity(bool isToken0, uint256 tickSeed, bool bornLent)
        internal
        view
        returns (uint256 amountSeed_)
    {
        (, int24 tick) = handler.loanTick(isToken0, tickSeed);
        (uint256 onTick, uint256 inRange) = _pairViews().getAvailableBorrow(tick, isToken0);
        amountSeed_ = FixedPointMathLib.min(onTick, inRange) / 8 * 2 + (bornLent ? 0 : 1);
    }

    function _transferDelegation(LoanId loanId, address to, address executor, uint40 deadline)
        internal
        pure
        returns (Delegation memory delegation_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({ kind: uint8(IUniPoolPairCore.ActionKind.TRANSFER_LOAN), data: abi.encode(loanId, to) });
        delegation_ =
            Delegation({ actions: actions, executor: executor, nonce: 0, deadline: deadline, reusable: false });
    }

    function _closeDelegation(LoanId loanId, uint128 amount, address executor, uint40 deadline)
        internal
        pure
        returns (Delegation memory delegation_)
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: address(0),
                    deadline: deadline,
                    requireCash: false,
                    callbackData: ""
                })
            )
        });
        delegation_ =
            Delegation({ actions: actions, executor: executor, nonce: 0, deadline: deadline, reusable: false });
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_backingIdentityCoversAllClaims() public view {
        _assertBackingIdentityCoversAllClaims();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_solvencyWedgeHolds() public view {
        _assertSolvencyWedgeHolds();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_noReserveAboveDustWithoutShares() public view {
        _assertNoReserveAboveDustWithoutShares();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_fillPayoutBaseCoversFillClaims() public view {
        _assertFillPayoutBaseCoversFillClaims();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_fillClaimsMatchBucketOutputOwed() public view {
        _assertFillClaimsMatchBucketOutputOwed();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_scaledBorrowMatchesTickSlices() public view {
        _assertScaledBorrowMatchesTickSlices();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_state13_loanPresenceMatchesLowestTick() public view {
        _assertLoanPresenceMatchesLowestTick();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_aggregateDebtCoversTheBorrowedPrincipal() public view {
        _assertAggregateDebtCoversTheBorrowedPrincipal();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_unrealizedCutWithinTheUnpaidInterest() public view {
        _assertUnrealizedCutWithinTheUnpaidInterest();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_reserveSharesWithinTotalShares() public view {
        _assertReserveSharesWithinTotalShares();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_lentSubTotalsWithinClassBalances() public view {
        _assertLentSubTotalsWithinClassBalances();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_execBucketRestingWithinOrderBalance() public view {
        _assertExecBucketRestingWithinOrderBalance();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_lentBucketSharesWithinNonReserveSupply() public view {
        _assertLentBucketSharesWithinNonReserveSupply();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_loanListOwnershipCoherent() public view {
        _assertLoanListOwnershipCoherent();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_heldOrdersOwnershipCoherent() public view {
        _assertHeldOrdersOwnershipCoherent();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_liquidityPositionsSumToTheCellSupply() public view {
        _assertLiquidityPositionsSumToTheCellSupply();
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_lpBalancesSumToTheSupply() public view {
        _assertLpBalancesSumToTheSupply();
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
contract UniPoolPairStatefulInvariantsCeilingCurveTest is UniPoolPairStatefulInvariantsTest {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }

    function test_handlerDrivesCoreFlows() public override {
        _driveCoreFlows();
        assertEq(handler.loansOpened(), 0, "the ceiling curve lends at no tick past the 1 % tick buffer");
        assertEq(
            uint256(pair.ledger0().lentOrderTotal) + pair.ledger1().lentOrderTotal, 0, "nor admits a lent order past it"
        );
        assertGe(handler.ordersPlaced(), 1, "smoke: the plain order was placed");
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
        _assertWedgeBoth();
        invariant_lpBalancesSumToTheSupply();
    }

    function test_handlerDrivesLoanMoves() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }

    function test_lowestTick_returnsToNoneOnceEveryLoanIsRepaid() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }

    function test_driverBooksAnUnrealizedInterestCut() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }

    function test_driverReachesBothLentClasses() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }

    function test_handlerDrivesLoanDelegationFlows() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }

    function test_handlerDrivesOrderTransfers() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }

    function test_handlerOpensLoanBatches() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }

    function test_repay_delegationAuthBoundaries() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }

    function test_transferLoan_delegationAuthBoundaries() public override {
        _assertTheCurveLendsNothingPastTheTickBuffer("the ceiling curve lends at no tick past the 1 % tick buffer");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulInvariantsCeilingCurveBasisPointTest is UniPoolPairStatefulInvariantsTest {
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_handlerDrivesCoreFlows() public override {
        super.test_handlerDrivesCoreFlows();
    }

    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 100;
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = unguardedCeilingCurvePairCreationConfig();
    }
}
