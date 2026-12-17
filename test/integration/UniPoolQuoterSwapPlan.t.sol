// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std-1.11.0/console.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

contract UniPoolQuoterSwapPlanTest is UniPoolPairSwapWithHintFixture {
    function setUp() public override {
        super.setUp();
        _leaveGenesis();
        assertTrue(_borrowFar(), "a loan accrues interest");
    }

    function _preview(string memory label, bool isToken0Out, uint128 amountIn) internal returns (uint16 plan_) {
        bytes memory call = abi.encodeWithSignature(
            "previewSwapPlan(address,address,uint128)", address(pair), address(_tokenIn(isToken0Out)), amountIn
        );
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory ret) = address(quoter).call(call);
        vm.revertToState(snap);
        assertTrue(ok, string.concat(label, ": the preview returns"));
        plan_ = abi.decode(ret, (uint16));
        console.log(
            string.concat(
                "VECTOR|",
                label,
                "|",
                vm.toString(isToken0Out),
                "|",
                vm.toString(amountIn),
                "|",
                vm.toString(call),
                "|",
                vm.toString(ret)
            )
        );
    }

    function _assertThePlanIsTheSwaps(
        string memory label,
        bool isToken0Out,
        uint128 amountIn,
        uint256 minPlan,
        uint256 maxPlan
    ) internal {
        uint16 plan = _preview(label, isToken0Out, amountIn);
        assertEq(
            plan, _p().quoteSwapPlan(isToken0Out, amountIn), string.concat(label, ": the pair's view on a settled pool")
        );
        assertGe(plan, minPlan, string.concat(label, ": the plan reaches the walls"));
        assertLe(plan, maxPlan, string.concat(label, ": and no further"));
        uint256 snap = vm.snapshotState();
        Run memory u = _swapRun(isToken0Out, amountIn, 0, false, 0);
        vm.revertToState(snap);
        Run memory h = _swapRun(isToken0Out, amountIn, 0, true, plan);
        vm.revertToState(snap);
        _assertSameRun(u, h, label);
        assertLe(u.fills, plan, string.concat(label, ": no wall past the plan fills"));
        assertGe(u.fills + 1, plan, string.concat(label, ": every wall the plan names fills"));
    }

    function test_previewSwapPlan_isTheWallCountTheNextSwapFills() public {
        _assertThePlanIsTheSwaps("pure swap, token0 out", true, 50_000e18, 0, 0);
        _assertThePlanIsTheSwaps("pure swap, token1 out", false, 120_000e18, 0, 0);
        _walls(4, 20_000, true, false);
        _assertThePlanIsTheSwaps("into the walls, token0 out", true, 116_415e18, 0, 4);
        _assertThePlanIsTheSwaps("past four walls, token0 out", true, 1_000_000e18, 4, 4);
        _walls(2, 10_000, false, false);
        _assertThePlanIsTheSwaps("two walls, token1 out", false, 600_000e18, 1, 2);
    }

    function test_previewSwapPlan_runsThePreambleTheSwapRuns() public {
        _borrowTight(false, 30_000e18, 2);
        _walls(8, 300_000, true, false);
        assertTrue(_otherSwap(480_000e18, false), "the price moves past the tight loan");
        _nextBlock(600);
        uint128 amountIn = 693_889e18;
        uint16 plan = _preview("after a liquidation is due", true, amountIn);
        uint256 snap = vm.snapshotState();
        uint256 debt = _p().getTotalBorrowed1();
        pair.stabilize();
        assertLt(_p().getTotalBorrowed1(), debt, "the preamble liquidates the tight loan");
        assertEq(plan, _p().quoteSwapPlan(true, amountIn), "the plan of the settled pool");
        vm.revertToState(snap);
        _assertStaleHintBooksTheSwap(true, amountIn, plan, "the previewed plan across the preamble");
    }

    function test_previewSwapPlan_revertsAsTheQuoteDoes() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        quoter.previewSwapPlan(address(pair), address(token1), 0);
        vm.expectRevert();
        quoter.previewSwapPlan(address(0xBEEF), address(token1), 1e18);
        vm.expectRevert();
        quoter.previewSwapPlan(address(pair), address(0xBEEF), 1e18);
    }
}
