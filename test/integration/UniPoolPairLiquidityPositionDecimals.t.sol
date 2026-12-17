// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, FlipCell, LiquidityPosition } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { RegisteredWeightFixture } from "./UniPoolPairRegisteredWeightClaims.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract LiquidityPositionDecimalsFixture is RegisteredWeightFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant STEPS = 14;

    int24 internal tick;
    uint256 internal valueIn;
    uint256 internal valueOut;
    uint256 internal ops;

    function _owner(uint256 i) internal view returns (address owner_) {
        owner_ = i % 3 == 0 ? makerA : (i % 3 == 1 ? makerB : makerC);
    }

    function _unit(bool isToken0) internal view returns (uint256 unit_) {
        unit_ = 10 ** (isToken0 ? token0.decimals() : token1.decimals());
    }

    function _value(uint256 amount0, uint256 amount1) internal view returns (uint256 value_) {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        value_ =
            amount0 * 10 ** (18 - token0.decimals()) + (amount1 * 10 ** (18 - token1.decimals())).fullMulDiv(b, WAD);
    }

    function _dust() internal view returns (uint256 dust_) {
        dust_ = _value(1, 1) + 2;
    }

    function _deposit(address who, uint256 a0, uint256 a1) internal returns (bool ok_, uint256 used0_, uint256 used1_) {
        token0.mint(who, a0);
        token1.mint(who, a1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.placeLiquidity(tick, uint128(a0), uint128(a1), 0, address(0)) returns (
            uint128, uint128 used0, uint128 used1
        ) {
            (ok_, used0_, used1_) = (true, used0, used1);
            valueIn += _value(used0, used1);
            ops++;
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                    || sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "a deposit fails only its declared gates"
            );
        }
        vm.stopPrank();
    }

    function _closeSome(address who, uint256 fractionWad) internal returns (uint256 paid0_, uint256 paid1_) {
        vm.prank(who);
        try pair.closeLiquidity(tick, fractionWad, address(0)) returns (uint256 paid0, uint256 paid1) {
            (paid0_, paid1_) = (paid0, paid1);
            valueOut += _value(paid0, paid1);
            ops++;
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                "a close fails only its declared gates"
            );
        }
    }

    function _fillAt(bool isToken0Out, uint256 amountIn) internal {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({
                isToken0Out: isToken0Out, tick: tick, amountIn: uint128(amountIn), amountOut: 0, to: taker
            })
        ) {
            ops++;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairInsufficientOutput.selector, "fill fails only empty");
        }
        vm.stopPrank();
    }

    function _liveShares(address who) internal view returns (uint256 shares_) {
        LiquidityPosition memory p = _view().getLiquidityPosition(who, tick);
        if (p.generation == _cell(tick).generation) shares_ = p.shares;
    }

    function _legsEmpty() internal view returns (bool empty_) {
        FlipCell memory c = _cell(tick);
        empty_ = c.idle0 == 0 && c.idle1 == 0 && _view().getExecBucketDead(tick, true).potNorm == 0
            && _view().getExecBucketDead(tick, false).potNorm == 0;
    }

    function _assertState() internal view {
        uint256 sum = _liveShares(makerA) + _liveShares(makerB) + _liveShares(makerC);
        assertEq(sum, _cell(tick).totalShares, "the positions hold exactly the supply");
        if (sum == 0) assertTrue(_legsEmpty(), "a cell without shares holds nothing");
        _assertPoolNotShort();
        (int256 ownerless0,) = _view().getRoundingSurplus(true);
        (int256 ownerless1,) = _view().getRoundingSurplus(false);
        assertGe(ownerless0, 0, "token0 claims exceed assets");
        assertGe(ownerless1, 0, "token1 claims exceed assets");
    }

    function _amount(bool isToken0, uint256 seed) internal view returns (uint256 amount_) {
        (uint128 min0, uint128 min1) = _view().getMinTokenAmounts();
        uint256 min = isToken0 ? min0 : min1;
        amount_ = min * 3 + seed % (5000 * _unit(isToken0)) + seed % 997;
    }

    function _step(uint256 seed) internal {
        uint256 op = seed % 5;
        address who = _owner(seed >> 8);
        if (op == 0) {
            bool both = _cell(tick).totalShares != 0;
            _deposit(who, _amount(true, seed >> 16), both ? _amount(false, seed >> 32) : 0);
        } else if (op == 1) {
            _fillAt(true, _amount(false, seed >> 16) / 3);
        } else if (op == 2) {
            _fillAt(false, _amount(true, seed >> 16) / 3);
        } else if (op == 3) {
            _closeSome(who, bound(seed >> 40, 1, WAD));
        } else {
            _closeSome(who, WAD);
        }
        _assertState();
    }

    function _run(uint256 seed) internal {
        tick = _spotTick();
        _deposit(makerA, _amount(true, seed), 0);
        _assertState();
        for (uint256 i; i < STEPS; i++) {
            _step(uint256(keccak256(abi.encode(seed, i))));
        }
        for (uint256 i; i < 3; i++) {
            if (_liveShares(_owner(i)) != 0) _closeSome(_owner(i), WAD);
            _assertState();
        }
        assertEq(_cell(tick).totalShares, 0, "every share redeemed");
        assertTrue(_legsEmpty(), "the last redeemer empties the cell");
        assertLe(valueOut, valueIn, "at zero fees the positions never take out more value than they put in");
        assertGe(valueOut + ops * 4 * _dust(), valueIn, "the floors cost the positions only raw-unit dust per op");
    }

    function _seed(uint256 seed) internal returns (uint256 steps_) {
        tick = _spotTick();
        _deposit(makerA, _amount(true, seed), 0);
        for (uint256 i; i < 6; i++) {
            uint256 s = uint256(keccak256(abi.encode(seed, i)));
            if (s % 3 == 0) _fillAt(true, _amount(false, s >> 16) / 4);
            else if (s % 3 == 1) _fillAt(false, _amount(true, s >> 16) / 4);
            else _deposit(makerB, _amount(true, s >> 16), _amount(false, s >> 32));
            steps_++;
        }
        _assertState();
    }

    function _depositThenRedeemGainsNothing(uint256 seed, uint256 a0, uint256 a1) internal {
        _seed(seed);
        a0 = bound(a0, 1, 50_000 * _unit(true));
        a1 = bound(a1, 1, 50_000 * _unit(false));
        (bool ok, uint256 used0, uint256 used1) = _deposit(makerC, a0, _cell(tick).totalShares == 0 ? 0 : a1);
        if (!ok) return;
        (uint256 paid0, uint256 paid1) = _closeSome(makerC, WAD);
        assertLe(paid0, used0, "a round trip never returns more token0 than it pulled");
        assertLe(paid1, used1, "a round trip never returns more token1 than it pulled");
        _assertState();
    }

    function _depositThenRedeemLosesOnlyDust(uint256 seed, uint256 a0, uint256 a1) internal {
        _seed(seed);
        a0 = bound(a0, 1, 50_000 * _unit(true));
        a1 = bound(a1, 1, 50_000 * _unit(false));
        (bool ok, uint256 used0, uint256 used1) = _deposit(makerC, a0, _cell(tick).totalShares == 0 ? 0 : a1);
        if (!ok) return;
        (uint256 paid0, uint256 paid1) = _closeSome(makerC, WAD);
        assertGe(_value(paid0, paid1) + 2 * 4 * _dust(), _value(used0, used1), "a round trip loses only raw-unit dust");
        _assertState();
    }

    function _joinKeepsThePotNormPerShare(uint256 seed, uint256 a0, uint256 a1) internal {
        _seed(seed);
        a0 = bound(a0, 1, 50_000 * _unit(true));
        a1 = bound(a1, 1, 50_000 * _unit(false));
        uint256 supply = _cell(tick).totalShares;
        uint256 pot0 = _view().getExecBucketDead(tick, true).potNorm;
        uint256 pot1 = _view().getExecBucketDead(tick, false).potNorm;
        (bool ok,,) = _deposit(makerC, a0, supply == 0 ? 0 : a1);
        if (!ok || supply == 0) return;
        uint256 supplyAfter = _cell(tick).totalShares;
        assertGe(
            _view().getExecBucketDead(tick, true).potNorm * supply, pot0 * supplyAfter, "token0 pot norm per share fell"
        );
        assertGe(
            _view().getExecBucketDead(tick, false).potNorm * supply,
            pot1 * supplyAfter,
            "token1 pot norm per share fell"
        );
    }

    function _closeKeepsThePotNormPerShare(uint256 seed, uint256 fractionWad, bool second) internal {
        _seed(seed);
        address who = second ? makerB : makerA;
        uint256 supply = _cell(tick).totalShares;
        if (_liveShares(who) == 0 || _liveShares(who) == supply) return;
        uint256 pot0 = _view().getExecBucketDead(tick, true).potNorm;
        uint256 pot1 = _view().getExecBucketDead(tick, false).potNorm;
        _closeSome(who, bound(fractionWad, 1, WAD));
        uint256 supplyAfter = _cell(tick).totalShares;
        uint256 pot0After = _view().getExecBucketDead(tick, true).potNorm;
        uint256 pot1After = _view().getExecBucketDead(tick, false).potNorm;
        if (pot0After != 0) {
            assertGe(pot0After * supply, pot0 * supplyAfter, "a close lowered the token0 pot per share");
        }
        if (pot1After != 0) {
            assertGe(pot1After * supply, pot1 * supplyAfter, "a close lowered the token1 pot per share");
        }
        _assertState();
    }

    function _joinNeverDilutes(uint256 seed, uint256 a0, uint256 a1) internal {
        _seed(seed);
        a0 = bound(a0, 1, 50_000 * _unit(true));
        a1 = bound(a1, 1, 50_000 * _unit(false));
        uint256[4] memory before;
        (before[0], before[1]) = _view().previewLiquidityClose(makerA, tick, WAD);
        (before[2], before[3]) = _view().previewLiquidityClose(makerB, tick, WAD);
        (bool ok,,) = _deposit(makerC, a0, _cell(tick).totalShares == 0 ? 0 : a1);
        if (!ok) return;
        uint256[4] memory after_;
        (after_[0], after_[1]) = _view().previewLiquidityClose(makerA, tick, WAD);
        (after_[2], after_[3]) = _view().previewLiquidityClose(makerB, tick, WAD);
        for (uint256 i; i < 4; i++) {
            assertGe(after_[i] + 1, before[i], "a join never dilutes a holder beyond one floor");
        }
        _assertState();
    }
}

