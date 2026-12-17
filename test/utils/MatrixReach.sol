// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

// What a test needs to reach a loan, a wall or a liquidation on any pair of the curve matrix. The matrix runs the
// suites on grids from 0.0017 % to 1 % a tick, on curves that lend from a few ticks to thousands past the spot, with
// the spread guard on or off. A walk written for the default pair (a loan of a fixed size a fixed number of ticks out,
// a crash of a fixed size) reaches nothing on most of them. These size loans to what their tick holds, keep their
// ticks within the curve's reach, and move the price until it is past a target.

import { CommonBase } from "forge-std/Base.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { gridOf } from "./CurveMatrix.sol";

/// @notice The test harness's live spot ({UniPoolPairFillHarness.spotWad}), on the band's axis.
interface ISpotHarness {
    function spotWad() external view returns (uint256);
}

interface IMintableToken {
    function mint(address to, uint256 amount) external;
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @notice Whether a liquidation would read a loan on `isToken0` at `liqTick` as due on the live spot, with `spareBps`
/// of price to spare. A liquidation reads the loan's tick on the spot (a token1 loan on the band's axis, a token0 loan
/// on its reciprocal) net of the side's interest and rounded down, so a spot that only just crossed the tick is pulled
/// back under it by the next accrual; a spare half percent outlasts days of it. The pair must be a
/// {UniPoolPairFillHarness}.
function loanDueAtSpot(IUniPoolPair pair, bool isToken0, int24 liqTick, uint256 spareBps) view returns (bool due_) {
    uint256 spot = ISpotHarness(address(pair)).spotWad();
    uint256 price = isToken0 ? FixedPointMathLib.fullMulDiv(WAD, WAD, spot) : spot;
    int24 tick = pair.calcTickAtPrice(
        price * (10_000 - spareBps) / 10_000,
        isToken0 ? pair.getInterestMultiplier0() : pair.getInterestMultiplier1(),
        pair.previewYieldAccumulator(isToken0),
        false
    );
    due_ = tick >= liqTick;
}

/// @notice The grid tick the live spot sits on, rounded down. The pair must be a {UniPoolPairFillHarness}.
function spotTickOnGrid(IUniPoolPair pair) view returns (int24 tick_) {
    tick_ = TickMath._calcTickAtPrice(ISpotHarness(address(pair)).spotWad(), TickMath.Rounding.Down, gridOf(pair));
}

/// @notice What a loan at `tick` may borrow: nine tenths of the lesser of the tick's and its range's room. A finer grid
/// or a flatter curve than the default pair's holds less on a tick, so a test that sizes a loan for the default pair
/// sizes it down here instead of meeting `UniPoolPairExceedsMaxBorrowable`. Zero where the pair refuses the tick.
function borrowRoom(IUniPoolPair pair, int24 tick, bool isToken0) view returns (uint256 room_) {
    try pair.getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
        room_ = FixedPointMathLib.min(onTick, inRange) * 9 / 10;
    } catch { }
}

/// @notice `offset` ticks past `base`, brought in toward the spot by halving until a loan there has at least `minRoom`
/// ({borrowRoom}). A concentrated curve lends only near the spot, so an offset the default pair lends at can lie past
/// its reach; where the default pair lends, the offset stays.
function offsetWithinReach(IUniPoolPair pair, bool isToken0, int24 base, int256 offset, uint256 minRoom)
    view
    returns (int256 offset_)
{
    offset_ = offset;
    while (offset_ > 1 && borrowRoom(pair, int24(int256(base) + offset_), isToken0) < minRoom) {
        offset_ /= 2;
    }
}

