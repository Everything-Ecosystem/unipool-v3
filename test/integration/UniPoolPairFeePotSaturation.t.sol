// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import {
    UniPoolPairFeePotSaturationHarness,
    deployUniPoolPairFeePotSaturationHarness
} from "../harness/UniPoolPairFeePotSaturationHarness.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairFeePotSaturationTest is UniPoolPairFillFixture {
    uint256 internal constant POT_CAP = type(uint128).max;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairFeePotSaturationHarness()));
        _openToken1Loan(borrower, 2000e18, 2);
        vm.warp(vm.getBlockTimestamp() + 30 days);
    }

    function _harness() internal view returns (UniPoolPairFeePotSaturationHarness harness_) {
        harness_ = UniPoolPairFeePotSaturationHarness(address(pair));
    }

    function _pendingCut() internal view returns (uint256 cut_) {
        Ledger memory l = pair.ledger1();
        uint256 mNew = IUniPoolPair(address(pair)).previewInterestMultiplier1(vm.getBlockTimestamp());
        (, cut_,) = SupplyIndex._accrueSupplyIndex(
            l.supplyIndex,
            l.interestMultiplier,
            mNew,
            l.scaledBorrow,
            l.totalSupplyShares,
            l.protocolInterestFeePips,
            l.interestCutFraction
        );
    }

    function _forcePotPastTheCapByOneHundred(uint256 realized) internal returns (uint256 cut_) {
        cut_ = _pendingCut();
        assertGt(cut_, 1000, "setup: the pending step books a cut");
        uint256 pot = POT_CAP - cut_ + 100;
        _harness().forceFeePot(false, uint128(pot), uint128(pot - realized));
    }

    function test_updateState_cutPastThePotsRoom_tracksOnlyWhatThePotTookAndKeepsTheRealizedSlice() public {
        uint256 cut = _forcePotPastTheCapByOneHundred(150);
        Ledger memory before = pair.ledger1();
        assertGt(cut, POT_CAP - before.protocolFeesAccumulated, "setup: the cut passes the pot's room");
        uint256 projected = _harness().projectedSide(false).unrealizedInterestCut;

        pair.updateState();

        Ledger memory post = pair.ledger1();
        assertEq(post.protocolFeesAccumulated, POT_CAP, "the pot saturates instead of reverting");
        assertEq(
            post.unrealizedInterestCut,
            before.unrealizedInterestCut + (POT_CAP - before.protocolFeesAccumulated),
            "the tracked cut grows by what the pot took"
        );
        assertEq(projected, post.unrealizedInterestCut, "the projection books the cut as the accrual does");
        assertEq(IUniPoolPair(address(pair)).getRealizedFeeReserve(false), 150, "the realized slice survives");
    }

    function test_updateState_saturatedPot_keepsTheRealizedSliceAcrossLaterSteps() public {
        _forcePotPastTheCapByOneHundred(5);
        uint256 projected = _harness().projectedSide(false).unrealizedInterestCut;

        pair.updateState();

        Ledger memory post = pair.ledger1();
        assertEq(post.protocolFeesAccumulated, POT_CAP, "the pot saturates");
        assertEq(post.unrealizedInterestCut, POT_CAP - 5, "the tracked cut fills the pot past the realized slice");
        assertEq(projected, POT_CAP - 5, "the projection books it alike");
        assertEq(IUniPoolPair(address(pair)).getRealizedFeeReserve(false), 5, "the realized slice survives");

        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertGt(_pendingCut(), 0, "setup: the next step books a cut too");
        projected = _harness().projectedSide(false).unrealizedInterestCut;
        pair.updateState();
        post = pair.ledger1();
        assertEq(post.protocolFeesAccumulated, POT_CAP, "a saturated pot stays pinned");
        assertEq(post.unrealizedInterestCut, POT_CAP - 5, "a full pot takes nothing, so the cut does not move");
        assertEq(projected, POT_CAP - 5);
        assertEq(IUniPoolPair(address(pair)).getRealizedFeeReserve(false), 5, "the realized slice still survives");
    }

    function test_distributeProtocolFees_atTheSaturatedPotPaysOnlyTheRealizedSlice() public {
        _forcePotPastTheCapByOneHundred(150);
        pair.updateState();
        uint256 unrealized = pair.ledger1().unrealizedInterestCut;
        uint256 collectorBefore = token1.balanceOf(feeCollector);

        IUniPoolPair(address(pair)).distributeProtocolFees();

        assertEq(token1.balanceOf(feeCollector) - collectorBefore, 150, "only the realized slice is paid");
        Ledger memory post = pair.ledger1();
        assertEq(post.protocolFeesAccumulated, unrealized, "the pot keeps the tracked cut");
        assertEq(post.unrealizedInterestCut, unrealized);
        assertEq(IUniPoolPair(address(pair)).getRealizedFeeReserve(false), 0);
    }

    function test_distributeProtocolFees_afterTheSaturatingStepPaysTheRealizedSliceItKept() public {
        _forcePotPastTheCapByOneHundred(5);
        pair.updateState();
        uint256 collectorBefore = token1.balanceOf(feeCollector);

        vm.recordLogs();
        IUniPoolPair(address(pair)).distributeProtocolFees();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(token1.balanceOf(feeCollector) - collectorBefore, 5, "the realized slice is paid");
        assertEq(pair.ledger1().protocolFeesAccumulated, POT_CAP - 5, "the pot keeps the tracked cut");
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.ProtocolFeesDistributed.selector) continue;
            (, uint128 amount1,, uint128 remaining1) = abi.decode(logs[i].data, (uint128, uint128, uint128, uint128));
            assertEq(amount1, 5, "the distribution reports the realized token1 payout");
            assertEq(remaining1, POT_CAP - 5, "and the tracked cut as what remains");
            ++seen;
        }
        assertEq(seen, 1, "the distribution is reported once");
    }
}
