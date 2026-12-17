// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPairEffectiveState as EffState } from "../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairWallSwapNoLossFixture } from "./UniPoolPairWallSwapNoLossFixture.t.sol";

contract UniPoolPairWallSwapSolverEdgesTest is UniPoolPairWallSwapNoLossFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant WALLS = 6;

    function _residualEnd(bool isToken0Out, uint256 amountIn) internal view returns (bool ok_, uint256 endOverD_) {
        try _p().quoteAmountOut(isToken0Out, uint128(amountIn)) returns (uint128, uint256, uint256 net, uint256) {
            (ok_, endOverD_) = (true, _endOverD(isToken0Out, net));
        } catch { }
    }

    function _endOverD(bool isToken0Out, uint256 net) internal view returns (uint256 endOverD_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        (,, uint256 priceScale, uint256 d, uint64 p0, uint64 p1) = _p().getCurveParams();
        uint256 x = isToken0Out ? ((r1 + net) * p1).fullMulDiv(priceScale, 1e18) : (r0 + net) * p0;
        endOverD_ = x.fullMulDiv(1e18, d);
    }

    function _lastAccepted(bool isToken0Out, uint256 lo) internal view returns (bool found_, uint256 lo_) {
        uint256 hi = type(uint128).max;
        (bool ok,) = _residualEnd(isToken0Out, hi);
        if (ok) return (false, 0);
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (ok,) = _residualEnd(isToken0Out, mid);
            if (ok) lo = mid;
            else hi = mid;
        }
        (found_, lo_) = (true, lo);
    }

    function _firstPastTheCap(bool isToken0Out, uint256 lo, uint256 hi)
        internal
        view
        returns (bool found_, uint256 hi_)
    {
        (bool ok, uint256 end) = _residualEnd(isToken0Out, hi);
        if (!ok || end < EffState.BRACKET_HI_MUL * 1e18) return (false, 0);
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (ok, end) = _residualEnd(isToken0Out, mid);
            if (ok && end >= EffState.BRACKET_HI_MUL * 1e18) hi = mid;
            else lo = mid;
        }
        (found_, hi_) = (true, hi);
    }

    function _atTheSolverEdges(uint256 curve) internal {
        Coverage memory cov;
        for (uint256 dir; dir < 2; ++dir) {
            uint256 root = vm.snapshotState();
            _atTheSolverEdgesOneWay(curve, dir == 0, cov);
            vm.revertToStateAndDelete(root);
        }
        _logCoverage(string.concat("solver edges, curve ", vm.toString(curve)), cov);
        assertGt(cov.swaps, 0, "swaps landed at the edges");
        assertGt(cov.refused, 0, "an input past the edge was refused");
    }

    function _atTheSolverEdgesOneWay(uint256 curve, bool isToken0Out, Coverage memory cov) internal {
        Shape memory s = Shape({ tier: 100, curve: curve, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
        _openShape(s);
        _walls(WALLS, isToken0Out ? 40_000 : 20_000, isToken0Out, true);
        string memory name = string.concat(_shapeName(s), isToken0Out ? ", token0 out" : ", token1 out");
        (bool found, uint256 wholeBook) = _wholeBookInput(isToken0Out);
        assertTrue(found, string.concat(name, ": an input books the whole book"));
        (bool refuses, uint256 accepted) = _lastAccepted(isToken0Out, wholeBook);
        if (refuses) _assertAroundTheRefusal(isToken0Out, accepted, name, cov);
        (bool capped, uint256 past) = _firstPastTheCap(isToken0Out, wholeBook, refuses ? accepted : type(uint128).max);
        if (capped) _assertAroundTheCap(isToken0Out, past, name, cov);
        assertTrue(refuses || capped, string.concat(name, ": an edge of the solver is reached"));
    }

    function _assertAroundTheRefusal(bool isToken0Out, uint256 accepted, string memory name, Coverage memory cov)
        internal
    {
        _assertNoLoss(
            isToken0Out, uint128(accepted), 0, string.concat(name, ", the largest input the plan accepts"), cov
        );
        _assertNoLoss(isToken0Out, uint128(accepted + 1), 0, string.concat(name, ", one wei past it"), cov);
    }

    function _assertAroundTheCap(bool isToken0Out, uint256 past, string memory name, Coverage memory cov) internal {
        _assertNoLoss(
            isToken0Out, uint128(past - 1), 0, string.concat(name, ", a residual ending inside the bracket cap"), cov
        );
        _assertNoLoss(
            isToken0Out, uint128(past), 0, string.concat(name, ", a residual ending past the bracket cap"), cov
        );
    }

    function test_solverEdges_flattestCurveCurveModel_losesNobodyMoney() public {
        _atTheSolverEdges(0);
    }

    function test_solverEdges_flattestWideGammaCurveModel_losesNobodyMoney() public {
        _atTheSolverEdges(2);
    }

    function test_solverEdges_mostConcentratedCurveModel_losesNobodyMoney() public {
        _atTheSolverEdges(1);
    }

    function test_solverEdges_mostConcentratedWideGammaCurveModel_losesNobodyMoney() public {
        _atTheSolverEdges(9);
    }
}
