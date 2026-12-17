// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { SafeCast } from "@openzeppelin-contracts-5/utils/math/SafeCast.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    Order,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams,
    TickGrid
} from "../../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_A, MAX_GAMMA_SMALL } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { CapacityContextSpy } from "../../utils/CapacityContextSpy.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { MockERC20Flex } from "../../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../../utils/OpenPair.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../../utils/SupplyTokenBeacon.sol";
import { GasBenchPairTypes } from "./GasBenchPairTypes.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;

contract GasBenchHintActor {
    function prepare(MockERC20Flex token, address spender) external {
        token.approve(spender, type(uint256).max);
    }

    function run(
        IUniPoolCapacityModelCurve model,
        address target,
        IUniPoolCapacityModelCurve.CapacityHint[] calldata hints,
        bytes calldata data
    ) external returns (bytes memory ret_) {
        if (hints.length != 0) model.setCapacityHints(target, hints);
        bool ok;
        (ok, ret_) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret_, 32), mload(ret_))
            }
        }
    }
}

abstract contract GasBenchFixture is Test {
    using FixedPointMathLib for uint256;

    struct SwapProbe {
        bool landed;
        uint256 moveBps;
        int24 spotTick;
    }

    struct SwapGoal {
        uint256 minMoveBps;
        int24 spotBelow;
    }

    enum State {
        Empty,
        Loans,
        Due,
        DueOverCap,
        Moved,
        Seasoned
    }

    uint256 internal constant WAD = 1e18;
    uint256 internal constant ACTOR_BALANCE = 1e32;
    uint128 internal constant WALL_SIZE = 20_000e18;
    uint8 internal constant UNLENT = 1;
    uint8 internal constant LENT = 2;
    uint8 internal constant LIQUIDITY = 4;
    uint256 internal constant DEFAULT_DUE_TICKS = 6;
    uint256 internal constant DUE_TICKS_OVER_CAP = 70;
    uint128 internal constant GENESIS0 = 2_000_000e18;
    uint128 internal constant GENESIS1 = 1_000_000e18;
    uint24 internal constant BASIS_POINT_TIER = 100;
    uint24 internal constant FINEST_TIER = 17;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal lp2 = address(0xA11CE2);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x3A22);
    address internal taker = address(0xB0B);
    address internal taker2 = address(0xB0B2);
    address internal borrower = address(0xB0B0);
    address internal borrower2 = address(0xB0B02);
    address internal seeder = address(0x5EED);

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    TickGrid internal tickGrid;
    GasBenchHintActor internal hintActor;
    string internal stateName = "empty";
    string internal pairType;

    function setUp() public virtual {
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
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
        hintActor = new GasBenchHintActor();
        pairType = vm.envOr("GAS_BENCH_PAIR", string(GasBenchPairTypes.REFERENCE));
        if (!_runsOnEveryPairType() && !GasBenchPairTypes._isReference(pairType)) vm.skip(true);
        _createPair(18, 18, GENESIS0, GENESIS1);
    }

    function _runsOnEveryPairType() internal pure virtual returns (bool every_) {
        every_ = true;
    }

    function _onReferenceOnly() internal {
        if (!GasBenchPairTypes._isReference(pairType)) vm.skip(true);
    }

    function _pairTypeTier() internal view returns (uint24 tier_) {
        tier_ = GasBenchPairTypes._tierOf(pairType);
    }

    function _pairTypeConfigOn(uint24 tier) internal view returns (PairCreationConfig memory config_) {
        config_ = atMinTickBuffer(factory, tier, GasBenchPairTypes._configOn(pairType, tier));
    }

    function _onTier(uint24 tier) internal {
        if (tier != _pairTypeTier()) _createPair(18, 18, GENESIS0, GENESIS1, tier, _pairTypeConfigOn(tier));
    }

    function _createPair(uint8 decimals0, uint8 decimals1, uint128 genesis0, uint128 genesis1) internal {
        uint24 tier = _pairTypeTier();
        _createPair(decimals0, decimals1, genesis0, genesis1, tier, _pairTypeConfigOn(tier));
    }

    function _createPair(uint8 decimals0, uint8 decimals1, uint128 genesis0, uint128 genesis1, uint24 tier) internal {
        _createPair(
            decimals0, decimals1, genesis0, genesis1, tier, atMinTickBuffer(factory, tier, defaultPairCreationConfig())
        );
    }

    function _createPair(
        uint8 decimals0,
        uint8 decimals1,
        uint128 genesis0,
        uint128 genesis1,
        uint24 tier,
        PairCreationConfig memory config
    ) internal {
        token0 = new MockERC20Flex("Bench Token0", "BT0", decimals0);
        token1 = new MockERC20Flex("Bench Token1", "BT1", decimals1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), tier, genesis0, genesis1, lp, config);
        (uint64 lnBase,,, uint16 rangeSize) = pair.getTickGrid();
        tickGrid = TickMath._buildGrid(lnBase, rangeSize);
        IUniPoolPair[] memory pairs = _pairs();
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, pairs);
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, pairs);
        _fundAll();
    }

    function _fundAll() internal {
        address[10] memory who = [lp, lp2, maker, maker2, taker, taker2, borrower, borrower2, seeder, owner];
        for (uint256 i; i < who.length; ++i) {
            token0.mint(who[i], ACTOR_BALANCE);
            token1.mint(who[i], ACTOR_BALANCE);
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
        token0.mint(address(hintActor), ACTOR_BALANCE);
        token1.mint(address(hintActor), ACTOR_BALANCE);
        hintActor.prepare(token0, address(pair));
        hintActor.prepare(token1, address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = pair;
    }

    function _enterState(State state) internal {
        _enterState(state, state == State.DueOverCap ? DUE_TICKS_OVER_CAP : DEFAULT_DUE_TICKS);
    }

    function _enterState(State state, uint256 due) internal {
        if (state == State.Empty) {
            stateName = "empty";
            return;
        }
        if (state == State.Loans) {
            _seedHealthyLoans(3, 2);
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            stateName = "loans";
            return;
        }
        if (state == State.Moved) {
            _swap(taker2, true, 900_000e18);
            _seedHealthyLoans(3, 2);
            vm.warp(vm.getBlockTimestamp() + 60);
            stateName = "moved";
            return;
        }
        if (state == State.Seasoned) {
            _makeSeasoned();
            stateName = "seasoned";
            return;
        }
        _seedHealthyLoans(0, 2);
        _seedDueBacklog(due, state == State.DueOverCap ? 60 days : 30 days);
        stateName = state == State.DueOverCap ? "dueOverCap" : string.concat("due", vm.toString(due));
        uint256 settles = _dueTicks();
        if (state == State.DueOverCap) {
            assertGt(settles, PairConstants.PREAMBLE_LIQUIDATION_ITER, "dueOverCap backlog past the preamble cap");
        } else {
            assertGe(settles, due, "due backlog settles");
        }
    }

    function _makeSeasoned() internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        PairToken[] memory sides = new PairToken[](2);
        sides[0] = PairToken({ pair: pair, isToken0: true });
        sides[1] = PairToken({ pair: pair, isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 500,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            sides
        );
        vm.startPrank(seeder);
        pair.lendAssets(true, uint128(r0 / 8), address(0));
        pair.lendAssets(false, uint128(r1 / 8), address(0));
        vm.stopPrank();
        _openRoomLoan(seeder, true, r0 / 50, 300);
        _openRoomLoan(seeder, false, r1 / 50, 300);
        for (uint256 i; i < 24; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours + 7);
            pair.updateState();
        }
        _swap(seeder, true, uint128(r1 / 1000));
        _swap(seeder, false, uint128(r0 / 1000));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
    }

    function _rampTarget() internal view returns (uint64 futureAnn_, uint64 gamma_) {
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        futureAnn_ = uint256(ann) * 2 <= MAX_A ? ann * 2 : ann / 2;
        gamma_ = gamma;
    }

    function _openRoomLoan(address who, bool isToken0, uint256 want, int16 offset) internal {
        int24 tick = _liquidationTick(isToken0, offset);
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, isToken0);
        uint256 room = (onTick < inRange ? onTick : inRange) / 2;
        BorrowParams memory bp = _borrowParams(who, isToken0, uint128(want < room ? want : room), tick);
        vm.prank(who);
        pair.borrowTracked(bp);
    }

    function _seedHealthyLoans(uint256 token0Loans, uint256 token1Loans) internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        for (uint256 i; i < token0Loans; ++i) {
            _openLoanUpTo(seeder, true, uint128(r0 / 1000), int16(uint16(10 + i)));
        }
        for (uint256 i; i < token1Loans; ++i) {
            _openLoanUpTo(seeder, false, uint128(r1 / 1000), int16(uint16(30 + i)));
        }
    }

    function _seedDueBacklog(uint256 n, uint256 age) internal {
        (uint256 r0,) = pair.getReserves();
        for (uint256 i; i < n; ++i) {
            _openLoanUpTo(seeder, true, uint128(r0 / 1000), int16(uint16(3 + i)));
        }
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: pair, isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 80_000,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            tokens
        );
        vm.warp(vm.getBlockTimestamp() + age);
    }

    function _dueTicks() internal returns (uint256 ticks_) {
        uint256 snap = vm.snapshotState();
        LiquidationResult memory r = pair.liquidate(type(uint256).max);
        ticks_ = r.liquidatedTicks0 + r.liquidatedTicks1;
        vm.revertToState(snap);
    }

    function _liquidationTick(bool isToken0, int16 offset) internal returns (int24 tick_) {
        uint256 snap = vm.snapshotState();
        pair.updateState();
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        uint256 spot = _spotWad();
        tick_ = isToken0
            ? pair.calcTickAtPrice(
                WAD * WAD / FixedPointMathLib.min(priceSell, spot),
                pair.getInterestMultiplier0(),
                pair.previewYieldAccumulator(true),
                true
            )
            : pair.calcTickAtPrice(
                FixedPointMathLib.max(priceBuy, spot),
                pair.getInterestMultiplier1(),
                pair.previewYieldAccumulator(false),
                true
            );
        tick_ += pair.getTickBuffer() + offset;
        vm.revertToState(snap);
    }

    function _borrowParams(address who, bool isToken0, uint128 amount, int24 liqTick)
        internal
        pure
        returns (BorrowParams memory bp_)
    {
        bp_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: who,
            to: who,
            callbackData: ""
        });
    }

    function _openLoan(address who, bool isToken0, uint128 amount, int16 offset) internal returns (LoanId loanId_) {
        BorrowParams memory bp = _borrowParams(who, isToken0, amount, _liquidationTick(isToken0, offset));
        vm.prank(who);
        (loanId_,) = pair.borrowTracked(bp);
    }

    function _openLoanUpTo(address who, bool isToken0, uint128 want, int16 offset) internal returns (LoanId loanId_) {
        int24 tick = _liquidationTick(isToken0, offset);
        uint256 snap = vm.snapshotState();
        uint128 size = _loanFit(isToken0, tick, want, 1);
        (uint128 min0, uint128 min1) = pair.getMinTokenAmounts();
        vm.revertToState(snap);
        if (size < (isToken0 ? min0 : min1)) return loanId_;
        vm.prank(who);
        (loanId_,) = pair.borrowTracked(_borrowParams(who, isToken0, size, tick));
    }

    function _liquidatedByTheBacklog(LoanId loanId) internal returns (bool liquidated_) {
        uint256 snap = vm.snapshotState();
        pair.liquidate(type(uint256).max);
        liquidated_ = !pair.getIsLoanActive(loanId);
        vm.revertToState(snap);
    }

    function _probe(bool isToken0Out, uint128 amountIn, uint16 fillCap) internal returns (SwapProbe memory probe_) {
        uint256 snap = vm.snapshotState();
        uint256 spotBefore = _spotWad();
        vm.prank(taker2);
        try pair.swap(_swapParams(isToken0Out, amountIn, taker2), fillCap) {
            probe_.landed = true;
            probe_.spotTick = _spotTick();
            uint256 spotAfter = _spotWad();
            probe_.moveBps =
                (spotBefore > spotAfter ? spotBefore - spotAfter : spotAfter - spotBefore) * 10_000 / spotBefore;
        } catch { }
        vm.revertToState(snap);
    }

    function _probeHolds(SwapProbe memory probe, SwapGoal memory goal) internal pure returns (bool holds_) {
        holds_ = probe.landed && probe.moveBps >= goal.minMoveBps && probe.spotTick < goal.spotBelow;
    }

    function _amountMeeting(bool isToken0Out, uint128 amountIn, uint16 fillCap, SwapGoal memory goal)
        internal
        returns (uint128 amount_)
    {
        if (_probeHolds(_probe(isToken0Out, amountIn, fillCap), goal)) return amountIn;
        uint128 lo;
        uint128 hi = _searchCeiling();
        while (hi - lo > 1e15) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_probe(isToken0Out, mid, fillCap).landed) lo = mid;
            else hi = mid;
        }
        uint128 most = lo;
        lo = 0;
        hi = most;
        while (hi - lo > 1e15) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_probeHolds(_probe(isToken0Out, mid, fillCap), goal)) hi = mid;
            else lo = mid;
        }
        amount_ = uint128(FixedPointMathLib.min(most, uint256(hi) + hi / 4));
    }

    function _amountMovingPrice(bool isToken0Out, uint128 amountIn, uint256 moveBps)
        internal
        returns (uint128 amount_)
    {
        (, uint16 fillCap) = pair.getFillTicks();
        amount_ = _amountMeeting(
            isToken0Out, amountIn, fillCap, SwapGoal({ minMoveBps: moveBps, spotBelow: type(int24).max })
        );
    }

    function _amountReachingTheBook(bool isToken0Out, uint128 amountIn) internal returns (uint128 amount_) {
        uint256 snap = vm.snapshotState();
        amount_ = amountIn;
        if (!_quoted(isToken0Out, amountIn) || _wallOutOf(isToken0Out, amountIn) == 0) {
            uint128 most = _mostTaken(isToken0Out, _searchCeiling());
            uint128 lo;
            uint128 hi = most;
            while (hi - lo > 1e15) {
                uint128 mid = lo + (hi - lo) / 2;
                if (_wallOutOf(isToken0Out, mid) != 0) hi = mid;
                else lo = mid;
            }
            amount_ = uint128(FixedPointMathLib.min(most, uint256(hi) + hi / 4));
        }
        vm.revertToState(snap);
    }

    function _takes(bool isToken0Out, uint128 amountIn) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        ok_ = _quoted(isToken0Out, amountIn);
        vm.revertToState(snap);
    }

    function _amountPassing(uint128 amountIn, uint16 fillCap, int24 tick) internal returns (uint128 amount_) {
        amount_ = _amountMeeting(true, amountIn, fillCap, SwapGoal({ minMoveBps: 0, spotBelow: tick }));
    }

    function _moveSideCapTo(uint256 target, bool atMost) internal {
        IUniPoolPair[] memory pairs = _pairs();
        uint16 lo;
        uint16 hi = pair.getBorrowLimitBps();
        while (hi - lo > 1) {
            uint16 mid = lo + (hi - lo) / 2;
            factory.setBorrowLimitBps(mid, pairs);
            if (pair.getSideCap(true) >= target) hi = mid;
            else lo = mid;
        }
        factory.setBorrowLimitBps(atMost ? lo : hi, pairs);
    }

    function _spotWad() internal view returns (uint256 spot_) {
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 d, uint64 precision0, uint64 precision1) =
            pair.getCurveParams();
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        uint256 x0 = reserve0 * precision0;
        uint256 x1 = (reserve1 * precision1).fullMulDiv(priceScale, WAD);
        spot_ = CryptoSwapMath._getP(ann, gamma, x0, x1, d).fullMulDiv(priceScale, WAD);
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(_spotWad(), TickMath.Rounding.Down, tickGrid);
    }

    function _ticksDown(int24 first, uint256 n) internal pure returns (int24[] memory ticks_) {
        ticks_ = new int24[](n);
        for (uint256 i; i < n; ++i) {
            ticks_[i] = first - int24(int256(i));
        }
    }

    function _placeWall(bool inputIsToken0, int24 tick, uint8 orderTypes, uint128 amount) internal {
        vm.startPrank(maker);
        if (orderTypes & UNLENT != 0) pair.placeOrderTracked(inputIsToken0, tick, amount, false, address(0));
        if (orderTypes & LENT != 0) pair.placeOrderTracked(inputIsToken0, tick, amount, true, address(0));
        if (orderTypes & LIQUIDITY != 0) {
            pair.placeLiquidity(tick, inputIsToken0 ? amount : 0, inputIsToken0 ? 0 : amount, 0, address(0));
        }
        vm.stopPrank();
    }

    function _placeWalls(int24[] memory ticks, uint8 orderTypes) internal {
        for (uint256 i; i < ticks.length; ++i) {
            _placeWall(true, ticks[i], orderTypes, WALL_SIZE);
        }
    }

    function _orderTypeCount(uint8 orderTypes) internal pure returns (uint128 parts_) {
        parts_ = (orderTypes & UNLENT != 0 ? 1 : 0) + (orderTypes & LENT != 0 ? 1 : 0)
            + (orderTypes & LIQUIDITY != 0 ? 1 : 0);
    }

    function _sweepAmount(uint256 nTicks, uint8 orderTypes) internal returns (uint128 amount_) {
        amount_ = _sweepAmount(nTicks, orderTypes, nTicks);
    }

    function _sweepAmount(uint256 nTicks, uint8 orderTypes, uint256 walls) internal returns (uint128 amount_) {
        amount_ = _amountFilling(true, _flatSweepAmount(nTicks, orderTypes), walls);
    }

    function _flatSweepAmount(uint256 nTicks, uint8 orderTypes) internal pure returns (uint128 amount_) {
        uint128 base =
            nTicks <= 20 ? 1_500_000e18 : nTicks <= 40 ? 3_000_000e18 : nTicks <= 60 ? 6_000_000e18 : 9_000_000e18;
        amount_ = base + (_orderTypeCount(orderTypes) > 1 ? base / 2 * (_orderTypeCount(orderTypes) - 1) : 0);
    }

    function _ticksLike(uint256 onePercentTicks) internal view returns (int24 ticks_) {
        (uint64 lnBase,,,) = pair.getTickGrid();
        ticks_ =
            SafeCast.toInt24(SafeCast.toInt256(onePercentTicks * TickMath._calcLnBase(OnePercentGrid.TIER) / lnBase));
    }

    function _amountFilling(bool isToken0Out, uint128 amountIn, uint256 walls) internal returns (uint128 amount_) {
        uint256 snap = vm.snapshotState();
        amount_ = _filling(isToken0Out, amountIn, walls);
        vm.revertToState(snap);
    }

    function _amountThePairTakes(bool isToken0Out, uint128 amountIn) internal returns (uint128 amount_) {
        uint256 snap = vm.snapshotState();
        (, uint16 fillCap) = pair.getFillTicks();
        amount_ = _taken(isToken0Out, amountIn, fillCap);
        vm.revertToState(snap);
    }

    function _amountThePairTakes(bool isToken0Out, uint128 amountIn, uint16 fillCap)
        internal
        returns (uint128 amount_)
    {
        uint256 snap = vm.snapshotState();
        amount_ = _taken(isToken0Out, amountIn, fillCap);
        vm.revertToState(snap);
    }

    function _planFor(bool isToken0Out, uint128 amountIn) internal returns (uint16 plan_) {
        uint256 snap = vm.snapshotState();
        plan_ = _planned(isToken0Out, amountIn);
        vm.revertToState(snap);
    }

    function _filling(bool isToken0Out, uint128 amountIn, uint256 walls) internal view returns (uint128 amount_) {
        (, uint16 fillCap) = pair.getFillTicks();
        if (walls == 0) return _taken(isToken0Out, amountIn, fillCap);
        if (walls > fillCap) walls = fillCap;
        if (_quoted(isToken0Out, amountIn) && _planned(isToken0Out, amountIn) >= walls) return amountIn;
        uint128 most = _mostTaken(isToken0Out, amountIn > _searchCeiling() ? amountIn : _searchCeiling());
        uint256 wallOut = _wallOutOf(isToken0Out, most);
        uint128 lo;
        uint128 hi = most;
        while (hi - lo > 1e15) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_wallOutOf(isToken0Out, mid) >= wallOut) hi = mid;
            else lo = mid;
        }
        amount_ = uint128(FixedPointMathLib.min(most, uint256(hi) + hi / 4));
    }

    function _taken(bool isToken0Out, uint128 amountIn, uint16 fillCap) internal view returns (uint128 amount_) {
        amount_ = _quoted(isToken0Out, amountIn, fillCap) ? amountIn : _mostTaken(isToken0Out, amountIn, fillCap);
    }

    function _mostTaken(bool isToken0Out, uint128 upTo) internal view returns (uint128 most_) {
        (, uint16 fillCap) = pair.getFillTicks();
        most_ = _mostTaken(isToken0Out, upTo, fillCap);
    }

    function _mostTaken(bool isToken0Out, uint128 upTo, uint16 fillCap) internal view returns (uint128 most_) {
        if (_quoted(isToken0Out, upTo, fillCap)) return upTo;
        uint128 hi = upTo;
        while (hi - most_ > 1e15) {
            uint128 mid = most_ + (hi - most_) / 2;
            if (_quoted(isToken0Out, mid, fillCap)) most_ = mid;
            else hi = mid;
        }
    }

    function _searchCeiling() internal view returns (uint128 ceiling_) {
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        ceiling_ = uint128(4 * (reserve0 + reserve1));
    }

    function _quoted(bool isToken0Out, uint128 amountIn) internal view returns (bool ok_) {
        try pair.quoteAmountOut(isToken0Out, amountIn) returns (uint128, uint256, uint256, uint256) {
            ok_ = true;
        } catch { }
    }

    function _quoted(bool isToken0Out, uint128 amountIn, uint16 fillCap) internal view returns (bool ok_) {
        try pair.quoteAmountOut(isToken0Out, amountIn, fillCap) returns (uint128, uint256, uint256, uint256) {
            ok_ = true;
        } catch { }
    }

    function _planned(bool isToken0Out, uint128 amountIn) internal view returns (uint16 plan_) {
        try pair.quoteSwapPlan(isToken0Out, amountIn) returns (uint16 plan) {
            plan_ = plan;
        } catch { }
    }

    function _wallOutOf(bool isToken0Out, uint128 amountIn) internal view returns (uint256 wallOut_) {
        (, wallOut_,,) = pair.quoteAmountOut(isToken0Out, amountIn);
    }

    function _swapParams(bool isToken0Out, uint128 amountIn, address to)
        internal
        pure
        returns (SwapParams memory params_)
    {
        params_ = SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: to, callBackData: "" });
    }

    function _swap(address who, bool isToken0Out, uint128 amountIn) internal {
        vm.prank(who);
        pair.swap(_swapParams(isToken0Out, amountIn, who));
    }

    function _measureSwap(string memory id, string memory variant, address who, bool isToken0Out, uint128 amountIn)
        internal
        returns (uint256 gas_)
    {
        bytes memory data = _swapCall(_swapParams(isToken0Out, amountIn, who));
        vm.prank(who);
        (gas_,) = _measureCall(address(pair), data);
        _record(id, variant, gas_);
    }

    function _measureFill(string memory id, string memory variant, int24 tick, uint128 amountIn) internal {
        bytes memory data = abi.encodeCall(
            IUniPoolPairCore.fillTick,
            (FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: taker }))
        );
        vm.recordLogs();
        vm.prank(taker);
        (uint256 used,) = _measureCall(address(pair), data);
        (uint256 ticks,,) = _fillCounts();
        assertEq(ticks, 1, string.concat(id, ": the tick fills"));
        _record(id, variant, used);
    }

    function _measurePlaceOrder(
        string memory id,
        string memory variant,
        address who,
        int24 tick,
        uint128 amount,
        bool isLent
    ) internal returns (uint256 orderId_) {
        bytes memory data = abi.encodeCall(IUniPoolPairCore.placeOrder, (true, tick, amount, isLent, address(0)));
        bytes memory ret = _recordCallAs(id, variant, who, address(pair), data);
        (orderId_,) = abi.decode(ret, (uint256, uint128));
        OrderBook.keepReturned(address(pair), data, ret);
    }

    function _repayParams(LoanId loanId, uint128 amount, bool requireCash)
        internal
        view
        returns (RepayParams memory params_)
    {
        params_ = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            requireCash: requireCash,
            callbackData: ""
        });
    }

    function _measureRepay(string memory id, string memory variant, LoanId loanId, uint128 amount, bool requireCash)
        internal
    {
        bytes memory data =
            abi.encodeCall(IUniPoolPairCore.repay, (_repayParams(loanId, amount, requireCash), _batchOf(loanId)));
        bytes memory ret = _recordCallAs(id, variant, borrower, address(pair), data);
        (,, bytes memory batch) = abi.decode(ret, (bool, uint256, bytes));
        _keep(batch);
    }

    function _sweep(uint128 amountIn) internal returns (uint256 gas_, uint256 ticks_, uint256 flips_) {
        bytes memory data = _swapCall(_swapParams(true, amountIn, taker));
        vm.recordLogs();
        vm.prank(taker);
        (gas_,) = _measureCall(address(pair), data);
        (ticks_,, flips_) = _fillCounts();
    }

    function _unhintedRun(uint128 amountIn) internal returns (uint256 gas_, uint256 out_, uint256 ticks_) {
        (gas_, out_, ticks_) = _takerSwapRun(_swapCall(_swapParams(true, amountIn, taker)));
    }

    function _hintedRun(uint128 amountIn, uint16 kStar) internal returns (uint256 gas_, uint256 out_, uint256 ticks_) {
        (gas_, out_, ticks_) =
            _takerSwapRun(abi.encodeCall(IUniPoolPairCore.swapWithHint, (_swapParams(true, amountIn, taker), kStar)));
    }

    function _takerSwapRun(bytes memory data) internal returns (uint256 gas_, uint256 out_, uint256 ticks_) {
        uint256 before = token0.balanceOf(taker);
        vm.recordLogs();
        vm.prank(taker);
        (gas_,) = _measureCall(address(pair), data);
        out_ = token0.balanceOf(taker) - before;
        (ticks_,,) = _fillCounts();
    }

    function _fillCounts() internal returns (uint256 ticks_, uint256 fills_, uint256 flips_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        int24 last;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                int24 tick = int24(uint24(uint256(logs[i].topics[1]) >> 232));
                if (fills_ == 0 || tick != last) ticks_++;
                last = tick;
                fills_++;
            } else if (logs[i].topics[0] == IUniPoolPairCore.OrderFlipped.selector) {
                flips_++;
            }
        }
    }

    function _hasLog(bytes32 selector) internal returns (bool found_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == selector) return true;
        }
    }

    function _record(string memory id, string memory variant, uint256 gasUsed) internal view {
        _log(_rowName(id, variant), "ok", gasUsed);
    }

    function _recordView(string memory id, string memory variant, uint256 gasUsed) internal view {
        _log(string.concat("v_", _rowName(id, variant)), "ok", gasUsed);
    }

    function _recordRevert(string memory id, string memory variant, bytes4 selector, uint256 gasUsed) internal view {
        _log(_rowName(id, variant), string.concat("revert:", vm.toString(abi.encodePacked(selector))), gasUsed);
    }

    function _recordSkip(string memory id, string memory variant, string memory reason) internal view {
        _log(_rowName(id, variant), string.concat("skip:", reason), 0);
    }

    function _recordFact(string memory id, string memory variant, string memory fact, uint256 value) internal view {
        console2.log(string.concat("FACT|", stateName, "|", _rowName(id, variant), "|", fact, "|"), value);
    }

    function _rowName(string memory id, string memory variant) internal pure returns (string memory op_) {
        op_ = bytes(variant).length == 0 ? id : string.concat(id, " ", variant);
    }

    function _log(string memory op, string memory status, uint256 gasUsed) internal view virtual {
        console2.log(string.concat("BENCH|", stateName, "|", op, "|", status, "|"), gasUsed);
    }

    function _tryMeasureCall(address target, uint256 value, bytes memory data)
        internal
        returns (bool ok_, uint256 gas_, bytes memory ret_)
    {
        assembly ("memory-safe") {
            if iszero(extcodesize(target)) { revert(0, 0) }
            let g := gas()
            ok_ := call(gas(), target, value, add(data, 0x20), mload(data), 0, 0)
            gas_ := sub(g, gas())
            ret_ := mload(0x40)
            mstore(ret_, returndatasize())
            returndatacopy(add(ret_, 0x20), 0, returndatasize())
            mstore(0x40, add(add(ret_, 0x20), and(add(returndatasize(), 0x1f), not(0x1f))))
        }
    }

    function _measureCall(address target, uint256 value, bytes memory data)
        internal
        returns (uint256 gas_, bytes memory ret_)
    {
        bool ok;
        (ok, gas_, ret_) = _tryMeasureCall(target, value, data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret_, 0x20), mload(ret_))
            }
        }
    }

    function _measureCall(address target, bytes memory data) internal returns (uint256 gas_, bytes memory ret_) {
        (gas_, ret_) = _measureCall(target, 0, data);
    }

    function _recordCall(string memory id, string memory variant, address target, bytes memory data)
        internal
        returns (bytes memory ret_)
    {
        uint256 used;
        (used, ret_) = _measureCall(target, 0, data);
        _record(id, variant, used);
    }

    function _recordCallAs(string memory id, string memory variant, address who, address target, bytes memory data)
        internal
        returns (bytes memory ret_)
    {
        vm.prank(who);
        ret_ = _recordCall(id, variant, target, data);
    }

    function _swapCall(SwapParams memory params) internal pure returns (bytes memory data_) {
        data_ = abi.encodeWithSignature("swap((uint128,uint128,bool,address,bytes))", params);
    }

    function _swapCall(SwapParams memory params, uint16 maxFillTicks) internal pure returns (bytes memory data_) {
        data_ = abi.encodeWithSignature("swap((uint128,uint128,bool,address,bytes),uint16)", params, maxFillTicks);
    }

    function _liquidateCall(uint256 iter) internal pure returns (bytes memory data_) {
        data_ = iter == 0 ? abi.encodeWithSignature("liquidate()") : abi.encodeWithSignature("liquidate(uint256)", iter);
    }

    function _borrowCall(BorrowParams memory params) internal pure returns (bytes memory data_) {
        data_ = abi.encodeWithSignature("borrow((bool,(uint128,int24,uint128),address,address,bytes))", params);
    }

    function _capacityHintsRefused() internal view returns (bool refused_) {
        (, uint64 gamma,,,,) = pair.getCurveParams();
        refused_ = gamma > MAX_GAMMA_SMALL;
    }

    function _loanSize(bool isToken0, int24 tick, uint128 want, uint256 perRange) internal returns (uint128 size_) {
        uint256 snap = vm.snapshotState();
        size_ = _loanFit(isToken0, tick, want, perRange);
        vm.revertToState(snap);
    }

    function _loansUpTo(bool isToken0, uint256 n, uint128 want, int24 first, uint256 perRange)
        internal
        returns (LoanParams[] memory loans_)
    {
        uint256 snap = vm.snapshotState();
        loans_ = _loansAt(n, want, first, perRange);
        uint128 size = want;
        for (uint256 i; i < n; ++i) {
            uint128 fits = _loanFit(isToken0, loans_[i].liquidationTick, want, perRange);
            if (fits < size) size = fits;
        }
        for (uint256 i; i < n; ++i) {
            loans_[i].amountOut = size;
        }
        vm.revertToState(snap);
    }

    function _lentSize(bool inputIsToken0, int24 tick, uint128 want) internal returns (uint128 size_) {
        uint256 snap = vm.snapshotState();
        (uint256 onTick, uint256 inRange) = pair.getAvailableLentOrder(tick, inputIsToken0);
        uint256 room = FixedPointMathLib.min(onTick, inRange);
        size_ = want <= room ? want : SafeCast.toUint128(room * 99 / 100);
        vm.revertToState(snap);
    }

    function _loanFit(bool isToken0, int24 tick, uint128 want, uint256 perRange) internal view returns (uint128 size_) {
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, isToken0);
        uint256 room = FixedPointMathLib.min(onTick, inRange / perRange);
        size_ = want <= room ? want : SafeCast.toUint128(room * 99 / 100);
    }

    function _spotTickAfterSwap(bool isToken0Out, uint128 amountIn) internal returns (int24 tick_) {
        uint256 snap = vm.snapshotState();
        _swap(taker2, isToken0Out, amountIn);
        tick_ = _spotTick();
        vm.revertToState(snap);
    }

    function _capacityModel() internal view returns (IUniPoolCapacityModelCurve model_) {
        model_ = IUniPoolCapacityModelCurve(address(pair.getCapacityModel()));
    }

    function _loansAt(uint256 n, uint128 amount, int24 first, uint256 perRange)
        internal
        pure
        returns (LoanParams[] memory loans_)
    {
        loans_ = new LoanParams[](n);
        for (uint256 i; i < n; ++i) {
            int24 tick = first + int24(int256((i / perRange) * 10 + (i % perRange)));
            loans_[i] = LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        }
    }

    function _borrowData(address who, bool isToken0, LoanParams[] memory loans)
        internal
        pure
        returns (bytes memory data_)
    {
        if (loans.length == 1) {
            data_ = abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128),address,address,bytes))",
                BorrowParams({ isToken0: isToken0, loanParams: loans[0], owner: who, to: who, callbackData: "" })
            );
        } else {
            data_ = abi.encodeWithSignature(
                "borrow((bool,(uint128,int24,uint128)[],address,address,bytes))",
                BorrowMultipleParams({ isToken0: isToken0, loanParams: loans, owner: who, to: who, callbackData: "" })
            );
        }
    }

    function _actorCall(IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data)
        internal
        view
        returns (bytes memory call_)
    {
        call_ = abi.encodeCall(GasBenchHintActor.run, (_capacityModel(), address(pair), hints, data));
    }

    function _callWithHints(IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data)
        internal
        returns (uint256 gas_)
    {
        bytes memory encoded = _actorCall(hints, data);
        vm.recordLogs();
        (gas_,) = _measureCall(address(hintActor), encoded);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        LoanBook.ingest(LoanBook.BOOK, address(pair), logs);
        OrderBook.ingest(OrderBook.BOOK, address(pair), logs);
    }

    function _batchOf(LoanId loanId) internal view returns (bytes memory batch_) {
        batch_ = LoanBook.batchOf(address(pair), loanId);
    }

    function _keep(bytes memory batch) internal {
        LoanBook.keep(LoanBook.BOOK, address(pair), batch);
    }

    function _unhintedThenHinted(
        string memory row,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        bytes memory data
    ) internal returns (uint256 unhinted_, uint256 hinted_) {
        IUniPoolCapacityModelCurve.CapacityHint[] memory none;
        uint256 snap = vm.snapshotState();
        unhinted_ = _callWithHints(none, data);
        bytes32 holdings = _holdingsOf(address(hintActor));
        _assertPoolNotShort(string.concat(row, ": the pool is not short, unhinted"));
        vm.revertToState(snap);
        hinted_ = _callWithHints(hints, data);
        assertEq(
            _holdingsOf(address(hintActor)), holdings, string.concat(row, ": hinted holdings == unhinted holdings")
        );
        _assertPoolNotShort(string.concat(row, ": the pool is not short, hinted"));
    }

    function _hintedVsUnhinted(
        string memory id,
        string memory variant,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        bytes memory data
    ) internal {
        (uint256 unhinted, uint256 hinted) = _unhintedThenHinted(_rowName(id, variant), hints, data);
        _record(id, string.concat(variant, "/unhinted"), unhinted);
        _record(id, string.concat(variant, "/hinted"), hinted);
    }

    function _holdingsOf(address owner) internal view returns (bytes32 holdings_) {
        holdings_ = keccak256(abi.encode(token0.balanceOf(owner), token1.balanceOf(owner)));
        LoanId[] memory loans = OwnedLoans.ids(pair, owner);
        for (uint256 i; i < loans.length; ++i) {
            holdings_ = keccak256(abi.encode(holdings_, loans[i], pair.getLoan(loans[i])));
        }
        for (uint256 orderId = 1; orderId < pair.getNextOrderId(); ++orderId) {
            Order memory order = pair.getOrder(orderId);
            if (order.owner == owner) holdings_ = keccak256(abi.encode(holdings_, orderId, order));
        }
    }

    function _restingOrdersOf(address owner) internal view returns (uint256 count_) {
        for (uint256 orderId = 1; orderId < pair.getNextOrderId(); ++orderId) {
            if (pair.getOrder(orderId).owner == owner) ++count_;
        }
    }

    function _assertPoolNotShort(string memory label) internal view {
        _assertSideNotShort(token0, true, label);
        _assertSideNotShort(token1, false, label);
    }

    function _assertSideNotShort(MockERC20Flex token, bool isToken0, string memory label) internal view {
        (uint128 orderBalance, uint128 collateralBalance, uint128 supplyBalance,,, uint256 fillClaimsOwed) =
            pair.getSideLedger(isToken0);
        uint256 senior = uint256(orderBalance) + collateralBalance + supplyBalance + fillClaimsOwed
            + pair.getRealizedFeeReserve(isToken0);
        assertGe(token.balanceOf(address(pair)), senior, label);
    }

    function _captureBorrowCtx(bool isToken0, int24 tick)
        internal
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        ctx_ = _captureBorrowCtxOf(_borrowData(address(hintActor), isToken0, _loansAt(1, 1e18, tick, 1)), tick);
    }

    function _captureBorrowCtxOf(bytes memory data, int24 tick)
        internal
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        uint256 snap = vm.snapshotState();
        _installCapacitySpy(tick);
        (bool ok, bytes memory ret) = address(hintActor)
            .call(
                abi.encodeCall(
                    GasBenchHintActor.run,
                    (
                        IUniPoolCapacityModelCurve(address(0)),
                        address(pair),
                        new IUniPoolCapacityModelCurve.CapacityHint[](0),
                        data
                    )
                )
            );
        if (!ok && ret.length > 4 && bytes4(ret) == CapacityContextSpy.CapturedBorrow.selector) {
            ctx_ = abi.decode(_stripSelector(ret), (ICapacityModel.BorrowCapacityContext));
        }
        vm.revertToState(snap);
        assertEq(ctx_.tick, tick, "borrow context captured");
    }

    function _captureOrderCtx(bool inputIsToken0, int24 tick)
        internal
        returns (ICapacityModel.OrderCapacityContext memory ctx_)
    {
        uint256 snap = vm.snapshotState();
        _installCapacitySpy(tick);
        vm.prank(address(hintActor));
        (bool ok, bytes memory ret) = address(pair)
            .call(abi.encodeCall(IUniPoolPairCore.placeOrder, (inputIsToken0, tick, 1e18, true, address(0))));
        if (!ok && ret.length > 4 && bytes4(ret) == CapacityContextSpy.CapturedOrder.selector) {
            ctx_ = abi.decode(_stripSelector(ret), (ICapacityModel.OrderCapacityContext));
        }
        vm.revertToState(snap);
        assertEq(ctx_.tick, tick, "order context captured");
    }

    function _borrowHints(ICapacityModel.BorrowCapacityContext memory ctx, LoanParams[] memory loans)
        internal
        view
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        IUniPoolCapacityModelCurve model = _capacityModel();
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](loans.length);
        for (uint256 i; i < loans.length; ++i) {
            int24 tick = loans[i].liquidationTick;
            (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(tick, ctx.grid);
            if (ctx.currentTick + 1 > lower) lower = ctx.currentTick + 1;
            (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (tick, lower, upper);
            hints_[i] = IUniPoolCapacityModelCurve.CapacityHint({
                isOrder: false, isToken0: ctx.isToken0, tick: tick, legs: model.curveBorrowHints(ctx)
            });
        }
    }

    function _orderHint(ICapacityModel.OrderCapacityContext memory ctx)
        internal
        view
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints_[0] = IUniPoolCapacityModelCurve.CapacityHint({
            isOrder: true, isToken0: ctx.inputIsToken0, tick: ctx.tick, legs: _capacityModel().curveOrderHints(ctx)
        });
    }

    function _borrowMaxes(int24 tick, bool isToken0, uint256 legs)
        internal
        returns (uint256 exact_, uint256 certified_)
    {
        IUniPoolCapacityModelCurve model = _capacityModel();
        (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacitiesHinted(_captureBorrowCtx(isToken0, tick), legs);
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, isToken0);
        exact_ = FixedPointMathLib.min(onTick, inRange);
        vm.mockCall(
            address(model),
            abi.encodeWithSelector(ICapacityModel.grossBorrowCapacity.selector),
            abi.encode(tickCap, rangeCap)
        );
        (onTick, inRange) = pair.getAvailableBorrow(tick, isToken0);
        vm.clearMockedCalls();
        certified_ = FixedPointMathLib.min(onTick, inRange);
    }

    function _orderMaxes(int24 tick, bool inputIsToken0, uint256 legs)
        internal
        returns (uint256 exact_, uint256 certified_)
    {
        IUniPoolCapacityModelCurve model = _capacityModel();
        (uint256 tickCap, uint256 rangeCap) =
            model.curveOrderCapacitiesHinted(_captureOrderCtx(inputIsToken0, tick), legs);
        (uint256 onTick, uint256 inRange) = pair.getAvailableLentOrder(tick, inputIsToken0);
        exact_ = FixedPointMathLib.min(onTick, inRange);
        vm.mockCall(
            address(model),
            abi.encodeWithSelector(ICapacityModel.grossOrderCapacity.selector),
            abi.encode(tickCap, rangeCap)
        );
        (onTick, inRange) = pair.getAvailableLentOrder(tick, inputIsToken0);
        vm.clearMockedCalls();
        certified_ = FixedPointMathLib.min(onTick, inRange);
    }

    function _logCertifiedShare(string memory row, uint256 exact, uint256 certified) internal pure {
        assertGt(exact, 0, string.concat(row, ": the exact Max is positive"));
        assertLe(certified, exact, string.concat(row, ": the certified Max is not above the exact Max"));
        console2.log(
            string.concat(row, ": exact Max, certified Max, certified share (ppm)"),
            exact,
            certified,
            certified * 1e6 / exact
        );
    }

    function _installCapacitySpy(int24 captureTick) internal {
        factory.setCapacityModel(address(new CapacityContextSpy(captureTick)), _pairs());
    }

    function _stripSelector(bytes memory ret) internal pure returns (bytes memory tail_) {
        tail_ = new bytes(ret.length - 4);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = ret[i + 4];
        }
    }
}
