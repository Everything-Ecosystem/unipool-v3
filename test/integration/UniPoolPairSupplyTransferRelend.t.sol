// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { FrontReason } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolPairSupplyTransferRelendTest is UniPoolPairSupplyExitDriver {
    using FixedPointMathLib for uint256;

    address internal recipient = address(0x7EC1);

    UniPoolSupplyToken internal supply0;

    function setUp() public override {
        super.setUp();
        (address s0,) = _v().getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
        _lend0(lender, 400_000e18);
        _ladderBorrowT0(borrower, 5000);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();
    }

    function test_transferSupply_relendsThePaidGrowthAsTheRecipientsPrincipal() public {
        _repayLadderT0(borrower);
        (uint128 rawBefore, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 2;
        uint256 principal = uint256(moved).fullMulDivUp(rawBefore, held);
        uint256 growth = _growthOf(lender, moved);
        uint256 credit = _credit();
        int128 front = _v().getFrontedYield(true);
        uint256 supplyBalance = pair.ledger0().supplyBalance;
        assertGt(growth, 0, "setup: the slice carries growth");
        assertGe(credit, growth, "setup: the paid-in interest covers it");

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.SupplyTransferred(lender, recipient, true, uint128(principal), moved);
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.YieldFronted(
            true, FrontReason.UNLEND_SUPPLY, uint128(growth), front + int128(int256(growth))
        );
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.Supplied(recipient, true, uint128(growth), 0);
        vm.prank(lender);
        supply0.transfer(recipient, moved);

        (uint128 rawLeft, uint128 sharesLeft,) = _v().getSupplyPosition(lender, true);
        (uint128 rawMoved, uint128 sharesMoved,) = _v().getSupplyPosition(recipient, true);
        assertEq(rawLeft, rawBefore - principal, "the sender loses the principal its exit would take");
        assertEq(sharesLeft, held - moved, "the sender keeps the rest of its shares");
        assertEq(sharesMoved, moved, "the recipient holds the moved shares");
        assertEq(rawMoved, principal + growth, "the recipient holds the principal and the re-lent growth");
        assertEq(
            rawMoved, uint256(moved).fullMulDiv(pair.ledger0().supplyIndex, RAY), "the slice's principal is its value"
        );
        assertEq(pair.ledger0().supplyBalance, supplyBalance + growth, "the side's principal grows by the growth");
        assertEq(_credit(), credit - growth, "the growth spends the paid-in interest credit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_transferSupply_leavesTheLedgerTheExitThenTheRelendWouldLeave(uint256 seed) public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = uint128(bound(seed, 1e12, held));

        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        (uint256 paid,) = pair.unlendShares(true, moved, recipient);
        vm.startPrank(recipient);
        token0.approve(address(pair), paid);
        pair.lendAssets(true, uint128(paid), address(0));
        vm.stopPrank();
        int128 twoStepFront = _v().getFrontedYield(true);
        uint256 twoStepBalance = pair.ledger0().supplyBalance;
        (uint128 twoStepRaw, uint128 twoStepShares,) = _v().getSupplyPosition(recipient, true);
        (uint128 twoStepSenderRaw,,) = _v().getSupplyPosition(lender, true);
        vm.revertToState(snap);

        vm.prank(lender);
        supply0.transfer(recipient, moved);
        (uint128 raw, uint128 shares,) = _v().getSupplyPosition(recipient, true);
        (uint128 senderRaw,,) = _v().getSupplyPosition(lender, true);
        assertEq(_v().getFrontedYield(true), twoStepFront, "the growth books as the exit books it");
        assertEq(senderRaw, twoStepSenderRaw, "the sender loses what its exit takes");
        assertGe(raw, twoStepRaw, "the recipient's principal is at least what its re-lend books");
        assertApproxEqAbs(raw, twoStepRaw, 2, "the recipient's principal is what its re-lend books");
        assertGe(shares, twoStepShares, "the recipient's shares are at least what its re-lend mints");
        assertApproxEqAbs(shares, twoStepShares, 1, "the recipient's shares are what its re-lend mints");
        assertApproxEqAbs(pair.ledger0().supplyBalance, twoStepBalance, 2, "the side's principal is the same");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transferSupply_theRecipientUnlendsWhatItReceivedBookingNoGrowth() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 2;
        vm.prank(lender);
        supply0.transfer(recipient, moved);
        int128 front = _v().getFrontedYield(true);
        uint256 balanceBefore = token0.balanceOf(recipient);

        vm.prank(recipient);
        (uint256 paid, uint128 principal) = pair.unlendShares(true, moved, address(0));
        (uint128 rawLeft, uint128 sharesLeft,) = _v().getSupplyPosition(recipient, true);
        assertEq(paid, principal, "the exit pays the principal the shares carry");
        assertEq(_v().getFrontedYield(true), front, "the exit books no growth");
        assertEq(token0.balanceOf(recipient) - balanceBefore, paid, "the recipient is paid");
        assertEq(rawLeft, 0, "the recipient keeps no principal");
        assertEq(sharesLeft, 0, "the recipient keeps no shares");
    }

    function testFuzz_transferSupply_neverLowersTheRecipientsPrincipalPerShare(uint256 seed) public {
        _lend0(recipient, 100_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        _repayLadderT0(borrower);
        (uint128 raw0, uint128 shares0,) = _v().getSupplyPosition(recipient, true);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = uint128(bound(seed, 1e12, held));

        vm.prank(lender);
        supply0.transfer(recipient, moved);
        (uint128 raw1, uint128 shares1,) = _v().getSupplyPosition(recipient, true);
        assertGe(uint256(raw1) * shares0, uint256(raw0) * shares1, "the recipient's principal per share never falls");
    }

    function test_transferSupply_revertsWhenTheLendBudgetCannotTakeTheGrowth() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        assertGe(_credit(), _growthOf(lender, held / 2), "setup: the paid-in interest covers the growth");
        vm.prank(address(factory));
        pair.setLendFactor(true, 0);

        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        supply0.transfer(recipient, held / 2);
    }

    function test_transferSupply_anUngrownSliceMovesWithoutPaidInterest() public {
        _lend0(lender2, 1000e18);
        (uint128 raw, uint128 shares,) = _v().getSupplyPosition(lender2, true);
        assertEq(_credit(), 0, "setup: no interest is paid in");
        uint256 supplyBalance = pair.ledger0().supplyBalance;

        vm.prank(lender2);
        supply0.transfer(recipient, shares);
        (uint128 rawMoved, uint128 sharesMoved,) = _v().getSupplyPosition(recipient, true);
        assertEq(rawMoved, raw, "the principal moves as is");
        assertEq(sharesMoved, shares, "the shares move");
        assertEq(pair.ledger0().supplyBalance, supplyBalance, "the side's principal is unchanged");
    }

    function test_transferSupply_revertsAtDebtEqualToTheCapAsTheSendersExitDoes() public {
        _ladderBorrowT0(borrower, 10_000);
        pair.updateState();
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        (bool exited, bytes memory refusal) =
            address(pair).call(abi.encodeCall(IUniPoolPairCore.unlendShares, (true, held / 2, lender)));
        vm.revertToState(snap);
        assertFalse(exited, "setup: the side's capacity refuses the sender's exit");

        vm.prank(lender);
        vm.expectRevert(refusal);
        supply0.transfer(recipient, held / 2);
    }

    function test_transferSupply_revertsWhileEitherDoorItNetsIsPaused() public {
        uint64[3] memory masks = [Constants.PAUSE_UNLEND_SHARES, Constants.PAUSE_LEND_SHARES, Constants.PAUSE_ALL];
        for (uint256 i; i < masks.length; ++i) {
            uint256 snap = vm.snapshotState();
            vm.prank(address(factory));
            pair.setPaused(masks[i], true);
            vm.prank(lender);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IUniPoolPairCore.UniPoolPairPaused.selector,
                    Constants.PAUSE_UNLEND_SHARES | Constants.PAUSE_LEND_SHARES
                )
            );
            supply0.transfer(recipient, 1);
            vm.revertToState(snap);
        }
    }

    function test_transferSupply_runsWhileEveryOtherDoorIsPaused() public {
        _repayLadderT0(borrower);
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        vm.prank(address(factory));
        pair.setPaused(
            Constants.PAUSE_ALL & ~Constants.PAUSE_LIQUIDATION_GROUP & ~Constants.PAUSE_UNLEND_SHARES
                & ~Constants.PAUSE_LEND_SHARES,
            true
        );

        vm.prank(lender);
        supply0.transfer(recipient, held / 2);
        (, uint128 sharesMoved,) = _v().getSupplyPosition(recipient, true);
        assertEq(sharesMoved, held / 2, "the shares move");
    }

    function test_transferSupply_toItselfIsItsOwnExitThenDeposit() public {
        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint128 moved = held / 2;
        assertGt(_growthOf(lender, moved), _credit(), "setup: the growth tops the paid-in interest");

        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        pair.unlendShares(true, moved, address(0));
        token0.mint(lender, 1);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        pair.lendShares(true, moved, address(0));
        vm.stopPrank();
        (uint128 twoStepRaw, uint128 twoStepShares,) = _v().getSupplyPosition(lender, true);
        int128 twoStepFront = _v().getFrontedYield(true);
        uint256 twoStepBalance = pair.ledger0().supplyBalance;
        vm.revertToState(snap);

        vm.prank(lender);
        supply0.transfer(lender, moved);
        (uint128 raw, uint128 shares,) = _v().getSupplyPosition(lender, true);
        assertEq(shares, twoStepShares, "the shares are what the exit then the deposit leave");
        assertApproxEqAbs(raw, twoStepRaw, 1, "the principal is what the exit then the deposit leave");
        assertEq(_v().getFrontedYield(true), twoStepFront, "the growth books as the exit books it");
        assertApproxEqAbs(pair.ledger0().supplyBalance, twoStepBalance, 1, "the side's principal is the same");
    }

    function _credit() internal view returns (uint256 credit_) {
        int256 front = _v().getFrontedYield(true);
        if (front < 0) credit_ = uint256(-front);
    }

    function _growthOf(address who, uint128 shares) internal view returns (uint256 growth_) {
        (uint128 raw, uint128 held,) = _v().getSupplyPosition(who, true);
        uint256 principal = shares == held ? raw : uint256(shares).fullMulDivUp(raw, held);
        growth_ = uint256(shares).fullMulDiv(pair.ledger0().supplyIndex, RAY).zeroFloorSub(principal);
    }
}
