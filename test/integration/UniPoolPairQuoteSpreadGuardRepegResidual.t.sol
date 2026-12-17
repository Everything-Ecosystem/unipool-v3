// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairPriceSurfaceFixture } from "./UniPoolPairPriceSurfaceFixture.t.sol";

contract UniPoolPairQuoteSpreadGuardRepegResidualTest is UniPoolPairPriceSurfaceFixture {
    uint16 internal constant TOLERANCE_BPS = DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS;

    struct Tally {
        uint256 bothAdmit;
        uint256 bothRefuse;
        uint256 onlyTheSwapAdmits;
        uint256 onlyTheQuoteAdmits;
        uint256 admittedWithAStep;
    }

    function _quoteAdmits(bool isToken0In, uint256 amountIn, uint256 toleranceBps) internal returns (bool admits_) {
        uint256 snapshot = vm.snapshotState();
        factory.setSwapPriceToleranceBps(uint16(toleranceBps), _pairs());
        try views.quoteAmountOut(!isToken0In, uint128(amountIn)) returns (uint128, uint256, uint256, uint256) {
            admits_ = true;
        } catch (bytes memory err) {
            assertEq(bytes4(err), IUniPoolPairCore.UniPoolPairExcessiveSpread.selector, "the quote's refusal");
        }
        vm.revertToState(snapshot);
    }

    function _swapAdmits(bool isToken0In, uint256 amountIn) internal returns (bool admits_, bool stepped_) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        bytes4 error_;
        (admits_, error_) = _trySwap(isToken0In, amountIn);
        if (admits_) {
            stepped_ = _count(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector) != 0;
        } else {
            assertEq(error_, IUniPoolPairCore.UniPoolPairExcessiveSpread.selector, "the swap's refusal");
        }
        vm.revertToState(snapshot);
    }

    function _oneStepOfSpreadBps() internal view returns (uint256 slackBps_) {
        RepegPreview memory v = _preview();
        assertTrue(v.available, "a step toward the oracle is due");
        uint256 priceScale = _surface().priceScale;
        uint256 step = v.candidate > priceScale ? v.candidate - priceScale : priceScale - v.candidate;
        slackBps_ = step * (BPS + TOLERANCE_BPS) / priceScale + 2;
        assertLt(slackBps_, TOLERANCE_BPS / 2, "one step is a small part of the tolerance");
    }

    function _probe(bool isToken0In, uint256 from, uint256 to, uint256 stride) internal returns (Tally memory t_) {
        uint256 slackBps = _oneStepOfSpreadBps();
        for (uint256 amountIn = from; amountIn <= to; amountIn += stride) {
            bool quoted = _quoteAdmits(isToken0In, amountIn, TOLERANCE_BPS);
            (bool swapped, bool stepped) = _swapAdmits(isToken0In, amountIn);
            if (swapped && stepped) ++t_.admittedWithAStep;
            if (quoted && swapped) ++t_.bothAdmit;
            else if (!quoted && !swapped) ++t_.bothRefuse;
            else if (swapped) ++t_.onlyTheSwapAdmits;
            else ++t_.onlyTheQuoteAdmits;
            if (quoted == swapped) continue;
            if (swapped) {
                assertTrue(
                    _quoteAdmits(isToken0In, amountIn, TOLERANCE_BPS + slackBps),
                    "the quote refuses a swap the pair admits by more than one step of spread"
                );
            } else {
                assertFalse(
                    _quoteAdmits(isToken0In, amountIn, TOLERANCE_BPS - slackBps),
                    "the quote admits a swap the pair refuses by more than one step of spread"
                );
            }
        }
        assertGt(t_.bothAdmit, 0, "the probe never admits: the boundary is not bracketed");
        assertGt(t_.bothRefuse, 0, "the probe never refuses: the boundary is not bracketed");
        assertGt(t_.admittedWithAStep, 0, "no probed swap took a step");
    }

    function test_quoteAmountOut_disagreesWithARepeggingToken0InSwapByAtMostOneStepOfSpread() public {
        _swap(false, 200_000e18);
        vm.warp(vm.getBlockTimestamp() + 1000);

        Tally memory t = _probe(true, 620_000e18, 720_000e18, 2500e18);

        assertGt(t.onlyTheSwapAdmits, 2, "the step toward the anchor admits swaps the quote refuses");
        assertEq(t.onlyTheQuoteAdmits, 0, "a step toward the anchor never refuses a swap the quote admits");
    }

    function test_quoteAmountOut_disagreesWithARepeggingToken1InSwapByAtMostOneStepOfSpread() public {
        _swap(true, 400_000e18);
        vm.warp(vm.getBlockTimestamp() + 1000);

        Tally memory t = _probe(false, 300_000e18, 380_000e18, 2000e18);

        assertGt(t.onlyTheSwapAdmits, 2, "the step toward the anchor admits swaps the quote refuses");
        assertEq(t.onlyTheQuoteAdmits, 0, "a step toward the anchor never refuses a swap the quote admits");
    }

    function test_quoteAmountOut_agreesWithEverySwapOnceNoStepIsDue() public {
        _swap(false, 200_000e18);
        vm.warp(vm.getBlockTimestamp() + 1000);
        (uint64 allowedExtraProfit,, uint64 maTime) = views.getRepegParams();
        factory.setRepegParams(allowedExtraProfit, 1e18 - 1, maTime, _pairs());
        assertFalse(_preview().available, "no step is due");

        uint256 admitted;
        uint256 refused;
        for (uint256 amountIn = 620_000e18; amountIn <= 720_000e18; amountIn += 2500e18) {
            bool quoted = _quoteAdmits(true, amountIn, TOLERANCE_BPS);
            (bool swapped, bool stepped) = _swapAdmits(true, amountIn);
            assertFalse(stepped, "a swap took a step");
            assertEq(quoted, swapped, "the quote and a swap that takes no step disagree");
            if (swapped) ++admitted;
            else ++refused;
        }
        assertGt(admitted, 0, "the probe never admits: the boundary is not bracketed");
        assertGt(refused, 0, "the probe never refuses: the boundary is not bracketed");
    }
}
