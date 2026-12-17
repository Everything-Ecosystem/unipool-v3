// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanParams, OrderPlacement, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairSyncLastHintTransferSatelliteDoorsTest is Test {
    struct AccrualEvt {
        uint256 interestMultiplier0;
        uint256 interestMultiplier1;
        uint256 supplyIndex0;
        uint256 supplyIndex1;
        uint256 priceBuy;
        uint256 priceSell;
        uint256 bandSpot;
    }

    uint256 internal constant G_RESERVE = 1;
    uint256 internal constant G_ORACLE = 2;
    uint256 internal constant G_ACCRUAL = 4;
    uint256 internal constant G_FEE = 8;
    uint256 internal constant G_DEBT0 = 16;
    uint256 internal constant G_DEBT1 = 32;
    uint256 internal constant G_SHARES0 = 64;
    uint256 internal constant G_SHARES1 = 128;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal borrower = address(0xB0B0);
    address internal maker = address(0x3A3E5);
    address internal lender = address(0x1E4D);
    address internal heir = address(0x4E1);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;

    uint256 internal preOpState;
    bool internal preOpTaken;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));
        views = p;
        _fund();
        _openToken0Loan(1e21);
        _openToken1Loan(1e21);
    }

    function test_swapWithHint_emitsSyncLastWithTheGroupsOfTheUnhintedSwap() public {
        _placeSpotWalls();
        uint16 plan = views.quoteSwapPlan(true, 160_000e18);
        assertEq(plan, 2, "the swap fills both walls before the curve");
        _assertHintedSwapMatchesTheUnhinted(160_000e18, plan, G_RESERVE | G_ORACLE | G_FEE | G_SHARES0 | G_SHARES1);
    }

    function test_swapWithHint_aBlockLaterPublishesTheAccrualAmongTheTrailingGroups() public {
        _placeSpotWalls();
        _aBlockLater();
        uint16 plan = views.quoteSwapPlan(true, 160_000e18);
        assertEq(plan, 2, "the swap fills both walls before the curve");
        _assertHintedSwapMatchesTheUnhinted(
            160_000e18, plan, G_RESERVE | G_ORACLE | G_ACCRUAL | G_FEE | G_SHARES0 | G_SHARES1
        );
    }

    function test_transferOrder_inPlaceEmitsNoGroup() public {
        (uint256 orderId,) = _placeToken0Wall(10_000e18);
        _assertTransferOrderPublishesNothing(orderId);
    }

    function test_transferOrder_inPlaceABlockLaterEmitsNoGroupAndDoesNotAccrue() public {
        (uint256 orderId,) = _placeToken0Wall(10_000e18);
        _aBlockLater();
        _assertTransferOrderPublishesNothing(orderId);
    }

    function test_transferOrder_outOfABatchEmitsNoGroup() public {
        uint256 first = _placeTwoOrders();
        _assertTransferOrderPublishesNothing(first + 1);
    }

    function test_transferOrder_outOfABatchABlockLaterEmitsNoGroupAndDoesNotAccrue() public {
        uint256 first = _placeTwoOrders();
        _aBlockLater();
        _assertTransferOrderPublishesNothing(first);
    }

    function test_transferLiquidity_emitsNoGroup() public {
        int24 tick = _depositLiquidity();
        _assertTransferLiquidityPublishesNothing(tick);
    }

    function test_transferLiquidity_aBlockLaterEmitsNoGroupAndDoesNotAccrue() public {
        int24 tick = _depositLiquidity();
        _aBlockLater();
        _assertTransferLiquidityPublishesNothing(tick);
    }

    function test_unlendSharesFrom_emitsSyncLast() public {
        _lend(true, 1000e18);
        (address supply0,) = views.getSupplyTokens();
        _recordOp();
        vm.prank(lender);
        IERC4626(supply0).redeem(400e18, lender, lender);
        _assertSyncLastAfter(IUniPoolPairCore.Unsupplied.selector, G_SHARES0, "redeem: the side's shares only");
    }

    function test_unlendSharesFrom_aBlockLaterPublishesTheAccrualAmongTheTrailingGroups() public {
        _lend(true, 100_000e18);
        _aBlockLater();
        (address supply0,) = views.getSupplyTokens();
        _recordOp();
        vm.prank(lender);
        IERC4626(supply0).redeem(400e18, lender, lender);
        _assertSyncLastAfter(
            IUniPoolPairCore.Unsupplied.selector,
            G_ACCRUAL | G_FEE | G_SHARES0,
            "elapsed redeem: the accrual, its protocol cut, the side's shares"
        );
    }

    function test_unlendAssetsFrom_emitsSyncLast() public {
        _lend(false, 1000e18);
        (, address supply1) = views.getSupplyTokens();
        _recordOp();
        vm.prank(lender);
        IERC4626(supply1).withdraw(400e18, lender, lender);
        _assertSyncLastAfter(IUniPoolPairCore.Unsupplied.selector, G_SHARES1, "withdraw: the side's shares only");
    }

    function test_unlendAssetsFrom_aBlockLaterPublishesTheAccrualAmongTheTrailingGroups() public {
        _lend(false, 100_000e18);
        _aBlockLater();
        (, address supply1) = views.getSupplyTokens();
        _recordOp();
        vm.prank(lender);
        IERC4626(supply1).withdraw(400e18, lender, lender);
        _assertSyncLastAfter(
            IUniPoolPairCore.Unsupplied.selector,
            G_ACCRUAL | G_FEE | G_SHARES1,
            "elapsed withdraw: the accrual, its protocol cut, the side's shares"
        );
    }

    function _assertHintedSwapMatchesTheUnhinted(uint128 amountIn, uint16 plan, uint256 expected) internal {
        SwapParams memory params =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" });
        uint256 root = vm.snapshotState();
        vm.recordLogs();
        vm.prank(trader);
        pair.swap(params);
        bytes32 unhinted = _groupLogsHash(vm.getRecordedLogs());
        vm.revertToState(root);

        _recordOp();
        vm.prank(trader);
        pair.swapWithHint(params, plan);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_emits(logs, IUniPoolPairCore.Swap.selector), "the hinted swap emits its Swap");
        assertEq(_trailingGroups(logs), expected, "hinted swap: the groups of a swap, last");
        assertEq(_groupLogsHash(logs), unhinted, "hinted swap: the very group snapshots the unhinted swap publishes");
    }

    function _assertTransferOrderPublishesNothing(uint256 orderId) internal {
        uint256 lastUpdate = views.getLastUpdateTimestamp();
        _recordOp();
        vm.prank(maker);
        pair.transferOrder(orderId, heir, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _assertLastPairLog(logs, IUniPoolPairCore.OrderOwnershipTransferred.selector);
        assertEq(_trailingGroups(logs), 0, "an order transfer publishes no group");
        assertEq(views.getLastUpdateTimestamp(), lastUpdate, "an order transfer runs no accrual");
        assertEq(views.getOrder(orderId).owner, heir, "the order changed hands");
    }

    function _assertTransferLiquidityPublishesNothing(int24 tick) internal {
        uint256 lastUpdate = views.getLastUpdateTimestamp();
        uint128 shares = views.getLiquidityPosition(maker, tick).shares;
        _recordOp();
        vm.prank(maker);
        pair.transferLiquidity(tick, shares / 2, heir, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _assertLastPairLog(logs, IUniPoolPairCore.LiquidityTransferred.selector);
        assertEq(_trailingGroups(logs), 0, "a liquidity transfer publishes no group");
        assertEq(views.getLastUpdateTimestamp(), lastUpdate, "a liquidity transfer runs no accrual");
        assertEq(views.getLiquidityPosition(heir, tick).shares, shares / 2, "the shares changed hands");
    }

    function _assertSyncLastAfter(bytes32 domainEvent, uint256 expected, string memory what) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_emits(logs, domainEvent), "the door emits its domain event");
        assertEq(_trailingGroups(logs), expected, what);
    }

    function _assertLastPairLog(Vm.Log[] memory logs, bytes32 selector) internal view {
        bytes32 last;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair)) last = logs[i].topics[0];
        }
        assertEq(last, selector, "the door's domain event is the pair's last log");
    }

    function _groupLogsHash(Vm.Log[] memory logs) internal view returns (bytes32 hash_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || _groupBit(logs[i].topics[0], logs[i]) == 0) continue;
            hash_ = keccak256(abi.encode(hash_, logs[i].topics, logs[i].data));
        }
    }

    function _emits(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) return true;
        }
    }

    function _groupBit(bytes32 selector, Vm.Log memory log) internal pure returns (uint256 bit_) {
        if (selector == IUniPoolPairCore.ReserveSync.selector) return G_RESERVE;
        if (selector == IUniPoolPairCore.OracleSync.selector) return G_ORACLE;
        if (selector == IUniPoolPairCore.AccrualSync.selector) return G_ACCRUAL;
        if (selector == IUniPoolPairCore.FeeSync.selector) return G_FEE;
        if (selector == IUniPoolPairCore.DebtSync.selector) return uint256(log.topics[1]) == 1 ? G_DEBT0 : G_DEBT1;
        if (selector == IUniPoolPairCore.SharesSync.selector) {
            return uint256(log.topics[1]) == 1 ? G_SHARES0 : G_SHARES1;
        }
    }

    function _recordOp() internal {
        preOpState = vm.snapshotState();
        preOpTaken = true;
        vm.recordLogs();
    }

    function _trailingGroups(Vm.Log[] memory logs) internal returns (uint256 present_) {
        bool grouped;
        uint256 lastOrder;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            uint256 bit = _groupBit(logs[i].topics[0], logs[i]);
            if (bit == 0) {
                assertFalse(grouped, "no domain event after the first group sync");
                continue;
            }
            grouped = true;
            assertEq(present_ & bit, 0, "each group emitted at most once per op");
            assertGt(bit, lastOrder, "canonical group order (declaration order)");
            lastOrder = bit;
            present_ |= bit;
            _assertGroupMatchesGetters(bit, logs[i]);
        }
        if (preOpTaken) _assertEmittedAreChanged(present_);
    }

    function _assertEmittedAreChanged(uint256 present) internal {
        preOpTaken = false;
        bytes32[8] memory post = _groupHashes();
        uint256 postOpState = vm.snapshotState();
        vm.revertToState(preOpState);
        bytes32[8] memory pre = _groupHashes();
        vm.revertToState(postOpState);
        uint256 changed;
        for (uint256 i; i < 8; ++i) {
            if (pre[i] != post[i]) changed |= 1 << i;
        }
        assertEq(changed & ~present, 0, "a group changed without its snapshot");
    }

    function _groupHashes() internal view returns (bytes32[8] memory h_) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        (uint256 r0, uint256 r1) = views.getReserves();
        (,, uint256 priceScale, uint256 invariantD,,) = views.getCurveParams();
        (uint256 priceOracle, uint256 lastPrices,, uint256 xcpProfit, uint256 virtualPrice) = views.getOracleState();
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        h_[0] = keccak256(abi.encode(r0, r1, invariantD));
        h_[1] = keccak256(abi.encode(priceScale, lastPrices, priceOracle, virtualPrice, xcpProfit));
        h_[2] = keccak256(
            abi.encode(
                l0.interestMultiplier, l1.interestMultiplier, l0.supplyIndex, l1.supplyIndex, priceBuy, priceSell
            )
        );
        h_[3] = keccak256(
            abi.encode(
                l0.protocolFeesAccumulated,
                l0.unrealizedInterestCut,
                l1.protocolFeesAccumulated,
                l1.unrealizedInterestCut
            )
        );
        h_[4] = keccak256(abi.encode(l0.totalBorrowed, l0.scaledBorrow));
        h_[5] = keccak256(abi.encode(l1.totalBorrowed, l1.scaledBorrow));
        h_[6] = keccak256(abi.encode(l0.reserveShares, l0.totalSupplyShares, l0.reserveDust));
        h_[7] = keccak256(abi.encode(l1.reserveShares, l1.totalSupplyShares, l1.reserveDust));
    }

    function _assertGroupMatchesGetters(uint256 bit, Vm.Log memory log) internal view {
        if (bit == G_RESERVE) {
            (uint128 reserve0, uint128 reserve1, uint256 invariantD) = abi.decode(log.data, (uint128, uint128, uint256));
            (uint256 r0, uint256 r1) = views.getReserves();
            (,,, uint256 storedD,,) = views.getCurveParams();
            assertEq(reserve0, r0, "reserve0");
            assertEq(reserve1, r1, "reserve1");
            assertEq(invariantD, storedD, "invariantD");
        } else if (bit == G_ORACLE) {
            (uint256 priceScale,,,,,) = abi.decode(log.data, (uint256, uint256, uint256, uint256, uint256, uint256));
            (,, uint256 storedScale,,,) = views.getCurveParams();
            assertEq(priceScale, storedScale, "priceScale");
        } else if (bit == G_ACCRUAL) {
            _assertAccrualMatches(abi.decode(log.data, (AccrualEvt)));
        } else if (bit == G_FEE) {
            (uint128 fee0, uint128 cut0, uint128 fee1, uint128 cut1) =
                abi.decode(log.data, (uint128, uint128, uint128, uint128));
            (uint256 stored0, uint256 stored1) = views.getAccumulatedProtocolFees();
            assertEq(fee0, stored0, "protocolFeesAccumulated0");
            assertEq(fee1, stored1, "protocolFeesAccumulated1");
            assertEq(cut0, pair.ledger0().unrealizedInterestCut, "unrealizedInterestCut0");
            assertEq(cut1, pair.ledger1().unrealizedInterestCut, "unrealizedInterestCut1");
        } else if (bit == G_DEBT0 || bit == G_DEBT1) {
            (uint128 totalBorrowed, uint256 scaledBorrow) = abi.decode(log.data, (uint128, uint256));
            Ledger memory stored = bit == G_DEBT0 ? pair.ledger0() : pair.ledger1();
            assertEq(totalBorrowed, stored.totalBorrowed, "totalBorrowed");
            assertEq(scaledBorrow, stored.scaledBorrow, "scaledBorrow");
        } else {
            (uint128 reserveShares, uint256 totalSupplyShares, uint128 reserveDust) =
                abi.decode(log.data, (uint128, uint256, uint128));
            Ledger memory stored = bit == G_SHARES0 ? pair.ledger0() : pair.ledger1();
            assertEq(reserveShares, stored.reserveShares, "reserveShares");
            assertEq(totalSupplyShares, stored.totalSupplyShares, "totalSupplyShares");
            assertEq(reserveDust, stored.reserveDust, "reserveDust");
        }
    }

    function _assertAccrualMatches(AccrualEvt memory a) internal view {
        assertEq(a.interestMultiplier0, views.getInterestMultiplier0(), "interestMultiplier0");
        assertEq(a.interestMultiplier1, views.getInterestMultiplier1(), "interestMultiplier1");
        (uint256 supplyIndex0, uint256 supplyIndex1) = views.getLastYieldAccumulator();
        assertEq(a.supplyIndex0, supplyIndex0, "supplyIndex0");
        assertEq(a.supplyIndex1, supplyIndex1, "supplyIndex1");
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        assertEq(a.priceBuy, priceBuy, "priceBuy");
        assertEq(a.priceSell, priceSell, "priceSell");
    }

    function _fund() internal {
        address[5] memory actors = [trader, borrower, maker, lender, lp];
        for (uint256 i; i < actors.length; ++i) {
            token0.mint(actors[i], 10_000_000e18);
            token1.mint(actors[i], 10_000_000e18);
            vm.startPrank(actors[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _aBlockLater() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _lend(bool isToken0, uint128 assets) internal {
        vm.prank(lender);
        pair.lendAssets(isToken0, assets, address(0));
    }

    function _spotTick0() internal view returns (int24 tick_) {
        (uint256 r0, uint256 r1) = views.getReserves();
        tick_ = views.calcTickAtPrice((r0 * 1e18) / r1, 1e27, 1e27, false);
    }

    function _placeToken0Wall(uint128 inputAmount) internal returns (uint256 orderId_, int24 tick_) {
        tick_ = _spotTick0() - 4;
        orderId_ = _placeToken0WallAt(tick_, inputAmount);
    }

    function _placeToken0WallAt(int24 tick, uint128 inputAmount) internal returns (uint256 orderId_) {
        vm.prank(maker);
        (orderId_,) = pair.placeOrderTracked(true, tick, inputAmount, false, address(0));
    }

    function _placeSpotWalls() internal {
        int24 tick = views.calcTickAtPrice(pair.spotWad(), 1e27, 1e27, false);
        _placeToken0WallAt(tick, 10_000e18);
        _placeToken0WallAt(tick - 1, 10_000e18);
    }

    function _placeTwoOrders() internal returns (uint256 firstOrderId_) {
        OrderPlacement[] memory orders = new OrderPlacement[](2);
        orders[0] = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: true,
            isLent: false,
            tick: _spotTick0() - 4,
            inputAmount: 1000e18,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
        orders[1] = orders[0];
        vm.prank(maker);
        firstOrderId_ = pair.placeOrdersTracked(orders, address(0));
    }

    function _depositLiquidity() internal returns (int24 tick_) {
        tick_ = _spotTick0() - 4;
        vm.prank(maker);
        pair.placeLiquidity(tick_, 10_000e18, 0, 0, address(0));
    }

    function _openToken0Loan(uint128 amount) internal returns (LoanId loanId_) {
        (uint256 r0, uint256 r1) = views.getReserves();
        int24 tick = views.calcTickAtPrice(
            (r1 * 1e18) / r0, views.getInterestMultiplier0(), views.previewYieldAccumulator(true), true
        ) + views.getTickBuffer() + 4;
        loanId_ = _borrow(true, amount, tick);
    }

    function _openToken1Loan(uint128 amount) internal returns (LoanId loanId_) {
        (uint256 r0, uint256 r1) = views.getReserves();
        int24 tick = views.calcTickAtPrice(
            (r0 * 1e18) / r1, views.getInterestMultiplier1(), views.previewYieldAccumulator(false), true
        ) + views.getTickBuffer() + 4;
        loanId_ = _borrow(false, amount, tick);
    }

    function _borrow(bool isToken0, uint128 amount, int24 tick) internal returns (LoanId loanId_) {
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }
}
