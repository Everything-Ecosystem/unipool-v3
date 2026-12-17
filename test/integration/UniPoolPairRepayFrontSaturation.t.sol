// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm } from "forge-std/Vm.sol";

import { LoanId, LoanInfo, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { FrontSaturationHarness, deployFrontSaturationHarness } from "../harness/FrontSaturationHarness.t.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairMoveLoanTickFixture } from "./UniPoolPairMoveLoanTickFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairRepayFrontSaturationTest is UniPoolPairMoveLoanTickFixture {
    struct Unwind {
        uint256 count;
        uint128 unwound;
        int128 frontedYieldAfter;
        bool isLoss;
    }

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployFrontSaturationHarness()));
    }

    function test_repay_supplierCashPastInt128Min_saturatesTheLedgerAndStillCloses() public {
        (LoanId id, uint128 collateral) = _openToken1Loan(alice, AMOUNT, 10);
        uint128 amount = _v().getLoan(id).amount;
        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();
        uint256 snapshot = vm.snapshotState();

        _harness().forceFrontedYield(false, 0);
        Unwind memory exact = _repayRecorded(id, amount);
        assertEq(exact.count, 1, "the interest cash unwinds the front once");
        assertGt(exact.unwound, 1, "more supplier cash arrives than the ledger has room for");
        assertEq(int256(exact.frontedYieldAfter), -int256(uint256(exact.unwound)), "an exact decrease");
        vm.revertToState(snapshot);

        _harness().forceFrontedYield(false, type(int128).min + 1);
        uint256 wallet = token0.balanceOf(alice);
        Unwind memory saturated = _repayRecorded(id, amount);

        assertEq(_harness().signedFront(false), type(int128).min, "the ledger saturates at int128.min");
        assertEq(saturated.count, 1, "one unwind event");
        assertEq(saturated.frontedYieldAfter, type(int128).min, "the event's ledger value is exact");
        assertEq(saturated.unwound, exact.unwound, "the event carries the whole supplier cash");
        assertFalse(saturated.isLoss, "a realization, not a loss");
        assertEq(token0.balanceOf(alice) - wallet, collateral, "the collateral comes back whole");
    }

    function test_repay_sameBlockAtTheGenesisMultiplier_emitsNoFrontingUnwound() public {
        (LoanId id,) = _openToken1Loan(alice, AMOUNT, 10);
        LoanInfo memory loan = _v().getLoan(id);
        assertEq(_v().getInterestMultiplier1(), RAY, "no interest has accrued");
        int128 frontBefore = _harness().signedFront(false);

        Unwind memory unwind = _repayRecorded(id, loan.amount);

        assertEq(unwind.count, 0, "no supplier cash, no unwind event");
        assertEq(_harness().signedFront(false), frontBefore, "the ledger is untouched");
    }

    function _repayRecorded(LoanId id, uint128 amount) internal returns (Unwind memory unwind_) {
        token1.mint(alice, 2 * uint256(amount));
        vm.startPrank(alice);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        (bool repaid,) = pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp()),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(repaid, "the close lands");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.FrontingUnwound.selector) {
                continue;
            }
            (bool isToken0, uint128 unwound, int128 frontedYieldAfter, bool isLoss) =
                abi.decode(logs[i].data, (bool, uint128, int128, bool));
            if (isToken0) continue;
            ++unwind_.count;
            (unwind_.unwound, unwind_.frontedYieldAfter, unwind_.isLoss) = (unwound, frontedYieldAfter, isLoss);
        }
    }

    function _harness() internal view returns (FrontSaturationHarness harness_) {
        harness_ = FrontSaturationHarness(address(pair));
    }
}
