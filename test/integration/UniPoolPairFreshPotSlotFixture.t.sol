// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { CommonBase } from "forge-std/Base.sol";
import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    ExecBucket,
    FillTickParams,
    Order,
    OrderFilledData,
    OrderValue,
    PairCreationConfig,
    SwapParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    A_MULTIPLIER,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import { FreshPotSlotHarness, deployFreshPotSlotHarness } from "../harness/FreshPotSlotHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract FreshPotSlotHandler is CommonBase {
    struct Book {
        uint256[2] deposited;
        uint256[2] paid;
        uint256[2] filled;
        uint256[2] proceeds;
        uint256 touches;
    }

    FreshPotSlotHarness internal immutable PAIR;
    MockERC20Flex internal immutable TOKEN0;
    MockERC20Flex internal immutable TOKEN1;
    int24 internal immutable CENTER;
    int24 internal constant WINDOW = 3;

    address[3] internal actors = [address(0xA1), address(0xB2), address(0xC3)];
    uint256[] internal orderIds;
    Book[7] internal books;

    uint256 public calls;
    uint256 public freshBookings;
    uint256 public freshDrains;
    uint256 public freshMaterializations;
    uint256 public dirtyDrains;
    uint256 public drainedReopens;
    uint256 public quotedExits;

    constructor(FreshPotSlotHarness pair, MockERC20Flex token0, MockERC20Flex token1, int24 center) {
        (PAIR, TOKEN0, TOKEN1, CENTER) = (pair, token0, token1, center);
        for (uint256 i; i < actors.length; i++) {
            vm.startPrank(actors[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function deposit(uint256 seed) public {
        bool isToken0 = seed % 2 == 0;
        uint128 amount = _amount(seed >> 8, isToken0);
        _deposit(seed >> 4, _restingTick(seed >> 40, isToken0), isToken0 ? amount : 0, isToken0 ? 0 : amount);
    }

    function depositBoth(uint256 seed) public {
        _deposit(seed >> 4, _tick(seed >> 40), _amount(seed >> 8, true), _amount(seed >> 80, false));
    }

    function place(uint256 seed) public {
        bool isToken0 = seed % 2 == 0;
        int24 tick = _restingTick(seed >> 40, isToken0);
        (bool ok, bytes memory ret) = _as(
            actors[(seed >> 4) % actors.length],
            abi.encodeCall(
                IUniPoolPairCore.placeOrder, (isToken0, tick, _amount(seed >> 8, isToken0), false, address(0))
            ),
            true
        );
        if (!ok) return;
        (uint256 id, uint128 escrowed) = abi.decode(ret, (uint256, uint128));
        orderIds.push(id);
        Book storage book = books[_index(tick)];
        book.deposited[isToken0 ? 0 : 1] += escrowed;
        book.touches++;
    }

    function fill(uint256 seed) public {
        bool isToken0Out = seed % 2 == 0;
        uint128 amountIn = _amount(seed >> 8, !isToken0Out);
        if ((seed >> 2) % 3 == 0) amountIn /= 40;
        address actor = actors[(seed >> 4) % actors.length];
        vm.recordLogs();
        (bool ok,) = _as(
            actor,
            abi.encodeCall(
                IUniPoolPairCore.fillTick,
                (FillTickParams({
                        isToken0Out: isToken0Out, tick: _tick(seed >> 40), amountIn: amountIn, amountOut: 0, to: actor
                    }))
            ),
            true
        );
        _bookFills(ok);
    }

    function swap(uint256 seed) public {
        bool isToken0Out = seed % 2 == 0;
        address actor = actors[(seed >> 4) % actors.length];
        vm.recordLogs();
        (bool ok,) = _as(
            actor,
            abi.encodeWithSignature(
                "swap((uint128,uint128,bool,address,bytes))",
                SwapParams({
                    amountIn: _amount(seed >> 8, !isToken0Out),
                    amountOut: 0,
                    isToken0Out: isToken0Out,
                    to: actor,
                    callBackData: ""
                })
            ),
            true
        );
        _bookFills(ok);
    }

    function close(uint256 seed) public {
        _close(actors[(seed >> 4) % actors.length], _tick(seed >> 40), seed % 3 == 0 ? 1e18 : 1 + (seed >> 8) % 1e18);
    }

    function exitOrder(uint256 seed) public {
        if (orderIds.length == 0) return;
        _exitOrder(orderIds[seed % orderIds.length], (seed >> 8) % 2 == 0);
    }

    function warp(uint256 seed) public {
        vm.warp(vm.getBlockTimestamp() + 1 + seed % 2 hours);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function step(uint256 seed) external {
        uint256 op = seed % 9;
        uint256 rest = uint256(keccak256(abi.encode(seed)));
        if (op <= 1) deposit(rest);
        else if (op == 2) depositBoth(rest);
        else if (op == 3) place(rest);
        else if (op <= 5) fill(rest);
        else if (op == 6) swap(rest);
        else if (op == 7) close(rest);
        else if (rest % 2 == 0) exitOrder(rest);
        else warp(rest);
    }

    function exitEverything() external {
        for (uint256 i; i < orderIds.length; i++) {
            _exitOrder(orderIds[i], true);
        }
        for (int24 t = CENTER - WINDOW; t <= CENTER + WINDOW; t++) {
            for (uint256 a; a < actors.length; a++) {
                _close(actors[a], t, 1e18);
            }
        }
    }

    function center() external view returns (int24 center_) {
        center_ = CENTER;
    }

    function window() external pure returns (int24 window_) {
        window_ = WINDOW;
    }

    function actorAt(uint256 i) external view returns (address actor_) {
        actor_ = actors[i];
    }

    function orderCount() external view returns (uint256 count_) {
        count_ = orderIds.length;
    }

    function orderIdAt(uint256 i) external view returns (uint256 id_) {
        id_ = orderIds[i];
    }

    function bookAt(uint256 i) external view returns (Book memory book_) {
        book_ = books[i];
    }

    function _deposit(uint256 who, int24 tick, uint128 amount0, uint128 amount1) internal {
        (bool ok, bytes memory ret) = _as(
            actors[who % actors.length],
            abi.encodeCall(IUniPoolPairCore.placeLiquidity, (tick, amount0, amount1, 0, address(0))),
            true
        );
        if (!ok) return;
        (, uint128 used0, uint128 used1) = abi.decode(ret, (uint128, uint128, uint128));
        Book storage book = books[_index(tick)];
        (book.deposited[0], book.deposited[1]) = (book.deposited[0] + used0, book.deposited[1] + used1);
        book.touches++;
    }

    function _close(address actor, int24 tick, uint256 fraction) internal {
        (uint256 quoted0, uint256 quoted1) = IUniPoolPair(address(PAIR)).previewLiquidityClose(actor, tick, fraction);
        (uint256 before0, uint256 before1) = (TOKEN0.balanceOf(actor), TOKEN1.balanceOf(actor));
        (bool ok,) = _as(actor, abi.encodeCall(IUniPoolPairCore.closeLiquidity, (tick, fraction, address(0))), false);
        if (!ok) return;
        require(TOKEN0.balanceOf(actor) - before0 == quoted0, "a close pays token0 other than its preview");
        require(TOKEN1.balanceOf(actor) - before1 == quoted1, "a close pays token1 other than its preview");
        Book storage book = books[_index(tick)];
        (book.paid[0], book.paid[1]) = (book.paid[0] + quoted0, book.paid[1] + quoted1);
        book.touches++;
        quotedExits++;
    }

    function _exitOrder(uint256 id, bool cancel) internal {
        Order memory order = IUniPoolPair(address(PAIR)).getOrder(id);
        if (order.owner == address(0)) return;
        OrderValue memory quoted = IUniPoolPair(address(PAIR)).getOrderValue(id);
        (MockERC20Flex input, MockERC20Flex output) = order.inputIsToken0 ? (TOKEN0, TOKEN1) : (TOKEN1, TOKEN0);
        (uint256 inputBefore, uint256 outputBefore) = (input.balanceOf(order.owner), output.balanceOf(order.owner));
        (bool ok,) = _as(order.owner, _exitData(id, cancel), false);
        if (!ok) return;
        uint256 inputPaid = input.balanceOf(order.owner) - inputBefore;
        uint256 outputPaid = output.balanceOf(order.owner) - outputBefore;
        require(inputPaid == (cancel ? quoted.value : 0), "an exit pays a resting value other than its quote");
        require(outputPaid == quoted.fixedOutput, "an exit pays an output other than its quote");
        Book storage book = books[_index(order.tick)];
        uint256 side = order.inputIsToken0 ? 0 : 1;
        (book.paid[side], book.paid[1 - side]) = (book.paid[side] + inputPaid, book.paid[1 - side] + outputPaid);
        book.touches++;
        quotedExits++;
    }

    function _bookFills(bool ok) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) return;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(PAIR) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            int24 tick = int24(uint24(uint256(logs[i].topics[1]) >> 232));
            if (tick < CENTER - WINDOW || tick > CENTER + WINDOW) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            Book storage book = books[_index(tick)];
            uint256 side = d.inputIsToken0 ? 0 : 1;
            book.filled[side] += d.filledInput;
            book.proceeds[1 - side] += d.makerOutput + d.makerFee;
            book.touches++;
        }
    }

    function _exitData(uint256 id, bool cancel) internal view returns (bytes memory data_) {
        bytes memory batch = OrderBook.batchOf(address(PAIR), id);
        data_ = cancel
            ? abi.encodeCall(IUniPoolPairCore.cancelOrder, (id, 0, false, address(0), batch))
            : abi.encodeCall(IUniPoolPairCore.collectOrder, (id, address(0), batch));
    }

    function _as(address actor, bytes memory data, bool funded) internal returns (bool ok_, bytes memory ret_) {
        if (funded) {
            TOKEN0.mint(actor, 10 ** 40);
            TOKEN1.mint(actor, 10 ** 40);
        }
        uint256 tags = _tags();
        calls++;
        vm.prank(actor);
        (ok_, ret_) = address(PAIR).call(data);
        if (ok_) OrderBook.keepReturned(address(PAIR), data, ret_);
        if (ok_) _count(tags, _tags());
    }

    function _tags() internal view returns (uint256 tags_) {
        uint256 k;
        for (int24 t = CENTER - WINDOW; t <= CENTER + WINDOW; t++) {
            tags_ |= uint256(PAIR.deadTag(true, t)) << (8 * k++);
            tags_ |= uint256(PAIR.deadTag(false, t)) << (8 * k++);
        }
    }

    function _count(uint256 before, uint256 afterCall) internal {
        for (uint256 k; k < 32; k++) {
            uint256 a = (before >> (8 * k)) & 0xff;
            uint256 b = (afterCall >> (8 * k)) & 0xff;
            if (a == b) continue;
            if (b & ExecMath.SLOT_FRESH != 0 && b & ExecMath.SLOT_DRAINED == 0) freshBookings++;
            if (b == ExecMath.SLOT_DRAINED | ExecMath.SLOT_FRESH) freshDrains++;
            if (b == ExecMath.SLOT_DRAINED) dirtyDrains++;
            if (a & ExecMath.SLOT_FRESH != 0 && a & ExecMath.SLOT_DRAINED == 0 && b & ExecMath.SLOT_FRESH == 0) {
                freshMaterializations++;
            }
            if (a & ExecMath.SLOT_DRAINED != 0 && b & ExecMath.SLOT_DRAINED == 0) drainedReopens++;
        }
    }

    function _index(int24 tick) internal view returns (uint256 index_) {
        index_ = uint256(int256(tick - (CENTER - WINDOW)));
    }

    function _tick(uint256 seed) internal view returns (int24 tick_) {
        tick_ = CENTER - WINDOW + int24(int256(seed % uint256(uint24(2 * WINDOW + 1))));
    }

    function _restingTick(uint256 seed, bool isToken0) internal view returns (int24 tick_) {
        if (seed % 5 == 0) return _tick(seed >> 3);
        int24 spot = PAIR.spotTick();
        int24 offset = int24(int256((seed >> 3) % uint256(uint24(WINDOW + 1))));
        tick_ = isToken0 ? spot - offset : spot + 1 + offset;
        if (tick_ < CENTER - WINDOW) tick_ = CENTER - WINDOW;
        if (tick_ > CENTER + WINDOW) tick_ = CENTER + WINDOW;
    }

    function _amount(uint256 seed, bool isToken0) internal view returns (uint128 amount_) {
        uint256 decimals = (isToken0 ? TOKEN0 : TOKEN1).decimals();
        amount_ = uint128((10 ** decimals) * (1 + seed % 200_000) / (1 + (seed >> 32) % 9));
    }
}

abstract contract UniPoolPairFreshPotSlotFixture is BackingSurplusOracle {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant CURVES = 10;
    uint256 internal constant TIERS = 6;
    uint8 internal constant FRESH_POT = ExecMath.SLOT_OPEN | ExecMath.SLOT_POT | ExecMath.SLOT_FRESH;
    uint8 internal constant FRESH_DRAINED = ExecMath.SLOT_DRAINED | ExecMath.SLOT_FRESH;
    uint256 internal constant DUST_PER_TOUCH = 8;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal alice = address(0xA1);
    address internal bob = address(0xB2);
    address internal carol = address(0xC3);
    address internal taker = address(0xB0B);

    UniPoolFactory internal factory;
    FreshPotSlotHarness internal pair;
    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    TickGrid internal tickGrid;

    struct Combo {
        uint256 curve;
        uint24 tier;
        uint256 feeKind;
        bool makerFees;
        uint8 decimals0;
        uint8 decimals1;
    }

    function setUp() public virtual {
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployFreshPotSlotHarness()), owner);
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
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? token0 : token1));
    }

    function _curveAt(uint256 i) internal pure returns (uint64 ann_, uint64 gamma_) {
        uint64[2][10] memory curves = [
            [uint64(MIN_A), uint64(MIN_GAMMA)],
            [uint64(MAX_A), uint64(MIN_GAMMA)],
            [uint64(MIN_A), uint64(MAX_GAMMA)],
            [uint64(10 * 4 * A_MULTIPLIER), 1e15],
            [DefaultPairConfig.ANN, DefaultPairConfig.GAMMA],
            [uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL)],
            [uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL + 1)],
            [uint64(1000 * 4 * A_MULTIPLIER), 1e17],
            [uint64(MAX_A), 1e17],
            [uint64(MAX_A), uint64(MAX_GAMMA)]
        ];
        (ann_, gamma_) = (curves[i][0], curves[i][1]);
    }

    function _tierAt(uint256 i) internal pure returns (uint24 tier_) {
        uint24[6] memory tiers = [uint24(17), 100, 500, 1000, 3000, 10_000];
        tier_ = tiers[i];
    }

    function _decimalsAt(uint256 i) internal pure returns (uint8 decimals0_, uint8 decimals1_) {
        uint8[2][5] memory decimals = [[uint8(18), 18], [uint8(6), 18], [uint8(18), 6], [uint8(8), 18], [uint8(6), 6]];
        (decimals0_, decimals1_) = (decimals[i][0], decimals[i][1]);
    }

    function _comboOf(uint256 draw) internal pure returns (Combo memory c_) {
        (c_.curve, c_.tier) = (draw % CURVES, _tierAt((draw >> 8) % TIERS));
        (c_.feeKind, c_.makerFees) = ((draw >> 24) % 5, (draw >> 32) % 2 == 1);
        (c_.decimals0, c_.decimals1) = _decimalsAt((draw >> 40) % 5);
    }

    function _open(Combo memory c) internal {
        token0 = new MockERC20Flex("Fresh Token0", "FT0", c.decimals0);
        token1 = new MockERC20Flex("Fresh Token1", "FT1", c.decimals1);
        uint128 genesis0 = uint128(2_000_000 * 10 ** c.decimals0);
        uint128 genesis1 = uint128(1_000_000 * 10 ** c.decimals1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = _curveAt(c.curve);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            c.tier,
            genesis0,
            genesis1,
            lp,
            atMinTickBuffer(factory, c.tier, config)
        );
        pair = FreshPotSlotHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        tickGrid = TickMath._buildGrid(lnBase, rangeSize);
        IUniPoolPair[] memory pairs = _pairs();
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, pairs);
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        (uint24 lpSwapFeePips,, uint24 burnFeePips) = p.getFeesPips();
        if (c.feeKind == 1) factory.setFees(2500, 500, burnFeePips, 0, 0, 0, 0, pairs);
        if (c.feeKind == 2 || c.feeKind == 4) factory.setDynamicFee(2 * lpSwapFeePips, 5e15, pairs);
        if (c.feeKind == 3 || c.feeKind == 4) factory.setUtilizationFee(10_000, 10_000, pairs);
        if (c.makerFees) factory.setMakerFees(30_000, 15_000, pairs);
        console.log("curve", c.curve);
        console.log("tick tier", c.tier);
        console.log("fee kind", c.feeKind);
        console.log("maker fees", c.makerFees);
        console.log("decimals", uint256(c.decimals0), uint256(c.decimals1));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _dead(bool isToken0, int24 tick) internal view returns (ExecBucket memory bucket_) {
        bucket_ = _views().getExecBucketDead(tick, isToken0);
    }

    function _raw(bool isToken0, int24 tick) internal view returns (ExecBucket memory bucket_) {
        bucket_ = pair.rawExecBucketAtVersion(isToken0, false, tick, _views().getExecTickVersionDead(tick, isToken0));
    }

    function _assertLayout(bool isToken0, int24 tick, string memory where) internal view {
        uint8 tag = pair.deadTag(isToken0, tick);
        ExecBucket memory raw = _raw(isToken0, tick);
        ExecBucket memory read = _dead(isToken0, tick);
        if (tag & ExecMath.SLOT_DRAINED != 0) {
            ExecBucket memory empty;
            assertEq(abi.encode(read), abi.encode(empty), string.concat("a drained slot reads empty @", where));
            assertEq(raw.count, 0, string.concat("a drained slot holds a member @", where));
            assertEq(raw.outputOwed, 0, string.concat("a drained slot holds a pot @", where));
            return;
        }
        if (tag & ExecMath.SLOT_FRESH == 0) {
            assertEq(read.remainingFactor, raw.remainingFactor, string.concat("the factor reads as stored @", where));
            assertEq(read.scale, raw.scale, string.concat("the scale reads as stored @", where));
            assertEq(read.filledYieldValue, raw.filledYieldValue, string.concat("the custody reads as stored @", where));
            return;
        }
        assertEq(tag, FRESH_POT, string.concat("a FRESH tag on an open slot carries the pot bit @", where));
        assertEq(raw.count, 0, string.concat("a FRESH slot holds a member @", where));
        assertEq(raw.outputOwed, 0, string.concat("a FRESH slot holds a reserved pot @", where));
        assertEq(raw.orderFixedNorm, 0, string.concat("a FRESH slot holds a plain norm @", where));
        assertEq(raw.yieldFillAcc, 0, string.concat("a FRESH slot holds an accumulator @", where));
        assertEq(read.remainingFactor, raw.potNorm == 0 ? 0 : RAY, string.concat("a FRESH factor reads RAY @", where));
        assertEq(read.scale, 0, string.concat("a FRESH scale reads 0 @", where));
        assertEq(read.filledYieldValue, raw.potNorm, string.concat("a FRESH custody reads its pot norm @", where));
        assertEq(read.orderFixedNorm, raw.potNorm, string.concat("a FRESH norm is its pot's @", where));
    }

    function _assertWindow(int24 center, int24 window, string memory where) internal view {
        for (int24 t = center - window; t <= center + window; t++) {
            _assertLayout(true, t, where);
            _assertLayout(false, t, where);
        }
    }

    function _tickBelowSpot(uint256 percent) internal view returns (int24 tick_) {
        uint256 spot = TickMath._calcPriceAtTick(pair.spotTick(), tickGrid);
        tick_ = TickMath._calcTickAtPrice(spot * (100 - percent) / 100, TickMath.Rounding.Down, tickGrid);
    }

    function _sampled(uint256 curve, uint256 tierIndex) internal pure returns (Combo memory c_) {
        uint256 k = curve * 12 + tierIndex * 2;
        (c_.curve, c_.tier) = (curve, _tierAt(tierIndex));
        (c_.feeKind, c_.makerFees) = (k % 5, (k / 5) % 2 == 0);
        (c_.decimals0, c_.decimals1) = _decimalsAt((k / 2 + curve) % 5);
    }

    function _owed(FreshPotSlotHandler handler) internal view returns (uint256[2][7] memory owed_) {
        int24 low = handler.center() - handler.window();
        for (uint256 i; i < 7; i++) {
            for (uint256 a; a < 3; a++) {
                (uint256 owed0, uint256 owed1) =
                    _views().previewLiquidityClose(handler.actorAt(a), low + int24(int256(i)), WAD);
                (owed_[i][0], owed_[i][1]) = (owed_[i][0] + owed0, owed_[i][1] + owed1);
            }
        }
        for (uint256 k; k < handler.orderCount(); k++) {
            uint256 id = handler.orderIdAt(k);
            Order memory order = _views().getOrder(id);
            if (order.owner == address(0)) continue;
            OrderValue memory value = _views().getOrderValue(id);
            uint256 i = uint256(int256(order.tick - low));
            uint256 side = order.inputIsToken0 ? 0 : 1;
            owed_[i][side] += value.value;
            owed_[i][1 - side] += value.fixedOutput;
        }
    }

    function _assertCellBooks(FreshPotSlotHandler handler, string memory where) internal view {
        uint256[2][7] memory owed = _owed(handler);
        for (uint256 i; i < 7; i++) {
            FreshPotSlotHandler.Book memory book = handler.bookAt(i);
            for (uint256 side; side < 2; side++) {
                uint256 out = owed[i][side] + book.paid[side] + book.filled[side];
                uint256 inflow = book.deposited[side] + book.proceeds[side];
                assertLe(out, inflow, string.concat("a cell owes or paid more than its deposits and fills @", where));
                assertLe(
                    inflow - out,
                    DUST_PER_TOUCH * (book.touches + 1),
                    string.concat("a cell lost more than rounding dust of its deposits and fills @", where)
                );
            }
        }
    }

    function _poison(bool isToken0, int24 tick, uint256 garbage) internal {
        uint8 tag = pair.deadTag(isToken0, tick);
        if (tag & (ExecMath.SLOT_FRESH | ExecMath.SLOT_DRAINED) == 0) return;
        uint256 base = pair.deadBucketSlot(isToken0, tick);
        uint256 count = uint256(vm.load(address(pair), bytes32(base + 1))) & (uint256(type(uint64).max) << 128);
        uint256 factor = 1 + garbage % RAY;
        uint256 scale = 1 + (garbage >> 128) % 1000;
        vm.store(address(pair), bytes32(base + 1), bytes32(factor | count | (scale << 192)));
        vm.store(address(pair), bytes32(base + 3), bytes32(1 + (garbage >> 64) % type(uint128).max));
        if (tag & ExecMath.SLOT_DRAINED == 0) return;
        vm.store(address(pair), bytes32(base + 7), bytes32(1 + (garbage >> 32) % type(uint128).max));
        if (tag & ExecMath.SLOT_FRESH != 0) return;
        vm.store(address(pair), bytes32(base + 4), bytes32(1 + (garbage >> 16) % type(uint128).max));
        vm.store(address(pair), bytes32(base + 8), bytes32(1 + (garbage >> 8) % type(uint128).max));
    }

    function _writeExplicitly(bool isToken0, int24 tick) internal {
        uint8 tag = pair.deadTag(isToken0, tick);
        uint256 base = pair.deadBucketSlot(isToken0, tick);
        uint256 count = uint256(vm.load(address(pair), bytes32(base + 1))) & (uint256(type(uint64).max) << 128);
        uint256 potNorm = uint256(vm.load(address(pair), bytes32(base + 7)));
        if (tag == FRESH_POT) {
            vm.store(address(pair), bytes32(base + 1), bytes32((potNorm == 0 ? 0 : RAY) | count));
            vm.store(address(pair), bytes32(base + 3), bytes32(potNorm));
            pair.retagDead(isToken0, tick, ExecMath.SLOT_OPEN | ExecMath.SLOT_POT);
        } else if (tag == FRESH_DRAINED) {
            vm.store(address(pair), bytes32(base + 1), bytes32(RAY | count));
            vm.store(address(pair), bytes32(base + 3), bytes32(0));
            pair.retagDead(isToken0, tick, ExecMath.SLOT_DRAINED);
        } else if (tag == ExecMath.SLOT_DRAINED) {
            vm.store(address(pair), bytes32(base + 3), bytes32(0));
        }
    }

    function _corruptCustody(bool isToken0, int24 tick, uint256 word) internal {
        uint256 base = pair.deadBucketSlot(isToken0, tick);
        vm.store(address(pair), bytes32(base + 3), bytes32(word | (uint256(1) << 255)));
    }

    function _inFor(bool isToken0Out, int24 tick, uint256 out) internal view returns (uint128 in_) {
        (,,,, uint64 precision0, uint64 precision1) = _views().getCurveParams();
        in_ = uint128(
            Sweep._outToIn(isToken0Out, out, TickMath._calcPriceAtTick(tick, tickGrid), precision0, precision1) + 1
        );
    }
}
