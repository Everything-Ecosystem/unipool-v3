// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    RepegPreviewPreambleHarness,
    deployRepegPreviewPreambleHarness
} from "../harness/RepegPreviewPreambleHarness.t.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairRepegPreviewPreambleTest is UniPoolPairAvailabilityFixture {
    uint256 internal constant DOOR_TOLERANCE = 1e3;

    address internal donor = address(0xD0D0);

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployRepegPreviewPreambleHarness()));
    }

    function test_previewRepeg_token0DonationIsTheDoorsMinimumBehindADueBacklog() public {
        _driveToBacklog(8, 30e18, DefaultPairConfig.PRICE_DECAY + 1);
        _harness().seedStarvedRepeg(8000, 4);
        (bool gatePassed, uint256 amount0,) = _quote();
        assertFalse(gatePassed);
        _assertTheDoorsMinimum(true, amount0);
    }

    function test_previewRepeg_token1DonationIsTheDoorsMinimumBehindADueBacklog() public {
        _driveToBacklog(8, 30e18, DefaultPairConfig.PRICE_DECAY + 1);
        _harness().seedStarvedRepeg(8000, 4);
        (bool gatePassed,, uint256 amount1) = _quote();
        assertFalse(gatePassed);
        _assertTheDoorsMinimum(false, amount1);
    }

    function test_previewRepeg_matchesThePreviewTheSettleLeavesBehindADueBacklog() public {
        _driveToBacklog(8, 30e18, DefaultPairConfig.PRICE_DECAY + 1);
        _assertMatchesTheSettledPreview();
    }

    function test_previewRepeg_reportsNoDonationWhileThePreambleParks() public {
        _driveToBacklog(72, 1e17, DefaultPairConfig.PRICE_DECAY + 1);
        _harness().seedStarvedRepeg(8000, 4);
        (, bool parked) = _harness().previewSettle();
        assertTrue(parked, "the preamble parks the backlog");

        (, uint256 amount0, uint256 amount1) = _quote();
        assertEq(amount0, type(uint128).max);
        assertEq(amount1, type(uint128).max);
        (bool committed, bytes4 error_) = _tryDonate(true, 1000e18);
        assertFalse(committed);
        assertEq(error_, IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
    }

    function test_previewRepeg_reportsNoStepTheForcedCallSkipsWhileThePreambleParks() public {
        _driveToBacklog(72, 1e17, DefaultPairConfig.PRICE_DECAY + 1);
        _harness().seedStarvedRepeg(8000, 4);
        (, bool parked) = _harness().previewSettle();
        assertTrue(parked, "the preamble parks the backlog");
        (,, uint256 priceScaleBefore,,,) = IUniPoolPair(address(pair)).getCurveParams();

        (bool available, uint256 candidate, uint256 vpCandidate, bool gatePassed, uint256 valueLost,,) =
            IUniPoolPair(address(pair)).previewRepeg();
        assertFalse(available, "available");
        assertEq(candidate, 0, "priceScaleCandidate");
        assertEq(vpCandidate, 0, "virtualPriceCandidate");
        assertFalse(gatePassed, "profitGatePassed");
        assertEq(valueLost, 0, "valueLostIfForced");

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        bool[] memory forced = factory.forceRepeg(pairs);
        assertFalse(forced[0], "the parked forced call commits no step");
        (,, uint256 priceScaleAfter,,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertEq(priceScaleAfter, priceScaleBefore);
    }

    function test_previewRepeg_isTheDoorsMinimumMidRampBehindADueBacklog() public {
        _startRamp(10 days);
        _driveToBacklog(8, 30e18, DefaultPairConfig.PRICE_DECAY + 1);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        _assertBacklogStillDue();
        _harness().seedStarvedRepeg(8000, 4);
        (bool gatePassed, uint256 amount0, uint256 amount1) = _quote();
        assertFalse(gatePassed);
        _assertTheDoorsMinimum(true, amount0);
        _assertTheDoorsMinimum(false, amount1);
    }

    function test_previewRepeg_isTheDoorsMinimumOnceARampEndsBehindADueBacklog() public {
        _startRamp(2 days);
        _driveToBacklog(8, 30e18, DefaultPairConfig.PRICE_DECAY + 1);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        _assertBacklogStillDue();
        (,,,,, uint64 rampEnd) = IUniPoolPair(address(pair)).getAGammaRampState();
        assertTrue(rampEnd != 0 && vm.getBlockTimestamp() >= rampEnd, "the ramp ended with its debt still open");
        _harness().seedStarvedRepeg(8000, 4);
        (bool gatePassed, uint256 amount0, uint256 amount1) = _quote();
        assertFalse(gatePassed);
        _assertTheDoorsMinimum(true, amount0);
        _assertTheDoorsMinimum(false, amount1);
    }

    /// forge-config: default.fuzz.runs = 32
    function testFuzz_previewRepeg_matchesThePreviewTheSettleLeavesAcrossARamp(
        uint32 rampLength,
        uint32 wait,
        bool seed
    ) public {
        rampLength = uint32(bound(rampLength, 1 days, 20 days));
        wait = uint32(bound(wait, DefaultPairConfig.PRICE_DECAY + 1, 30 days));
        _startRamp(rampLength);
        _driveToBacklog(8, 30e18, wait);
        if (seed) _harness().seedStarvedRepeg(8000, 4);
        _assertMatchesTheSettledPreview();
    }

    /// forge-config: default.fuzz.runs = 32
    function testFuzz_previewRepeg_matchesThePreviewTheSettleLeaves(uint8 rungs, uint32 wait, bool seed) public {
        rungs = uint8(bound(rungs, 1, 8));
        wait = uint32(bound(wait, DefaultPairConfig.PRICE_DECAY + 1, 30 days));
        _driveToBacklog(rungs, 30e18, wait);
        if (seed) _harness().seedStarvedRepeg(8000, 4);
        _assertMatchesTheSettledPreview();
    }

    function _harness() internal view returns (RepegPreviewPreambleHarness) {
        return RepegPreviewPreambleHarness(address(pair));
    }

    function _quote() internal view returns (bool gatePassed_, uint256 amount0_, uint256 amount1_) {
        (,,, gatePassed_,, amount0_, amount1_) = IUniPoolPair(address(pair)).previewRepeg();
    }

    function _startRamp(uint256 length) internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        (uint64 ann, uint64 gamma,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        factory.rampAGamma(ann * 2, gamma, uint64(vm.getBlockTimestamp() + length), pairs);
    }

    function _assertBacklogStillDue() internal view {
        (uint256 ticks,) = _harness().previewSettle();
        assertGt(ticks, 0, "the next preamble settles a due backlog");
    }

    function _driveToBacklog(uint256 rungs, uint128 amount, uint256 wait) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        for (uint256 j; j < rungs; ++j) {
            _tryBorrowToken0(amount, int16(int256(1 + j)));
        }
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertGt(loans0, 0, "the ladder opened a token0 loan");
        Ledger memory l0 = pair.ledger0();
        uint256 headroom = uint256(l0.pricingReserve) - l0.totalBorrowed;
        uint128 gapIn;
        for (uint128 c = 650e18; c >= 100e18; c -= 25e18) {
            if (pair.pureCurveOut(true, c) < headroom - 10e18) {
                gapIn = c;
                break;
            }
        }
        assertGt(gapIn, 0, "a reserve-admitted gap swap exists");
        _swap(gapIn, true);
        vm.warp(vm.getBlockTimestamp() + wait);
        (uint256 ticks,) = _harness().previewSettle();
        assertGt(ticks, 0, "the next preamble settles a due backlog");
    }

    function _assertMatchesTheSettledPreview() internal {
        (bool gateBefore, uint256 amount0Before, uint256 amount1Before) = _quote();
        uint256 snapshot = vm.snapshotState();
        pair.stabilize();
        (bool gateAfter, uint256 amount0After, uint256 amount1After) = _quote();
        vm.revertToState(snapshot);
        assertEq(gateBefore, gateAfter, "the gate verdict");
        _assertCloseOrEqualSentinel(amount0Before, amount0After, "token0 donation");
        _assertCloseOrEqualSentinel(amount1Before, amount1After, "token1 donation");
    }

    function _assertCloseOrEqualSentinel(uint256 before, uint256 settled, string memory what) internal pure {
        if (before == type(uint128).max || settled == type(uint128).max) {
            assertEq(before, settled, what);
        } else {
            assertApproxEqRel(before, settled, DOOR_TOLERANCE, what);
        }
    }

    function _assertTheDoorsMinimum(bool isToken0, uint256 amount) internal {
        assertLt(amount, type(uint128).max, "a single-sided donation funds the repeg");
        (bool committed,) = _tryDonate(isToken0, amount);
        assertTrue(committed, "the previewed donation funds the repeg through the door");
        uint256 below = amount - amount * DOOR_TOLERANCE / 1e18 - 1;
        (bool committedBelow, bytes4 errorBelow) = _tryDonate(isToken0, below);
        assertFalse(committedBelow, "a donation a hair below the preview does not");
        assertEq(errorBelow, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
    }

    function _tryDonate(bool isToken0, uint256 amount) internal returns (bool committed_, bytes4 error_) {
        uint256 snapshot = vm.snapshotState();
        MockERC20 token = isToken0 ? token0 : token1;
        token.mint(donor, amount);
        vm.startPrank(donor);
        token.approve(address(pair), amount);
        try IUniPoolPair(address(pair))
            .repegDonate(isToken0 ? uint128(amount) : 0, isToken0 ? 0 : uint128(amount)) returns (
            bool committed
        ) {
            committed_ = committed;
        } catch (bytes memory err) {
            error_ = bytes4(err);
        }
        vm.stopPrank();
        vm.revertToState(snapshot);
    }
}
