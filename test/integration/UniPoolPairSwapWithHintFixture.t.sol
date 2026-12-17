// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Test, console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanParams,
    PairCreationConfig,
    SwapParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import {
    DefaultPairConfig,
    defaultPairCreationConfig,
    unguardedPairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { logsHash, netStorageWrites } from "../utils/StateDiff.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { MockAggregator, MockPermit2 } from "./UniPoolRouter/utils/Mocks.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolPairSwapWithHintFixture is Test, BackingSurplusOracle {
    struct Run {
        bool ok;
        bytes ret;
        uint256 out;
        uint256 returned;
        bytes32 state;
        uint256 writes;
        bytes32 events;
        uint256 logs;
        uint256 priceBuy;
        uint256 priceSell;
        uint256 fills;
        bytes32 pairState;
        uint256 pairWrites;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal lp2 = address(0x1B2);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x3A22);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);
    address internal arb = address(0xA4B);

    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    UniPoolQuoter internal quoter;
    UniPoolRouter internal router;
    TickGrid internal grid;
    uint256[] internal orderIds;
    int24[] internal wallTicks;

    function setUp() public virtual {
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
        (token0, token1) = _orderedTokens(_decimals0(), _decimals1());
        (uint128 g0, uint128 g1) = _genesis();
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = _ann();
        config.curve.gamma = _gamma();
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), _tier(), g0, g1, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairList());
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, _pairList());
        quoter = deployQuoter(owner, address(factory));
        router = deployRouter(
            owner,
            address(factory),
            address(new MockPermit2()),
            address(new WETH9()),
            address(new MockAggregator()),
            address(0),
            address(0)
        );
    }

    function _decimals0() internal view virtual returns (uint8 decimals_) {
        decimals_ = 18;
    }

    function _decimals1() internal view virtual returns (uint8 decimals_) {
        decimals_ = 18;
    }

    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = OnePercentGrid.TIER;
    }

    function _ann() internal view virtual returns (uint64 ann_) {
        ann_ = defaultPairCreationConfig().curve.ann;
    }

    function _gamma() internal view virtual returns (uint64 gamma_) {
        gamma_ = defaultPairCreationConfig().curve.gamma;
    }

    function _genesis() internal view virtual returns (uint128 amount0_, uint128 amount1_) {
        amount0_ = uint128(2_000_000 * uint256(10) ** token0.decimals());
        amount1_ = uint128(1_000_000 * uint256(10) ** token1.decimals());
    }

    function _orderedTokens(uint8 d0, uint8 d1) internal returns (MockERC20Flex t0_, MockERC20Flex t1_) {
        t0_ = new MockERC20Flex("Mock A", "MCKA", d0);
        t1_ = new MockERC20Flex("Mock B", "MCKB", d1);
        while (address(t1_) < address(t0_)) {
            t1_ = new MockERC20Flex("Mock B", "MCKB", d1);
        }
    }

    function _pairList() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = IUniPoolPair(address(pair));
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? token0 : token1));
    }

    function _unit(bool isToken0) internal view returns (uint256 unit_) {
        unit_ = uint256(10) ** (isToken0 ? token0.decimals() : token1.decimals());
    }

    function _tokenIn(bool isToken0Out) internal view returns (MockERC20Flex token_) {
        token_ = isToken0Out ? token1 : token0;
    }

    function _tokenOut(bool isToken0Out) internal view returns (MockERC20Flex token_) {
        token_ = isToken0Out ? token0 : token1;
    }

    function _reserveIn(bool isToken0Out) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        reserve_ = isToken0Out ? r1 : r0;
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, grid);
    }

    function _ticksFor(uint256 relWad) internal view returns (int24 ticks_) {
        (uint64 lnBase,,,) = _p().getTickGrid();
        ticks_ = int24(int256(relWad / lnBase + 1));
    }

    function _leaveGenesis() internal {
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint128 a0 = uint128(r0 / 20);
        uint128 a1 = uint128(r1 / 20);
        token0.mint(lp2, a0);
        token1.mint(lp2, a1);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(a0, a1, lp2, "");
        vm.stopPrank();
        _otherSwap(uint128(r1 / 66), true);
        _otherSwap(uint128(r0 / 28), false);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);
        _otherSwap(uint128(r1 / 400), true);
        vm.warp(vm.getBlockTimestamp() + 90);
        vm.roll(vm.getBlockNumber() + 30);
        pair.updateState();
    }

    function _borrowFar() internal returns (bool ok_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        BorrowParams memory bp = _borrowParams(true, uint128(r0 / 50), _ticksFor(0.4e18));
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(bp.loanParams.liquidationTick, true);
        uint256 capacity = FixedPointMathLib.min(onTick, inRange);
        if (capacity < bp.loanParams.amountOut) bp.loanParams.amountOut = uint128(capacity / 2);
        token1.mint(borrower, r1);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _lendTick(bool isToken0) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 priceBuy, uint256 priceSell) = _p().getPriceBand();
        uint256 spot = pair.spotWad();
        tick_ = isToken0
            ? _p()
                .calcTickAtPrice(
                    FixedPointMathLib.fullMulDivUp(1e18, 1e18, FixedPointMathLib.min(priceSell, spot)),
                    _p().getInterestMultiplier0(),
                    _p().previewYieldAccumulator(true),
                    true
                )
            : _p()
                .calcTickAtPrice(
                    FixedPointMathLib.max(priceBuy, spot),
                    _p().getInterestMultiplier1(),
                    _p().previewYieldAccumulator(false),
                    true
                );
    }

    function _borrowParams(bool isToken0, uint128 amount, int24 margin) internal returns (BorrowParams memory bp_) {
        bp_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: _lendTick(isToken0) + _p().getTickBuffer() + margin,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _borrowTight(bool isToken0, uint128 amount, int24 margin) internal {
        (uint256 r0, uint256 r1) = _p().getReserves();
        MockERC20Flex collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, isToken0 ? r1 : r0);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        pair.borrowTracked(_borrowParams(isToken0, amount, margin));
        vm.stopPrank();
    }

    function _place(address who, bool inputIsToken0, uint128 amount, int24 tick, bool lent)
        internal
        returns (uint256 id_)
    {
        MockERC20Flex tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, amount);
        vm.prank(who);
        tin.approve(address(pair), type(uint256).max);
        vm.prank(who);
        try pair.placeOrder(inputIsToken0, tick, amount, lent, address(0)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            id_ = id;
        } catch {
            vm.prank(who);
            (id_,) = pair.placeOrderTracked(inputIsToken0, tick, amount, false, address(0));
        }
    }

    function _walls(uint256 n, uint256 units, bool isToken0Out, bool lent) internal {
        int24 st = _spotTick();
        delete orderIds;
        delete wallTicks;
        uint128 size = uint128(units * _unit(isToken0Out));
        for (uint256 i; i < n; ++i) {
            int24 tick = isToken0Out ? st - int24(int256(i)) : st + 1 + int24(int256(i));
            wallTicks.push(tick);
            orderIds.push(_place(i % 2 == 0 ? maker : maker2, isToken0Out, size, tick, lent && i % 3 != 2));
        }
    }

    function _otherSwap(uint128 amountIn, bool isToken0Out) internal returns (bool ok_) {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(arb, amountIn);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: arb, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _fillWall(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (bool ok_) {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        tin.mint(arb, amountIn);
        vm.startPrank(arb);
        tin.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: arb })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _nextBlock(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _plan(bool isToken0Out, uint128 amountIn) internal returns (uint16 plan_) {
        uint256 snap = vm.snapshotState();
        plan_ = quoter.previewSwapPlan(address(pair), address(_tokenIn(isToken0Out)), amountIn);
        vm.revertToState(snap);
    }

    function recordSwap(bool isToken0Out, uint128 amountIn, uint128 minOut, bool hinted, uint16 kStar)
        external
        returns (Run memory r_)
    {
        r_ = _swapRun(isToken0Out, amountIn, minOut, hinted, kStar);
    }

    function recordRoute(
        bool isToken0Out,
        uint128 amountIn,
        uint128 amountOut,
        bool exactOut,
        uint256 hints,
        bool hinted
    ) external returns (Run memory r_) {
        r_ = _routerRun(isToken0Out, amountIn, amountOut, exactOut, hints, hinted);
    }

    function _swapRun(bool isToken0Out, uint128 amountIn, uint128 minOut, bool hinted, uint16 kStar)
        internal
        returns (Run memory r_)
    {
        (r_,) = _swapRunLogged(isToken0Out, amountIn, minOut, hinted, kStar);
    }

    function _swapRunLogged(bool isToken0Out, uint128 amountIn, uint128 minOut, bool hinted, uint16 kStar)
        internal
        returns (Run memory r_, Vm.Log[] memory logs_)
    {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(taker, amountIn);
        vm.prank(taker);
        tin.approve(address(pair), type(uint256).max);
        uint256 before = tout.balanceOf(taker);
        SwapParams memory params = SwapParams({
            amountIn: amountIn, amountOut: minOut, isToken0Out: isToken0Out, to: taker, callBackData: ""
        });
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(taker);
        if (hinted) {
            try _p().swapWithHint(params, kStar) returns (uint128 out) {
                (r_.ok, r_.returned) = (true, out);
            } catch (bytes memory reason) {
                r_.ret = reason;
            }
        } else {
            try pair.swap(params) {
                r_.ok = true;
            } catch (bytes memory reason) {
                r_.ret = reason;
            }
        }
        logs_ = _close(r_, tout.balanceOf(taker) - before);
    }

    function _close(Run memory r, uint256 out) internal returns (Vm.Log[] memory logs_) {
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        logs_ = vm.getRecordedLogs();
        (r.state, r.writes) = netStorageWrites(accesses);
        (r.pairState, r.pairWrites) = netStorageWrites(_storageOf(accesses, address(pair)));
        (r.events, r.fills) = _logs(logs_);
        r.logs = logs_.length;
        r.out = out;
        (r.priceBuy, r.priceSell) = _p().getPriceBand();
    }

    function _storageOf(Vm.AccountAccess[] memory accesses, address account)
        internal
        pure
        returns (Vm.AccountAccess[] memory kept_)
    {
        kept_ = new Vm.AccountAccess[](accesses.length);
        for (uint256 i; i < accesses.length; ++i) {
            Vm.StorageAccess[] memory all = accesses[i].storageAccesses;
            uint256 n;
            for (uint256 j; j < all.length; ++j) {
                if (all[j].account == account) ++n;
            }
            kept_[i].storageAccesses = new Vm.StorageAccess[](n);
            n = 0;
            for (uint256 j; j < all.length; ++j) {
                if (all[j].account == account) kept_[i].storageAccesses[n++] = all[j];
            }
        }
    }

    function _routerRun(
        bool isToken0Out,
        uint128 amountIn,
        uint128 amountOut,
        bool exactOut,
        uint256 hints,
        bool hinted
    ) internal returns (Run memory r_) {
        (r_,) = _routerRunLogged(isToken0Out, amountIn, amountOut, exactOut, hints, hinted);
    }

    function _routerRunLogged(
        bool isToken0Out,
        uint128 amountIn,
        uint128 amountOut,
        bool exactOut,
        uint256 hints,
        bool hinted
    ) internal returns (Run memory r_, Vm.Log[] memory logs_) {
        {
            MockERC20Flex tin = _tokenIn(isToken0Out);
            tin.mint(taker, amountIn);
            vm.prank(taker);
            tin.approve(address(router), type(uint256).max);
        }
        (bytes memory commands, bytes[] memory inputs) =
            _routerCall(isToken0Out, amountIn, amountOut, exactOut, hints, hinted);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        uint256 before = tout.balanceOf(taker);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(taker);
        try router.execute(commands, inputs) {
            r_.ok = true;
        } catch (bytes memory reason) {
            r_.ret = reason;
        }
        logs_ = _close(r_, tout.balanceOf(taker) - before);
    }

    function _routerCall(
        bool isToken0Out,
        uint128 amountIn,
        uint128 amountOut,
        bool exactOut,
        uint256 hints,
        bool hinted
    ) internal view returns (bytes memory commands_, bytes[] memory inputs_) {
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(_tokenIn(isToken0Out)), address(pair), address(_tokenOut(isToken0Out)));
        bytes memory head = abi.encode(
            uint256(amountIn), amountOut, path, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
        );
        uint256 command = exactOut
            ? (hinted ? Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED : Commands.UNIPOOL_SWAP_EXACT_OUT)
            : (hinted ? Commands.UNIPOOL_SWAP_EXACT_IN_HINTED : Commands.UNIPOOL_SWAP_EXACT_IN);
        commands_ = abi.encodePacked(bytes1(uint8(command)));
        inputs_ = new bytes[](1);
        inputs_[0] = hinted ? abi.encodePacked(head, hints) : head;
    }

    function _logs(Vm.Log[] memory logs) internal view returns (bytes32 h_, uint256 fills_) {
        h_ = logsHash(logs);
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(pair) && logs[i].topics.length != 0
                    && logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector
            ) ++fills_;
        }
    }

    function _assertSameRun(Run memory a, Run memory b, string memory what) internal pure {
        assertEq(b.ok, a.ok, string.concat(what, ": lands exactly when the unhinted swap does"));
        assertEq(b.ret, a.ret, string.concat(what, ": the same revert"));
        assertEq(b.out, a.out, string.concat(what, ": the same output"));
        assertEq(b.writes, a.writes, string.concat(what, ": the same number of storage slots changed"));
        assertEq(b.state, a.state, string.concat(what, ": the same storage, every account and slot"));
        assertEq(b.logs, a.logs, string.concat(what, ": the same number of logs"));
        assertEq(b.events, a.events, string.concat(what, ": the same logs, in the same order"));
        assertEq(b.priceBuy, a.priceBuy, string.concat(what, ": the same band (buy)"));
        assertEq(b.priceSell, a.priceSell, string.concat(what, ": the same band (sell)"));
    }

    function _hints(uint256 k, uint256 crossed) internal pure returns (uint256[16] memory v_) {
        v_ = [
            k,
            k + 1,
            k >= 1 ? k - 1 : 0,
            k + 2,
            k >= 2 ? k - 2 : 0,
            k + 5,
            k >= 5 ? k - 5 : 0,
            k + 10,
            k >= 10 ? k - 10 : 0,
            k + 20,
            k >= 20 ? k - 20 : 0,
            0,
            1,
            64,
            65_535,
            crossed
        ];
    }

    function _assertHintsBookTheSwap(
        bool isToken0Out,
        uint128 amountIn,
        uint256 kStar,
        uint256 crossed,
        string memory what
    ) internal returns (Run memory unhinted_) {
        uint256 snap = vm.snapshotState();
        unhinted_ = this.recordSwap(isToken0Out, amountIn, 0, false, 0);
        if (unhinted_.ok) _check(string.concat(what, " unhinted"));
        vm.revertToState(snap);
        uint256[16] memory v = _hints(kStar, crossed);
        for (uint256 i; i < v.length; ++i) {
            uint16 hint = uint16(FixedPointMathLib.min(v[i], type(uint16).max));
            Run memory h = this.recordSwap(isToken0Out, amountIn, 0, true, hint);
            string memory label = string.concat(what, " hint ", vm.toString(hint));
            _assertSameRun(unhinted_, h, label);
            if (h.ok) {
                assertEq(h.returned, h.out, string.concat(label, ": returns what it delivers"));
                _check(label);
            }
            console2.log(string.concat("IDENTITY|", label));
            vm.revertToState(snap);
        }
    }

    function _assertStaleHintBooksTheSwap(bool isToken0Out, uint128 amountIn, uint16 staleHint, string memory what)
        internal
    {
        uint256 snap = vm.snapshotState();
        Run memory u = this.recordSwap(isToken0Out, amountIn, 0, false, 0);
        if (u.ok) _check(string.concat(what, " unhinted"));
        vm.revertToState(snap);
        Run memory h = this.recordSwap(isToken0Out, amountIn, 0, true, staleHint);
        _assertSameRun(u, h, what);
        if (h.ok) _check(what);
        console2.log(string.concat("IDENTITY|", what));
        vm.revertToState(snap);
        uint16 fresh = _plan(isToken0Out, amountIn);
        h = this.recordSwap(isToken0Out, amountIn, 0, true, fresh);
        _assertSameRun(u, h, string.concat(what, " fresh hint"));
        console2.log(string.concat("IDENTITY|", what, " fresh hint"));
        vm.revertToState(snap);
    }
}
