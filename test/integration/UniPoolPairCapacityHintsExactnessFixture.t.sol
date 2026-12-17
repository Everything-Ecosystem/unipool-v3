// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    LoanId,
    LoanParams,
    MoveLoanTickParams,
    OrderPlacement,
    PairCreationConfig,
    RepayParams,
    SwapParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { MAX_A, MAX_GAMMA_SMALL } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { CapacityHintForge as Forge } from "../utils/CapacityHintForge.sol";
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
import { deployRouter } from "../utils/RouterProxy.sol";
import { logsHash, netStorageWrites } from "../utils/StateDiff.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { MockAggregator, MockPermit2 } from "./UniPoolRouter/utils/Mocks.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPairViews;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

contract CapacityHintActor {
    function approve(MockERC20Flex token, address spender) external {
        token.approve(spender, type(uint256).max);
    }

    function run(
        IUniPoolCapacityModelCurve model,
        address pair,
        IUniPoolCapacityModelCurve.CapacityHint[] calldata hints,
        bytes calldata data
    ) external returns (bytes memory ret_) {
        if (hints.length != 0) model.setCapacityHints(pair, hints);
        bool ok;
        (ok, ret_) = pair.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret_, 32), mload(ret_))
            }
        }
    }
}

abstract contract UniPoolPairCapacityHintsExactnessFixture is Test, BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    uint8 internal constant K_BORROW = 1;
    uint8 internal constant K_MULTI = 2;
    uint8 internal constant K_MOVE = 3;
    uint8 internal constant K_ORDER = 4;
    uint8 internal constant K_ORDERS = 5;

    uint256 internal constant E_NONE = 0;
    uint256 internal constant E_T1 = 1;
    uint256 internal constant E_T12 = 2;
    uint256 internal constant E_T60 = 3;
    uint256 internal constant E_SW01_IN0 = 4;
    uint256 internal constant E_SW01_IN1 = 5;
    uint256 internal constant E_SW1_IN0 = 6;
    uint256 internal constant E_SW1_IN1 = 7;
    uint256 internal constant E_WALL_IN0 = 8;
    uint256 internal constant E_WALL_IN1 = 9;
    uint256 internal constant E_SAME_TICK = 10;
    uint256 internal constant E_SAME_RANGE = 11;
    uint256 internal constant E_LEND = 12;
    uint256 internal constant E_UNLEND = 13;
    uint256 internal constant E_REPAY = 14;
    uint256 internal constant E_LIQ = 15;
    uint256 internal constant E_RAMP_A = 16;
    uint256 internal constant E_RAMP_GAMMA = 17;
    uint256 internal constant E_T1H = 18;
    uint256 internal constant E_T1D = 19;
    uint256 internal constant E_REPEG = 20;

    bytes internal constant SPY_CODE = hex"366000600037366000fd";

    struct Out {
        bool ok;
        bytes ret;
        bytes32 logs;
        uint256 nLogs;
        bytes32 writes;
        uint256 nWrites;
        bytes32 digest;
        bool liquidated;
        uint256 gas;
    }

    struct Path {
        uint8 kind;
        bool isToken0;
        int24[] ticks;
        LoanId moved;
        bool pushToken0In;
        string label;
    }

    struct Tally {
        uint256 identities;
        uint256 served;
        uint256 booked;
        uint256 refused;
        uint256 liquidations;
        uint256 repegs;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);
    address internal maker = address(0x1A4E);
    address internal lender = address(0x1E1D);
    address internal other = address(0x0B0B2);

    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    UniPoolRouter internal router;
    MockPermit2 internal permit2;
    IUniPoolCapacityModelCurve internal model;
    CapacityHintActor internal actor;
    TickGrid internal grid;
    LoanId internal seasonLoan0;
    LoanId internal seasonLoan1;
    LoanId internal victim;
    Tally internal tally;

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
        token0 = new MockERC20Flex("Mock A", "MCKA", _decimals0());
        token1 = new MockERC20Flex("Mock B", "MCKB", _decimals1());
        while (address(token1) < address(token0)) {
            token1 = new MockERC20Flex("Mock B", "MCKB", _decimals1());
        }
        uint128 g0 = uint128(2_000_000 * _u(true));
        uint128 g1 = uint128(1_000_000 * _u(false));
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
        model = IUniPoolCapacityModelCurve(address(p.getCapacityModel()));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        factory.setSwapPriceToleranceBps(type(uint16).max, _one());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _one());
        permit2 = new MockPermit2();
        router = deployRouter(
            owner,
            address(factory),
            address(permit2),
            address(new WETH9()),
            address(new MockAggregator()),
            address(0),
            address(0)
        );
        actor = new CapacityHintActor();
        _fund();
        _season();
    }

    function _decimals0() internal pure virtual returns (uint8 decimals_) {
        decimals_ = 18;
    }

    function _decimals1() internal pure virtual returns (uint8 decimals_) {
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

    function _span() internal pure virtual returns (int24 span_) {
        span_ = 1;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? token0 : token1));
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _one() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _u(bool isToken0) internal view returns (uint256 unit_) {
        unit_ = uint256(10) ** (isToken0 ? _decimals0() : _decimals1());
    }

    function _token(bool isToken0) internal view returns (MockERC20Flex token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _fund() internal {
        address[7] memory who = [taker, borrower, maker, lender, other, lp, address(actor)];
        for (uint256 i; i < who.length; ++i) {
            token0.mint(who[i], 1e15 * _u(true));
            token1.mint(who[i], 1e15 * _u(false));
            if (who[i] == address(actor)) {
                actor.approve(token0, address(pair));
                actor.approve(token1, address(pair));
                continue;
            }
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            token0.approve(address(router), type(uint256).max);
            token1.approve(address(router), type(uint256).max);
            token0.approve(address(permit2), type(uint256).max);
            token1.approve(address(permit2), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _season() internal {
        factory.setMaxBorrowPerTickAndRange(20_000, 5250, _one());
        factory.setLentOrderFactor(10_000, _one());
        seasonLoan0 = _borrowAs(borrower, true, _half(true, _liqTick(true, 70)) / 2, _liqTick(true, 70));
        seasonLoan1 = _borrowAs(borrower, false, _half(false, _liqTick(false, 70)) / 2, _liqTick(false, 70));
        vm.startPrank(lender);
        pair.lendAssets(true, uint128(50_000 * _u(true)), address(0));
        pair.lendAssets(false, uint128(25_000 * _u(false)), address(0));
        vm.stopPrank();
        _warp(1 days);
        _swap(uint128(5000 * _u(false)), true);
        _swap(uint128(10_000 * _u(true)), false);
        _warp(1 hours);
        pair.updateState();
        _warp(12);
        assertGt(_p().getInterestMultiplier0(), 1e27, "the pool left genesis: interest accrued on token0");
        assertGt(_p().getInterestMultiplier1(), 1e27, "and on token1");
        _check("setUp");
    }

    function _half(bool isToken0, int24 tick) internal view returns (uint128 half_) {
        half_ = _maxBorrow(tick, isToken0) / 2;
    }

    function _warp(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + 1 + secs / 12);
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal returns (bool ok_) {
        vm.prank(taker);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, grid);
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

    function _liqTick(bool isToken0, int24 offset) internal returns (int24 tick_) {
        tick_ = _lendTick(isToken0) + _p().getTickBuffer() + offset * _span();
    }

    function _borrowParams(address who, bool isToken0, uint128 amount, int24 tick)
        internal
        pure
        returns (BorrowParams memory params_)
    {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: who,
            to: who,
            callbackData: ""
        });
    }

    function _borrowAs(address who, bool isToken0, uint128 amount, int24 tick) internal returns (LoanId id_) {
        vm.prank(who);
        (id_,) = pair.borrowTracked(_borrowParams(who, isToken0, amount, tick));
    }

    function _maxBorrow(int24 tick, bool isToken0) internal view returns (uint128 max_) {
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(tick, isToken0);
        max_ = uint128(FixedPointMathLib.min(onTick, inRange));
    }

    function _maxOrder(int24 tick, bool inputIsToken0) internal view returns (uint128 max_) {
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, inputIsToken0);
        max_ = uint128(FixedPointMathLib.min(onTick, inRange));
    }

    function _tail(bytes memory ret) internal pure returns (bytes memory tail_) {
        tail_ = new bytes(ret.length - 4);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = ret[i + 4];
        }
    }

    function _capture(bytes memory viewCall) internal returns (bytes memory query_) {
        bytes memory code = address(model).code;
        vm.etch(address(model), SPY_CODE);
        (bool ok, bytes memory ret) = address(pair).staticcall(viewCall);
        vm.etch(address(model), code);
        if (!ok && ret.length > 4) query_ = ret;
    }

    function _borrowQuery(int24 tick, bool isToken0)
        internal
        returns (bool found_, ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        bytes memory q = _capture(abi.encodeCall(IUniPoolPairViews.getAvailableBorrow, (tick, isToken0)));
        if (q.length == 0 || bytes4(q) != ICapacityModel.grossBorrowCapacity.selector) return (false, ctx_);
        (found_, ctx_) = (true, abi.decode(_tail(q), (ICapacityModel.BorrowCapacityContext)));
    }

    function _orderQuery(int24 tick, bool inputIsToken0)
        internal
        returns (bool found_, ICapacityModel.OrderCapacityContext memory ctx_)
    {
        bytes memory q = _capture(abi.encodeCall(IUniPoolPairViews.getAvailableLentOrder, (tick, inputIsToken0)));
        if (q.length == 0 || bytes4(q) != ICapacityModel.grossOrderCapacity.selector) return (false, ctx_);
        (found_, ctx_) = (true, abi.decode(_tail(q), (ICapacityModel.OrderCapacityContext)));
    }

    function _legsFor(Path memory path, uint256 i, uint256 family) internal returns (uint256 legs_) {
        bool isOrder = path.kind == K_ORDER || path.kind == K_ORDERS;
        if (isOrder) {
            (bool found, ICapacityModel.OrderCapacityContext memory ctx) = _orderQuery(path.ticks[i], path.isToken0);
            if (!found) return 0;
            legs_ = _orderFamily(ctx, family);
        } else {
            (bool found, ICapacityModel.BorrowCapacityContext memory ctx) = _borrowQuery(path.ticks[i], path.isToken0);
            if (!found) return 0;
            legs_ = _borrowFamily(ctx, family);
        }
    }

    uint256 internal constant F_FRESH = 0;
    uint256 internal constant F_EDGE = 1;
    uint256 internal constant F_OUTER = 2;
    uint256 internal constant F_CENTRE = 3;

    function _borrowFamily(ICapacityModel.BorrowCapacityContext memory ctx, uint256 family)
        internal
        view
        returns (uint256 legs_)
    {
        try model.curveBorrowHints(ctx) returns (uint256 h) {
            legs_ = h;
        } catch {
            return 0;
        }
        if (family == F_EDGE) legs_ = _forgeBorrow(ctx, legs_);
        else if (family == F_OUTER) legs_ = Forge.borrowWindowLegs(ctx, Forge.OUTER_EDGE);
        else if (family == F_CENTRE) legs_ = Forge.borrowWindowLegs(ctx, Forge.CENTRE);
    }

    function _orderFamily(ICapacityModel.OrderCapacityContext memory ctx, uint256 family)
        internal
        view
        returns (uint256 legs_)
    {
        try model.curveOrderHints(ctx) returns (uint256 h) {
            legs_ = h;
        } catch {
            return 0;
        }
        if (family == F_EDGE) legs_ = _forgeOrder(ctx, legs_);
        else if (family == F_OUTER) legs_ = Forge.orderWindowLegs(ctx, Forge.OUTER_EDGE);
        else if (family == F_CENTRE) legs_ = Forge.orderWindowLegs(ctx, Forge.CENTRE);
    }

    function _forgeBorrow(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (uint256 forged_)
    {
        forged_ = Forge.forgedBorrowLegs(model, ctx, legs);
    }

    function _forgeOrder(ICapacityModel.OrderCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (uint256 forged_)
    {
        forged_ = Forge.forgedOrderLegs(model, ctx, legs);
    }

    function _hints(Path memory path, uint256 family)
        internal
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](path.ticks.length);
        bool isOrder = path.kind == K_ORDER || path.kind == K_ORDERS;
        for (uint256 i; i < path.ticks.length; ++i) {
            hints_[i] = IUniPoolCapacityModelCurve.CapacityHint({
                isOrder: isOrder, isToken0: path.isToken0, tick: path.ticks[i], legs: _legsFor(path, i, family)
            });
        }
    }

    function _garbage(Path memory path) internal pure returns (IUniPoolCapacityModelCurve.CapacityHint[] memory h_) {
        h_ = new IUniPoolCapacityModelCurve.CapacityHint[](path.ticks.length);
        bool isOrder = path.kind == K_ORDER || path.kind == K_ORDERS;
        for (uint256 i; i < path.ticks.length; ++i) {
            h_[i] = IUniPoolCapacityModelCurve.CapacityHint({
                isOrder: isOrder,
                isToken0: path.isToken0,
                tick: path.ticks[i],
                legs: uint256(keccak256(abi.encode("garbage", path.ticks[i])))
            });
        }
    }

    function _misassigned(Path memory path) internal returns (IUniPoolCapacityModelCurve.CapacityHint[] memory h_) {
        Path memory shifted = path;
        int24[] memory ticks = new int24[](path.ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            ticks[i] = path.ticks[i] + 1;
        }
        shifted = Path({
            kind: path.kind,
            isToken0: path.isToken0,
            ticks: ticks,
            moved: path.moved,
            pushToken0In: path.pushToken0In,
            label: path.label
        });
        h_ = _hints(shifted, F_FRESH);
        for (uint256 i; i < h_.length; ++i) {
            h_[i].tick = path.ticks[i];
        }
    }

    function _stateBytes() internal view returns (bytes memory s_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        s_ = abi.encode(pair.ledger0(), pair.ledger1(), r0, r1);
        s_ = abi.encode(s_, token0.balanceOf(address(pair)), token1.balanceOf(address(pair)));
        s_ = abi.encode(s_, token0.balanceOf(address(actor)), token1.balanceOf(address(actor)));
        s_ = abi.encode(s_, _curveBytes());
    }

    function _curveBytes() internal view returns (bytes memory s_) {
        (uint64 ann, uint64 gamma, uint256 scale, uint256 d,,) = _p().getCurveParams();
        (uint256 priceBuy, uint256 priceSell) = _p().getPriceBand();
        s_ = abi.encode(ann, gamma, scale, d, priceBuy, priceSell);
    }

    function _recordBytes(Path memory path, bool ok, bytes memory inner) internal view returns (bytes memory s_) {
        if (ok && path.kind == K_BORROW) {
            (LoanId id,) = abi.decode(inner, (LoanId, uint128));
            s_ = abi.encode(_p().getLoan(id));
        } else if (ok && path.kind == K_MULTI) {
            (LoanId[] memory ids,) = abi.decode(inner, (LoanId[], uint128));
            for (uint256 i; i < ids.length; ++i) {
                s_ = abi.encode(s_, _p().getLoan(ids[i]));
            }
        } else if (path.kind == K_MOVE) {
            s_ = abi.encode(_p().getLoan(path.moved));
        } else if (ok && path.kind == K_ORDER) {
            (uint256 orderId,) = abi.decode(inner, (uint256, uint128));
            s_ = abi.encode(_p().getOrder(orderId));
        } else if (ok && path.kind == K_ORDERS) {
            uint256 first = abi.decode(inner, (uint256));
            for (uint256 i; i < path.ticks.length; ++i) {
                s_ = abi.encode(s_, _p().getOrder(first + i));
            }
        }
    }

    function _fingerprint(Path memory path, bool ok, bytes memory inner) internal view returns (bytes32 fp_) {
        fp_ = keccak256(abi.encode(_stateBytes(), _recordBytes(path, ok, inner)));
    }

    function _sawLiquidation(Vm.Log[] memory logs) internal pure returns (bool saw_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == IUniPoolPairCore.LiquidationCommitted.selector) {
                return true;
            }
        }
    }

    function _exec(
        uint256 snap,
        Path memory path,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        bytes memory data
    ) internal returns (Out memory o_) {
        vm.revertToState(snap);
        bytes memory call = abi.encodeCall(CapacityHintActor.run, (model, address(pair), hints, data));
        vm.recordLogs();
        vm.startStateDiffRecording();
        uint256 g0 = gasleft();
        (o_.ok, o_.ret) = address(actor).call(call);
        o_.gas = g0 - gasleft();
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (o_.ok) LoanBook.ingest(LoanBook.BOOK, address(pair), logs);
        if (o_.ok) OrderBook.ingest(OrderBook.BOOK, address(pair), logs);
        (o_.writes, o_.nWrites) = netStorageWrites(accesses);
        o_.logs = logsHash(logs);
        o_.nLogs = logs.length;
        o_.liquidated = _sawLiquidation(logs);
        bytes memory inner = o_.ok ? abi.decode(o_.ret, (bytes)) : o_.ret;
        o_.digest = _fingerprint(path, o_.ok, inner);
        if (o_.ok) _check(path.label);
    }

    function _assertSame(Out memory u, Out memory h, string memory label, Tally memory t) internal {
        assertEq(h.ok, u.ok, string.concat(label, ": verdict"));
        assertEq(h.ret, u.ret, string.concat(label, ": return or revert data"));
        assertEq(h.logs, u.logs, string.concat(label, ": every log"));
        assertEq(h.nLogs, u.nLogs, string.concat(label, ": log count"));
        assertEq(h.writes, u.writes, string.concat(label, ": net storage writes"));
        assertEq(h.nWrites, u.nWrites, string.concat(label, ": slots written"));
        assertEq(h.digest, u.digest, string.concat(label, ": state, balances and records"));
        ++t.identities;
        bool served = h.gas + 40_000 < u.gas;
        if (served) ++t.served;
        console2.log(string.concat("VARIANT|", label, "|served=", served ? "1" : "0"));
    }

    struct Family {
        IUniPoolCapacityModelCurve.CapacityHint[] fresh;
        IUniPoolCapacityModelCurve.CapacityHint[] stale;
        IUniPoolCapacityModelCurve.CapacityHint[] edge;
        IUniPoolCapacityModelCurve.CapacityHint[] outer;
        IUniPoolCapacityModelCurve.CapacityHint[] centre;
        IUniPoolCapacityModelCurve.CapacityHint[] garbage;
        IUniPoolCapacityModelCurve.CapacityHint[] misassigned;
    }

    function _family(Path memory path, IUniPoolCapacityModelCurve.CapacityHint[] memory stale, bool forged)
        internal
        returns (Family memory f_)
    {
        f_.fresh = _hints(path, F_FRESH);
        f_.stale = stale;
        f_.garbage = _garbage(path);
        f_.misassigned = _misassigned(path);
        if (forged) {
            f_.edge = _hints(path, F_EDGE);
            f_.outer = _hints(path, F_OUTER);
            f_.centre = _hints(path, F_CENTRE);
        }
    }

    function _runAll(Scenario memory sc, bytes memory data, string memory amount) internal {
        string memory label = string.concat(sc.path.label, " / ", amount);
        Out memory u = _exec(sc.snap, sc.path, new IUniPoolCapacityModelCurve.CapacityHint[](0), data);
        if (u.ok) ++sc.t.booked;
        else ++sc.t.refused;
        if (u.liquidated) ++sc.t.liquidations;
        if (sc.e == E_LIQ && u.ok) {
            assertFalse(_p().getIsLoanActive(victim), "the door's preamble liquidated the victim");
        }
        _variant(sc, u, sc.f.fresh, data, string.concat(label, " / fresh"));
        _variant(sc, u, sc.f.stale, data, string.concat(label, " / stale"));
        _variant(sc, u, sc.f.garbage, data, string.concat(label, " / garbage"));
        _variant(sc, u, sc.f.misassigned, data, string.concat(label, " / misassigned"));
        if (sc.f.edge.length != 0) {
            _variant(sc, u, sc.f.edge, data, string.concat(label, " / forged at the verifier's edge"));
            _variant(sc, u, sc.f.outer, data, string.concat(label, " / outer edge of the window"));
            _variant(sc, u, sc.f.centre, data, string.concat(label, " / centre of the window"));
        }
        console2.log(string.concat("IDENTITY|", label, "|ok=", u.ok ? "1" : "0", "|gasU=", vm.toString(u.gas)));
        vm.revertToState(sc.snap);
    }

    function _variant(
        Scenario memory sc,
        Out memory u,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        bytes memory data,
        string memory label
    ) internal {
        _assertSame(u, _exec(sc.snap, sc.path, hints, data), label, sc.t);
    }

    function _report(string memory what) internal view {
        console2.log(
            string.concat(
                "TALLY|",
                what,
                "|identities=",
                vm.toString(tally.identities),
                "|served=",
                vm.toString(tally.served),
                "|booked=",
                vm.toString(tally.booked),
                "|refused=",
                vm.toString(tally.refused),
                "|liquidations=",
                vm.toString(tally.liquidations),
                "|repegs=",
                vm.toString(tally.repegs)
            )
        );
    }

    function _borrowData(bool isToken0, uint128 amount, int24 tick) internal view returns (bytes memory) {
        return abi.encodeWithSignature(
            "borrow((bool,(uint128,int24,uint128),address,address,bytes))",
            _borrowParams(address(actor), isToken0, amount, tick)
        );
    }

    function _multiData(bool isToken0, uint128[] memory amounts, int24[] memory ticks)
        internal
        view
        returns (bytes memory)
    {
        LoanParams[] memory loans = new LoanParams[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            loans[i] =
                LoanParams({ amountOut: amounts[i], liquidationTick: ticks[i], maxCollateralIn: type(uint128).max });
        }
        return abi.encodeWithSignature(
            "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
            BorrowMultipleParams({
                isToken0: isToken0, loanParams: loans, owner: address(actor), to: address(actor), callbackData: ""
            })
        );
    }

    function _moveData(LoanId id, int24 tick) internal view returns (bytes memory) {
        return abi.encodeCall(
            IUniPoolPairCore.moveLoanTick,
            (
                MoveLoanTickParams({
                    loanId: id, tick: tick, maxCollateralIn: type(uint128).max, to: address(actor), callbackData: ""
                }),
                LoanBook.batchOf(address(pair), id)
            )
        );
    }

    function _orderData(bool inputIsToken0, int24 tick, uint128 amount) internal pure returns (bytes memory) {
        return abi.encodeCall(IUniPoolPairCore.placeOrder, (inputIsToken0, tick, amount, true, address(0)));
    }

    function _ordersData(bool inputIsToken0, int24[] memory ticks, uint128[] memory amounts)
        internal
        pure
        returns (bytes memory)
    {
        OrderPlacement[] memory orders = new OrderPlacement[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            orders[i] = OrderPlacement({
                isLiquidity: false,
                inputIsToken0: inputIsToken0,
                isLent: true,
                tick: ticks[i],
                inputAmount: amounts[i],
                amount0Max: 0,
                amount1Max: 0,
                minShares: 0
            });
        }
        return abi.encodeCall(IUniPoolPairCore.placeOrders, (orders, address(0)));
    }

    function _prep(uint256 e, Path memory path) internal {
        if (e == E_WALL_IN0) {
            int24 above = _spotTick() + 2 * _span();
            vm.prank(maker);
            pair.placeOrderTracked(false, above, uint128(3000 * _u(false)), false, address(0));
        } else if (e == E_WALL_IN1) {
            int24 below = _spotTick() - 2 * _span();
            vm.prank(maker);
            pair.placeOrderTracked(true, below, uint128(6000 * _u(true)), false, address(0));
        } else if (e == E_RAMP_A || e == E_RAMP_GAMMA) {
            (uint64 ann, uint64 gamma,,,,) = _p().getCurveParams();
            uint64 futureAnn = e == E_RAMP_GAMMA ? ann : (ann * 2 <= MAX_A ? ann * 2 : ann / 2);
            uint64 futureGamma = e == E_RAMP_A ? gamma : (gamma * 2 <= MAX_GAMMA_SMALL ? gamma * 2 : gamma / 2);
            factory.rampAGamma(futureAnn, futureGamma, uint64(vm.getBlockTimestamp() + 1 days), _one());
            _warp(1 hours);
        } else if (e == E_LIQ) {
            bool victimIsToken0 = !path.pushToken0In;
            int24 tick = _liqTick(victimIsToken0, 1);
            victim = _borrowAs(other, victimIsToken0, _half(victimIsToken0, tick), tick);
        }
    }

    function _push(bool token0In, uint256 share) internal returns (bool ok_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        ok_ = token0In ? _swap(uint128(r0 * share / 1000), false) : _swap(uint128(r1 * share / 1000), true);
    }

    function _apply(uint256 e, Path memory path, uint128 m0) internal {
        if (e == E_T1) _warp(1);
        else if (e == E_T12 || e == E_RAMP_A || e == E_RAMP_GAMMA) _warp(12);
        else if (e == E_T60) _warp(60);
        else if (e == E_SW01_IN0) _push(true, 1);
        else if (e == E_SW01_IN1) _push(false, 1);
        else if (e == E_SW1_IN0 || e == E_WALL_IN0) _push(true, 10);
        else if (e == E_SW1_IN1 || e == E_WALL_IN1) _push(false, 10);
        else if (e == E_SAME_TICK || e == E_SAME_RANGE) _another(e, path, m0);
        else if (e == E_LEND) _lend(path.isToken0, true);
        else if (e == E_UNLEND) _lend(path.isToken0, false);
        else if (e == E_REPAY) _repay(path.isToken0 ? seasonLoan0 : seasonLoan1);
        else if (e == E_LIQ) _dueVictim(path);
        else if (e == E_T1H) _warp(1 hours);
        else if (e == E_T1D) _warp(1 days);
        else if (e == E_REPEG) _repeg(path);
    }

    function _another(uint256 e, Path memory path, uint128 m0) internal {
        int24 tick = e == E_SAME_TICK ? path.ticks[0] : _rangeNeighbour(path.ticks[0]);
        uint128 amount = m0 * 3 / 10;
        if (amount == 0) return;
        if (path.kind == K_ORDER || path.kind == K_ORDERS) {
            vm.prank(maker);
            try pair.placeOrder(path.isToken0, tick, amount, true, address(0)) returns (
                uint256, uint128, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            } catch { }
        } else {
            vm.prank(other);
            try pair.borrow(_borrowParams(other, path.isToken0, amount, tick)) returns (
                LoanId, uint128, bytes memory lbBatch1
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            } catch { }
        }
    }

    function _rangeNeighbour(int24 tick) internal view returns (int24 neighbour_) {
        (int24 lower, int24 upper) = _rangeOf(tick);
        neighbour_ = tick + 1 < upper ? tick + 1 : (tick - 1 >= lower ? tick - 1 : tick);
    }

    function _rangeOf(int24 tick) internal view returns (int24 lower_, int24 upper_) {
        (,,, uint16 rangeSize) = _p().getTickGrid();
        int24 size = int24(uint24(rangeSize));
        lower_ = tick >= 0 ? tick - tick % size : tick - ((tick % size) + size) % size;
        upper_ = lower_ + size;
    }

    function _lend(bool isToken0, bool lend) internal {
        vm.prank(lender);
        if (lend) pair.lendAssets(isToken0, uint128(50_000 * _u(isToken0)), address(0));
        else pair.unlendAssets(isToken0, uint128(20_000 * _u(isToken0)), lender);
    }

    function _repay(LoanId id) internal {
        RepayParams memory rp;
        rp.loanId = id;
        rp.amount = _p().getLoan(id).amount;
        rp.deadline = uint40(vm.getBlockTimestamp() + 1);
        vm.prank(borrower);
        pair.repay(rp);
    }

    function _probeLiquidates() internal returns (bool due_) {
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        try pair.liquidate() {
            due_ = !_p().getIsLoanActive(victim) && _sawLiquidation(vm.getRecordedLogs());
        } catch { }
        vm.revertToState(snap);
    }

    function _dueVictim(Path memory path) internal {
        assertTrue(_p().getIsLoanActive(victim), "the victim is live before the move");
        for (uint256 i; i < 8; ++i) {
            _push(path.pushToken0In, 60);
            _warp(600);
            if (_probeLiquidates()) return;
        }
        revert("the victim never became due");
    }

    function _repeg(Path memory path) internal {
        (,, uint256 scaleBefore,,,) = _p().getCurveParams();
        for (uint256 i; i < 6; ++i) {
            _push(path.pushToken0In, 20);
            _warp(1 days);
            (bool available,,,,,,) = _p().previewRepeg();
            if (!available) continue;
            bool[] memory committed = factory.forceRepeg(_one());
            (,, uint256 scaleAfter,,,) = _p().getCurveParams();
            assertTrue(committed[0], "the repeg committed");
            assertNotEq(scaleAfter, scaleBefore, "and moved the price scale");
            return;
        }
        revert("no repeg step became available");
    }

    function _eventName(uint256 e) internal pure returns (string memory name_) {
        string[21] memory names = [
            "none",
            "+1 s",
            "+12 s (band decay)",
            "+60 s",
            "swap 0.1 % token0 in",
            "swap 0.1 % token1 in",
            "swap 1 % token0 in",
            "swap 1 % token1 in",
            "wall crossing token0 in",
            "wall crossing token1 in",
            "another actor, same tick",
            "another actor, same range",
            "lend",
            "unlend",
            "repay",
            "liquidation in the door's preamble",
            "A ramp",
            "gamma ramp",
            "+1 h",
            "+1 day",
            "committed repeg"
        ];
        name_ = names[e];
    }

    function _path(uint8 kind, bool isToken0, int24[] memory ticks, string memory what, uint256 e)
        internal
        pure
        returns (Path memory path_)
    {
        path_ = Path({
            kind: kind,
            isToken0: isToken0,
            ticks: ticks,
            moved: LoanId.wrap(0),
            pushToken0In: isToken0,
            label: string.concat(what, " / ", _eventName(e))
        });
    }

    function _single(int24 tick) internal pure returns (int24[] memory ticks_) {
        ticks_ = new int24[](1);
        ticks_[0] = tick;
    }

    function _frontTicks(int24 first, uint256 n) internal pure returns (int24[] memory ticks_) {
        ticks_ = new int24[](n);
        for (uint256 i; i < n; ++i) {
            ticks_[i] = first + int24(int256((i / 3) * 10 + (i % 3)));
        }
    }

    struct Scenario {
        Path path;
        Family f;
        Tally t;
        uint256 e;
        uint256 base;
        uint256 snap;
        uint128 m0;
        uint128 m1;
    }

    function _open(uint8 kind, bool isToken0, string memory what, uint256 e) internal returns (Scenario memory sc_) {
        sc_.base = vm.snapshotState();
        sc_.e = e;
        sc_.path = _path(kind, isToken0, new int24[](0), what, e);
        _prep(e, sc_.path);
    }

    function _between(Scenario memory sc, bool forged) internal {
        IUniPoolCapacityModelCurve.CapacityHint[] memory stale = _hints(sc.path, F_FRESH);
        _apply(sc.e, sc.path, sc.m0);
        if (sc.e == E_REPEG) sc.t.repegs = 1;
        sc.f = _family(sc.path, stale, forged);
    }

    function _arm(Scenario memory sc) internal {
        sc.snap = vm.snapshotState();
    }

    function _close(Scenario memory sc) internal {
        if (sc.e == E_LIQ) assertGt(sc.t.liquidations, 0, "the door's own preamble liquidated the victim");
        vm.revertToState(sc.base);
        tally.identities += sc.t.identities;
        tally.served += sc.t.served;
        tally.booked += sc.t.booked;
        tally.refused += sc.t.refused;
        tally.liquidations += sc.t.liquidations;
        tally.repegs += sc.t.repegs;
    }

    function _run(Scenario memory sc, bytes memory data, string memory amount) internal {
        _runAll(sc, data, amount);
    }

    function _matrixBorrow(bool isToken0, int24 offset, uint256 e, string memory what) internal {
        Scenario memory sc = _open(K_BORROW, isToken0, what, e);
        int24 tick = _liqTick(isToken0, offset);
        sc.path.ticks = _single(tick);
        sc.m0 = _maxBorrow(tick, isToken0);
        _between(sc, true);
        sc.m1 = _maxBorrow(tick, isToken0);
        _arm(sc);
        _run(sc, _borrowData(isToken0, sc.m1, tick), "max at execution");
        _run(sc, _borrowData(isToken0, sc.m1 + 1, tick), "max at execution + 1");
        _run(sc, _borrowData(isToken0, sc.m0, tick), "max as quoted");
        _run(sc, _borrowData(isToken0, sc.m0 / 2, tick), "half");
        _close(sc);
    }

    function _sequentialMaxes(int24[] memory ticks, bool isToken0) internal returns (uint128[] memory maxes_) {
        uint256 snap = vm.snapshotState();
        maxes_ = new uint128[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            maxes_[i] = _maxBorrow(ticks[i], isToken0);
            if (maxes_[i] == 0) continue;
            vm.prank(other);
            try pair.borrow(_borrowParams(other, isToken0, maxes_[i], ticks[i])) returns (
                LoanId, uint128, bytes memory lbBatch2
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            } catch { }
        }
        vm.revertToState(snap);
    }

    function _scaled(uint128[] memory amounts, uint256 num, uint256 den) internal pure returns (uint128[] memory out_) {
        out_ = new uint128[](amounts.length);
        for (uint256 i; i < amounts.length; ++i) {
            out_[i] = uint128(uint256(amounts[i]) * num / den);
        }
    }

    function _matrixMulti(uint256 n, uint256 e, string memory what) internal {
        Scenario memory sc = _open(K_MULTI, true, what, e);
        sc.path.ticks = _frontTicks(_liqTick(true, 20), n);
        uint128[] memory quoted = _sequentialMaxes(sc.path.ticks, true);
        sc.m0 = quoted[0];
        _between(sc, false);
        uint128[] memory maxes = _sequentialMaxes(sc.path.ticks, true);
        _arm(sc);
        _run(sc, _multiData(true, maxes, sc.path.ticks), "every leg at its max at execution");
        _run(sc, _multiData(true, quoted, sc.path.ticks), "every leg at its max as quoted");
        _run(sc, _multiData(true, _scaled(maxes, 1001, 1000), sc.path.ticks), "every leg 0.1 % over");
        _run(sc, _multiData(true, _scaled(quoted, 1, 4), sc.path.ticks), "every leg at a quarter");
        _close(sc);
    }

    function _matrixMove(int24 fromOffset, int24 toOffset, bool nearMax, uint256 e, string memory what) internal {
        Scenario memory sc = _open(K_MOVE, true, what, e);
        int24 from = _liqTick(true, fromOffset);
        int24 to = _liqTick(true, toOffset);
        sc.m0 = _maxBorrow(to, true);
        uint128 mFrom = _maxBorrow(from, true);
        uint128 amount = nearMax ? sc.m0 : uint128(FixedPointMathLib.min(sc.m0, mFrom)) / 2;
        if (amount == 0 || amount > mFrom) {
            console2.log("MOVE SKIPPED (the source cannot hold the amount)", sc.path.label);
            vm.revertToState(sc.base);
            return;
        }
        sc.path.moved = _borrowAs(address(actor), true, amount, from);
        sc.path.ticks = _single(to);
        _between(sc, true);
        _arm(sc);
        _run(sc, _moveData(sc.path.moved, to), nearMax ? "at the destination's max" : "half");
        _close(sc);
    }

    function _matrixOrder(bool inputIsToken0, int24 distance, uint256 e, string memory what) internal {
        Scenario memory sc = _open(K_ORDER, inputIsToken0, what, e);
        int24 tick = inputIsToken0 ? _spotTick() - distance * _span() : _spotTick() + distance * _span();
        sc.path.ticks = _single(tick);
        sc.m0 = _maxOrder(tick, inputIsToken0);
        _between(sc, true);
        sc.m1 = _maxOrder(tick, inputIsToken0);
        _arm(sc);
        _run(sc, _orderData(inputIsToken0, tick, sc.m1), "max at execution");
        _run(sc, _orderData(inputIsToken0, tick, sc.m1 + sc.m1 / 1000 + 1), "a notch over the max");
        _run(sc, _orderData(inputIsToken0, tick, sc.m0), "max as quoted");
        _run(sc, _orderData(inputIsToken0, tick, sc.m0 / 2), "half");
        _close(sc);
    }

    function _orderTicks(bool inputIsToken0) internal view returns (int24[] memory ticks_) {
        int24 spot = _spotTick();
        int24 sign = inputIsToken0 ? int24(-1) : int24(1);
        ticks_ = new int24[](3);
        ticks_[0] = spot + sign * 3 * _span();
        ticks_[1] = spot + sign * 4 * _span();
        ticks_[2] = spot + sign * 14 * _span();
    }

    function _matrixOrders(bool inputIsToken0, uint256 e, string memory what) internal {
        Scenario memory sc = _open(K_ORDERS, inputIsToken0, what, e);
        sc.path.ticks = _orderTicks(inputIsToken0);
        uint128[] memory quoted = new uint128[](3);
        for (uint256 i; i < 3; ++i) {
            quoted[i] = _maxOrder(sc.path.ticks[i], inputIsToken0) / 3;
        }
        sc.m0 = quoted[0];
        _between(sc, false);
        _arm(sc);
        _run(sc, _ordersData(inputIsToken0, sc.path.ticks, quoted), "a third of each max");
        _run(sc, _ordersData(inputIsToken0, sc.path.ticks, _scaled(quoted, 3, 1)), "each max as quoted");
        _close(sc);
    }
}
