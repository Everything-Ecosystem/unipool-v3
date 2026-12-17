// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin-contracts-5/token/ERC20/utils/SafeERC20.sol";
import { ERC165Checker } from "@openzeppelin-contracts-5/utils/introspection/ERC165Checker.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairLiquidityTransferCallback } from "../interfaces/IUniPoolPairLiquidityTransferCallback.sol";
import { TickMath } from "./TickMath.sol";
import { UniPoolBitmap } from "./UniPoolBitmap.sol";
import { RAY, WAD } from "./UniPoolConstants.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairConstants as Constants } from "./UniPoolPairConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "./UniPoolPairExecMath.sol";
import { UniPoolPairExecVersions as ExecVersions } from "./UniPoolPairExecVersions.sol";
import { UniPoolPairLimitOrder as LimitOrder } from "./UniPoolPairLimitOrder.sol";
import { UniPoolPairLimitOrderExit as LimitOrderExit } from "./UniPoolPairLimitOrderExit.sol";
import { UniPoolPairLiquidate as Liquidate } from "./UniPoolPairLiquidate.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairSlot as Slot } from "./UniPoolPairSlot.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSweep as Sweep } from "./UniPoolPairSweep.sol";
import { UniPoolPairTicks as Ticks } from "./UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Liquidity positions and the flip cell for `UniPoolPair` (v3 execution layer).
/// @notice A liquidity position owns an exact number of its tick's cell shares, minted at deposit. The cell's pot
/// rests in both grids' dead buckets at the tick's static `B`; a fill of one leg re-rests its proceeds in the other.
library UniPoolPairFlip {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;
    using SafeERC20 for IERC20;
    using UniPoolBitmap for UniPoolBitmap.Bitmap;

    /// @notice One cell leg as a deposit or a flip books into it.
    /// @param value The leg's value: pot resting, rounded up, plus idle, raw units.
    /// @param potNorm The pot norm in the side's current dead bucket.
    /// @param factor The factor a booking normalizes at.
    /// @param version The side's current dead bucket version.
    /// @param freshOpen Whether a booking reopens the bucket at RAY.
    /// @param tag The bucket's occupancy tag ({UniPoolPairExecVersions}): a booking overwrites a drained one's words.
    /// @param isToken0 Whether the leg is token0's.
    /// @param keepIdle Whether a booking parks in idle: the crossed leg of a join a tick from the spot.
    struct Leg {
        uint256 value;
        uint256 potNorm;
        uint256 factor;
        uint232 version;
        bool freshOpen;
        uint8 tag;
        bool isToken0;
        bool keepIdle;
    }

    /// @notice One deposit, planned once for the execution and its preview.
    /// @param leg0 The token0 leg before the deposit.
    /// @param leg1 The token1 leg before the deposit.
    /// @param amount0 The token0 pulled.
    /// @param amount1 The token1 pulled.
    /// @param norm0 The token0 pot norm booked (0 when it parks in idle).
    /// @param norm1 The token1 pot norm booked (0 when it parks in idle).
    /// @param shares The shares minted.
    /// @param reset Whether the deposit voids a valueless cell's shares first.
    /// @param spot The raw spot its batch read, or 0: the deposit's gate then reads it.
    struct Deposit {
        Leg leg0;
        Leg leg1;
        uint256 amount0;
        uint256 amount1;
        uint256 norm0;
        uint256 norm1;
        uint256 shares;
        bool reset;
        uint256 spot;
    }

    /// @notice One redemption's legs.
    /// @param potDelta0 The token0 pot norm removed.
    /// @param potDelta1 The token1 pot norm removed.
    /// @param paid0 The token0 paid.
    /// @param paid1 The token1 paid.
    /// @param idlePart0 The token0 idle paid.
    /// @param idlePart1 The token1 idle paid.
    struct RedeemLegs {
        uint256 potDelta0;
        uint256 potDelta1;
        uint256 paid0;
        uint256 paid1;
        uint256 idlePart0;
        uint256 idlePart1;
    }

    /// @notice Deposits into `tick`'s cell and credits `owner`'s position with the shares minted.
    /// @param tick The cell's tick.
    /// @param amount0Max The most token0 to pull.
    /// @param amount1Max The most token1 to pull.
    /// @param minShares The fewest shares to accept.
    /// @param owner The position credited (0 = the caller); the pull is always from the caller.
    /// @return shares_ The shares minted.
    /// @return amount0_ The token0 pulled.
    /// @return amount1_ The token1 pulled.
    function placeLiquidity(int24 tick, uint128 amount0Max, uint128 amount1Max, uint128 minShares, address owner)
        external
        returns (uint128 shares_, uint128 amount0_, uint128 amount1_)
    {
        Utils._requireNotPaused(Constants.PAUSE_PLACE_LIQUIDITY);
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        if (owner == address(0)) owner = msg.sender;
        Liquidate.stabilizeEntryFenced(false);
        Deposit memory d = _planDeposit(s, tick, amount0Max, amount1Max, 0);
        require(d.shares >= minShares, IUniPoolPairCore.UniPoolPairLiquiditySlippage());
        _pull(s.token0.tokenAddress, d.amount0);
        _pull(s.token1.tokenAddress, d.amount1);
        (shares_, amount0_, amount1_) = _commitDeposit(s, tick, d, owner);
        State.emitSync();
    }

    /// @notice {placeLiquidity}'s plan, slippage check and booking for one {UniPoolPairLimitOrder.placeOrders} entry.
    /// @dev The batch has checked the pause bit, run the preamble and pulled the maxima.
    /// @param tick The cell's tick.
    /// @param amount0Max The most token0 the deposit takes.
    /// @param amount1Max The most token1 the deposit takes.
    /// @param minShares The fewest shares to accept.
    /// @param owner The position credited.
    /// @param spot The raw spot the batch read after the entry's preamble.
    /// @return amount0_ The token0 the deposit took.
    /// @return amount1_ The token1 the deposit took.
    function depositInBatch(
        int24 tick,
        uint128 amount0Max,
        uint128 amount1Max,
        uint128 minShares,
        address owner,
        uint256 spot
    ) external returns (uint256 amount0_, uint256 amount1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        Deposit memory d = _planDeposit(s, tick, amount0Max, amount1Max, spot);
        require(d.shares >= minShares, IUniPoolPairCore.UniPoolPairLiquiditySlippage());
        _commitDeposit(s, tick, d, owner);
        (amount0_, amount1_) = (d.amount0, d.amount1);
    }

    /// @notice Books a planned deposit: cell reset, both legs, supply, the owner's position and the events.
    /// @param s The pair's main storage.
    /// @param tick The cell's tick.
    /// @param d The deposit plan.
    /// @param owner The position credited.
    /// @return shares_ The shares minted.
    /// @return amount0_ The token0 booked.
    /// @return amount1_ The token1 booked.
    function _commitDeposit(IUniPoolPairCore.Storage storage s, int24 tick, Deposit memory d, address owner)
        private
        returns (uint128 shares_, uint128 amount0_, uint128 amount1_)
    {
        shares_ = d.shares.toUint128();
        // SAFETY: each pull is at most its uint128 maximum
        // forge-lint: disable-next-line(unsafe-typecast)
        (amount0_, amount1_) = (uint128(d.amount0), uint128(d.amount1));
        FlipCell storage cell = s.flipCell[tick];
        if (d.reset) {
            cell.generation += 1;
            cell.totalShares = 0;
        }
        _book(s, cell, tick, d.leg0, d.amount0, d.norm0);
        _book(s, cell, tick, d.leg1, d.amount1, d.norm1);
        uint256 supply = cell.totalShares;
        cell.totalShares = (supply + d.shares).toUint128();
        uint128 positionShares = _credit(s, cell, owner, tick, shares_);
        if (supply == 0) {
            // a cell without shares holds no idle, and a one-token deposit into it books whole into the pot: idle is 0
            emit IUniPoolPairCore.LiquidityDeposited(
                owner, tick, amount0_, amount1_, shares_, positionShares, cell.generation, cell.totalShares, 0, 0
            );
        } else {
            emit IUniPoolPairCore.LiquidityDeposited(
                owner,
                tick,
                amount0_,
                amount1_,
                shares_,
                positionShares,
                cell.generation,
                cell.totalShares,
                cell.idle0,
                cell.idle1
            );
        }
    }

    /// @notice Redeems `fractionWad` of the actor's position at `tick` as that share of each cell leg.
    /// @param tick The cell's tick.
    /// @param fractionWad The fraction of the position to close, WAD-scaled (nonzero, at most `WAD`).
    /// @param to The recipient of both legs (0 = the actor).
    /// @return amount0_ The token0 paid.
    /// @return amount1_ The token1 paid.
    function closeLiquidity(int24 tick, uint256 fractionWad, address to)
        external
        returns (uint256 amount0_, uint256 amount1_)
    {
        Utils._requireNotPaused(Constants.PAUSE_CLOSE_LIQUIDITY);
        require(fractionWad != 0 && fractionWad <= WAD, IUniPoolPairCore.UniPoolPairInvalidAmount());
        Liquidate.stabilizeEntry();
        (amount0_, amount1_) = _close(tick, fractionWad, to);
        State.emitSync();
    }

    /// @notice {closeLiquidity}'s body for one {UniPoolPairLimitOrderExit.exitOrders} close; the batch pays its legs.
    /// @dev The batch has checked the pause bit and the fraction and run the preamble.
    /// @param tick The cell's tick.
    /// @param fractionWad The fraction of the position to close, WAD-scaled.
    /// @param owed0 The token0 the batch's earlier closes owe and have not paid yet.
    /// @param owed1 The token1 the batch's earlier closes owe and have not paid yet.
    /// @return amount0_ The token0 owed.
    /// @return amount1_ The token1 owed.
    function closeLegsOwed(int24 tick, uint256 fractionWad, uint256 owed0, uint256 owed1)
        external
        returns (uint256 amount0_, uint256 amount1_)
    {
        (amount0_, amount1_) = _redeem(Utils._getMainStorage(), Utils._actor(), tick, fractionWad, owed0, owed1);
    }

    /// @notice Redeems the fraction, all-or-nothing on both sides, and pays both legs.
    /// @param tick The cell's tick.
    /// @param fractionWad The fraction of the position to close, WAD-scaled.
    /// @param to The recipient of both legs (0 = the actor).
    /// @return amount0_ The token0 paid.
    /// @return amount1_ The token1 paid.
    function _close(int24 tick, uint256 fractionWad, address to) private returns (uint256 amount0_, uint256 amount1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        address actor = Utils._actor();
        (amount0_, amount1_) = _redeem(s, actor, tick, fractionWad, 0, 0);
        address recipient = to == address(0) ? actor : to;
        if (amount0_ != 0) s.token0.tokenAddress.safeTransfer(recipient, amount0_);
        if (amount1_ != 0) s.token1.tokenAddress.safeTransfer(recipient, amount1_);
    }

    /// @notice Redeems the fraction, all-or-nothing on both sides, against the payout bases net of what is owed unpaid.
    /// @param s The pair's main storage.
    /// @param actor The position's owner.
    /// @param tick The cell's tick.
    /// @param fractionWad The fraction of the position to close, WAD-scaled.
    /// @param owed0 The token0 owed and not yet paid out of the pair.
    /// @param owed1 The token1 owed and not yet paid out of the pair.
    /// @return amount0_ The token0 owed.
    /// @return amount1_ The token1 owed.
    function _redeem(
        IUniPoolPairCore.Storage storage s,
        address actor,
        int24 tick,
        uint256 fractionWad,
        uint256 owed0,
        uint256 owed1
    ) private returns (uint256 amount0_, uint256 amount1_) {
        FlipCell storage cell = s.flipCell[tick];
        LiquidityPosition storage position = s.liquidityPosition[actor][tick];
        uint256 shares = _liveShares(position, cell);
        require(shares != 0, IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound());
        // round down: the position never redeems more than its fraction, and keeps the exact remainder
        uint256 out = fractionWad == WAD ? shares : shares.fullMulDiv(fractionWad, WAD);
        require(out != 0, IUniPoolPairCore.UniPoolPairInvalidAmount());
        RedeemLegs memory legs = _redeemLegs(s, cell, tick, out);
        (amount0_, amount1_) = (legs.paid0 + legs.idlePart0, legs.paid1 + legs.idlePart1);
        // all-or-nothing on both sides, read before any debit, on the balance the unpaid legs will leave
        require(
            (amount0_ == 0 || Claim._orderEscrowPayoutBaseAfter(s.token0, owed0) >= amount0_)
                && (amount1_ == 0 || Claim._orderEscrowPayoutBaseAfter(s.token1, owed1) >= amount1_),
            IUniPoolPairCore.UniPoolPairInsufficientLiquidity()
        );
        _applyRedemption(s, cell, tick, legs, out == cell.totalShares);
        // SAFETY: `out <= shares <= totalShares`, all uint128
        // forge-lint: disable-next-line(unsafe-typecast)
        uint128 burned = uint128(out);
        cell.totalShares -= burned;
        position.shares -= burned;
        emit IUniPoolPairCore.LiquidityRedeemed(
            actor,
            tick,
            burned,
            position.shares,
            amount0_.toUint128(),
            amount1_.toUint128(),
            cell.totalShares,
            cell.idle0,
            cell.idle1
        );
    }

    /// @notice Moves `shares` of the actor's live shares at `tick` to `to`'s position, then calls `to`'s callback.
    /// @param tick The cell's tick.
    /// @param shares The shares moved (nonzero, at most the actor's live shares).
    /// @param to The position credited (neither zero nor the actor).
    /// @param data Passed through to `to`'s callback.
    function transferLiquidity(int24 tick, uint128 shares, address to, bytes calldata data) external {
        Utils._requireNotPaused(Constants.PAUSE_TRANSFER_LIQUIDITY);
        address actor = Utils._actor();
        require(to != address(0) && to != actor, IUniPoolPairCore.UniPoolPairInvalidTo());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        FlipCell storage cell = s.flipCell[tick];
        LiquidityPosition storage position = s.liquidityPosition[actor][tick];
        uint256 live = _liveShares(position, cell);
        require(live != 0, IUniPoolPairCore.UniPoolPairLiquidityPositionNotFound());
        require(shares != 0 && shares <= live, IUniPoolPairCore.UniPoolPairInvalidAmount());
        position.shares -= shares;
        uint128 toShares = _credit(s, cell, to, tick, shares);
        emit IUniPoolPairCore.LiquidityTransferred(actor, to, tick, shares, position.shares, toShares, cell.generation);
        if (ERC165Checker.supportsInterface(to, type(IUniPoolPairLiquidityTransferCallback).interfaceId)) {
            IUniPoolPairLiquidityTransferCallback(to).uniPoolPairLiquidityTransferCallback(actor, tick, shares, data);
        }
    }

    /// @notice Splits a dead fill's reserved output by norm and re-rests the pot's tranche as the other leg.
    /// @param bucket The filled source dead bucket, before the fill.
    /// @param isToken0Out Whether the filled grid is token0's.
    /// @param tick The filled tick.
    /// @param reservedOutput The fill's reserved output (`makerOutput + makerFee`).
    /// @param fresh Whether the bucket's tag carries {UniPoolPairExecMath.SLOT_FRESH}: the pot is its whole norm.
    /// @return flipped_ The output booked into the cell.
    /// @return kept_ The output the plain members keep.
    function flipOnFill(ExecBucket storage bucket, bool isToken0Out, int24 tick, uint256 reservedOutput, bool fresh)
        public
        returns (uint256 flipped_, uint256 kept_)
    {
        if (fresh) {
            // a FRESH slot's plain norm is zero: the pot's tranche is the whole output, as the split below computes it
            flipped_ = reservedOutput;
        } else {
            uint256 fixedNorm = Slot._liveNorm(bucket, false, true);
            uint256 potNorm = bucket.potNorm;
            // round down both tranches: what neither takes stays in the pair, unreserved
            flipped_ = reservedOutput.fullMulDiv(potNorm, fixedNorm);
            kept_ = reservedOutput.fullMulDiv(fixedNorm - potNorm, fixedNorm);
        }
        if (flipped_ == 0) return (0, kept_);
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        FlipCell storage cell = s.flipCell[tick];
        Leg memory leg = _readPotLeg(s, !isToken0Out, tick);
        uint256 norm = _normFor(s, leg, flipped_);
        _book(s, cell, tick, leg, flipped_, norm);
        uint128 value = flipped_.toUint128();
        emit IUniPoolPairCore.OrderFlipped(tick, isToken0Out, value, norm == 0 ? value : 0, leg.version);
        // a pot booking writes no cell field (its pot rides the destination's ExecBucketUpdated): only idle moves it
        if (norm == 0) _emitCell(tick, cell);
    }

    /// @notice What a deposit would mint and pull, its gates read at `spot`.
    /// @param tick The cell's tick.
    /// @param amount0Max The most token0 to pull.
    /// @param amount1Max The most token1 to pull.
    /// @param spot The raw spot the deposit's preamble leaves.
    /// @return shares_ The shares minted.
    /// @return amount0_ The token0 pulled.
    /// @return amount1_ The token1 pulled.
    function previewLiquidityDeposit(int24 tick, uint128 amount0Max, uint128 amount1Max, uint256 spot)
        external
        view
        returns (uint256 shares_, uint256 amount0_, uint256 amount1_)
    {
        Deposit memory d = _planDeposit(Utils._getMainStorage(), tick, amount0Max, amount1Max, spot);
        (shares_, amount0_, amount1_) = (d.shares, d.amount0, d.amount1);
    }

    /// @notice The legs closing `fractionWad` of `owner`'s position at `tick` redeems, before the payout gate.
    /// @param owner The position's owner.
    /// @param tick The cell's tick.
    /// @param fractionWad The fraction closed, WAD-scaled (nonzero, at most `WAD`).
    /// @return amount0_ The token0 paid.
    /// @return amount1_ The token1 paid.
    function previewLiquidityClose(address owner, int24 tick, uint256 fractionWad)
        external
        view
        returns (uint256 amount0_, uint256 amount1_)
    {
        require(fractionWad != 0 && fractionWad <= WAD, IUniPoolPairCore.UniPoolPairInvalidAmount());
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        FlipCell storage cell = s.flipCell[tick];
        uint256 shares = _liveShares(s.liquidityPosition[owner][tick], cell);
        uint256 out = fractionWad == WAD ? shares : shares.fullMulDiv(fractionWad, WAD);
        if (out == 0) return (0, 0);
        RedeemLegs memory legs = _redeemLegs(s, cell, tick, out);
        (amount0_, amount1_) = (legs.paid0 + legs.idlePart0, legs.paid1 + legs.idlePart1);
    }

    /// @notice Plans a deposit: one token into an empty or one-sided cell, both in ratio into a two-sided one.
    /// @param s The pair's main storage.
    /// @param tick The cell's tick.
    /// @param amount0Max The most token0 to pull.
    /// @param amount1Max The most token1 to pull.
    /// @param spot The raw spot a batch read, or 0: the gate reads it after the plan's own checks.
    /// @return d_ The deposit plan.
    function _planDeposit(
        IUniPoolPairCore.Storage storage s,
        int24 tick,
        uint256 amount0Max,
        uint256 amount1Max,
        uint256 spot
    ) private view returns (Deposit memory d_) {
        d_.spot = spot;
        TickGrid grid = s.tickGrid;
        require(TickMath._storable(tick, grid), IUniPoolPairCore.UniPoolPairInvalidTick());
        FlipCell storage cell = s.flipCell[tick];
        uint256 supply = cell.totalShares;
        // a cell without shares holds nothing: the last redeemer takes every leg whole
        if (supply != 0) {
            d_.leg0 = _readLeg(s, cell, true, tick);
            d_.leg1 = _readLeg(s, cell, false, tick);
        }
        if (d_.leg0.value != 0 && d_.leg1.value != 0) {
            _requireJoinWindow(s, d_, tick, grid);
            _planJoin(s, d_, supply, amount0Max, amount1Max);
        } else {
            _planSingle(s, tick, supply, amount0Max, amount1Max, d_, grid);
        }
        // the cell's supply is uint128: refused in the plan, so the preview refuses the mint the booking would
        require(
            d_.shares != 0 && d_.shares <= type(uint128).max - (d_.reset ? 0 : supply),
            IUniPoolPairCore.UniPoolPairInvalidAmount()
        );
    }

    /// @notice Refuses a join whose crossed leg is a tick deep in a wall a taker can fill; else that leg books idle.
    /// @param s The pair's main storage.
    /// @param d The deposit plan, legs read; past the window its crossed leg is marked to book idle.
    /// @param tick The cell's tick.
    /// @param grid The pair's tick grid.
    function _requireJoinWindow(IUniPoolPairCore.Storage storage s, Deposit memory d, int24 tick, TickGrid grid)
        private
        view
    {
        uint256 spot = d.spot != 0 ? d.spot : PriceEma._spotPriceWad(s);
        // the grid's lowest tick has no tick below, and the spot can sit under the grid: there its own `B` bounds the
        // window, so a spot below it still crosses the token0 leg
        if (
            TickMath._calcPriceAtTick(tick == TickMath._minTick(grid) ? tick : tick - 1, grid) < spot
                && spot < TickMath._calcPriceAtTick(tick + 1, grid)
        ) return;
        uint256 b = TickMath._calcPriceAtTick(tick, grid);
        // a tick from `B` exactly one leg is past the spot; `crossed` aliases that leg of the plan
        Leg memory crossed = LimitOrder._isTraversedAt(true, b, spot) ? d.leg0 : d.leg1;
        if (crossed.potNorm != 0) {
            TokenStorage storage side = crossed.isToken0 ? s.token0 : s.token1;
            ExecBucket storage bucket = side.execTickDead[Ticks._calcTickId(tick, crossed.version)];
            // the sweep's valueless wall: worth under one raw unit of the other token at `B`, no taker can fill it
            require(
                Sweep._outToIn(
                    crossed.isToken0,
                    ExecMath._bucketResting(Slot._liveNorm(bucket, false, true), crossed.factor),
                    b,
                    s.precision0,
                    s.precision1
                ) == 0,
                IUniPoolPairCore.UniPoolPairOrderWouldCross()
            );
        }
        // idle never rests, so the join adds nothing a taker could fill below its market value
        crossed.keepIdle = true;
    }

    /// @notice Plans a join of a two-sided cell: both tokens in the cell's ratio, up to the two maximums.
    /// @param s The pair's main storage.
    /// @param d The deposit plan, legs read; its pulls, norms and shares are filled in.
    /// @param supply The cell's supply.
    /// @param amount0Max The most token0 to pull.
    /// @param amount1Max The most token1 to pull.
    function _planJoin(
        IUniPoolPairCore.Storage storage s,
        Deposit memory d,
        uint256 supply,
        uint256 amount0Max,
        uint256 amount1Max
    ) private view {
        _requireJoinable(d.leg0);
        _requireJoinable(d.leg1);
        // round down the shares, up the amounts they need: a joiner never dilutes the cell. The target is what each
        // maximum's credit covers, so its pulls fit under the maximums and no leg pays for shares it does not mint
        uint256 target = FixedPointMathLib.min(
            _creditOf(d.leg0, amount0Max, _normFor(s, d.leg0, amount0Max)).fullMulDiv(supply, d.leg0.value),
            _creditOf(d.leg1, amount1Max, _normFor(s, d.leg1, amount1Max)).fullMulDiv(supply, d.leg1.value)
        );
        uint256 credit0;
        uint256 credit1;
        (d.amount0, d.norm0, credit0) = _pullFor(s, d.leg0, target.fullMulDivUp(d.leg0.value, supply), amount0Max);
        (d.amount1, d.norm1, credit1) = _pullFor(s, d.leg1, target.fullMulDivUp(d.leg1.value, supply), amount1Max);
        d.shares =
            FixedPointMathLib.min(credit0.fullMulDiv(supply, d.leg0.value), credit1.fullMulDiv(supply, d.leg1.value));
    }

    /// @notice Plans a one-token deposit into an empty, valueless or same-token cell, behind {placeOrder}'s gates; a
    /// cell with shares takes only what the shares it mints cost.
    /// @param s The pair's main storage.
    /// @param tick The cell's tick.
    /// @param supply The cell's supply.
    /// @param amount0Max The token0 offered.
    /// @param amount1Max The token1 offered.
    /// @param d The deposit plan, legs read when the cell has shares; its pull, norm and shares are filled in.
    /// @param grid The pair's tick grid.
    function _planSingle(
        IUniPoolPairCore.Storage storage s,
        int24 tick,
        uint256 supply,
        uint256 amount0Max,
        uint256 amount1Max,
        Deposit memory d,
        TickGrid grid
    ) private view {
        bool empty = d.leg0.value == 0 && d.leg1.value == 0;
        // a valueless cell with shares outstanding starts a new generation: its old shares hold nothing
        d.reset = empty && supply != 0;
        bool isToken0 = empty ? amount1Max == 0 : d.leg0.value != 0;
        uint256 amount = isToken0 ? amount0Max : amount1Max;
        require(!empty || (amount0Max == 0) != (amount1Max == 0), IUniPoolPairCore.UniPoolPairInvalidAmount());
        _requireRestable(s, isToken0, tick, amount, grid, d.spot);
        // a cell without shares holds no idle and mints off the credit alone: only the pot leg is read
        if (supply == 0) {
            if (isToken0) d.leg0 = _readPotLeg(s, true, tick);
            else d.leg1 = _readPotLeg(s, false, tick);
        }
        Leg memory leg = isToken0 ? d.leg0 : d.leg1;
        _requireJoinable(leg);
        uint256 norm;
        if (empty) {
            norm = _normFor(s, leg, amount);
            d.shares = _creditOf(leg, amount, norm) * (isToken0 ? s.precision0 : s.precision1);
        } else {
            (amount, norm, d.shares) = _planOneSidedJoin(s, leg, supply, amount);
        }
        if (isToken0) (d.amount0, d.norm0) = (amount, norm);
        else (d.amount1, d.norm1) = (amount, norm);
    }

    /// @notice A one-token join of a cell with shares: the shares the offer buys, and the smallest pull that covers
    /// them.
    /// @param s The pair's main storage.
    /// @param leg The cell's valued leg.
    /// @param supply The cell's supply.
    /// @param amountMax The token offered.
    /// @return amount_ The pull.
    /// @return norm_ The pot norm it books (0 when it parks in idle).
    /// @return shares_ The shares minted.
    function _planOneSidedJoin(IUniPoolPairCore.Storage storage s, Leg memory leg, uint256 supply, uint256 amountMax)
        private
        view
        returns (uint256 amount_, uint256 norm_, uint256 shares_)
    {
        // round down the shares, up the pull they need, as {_planJoin} does: the offer's remainder under one share
        // price stays with the caller, so no deposit pays the holders for shares it does not mint
        uint256 target = _creditOf(leg, amountMax, _normFor(s, leg, amountMax)).fullMulDiv(supply, leg.value);
        uint256 credit;
        (amount_, norm_, credit) = _pullFor(s, leg, target.fullMulDivUp(leg.value, supply), amountMax);
        shares_ = credit.fullMulDiv(supply, leg.value);
    }

    /// @notice The smallest pull, at most `amountMax`, whose credit covers `needed`.
    /// @param s The pair's main storage.
    /// @param leg The leg booked into.
    /// @param needed The value the leg must gain.
    /// @param amountMax The most the caller offers.
    /// @return amount_ The pull.
    /// @return norm_ The pot norm it books (0 when it parks in idle).
    /// @return credit_ The value the leg gains.
    function _pullFor(IUniPoolPairCore.Storage storage s, Leg memory leg, uint256 needed, uint256 amountMax)
        private
        view
        returns (uint256 amount_, uint256 norm_, uint256 credit_)
    {
        amount_ = needed;
        norm_ = _normFor(s, leg, amount_);
        credit_ = _creditOf(leg, amount_, norm_);
        // a booking's two floors lose at most one raw unit
        if (credit_ < needed && amount_ < amountMax) {
            amount_ += 1;
            norm_ = _normFor(s, leg, amount_);
            credit_ = _creditOf(leg, amount_, norm_);
        }
    }

    /// @notice The pot norm `amount` books on `leg`; 0 parks it in idle: a crossed join leg or a sub-minimum opening.
    /// @param s The pair's main storage.
    /// @param leg The leg booked into.
    /// @param amount The raw amount booked.
    /// @return norm_ The pot norm booked (0 = idle).
    function _normFor(IUniPoolPairCore.Storage storage s, Leg memory leg, uint256 amount)
        private
        view
        returns (uint256 norm_)
    {
        if (leg.keepIdle) return 0;
        // round down: the pot never rests above what entered
        norm_ = ExecMath._normalize(amount, leg.factor);
        if (leg.potNorm == 0 && amount < LimitOrder._minTokenAmount(s, leg.isToken0)) norm_ = 0;
    }

    /// @notice {placeOrder}'s gates: the minimum, a nonzero output at `B`, and `B` on the resting side of the spot.
    /// @param s The pair's main storage.
    /// @param isToken0 Whether the deposit is token0.
    /// @param tick The cell's tick.
    /// @param amount The raw amount deposited.
    /// @param grid The pair's tick grid.
    /// @param spot The raw spot its batch read, or 0 to read it here.
    function _requireRestable(
        IUniPoolPairCore.Storage storage s,
        bool isToken0,
        int24 tick,
        uint256 amount,
        TickGrid grid,
        uint256 spot
    ) private view {
        require(amount >= LimitOrder._minTokenAmount(s, isToken0), IUniPoolPairCore.UniPoolPairOrderBelowMinimum());
        uint256 b = TickMath._calcPriceAtTick(tick, grid);
        require(
            Sweep._outToIn(isToken0, amount, b, s.precision0, s.precision1) != 0,
            IUniPoolPairCore.UniPoolPairOrderOutputZero()
        );
        require(
            !LimitOrder._isTraversedAt(isToken0, b, spot != 0 ? spot : PriceEma._spotPriceWad(s)),
            IUniPoolPairCore.UniPoolPairOrderWouldCross()
        );
    }

    /// @notice Reverts when a deposit would join `leg` below the entry floor, where a dust fill could mass-close it.
    /// @param leg The leg booked into.
    function _requireJoinable(Leg memory leg) private pure {
        // the sweep's fill clamp keeps every live factor above the floor: this never fires
        require(leg.factor >= ExecMath.MIN_ENTRY_FACTOR, IUniPoolPairCore.UniPoolPairOrderTickExhausted());
    }

    /// @notice The value `leg` gains from booking `amount` as `norm`.
    /// @param leg The leg booked into.
    /// @param amount The raw amount booked.
    /// @param norm The pot norm booked (0 = idle).
    /// @return credit_ The leg's value increase.
    function _creditOf(Leg memory leg, uint256 amount, uint256 norm) private pure returns (uint256 credit_) {
        if (norm == 0) return amount;
        // round down twice: the credit never exceeds the resting the booked norm adds
        credit_ = ExecMath._bucketResting(norm, leg.factor);
    }

    /// @notice Reads one cell leg and the factor a booking into it would use.
    /// @param s The pair's main storage.
    /// @param cell The tick's cell.
    /// @param isToken0 Whether the leg is token0's.
    /// @param tick The cell's tick.
    /// @return leg_ The leg.
    function _readLeg(IUniPoolPairCore.Storage storage s, FlipCell storage cell, bool isToken0, int24 tick)
        private
        view
        returns (Leg memory leg_)
    {
        leg_ = _readPotLeg(s, isToken0, tick);
        // round up: a deposit is priced against at least the cell's value, never diluting its holders
        if (!leg_.freshOpen) leg_.value = leg_.potNorm.fullMulDivUp(leg_.factor, RAY);
        leg_.value += isToken0 ? cell.idle0 : cell.idle1;
    }

    /// @notice Reads one cell leg's pot and the factor a booking into it would use, its `value` left 0.
    /// @param s The pair's main storage.
    /// @param isToken0 Whether the leg is token0's.
    /// @param tick The cell's tick.
    /// @return leg_ The leg, its `value` 0.
    function _readPotLeg(IUniPoolPairCore.Storage storage s, bool isToken0, int24 tick)
        private
        view
        returns (Leg memory leg_)
    {
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        leg_.isToken0 = isToken0;
        (leg_.version, leg_.tag) = ExecVersions._read(side, tick, false);
        // an untagged slot registered nothing at its version, a drained one holds no member nor pot: both open at RAY
        if (leg_.tag == 0 || leg_.tag & ExecMath.SLOT_DRAINED != 0) {
            (leg_.freshOpen, leg_.factor) = (true, RAY);
            return leg_;
        }
        ExecBucket storage bucket = side.execTickDead[Ticks._calcTickId(tick, leg_.version)];
        if (leg_.tag & ExecMath.SLOT_POT != 0) leg_.potNorm = bucket.potNorm;
        if (leg_.tag & ExecMath.SLOT_FRESH != 0) (leg_.freshOpen, leg_.factor) = (leg_.potNorm == 0, RAY);
        else if (leg_.potNorm == 0 && bucket.count == 0) (leg_.freshOpen, leg_.factor) = (true, RAY);
        else leg_.factor = bucket.remainingFactor;
    }

    /// @notice Books `amount` into the leg's pot, or its idle when `norm` is 0, with its custody in `orderBalance`.
    /// @param s The pair's main storage.
    /// @param cell The tick's cell.
    /// @param tick The cell's tick.
    /// @param leg The leg, as read before the booking.
    /// @param amount The raw amount booked.
    /// @param norm The pot norm booked (0 = idle).
    function _book(
        IUniPoolPairCore.Storage storage s,
        FlipCell storage cell,
        int24 tick,
        Leg memory leg,
        uint256 amount,
        uint256 norm
    ) private {
        if (amount == 0) return;
        TokenStorage storage side = leg.isToken0 ? s.token0 : s.token1;
        side.orderBalance = (uint256(side.orderBalance) + amount).toUint128();
        if (norm == 0) {
            if (leg.isToken0) cell.idle0 = (uint256(cell.idle0) + amount).toUint128();
            else cell.idle1 = (uint256(cell.idle1) + amount).toUint128();
            return;
        }
        TickId id = Ticks._calcTickId(tick, leg.version);
        ExecBucket storage bucket = side.execTickDead[id];
        // an untagged or drained slot opens FRESH and a FRESH one stays so: at RAY the norm booked is `amount`, so the
        // custody stays the pot norm, and the factor, scale and custody words are left to the tag
        bool fresh = leg.tag == 0 || leg.tag & (ExecMath.SLOT_DRAINED | ExecMath.SLOT_FRESH) != 0;
        if (!fresh && leg.freshOpen) bucket.remainingFactor = leg.factor.toUint128();
        // `leg.potNorm` is this transaction's read of the same slot, and no fill (so no rescale) runs in between
        uint256 potNorm = leg.potNorm + norm;
        bucket.potNorm = potNorm;
        if (fresh) {
            Slot._assertLiveSlot(bucket);
            // a drained slot's stale accumulator and plain norm are zeroed, unless it drained FRESH: both are zero
            if (leg.tag == ExecMath.SLOT_DRAINED) Slot._clearDrained(bucket);
        } else {
            Slot._joinPot(bucket, amount);
        }
        uint8 tag = ExecMath.SLOT_OPEN | ExecMath.SLOT_POT | (fresh ? ExecMath.SLOT_FRESH : 0);
        if (leg.tag != tag) ExecVersions._setTag(side, tick, false, tag);
        side.execBitmap.set(Utils._calcBitmapIndex(tick));
        if (fresh) _emitFreshPot(id, leg.isToken0, potNorm);
        else State.emitExecBucket(id, leg.isToken0, false, bucket);
    }

    /// @notice The compact snapshot of a FRESH slot ({IUniPoolPairCore.ExecBucketPotUpdated}).
    /// @param id The slot's tick id.
    /// @param isToken0 Whether the slot is token0's.
    /// @param potNorm The slot's pot norm.
    function _emitFreshPot(TickId id, bool isToken0, uint256 potNorm) private {
        emit IUniPoolPairCore.ExecBucketPotUpdated(id, isToken0, potNorm);
    }

    /// @notice Removes a redemption's legs from both pots and both idle legs, custody included.
    /// @param s The pair's main storage.
    /// @param cell The tick's cell.
    /// @param tick The cell's tick.
    /// @param legs The redemption's legs.
    /// @param last Whether the redemption burns the whole supply.
    function _applyRedemption(
        IUniPoolPairCore.Storage storage s,
        FlipCell storage cell,
        int24 tick,
        RedeemLegs memory legs,
        bool last
    ) private {
        _redeemPotLeg(s, cell, true, tick, legs.potDelta0, last);
        _redeemPotLeg(s, cell, false, tick, legs.potDelta1, last);
        // SAFETY: each idle part is a floored fraction of its uint128 leg
        if (legs.idlePart0 != 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            cell.idle0 -= uint128(legs.idlePart0);
            s.token0.orderBalance = uint128(uint256(s.token0.orderBalance).zeroFloorSub(legs.idlePart0));
        }
        if (legs.idlePart1 != 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            cell.idle1 -= uint128(legs.idlePart1);
            s.token1.orderBalance = uint128(uint256(s.token1.orderBalance).zeroFloorSub(legs.idlePart1));
        }
    }

    /// @notice The legs `shares` of the cell redeem: each pot's norm and idle floored to `shares/S`.
    /// @param s The pair's main storage.
    /// @param cell The tick's cell.
    /// @param tick The cell's tick.
    /// @param shares The shares redeemed (at most the supply).
    /// @return legs_ The redemption's legs.
    function _redeemLegs(IUniPoolPairCore.Storage storage s, FlipCell storage cell, int24 tick, uint256 shares)
        private
        view
        returns (RedeemLegs memory legs_)
    {
        uint256 supply = cell.totalShares;
        (legs_.potDelta0, legs_.paid0) = _potLeg(s.token0, tick, shares, supply);
        (legs_.potDelta1, legs_.paid1) = _potLeg(s.token1, tick, shares, supply);
        // round down: the last redeemer, `shares == S`, takes the whole of each leg
        legs_.idlePart0 = uint256(cell.idle0).fullMulDiv(shares, supply);
        legs_.idlePart1 = uint256(cell.idle1).fullMulDiv(shares, supply);
    }

    /// @notice One side's pot redemption: the norm removed and the value it pays.
    /// @param side The leg's token side.
    /// @param tick The cell's tick.
    /// @param shares The shares redeemed.
    /// @param supply The cell's supply before the redemption.
    /// @return delta_ The pot norm removed.
    /// @return paid_ The value paid.
    function _potLeg(TokenStorage storage side, int24 tick, uint256 shares, uint256 supply)
        private
        view
        returns (uint256 delta_, uint256 paid_)
    {
        (uint232 version, uint8 tag) = ExecVersions._read(side, tick, false);
        if (tag & ExecMath.SLOT_POT == 0) return (0, 0);
        ExecBucket storage bucket = side.execTickDead[Ticks._calcTickId(tick, version)];
        uint256 norm = bucket.potNorm;
        if (norm == 0) return (0, 0);
        // round down twice: norm first, then its resting
        delta_ = norm.fullMulDiv(shares, supply);
        paid_ = ExecMath._bucketResting(delta_, tag & ExecMath.SLOT_FRESH != 0 ? RAY : bucket.remainingFactor);
    }

    /// @notice Removes a redeemed pot norm and its custody; a residual under the minimum moves to idle.
    /// @param s The pair's main storage.
    /// @param cell The tick's cell.
    /// @param isToken0 Whether the leg is token0's.
    /// @param tick The cell's tick.
    /// @param potDelta The pot norm removed.
    /// @param last Whether this redemption burns the whole supply.
    function _redeemPotLeg(
        IUniPoolPairCore.Storage storage s,
        FlipCell storage cell,
        bool isToken0,
        int24 tick,
        uint256 potDelta,
        bool last
    ) private {
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        (uint232 version, uint8 tag) = ExecVersions._read(side, tick, false);
        if (tag & ExecMath.SLOT_POT == 0) return;
        ExecBucket storage bucket = side.execTickDead[Ticks._calcTickId(tick, version)];
        uint256 potNorm = bucket.potNorm;
        if (potNorm == 0 || (potDelta == 0 && !last)) return;
        uint256 normRemoved = last ? potNorm : potDelta;
        bool fresh = tag & ExecMath.SLOT_FRESH != 0;
        // round down: the custody freed is the resting the norm leaves, at least what the redeemer is paid
        uint256 custodyRemoved = ExecMath._bucketResting(normRemoved, fresh ? RAY : bucket.remainingFactor);
        side.orderBalance = uint128(uint256(side.orderBalance).zeroFloorSub(custodyRemoved));
        if (potNorm != normRemoved) {
            // round down: a floored flush never lets a later idle redeemer over-claim
            uint256 flushed = ExecMath._bucketResting(potNorm - normRemoved, fresh ? RAY : bucket.remainingFactor);
            if (flushed < LimitOrder._minTokenAmount(s, isToken0)) {
                if (isToken0) cell.idle0 = (uint256(cell.idle0) + flushed).toUint128();
                else cell.idle1 = (uint256(cell.idle1) + flushed).toUint128();
                custodyRemoved += flushed;
                normRemoved = potNorm;
            }
        }
        // a FRESH slot's custody is its pot norm: at RAY the custody freed is the norm removed exactly
        if (fresh) Slot._assertLiveSlot(bucket);
        else Slot._leavePot(bucket, custodyRemoved);
        bucket.potNorm = potNorm - normRemoved;
        // an emptied memberless bucket resets whole: its norm dust must not reopen at RAY as phantom resting
        if (potNorm == normRemoved && (fresh || bucket.count == 0)) {
            _resetBucket(s, side, isToken0, tick, bucket, fresh);
        }
        TickId id = Ticks._calcTickId(tick, version);
        if (fresh) _emitFreshPot(id, isToken0, potNorm - normRemoved);
        else State.emitExecBucket(id, isToken0, false, bucket);
    }

    /// @notice Resets an emptied memberless dead bucket, releases its residue and clears an idle tick's bitmap bit.
    /// @param s The pair's main storage.
    /// @param side The bucket's token side.
    /// @param isToken0 Whether the side is token0's.
    /// @param tick The cell's tick.
    /// @param bucket The emptied bucket.
    /// @param fresh Whether its tag carries {UniPoolPairExecMath.SLOT_FRESH}: the tag zeroes its factor, nothing rests.
    function _resetBucket(
        IUniPoolPairCore.Storage storage s,
        TokenStorage storage side,
        bool isToken0,
        int24 tick,
        ExecBucket storage bucket,
        bool fresh
    ) private {
        if (!fresh) {
            // a dead bucket: the lent leg's norms are zero by construction
            bucket.remainingFactor = 0;
            Slot._clearNorm(bucket, false);
            Slot._releaseResidue(side, isToken0 ? s.token1 : s.token0, bucket, false);
            if (LimitOrderExit._tickHasNoResting(side, tick)) side.execBitmap.unset(Utils._calcBitmapIndex(tick));
            return;
        }
        // a FRESH slot has no member and its pot is now zero: the tick rests nothing unless its lent sub-bucket does
        (uint232 lentVersion,) = ExecVersions._read(side, tick, true);
        if (side.execTick[Ticks._calcTickId(tick, lentVersion)].count == 0) {
            side.execBitmap.unset(Utils._calcBitmapIndex(tick));
        }
    }

    /// @notice Credits `owner`'s position with `shares` of the cell's generation, overwriting an older one's.
    /// @param s The pair's main storage.
    /// @param cell The tick's cell.
    /// @param owner The position credited.
    /// @param tick The cell's tick.
    /// @param shares The shares credited.
    /// @return positionShares_ The position's shares after the credit.
    function _credit(
        IUniPoolPairCore.Storage storage s,
        FlipCell storage cell,
        address owner,
        int24 tick,
        uint128 shares
    ) private returns (uint128 positionShares_) {
        LiquidityPosition storage position = s.liquidityPosition[owner][tick];
        if (position.generation != cell.generation) {
            position.generation = cell.generation;
            position.shares = shares;
        } else {
            position.shares += shares;
        }
        positionShares_ = position.shares;
    }

    /// @notice The position's shares, zero when the cell's generation moved past them.
    /// @param position The position.
    /// @param cell The position's cell.
    /// @return shares_ The live shares.
    function _liveShares(LiquidityPosition storage position, FlipCell storage cell)
        private
        view
        returns (uint256 shares_)
    {
        if (position.generation == cell.generation) shares_ = position.shares;
    }

    /// @notice Pulls exactly `amount` of `token` from the caller.
    /// @param token The token pulled.
    /// @param amount The amount pulled (0 pulls nothing).
    function _pull(IERC20 token, uint256 amount) private {
        if (amount == 0) return;
        uint256 balance = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        require(Utils._receivedExactly(token, balance, amount), IUniPoolPairCore.UniPoolPairInsufficientPayment());
    }

    /// @notice The cell's replay snapshot.
    /// @param tick The cell's tick.
    /// @param cell The tick's cell.
    function _emitCell(int24 tick, FlipCell storage cell) private {
        emit IUniPoolPairCore.FlipCellUpdated(tick, cell.totalShares, cell.idle0, cell.idle1, cell.generation);
    }
}
