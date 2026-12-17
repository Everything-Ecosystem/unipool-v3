// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { ExecBucket } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

/// @title The ONE post-fill min-residual guarantee, extracted so both exec legs read a single statement.
/// @notice READ-ONLY on production code. The resting read is assembled from PRODUCTION views + the production
/// libraries the sweep itself calls ({UniPoolPairExecMath._bucketResting},
/// {UniPoolPairSupplyIndex._toUnderlying}); nothing here re-derives a formula the contract could drift away from.
/// A fixture binds it by answering {_clampPair}.
///
/// The guarantee ({UniPoolPairSweep._computeWallFill}'s clamp, amount domain):
///
///     resting == 0   OR   resting + oneUnitPrice · (1 + rescaled) + 1 >= minTokenAmount
///
/// (`+ minTokenAmount/MIN_ENTRY_FACTOR` too, an admin-only term that is zero for every floor below `1e18` raw
/// units and so for every configuration the factory can reach today.)
///
/// `oneUnitPrice` is the value of ONE unit of the leg's accumulator. The LENT leg rests SUPPLY SHARES, so its
/// unit is worth `L/RAY` and the slack GROWS with the index; the NON-LENT leg rests RAW principal, whose unit is
/// worth `RAY/RAY == 1` — the `L == RAY` case of the same statement, not a second rule. The slack is not the
/// clamp being sloppy: the clamp targets `orderResting − minKeep` EXACTLY, and the loss happens after it, in the
/// (norm, factor) round trip — {UniPoolPairExecMath._applyFill} floors the new factor, `_bucketResting` floors
/// the reconstruction, and on the lent leg `_toUnderlying` floors once more. A fill that rescales the bucket
/// ({UniPoolPairClaim.rescaleBucket}) floors its norm by `SCALE_STEP` on top, at most one more unit of the leg.
abstract contract MinResidualClampOracle is Test {
    /// @dev The leg's scale before the fill under measurement ({_clampMark}); the slack keys off whether IT rescaled.
    mapping(bytes32 => uint256) internal clampScaleBefore;

    /// @dev The pair under measurement, supplied by the fixture.
    function _clampPair() internal view virtual returns (UniPoolPairFillHarness pair_);

    /// @dev The sub-bucket the sweep would read next on this leg (current version, per-leg version counter).
    function _clampBucket(int24 tick, bool isToken0, bool isLent) internal view returns (ExecBucket memory bucket_) {
        IUniPoolPair p = IUniPoolPair(address(_clampPair()));
        bucket_ = isLent ? p.getExecBucket(tick, isToken0) : p.getExecBucketDead(tick, isToken0);
    }

    /// @dev The side's live supply index `L` (RAY).
    function _clampIndex(bool isToken0) internal view returns (uint256 index_) {
        index_ = isToken0 ? _clampPair().ledger0().supplyIndex : _clampPair().ledger1().supplyIndex;
    }

    /// @dev The leg's accumulator index: `L` while the bucket rests supply shares, RAY once it rests raw principal.
    function _clampLegIndex(ExecBucket memory bucket, bool isToken0) internal view returns (uint256 index_) {
        index_ = bucket.orderNormShares != 0 ? _clampIndex(isToken0) : RAY;
    }

    /// @dev The clamp's own resting basis (`_fillSubBucket`'s `o.combined`) at the leg's current factor.
    function _clampResting(int24 tick, bool isToken0, bool isLent) internal view returns (uint256 resting_) {
        ExecBucket memory b = _clampBucket(tick, isToken0, isLent);
        resting_ = SupplyIndex._toUnderlying(
            ExecMath._bucketResting(b.orderNormShares, b.remainingFactor), _clampIndex(isToken0)
        ) + ExecMath._bucketResting(b.orderFixedNorm, b.remainingFactor);
    }

    /// @dev Records the leg's scale before a fill, so {_clampSlack} can tell whether that fill rescaled it.
    function _clampMark(int24 tick, bool isToken0, bool isLent) internal {
        clampScaleBefore[keccak256(abi.encode(tick, isToken0, isLent))] = _clampBucket(tick, isToken0, isLent).scale;
    }

    /// @dev The guarantee's slack: one unit of the leg's accumulator (two when the fill under measurement rescaled
    /// the bucket — the clamp targets the residual on the already-rescaled norms, so only THIS fill's rescale floors
    /// after it), the reconstruction's last wei, and the factor floor's `1e-18`-of-`minKeep` term — identically ZERO
    /// at every floor below `MIN_ENTRY_FACTOR` raw units, so at the default `1e15` the slack IS `oneUnitPrice + 1`
    /// on a fill that does not rescale. An unmarked leg counts any rescale it ever took.
    function _clampSlack(int24 tick, bool isToken0, bool isLent) internal view returns (uint256 slack_) {
        ExecBucket memory b = _clampBucket(tick, isToken0, isLent);
        uint256 unit = SupplyIndex._toUnderlying(1, _clampLegIndex(b, isToken0));
        bool rescaled = b.scale != clampScaleBefore[keccak256(abi.encode(tick, isToken0, isLent))];
        slack_ = unit * (rescaled ? 2 : 1) + 1 + _clampMinTokenAmount(isToken0) / ExecMath.MIN_ENTRY_FACTOR;
    }

    /// @dev How far the leg's resting falls under the placement minimum (0 when it does not).
    function _clampDeficit(int24 tick, bool isToken0, bool isLent) internal view returns (uint256 deficit_) {
        uint256 resting = _clampResting(tick, isToken0, isLent);
        uint256 minTokenAmount = _clampMinTokenAmount(isToken0);
        deficit_ = resting >= minTokenAmount ? 0 : minTokenAmount - resting;
    }

    /// @dev The side's placement minimum (raw native units).
    function _clampMinTokenAmount(bool isToken0) internal view returns (uint256 minTokenAmount_) {
        (uint128 m0, uint128 m1) = IUniPoolPair(address(_clampPair())).getMinTokenAmounts();
        minTokenAmount_ = isToken0 ? m0 : m1;
    }

    /// @notice THE assertion: the amount-domain clause with its slack, and the factor-domain clause it implies.
    /// @param tick The exec tick to read.
    /// @param isToken0 Whether to read the token0 grid.
    /// @param isLent Whether to read the LENT sub-bucket or the NON-LENT one.
    /// @param where The call-site tag carried by the failure messages.
    function _assertClampGuarantee(int24 tick, bool isToken0, bool isLent, string memory where) internal view {
        ExecBucket memory b = _clampBucket(tick, isToken0, isLent);
        uint256 resting = _clampResting(tick, isToken0, isLent);
        uint256 slack = _clampSlack(tick, isToken0, isLent);
        uint256 minTokenAmount = _clampMinTokenAmount(isToken0);
        assertTrue(
            resting == 0 || resting + slack >= minTokenAmount,
            string.concat(
                "fill left the bucket residual inside (0, min - slack) @",
                where,
                " [resting=",
                vm.toString(resting),
                " minTokenAmount=",
                vm.toString(minTokenAmount),
                " slack=",
                vm.toString(slack),
                "]"
            )
        );
        assertTrue(
            b.remainingFactor == 0 || b.remainingFactor >= ExecMath.MIN_ENTRY_FACTOR,
            string.concat("fill left the factor inside (0, MIN_ENTRY_FACTOR) @", where)
        );
    }
}
