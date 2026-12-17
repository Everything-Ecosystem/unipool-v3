// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolSupplyTokenExitRefusalGatesTest is UniPoolPairSupplyExitDriver {
    UniPoolSupplyToken internal supply0;

    function setUp() public override {
        super.setUp();
        (address s0,) = _v().getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
    }

    function _refusalOf(Arm arm) internal pure returns (bytes4 selector_) {
        if (arm == Arm.CAPACITY) return IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector;
        if (arm == Arm.DOMAIN) return IUniPoolPairCore.UniPoolPairInvalidAmount.selector;
        selector_ = IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector;
    }

    function _capacityBound() internal {
        _seasonAndLend(400_000e18);
        _ladderBorrowT0(borrower, 9900);
        vm.warp(vm.getBlockTimestamp() + 120 days);
        _stabilize();
    }

    function _envelopeBound() internal {
        _lend0(lender, 400_000e18);
        _ladderBorrowT0(borrower, 5000);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();
        _ladderBorrowT0(borrower, 9950);
        _stabilize();
    }

    function _domainBound() internal {
        _seasonAndLend(400_000e18);
        _stabilize();
    }

    function _assertRedeemOneMoreRefusedBy(Arm expected, string memory regime) internal {
        uint256 max = supply0.maxRedeem(lender);
        uint256 index = pair.ledger0().supplyIndex;
        (Arm arm,) = _classifyRefusal(lender, true, max + 1, SupplyIndex._toUnderlying(max + 1, index));
        _logArms(string.concat(regime, " / redeem"), arm, _arms(true, 0));
        assertEq(
            uint256(arm), uint256(expected), string.concat("another gate binds one share past maxRedeem: ", regime)
        );
        assertGt(max, 0, string.concat("no exit is open: ", regime));

        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        supply0.redeem(max, lender, lender);
        vm.revertToState(snap);

        vm.prank(lender);
        vm.expectRevert(_refusalOf(expected));
        supply0.redeem(max + 1, lender, lender);
    }

    function _assertWithdrawOneMoreRefusedBy(Arm expected, string memory regime) internal {
        uint256 max = supply0.maxWithdraw(lender);
        uint256 index = pair.ledger0().supplyIndex;
        (Arm arm,) = _classifyRefusal(lender, true, SupplyIndex._sharesToBurnFor(max + 1, index), max + 1);
        _logArms(string.concat(regime, " / withdraw"), arm, _arms(true, 0));
        assertEq(
            uint256(arm), uint256(expected), string.concat("another gate binds one wei past maxWithdraw: ", regime)
        );
        assertGt(max, 0, string.concat("no exit is open: ", regime));

        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        supply0.withdraw(max, lender, lender);
        vm.revertToState(snap);

        vm.prank(lender);
        vm.expectRevert(_refusalOf(expected));
        supply0.withdraw(max + 1, lender, lender);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_redeem_oneSharePastMaxRedeemIsRefusedByTheCapacityGateWhenTheLoansFillTheSideCap() public {
        _capacityBound();
        _assertRedeemOneMoreRefusedBy(Arm.CAPACITY, "capacity");
        assertLt(supply0.maxRedeem(lender), supply0.balanceOf(lender), "the capacity gate caps the exit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_withdraw_oneWeiPastMaxWithdrawIsRefusedByTheCapacityGateWhenTheLoansFillTheSideCap() public {
        _capacityBound();
        _assertWithdrawOneMoreRefusedBy(Arm.CAPACITY, "capacity");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_redeem_oneSharePastMaxRedeemIsRefusedByTheFrontEnvelopeWhenItBindsBeforeTheCapacity() public {
        _envelopeBound();
        _assertRedeemOneMoreRefusedBy(Arm.ENVELOPE, "envelope");
        assertGt(_arms(true, 0).envelopePre, 0, "the envelope is open before the exit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_withdraw_oneWeiPastMaxWithdrawIsRefusedByTheFrontEnvelopeWhenItBindsBeforeTheCapacity() public {
        _envelopeBound();
        _assertWithdrawOneMoreRefusedBy(Arm.ENVELOPE, "envelope");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_redeem_oneSharePastTheWholeBalanceIsRefusedAsAnInvalidAmountWhenNothingIsBorrowed() public {
        _domainBound();
        assertEq(supply0.maxRedeem(lender), supply0.balanceOf(lender), "the whole balance is redeemable");
        _assertRedeemOneMoreRefusedBy(Arm.DOMAIN, "domain");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_withdraw_oneWeiPastTheWholeValueIsRefusedAsAnInvalidAmountWhenNothingIsBorrowed() public {
        _domainBound();
        assertEq(
            supply0.maxWithdraw(lender),
            supply0.previewRedeem(supply0.balanceOf(lender)),
            "the whole value is withdrawable"
        );
        _assertWithdrawOneMoreRefusedBy(Arm.DOMAIN, "domain");
    }
}