contract UniPoolPairLiquidityPositionDecimals18Test is LiquidityPositionDecimalsFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18 + 777_777, 1_000_000e18 + 333_333);
    }

    function testFuzz_placeFillClose_neverShortAndNeverGains(uint256 seed) public {
        _run(seed);
    }

    function testFuzz_depositThenRedeem_gainsNothing(uint256 seed, uint256 a0, uint256 a1) public {
        _depositThenRedeemGainsNothing(seed, a0, a1);
    }

    function testFuzz_depositThenRedeem_losesOnlyDust(uint256 seed, uint256 a0, uint256 a1) public {
        _depositThenRedeemLosesOnlyDust(seed, a0, a1);
    }

    function testFuzz_join_neverLowersThePotNormPerShare(uint256 seed, uint256 a0, uint256 a1) public {
        _joinKeepsThePotNormPerShare(seed, a0, a1);
    }

    function testFuzz_close_neverLowersThePotNormPerShare(uint256 seed, uint256 fractionWad, bool second) public {
        _closeKeepsThePotNormPerShare(seed, fractionWad, second);
    }

    function testFuzz_join_neverDilutesTheHolders(uint256 seed, uint256 a0, uint256 a1) public {
        _joinNeverDilutes(seed, a0, a1);
    }

    function test_placeLiquidity_supplyPastUint128_revertsInvalidAmount() public {
        tick = _spotTick();
        uint128 half = uint128(1 << 127);
        token0.mint(makerA, uint256(half) * 2);
        vm.startPrank(makerA);
        token0.approve(address(pair), type(uint256).max);
        pair.placeLiquidity(tick, half, 0, 0, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeLiquidity(tick, half, 0, 0, address(0));
        vm.stopPrank();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        _view().previewLiquidityDeposit(tick, half, 0);
    }
}

