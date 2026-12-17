// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { FeeParams } from "../UniPoolTypes.sol";
import { IUniPoolPair } from "../interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { MAX_D, MAX_X, MIN_D, MIN_X } from "./CryptoSwapConstants.sol";
import { CryptoSwapMath } from "./CryptoSwapMath.sol";
import { Path } from "./Path.sol";
import { PIPS, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairFees as Fees } from "./UniPoolPairFees.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairSwap as Swap } from "./UniPoolPairSwap.sol";

/// @title The Quoter's curve-only bounds of a swap
/// @notice A floor of a swap's output and a ceiling of its input that hold whatever walls the swap fills.
library UniPoolQuoterBounds {
    using FixedPointMathLib for uint256;
    using Path for address[];
    using SafeCastLib for uint256;

    /// @dev The most wall fills one swap books: two sub-buckets on each of the most ticks a pair lets it fill.
    uint256 internal constant MAX_WALL_FILLS = 2 * uint256(Constants.HARD_MAX_FILL_TICKS);

    /// @dev The reserve share one `get_y` solve may miss by ({UniPoolPairFees}' exact-out cancellation floor).
    uint256 internal constant SOLVE_NOISE_DIV = 10 ** 16;

    /// @notice An output no swap of `amountIn` on `curve` delivers less than, whatever walls it fills.
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param isToken0Out True if token0 is the output token.
    /// @param amountIn The gross input amount.
    /// @param fees The pair's swap-fee parameters.
    /// @return amountOut_ The floor of the output, in raw output units.
    function _amountOutFloor(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountIn,
        FeeParams memory fees
    ) internal pure returns (uint128 amountOut_) {
        uint256 i = isToken0Out ? 1 : 0;
        uint256 net = uint256(amountIn) * (PIPS - Fees._totalSwapFeePips(curve, i, amountIn, fees)) / PIPS;
        amountOut_ = _floorOnBasis(PriceEma.executionBasis(curve, isToken0Out, fees.priceBuy, fees.priceSell), i, net);
    }

    /// @notice An input whose swap on `curve` delivers at least `amountOut`, whatever walls it fills.
    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param isToken0Out True if token0 is the output token.
    /// @param amountOut The output the swap must deliver.
    /// @param fees The pair's swap-fee parameters.
    /// @return amountIn_ The ceiling of the gross input, in raw input units.
    function _amountInCeiling(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) internal pure returns (uint128 amountIn_) {
        uint256 net = _ceilingNet(curve, isToken0Out, amountOut, fees);
        amountIn_ = Fees._coveringGross(curve, isToken0Out ? 1 : 0, net, fees).toUint128();
    }

    /// @notice {_amountOutFloor} chained along `path`; `[0]` is the input, then the floor of each hop's output.
    /// @param factory The address of the pair factory.
    /// @param amountIn The amount of input tokens for the first swap.
    /// @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
    /// @return amountsOut_ The amount of each token on the route.
    function _amountsOutFloor(address factory, uint128 amountIn, address[] memory path)
        internal
        view
        returns (uint128[] memory amountsOut_)
    {
        require(path.isWellFormed(), IUniPoolPairCore.UniPoolPairInvalidPath());
        uint256 hops = path.length / 2;
        amountsOut_ = new uint128[](hops + 1);
        amountsOut_[0] = amountIn;
        for (uint256 h; h < hops; ++h) {
            Swap.SwapInfo memory info = _hopSwapInfo(factory, path, 2 * h);
            amountsOut_[h + 1] = _amountOutFloor(info.curve, info.isToken0Out, amountsOut_[h], info.fees);
        }
    }

    /// @notice {_amountInCeiling} chained back along `path`; the last is the output, then the ceiling of each input.
    /// @param factory The address of the pair factory.
    /// @param amountOut The desired amount of output tokens from the final swap.
    /// @param path The swap route, `tokenIn, pair, tokenOut[, pair, tokenOut]...`: each hop names its pair.
    /// @return amountsIn_ The amount of each token on the route.
    function _amountsInCeiling(address factory, uint128 amountOut, address[] memory path)
        internal
        view
        returns (uint128[] memory amountsIn_)
    {
        require(path.isWellFormed(), IUniPoolPairCore.UniPoolPairInvalidPath());
        uint256 hops = path.length / 2;
        amountsIn_ = new uint128[](hops + 1);
        amountsIn_[hops] = amountOut;
        for (uint256 h = hops; h > 0; --h) {
            Swap.SwapInfo memory info = _hopSwapInfo(factory, path, 2 * (h - 1));
            amountsIn_[h - 1] = _amountInCeiling(info.curve, info.isToken0Out, amountsIn_[h], info.fees);
        }
    }

    /// @notice The hop's fees and curve; refuses a hop whose swap the pair's parked fence refuses, as that swap does.
    /// @param factory The address of the pair factory.
    /// @param path The swap route.
    /// @param hop The index of the hop's input token in `path`.
    /// @return info_ The hop pair's fees and curve state, its direction set by the hop.
    function _hopSwapInfo(address factory, address[] memory path, uint256 hop)
        private
        view
        returns (Swap.SwapInfo memory info_)
    {
        (address tokenIn, address pair, address tokenOut) = path.hopAt(hop);
        address pairTokenOut;
        (info_.isToken0Out, pairTokenOut) = Swap._swapDirection(factory, pair, tokenIn);
        require(pairTokenOut == tokenOut, IUniPoolPairCore.UniPoolPairInvalidPath());
        require(
            !IUniPoolPair(pair).previewSwapFenced(info_.isToken0Out), IUniPoolPairCore.UniPoolPairLiquidationParked()
        );
        _loadHop(info_, IUniPoolPair(pair));
    }

    /// @notice {UniPoolPairSwap.getSwapInfo}'s load of a pair's fees and curve past its direction check.
    /// @param info The hop's swap information, filled in place.
    /// @param pair The hop's pair.
    function _loadHop(Swap.SwapInfo memory info, IUniPoolPair pair) private view {
        info.pair = pair;
        (uint128 reserve0, uint128 reserve1, FeeParams memory fees) = pair.getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 precision0, uint256 precision1) =
            pair.getCurveParams();
        info.fees = fees;
        info.curve = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: precision0,
            precision1: precision1,
            reserve0: reserve0,
            reserve1: reserve1
        });
        info.curve.d = _previewCoherentD(pair, info.curve);
    }

    /// @param pair The hop's pair.
    /// @param curve The Curve V2 pricing state (previewed reserves, cached `d`).
    /// @return d_ The invariant of the previewed reserves, or the cached `d` where {UniPoolPairSwap.getSwapInfo} keeps
    /// it.
    function _previewCoherentD(IUniPoolPair pair, CryptoSwapMath.CurveState memory curve)
        private
        view
        returns (uint256 d_)
    {
        d_ = curve.d;
        (uint256 stored0, uint256 stored1) = pair.getReserves();
        if (curve.reserve0 == stored0 && curve.reserve1 == stored1) return d_;
        uint256 value0 = uint256(curve.reserve0) * curve.precision0;
        uint256 value1 = (uint256(curve.reserve1) * curve.precision1).fullMulDiv(curve.priceScale, WAD);
        // absolute-scale pre-check ({UniPoolPairRepeg.refreshCheckpoint}'s pattern): out of it `_tryGetD` REVERTS
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return d_;
        (uint256 dSolved, bool ok) = CryptoSwapMath._tryGetD(curve.ann, curve.gamma, value0, value1);
        if (ok && dSolved >= MIN_D && dSolved <= MAX_D) d_ = dSolved;
    }

    /// @param basis The execution basis the curve leg prices on.
    /// @param i The input coin index (0 or 1).
    /// @param net The swap's net input, in raw input units.
    /// @return amountOut_ The floor of the output, in raw output units.
    function _floorOnBasis(CryptoSwapMath.CurveState memory basis, uint256 i, uint256 net)
        private
        pure
        returns (uint128 amountOut_)
    {
        (uint256 d, bool solved) = CryptoSwapMath._trySolveReserveD(basis);
        if (!solved) revert CryptoSwapMath.CryptoSwapInvalidSolve();
        uint256 curveIn = net.zeroFloorSub(MAX_WALL_FILLS);
        uint256 y;
        uint256 dy;
        if (curveIn != 0) {
            // the shaved leg is {CryptoSwapMath.tryGetDyOn}'s own cold solve, to the wei
            bool priced;
            (y, priced) = CryptoSwapMath._tryGetY(basis.ann, basis.gamma, _valueAfter(basis, i, curveIn), d);
            if (priced) (dy, priced) = CryptoSwapMath._tryDyAtY(basis, i, 1 - i, curveIn, y);
            if (!priced) revert CryptoSwapMath.CryptoSwapInvalidSolve();
        }
        // the floor refuses where {UniPoolPairFees.getAmountOut} refuses the whole net leg
        if (!_wholeLegPrices(basis, i, net, d, y)) revert CryptoSwapMath.CryptoSwapInvalidSolve();
        if (curveIn == 0) return 0;
        // round down: a raw input unit per fill off the leg, a raw output unit per fill and the solve noise off its
        // output
        amountOut_ = dy.zeroFloorSub(_outputAllowance(basis, 1 - i)).toUint128();
    }

    /// @param curve The Curve V2 pricing state (raw reserves + curve parameters + cached `D`).
    /// @param isToken0Out True if token0 is the output token.
    /// @param amountOut The output the swap must deliver.
    /// @param fees The pair's swap-fee parameters.
    /// @return net_ The net input the ceiling grosses up, in raw input units.
    function _ceilingNet(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) private pure returns (uint256 net_) {
        (uint256 solvedD, bool fresh) = CryptoSwapMath._trySolveReserveD(curve);
        require(fresh && solvedD != 0, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity());
        CryptoSwapMath.CurveState memory basis =
            PriceEma.executionBasisAtSolvedD(curve, isToken0Out, fees.priceBuy, fees.priceSell, solvedD);
        uint256 i = isToken0Out ? 1 : 0;
        uint256 target = uint256(amountOut) + _outputAllowance(basis, 1 - i);
        net_ = CryptoSwapMath._getDx(basis, i, 1 - i, target.toUint128());
        // round up: {UniPoolPairFees.getAmountIn}'s solver margin on the floor's output, then a raw unit per fill
        net_ += FixedPointMathLib.max(net_ / 10 ** 14, (i == 0 ? basis.reserve0 : basis.reserve1) / SOLVE_NOISE_DIV) + 1
        + MAX_WALL_FILLS;
    }

    /// @param basis The execution basis the curve leg prices on.
    /// @param i The input coin index (0 or 1).
    /// @param net The swap's net input, in raw input units.
    /// @param d The invariant of `basis`' reserves.
    /// @param ySeed The shaved leg's solved output balance (0 when it was not solved), a few raw units away.
    /// @return priced_ Whether {CryptoSwapMath.tryGetDyOn} prices the whole net leg.
    function _wholeLegPrices(CryptoSwapMath.CurveState memory basis, uint256 i, uint256 net, uint256 d, uint256 ySeed)
        private
        pure
        returns (bool priced_)
    {
        uint256 x = _valueAfter(basis, i, net);
        (uint256 y, bool warm) = CryptoSwapMath._tryGetYSeeded(basis.ann, basis.gamma, x, d, ySeed);
        // a warm and a cold solve end within the solve's step tolerance of one root: away from every edge of the
        // solve's domain and of the drain check by four tolerances, both take the same verdict
        if (warm && !_nearAnEdge(basis, 1 - i, x, y, d)) {
            (, priced_) = CryptoSwapMath._tryDyAtY(basis, i, 1 - i, net, y);
            return priced_;
        }
        (y, priced_) = CryptoSwapMath._tryGetY(basis.ann, basis.gamma, x, d);
        if (priced_) (, priced_) = CryptoSwapMath._tryDyAtY(basis, i, 1 - i, net, y);
    }

    /// @param basis The execution basis the curve leg prices on.
    /// @param j The output coin index (0 or 1).
    /// @param x The input coin's value-unit balance after the leg.
    /// @param y The solved value-unit balance of the output coin.
    /// @param d The invariant of `basis`' reserves.
    /// @return near_ Whether `y` lies within four step tolerances of an edge {CryptoSwapMath._tryGetY} or the drain
    /// check refuses at.
    function _nearAnEdge(CryptoSwapMath.CurveState memory basis, uint256 j, uint256 x, uint256 y, uint256 d)
        private
        pure
        returns (bool near_)
    {
        // {CryptoSwapMath._tryGetY}'s convergence limit, the largest step its last iteration may take
        uint256 band = 4
            * FixedPointMathLib.max(
                FixedPointMathLib.max(x / 10 ** 14, d / 10 ** 14), FixedPointMathLib.max(y / 10 ** 14, 100)
            );
        uint256 limMul = CryptoSwapMath._limMul(basis.gamma);
        // round outward: the band edges sit at or past the solve's own `frac` bounds
        uint256 lowest = (10 ** 36 / 2 / limMul).fullMulDivUp(d, WAD);
        uint256 highest = (limMul / 2).fullMulDiv(d, WAD);
        near_ = y < lowest + band || y + band > highest || y + band > _valueAfter(basis, j, 0);
    }

    /// @param basis The execution basis the curve leg prices on.
    /// @param i The input coin index (0 or 1).
    /// @param dx The raw input the leg adds to the input coin's reserve.
    /// @return value_ The input coin's value-unit balance after the leg ({CryptoSwapMath._toValueUnit}).
    function _valueAfter(CryptoSwapMath.CurveState memory basis, uint256 i, uint256 dx)
        private
        pure
        returns (uint256 value_)
    {
        // round down: {CryptoSwapMath._toValueUnit}'s floor, so the solve sees the balance the leg's own solve sees
        value_ = i == 0
            ? (basis.reserve0 + dx) * basis.precision0
            : ((basis.reserve1 + dx) * basis.precision1).fullMulDiv(basis.priceScale, WAD);
    }

    /// @param basis The execution basis the curve leg prices on.
    /// @param j The output coin index (0 or 1).
    /// @return allowance_ The output the floor gives up on top of its shaved input, in raw output units.
    function _outputAllowance(CryptoSwapMath.CurveState memory basis, uint256 j)
        private
        pure
        returns (uint256 allowance_)
    {
        allowance_ = MAX_WALL_FILLS + _solveNoise(basis, j);
    }

    /// @param basis The execution basis the curve leg prices on.
    /// @param j The output coin index (0 or 1).
    /// @return noise_ The most one `get_y` solve misses the output by, in raw output units.
    function _solveNoise(CryptoSwapMath.CurveState memory basis, uint256 j) private pure returns (uint256 noise_) {
        // round up: the reserve share and one unit of the solve's own floor
        noise_ = (j == 0 ? basis.reserve0 : basis.reserve1) / SOLVE_NOISE_DIV + 1;
    }
}
