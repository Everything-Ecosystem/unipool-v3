// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";

import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

/// @title The whole-cycle value meter for LENT exits: what physically LEFT versus what the retired shares were worth.
/// @notice A measurement taken at a CONSTANT supply index and ONE LEG AT A TIME is a defective instrument: it can
/// conclude, wrongly, that a change makes the pool lose money.
///  - at `L == RAY` {UniPoolPairSupplyIndex._toShares} and `_toUnderlying` are the IDENTITY, so every rounding defect
///    is invisible;
///  - a fixture that seasons `L` but measures admission AND exit at the SAME `L` is green by construction for any
///    defect whose gap rides `L`;
///  - valuing one leg of a fill/cancel pair shows a deficit the other leg exactly offsets.
///
/// The instrument that does not have those blind spots is this one: exact-rational, whole-cycle, accumulated across
/// every window of a lifecycle whose index is grown BETWEEN entry and exit, comparing
///
/// ```
///   (everything that physically LEFT the pair) · RAY   vs   Σ (shares burned · L in force at that burn)
/// ```
///
/// in integers, with no floor of the test's own. The rule it enforces is the one every lent exit is supposed to
/// obey: THE POOL NEVER PAYS OUT MORE THAN THE SHARES IT RETIRED WERE WORTH. The signed difference
/// {_meterDelta} is `Σ shares·L − Σ raw·RAY`: negative is a defect, zero or positive is correct.
///
/// Nothing here re-derives a production formula. The share ledger and the index come from the pair's own
/// `ledger0()`/`ledger1()` window, the payouts are measured as physical ERC-20 balance deltas, and every expected
/// value in the suites built on this meter is read from a production view or a call's own return.
abstract contract UniPoolPairLentValueMeter is UniPoolPairFillFixture {
    /// @notice A one-token-side accumulator over a sequence of measured windows.
    /// @param isToken0 Which side is metered.
    /// @param balMark The pair's token balance at the open window's start.
    /// @param sharesMark `totalSupplyShares` at the open window's start.
    /// @param indexMark `supplyIndex` at the open window's start — the `L` a window's burn is valued at.
    /// @param rawOutRay Σ over closed windows of `(raw that left the pair) · RAY` (signed: negative is a net inflow).
    /// @param retiredRay Σ over closed windows of `(shares burned) · L` (signed: negative is a net mint).
    /// @param windows The number of closed windows — a coverage floor, so a test cannot silently measure nothing.
    /// @param burnWindows The number of closed windows that actually retired shares.
    struct ValueMeter {
        bool isToken0;
        uint256 balMark;
        uint256 sharesMark;
        uint256 indexMark;
        uint256 custodyMark;
        int256 rawOutRay;
        int256 retiredRay;
        uint256 windows;
        uint256 burnWindows;
    }

    /// @dev The last closed window's own figures, so a caller can assert one LEG as well as the running total
    /// (the fill/cancel pair only closes when both legs are counted — asserting either alone is the defect this
    /// meter exists to rule out).
    /// @param rawOut Raw units that physically left the pair in the window (signed: negative is an inflow).
    /// @param sharesBurned Shares retired in the window (signed: negative is a net mint).
    /// @param index The `L` in force for the window's burn.
    /// @param delta `sharesBurned · index + custodyReleased · RAY − rawOut · RAY`.
    struct Window {
        int256 rawOut;
        int256 sharesBurned;
        uint256 index;
        int256 custodyReleased;
        int256 delta;
    }

    address internal indexer = address(0x1DE7);

    /* ────────────────────────────── the meter
    ────────────────────────────── */

    /// @dev Opens a meter on one side and marks the first window. Accrues first, so the index cannot move underneath
    /// the window being opened.
    function _meterOpen(bool isToken0) internal returns (ValueMeter memory m) {
        m.isToken0 = isToken0;
        _meterMark(m);
    }

    /// @dev (Re)marks the open window WITHOUT folding anything in — the accrual/seasoning escape hatch. Everything
    /// between the previous mark and this call is deliberately NOT measured.
    function _meterMark(ValueMeter memory m) internal {
        pair.updateState();
        Ledger memory l = m.isToken0 ? pair.ledger0() : pair.ledger1();
        m.balMark = (m.isToken0 ? token0 : token1).balanceOf(address(pair));
        m.sharesMark = l.totalSupplyShares;
        m.indexMark = l.supplyIndex;
        m.custodyMark = uint256(l.collateralBalance) - l.lentCollatTotal;
    }

    /// @dev Closes the open window, folds it into the running totals, and re-marks. The window's `L` is asserted
    /// UNCHANGED across the measured call, so "the index in force at that burn" is unambiguous — callers accrue in a
    /// separate, un-metered phase via {_meterMark}.
    function _meterClose(ValueMeter memory m, string memory label) internal view returns (Window memory w) {
        Ledger memory l = m.isToken0 ? pair.ledger0() : pair.ledger1();
        assertEq(l.supplyIndex, m.indexMark, string.concat("meter: the index moved inside the window ", label));

        uint256 balNow = (m.isToken0 ? token0 : token1).balanceOf(address(pair));
        w.index = m.indexMark;
        w.rawOut = int256(m.balMark) - int256(balNow);
        w.sharesBurned = int256(m.sharesMark) - int256(l.totalSupplyShares);
        w.custodyReleased = int256(m.custodyMark) - int256(uint256(l.collateralBalance) - l.lentCollatTotal);
        w.delta = w.sharesBurned * int256(w.index) + w.custodyReleased * int256(RAY) - w.rawOut * int256(RAY);

        m.rawOutRay += w.rawOut * int256(RAY);
        m.retiredRay += w.sharesBurned * int256(w.index) + w.custodyReleased * int256(RAY);
        m.windows += 1;
        if (w.sharesBurned > 0) m.burnWindows += 1;

        console2.log(string.concat("window [", label, "] raw out of the pair"), w.rawOut);
        console2.log(string.concat("window [", label, "] shares retired     "), w.sharesBurned);
        console2.log(string.concat("window [", label, "] L at the burn      "), w.index);
        console2.log(string.concat("window [", label, "] delta (RAY-scaled) "), w.delta);

        m.balMark = balNow;
        m.sharesMark = l.totalSupplyShares;
        m.custodyMark = uint256(l.collateralBalance) - l.lentCollatTotal;
    }

    /// @dev The running signed difference: `Σ shares·L − Σ raw·RAY`. Negative means the pool paid out more than
    /// the
    /// shares it retired were worth.
    function _meterDelta(ValueMeter memory m) internal pure returns (int256 delta_) {
        delta_ = m.retiredRay - m.rawOutRay;
    }

    /// @dev The whole-cycle verdict plus the coverage floor: the meter must have closed at least `minWindows`
    /// windows and retired shares in at least one of them, so a fixture that never reached the state under test
    /// fails loudly instead of passing vacuously.
    function _assertMeterSound(ValueMeter memory m, uint256 minWindows, string memory label) internal pure {
        _assertMeterSound(m, minWindows, 1, label);
    }

    /// @dev {_assertMeterSound} with an explicit burn floor: an INVOLUNTARY exit (a liquidation seizure) retires no
    /// share at all - it re-homes them - so its floor is zero and the burn count is not the coverage it needs.
    function _assertMeterSound(ValueMeter memory m, uint256 minWindows, uint256 minBurnWindows, string memory label)
        internal
        pure
    {
        assertGe(m.windows, minWindows, string.concat("meter: too few measured windows on ", label));
        assertGe(m.burnWindows, minBurnWindows, string.concat("meter: too few share-retiring windows on ", label));
        console2.log(string.concat("TOTAL delta (RAY-scaled) on ", label), _meterDelta(m));
        assertGe(
            _meterDelta(m),
            0,
            string.concat("METER NEGATIVE: the pool paid out more than the retired shares were worth on ", label)
        );
    }

    /* ─────────────────────── REAL accrual on the token0 side
    ─────────────────────── */

    /// @dev Grows token0's supply index by REAL accrual and REALIZED cash: crank the token0 borrow rate, borrow
    /// token0 against token1 collateral, warp, then repay in full so the interest arrives as physical backing
    /// (an index grown without cash cannot fund the exits under test — it blocks them). Asserts the index actually
    /// moved: an accrual helper that silently does nothing is exactly how a whole-cycle test goes vacuous.
    /// @param borrowAmount The token0 principal to put to work.
    /// @param warpSecs The accrual window.
    /// @param baseRateBps The token0 borrow base rate for the window.
    /// @return before_ The token0 supply index before the accrual.
    /// @return after_ The token0 supply index after the accrual (strictly greater).
    function _growToken0Index(uint128 borrowAmount, uint256 warpSecs, uint32 baseRateBps)
        internal
        returns (uint256 before_, uint256 after_)
    {
        pair.updateState();
        before_ = pair.ledger0().supplyIndex;

        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: baseRateBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );

        LoanId id = _borrowToken0(indexer, borrowAmount);
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        pair.updateState();
        _repayToken0Full(id, indexer);
        pair.updateState();

        after_ = pair.ledger0().supplyIndex;
        assertGt(after_, before_, "accrual helper: the token0 supply index did not move");
    }

    /// @dev Opens a token0 loan against token1 collateral, sized to sit well inside the borrow limit.
    function _borrowToken0(address who, uint128 amount) internal returns (LoanId id_) {
        pair.updateState();
        int24 liqTick;
        {
            (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
            uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
            uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
            liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true)
                + IUniPoolPair(address(pair)).getTickBuffer() + 3;
        }
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: who,
            to: who,
            callbackData: ""
        });
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        (id_,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev Repays a token0 loan in full, funding the borrower for the accrued interest.
    function _repayToken0Full(LoanId id, address who) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(who, owed + 1e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    /// @dev The token0 LP claim ledger, in raw units: what `reserveShares` redeems for plus the banked sub-share
    /// remainder, read off production's own conversion. {UniPoolPairState._creditReserveInflow} moves this by exactly
    /// the credited raw, which is what makes it the right oracle for "the seizure lost nothing".
    function _lpClaim0() internal view returns (uint256 claim_) {
        Ledger memory l = pair.ledger0();
        claim_ = SupplyIndex._toUnderlying(l.reserveShares, l.supplyIndex) + l.reserveDust;
    }
}
