// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanParams, PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

contract UniPoolPairFloorPricedBorrowTest is Test {
    uint128 internal constant GENESIS_AMOUNT0 = 1e32;
    uint128 internal constant GENESIS_AMOUNT1 = 1e15;
    uint32 internal constant BASE_RATE_BPS = 10_000;
    uint256 internal constant ACCRUAL = 3 * 365 days;
    uint128 internal constant STANDING_LOAN = 1e28;
    uint128 internal constant LOAN = 1e24;
    uint256 internal constant TICKS_COUNTED = 150;
    uint256 internal constant CURVE_ZERO_TICKS_AT_GENESIS = 91;
    int24 internal constant FIRST_TICK_THE_CURVE_PRICES = 74;
    int24 internal constant LAST_TICK_THE_CURVE_ZEROES = 103;
    uint128 internal constant TOKEN1_AT_GENESIS = 1e15;
    uint128 internal constant TOKEN0_AT_PRICE_SCALE_1E34 = 1e31;
    uint128 internal constant TOKEN0_AT_PRICE_SCALE_1E33 = 1e30;
    int24 internal constant TEN_TIMES_THE_FLOOR = 230;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;

    int24 internal pricedAtParTick;
    int24 internal unaffectedTick;

    function setUp() public {
        vm.warp(1_700_000_000);
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, GENESIS_AMOUNT0);
        token1.mint(owner, GENESIS_AMOUNT1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.interest.interestRateBaseBps = BASE_RATE_BPS;
        (pair,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, GENESIS_AMOUNT0, GENESIS_AMOUNT1, lp, config
        );
        (, int24 minTick,,) = pair.getTickGrid();
        pricedAtParTick = minTick + 120;
        unaffectedTick = minTick + 300;
        token1.mint(borrower, type(uint128).max);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
        _borrowToken0(STANDING_LOAN, unaffectedTick);
    }

    function _borrowToken0(uint128 amount, int24 tick) internal {
        vm.prank(borrower);
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }

    function _pairAtGenesis(uint128 amount0, uint128 amount1) internal returns (IUniPoolPair pair_) {
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        t0.mint(owner, amount0);
        t1.mint(owner, amount1);
        t0.approve(address(factory), type(uint256).max);
        t1.approve(address(factory), type(uint256).max);
        (pair_,) = createOpenPairWithConfig(
            factory, address(t0), address(t1), 10_000, amount0, amount1, lp, unguardedPairCreationConfig()
        );
    }

    function _zeroToken0Ticks(IUniPoolPair target)
        internal
        view
        returns (uint256 zeros_, int24 firstPriced_, int24 lastZero_)
    {
        (, int24 minTick,,) = target.getTickGrid();
        bool priced;
        for (uint256 i; i < TICKS_COUNTED; ++i) {
            int24 tick = minTick + int24(int256(i));
            (uint256 onTick,) = target.getAvailableBorrow(tick, true);
            if (onTick == 0) {
                ++zeros_;
                lastZero_ = tick;
            } else if (!priced) {
                (priced, firstPriced_) = (true, tick);
            }
        }
    }

    function _firstBorrowableToken0Tick(IUniPoolPair target) internal view returns (int24 tick_) {
        (, int24 minTick,,) = target.getTickGrid();
        for (tick_ = minTick; tick_ < minTick + 2 * TEN_TIMES_THE_FLOOR; ++tick_) {
            (uint256 onTick,) = target.getAvailableBorrow(tick_, true);
            if (onTick != 0) return tick_;
        }
        revert("no borrowable token0 tick");
    }

    function _accrueUntilFloorPriced(int24 tick) internal {
        vm.warp(vm.getBlockTimestamp() + ACCRUAL);
        pair.updateState();
        uint256 multiplier = pair.getInterestMultiplier0();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairPriceTooSmall.selector);
        pair.calcPriceAtTick(tick, multiplier, RAY, true);
    }

    function _assertBorrowable(int24 tick) internal {
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, true);
        assertGe(onTick, LOAN);
        assertGe(inRange, LOAN);
        _borrowToken0(LOAN, tick);
    }

    function test_getAvailableBorrow_curveModelPricesNinetyOneOfTheLowestToken0TicksAtZeroFromGenesis() public {
        (, int24 minTick,,) = pair.getTickGrid();
        assertEq(pair.getInterestMultiplier0(), RAY);

        (uint256 zeros, int24 firstPriced, int24 lastZero) = _zeroToken0Ticks(pair);
        assertEq(zeros, CURVE_ZERO_TICKS_AT_GENESIS);
        assertEq(firstPriced, minTick + FIRST_TICK_THE_CURVE_PRICES);
        assertEq(lastZero, minTick + LAST_TICK_THE_CURVE_ZEROES);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, true, firstPriced - 1, LOAN, 0
            )
        );
        _borrowToken0(LOAN, firstPriced - 1);
        _assertBorrowable(unaffectedTick);
    }

    function test_getAvailableBorrow_token0LendingStartsOnTheFloorAtGenesisFromAPriceScaleOf1e34() public {
        IUniPoolPair atFloor = _pairAtGenesis(TOKEN0_AT_PRICE_SCALE_1E34, TOKEN1_AT_GENESIS);
        IUniPoolPair aboveFloor = _pairAtGenesis(TOKEN0_AT_PRICE_SCALE_1E33, TOKEN1_AT_GENESIS);
        (, int24 minTick,,) = atFloor.getTickGrid();

        (uint256 zeros, int24 firstPriced, int24 lastZero) = _zeroToken0Ticks(atFloor);
        assertEq(zeros, CURVE_ZERO_TICKS_AT_GENESIS);
        assertEq(firstPriced, minTick + FIRST_TICK_THE_CURVE_PRICES);
        assertEq(lastZero, minTick + LAST_TICK_THE_CURVE_ZEROES);
        assertGe(_firstBorrowableToken0Tick(aboveFloor), minTick + TEN_TIMES_THE_FLOOR);
    }

    function test_borrow_curveModelRefusesAFloorPricedTickAsExceedsMaxBorrowableOnceInterestAccrues() public {
        _assertBorrowable(pricedAtParTick);
        _accrueUntilFloorPriced(pricedAtParTick);

        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(pricedAtParTick, true);
        assertEq(onTick, 0);
        assertEq(inRange, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, true, pricedAtParTick, LOAN, 0
            )
        );
        _borrowToken0(LOAN, pricedAtParTick);

        _assertBorrowable(unaffectedTick);
    }
}
