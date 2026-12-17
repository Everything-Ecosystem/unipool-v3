// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FeeParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolQuoter } from "../../src/interfaces/IUniPoolQuoter.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSwap } from "../../src/libraries/UniPoolPairSwap.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

contract UniPoolQuoterRefusalsTest is UniPoolPairSwapWithHintFixture {
    uint128 internal constant AMOUNT = 1e18;

    address internal stranger = address(0x57A6);
    address internal foreignToken = address(0xF0E1);

    function test_previewSwapPlan_aNonPairRevertsPairNotFoundWithoutCallingIt() public {
        address notAPair = address(token1);
        vm.expectCall(notAPair, abi.encodeWithSelector(IUniPoolPairCore.stabilize.selector), 0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.previewSwapPlan(notAPair, address(token1), AMOUNT);
    }

    function test_previewSwapPlan_aTokenThePairDoesNotHoldRevertsInvalidPathBeforeStabilizing() public {
        vm.expectCall(address(pair), abi.encodeWithSelector(IUniPoolPairCore.stabilize.selector), 0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        quoter.previewSwapPlan(address(pair), foreignToken, AMOUNT);
    }

    function test_settleThenQuote_anyCallerButTheQuoterRevertsNotSelfBeforeStabilizing() public {
        bytes memory quoteCall = abi.encodeWithSignature("quoteAmountOut(bool,uint128)", false, AMOUNT);
        vm.expectCall(address(pair), abi.encodeWithSelector(IUniPoolPairCore.stabilize.selector), 0);
        vm.expectRevert(IUniPoolQuoter.UniPoolQuoterNotSelf.selector);
        vm.prank(stranger);
        quoter.settleThenQuote(address(pair), quoteCall);
    }

    function test_simulateAmountOut_leavesThePairAsItFoundIt() public {
        uint256 lastUpdate = _p().getLastUpdateTimestamp();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        (uint128 simulated,,,) = quoter.simulateAmountOut(address(pair), address(token0), AMOUNT);
        assertGt(simulated, 0, "the simulation quotes");
        assertEq(_p().getLastUpdateTimestamp(), lastUpdate, "the simulation's preamble is rolled back");
    }

    function test_simulateAmountOut_raisesThePairQuotesOwnRevert() public {
        uint128 tooMuch = type(uint128).max;
        bytes memory pairRevert;
        try _p().quoteAmountOut(false, tooMuch) {
            assertTrue(false, "the pair quotes an input past its reserves");
        } catch (bytes memory reason) {
            pairRevert = reason;
        }
        assertGe(pairRevert.length, 4, "the pair's quote reverts with an error");
        try quoter.simulateAmountOut(address(pair), address(token0), tooMuch) {
            assertTrue(false, "the simulation quotes an input past the reserves");
        } catch (bytes memory reason) {
            assertEq(reason, pairRevert, "the simulation raises the pair quote's own revert");
        }
    }

    function test_getAmountsIn_aHopNamingANonPairRevertsPairNotFound() public {
        address[] memory path = new address[](3);
        path[0] = address(token0);
        path[1] = address(pair);
        path[2] = address(token1);
        assertGt(quoter.getAmountsIn(AMOUNT, path)[0], 0, "the pair's own hop quotes");

        path[1] = stranger;
        vm.expectRevert(IUniPoolPairCore.UniPoolPairPairNotFound.selector);
        quoter.getAmountsIn(AMOUNT, path);
    }

    function test_getAmountOut_thePureQuoteAtARateOfPipsRevertsFeeExceedsMax() public {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(token0));
        FeeParams memory fees = _staticRate(info.fees, PIPS);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeExceedsMax.selector);
        quoter.getAmountOut(info.curve, info.isToken0Out, AMOUNT, fees);

        fees = _staticRate(info.fees, PIPS - 1);
        assertGt(quoter.getAmountOut(info.curve, info.isToken0Out, AMOUNT, fees), 0, "one pip under the ceiling quotes");
    }

    function test_getAmountIn_thePureQuoteAtARateOfPipsRevertsFeeExceedsMax() public {
        UniPoolPairSwap.SwapInfo memory info = quoter.getSwapInfo(address(pair), address(token0));
        FeeParams memory fees = _staticRate(info.fees, PIPS);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairFeeExceedsMax.selector);
        quoter.getAmountIn(info.curve, info.isToken0Out, AMOUNT, fees);

        fees = _staticRate(info.fees, PIPS - 1);
        assertGt(quoter.getAmountIn(info.curve, info.isToken0Out, AMOUNT, fees), AMOUNT, "one pip under the ceiling");
    }

    function _staticRate(FeeParams memory fees, uint256 totalPips) internal pure returns (FeeParams memory rated_) {
        rated_ = fees;
        rated_.swapFeeGamma = 0;
        rated_.utilizationFeeMaxPips = 0;
        rated_.lpSwapFeePips = uint24(totalPips - rated_.protocolSwapFeePips);
    }
}
