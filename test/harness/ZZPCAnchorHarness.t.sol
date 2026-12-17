// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { ExecBucket, Order, TokenStorage } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairClaim as Claim } from "../../src/libraries/UniPoolPairClaim.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairLimitOrderExit as LimitOrderExitLib } from "../../src/libraries/UniPoolPairLimitOrderExit.sol";
import { UniPoolPairOrderBatch as OrderBatch } from "../../src/libraries/UniPoolPairOrderBatch.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "../../src/libraries/UniPoolPairUtils.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { RatioBasisModel } from "../utils/RatioBasisModel.sol";

/// @notice One partial-cancel step's ledger deltas, returned so the test can assert on them without re-deriving.
struct PartialStep {
    uint256 newInputShares;
    uint256 newInputAmount;
    uint256 sharesRemoved;
    uint256 principalRemoved;
    uint256 paid;
    uint256 fixedNormRemoved;
    uint256 yieldPrincipalNormRemoved;
    uint256 normSharesRemoved;
}

struct Work {
    uint256 ef;
    uint256 rf;
    uint256 anchorS;
    uint256 anchorA;
    bool lent;
    uint256 rS;
    uint256 rP;
    uint256 rV;
    uint256 newS;
    uint256 newA;
    uint256 rS2;
    uint256 rP2;
    uint256 rV2;
}

/**
 * @title Harness: the PROPOSED partial-cancel step, written where a test may write it.
 * @notice `modelPartialCancel` is a literal draft of the production step under study. It performs NO payout gating,
 * NO front admission and NO capacity gate — this probe settles the ARITHMETIC (anchor construction + aggregate
 * decrements) and nothing else. Everything it touches, it touches with production's own primitives
 * ({UniPoolPairExecMath}, {UniPoolPairSupplyIndex}, {UniPoolPairLimitOrderExit._orderBucket}); it never re-implements a
 * reconstruction formula, it only evaluates production's formula at two anchors and subtracts.
 */
