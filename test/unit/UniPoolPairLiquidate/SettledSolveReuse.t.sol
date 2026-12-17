// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm, VmSafe } from "forge-std/Vm.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { LiquidationResult } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairLiquidate as Liquidate } from "../../../src/libraries/UniPoolPairLiquidate.sol";
import {
    UniPoolPairLiquidatePreview as LiquidatePreview
} from "../../../src/libraries/UniPoolPairLiquidatePreview.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { EntryThresholdReuseHarness } from "./EntryThresholdReuse.t.sol";

contract SettledSolveReuseHarness is EntryThresholdReuseHarness {
    bytes32 internal constant SPOT_CACHE_KEY_TSLOT = 0x8ec2c8807faa1a86f9d27134738ff4d3d2ae6556dcf4ac06c048ed32b5443604;
    bytes32 internal constant SPOT_CACHE_STATUS_TSLOT =
        0x1c4d7aa54e449711f469c280fd017e0d1cb0ea855475c5c4dde724218667eff8;
    bytes32 internal constant SPOT_CACHE_D_TSLOT = 0xb74d55e156451a53b7c911975d16a49c326f832e7350c1ece70f946cddf7814d;
    bytes32 internal constant SPOT_CACHE_GETP_TSLOT =
        0x86c10c18c0c4e6eae82e0cc308ce1dad3431d8882c78ca4dac1d385de7df4331;

    function executeStableReadingTheCache()
        external
        returns (LiquidationResult memory result_, bool parked0_, bool parked1_, bytes32[4] memory cache_)
    {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
        (parked0_, parked1_) = (Utils._parked(true), Utils._parked(false));
        cache_ = _spotCache();
    }

    function executeStableFullWalkReadingTheCache()
        external
        returns (LiquidationResult memory result_, bool parked0_, bool parked1_, bytes32[4] memory cache_)
    {
        (result_, parked0_, parked1_) = this.executeStableFullWalk();
        cache_ = _spotCache();
    }

    function executeKeeperReadingTheCache(uint256 maxIter)
        external
        returns (LiquidationResult memory result_, bytes32[4] memory cache_)
    {
        result_ = Liquidate.liquidateExternal(maxIter);
        cache_ = _spotCache();
    }

    function executeKeeperFullWalkReadingTheCache(uint256 maxIter)
        external
        returns (LiquidationResult memory result_, bytes32[4] memory cache_)
    {
        result_ = this.executeKeeperFullWalk(maxIter);
        cache_ = _spotCache();
    }

    function liquidateOnce(uint256 maxIter, PriceEma.CurveSolve memory settled) external returns (uint256 d_) {
        Liquidate.EntryTicks memory unknown;
        Liquidate._liquidate(maxIter, State.updateState(), unknown, settled);
        d_ = Utils._getMainStorage().invariantD;
    }

    function plan(uint256 budget, bool untilStable)
        external
        view
        returns (bool planned_, bool admits_, Liquidate.PlanSolves memory solves_)
    {
        Liquidate.EntryTicks memory unknown;
        (planned_, admits_,,, solves_) =
            LiquidatePreview.planLiquidation(budget, State._previewUpdateState(), untilStable, unknown);
    }

    function referenceVerdict(uint256 budget, bool untilStable) external view returns (bool planned_, bool admits_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        LiquidationResult memory result;
        (result.reserve0, result.reserve1) = (s.token0.pricingReserve, s.token1.pricingReserve);
        State.UpdatedState memory state = State._previewUpdateState();
        (Liquidate.EntryTicks memory entry,) = Liquidate._entryTicks(s, state, result);
        Liquidate.PreviewPass memory pass = untilStable
            ? Liquidate._computeStableLiquidation(budget, state, result, entry)
            : Liquidate._computeSinglePass(budget, state, result, entry);
        planned_ = pass.armedWork;
        admits_ = !planned_
            || (!pass.leftDomain
                && PriceEma._projectedSolve(s, result.reserve0, result.reserve1).status == PriceEma.Priceability.Priced);
    }

    function coldSolve(uint128 reserve0, uint128 reserve1) external view returns (PriceEma.CurveSolve memory solve_) {
        solve_ = PriceEma._projectedSolve(Utils._getMainStorage(), reserve0, reserve1);
    }

    function entryTicksAt(uint128 reserve0, uint128 reserve1)
        external
        view
        returns (Liquidate.EntryTicks memory entry_)
    {
        LiquidationResult memory result;
        (result.reserve0, result.reserve1) = (reserve0, reserve1);
        (entry_,) = Liquidate._entryTicks(Utils._getMainStorage(), State._previewUpdateState(), result);
    }

    function _spotCache() private view returns (bytes32[4] memory cache_) {
        bytes32 key;
        bytes32 status;
        bytes32 d;
        bytes32 getP;
        assembly ("memory-safe") {
            key := tload(SPOT_CACHE_KEY_TSLOT)
            status := tload(SPOT_CACHE_STATUS_TSLOT)
            d := tload(SPOT_CACHE_D_TSLOT)
            getP := tload(SPOT_CACHE_GETP_TSLOT)
        }
        cache_ = [key, status, d, getP];
    }
}

