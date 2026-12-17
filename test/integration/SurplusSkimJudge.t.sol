// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";

abstract contract SurplusSkimJudge is BackingSurplusOracle {
    using FixedPointMathLib for uint256;

    address internal constant SKIM_TO = address(0x5C1A);

    struct SkimRead {
        bool ran;
        bool parked;
        int256 ownerless;
        uint256 skimmable;
        int256 x;
        int256 base;
        uint256 credit;
        uint256 maxAmount;
        uint256 skimmed;
    }

    struct SkimCensus {
        uint256 skims;
        uint256 nonZero;
        uint256 parkedRefusals;
        uint256 underCredit;
        uint256 heldBackByTheCredit;
        uint256 largestHoldBack;
        uint256 takenToTheCredit;
        int256 deepestCoverAfter;
        uint256 largestSkim;
    }

    function _skimVia(bool isT0, uint256 maxAmount) internal virtual returns (uint256 skimmed_);

    function _freshSkimCensus() internal pure returns (SkimCensus memory c_) {
        c_.deepestCoverAfter = type(int256).max;
    }

    function _unowned(SkimRead memory r) internal pure returns (uint256 unowned_) {
        if (r.ownerless <= 0) return 0;
        uint256 cash = (r.base > 0 ? uint256(r.base) : 0).zeroFloorSub(r.credit);
        unowned_ = FixedPointMathLib.min(uint256(r.ownerless), cash);
    }

    function _judgedSkim(bool isT0, uint256 maxAmount, SkimCensus memory c) internal returns (SkimRead memory r_) {
        IUniPoolPair v = IUniPoolPair(address(_oraclePair()));
        v.stabilize();
        v.updateState();
        r_.maxAmount = maxAmount;
        (r_.ownerless, r_.skimmable) = v.getRoundingSurplus(isT0);
        r_.x = _X(isT0);
        r_.base = _S(isT0);
        r_.credit = _credit(isT0);
        uint256 received = _oracleToken(isT0).balanceOf(SKIM_TO);
        try this.skimFromTheJudge(isT0, maxAmount) returns (uint256 skimmed) {
            r_.skimmed = skimmed;
            r_.ran = true;
        } catch (bytes memory err) {
            assertEq(bytes4(err), IUniPoolPairCore.UniPoolPairLiquidationParked.selector, "the skim refused off a park");
            r_.parked = true;
            ++c.parkedRefusals;
            return r_;
        }
        assertEq(_oracleToken(isT0).balanceOf(SKIM_TO) - received, r_.skimmed, "the recipient got other than the skim");
        _judgeSkim(r_, c);
        (int256 ownerlessAfter,) = v.getRoundingSurplus(isT0);
        assertEq(ownerlessAfter, r_.ownerless - int256(r_.skimmed), "the ownerless surplus fell by other than the skim");
        int256 coverAfter = _creditCover(isT0);
        if (coverAfter < c.deepestCoverAfter) c.deepestCoverAfter = coverAfter;
        _check("after a skim");
    }

    function skimFromTheJudge(bool isT0, uint256 maxAmount) external returns (uint256 skimmed_) {
        require(msg.sender == address(this));
        skimmed_ = _skimVia(isT0, maxAmount);
    }

    function _judgeSkim(SkimRead memory r, SkimCensus memory c) internal pure {
        uint256 unowned = _unowned(r);
        assertEq(r.skimmable, unowned, "the view quotes other than min(ownerless, base - credit)");
        assertEq(r.skimmed, FixedPointMathLib.min(unowned, r.maxAmount), "the skim took other than what nobody is owed");
        int256 cover = r.x - int256(r.credit);
        assertLe(int256(r.skimmed), cover > 0 ? cover : int256(0), "the skim took more than X - credit");
        assertLe(int256(r.skimmed), r.ownerless > 0 ? r.ownerless : int256(0), "the skim took more than the ownerless");
        ++c.skims;
        if (r.skimmed != 0) ++c.nonZero;
        if (r.skimmed > c.largestSkim) c.largestSkim = r.skimmed;
        if (r.credit != 0) ++c.underCredit;
        if (r.ownerless > 0 && uint256(r.ownerless) > unowned) {
            ++c.heldBackByTheCredit;
            uint256 holdBack = uint256(r.ownerless) - unowned;
            if (holdBack > c.largestHoldBack) c.largestHoldBack = holdBack;
            if (r.skimmed == unowned && cover >= 0 && r.skimmed == uint256(cover)) ++c.takenToTheCredit;
        }
    }

    function _logSkimCensus(SkimCensus memory c) internal {
        emit log_named_uint("skims", c.skims);
        emit log_named_uint("  that took something", c.nonZero);
        emit log_named_uint("  refused on a parked side", c.parkedRefusals);
        emit log_named_uint("  under a prepaid credit", c.underCredit);
        emit log_named_uint("  the credit held back from the ownerless surplus", c.heldBackByTheCredit);
        emit log_named_uint("  largest hold-back (wei)", c.largestHoldBack);
        emit log_named_uint("  that took exactly X - credit", c.takenToTheCredit);
        emit log_named_uint("  largest skim (wei)", c.largestSkim);
        emit log_named_int("deepest X - credit after a skim", c.deepestCoverAfter);
    }
}