contract UniPoolPairLiquidityPositionDecimals6Test is LiquidityPositionDecimalsFixture {
    function setUp() public {
        _deploy(6, 18, 2_000_000e6 + 777, 1000e18 + 333_333);
    }

    function test_placeLiquidity_joinBoundByALegFilledToItsFloor_losesOnlyDust() public {
        tick = _spotTick();
        factory.setMinTokenAmount(true, 10e6, _pairs());
        _place(makerA, 100_000_000e6, tick, false);
        _deposit(makerB, 1000e6, 0);
        uint256 resting = 100_001_000e6;
        uint256 keep = FixedPointMathLib.max(10e6, ExecMath._residualKeep(ExecMath.MIN_ENTRY_FACTOR, RAY, resting));
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        _fillAt(true, Sweep._outToIn(true, resting - keep - 1, b, 1e12, 1));
        assertEq(_view().getExecBucketDead(tick, true).scale, 1, "the token0 leg filled to its floor rescaled");
        (uint256 x0, uint256 x1) = _view().previewLiquidityClose(makerB, tick, WAD);
        (bool ok, uint256 used0, uint256 used1) = _deposit(makerC, x0, x1 * 2);
        assertTrue(ok, "the join lands");
        (uint256 paid0, uint256 paid1) = _closeSome(makerC, WAD);
        assertGe(_value(paid0, paid1) + 2 * 4 * _dust(), _value(used0, used1), "a round trip loses only raw-unit dust");
        _assertState();
    }

    function test_placeLiquidity_emptyCellMintPastUint128_revertsInvalidAmount() public {
        tick = _spotTick();
        uint128 amount = uint128(uint256(type(uint128).max) / 1e12 + 1);
        token0.mint(makerA, amount);
        vm.startPrank(makerA);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.placeLiquidity(tick, amount, 0, 0, address(0));
        vm.stopPrank();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        _view().previewLiquidityDeposit(tick, amount, 0);
    }

    function testFuzz_placeFillClose_neverShortAndNeverGains(uint256 seed) public {
        _run(seed);
    }

    function testFuzz_depositThenRedeem_gainsNothing(uint256 seed, uint256 a0, uint256 a1) public {
        _depositThenRedeemGainsNothing(seed, a0, a1);
    }

    function testFuzz_depositThenRedeem_losesOnlyDust(uint256 seed, uint256 a0, uint256 a1) public {
        _depositThenRedeemLosesOnlyDust(seed, a0, a1);
    }

    function testFuzz_join_neverLowersThePotNormPerShare(uint256 seed, uint256 a0, uint256 a1) public {
        _joinKeepsThePotNormPerShare(seed, a0, a1);
    }

    function testFuzz_close_neverLowersThePotNormPerShare(uint256 seed, uint256 fractionWad, bool second) public {
        _closeKeepsThePotNormPerShare(seed, fractionWad, second);
    }

    function testFuzz_join_neverDilutesTheHolders(uint256 seed, uint256 a0, uint256 a1) public {
        _joinNeverDilutes(seed, a0, a1);
    }
}