contract ZZPCAnchorHarness is UniPoolPair {
    using FixedPointMathLib for uint256;
    using SafeERC20 for IERC20;

    constructor() UniPoolPair(address(new UniPoolPairViews())) { }

    /// @dev TEST SEAM: seat the side's supply index so an order can be PLACED at `L > RAY` (the anchors freeze at
    /// placement, so the interesting regime has to exist before `placeOrder` runs).
    function setSupplyIndex(bool isToken0, uint256 supplyIndex) external {
        TokenStorage storage side = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        side.supplyIndex = supplyIndex;
    }

    /// @dev TEST SEAM: overwrite an order's two frozen anchors, nothing else — used to plant the state a partial
    /// cancel WOULD have left, so production `cancelOrder` can be run against it unmodified.
    function pokeAnchors(bytes memory batch, uint256 orderId, uint128 inputShares, uint128 inputAmount)
        external
        returns (bytes memory batch_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (Order memory o, uint256 index) = OrderBatch._load(s, batch, orderId);
        o.inputShares = inputShares;
        o.inputAmount = inputAmount;
        OrderBatch._set(batch, index, o);
        OrderBatch._store(s, batch);
        batch_ = batch;
    }

    /// @dev The still-resting triple production reads at cancel ({UniPoolPairLimitOrderExit._cancelRestingLegs}),
    /// exposed verbatim — the SHARE basis clamped by the value-basis reconstruction, as production writes it.
    function resting(bytes memory batch, uint256 orderId)
        external
        view
        returns (uint256 rShares_, uint256 rPrincipal_, uint256 rValue_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (Order memory o,) = OrderBatch._load(s, batch, orderId);
        TokenStorage storage side = o.inputIsToken0 ? s.token0 : s.token1;
        uint256 rf = LimitOrderExitLib._orderBucket(side, o).remainingFactor;
        rShares_ = RatioBasisModel._objectResting(o.inputShares, o.entryFactor, rf);
        rPrincipal_ = RatioBasisModel._objectResting(o.inputAmount, o.entryFactor, rf);
        rValue_ = !o.isLent
            ? rPrincipal_
            : FixedPointMathLib.min(
                SupplyIndex._toUnderlying(rShares_, side.supplyIndex),
                RatioBasisModel._objectResting(
                    SupplyIndex._toUnderlying(o.inputShares, side.supplyIndex), o.entryFactor, rf
                )
            );
    }

    /// @dev TEST SEAM: production's own grown-value payout base ({UniPoolPairClaim._escrowExitPayoutBase}) — the
    /// physical balance left once every reserved floor is set aside. It is exactly what funds, or refuses to fund,
    /// a phantom growth wei, so the probe reads it instead of re-deriving the reservation sum.
    function escrowExitBase(bool isToken0) external view returns (uint256 base_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        base_ = Claim._escrowExitPayoutBase(isToken0 ? s.token0 : s.token1);
    }

    /// @dev The order's sub-bucket, by production's own selector.
    function bucketOf(bytes memory batch, uint256 orderId) external view returns (ExecBucket memory b_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (Order memory o,) = OrderBatch._load(s, batch, orderId);
        b_ = LimitOrderExitLib._orderBucket(o.inputIsToken0 ? s.token0 : s.token1, o);
    }

    /// @dev The four side ledgers a partial moves.
    function sideLedger(bool isToken0)
        external
        view
        returns (uint256 orderBalance_, uint256 lentOrderTotal_, uint256 totalSupplyShares_, uint256 supplyIndex_)
    {
        TokenStorage storage side = isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1;
        return (side.orderBalance, side.lentOrderTotal, side.totalSupplyShares, side.supplyIndex);
    }

    /**
     * @notice THE STEP UNDER TEST. Removes `restingOut` of the order's still-resting leg quantity, in the leg's own
     * RESTING unit (shares for a lent order, raw principal for a non-lent one), and re-anchors.
     * @param orderId The order being partially cancelled.
     * @param restingOut The resting quantity to remove, in the leg's own resting unit.
     * @param ceilAnchor Whether the anchor inverse and its principal sibling round UP; `false` selects the FLOOR
     * variant, kept only so this probe can execute what floor rounding does.
     * @return step_ The step's anchors and per-ledger deltas.
     */
    function modelPartialCancel(bytes memory batch, uint256 orderId, uint256 restingOut, bool ceilAnchor)
        external
        returns (PartialStep memory step_, bytes memory batch_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (Order memory o, uint256 index) = OrderBatch._load(s, batch, orderId);
        TokenStorage storage side = o.inputIsToken0 ? s.token0 : s.token1;
        ExecBucket storage bucket = LimitOrderExitLib._orderBucket(side, o);
        Work memory w = _work(o, side, bucket.remainingFactor);

        if (w.lent) {
            uint256 keep = w.rS - restingOut;
            w.newS = ceilAnchor ? keep.fullMulDivUp(w.ef, w.rf) : keep.fullMulDiv(w.ef, w.rf);
            w.newA = ceilAnchor ? w.anchorA.fullMulDivUp(w.newS, w.anchorS) : w.anchorA.fullMulDiv(w.newS, w.anchorS);
        } else {
            uint256 keep = w.rP - restingOut;
            w.newA = ceilAnchor ? keep.fullMulDivUp(w.ef, w.rf) : keep.fullMulDiv(w.ef, w.rf);
        }
        _restingAfter(w, side.supplyIndex);

        uint256 normDelta = ExecMath._normalize(w.anchorA, w.ef) - ExecMath._normalize(w.newA, w.ef);
        if (w.lent) {
            bucket.orderYieldPrincipalNorm -= normDelta;
            step_.yieldPrincipalNormRemoved = normDelta;
        } else {
            bucket.orderFixedNorm -= normDelta;
            step_.fixedNormRemoved = normDelta;
            bucket.filledYieldValue -= (w.rP - w.rP2);
        }
        step_.normSharesRemoved = ExecMath._normalize(w.anchorS, w.ef) - ExecMath._normalize(w.newS, w.ef);
        bucket.orderNormShares = bucket.orderNormShares.zeroFloorSub(step_.normSharesRemoved);
        bucket.restingShares -= (w.rS - w.rS2);

        side.totalSupplyShares -= uint160(w.rS - w.rS2);
        side.orderBalance = uint128(uint256(side.orderBalance) - (w.rP - w.rP2));
        if (w.lent) {
            side.lentOrderTotal = uint128(uint256(side.lentOrderTotal) - (w.rP - w.rP2));
        }

        o.inputShares = uint128(w.newS);
        o.inputAmount = uint128(w.newA);
        OrderBatch._set(batch, index, o);
        OrderBatch._store(s, batch);
        batch_ = batch;

        step_.newInputShares = w.newS;
        step_.newInputAmount = w.newA;
        step_.sharesRemoved = w.rS - w.rS2;
        step_.principalRemoved = w.rP - w.rP2;
        step_.paid = w.rV - w.rV2;
        if (step_.paid != 0) {
            side.tokenAddress.safeTransfer(o.owner, step_.paid);
        }
    }

    /// @param o The order being partially cancelled.
    /// @param side The order's input token side.
    /// @param remainingFactor The sub-bucket's current factor.
    /// @return w_ The frozen anchors, the two factors and the still-resting triple production reads at cancel.
    function _work(Order memory o, TokenStorage storage side, uint256 remainingFactor)
        private
        view
        returns (Work memory w_)
    {
        w_.ef = o.entryFactor;
        w_.rf = remainingFactor;
        w_.anchorS = o.inputShares;
        w_.anchorA = o.inputAmount;
        w_.lent = o.isLent;
        w_.rS = RatioBasisModel._objectResting(w_.anchorS, w_.ef, w_.rf);
        w_.rP = RatioBasisModel._objectResting(w_.anchorA, w_.ef, w_.rf);
        w_.rV = w_.lent
            ? RatioBasisModel._objectResting(SupplyIndex._toUnderlying(w_.anchorS, side.supplyIndex), w_.ef, w_.rf)
            : w_.rP;
    }

    /// @param w The working set, mutated with the post-step resting triple.
    /// @param supplyIndex The side's supply index.
    function _restingAfter(Work memory w, uint256 supplyIndex) private pure {
        w.rS2 = RatioBasisModel._objectResting(w.newS, w.ef, w.rf);
        w.rP2 = RatioBasisModel._objectResting(w.newA, w.ef, w.rf);
        w.rV2 =
            w.lent ? RatioBasisModel._objectResting(SupplyIndex._toUnderlying(w.newS, supplyIndex), w.ef, w.rf) : w.rP2;
    }
}

function deployZZPCAnchorHarness() returns (ZZPCAnchorHarness harness_) {
    harness_ = ZZPCAnchorHarness(deployArtifact("test/harness/ZZPCAnchorHarness.t.sol:ZZPCAnchorHarness", ""));
}
