// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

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
import { PreviewParkFlagHarness } from "./PreviewParkFlagParity.t.sol";

contract EntryThresholdReuseHarness is PreviewParkFlagHarness {
    function setReserves(uint128 reserve0, uint128 reserve1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.token0.pricingReserve, s.token1.pricingReserve) = (reserve0, reserve1);
    }

    function executeStableWithVerdict()
        external
        returns (LiquidationResult memory result_, bool parked0_, bool parked1_)
    {
        result_ = Liquidate.liquidateUntilStable(State.updateState());
        (parked0_, parked1_) = (Utils._parked(true), Utils._parked(false));
    }

    function executeKeeperFullWalk(uint256 maxIter) external returns (LiquidationResult memory result_) {
        State.UpdatedState memory state = State.updateState();
        _cacheEntrySpot();
        (bool planned, bool admits, bool work0, bool work1) = _plan(maxIter, state, false);
        if (planned && !admits) {
            result_ = _parkedResult(work0, work1);
            State.emitSync();
            return result_;
        }
        bool unpriceable;
        (result_, unpriceable) = Liquidate._liquidate(maxIter, state, _unknown(), _unsolved());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
        require(!planned || !unpriceable, IUniPoolPairCore.UniPoolPairLiquidationUnpriceable());
        if (result_.liquidatedTicks0 + result_.liquidatedTicks1 != 0) _parkTicksDueAtCommit(result_, state);
        State.emitSync();
    }

    function executeStableFullWalk() external returns (LiquidationResult memory result_, bool parked0_, bool parked1_) {
        result_ = _liquidateUntilStable(State.updateState());
        (parked0_, parked1_) = (Utils._parked(true), Utils._parked(false));
    }

    function _liquidateUntilStable(State.UpdatedState memory state) private returns (LiquidationResult memory result_) {
        uint256 budget = Constants.PREAMBLE_LIQUIDATION_ITER;
        _parkTicksDueAtCommit(result_, state);
        if (!result_.parked0 && !result_.parked1) {
            Utils._setParked(false, false);
            return result_;
        }
        (bool planned, bool admits, bool work0, bool work1) = _plan(budget, state, true);
        if (planned && !admits) {
            Utils._setParked(work0, work1);
            return _parkedResult(work0, work1);
        }
        bool unpriceable;
        (result_, unpriceable) = Liquidate._liquidate(budget, state, _unknown(), _unsolved());
        uint256 spent = result_.liquidatedTicks0 + result_.liquidatedTicks1;
        if (spent >= budget) {
            (result_.parked0, result_.parked1) = (true, true);
        } else if (spent != 0) {
            bool idle;
            for (uint256 pass = 1; pass < Constants.PREAMBLE_LIQUIDATION_PASSES; ++pass) {
                uint256 admitted = spent;
                bool passUnpriceable = _foldPass(result_, budget - spent, state);
                spent = result_.liquidatedTicks0 + result_.liquidatedTicks1;
                if (spent == admitted) {
                    idle = true;
                    break;
                }
                unpriceable = passUnpriceable;
                if (spent >= budget) break;
            }
            if (!idle) _parkTicksDueAtCommit(result_, state);
        }
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
        Utils._setParked(result_.parked0, result_.parked1);
        require(!planned || !unpriceable, IUniPoolPairCore.UniPoolPairLiquidationUnpriceable());
    }

    function _foldPass(LiquidationResult memory result, uint256 maxIter, State.UpdatedState memory state)
        private
        returns (bool unpriceable_)
    {
        LiquidationResult memory second;
        _cacheEntrySpot();
        (second, unpriceable_) = Liquidate._liquidate(maxIter, state, _unknown(), _unsolved());
        result.liquidatedTicks0 += second.liquidatedTicks0;
        result.liquidatedTicks1 += second.liquidatedTicks1;
        result.totalPositions0 += second.totalPositions0;
        result.totalPositions1 += second.totalPositions1;
        result.totalAmount0 += second.totalAmount0;
        result.totalAmount1 += second.totalAmount1;
        result.totalCollateral0 += second.totalCollateral0;
        result.totalCollateral1 += second.totalCollateral1;
        result.totalLentCollateral0 += second.totalLentCollateral0;
        result.totalLentCollateral1 += second.totalLentCollateral1;
        result.collateralShares0 += second.collateralShares0;
        result.collateralShares1 += second.collateralShares1;
        result.frontLoss0 += second.frontLoss0;
        result.frontLoss1 += second.frontLoss1;
        result.parked0 = second.parked0;
        result.parked1 = second.parked1;
    }

    function _parkTicksDueAtCommit(LiquidationResult memory result, State.UpdatedState memory state) private {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        result.reserve0 = s.token0.pricingReserve;
        result.reserve1 = s.token1.pricingReserve;
        if (!State._hasLoans(s.token0) && !State._hasLoans(s.token1)) return;
        PriceEma.cacheCommittedLendingTicks(s, 0, 0);
        Liquidate._parkTicksDue(s, state, result, type(int24).max, type(int24).max);
    }

    function _cacheEntrySpot() private {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (!State._hasLoans(s.token0) && !State._hasLoans(s.token1)) return;
        PriceEma.cacheCommittedLendingTicks(s, 0, 0);
    }

    function _plan(uint256 budget, State.UpdatedState memory state, bool untilStable)
        private
        view
        returns (bool planned_, bool admits_, bool work0_, bool work1_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (!State._hasLoans(s.token0) && !State._hasLoans(s.token1)) return (false, true, false, false);
        (planned_, admits_, work0_, work1_,) = LiquidatePreview.planLiquidation(budget, state, untilStable, _unknown());
    }

    function _parkedResult(bool park0, bool park1) private view returns (LiquidationResult memory result_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (result_.parked0, result_.parked1) = (park0, park1);
        result_.reserve0 = s.token0.pricingReserve;
        result_.reserve1 = s.token1.pricingReserve;
    }

    function _unknown() private pure returns (Liquidate.EntryTicks memory entry_) { }

    function _unsolved() private pure returns (PriceEma.CurveSolve memory solve_) { }
}