contract UniPoolPairLiquidityPositionDecimals8Test is LiquidityPositionDecimalsFixture {
    function setUp() public {
        _deploy(8, 18, 200e8 + 77, 2_000_000e18 + 333_333);
    }

    function testFuzz_placeFillClose_neverShortAndNeverGains(uint256 seed) public {
        _run(seed);
    }

    function testFuzz_depositThenRedeem_gainsNothing(uint256 seed, uint256 a0, uint256 a1) public {
        _depositThenRedeemGainsNothing(seed, a0, a1);
    }

    function testFuzz_depositThenRedeem_losesOnlyDust(uint256 seed, uint256 a0, uint256 a1) public {
        _depositThenRedeemLosesOnlyDust(seed, a0, a1);
    }

    function testFuzz_join_neverLowersThePotNormPerShare(uint256 seed, uint256 a0, uint256 a1) public {
        _joinKeepsThePotNormPerShare(seed, a0, a1);
    }

    function testFuzz_close_neverLowersThePotNormPerShare(uint256 seed, uint256 fractionWad, bool second) public {
        _closeKeepsThePotNormPerShare(seed, fractionWad, second);
    }

    function testFuzz_join_neverDilutesTheHolders(uint256 seed, uint256 a0, uint256 a1) public {
        _joinNeverDilutes(seed, a0, a1);
    }
}

