// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanId, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

/// @title Invariant-lock for the per-token binary lend factor.
/// @notice Pins the load-bearing identities, asserted after each state mutation (read through the `ledger0()/ledger1()`
/// harness getter).
/// The three locked identities (both token sides):
/// - INV-1 (accounting): `balanceOf >= zfs(pricingReserve,totalBorrowed) + realizedFees + zfs(O+C, escrowSpill) +
///   fillClaimsOwed`. The escrow term is the ATTRIBUTION-AGNOSTIC form `zfs(orderBalance+collateralBalance,
///   escrowSpill)` — byte-equal to the waterfall decomposition `zfs(O,spill)+zfs(C,zfs(spill,O))` (see
///   {testFuzz_escrowAttributionInvariance}), whatever the spill attribution.
/// - INV-2 (solvency wedge): `reserveShares*supplyIndex/RAY + 64 >= pricingReserve` (64-wei mint/burn/swap rounding
///   slack, matching {UniPoolPairAvailability._assertWedgeBoth}).
/// - INV-3 (fill-base attribution invariance): the value-identity theorem that makes `fillPayoutBase`
///   attribution-agnostic — pure-math fuzz.
///
/// The runtime `spill>0` (over-utilization) corner of INV-1/INV-2 is ALSO exercised at `spill==250` verbatim by
/// {UniPoolPairAvailability} (`_assertIdentity0`/`_assertWedgeBoth`); this suite adds the broad-mutation net + the
/// attribution-invariance theorem that keeps the identity valid once the attribution model changes.
contract UniPoolPairInvariantsTest is UniPoolPairFillFixture {
    using FixedPointMathLib for uint256;

    /* ─────────────────────────── the reusable invariant net
    ─────────────────────────── */

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _assertIdentitySide(bool isToken0, string memory ctx) internal view {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 realizedFees = IUniPoolPair(address(pair)).getRealizedFeeReserve(isToken0);
        uint256 escrowSpill = uint256(l.totalBorrowed).zeroFloorSub(l.pricingReserve);
        // ATTRIBUTION-AGNOSTIC escrow reservation: the spill nets the SUM of the two custody pools, independent of
        // how it is split between them. Byte-equal to
        // `zfs(O,spill)+zfs(C,zfs(spill,O))` (see {testFuzz_escrowAttributionInvariance}).
        uint256 escrowReserved = (uint256(l.orderBalance) + uint256(l.collateralBalance)).zeroFloorSub(escrowSpill);
        uint256 reserved =
            uint256(l.pricingReserve).zeroFloorSub(l.totalBorrowed) + realizedFees + escrowReserved + l.fillClaimsOwed;
        uint256 bal = (isToken0 ? token0 : token1).balanceOf(address(pair));
        assertGe(bal, reserved, string.concat("INV-1 accounting identity violated (", ctx, ")"));
    }

    function _assertWedgeSide(bool isToken0, string memory ctx) internal view {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        assertGe(
            (uint256(l.reserveShares) * l.supplyIndex) / RAY + 64,
            l.pricingReserve,
            string.concat("INV-2 solvency wedge inverted (", ctx, ")")
        );
    }

    function _assertInvariants(string memory ctx) internal view {
        _assertIdentitySide(true, ctx);
        _assertIdentitySide(false, ctx);
        _assertWedgeSide(true, ctx);
        _assertWedgeSide(false, ctx);
    }

    function _placeToken0Order(address who, uint128 amount, int24 tick) internal returns (uint256 id) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(true, tick, amount, true, address(0));
        vm.stopPrank();
    }

    /* ─────────────────────────── runtime scenarios
    ─────────────────────────── */

    function test_inv_genesis() public view {
        _assertInvariants("genesis");
    }

    function test_inv_afterBorrow() public {
        _assertInvariants("pre-borrow");
        _openToken1Loan(borrower, 2000e18, 2);
        _assertInvariants("post-borrow");
    }

    function test_inv_afterOrderPlaceAndFill() public {
        _placeToken0Order(maker, 5000e18, _spotTick() - 2);
        _assertInvariants("post-order-place");
        _swapToken0Out(200_000e18); // push price down onto the token0 order wall -> fills it
        _assertInvariants("post-order-fill");
    }

    function test_inv_afterLiquidation() public {
        _openToken1Loan(borrower, 2000e18, 2);
        _assertInvariants("pre-liquidation");
        _crashAndLiquidate();
        _assertInvariants("post-liquidation");
    }

    function test_inv_afterRepay() public {
        (LoanId loanId,) = _openToken1Loan(borrower, 2000e18, 2);
        _swapToken0Out(50_000e18); // some price movement + interest accrual
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        _assertInvariants("post-warp");
        token1.mint(borrower, 10_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.repay(_fullRepayParams(loanId));
        vm.stopPrank();
        _assertInvariants("post-repay");
    }

    function _fullRepayParams(LoanId loanId) internal view returns (RepayParams memory) {
        return RepayParams({
            loanId: loanId,
            amount: IUniPoolPair(address(pair)).getLoan(loanId).amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }

    /* ─────────────────────────── INV-3: fill-base attribution
    invariance ─────────────────────────── */

    /// @notice For ANY conserving spill attribution, the SUM of the two escrow availabilities equals
    /// `zfs(orderBalance+collateralBalance, spill)`. This makes the escrow-payout bases
    /// ({orderEscrowPayoutBase}/{_escrowExitPayoutBase}) attribution-agnostic — their cross-net reserves the
    /// sibling class at its availability regardless of how the spill is split. Pins waterfall == aggregate ==
    /// prorata so no later change can silently diverge them. (`fillPayoutBase` no longer reserves escrow at all —
    /// fills are senior-most — so it is attribution-invariant trivially.)
    function testFuzz_escrowAttributionInvariance(uint96 orderBal, uint96 collatBal, uint96 spillRaw) public pure {
        uint256 o = orderBal;
        uint256 c = collatBal;
        uint256 spill = spillRaw;

        // aggregate (attribution-agnostic)
        uint256 agg = (o + c).zeroFloorSub(spill);

        // waterfall decomposition: orders absorb spill first, collateral takes the remainder
        uint256 waterfall = o.zeroFloorSub(spill) + c.zeroFloorSub(spill.zeroFloorSub(o));
        assertEq(waterfall, agg, "waterfall availability sum != zfs(O+C, spill)");

        // pro-rata decomposition: CEIL the order leg (anti-maker), collateral takes the exact complement
        if (o + c > 0) {
            uint256 cappedSpill = spill.min(o + c);
            uint256 spillO = o.min(cappedSpill.fullMulDivUp(o, o + c));
            uint256 spillC = c.min(cappedSpill - spillO);
            uint256 prorata = (o - spillO) + (c - spillC);
            assertEq(prorata, agg, "pro-rata availability sum != zfs(O+C, spill)");
        }
    }
}
