// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    MAX_A,
    MAX_A_CHANGE,
    MAX_GAMMA,
    MAX_GAMMA_CHANGE,
    MIN_A,
    MIN_GAMMA,
    MIN_RAMP_TIME
} from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, randomCurve, randomTier } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

using OrderBook for IUniPoolPair;

/// The bracket-edge brick end to end: on a live pair with LPs and maker walls on both sides of the spot, no door
/// (quote, swap, place, cancel, burn, keeper update) reverts out of a curve solver — a `CryptoSwapMath` error, a
/// panic
/// or empty revert data — at any curve the box admits, whether the pair was created there or ramped there live. A
/// typed refusal of the pair is allowed; on a near-balanced pool a small swap must trade both ways.
contract UniPoolPairCurveSolverNoBrickTest is UniPoolPairFillFixture {
    uint24 internal constant BASIS_POINT_TIER = 100;
    uint128 internal constant WALL = 10_000e18;
    uint128 internal constant SMALL = 1e18;
    bytes4 internal constant PANIC = 0x4e487b71;

    uint64 internal curveAnn = DefaultPairConfig.ANN;
    uint64 internal curveGamma = DefaultPairConfig.GAMMA;
    uint24 internal curveTier = BASIS_POINT_TIER;

    address[] internal makers;
    uint256[] internal orderIds;

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = curveTier;
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = super._pairConfig();
        config_.curve.ann = curveAnn;
        config_.curve.gamma = curveGamma;
    }

    function _reopenAt(uint64 ann, uint64 gamma) internal {
        curveAnn = ann;
        curveGamma = gamma;
        setUp();
    }

    function _pairs() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = IUniPoolPair(address(pair));
    }

    function _isSolverRevert(bytes memory err) internal pure returns (bool solver_) {
        if (err.length < 4) return true;
        bytes4 selector = bytes4(err);
        solver_ = selector == CryptoSwapMath.CryptoSwapConvergence.selector
            || selector == CryptoSwapMath.CryptoSwapInvalidInput.selector
            || selector == CryptoSwapMath.CryptoSwapInvalidSolve.selector
            || selector == CryptoSwapMath.CryptoSwapInvalidCoin.selector || selector == PANIC;
    }

    function _assertNotSolver(bytes memory err, string memory label, string memory door) internal pure {
        assertFalse(_isSolverRevert(err), string.concat(label, ": ", door, " reverted out of a curve solver"));
    }

    function _pricesAt(uint256 gamma) internal view returns (bool ok_) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        (uint64 ann,, uint256 priceScale,,,) = IUniPoolPair(address(pair)).getCurveParams();
        (, ok_) = CryptoSwapMath._tryGetD(ann, gamma, r0, r1 * priceScale / WAD);
    }

    function _swap(bool isToken0Out, uint128 amountIn, string memory label) internal returns (bool ok_, uint256 out_) {
        (isToken0Out ? token1 : token0).mint(taker, amountIn);
        IERC20 tokenOut = isToken0Out ? IERC20(address(token0)) : IERC20(address(token1));
        uint256 before = tokenOut.balanceOf(taker);
        vm.startPrank(taker);
        (isToken0Out ? token1 : token0).approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ok_ = true;
            out_ = tokenOut.balanceOf(taker) - before;
        } catch (bytes memory err) {
            _assertNotSolver(err, label, "swap");
        }
        vm.stopPrank();
    }

    function _quoteThenSwap(bool isToken0Out, uint128 amountIn, string memory label)
        internal
        returns (bool quoted_, bool swapped_)
    {
        uint128 quote;
        try IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, amountIn) returns (
            uint128 amountOut, uint256, uint256, uint256
        ) {
            (quoted_, quote) = (true, amountOut);
        } catch (bytes memory err) {
            _assertNotSolver(err, label, "quote");
        }
        uint256 out;
        (swapped_, out) = _swap(isToken0Out, amountIn, label);
        if (quoted_ && swapped_) assertEq(out, quote, string.concat(label, ": the swap pays its quote"));
    }

    /// Exercises the keeper update, then a quote and a swap each way at each size; `mustTrade` requires the smallest
    /// size to quote and swap both ways (a near-balanced pool), larger sizes may refuse typed.
    function _exerciseDoors(string memory label, bool mustTrade, uint256 sizeCount) internal {
        try pair.updateState() { }
        catch (bytes memory err) {
            _assertNotSolver(err, label, "updateState");
        }
        uint128[3] memory sizes = [SMALL, 1000e18, 100_000e18];
        for (uint256 i; i < sizeCount; ++i) {
            for (uint256 dir; dir < 2; ++dir) {
                (bool quoted, bool swapped) = _quoteThenSwap(dir == 0, sizes[i], label);
                if (mustTrade && i == 0) {
                    assertTrue(quoted, string.concat(label, ": a small quote prices on a near-balanced pool"));
                    assertTrue(swapped, string.concat(label, ": a small swap trades on a near-balanced pool"));
                }
            }
        }
    }

    /// One wall per maker on each input side, above and below the spot, near, mid and far: the far ones sit past
    /// the bracket window at concentrated curves, where the sweep must leave them resting instead of positioning.
    function _placeWalls(uint256 seed) internal {
        int24 spot = _spotTick();
        int24[5] memory bases = [int24(1), 5, 40, 300, 3000];
        uint256[2] memory rested;
        for (uint256 i; i < bases.length; ++i) {
            int24 offset = bases[i] + int24(uint24(uint256(keccak256(abi.encode(seed, i))) % uint24(bases[i])));
            for (uint256 k; k < 4; ++k) {
                bool inputIsToken0 = k < 2;
                int24 tick = k % 2 == 0 ? spot + offset : spot - offset;
                address who = address(uint160(0x10000 + makers.length));
                (inputIsToken0 ? token0 : token1).mint(who, WALL);
                vm.startPrank(who);
                (inputIsToken0 ? token0 : token1).approve(address(pair), type(uint256).max);
                try pair.placeOrder(inputIsToken0, tick, WALL, false, address(0)) returns (
                    uint256 id, uint128, bytes memory bookBatch
                ) {
                    OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                    makers.push(who);
                    orderIds.push(id);
                    ++rested[inputIsToken0 ? 0 : 1];
                } catch (bytes memory err) {
                    _assertNotSolver(err, "walls", "placeOrder");
                }
                vm.stopPrank();
            }
        }
        assertGe(rested[0], 4, "token0 walls rest near and far from the spot");
        assertGe(rested[1], 4, "token1 walls rest near and far from the spot");
    }

    function _cancelWalls(string memory label) internal {
        for (uint256 i; i < orderIds.length; ++i) {
            vm.prank(makers[i]);
            try pair.cancelOrder(
                orderIds[i], 0, false, makers[i], OrderBook.batchOf(address(pair), orderIds[i])
            ) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            } catch (bytes memory err) {
                _assertNotSolver(err, label, "cancelOrder");
                fail(string.concat(label, ": a maker could not cancel its wall"));
            }
        }
    }

    function _burnSome(string memory label, bool mustExit) internal {
        uint256 balance = IERC20(IUniPoolPair(address(pair)).getLPToken()).balanceOf(lp);
        vm.prank(lp);
        try pair.burn(balance / 100, lp) { }
        catch (bytes memory err) {
            _assertNotSolver(err, label, "burn");
            assertFalse(mustExit, string.concat(label, ": an LP could not exit a near-balanced pool"));
        }
    }

    function _toward(uint256 current, uint256 target, uint256 maxChange) internal pure returns (uint256 next_) {
        if (target >= current) return target < current * maxChange ? target : current * maxChange;
        uint256 floor = (current + maxChange - 1) / maxChange;
        next_ = target > floor ? target : floor;
    }

    function _rampTo(uint256 ann, uint256 gamma) internal {
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
        factory.rampAGamma(uint64(ann), uint64(gamma), uint64(vm.getBlockTimestamp() + MIN_RAMP_TIME), _pairs());
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_anyCreatedCurve_noDoorRevertsOutOfASolverWithWallsOnBothSides(
        uint64 ann,
        uint64 gamma,
        uint256 seed
    ) public {
        _reopenAt(uint64(bound(ann, MIN_A, MAX_A)), uint64(bound(gamma, MIN_GAMMA, MAX_GAMMA)));
        _placeWalls(seed);
        _exerciseDoors("created", true, 3);

        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        _swap(false, uint128(r0 / 2), "crash down");
        _exerciseDoors("after a crash down", false, 3);
        _swap(true, uint128(r1), "crash up");
        _exerciseDoors("after a crash up", false, 3);

        _cancelWalls("crashed");
        _burnSome("crashed", false);
    }

    /// The original vector: a legal ramp of a live default pair (LPs, walls both sides) toward any curve of the box,
    /// in as many `MAX_A_CHANGE`/`MAX_GAMMA_CHANGE` steps as it takes, with every door exercised mid-ramp and at each
    /// step's end.
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_liveRampAnywhereInTheBox_noDoorRevertsOutOfASolver(
        uint64 annTarget,
        uint64 gammaTarget,
        uint256 seed
    ) public {
        uint256 annT = bound(annTarget, MIN_A, MAX_A);
        uint256 gammaT = bound(gammaTarget, MIN_GAMMA, MAX_GAMMA);
        _placeWalls(seed);
        _exerciseDoors("before the ramp", true, 2);

        for (uint256 step; step < 8; ++step) {
            (uint64 ann, uint64 gamma,,,,) = IUniPoolPair(address(pair)).getCurveParams();
            if (ann == annT && gamma == gammaT) break;
            _rampTo(_toward(ann, annT, MAX_A_CHANGE), _toward(gamma, gammaT, MAX_GAMMA_CHANGE));
            vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME / 2);
            _exerciseDoors("mid-ramp", true, 2);
            vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME / 2 + 1);
            _exerciseDoors("ramp end", true, 2);
        }
        (uint64 annEnd, uint64 gammaEnd,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertEq(annEnd, annT, "the ramps reach the target A");
        assertEq(gammaEnd, gammaT, "the ramps reach the target gamma");

        _cancelWalls("ramped");
        _burnSome("ramped", true);
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_anyLogUniformCreatedCurve_noDoorRevertsOutOfASolverWithWallsOnBothSides(
        uint256 curveSeed,
        uint256 seed
    ) public {
        (uint64 ann, uint64 gamma) = randomCurve(curveSeed);
        testFuzz_anyCreatedCurve_noDoorRevertsOutOfASolverWithWallsOnBothSides(ann, gamma, seed);
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_anyLogUniformCreatedCurveAndGrid_noDoorRevertsOutOfASolverWithWallsOnBothSides(
        uint256 curveSeed,
        uint256 tierSeed,
        uint256 seed
    ) public {
        curveTier = randomTier(tierSeed);
        (uint64 ann, uint64 gamma) = randomCurve(curveSeed);
        testFuzz_anyCreatedCurve_noDoorRevertsOutOfASolverWithWallsOnBothSides(ann, gamma, seed);
    }

    /// forge-config: default.fuzz.runs = 64
    function testFuzz_liveRampToALogUniformCurve_noDoorRevertsOutOfASolver(uint256 curveSeed, uint256 seed) public {
        (uint64 ann, uint64 gamma) = randomCurve(curveSeed);
        testFuzz_liveRampAnywhereInTheBox_noDoorRevertsOutOfASolver(ann, gamma, seed);
    }

    /// Ramping gamma up past a one-sided pool's balance: the state leaves the band (the floor rises to gamma/4 of D),
    /// every door refuses typed instead of reverting out of a solver, and ramping back down restores trading.
    function test_rampingGammaPastAOneSidedPool_refusesTypedAndRampingBackRestoresTrading() public {
        _placeWalls(0);
        uint256 highGamma = DefaultPairConfig.GAMMA * MAX_GAMMA_CHANGE;
        (uint256 r0,) = IUniPoolPair(address(pair)).getReserves();
        uint256 chunk = r0 / 2;
        for (uint256 i; i < 96 && _pricesAt(highGamma) && chunk >= 1e18; ++i) {
            (bool ok,) = _swap(false, uint128(chunk), "push");
            if (!ok) chunk /= 2;
        }
        assertTrue(_pricesAt(DefaultPairConfig.GAMMA), "the one-sided pool still prices at the default gamma");
        assertFalse(_pricesAt(highGamma), "the pool is more one-sided than the ramped floor");

        _rampTo(DefaultPairConfig.ANN, highGamma);
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME + 1);
        _exerciseDoors("one-sided at the ramped gamma", false, 3);
        _burnSome("one-sided at the ramped gamma", false);

        _rampTo(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME + 1);
        _exerciseDoors("ramped back", true, 1);
        _cancelWalls("ramped back");
        _burnSome("ramped back", true);
    }
}