contract UniPoolPairLiquidityPositionMinTokenTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    uint256 internal precision0;
    uint256 internal precision1;

    function setUp() public {
        MockERC20Flex six = new MockERC20Flex("Mock Six", "SIX", 6);
        MockERC20Flex eighteen = new MockERC20Flex("Mock Eighteen", "M18", 18);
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
        (token0, token1) = address(six) < address(eighteen) ? (six, eighteen) : (eighteen, six);
        precision0 = 10 ** (18 - token0.decimals());
        precision1 = 10 ** (18 - token1.decimals());
        uint128 amount0 = uint128(2_000_000 * 10 ** token0.decimals());
        uint128 amount1 = uint128(1_000_000 * 10 ** token1.decimals());
        token0.mint(owner, amount0);
        token1.mint(owner, amount1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, amount0, amount1, lp);
        pair = UniPoolPairFillHarness(address(p));
    }

    function test_setMinTokenAmount_bothFloorsBindByDecimals() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        uint256 valueFloor = FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR;
        uint256 rawFloor = FactoryConstants.MIN_TOKEN_AMOUNT_RAW_UNITS;

        uint128 min0 = uint128(FixedPointMathLib.max(valueFloor / precision0, rawFloor));
        uint128 min1 = uint128(FixedPointMathLib.max(valueFloor / precision1, rawFloor));
        assertEq(min0, precision0 == 1e12 ? rawFloor : valueFloor, "the 6-dec side is bound by the RAW floor");
        assertEq(min1, precision1 == 1e12 ? rawFloor : valueFloor, "the 18-dec side is bound by the VALUE floor");
        assertTrue(min0 != min1, "the two sides carry different smallest admissible floors");

        factory.setMinTokenAmount(true, min0, pairs);
        factory.setMinTokenAmount(false, min1, pairs);
        (uint128 f0, uint128 f1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertEq(f0, min0, "token0 floor set at its smallest admissible value");
        assertEq(f1, min1, "token1 floor set at its smallest admissible value");

        vm.expectRevert(
            precision0 == 1e12
                ? IUniPoolPairCore.UniPoolPairMinTokenAmountBelowRawFloor.selector
                : IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor.selector
        );
        factory.setMinTokenAmount(true, min0 - 1, pairs);
        vm.expectRevert(
            precision1 == 1e12
                ? IUniPoolPairCore.UniPoolPairMinTokenAmountBelowRawFloor.selector
                : IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor.selector
        );
        factory.setMinTokenAmount(false, min1 - 1, pairs);
    }

    function test_setMinTokenAmount_rejectsTheOneRawUnitCliff() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        bool sixIsToken0 = precision0 == 1e12;
        uint256 sixPrecision = sixIsToken0 ? precision0 : precision1;
        assertGe(1 * sixPrecision, FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR, "one raw unit clears the VALUE floor");

        vm.expectRevert(IUniPoolPairCore.UniPoolPairMinTokenAmountBelowRawFloor.selector);
        factory.setMinTokenAmount(sixIsToken0, 1, pairs);
    }
}