contract EntryThresholdReuseTest is Test {
    uint128 internal constant RESERVE = 1_000_000e18;
    uint128 internal constant DUST_LOAN = 1000e18;
    uint128 internal constant REBASED_LOAN = 600_000e18;
    uint128 internal constant REBASED_COLLATERAL = 700_000e18;
    uint128 internal constant OVERSIZED_LOAN = 1_500_000e18;
    uint128 internal constant DUST_SCALE_RESERVE = 3e16;

    EntryThresholdReuseHarness internal harness;
    EntryThresholdReuseHarness internal fullWalk;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_000_000);
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        harness = _deploy(token0, token1);
        fullWalk = _deploy(token0, token1);
    }

    function _deploy(MockERC20 token0, MockERC20 token1) internal returns (EntryThresholdReuseHarness harness_) {
        harness_ = new EntryThresholdReuseHarness();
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

    function _assertSameOutcome(bytes memory call, bytes memory fullWalkCall) internal {
        vm.record();
        vm.recordLogs();
        (bool ok, bytes memory ret) = address(harness).call(call);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool fullWalkOk, bytes memory fullWalkRet) = address(fullWalk).call(fullWalkCall);
        Vm.Log[] memory fullWalkLogs = vm.getRecordedLogs();
        assertEq(ok, fullWalkOk, "same success");
        assertEq(ret, fullWalkRet, "same result");
        assertEq(logs.length, fullWalkLogs.length, "same log count");
        for (uint256 i; i < logs.length; ++i) {
            assertEq(logs[i].topics, fullWalkLogs[i].topics, "same topics");
            assertEq(logs[i].data, fullWalkLogs[i].data, "same data");
        }
        (, bytes32[] memory writes) = vm.accesses(address(harness));
        (, bytes32[] memory fullWalkWrites) = vm.accesses(address(fullWalk));
        _assertSameSlots(writes);
        _assertSameSlots(fullWalkWrites);
    }

    function _assertSameSlots(bytes32[] memory slots) internal view {
        for (uint256 i; i < slots.length; ++i) {
            assertEq(vm.load(address(harness), slots[i]), vm.load(address(fullWalk), slots[i]), "same slot");
        }
    }

    function _assertKeeperMatches(uint256 maxIter) internal {
        _assertSameOutcome(
            abi.encodeCall(PreviewParkFlagHarness.executeSinglePass, (maxIter)),
            abi.encodeCall(EntryThresholdReuseHarness.executeKeeperFullWalk, (maxIter))
        );
    }

    function _assertIdle(LiquidationResult memory result) internal view {
        (uint128 r0, uint128 r1) = harness.committedReserves();
        assertEq(result.liquidatedTicks0 + result.liquidatedTicks1, 0, "nothing settles");
        assertFalse(result.parked0 || result.parked1, "nothing parks");
        assertEq(result.reserve0, r0, "token0 reserve");
        assertEq(result.reserve1, r1, "token1 reserve");
    }

    function test_liquidate_idleFastPathMatchesTheFullWalk() public {
        _assertKeeperMatches(Constants.PREAMBLE_LIQUIDATION_ITER);
        _assertIdle(harness.executeSinglePass(Constants.PREAMBLE_LIQUIDATION_ITER));

        _seedLadder(true, 0, 12);
        _assertKeeperMatches(Constants.PREAMBLE_LIQUIDATION_ITER);
        _assertIdle(harness.executeSinglePass(Constants.PREAMBLE_LIQUIDATION_ITER));

        _seedLadder(false, 0, 12);
        _assertKeeperMatches(Constants.PREAMBLE_LIQUIDATION_ITER);
        _assertIdle(harness.executeSinglePass(Constants.PREAMBLE_LIQUIDATION_ITER));
    }

    function test_liquidate_idleFastPathMatchesTheFullWalkOffTheCurve() public {
        _seedLadder(true, 0, 12);
        _seedLadder(false, 0, 12);
        _setReserves(DUST_SCALE_RESERVE, DUST_SCALE_RESERVE);

        _assertKeeperMatches(0);

        _assertIdle(harness.executeSinglePass(0));
    }

    function test_liquidate_dueTickMatchesTheFullWalk() public {
        _seedLadder(true, 5, 3);
        _seedLadder(false, 2, 3);

        _assertKeeperMatches(2);

        (uint256 loans0, uint256 loans1) = harness.storedLoans();
        assertEq(loans0, 6, "token0 loans left");
        assertEq(loans1, 3, "token1 loans left");
    }

    function testFuzz_liquidate_seededThresholdsMatchTheComputedOnes(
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

        _assertKeeperMatches(bound(maxIter, 0, 80));
    }

    function testFuzz_liquidateUntilStable_seededThresholdsMatchTheComputedOnes(
        uint8 due0,
        uint8 above0,
        uint8 due1,
        uint8 above1,
        uint8 special,
        uint8 domain,
        bool skew
    ) public {
        _seedState(due0, above0, due1, above1, special, domain, skew);

        _assertSameOutcome(
            abi.encodeCall(EntryThresholdReuseHarness.executeStableWithVerdict, ()),
            abi.encodeCall(EntryThresholdReuseHarness.executeStableFullWalk, ())
        );
    }
}
