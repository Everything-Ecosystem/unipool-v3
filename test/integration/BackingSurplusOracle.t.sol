// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

/// @title The per-side backing meters and the leak alarm {_check}, extracted so every suite that moves money reads
/// ONE definition of "is the pair short of backing".
/// @notice READ-ONLY on production code. Every meter is assembled from PRODUCTION views + the harness ledger
/// mirror; none of them re-derives a production formula that the contract could drift away from silently. A
/// fixture binds it by answering {_oraclePair} / {_oracleToken}, so a suite carrying its own pair reuses the alarm
/// instead of restating it.
abstract contract BackingSurplusOracle is Test {
    using FixedPointMathLib for uint256;

    /// @dev The pair under measurement, supplied by the fixture.
    function _oraclePair() internal view virtual returns (UniPoolPairFillHarness pair_);

    /// @dev The side's ERC-20, supplied by the fixture.
    function _oracleToken(bool isT0) internal view virtual returns (MockERC20 token_);

    int256 internal minX0 = type(int256).max;
    int256 internal minX1 = type(int256).max;
    int256 internal minM0 = type(int256).max;
    int256 internal minM1 = type(int256).max;

    /// @notice Σ over every admission the driver performs of `offer − booked`: the sub-share remainder that
    /// ERC-4626 `deposit` semantics pull in but book to nobody. It is un-reserved backing — it lands on the ASSET
    /// side of `X` with no matching claim — so `X` is no longer pinned to zero at a seasoned index, it is pinned to
    /// THIS. Accumulated per side from the calls' own return values, never re-derived.
    uint256[2] internal admittedRemainder;
    /// @notice Running extrema of `X − admittedRemainder`. REPORTED, not asserted, and deliberately so: `X` is not
    /// a conserved quantity across a full action space — swaps, mints, burns and repays move it by ~1e18 apiece,
    /// orders of magnitude above the wei-scale deposit remainders — so pinning `X` to the remainders would be
    /// false. What the meter is for is the SIGN and the SCALE: a negative `minDX` says the surplus they left was
    /// later SPENT by an exit rather than sitting there. `S >= 0` in {_check} is the real leak alarm, and it
    /// implies `X >= 0` (`S == X` when the margin is non-negative, `S == X + margin` otherwise).
    int256[2] internal minDX = [type(int256).max, type(int256).max];
    int256[2] internal maxDX = [type(int256).min, type(int256).min];
    uint256 internal admissionsWithRemainder;
    int256[2] internal minCreditCover = [type(int256).max, type(int256).max];
    int256[2] internal minCreditCoverUnderCredit = [type(int256).max, type(int256).max];
    uint256[2] internal maxCredit;
    uint256 internal checksUnderCredit;
    uint256[2] internal maxSurplusAdvance;
    uint256 internal checksUnderAdvance;
    int256[2] internal maxPhantom = [type(int256).min, type(int256).min];
    int256[2] internal minPhantom = [type(int256).max, type(int256).max];
    int256[2] internal lastPhantom;
    bool[2] internal phantomRead;
    int256 internal largestPhantomStep;
    string internal largestPhantomStepAt;

    /// @dev `Claim._backingBalance` (UniPoolPairClaim.sol:29-31): flashOutstanding is 0 outside a flash frame.
    function _bal(bool isT0) internal view returns (uint256) {
        return _oracleToken(isT0).balanceOf(address(_oraclePair()));
    }

    /// @dev The reservation sum of `Claim._escrowExitPayoutBase` (UniPoolPairClaim.sol:68-74), production code.
    /// COMMITTED basis, deliberately: the identity below is a statement about the ledger AS STORED, checked against
    /// `_bal` and the raw `ledger*()` mirror, and `_escrowExitPayoutBase` itself reads storage. The production
    /// `getFreeReserve` / `getAvailable*Escrow` views quote the ledger their gates' preambles LEAVE instead, so
    /// assembling the identity from them would compare a projected claim against a committed balance and stop
    /// being an identity. Same production functions either way — `committed*` are the storage-reading twins.
    function _reserved(bool isT0) internal view returns (uint256) {
        IUniPoolPair p = IUniPoolPair(address(_oraclePair()));
        Ledger memory l = isT0 ? _oraclePair().ledger0() : _oraclePair().ledger1();
        (uint256 order, uint256 collateral, uint256 supply) = _oraclePair().committedEscrowAvailability(isT0);
        return _oraclePair().committedFreeReserve(isT0) + p.getRealizedFeeReserve(isT0) + order + collateral + supply
            + l.fillClaimsOwed;
    }

    /// @dev SIGNED backing surplus `S = backingBalance − reserved`; `_escrowExitPayoutBase == max(0, S)`.
    function _S(bool isT0) internal view returns (int256) {
        return int256(_bal(isT0)) - int256(_reserved(isT0));
    }

    /// @dev SIGNED backing EXCESS `X = balance + grossDebt − (reserve + Σescrow + realizedFee + fillClaims)`.
    /// X == 0 at genesis and NEVER goes negative — that is the leak alarm, and {_check} enforces it through
    /// `S >= 0` (`S == X` when the margin is non-negative, `S == X + margin` otherwise, so `S >= 0` implies
    /// `X >= 0`).
    function _X(bool isT0) internal view returns (int256) {
        Ledger memory l = isT0 ? _oraclePair().ledger0() : _oraclePair().ledger1();
        uint256 assets = _bal(isT0) + uint256(l.totalBorrowed) + l.frontedYield;
        uint256 claims = uint256(l.pricingReserve) + l.orderBalance + l.collateralBalance + l.supplyBalance
            + IUniPoolPair(address(_oraclePair())).getRealizedFeeReserve(isT0) + l.fillClaimsOwed;
        return int256(assets) - int256(claims);
    }

    /// @dev SIGNED two-bucket MARGIN `pricingReserve + lendableTotal − grossDebt` (the balance-CLAMPED lendable
    /// total that `Availability._escrowAttribution` uses at UniPoolPairAvailability.sol:682-684).
    function _margin(bool isT0) internal view returns (int256) {
        Ledger memory l = isT0 ? _oraclePair().ledger0() : _oraclePair().ledger1();
        uint256 lendable = FixedPointMathLib.min(l.lentOrderTotal, l.orderBalance)
            + FixedPointMathLib.min(l.lentCollatTotal, l.collateralBalance) + l.supplyBalance;
        return int256(uint256(l.pricingReserve) + lendable) - int256(uint256(l.totalBorrowed) + l.frontedYield);
    }

    /// @dev INV-CLASS: `lentOrderTotal <= orderBalance` and `lentCollatTotal <= collateralBalance`.
    /// Asserted NOWHERE in src/ — every consumer min-clamps/zeroFloorSubs it instead.
    function _invClass(bool isT0) internal view returns (bool ok_, int256 orderGap_, int256 collatGap_) {
        Ledger memory l = isT0 ? _oraclePair().ledger0() : _oraclePair().ledger1();
        orderGap_ = int256(uint256(l.orderBalance)) - int256(uint256(l.lentOrderTotal));
        collatGap_ = int256(uint256(l.collateralBalance)) - int256(uint256(l.lentCollatTotal));
        ok_ = orderGap_ >= 0 && collatGap_ >= 0;
    }

    /// @notice The failure message's per-side payload: every term of the identity, so a red says WHICH term moved
    /// rather than only that the sum did.
    /// @param isT0 Whether to describe the token0 side.
    /// @return detail_ The bracketed dump.
    function _sideDetail(bool isT0) internal view returns (string memory detail_) {
        Ledger memory l = isT0 ? _oraclePair().ledger0() : _oraclePair().ledger1();
        detail_ = string.concat(
            " [balance=",
            vm.toString(_bal(isT0)),
            " reserved=",
            vm.toString(_reserved(isT0)),
            " X=",
            vm.toString(_X(isT0)),
            " margin=",
            vm.toString(_margin(isT0)),
            " reserve=",
            vm.toString(uint256(l.pricingReserve)),
            " totalBorrowed=",
            vm.toString(uint256(l.totalBorrowed)),
            " fronted=",
            vm.toString(uint256(l.frontedYield)),
            " orderBalance=",
            vm.toString(uint256(l.orderBalance)),
            " collateralBalance=",
            vm.toString(uint256(l.collateralBalance)),
            " supplyBalance=",
            vm.toString(uint256(l.supplyBalance)),
            " fillClaimsOwed=",
            vm.toString(uint256(l.fillClaimsOwed)),
            "]"
        );
    }

    /// @dev Books one admission's forfeited remainder. `booked` is the callee's own return value (`amount_` for
    /// `lend`, `escrowed_` for `placeOrder`), so this tracks production rather than modelling it.
    function _bookAdmission(bool isT0, uint256 offered, uint256 booked) internal {
        uint256 rem = offered - booked;
        admittedRemainder[isT0 ? 0 : 1] += rem;
        if (rem != 0) admissionsWithRemainder++;
    }

    /// @dev `X` less the remainders the driver itself deposited: the part no admission explains.
    function _dX(bool isT0) internal view returns (int256) {
        return _X(isT0) - int256(admittedRemainder[isT0 ? 0 : 1]);
    }

    /// @notice The alarm's structural half: INV-CLASS, and the wei-exact production identity behind
    /// `Claim._escrowExitPayoutBase`. Both hold for ANY ledger state a fixture can reach, so this is the half a
    /// suite can assert even when its own fixture manufactures value the pool never earned.
    /// @param where The call-site tag carried by the failure messages.
    function _checkIdentity(string memory where) internal {
        int256 x0 = _X(true);
        int256 x1 = _X(false);
        for (uint256 i; i < 2; i++) {
            int256 d = _dX(i == 0);
            if (d < minDX[i]) minDX[i] = d;
            if (d > maxDX[i]) maxDX[i] = d;
        }
        int256 m0 = _margin(true);
        int256 m1 = _margin(false);
        if (x0 < minX0) minX0 = x0;
        if (x1 < minX1) minX1 = x1;
        if (m0 < minM0) minM0 = m0;
        if (m1 < minM1) minM1 = m1;
        (bool c0,,) = _invClass(true);
        (bool c1,,) = _invClass(false);
        assertTrue(c0, string.concat("INV-CLASS token0 @", where));
        assertTrue(c1, string.concat("INV-CLASS token1 @", where));
        // THE IDENTITY, checked wei-exactly against the production reading on both sides:
        //   Claim._escrowExitPayoutBase == max(0, X + min(0, margin))
        assertEq(_S(true), x0 + (m0 < 0 ? m0 : int256(0)), string.concat("base identity token0 @", where));
        assertEq(_S(false), x1 + (m1 < 0 ? m1 : int256(0)), string.concat("base identity token1 @", where));
    }

    /// @notice The full alarm: {_checkIdentity} plus `S >= 0`, the leak clause.
    /// @dev `S >= 0` implies `X >= 0`, so it is the statement that the pair is not short of backing. It is a
    /// statement about the LEDGER being honest, and a fixture that lifts `L` by a seam instead of by accrual makes
    /// it false by construction — every share then redeems for value no cash and no receivable stands behind. Such
    /// a suite asserts {_checkIdentity} and says so at the site; it must not quietly assert nothing.
    /// @param where The call-site tag carried by the failure messages.
    function _check(string memory where) internal {
        _checkIdentity(where);
        assertGe(_S(true), 0, string.concat("S0 < 0 @", where));
        assertGe(_S(false), 0, string.concat("S1 < 0 @", where));
        _checkCreditCover(where);
        _checkSurplusAdvance(where);
    }

    function _credit(bool isT0) internal view returns (uint256 credit_) {
        int256 front = IUniPoolPair(address(_oraclePair())).getFrontedYield(isT0);
        if (front < 0) credit_ = uint256(-front);
    }

    function _creditCover(bool isT0) internal view returns (int256 cover_) {
        cover_ = _X(isT0) - int256(_credit(isT0));
    }

    function _checkCreditCover(string memory where) internal {
        for (uint256 i; i < 2; i++) {
            bool isT0 = i == 0;
            uint256 credit = _credit(isT0);
            int256 cover = _X(isT0) - int256(credit);
            if (cover < minCreditCover[i]) minCreditCover[i] = cover;
            if (credit != 0) {
                ++checksUnderCredit;
                if (cover < minCreditCoverUnderCredit[i]) minCreditCoverUnderCredit[i] = cover;
                if (credit > maxCredit[i]) maxCredit[i] = credit;
            }
            assertGe(
                cover,
                0,
                string.concat(
                    isT0 ? "X0 under the prepaid credit " : "X1 under the prepaid credit ",
                    vm.toString(credit),
                    " @",
                    where,
                    _sideDetail(isT0)
                )
            );
        }
    }

    function _phantomGap(bool isT0) internal view returns (int256 gap_) {
        (int256 ownerless,) = IUniPoolPair(address(_oraclePair())).getRoundingSurplus(isT0);
        uint256 advance = IUniPoolPair(address(_oraclePair())).getSurplusAdvance(isT0);
        gap_ = ownerless - (_X(isT0) - int256(_credit(isT0)) + int256(advance));
    }

    function _surplusAdvanceRoom(bool isT0) internal view returns (uint256 room_) {
        Ledger memory l = isT0 ? _oraclePair().ledger0() : _oraclePair().ledger1();
        room_ = l.totalBorrowed == 0 ? 0 : _oraclePair().supplierReceivableOf(isT0).zeroFloorSub(l.frontedYield);
    }

    function _checkSurplusAdvance(string memory where) internal {
        for (uint256 i; i < 2; i++) {
            bool isT0 = i == 0;
            int256 gap = _phantomGap(isT0);
            if (gap > maxPhantom[i]) maxPhantom[i] = gap;
            if (gap < minPhantom[i]) minPhantom[i] = gap;
            if (phantomRead[i] && gap - lastPhantom[i] > largestPhantomStep) {
                largestPhantomStep = gap - lastPhantom[i];
                largestPhantomStepAt = where;
            }
            (lastPhantom[i], phantomRead[i]) = (gap, true);
            uint256 advance = IUniPoolPair(address(_oraclePair())).getSurplusAdvance(isT0);
            if (advance == 0) continue;
            ++checksUnderAdvance;
            if (advance > maxSurplusAdvance[i]) maxSurplusAdvance[i] = advance;
            assertLe(
                advance,
                _surplusAdvanceRoom(isT0),
                string.concat(
                    isT0 ? "advance0 past its receivable room @" : "advance1 past its receivable room @", where
                )
            );
        }
    }
}
