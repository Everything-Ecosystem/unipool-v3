// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairSupply as Supply } from "../../src/libraries/UniPoolPairSupply.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

/// @title WHICH ARM OF `Claim.frontableCeiling` ACTUALLY REFUSED — the instrument, shared by every suite that
/// sizes a supply exit.
/// @notice `frontableCeiling` is `min(envelope, supplierReceivable, physicalCollective)`, and a sizer proven exact
/// in one of those regimes is proven in one third of its domain. Two DIFFERENT questions get confused here, and
/// this instrument answers the second one:
///
///  - which arm sets the ceiling's VALUE — often the receivable, on states with a small live loan;
///  - which arm REFUSES the candidate one unit past the quote — the only reading that says a sizer was tested.
///
/// Both are reachable and they are NOT the same arm: the envelope refuses on the squeezed states in
/// {UniPoolPairExitSizerTest}, and the receivable refuses on the recorded replay in
/// {UniPoolPairCampaignInvariantHarness}, where it is zero while the envelope is still 1.3e24 wide.
///
/// Nothing here re-derives a production formula. The ceiling is read from the pair (`frontableCeilingOf`); the
/// envelope is `Availability._sideCap` (production, through the harness's COMMITTED seam — the production
/// `getSideCap` view projects the borrow preamble, and `frontableCeiling` does not) against the ledger's own
/// gross debt; the receivable calls
/// {UniPoolPairSupplyIndex._supplierUnpaidInterest}, the pure function `frontableCeiling` itself calls; the
/// post-debit envelope and the capacity precondition call {UniPoolPairAvailability._calcSideCap}, the one
/// {UniPoolPairGetters._unlendAdmits} calls; the front is `payout − escrowExitPayoutBase` off the oracle's own
/// production reads.
///
/// The physical-collective arm is deliberately never modelled — it does not need to be. It is
/// `backingBalance − reservedFloors`, which the per-side backing identity rewrites as `X + margin`
/// ({BackingSurplusOracle}), so
///
/// ```
///   physicalCollective − envelope = X + (BPS − borrowLimitBps)·reserve/BPS + (BPS −
/// lendBorrowBps)·lentTotal/BPS
///      − [ (lentOrderTotal − orderBalance)⁺ + (lentCollatTotal − collateralBalance)⁺ ]
/// ```
///
/// and `UniPoolFactory` REQUIRES `borrowLimitBps < BPS`. The trailing bracket is the ONLY negative term and is the
/// INV-CLASS gap: the credit side reads the BALANCE-CLAMPED lent total ({UniPoolPairAvailability} `lendableTotal`)
/// while the haircut reads the RAW `lentTotal` ({UniPoolPairAvailability._calcSideCap}), so writing `lentTotal` on
/// both sides states the INV-CLASS-holding case, not the identity. It is fuzzed as
/// {UniPoolPairLenderProtectionInvariant} `invariant_lentSubTotalsWithinClassBalances`. With the bracket void,
/// `X >= 0` (the oracle's leak clause) and a nonzero pricing reserve, the difference is STRICTLY positive.
/// {_assertPhysicalArmIsNotBinding} carries the claim as an
/// equality on production reads — `ceiling == min(envelope, receivable)` — so it goes red the instant
/// `_physicalCollective` produces a value that would bind.
abstract contract FrontingCeilingArms is BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    /// @notice Which gate REFUSED the candidate one unit past the quote.
    enum Arm {
        CAPACITY,
        ENVELOPE,
        RECEIVABLE,
        PHYSICAL,
        DOMAIN,
        NONE
    }

    /// @notice The fronting ceiling decomposed at one instant, every term read from production.
    /// @param ceiling `Claim.frontableCeiling` as the pair reports it.
    /// @param envelopePre The two-bucket envelope before any exit debit.
    /// @param receivable The supplier-net unpaid interest, less the outstanding front.
    /// @param envelopePost The two-bucket envelope after debiting `principalOut` of supply principal.
    /// @param physicalAlgebraic `X + margin` — the third arm's value by the backing identity.
    struct Arms {
        uint256 ceiling;
        uint256 envelopePre;
        uint256 receivable;
        uint256 envelopePost;
        int256 physicalAlgebraic;
    }

    uint256 internal armCapacityRefusals;
    uint256 internal armEnvelopeRefusals;
    uint256 internal armReceivableRefusals;
    uint256 internal armPhysicalRefusals;
    uint256 internal armDomainRefusals;

    /// @dev The pair under measurement, as its full view interface.
    function _armsView() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(_oraclePair()));
    }

    /// @dev The side's ledger window.
    function _armsLedger(bool isT0) internal view returns (Ledger memory l_) {
        l_ = isT0 ? _oraclePair().ledger0() : _oraclePair().ledger1();
    }

    /// @dev The ceiling's arms at `principalOut` of supply debit, plus the physical arm's algebraic value.
    function _arms(bool isT0, uint256 principalOut) internal view returns (Arms memory a) {
        Ledger memory l = _armsLedger(isT0);
        uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
        a.ceiling = _oraclePair().frontableCeilingOf(isT0);
        a.envelopePre = _oraclePair().committedSideCap(isT0).zeroFloorSub(gross);
        a.receivable = SupplyIndex._supplierUnpaidInterest(
                l.scaledBorrow, l.interestMultiplier, l.totalBorrowed, l.unrealizedInterestCut, l.interestCutFraction
            ).zeroFloorSub(l.frontedYield);
        a.envelopePost = _capAfter(isT0, principalOut).zeroFloorSub(gross);
        a.physicalAlgebraic = _X(isT0) + _margin(isT0);
    }

    /// @dev The side's gross debt.
    function _gross(bool isT0) internal view returns (uint256 gross_) {
        Ledger memory l = _armsLedger(isT0);
        gross_ = uint256(l.totalBorrowed) + l.frontedYield;
    }

    /// @dev The two-bucket cap after debiting `principalOut` of supply principal, through production's own math.
    function _capAfter(bool isT0, uint256 principalOut) internal view returns (uint256 cap_) {
        Ledger memory l = _armsLedger(isT0);
        cap_ = Availability._calcSideCap(
            l.pricingReserve,
            _armsView().getBorrowLimitBps(),
            _armsView().getLendBorrowBps(),
            _armsView().getLendFactor(isT0),
            l.lentOrderTotal,
            l.lentCollatTotal,
            uint256(l.supplyBalance).zeroFloorSub(principalOut),
            false
        );
    }

    /// @dev The advance one exit would have to book: `payout − escrowExitPayoutBase` read POST-debit.
    function _frontNeeded(bool isT0, uint256 principalOut, uint256 payout) internal view returns (uint256 need_) {
        need_ = payout.zeroFloorSub(_bal(isT0).zeroFloorSub(_reserved(isT0).zeroFloorSub(principalOut)));
    }

    /// @dev The principal an exit of `sharesOut` releases, through production's own ceil.
    function _principalFor(address who, bool isT0, uint256 sharesOut) internal view returns (uint128 principal_) {
        (uint128 raw, uint128 held,) = _armsView().getSupplyPosition(who, isT0);
        principal_ = held == 0 ? 0 : Supply._principalFollowing(raw, held, uint128(sharesOut));
    }

    /// @dev THE PHYSICAL-COLLECTIVE CLAIM, as an assertion on production reads: the arm never binds, so the pair's
    /// own ceiling is the min of the OTHER TWO.
    function _assertPhysicalArmIsNotBinding(bool isT0, string memory where) internal {
        Arms memory a = _arms(isT0, 0);
        assertEq(
            a.ceiling,
            FixedPointMathLib.min(a.envelopePre, a.receivable),
            string.concat("the physical-collective arm bound the ceiling @", where)
        );
        assertGe(
            a.physicalAlgebraic,
            int256(a.envelopePre),
            string.concat("physicalCollective fell below the envelope @", where)
        );
    }

    /// @dev What REFUSED the candidate one unit past the quote, in the order the exit evaluates them. PURE of the
    /// tally on purpose: a caller that classifies inside a state snapshot must bump the counters with
    /// {_bumpRefusal} AFTER its rollback, or the tally rolls back with the snapshot and reads zero.
    function _classifyRefusal(address who, bool isT0, uint256 sharesOut, uint256 payout)
        internal
        view
        returns (Arm arm_, Arms memory a)
    {
        (, uint128 posShares,) = _armsView().getSupplyPosition(who, isT0);
        if (posShares == 0 || sharesOut > posShares) {
            return (Arm.DOMAIN, _arms(isT0, 0));
        }
        uint256 principalOut = _principalFor(who, isT0, sharesOut);
        a = _arms(isT0, principalOut);
        uint256 needed = _frontNeeded(isT0, principalOut, payout);
        if (_capAfter(isT0, principalOut) < _gross(isT0)) {
            return (Arm.CAPACITY, a);
        }
        if (needed > a.envelopePost) {
            return (Arm.ENVELOPE, a);
        }
        if (needed > a.receivable) {
            return (Arm.RECEIVABLE, a);
        }
        if (needed > a.ceiling) {
            return (Arm.PHYSICAL, a);
        }
        arm_ = Arm.NONE;
    }

    /// @dev Records one classified refusal in the tally.
    function _bumpRefusal(Arm arm) internal {
        if (arm == Arm.CAPACITY) armCapacityRefusals++;
        else if (arm == Arm.ENVELOPE) armEnvelopeRefusals++;
        else if (arm == Arm.RECEIVABLE) armReceivableRefusals++;
        else if (arm == Arm.PHYSICAL) armPhysicalRefusals++;
        else if (arm == Arm.DOMAIN) armDomainRefusals++;
    }

    /// @dev The refusing gate's label.
    function _armName(Arm arm) internal pure returns (string memory name_) {
        if (arm == Arm.CAPACITY) return "capacity";
        if (arm == Arm.ENVELOPE) return "envelope";
        if (arm == Arm.RECEIVABLE) return "receivable";
        if (arm == Arm.PHYSICAL) return "physicalCollective";
        if (arm == Arm.DOMAIN) return "share domain";
        return "nothing (the whole position fits)";
    }

    /// @dev One regime row of the coverage table.
    function _logArms(string memory where, Arm arm, Arms memory a) internal pure {
        console2.log(string.concat("REGIME [", where, "] refused by: ", _armName(arm)));
        console2.log("  envelopePre / envelopePost   ", a.envelopePre, a.envelopePost);
        console2.log("  receivable                   ", a.receivable);
        console2.log("  ceiling (production)         ", a.ceiling);
        console2.log("  physicalCollective (X+margin)", a.physicalAlgebraic);
    }

    /// @dev The running refusal tally, printed as the coverage table's footer.
    function _logRefusalTally(string memory where) internal view {
        console2.log(string.concat("REFUSAL TALLY [", where, "]"));
        console2.log("  capacity / envelope  ", armCapacityRefusals, armEnvelopeRefusals);
        console2.log("  receivable / physical", armReceivableRefusals, armPhysicalRefusals);
        console2.log("  share domain         ", armDomainRefusals);
    }
}