/// @notice Moves the price the way order flow moves a market under the spread guard, so a test reaches a wall or a
/// liquidation on any curve, grid and guard setting instead of on the default pair's depth only.
/// @dev One swap a block. Each block's swap is the smallest that crosses the target when any swap the block admits
/// does, so an unguarded pair crashes in one block as it would in a market and the drive stops just past the target
/// instead of dumping the curve to its edge. Otherwise it is the largest the block admits, found by doubling the
/// probe until a size refusal ({_requireSizeRefusal}) and bisecting back. Between blocks the clock moves twice the
/// pair's `priceDecay`, for the guard's band to follow the spot. A refusal from the guard waits for the next block; one
/// from the curve itself (its edge) ends the drive, since no later block goes further.
abstract contract SpotDriver is CommonBase {
    /// @param pair The pair, a {UniPoolPairFillHarness}.
    /// @param tokenIn The token that flows in, minted to this contract as the drive needs it.
    /// @param isToken0Out The swap's direction: token1 flowing in lowers the spot, token0 raises it.
    /// @param onSpot Whether the target is the spot's own grid tick, or a loan on `isToken0Out` coming due.
    /// @param tick The spot's tick to move past (below it for a falling spot, above it for a rising one), or the loan's
    /// liquidation tick ({loanDueAtSpot}).
    struct Drive {
        IUniPoolPair pair;
        IMintableToken tokenIn;
        bool isToken0Out;
        bool onSpot;
        int24 tick;
    }

    /// @notice Swaps until a liquidation would read a loan on `isToken0` at `liqTick` as due, half a percent to spare
    /// ({loanDueAtSpot}). A token1 loan is pushed by token0 flowing in, a token0 loan by token1: the swap takes the
    /// loan's own token out. A block that leaves the loan due short of the spare ends the drive too: the next block's
    /// swap would run the cascade itself, and the loan is left for the caller to liquidate.
    /// @return crossed_ Whether the loan is due within `maxBlocks`.
    function _driveLoanTickPast(
        IUniPoolPair pair,
        IMintableToken tokenIn,
        bool isToken0,
        int24 liqTick,
        uint256 maxBlocks
    ) internal returns (bool crossed_) {
        crossed_ = _drive(
            Drive({ pair: pair, tokenIn: tokenIn, isToken0Out: isToken0, onSpot: false, tick: liqTick }), maxBlocks
        );
    }

    /// @notice Swaps until the spot's grid tick is past `tick`: below it when token0 flows out, above it otherwise.
    /// @return crossed_ Whether the spot is past `tick` within `maxBlocks`.
    function _driveSpotTickPast(
        IUniPoolPair pair,
        IMintableToken tokenIn,
        bool isToken0Out,
        int24 tick,
        uint256 maxBlocks
    ) internal returns (bool crossed_) {
        crossed_ = _drive(
            Drive({ pair: pair, tokenIn: tokenIn, isToken0Out: isToken0Out, onSpot: true, tick: tick }), maxBlocks
        );
    }

    /// @notice The drive's swap that stays, as opposed to a probe: a handler that books what a swap does wraps it.
    function _executeDriveSwap(Drive memory d, uint256 amount) internal virtual returns (bool ok_) {
        (ok_,) = _swapIn(d, amount);
    }

    function _drive(Drive memory d, uint256 maxBlocks) internal returns (bool crossed_) {
        d.tokenIn.approve(address(d.pair), type(uint256).max);
        (uint256 r0, uint256 r1) = d.pair.getReserves();
        uint256 step = (d.isToken0Out ? r1 : r0) / 64 + 1;
        for (uint256 b; b < maxBlocks; ++b) {
            if (_past(d) || (!d.onSpot && loanDueAtSpot(d.pair, d.isToken0Out, d.tick, 0))) return true;
            bool crossing;
            bool atEdge;
            (crossing, step, atEdge) = _driveOneBlock(d, step);
            if (crossing) return _past(d);
            if (atEdge) break;
            vm.warp(vm.getBlockTimestamp() + 2 * uint256(d.pair.getPriceDecay()) + 1);
            d.pair.updateState();
        }
        crossed_ = _past(d);
    }

    /// @param step The first probe's size.
    /// @return crossed_ Whether this block's swap crossed the target.
    /// @return step_ The next block's first probe size.
    /// @return atEdge_ Whether the smallest swap refused this block was refused by the curve, not the guard.
    function _driveOneBlock(Drive memory d, uint256 step)
        internal
        returns (bool crossed_, uint256 step_, bool atEdge_)
    {
        uint256 landed; // the largest probe that landed short of the target
        uint256 refused; // the smallest probe refused, zero while none is
        // a block that refuses even a millionth of its first probe is the guard's band frozen behind a spot moved in
        // this
        // block: the next block, the band moved on, starts again from the first probe
        uint256 first = step;
        for (uint256 tries; tries < 128 && step != 0 && (landed != 0 || step >= first >> 20); ++tries) {
            (bool ok, bool past, bool edge) = _probe(d, step);
            if (past) {
                _executeDriveSwap(d, _smallestCrossing(d, landed, step));
                return (true, step, false);
            }
            if (ok) {
                landed = step;
            } else {
                (refused, atEdge_) = (step, edge);
            }
            if (refused != 0 && refused - landed <= refused / 16) break;
            if (refused == 0 && step >= type(uint128).max / 2) break;
            step = refused == 0 ? 2 * step : (landed + refused) / 2;
        }
        if (landed != 0) _executeDriveSwap(d, landed);
        step_ = landed != 0 ? landed : first;
    }

    function _smallestCrossing(Drive memory d, uint256 short, uint256 crossing) internal returns (uint256 amount_) {
        while (crossing - short > crossing / 256 + 1) {
            uint256 mid = (short + crossing) / 2;
            (, bool past,) = _probe(d, mid);
            if (past) crossing = mid;
            else short = mid;
        }
        amount_ = crossing;
    }

    function _probe(Drive memory d, uint256 amount) internal returns (bool ok_, bool past_, bool atEdge_) {
        uint256 snapshot = vm.snapshotState();
        (ok_, atEdge_) = _swapIn(d, amount);
        past_ = ok_ && _past(d);
        vm.revertToStateAndDelete(snapshot);
    }

    function _past(Drive memory d) internal view returns (bool past_) {
        if (!d.onSpot) return loanDueAtSpot(d.pair, d.isToken0Out, d.tick, 50);
        int24 spotTick = spotTickOnGrid(d.pair);
        past_ = d.isToken0Out ? spotTick < d.tick : spotTick > d.tick;
    }

    /// @return ok_ Whether the swap landed.
    /// @return atEdge_ Whether it was refused by the curve itself rather than by the spread guard.
    function _swapIn(Drive memory d, uint256 amount) internal returns (bool ok_, bool atEdge_) {
        d.tokenIn.mint(address(this), amount);
        try d.pair
            .swap(
                SwapParams({
                    amountIn: uint128(amount),
                    amountOut: 0,
                    isToken0Out: d.isToken0Out,
                    to: address(this),
                    callBackData: ""
                })
            ) {
            ok_ = true;
        } catch (bytes memory err) {
            atEdge_ = _requireSizeRefusal(err);
        }
    }

    /// @dev The refusals a swap too large for the block meets: the spread guard, a curve that cannot price the
    /// reserves the swap would leave, its output or its virtual price, and a liquidation it would park. Anything
    /// else is a failure the drive must not swallow, so it is rethrown.
    /// @return atEdge_ Whether the refusal is the curve's own (it cannot price the reserves, its virtual price would
    /// fall, or its cascade would park), which a later block meets too; the guard's, or a dust swap's empty output, is
    /// not.
    function _requireSizeRefusal(bytes memory err) internal pure returns (bool atEdge_) {
        bytes4 selector = err.length >= 4 ? bytes4(err) : bytes4(0);
        if (
            selector == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector
                || selector == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
        ) return false;
        if (
            selector == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
                || selector == IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector
                || selector == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                || selector == IUniPoolPairCore.UniPoolPairFeeCommitUnpriceable.selector
        ) return true;
        assembly ("memory-safe") {
            revert(add(err, 0x20), mload(err))
        }
    }
}
