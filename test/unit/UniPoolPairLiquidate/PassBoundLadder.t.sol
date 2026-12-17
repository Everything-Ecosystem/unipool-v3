// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { LiquidationCommittedData, LiquidationResult } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { PreviewParkFlagHarness } from "./PreviewParkFlagParity.t.sol";

contract PassBoundLadderHarness is PreviewParkFlagHarness {
    function setBand(uint256 priceBuy, uint256 priceSell) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (s.priceBuy, s.priceSell) = (priceBuy, priceSell);
    }

    function committedThreshold0() external view returns (int24 tick0_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (, tick0_,,) = PriceEma.lendingTicks(s, s.token0.pricingReserve, s.token1.pricingReserve, RAY, 0);
    }
}

contract PassBoundLadderTest is Test {
    uint256 internal constant SHIFT_UNIT = 250e18;
    uint256 internal constant BAND = 8e17;
    uint256 internal constant PASS_BOUND = 8;

    PassBoundLadderHarness internal harness;

    function setUp() public {
        placePinnedLibraries();
        vm.warp(1_000_000);
        harness = new PassBoundLadderHarness();
        MockERC20 token0 = new MockERC20("Mock A", "MCKA");
        MockERC20 token1 = new MockERC20("Mock B", "MCKB");
        token0.mint(address(harness), 5_000_000e18);
        token1.mint(address(harness), 5_000_000e18);
        harness.seedCurve(IERC20(address(token0)), IERC20(address(token1)));
        harness.setBand(BAND, BAND);
    }

    function _cumulativeShift() internal pure returns (uint16[9] memory shift_) {
        shift_ = [uint16(580), 674, 742, 799, 849, 895, 937, 977, 1015];
    }

    function _rungAmount(uint256 rung) internal pure returns (uint128 amount_) {
        uint16[9] memory shift = _cumulativeShift();
        amount_ = uint128((shift[rung] - (rung == 0 ? 0 : shift[rung - 1])) * SHIFT_UNIT);
    }

    function _seedLiftLadder(uint256 rungs) internal {
        for (uint256 i; i < rungs; ++i) {
            harness.addTick(true, int16(uint16(2 * i)), _rungAmount(i), _rungAmount(i), 0);
        }
    }

    function _assertMirrors(LiquidationResult memory preview, LiquidationResult memory executed) internal view {
        (uint128 r0, uint128 r1) = harness.committedReserves();
        assertEq(uint256(preview.reserve0), uint256(r0), "previewed reserve0 is the committed one");
        assertEq(uint256(preview.reserve1), uint256(r1), "previewed reserve1 is the committed one");
        assertEq(preview.liquidatedTicks0, executed.liquidatedTicks0, "previewed token0 ticks");
        assertEq(preview.parked0, executed.parked0, "previewed token0 park flag");
        assertEq(preview.parked1, executed.parked1, "previewed token1 park flag");
        (executed.debtBefore0, executed.debtBefore1) = (0, 0);
        assertEq(abi.encode(preview), abi.encode(executed), "the preview mirrors the door");
    }

    function _assertOneRungPerPass(Vm.Log[] memory logs) internal view {
        uint256 commits;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(harness)) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.LiquidationCommitted.selector) continue;
            assertEq(logs[i].topics[1], bytes32(uint256(1)), "only the token0 side commits");
            (LiquidationCommittedData memory d,) = abi.decode(logs[i].data, (LiquidationCommittedData, uint128));
            assertEq(d.ticksLiquidated, 1, "each pass settles exactly one rung");
            assertEq(d.principalWrittenOff, _rungAmount(commits), "the rungs settle in ladder order");
            ++commits;
        }
        assertEq(commits, PASS_BOUND, "one commit per pass, up to the pass bound");
    }

    function test_liquidateUntilStable_passBoundStopParksTheSideItsLastCommitArmed() public {
        _seedLiftLadder(PASS_BOUND + 1);
        LiquidationResult memory preview = harness.previewPreamble();

        vm.recordLogs();
        LiquidationResult memory executed = harness.executeStable();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertOneRungPerPass(logs);
        assertEq(executed.liquidatedTicks0, PASS_BOUND, "the pass bound, not the tick budget, stops the walk");
        assertLt(executed.liquidatedTicks0, Constants.PREAMBLE_LIQUIDATION_ITER, "the tick budget is far from spent");
        (uint256 loans0,) = harness.storedLoans();
        assertEq(loans0, 1, "the rung the last commit armed stays open");
        assertGe(harness.committedThreshold0(), int24(int256(2 * PASS_BOUND)), "and is due at the committed reserves");
        assertTrue(executed.parked0, "the bound-stop re-check parks the side");
        assertFalse(executed.parked1, "the loan-free side is not parked");
        _assertMirrors(preview, executed);
    }

    function test_liquidateUntilStable_passBoundStopWithNothingDueLeavesTheSideUnparked() public {
        _seedLiftLadder(PASS_BOUND);
        LiquidationResult memory preview = harness.previewPreamble();

        vm.recordLogs();
        LiquidationResult memory executed = harness.executeStable();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertOneRungPerPass(logs);
        assertEq(executed.liquidatedTicks0, PASS_BOUND, "every rung settles on the last allowed pass");
        (uint256 loans0,) = harness.storedLoans();
        assertEq(loans0, 0, "the ladder is drained");
        assertFalse(executed.parked0, "the re-check finds nothing due");
        assertFalse(executed.parked1);
        _assertMirrors(preview, executed);
    }
}
