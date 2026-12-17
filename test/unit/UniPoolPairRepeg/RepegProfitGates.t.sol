// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { RepegSurfaceHarness, RepegSurfaceTest } from "./RepegCandidateFoldDomain.t.sol";

contract RepegProfitGatesTest is RepegSurfaceTest {
    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant ADJUSTMENT_STEP = 2e15;
    uint256 internal constant RAISING_SCALE = 2e18;
    uint256 internal constant RAISING_CANDIDATE = 1.6e18;
    uint256 internal constant LOWERING_SCALE = 1e18;
    uint256 internal constant LOWERING_ORACLE = 1.204e18;
    uint256 internal constant LOWERING_CANDIDATE = 1.0408e18;
    uint256 internal constant SQUARE_ALWAYS_EXCEEDS = (1 << 128) * 1e9;
    uint256 internal constant FIVE_TO_THE_18 = 5 ** 18;

    struct Case {
        uint256 priceScale;
        uint256 candidate;
        uint256 supply;
        uint256 virtualPrice;
        uint256 candidateVirtualPrice;
        uint256 margin;
        uint256 xcpProfit;
        bool expected;
    }

    function _raising(uint256 size) internal returns (RepegSurfaceHarness harness_) {
        harness_ = _seeded(RAISING_SCALE, 0, WAD);
        harness_.setReserves(uint128(size), uint128(size / 2));
    }

    function _lowering(uint256 size) internal returns (RepegSurfaceHarness harness_) {
        harness_ = _seeded(LOWERING_SCALE, LOWERING_ORACLE, WAD);
        harness_.setReserves(uint128(102 * size / 100), uint128(98 * size / 100));
    }

    function _belowBreakEven(uint256 lpSupply) internal returns (RepegSurfaceHarness harness_) {
        harness_ = _seeded(RAISING_SCALE, 0, WAD);
        harness_.setAllowedExtraProfit(0);
        harness_.setLpSupply(lpSupply == 0 ? harness_.coldXcp() * WAD / 0.9e18 : lpSupply);
        harness_.setProfit(0.9e18, 0.5e18);
    }

    function _xcpAt(uint256 reserve0, uint256 reserve1, uint256 priceScale) internal pure returns (uint256 xcp_) {
        (uint256 d, bool ok) = CryptoSwapMath._tryGetD(ANN, GAMMA, reserve0, reserve1 * priceScale / WAD);
        assertTrue(ok, "the candidate balances solve");
        xcp_ = CryptoSwapMath._getXcp(d, priceScale);
    }

    function _squareExceeds(uint256 value, uint256 xcpProfit) internal pure returns (bool exceeds_) {
        if (value >= SQUARE_ALWAYS_EXCEEDS) return true;
        uint256 quotient = FixedPointMathLib.fullMulDiv(value, value, WAD);
        exceeds_ = quotient > xcpProfit || (quotient == xcpProfit && mulmod(value, value, WAD) != 0);
    }

    function _profitWhoseFullProductBorrows(uint256 virtualPrice)
        internal
        pure
        returns (bool found_, uint256 xcpProfit_)
    {
        uint256 squareHi = FixedPointMathLib.fullMulDiv(virtualPrice, virtualPrice, 1 << 255) >> 1;
        uint256 shortOfTheLimb = mulmod(squareHi, 1 << 238, FIVE_TO_THE_18);
        if (shortOfTheLimb == 0 || shortOfTheLimb << 18 > squareHi) return (false, 0);
        xcpProfit_ = FixedPointMathLib.fullMulDiv(squareHi, 1 << 238, FIVE_TO_THE_18);
        assertEq(
            FixedPointMathLib.fullMulDiv(xcpProfit_, WAD, 1 << 255) >> 1,
            squareHi - 1,
            "the bound's high limb is one under the square's"
        );
        assertEq(
            mulmod(xcpProfit_, WAD, type(uint256).max),
            squareHi - (shortOfTheLimb << 18),
            "the bound's low limb is within its high limb of the top"
        );
        found_ = true;
    }

    function _stepped(RepegSurfaceHarness harness) internal returns (bool stepped_) {
        uint256 before = harness.priceScaleView();
        vm.recordLogs();
        assertTrue(harness.tweak());
        stepped_ = harness.priceScaleView() != before;
        assertEq(_emitted(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), stepped_, "the announcement");
        assertEq(harness.surface().lastStepTimestamp, stepped_ ? block.timestamp : 0, "the step date");
    }

    function _assertTheDoorsMinimum(RepegSurfaceHarness harness, bool isToken0, uint256 amount) internal {
        assertGt(amount, 1, "the donation is more than dust");
        assertLt(amount, NO_DONATION, "a single sided donation funds the step");
        (bool committed,) = isToken0 ? _donate(harness, amount, 0) : _donate(harness, 0, amount);
        assertTrue(committed, "the previewed donation commits the step");
        (bool committedBelow, bytes4 errorBelow) =
            isToken0 ? _donate(harness, amount - 1, 0) : _donate(harness, 0, amount - 1);
        assertFalse(committedBelow, "one unit less commits it too");
        assertEq(errorBelow, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
    }

    function test_tweakPrice_allowedExtraProfitWithholdsAStepTheCandidateGateFunds() public {
        RepegSurfaceHarness harness = _seeded(RAISING_SCALE, 0, WAD);
        (uint256 virtualPrice, uint256 xcpProfit) = _bookAtRest(harness);
        uint64 widestFundingBuffer = uint64(virtualPrice - FixedPointMathLib.sqrt(xcpProfit * WAD) - 1);
        assertGt(widestFundingBuffer, 2e12, "the default buffer funds the step");

        harness.setAllowedExtraProfit(widestFundingBuffer + 1);
        Preview memory v = _preview(harness);
        assertTrue(v.available, "a step exists");
        assertGt(v.virtualPriceCandidate, WAD, "the candidate clears break-even");
        assertGt(v.virtualPriceCandidate * v.virtualPriceCandidate, xcpProfit * WAD, "the candidate gate funds it");
        assertFalse(v.gatePassed, "the preview announces a step the buffer withholds");
        assertFalse(_stepped(harness), "the buffer did not withhold the step");
        assertEq(harness.virtualPriceView(), virtualPrice, "the pre-repeg virtual price is booked");

        harness.setAllowedExtraProfit(widestFundingBuffer);
        assertTrue(_preview(harness).gatePassed, "one unit less buffer funds the step");
        assertTrue(_stepped(harness), "one unit less buffer did not commit the step");
        assertEq(harness.priceScaleView(), RAISING_CANDIDATE);
    }

    function test_previewRepeg_quotesTheDonationThatLiftsTheVirtualPricePastTheBuffer() public {
        RepegSurfaceHarness harness = _seeded(RAISING_SCALE, 0, WAD);
        (uint256 virtualPrice, uint256 xcpProfit) = _bookAtRest(harness);
        harness.setAllowedExtraProfit(uint64(virtualPrice - FixedPointMathLib.sqrt(xcpProfit * WAD) - 1 + 1e9));

        Preview memory v = _preview(harness);

        assertTrue(v.available && !v.gatePassed, "the buffer withholds the step");
        _assertTheDoorsMinimum(harness, true, v.donation0);
        _assertTheDoorsMinimum(harness, false, v.donation1);
    }

    function test_tweakPrice_declinesAStepBelowBreakEvenAfterALossReBaseline() public {
        RepegSurfaceHarness harness = _belowBreakEven(0);
        (uint256 virtualPrice, uint256 xcpProfit) = _bookAtRest(harness);
        assertLt(xcpProfit, WAD, "the profit tracker sits under break-even");
        assertLt(virtualPrice, WAD, "the virtual price sits under break-even");
        assertGt(virtualPrice * virtualPrice, xcpProfit * WAD, "the outer gate attempts a step");

        Preview memory v = _preview(harness);
        assertTrue(v.available);
        assertEq(v.priceScaleCandidate, RAISING_CANDIDATE);
        assertLt(v.virtualPriceCandidate, WAD, "the candidate sits under break-even");
        assertGt(v.virtualPriceCandidate * v.virtualPriceCandidate, xcpProfit * WAD, "the reserved profit is whole");
        assertFalse(v.gatePassed, "the preview announces a step under break-even");
        assertEq(v.valueLost, 0, "the step raises the virtual price");

        assertFalse(_stepped(harness), "a step committed under break-even");

        vm.recordLogs();
        assertTrue(harness.forceRepegWrapper(), "the forced door is past the gate");
        assertTrue(_emitted(vm.getRecordedLogs(), IUniPoolPairCore.RepegForced.selector));
        assertEq(harness.priceScaleView(), RAISING_CANDIDATE);
        assertEq(harness.virtualPriceView(), v.virtualPriceCandidate);
    }

    function test_previewRepeg_quotesTheDonationThatLiftsTheCandidatePastBreakEven() public {
        RepegSurfaceHarness harness = _belowBreakEven(0);

        Preview memory v = _preview(harness);

        assertTrue(v.available && !v.gatePassed);
        _assertTheDoorsMinimum(harness, true, v.donation0);
        _assertTheDoorsMinimum(harness, false, v.donation1);
    }

    function test_tweakPrice_commitsOnlyStrictlyAboveBreakEven() public {
        uint256 xcpAtCandidate = _xcpAt(1e18, 0.5e18, RAISING_CANDIDATE);

        RepegSurfaceHarness atBreakEven = _belowBreakEven(xcpAtCandidate);
        Preview memory v = _preview(atBreakEven);
        assertEq(v.virtualPriceCandidate, WAD, "the candidate sits exactly on break-even");
        assertFalse(v.gatePassed);
        assertFalse(_stepped(atBreakEven), "a step committed at break-even");

        RepegSurfaceHarness above = _belowBreakEven(xcpAtCandidate - 1);
        v = _preview(above);
        assertEq(v.virtualPriceCandidate, WAD + 1, "the candidate sits one wei above break-even");
        assertTrue(v.gatePassed);
        assertTrue(_stepped(above), "no step one wei above break-even");
        assertEq(above.priceScaleView(), RAISING_CANDIDATE);
    }

    function test_tweakPrice_attemptsNoStepAtAnExactTieOfTheOuterGate() public {
        RepegSurfaceHarness harness = _seeded(RAISING_SCALE, 0, WAD);
        (uint256 virtualPrice,) = _bookAtRest(harness);
        uint256 root = virtualPrice / 1e9;
        harness.setAllowedExtraProfit(uint64(virtualPrice - root * 1e9));

        harness.setProfit(virtualPrice, root * root);
        assertFalse(_preview(harness).gatePassed, "the preview passes the gate at a tie");
        assertFalse(_stepped(harness), "a step at a tie");

        harness.setProfit(virtualPrice, root * root + 1);
        assertFalse(_stepped(harness), "a step one unit of profit past the tie");

        harness.setProfit(virtualPrice, root * root - 1);
        assertTrue(_preview(harness).gatePassed, "the preview fails the gate one unit under the tie");
        assertTrue(_stepped(harness), "no step one unit of profit under the tie");
        assertEq(harness.priceScaleView(), RAISING_CANDIDATE);
    }

    function test_tweakPrice_commitsNoStepAtAnExactTieOfTheCandidateGate() public {
        RepegSurfaceHarness harness = _lowering(1e18);
        harness.setAllowedExtraProfit(0);
        harness.setLpSupply(1e9);
        (uint256 virtualPrice,) = _bookAtRest(harness);
        uint256 root = _xcpAt(1.02e18, 0.98e18, LOWERING_CANDIDATE);
        Preview memory v = _preview(harness);
        assertEq(v.priceScaleCandidate, LOWERING_CANDIDATE);
        assertEq(v.virtualPriceCandidate, root * 1e9, "the candidate's virtual price is a whole multiple of 1e9");
        assertGt(virtualPrice, v.virtualPriceCandidate, "the step lowers the virtual price");

        harness.setProfit(virtualPrice, root * root);
        assertFalse(_preview(harness).gatePassed, "the preview passes the gate at a tie");
        assertFalse(_stepped(harness), "a step at a tie");

        harness.setProfit(virtualPrice, root * root + 1);
        assertFalse(_stepped(harness), "a step one unit of profit past the tie");

        harness.setProfit(virtualPrice, root * root - 1);
        assertTrue(_preview(harness).gatePassed, "the preview fails the gate one unit under the tie");
        assertTrue(_stepped(harness), "no step one unit of profit under the tie");
        assertEq(harness.priceScaleView(), LOWERING_CANDIDATE);
    }

    function test_tweakPrice_gatesHoldWhereTheSquareOverflowsAWord() public {
        RepegSurfaceHarness harness = _raising(1e29);
        harness.setAllowedExtraProfit(0);
        harness.setLpSupply(1);
        (uint256 virtualPrice,) = _bookAtRest(harness);
        assertGt(virtualPrice, type(uint128).max, "the square of the virtual price overflows a word");
        assertLt(virtualPrice, SQUARE_ALWAYS_EXCEEDS, "a profit tracker can still outweigh the square");
        uint256 remainder = mulmod(virtualPrice, virtualPrice, WAD);

        harness.setProfit(virtualPrice, type(uint256).max);
        assertFalse(_stepped(harness), "a step against a profit tracker the square cannot reach");

        harness.setProfit(virtualPrice, FixedPointMathLib.fullMulDiv(virtualPrice, virtualPrice, WAD));
        assertEq(_stepped(harness), remainder != 0, "the low limb decides where the high limbs are equal");

        harness = _raising(1e29);
        harness.setAllowedExtraProfit(0);
        harness.setLpSupply(1);
        (virtualPrice,) = _bookAtRest(harness);
        harness.setProfit(virtualPrice, FixedPointMathLib.fullMulDiv(virtualPrice, virtualPrice, WAD) - 1);
        assertTrue(_stepped(harness), "no step with the square one unit of profit ahead");
        assertEq(harness.priceScaleView(), RAISING_CANDIDATE);
    }

    function test_tweakPrice_gateHoldsWhereTheBoundsFullProductBorrowsFromItsHighLimb() public {
        for (uint256 i; i < 16; ++i) {
            RepegSurfaceHarness harness = _raising(4e29 + i * 1e27);
            harness.setAllowedExtraProfit(0);
            harness.setLpSupply(1);
            (uint256 virtualPrice,) = _bookAtRest(harness);
            (bool found, uint256 xcpProfit) = _profitWhoseFullProductBorrows(virtualPrice);
            if (!found) continue;
            assertTrue(_squareExceeds(virtualPrice, xcpProfit), "the square is one high limb ahead of the bound");

            harness.setProfit(virtualPrice, xcpProfit);

            assertTrue(_stepped(harness), "no step although the square is ahead of the bound");
            assertEq(harness.priceScaleView(), RAISING_CANDIDATE);
            return;
        }
        assertTrue(false, "no virtual price of the sweep puts the bound's product in the borrow case");
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_tweakPrice_stepsExactlyWhereBothGatesHoldOnTheFullProducts(
        bool lowering,
        uint256 sizeSeed,
        uint256 supplySeed,
        uint256 profitSeed,
        uint64 bufferSeed
    ) public {
        uint256 size = 1e18 * 10 ** (sizeSeed % 13);
        RepegSurfaceHarness harness = lowering ? _lowering(size) : _raising(size);
        Case memory c;
        c.supply = (1 + (supplySeed >> 8) % 9) * 10 ** (supplySeed % 31);
        c.priceScale = lowering ? LOWERING_SCALE : RAISING_SCALE;
        c.candidate = _candidateScale(c.priceScale, lowering ? LOWERING_ORACLE : 0, ADJUSTMENT_STEP);
        harness.setLpSupply(c.supply);
        harness.setAllowedExtraProfit(uint64(bufferSeed % WAD));
        (c.virtualPrice,) = _bookAtRest(harness);
        c.margin = c.virtualPrice > bufferSeed % WAD ? c.virtualPrice - bufferSeed % WAD : 0;
        c.candidateVirtualPrice = WAD
            * (lowering ? _xcpAt(102 * size / 100, 98 * size / 100, c.candidate) : _xcpAt(size, size / 2, c.candidate))
            / c.supply;
        c.xcpProfit = _profitNearATie(c, profitSeed);
        c.expected = _squareExceeds(c.margin, c.xcpProfit) && c.candidateVirtualPrice > WAD
            && _squareExceeds(c.candidateVirtualPrice, c.xcpProfit);

        harness.setProfit(c.virtualPrice, c.xcpProfit);

        assertEq(_stepped(harness), c.expected, "the step and the two gates on the full products disagree");
        if (c.expected) assertEq(harness.priceScaleView(), c.candidate, "the committed scale");
    }

    function _profitNearATie(Case memory c, uint256 profitSeed) internal pure returns (uint256 xcpProfit_) {
        uint256 mode = profitSeed % 4;
        uint256 value = mode == 1 ? c.margin : c.candidateVirtualPrice;
        if (mode == 0 || value >= SQUARE_ALWAYS_EXCEEDS) return profitSeed;
        if (mode == 3) return (profitSeed >> 8) % (4 * c.virtualPrice + 1);
        uint256 tie = FixedPointMathLib.fullMulDiv(value, value, WAD);
        uint256 offset = (profitSeed >> 8) % 3;
        if (tie == 0 || tie == type(uint256).max) return tie;
        xcpProfit_ = tie + offset - 1;
    }
}