contract SettledSolveReuseTest is Test {
    uint128 internal constant RESERVE = 1_000_000e18;
    uint128 internal constant DUST_LOAN = 1000e18;
    uint128 internal constant REBASED_LOAN = 600_000e18;
    uint128 internal constant REBASED_COLLATERAL = 700_000e18;
    uint128 internal constant OVERSIZED_LOAN = 1_500_000e18;
    uint128 internal constant DUST_SCALE_RESERVE = 3e16;
    uint256 internal constant BUDGET = Constants.PREAMBLE_LIQUIDATION_ITER;

    SettledSolveReuseHarness internal harness;
    SettledSolveReuseHarness internal fullWalk;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_000_000);
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        harness = _deploy(token0, token1);
        fullWalk = _deploy(token0, token1);
    }

    function _deploy(MockERC20 token0, MockERC20 token1) internal returns (SettledSolveReuseHarness harness_) {
        harness_ = new SettledSolveReuseHarness();
        token0.mint(address(harness_), 5 * uint256(RESERVE));
        token1.mint(address(harness_), 5 * uint256(RESERVE));
        harness_.seedCurve(IERC20(address(token0)), IERC20(address(token1)));
    }

    function _addTick(bool isToken0, int16 tick, uint128 loan, uint128 collateral) internal {
        harness.addTick(isToken0, tick, loan, collateral, 0);
        fullWalk.addTick(isToken0, tick, loan, collateral, 0);
    }

    function _seedLadder(bool isToken0, uint256 due, uint256 above) internal {
        for (uint256 i = due; i > 0; --i) {
            _addTick(isToken0, -int16(uint16(i)), DUST_LOAN, DUST_LOAN);
        }
        for (uint256 i = above; i > 0; --i) {
            _addTick(isToken0, int16(uint16(40 + i)), DUST_LOAN, DUST_LOAN);
        }
    }

    function _setReserves(uint128 reserve0, uint128 reserve1) internal {
        harness.setReserves(reserve0, reserve1);
        fullWalk.setReserves(reserve0, reserve1);
    }

    function _seedDomain(uint256 domain, bool skewToken0) internal {
        uint256 mode = domain & 3;
        if (mode != 0) {
            uint128 skewed = mode == 1 ? RESERVE * 6 / 10 : RESERVE / 1000;
            if (mode == 3) _setReserves(DUST_SCALE_RESERVE, DUST_SCALE_RESERVE);
            else if (skewToken0) _setReserves(skewed, RESERVE);
            else _setReserves(RESERVE, skewed);
        }
        if (domain & 4 != 0) {
            harness.setMultiplier(false, 2 * RAY);
            fullWalk.setMultiplier(false, 2 * RAY);
        }
    }

    function _seedState(uint8 due0, uint8 above0, uint8 due1, uint8 above1, uint8 special, uint8 domain, bool skew)
        internal
    {
        _seedLadder(true, bound(due0, 0, 70), bound(above0, 0, 20));
        _seedLadder(false, bound(due1, 0, 70), bound(above1, 0, 20));
        uint256 kind = bound(special, 0, 2);
        if (kind == 1) _addTick(false, -75, REBASED_LOAN, REBASED_COLLATERAL);
        if (kind == 2) _addTick(false, -75, OVERSIZED_LOAN, OVERSIZED_LOAN);
        _seedDomain(bound(domain, 0, 7), skew);
    }

    function _plannedSettledSolve() internal view returns (PriceEma.CurveSolve memory settled_) {
        (bool planned, bool admits, Liquidate.PlanSolves memory solves) = harness.plan(BUDGET, false);
        assertTrue(planned && admits, "an admitted armed walk");
        settled_ = solves.settled;
        assertTrue(settled_.key != bytes32(0), "the plan solved the settled state cold");
    }

    function _lendingTicksCalls(Vm.AccountAccess[] memory accesses) internal pure returns (uint256 calls_) {
        for (uint256 i; i < accesses.length; ++i) {
            Vm.AccountAccess memory access = accesses[i];
            if (
                access.kind == VmSafe.AccountAccessKind.DelegateCall && access.account == address(PriceEma)
                    && access.data.length >= 4 && bytes4(access.data) == PriceEma.lendingTicks.selector
            ) {
                ++calls_;
            }
        }
    }

    function test_liquidate_checkpointRefreshIsServedFromThePlannedSolve() public {
        _seedLadder(true, 5, 2);
        PriceEma.CurveSolve memory settled = _plannedSettledSolve();
        PriceEma.CurveSolve memory unsolved;
        uint256 coldD = fullWalk.liquidateOnce(BUDGET, unsolved);
        assertEq(settled.d, coldD, "the planned solve is the cold one");

        settled.d += 1;

        assertEq(harness.liquidateOnce(BUDGET, settled), settled.d, "the refresh checkpointed the planned solve");
    }

    function test_liquidate_cacheServedSolveSeedsNothing() public {
        _seedLadder(true, 5, 2);
        PriceEma.CurveSolve memory settled = _plannedSettledSolve();
        PriceEma.CurveSolve memory unsolved;
        uint256 coldD = fullWalk.liquidateOnce(BUDGET, unsolved);

        (settled.key, settled.d) = (bytes32(0), settled.d + 1);

        assertEq(harness.liquidateOnce(BUDGET, settled), coldD, "the refresh solved cold");
    }

    function test_liquidate_solveOfOtherReservesSeedsNothing() public {
        _seedLadder(true, 5, 2);
        PriceEma.CurveSolve memory settled = _plannedSettledSolve();
        PriceEma.CurveSolve memory unsolved;
        uint256 coldD = fullWalk.liquidateOnce(BUDGET, unsolved);

        (settled.reserve0, settled.d) = (settled.reserve0 + 1, settled.d + 1);

        assertEq(harness.liquidateOnce(BUDGET, settled), coldD, "the refresh solved cold");
    }

    function test_liquidateUntilStable_foldPassPricesNoThreshold() public {
        _seedLadder(true, 5, 3);
        _seedLadder(false, 2, 3);

        vm.startStateDiffRecording();
        harness.executeStableReadingTheCache();
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        assertEq(_lendingTicksCalls(accesses), 1, "only the plan's second pass prices thresholds");
        (uint256 loans0, uint256 loans1) = harness.storedLoans();
        assertEq(loans0, 3, "token0 loans left");
        assertEq(loans1, 3, "token1 loans left");
    }

    function test_liquidateUntilStable_foldPassPricesNoThresholdOnAnEmptiedSide() public {
        _seedLadder(true, 5, 0);
        _seedLadder(false, 2, 3);

        vm.startStateDiffRecording();
        (LiquidationResult memory result,,, bytes32[4] memory cache) = harness.executeStableReadingTheCache();
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        (LiquidationResult memory walked,,, bytes32[4] memory walkedCache) =
            fullWalk.executeStableFullWalkReadingTheCache();

        assertEq(_lendingTicksCalls(accesses), 1, "only the plan's second pass prices thresholds");
        assertEq(abi.encode(result, cache), abi.encode(walked, walkedCache), "the full walk's outcome");
        assertTrue(cache[0] != bytes32(0), "the cache holds the settled state");
        (uint256 loans0,) = harness.storedLoans();
        assertEq(loans0, 0, "token0 emptied");
    }

    function testFuzz_liquidateUntilStable_leavesTheSpotCacheTheFullWalkLeaves(
        uint8 due0,
        uint8 above0,
        uint8 due1,
        uint8 above1,
        uint8 special,
        uint8 domain,
        bool skew
    ) public {
        _seedState(due0, above0, due1, above1, special, domain, skew);

        (bool ok, bytes memory ret) =
            address(harness).call(abi.encodeCall(SettledSolveReuseHarness.executeStableReadingTheCache, ()));
        (bool fullWalkOk, bytes memory fullWalkRet) =
            address(fullWalk).call(abi.encodeCall(SettledSolveReuseHarness.executeStableFullWalkReadingTheCache, ()));

        assertEq(ok, fullWalkOk, "same success");
        assertEq(ret, fullWalkRet, "same result and cache");
    }

    function testFuzz_liquidate_leavesTheSpotCacheTheFullWalkLeaves(
        uint8 due0,
        uint8 above0,
        uint8 due1,
        uint8 above1,
        uint8 special,
        uint8 domain,
        bool skew,
        uint8 maxIter
    ) public {
        _seedState(due0, above0, due1, above1, special, domain, skew);
        uint256 budget = bound(maxIter, 0, 80);

        (bool ok, bytes memory ret) =
            address(harness).call(abi.encodeCall(SettledSolveReuseHarness.executeKeeperReadingTheCache, (budget)));
        (bool fullWalkOk, bytes memory fullWalkRet) = address(fullWalk)
            .call(abi.encodeCall(SettledSolveReuseHarness.executeKeeperFullWalkReadingTheCache, (budget)));

        assertEq(ok, fullWalkOk, "same success");
        assertEq(ret, fullWalkRet, "same result and cache");
    }

    function testFuzz_planLiquidation_verdictMatchesAFreshSolveOfTheFinalReserves(
        uint8 due0,
        uint8 above0,
        uint8 due1,
        uint8 above1,
        uint8 special,
        uint8 domain,
        bool skew,
        bool untilStable
    ) public {
        _seedState(due0, above0, due1, above1, special, domain, skew);

        (bool planned, bool admits,) = harness.plan(BUDGET, untilStable);
        (bool referencePlanned, bool referenceAdmits) = harness.referenceVerdict(BUDGET, untilStable);

        assertEq(planned, referencePlanned, "same trigger");
        assertEq(admits, referenceAdmits, "same verdict");
    }

    function testFuzz_planLiquidation_recordedSolvesMatchTheirReservesColdSolves(
        uint8 due0,
        uint8 above0,
        uint8 due1,
        uint8 above1,
        uint8 special,
        uint8 domain,
        bool skew,
        bool untilStable
    ) public {
        _seedState(due0, above0, due1, above1, special, domain, skew);

        (,, Liquidate.PlanSolves memory solves) = harness.plan(BUDGET, untilStable);

        if (solves.settled.known) {
            assertEq(
                abi.encode(solves.settled),
                abi.encode(harness.coldSolve(solves.settled.reserve0, solves.settled.reserve1)),
                "the settled record is its reserves' cold solve"
            );
        }
        if (solves.rebased.known) {
            assertEq(
                abi.encode(solves.rebased),
                abi.encode(harness.entryTicksAt(solves.rebasedReserve0, solves.rebasedReserve1)),
                "the rebased record is its reserves' thresholds"
            );
        }
    }
}
