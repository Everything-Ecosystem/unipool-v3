// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LiquidationResult, LoanId, LoanInfo, TickData } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { CurveRampHandler } from "../utils/CurveMatrix.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { IMintableToken } from "../utils/MatrixReach.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import {
    LoanTickKey,
    UniPoolPairInvariantHandler,
    UniPoolPairStatefulInvariantsBase
} from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

struct LiquidationTally {
    uint256 ticks0;
    uint256 ticks1;
    uint256 positions;
    uint256 lentTicks;
    uint256 pausedTicks;
    uint256 rampTicks;
    uint256 restedTicks;
    uint256 deadLoans;
    uint256 transferredLoans;
    uint256 movedLoans;
}

struct LiquidationRest {
    bool isSet;
    bool isCell;
    int24 tick;
    uint256 orderId;
}

abstract contract LiquidationCascadeActions is UniPoolPairInvariantHandler {
    using FixedPointMathLib for uint256;

    uint256 internal constant LIQUIDATION_SHOCK_DEPTH = 6;
    uint256 internal constant LIQUIDATION_DEEP_BUDGET = 400;

    IUniPoolFactory internal _liquidationFactory;
    address internal _liquidationAdmin;
    CurveRampHandler internal _liquidationRamps;
    LiquidationTally internal _liquidationCounted;
    mapping(bytes32 => bool) internal _liquidationTickCounted;
    mapping(bytes32 => LiquidationRest) internal _liquidationRests;
    mapping(uint256 => bool) internal _liquidationLoanSeen;
    mapping(uint256 => int24) internal _liquidationLoanBirthTick;
    bool internal _liquidationRampAtLastCensus;

    uint256 public liquidationShocks;
    uint256 public liquidationDeepPasses;
    uint256 public liquidationDeepestPass;
    uint256 public liquidationPauses;
    uint256 public liquidationRampsStarted;
    uint256 public liquidationRestsPlaced;
    uint256 public liquidationProbes;
    uint256 public liquidationParkedProbes;
    uint256 public liquidationTicksProbed;

    function priceShock(bool isToken0, uint256 depthSeed) external {
        _liquidationCensus();
        if (_liquidationPaused(PairConstants.PAUSE_SWAP)) return;
        (bool priced,) = _trySpotTick();
        if (!priced) return;
        (bool found, int24 target) = liquidationTargetTick(isToken0, bound(depthSeed, 1, LIQUIDATION_SHOCK_DEPTH));
        if (!found) return;
        if (_driveLoanTickPast(pairViews, IMintableToken(address(isToken0 ? token1 : token0)), isToken0, target, 1)) {
            ++liquidationShocks;
        }
        vm.warp(vm.getBlockTimestamp() + 2 * uint256(pairViews.getPriceDecay()) + 1);
        pairViews.updateState();
        _liquidationSettle();
    }

    function liquidateDeep(uint256 iterSeed) external {
        _liquidationCensus();
        LiquidationResult memory pass = pairViews.liquidate(bound(iterSeed, 26, LIQUIDATION_DEEP_BUDGET));
        uint256 settled = pass.liquidatedTicks0 + pass.liquidatedTicks1;
        assertEq(_liquidationCensus(), settled, "the pass and the booked loan ticks disagree on the ticks liquidated");
        if (settled != 0) ++liquidationDeepPasses;
        liquidationDeepestPass = FixedPointMathLib.max(liquidationDeepestPass, settled);
        _liquidationProbeAndCount();
        _snap();
    }

    function pauseDoors(uint256 maskSeed) external {
        _liquidationCensus();
        vm.prank(_liquidationAdmin);
        _liquidationFactory.pause(liquidationPauseFlags(maskSeed), _liquidationPairs());
        ++liquidationPauses;
        _liquidationSettle();
    }

    function unpauseDoors() external {
        _liquidationCensus();
        uint64 mask = pairViews.getPausedMask();
        if (mask == 0) return;
        vm.prank(_liquidationAdmin);
        _liquidationFactory.unpause(mask, _liquidationPairs());
        _liquidationSettle();
    }

    function rampCurve(uint256 annSeed, uint256 gammaSeed, uint256 durationSeed) external {
        _liquidationCensus();
        _liquidationRamps.rampAGamma(annSeed, gammaSeed, durationSeed);
        ++liquidationRampsStarted;
        _liquidationSettle();
    }

    function stopCurveRamp(uint256 secondsSeed) external {
        _liquidationCensus();
        _liquidationRamps.stopRampAGamma(secondsSeed);
        _liquidationSettle();
    }

    function restOnALoanTick(uint256 loanSeed, bool asCell, bool wantsLent, uint256 amountSeed) external {
        _liquidationCensus();
        (bool found, LoanTickKey memory key) = _liquidationPickLiveTick(loanSeed);
        if (!found) return;
        (bool onGrid, int24 tick) = _liquidationGridTick(key);
        if (!onGrid) return;
        if (asCell) _liquidationRestCell(key, tick, amountSeed);
        else _liquidationRestOrder(key, tick, wantsLent, amountSeed);
        _liquidationSettle();
    }

    function transferOrderToDelegateWhileOpen(uint256 orderSeed) external {
        if (_liquidationPaused(PairConstants.PAUSE_TRANSFER_ORDER)) return;
        this.transferOrderToDelegate(orderSeed);
    }

    function transferOrderDelegatedWhileOpen(uint256 orderSeed) external {
        if (_liquidationPaused(PairConstants.PAUSE_TRANSFER_ORDER | PairConstants.PAUSE_EXECUTE_FOR)) return;
        this.transferOrderDelegated(orderSeed);
    }

    function transferLiquidityPositionWhileOpen(uint256 fromSeed, uint256 toSeed, uint256 cellSeed, uint256 amountSeed)
        external
    {
        if (_liquidationPaused(PairConstants.PAUSE_TRANSFER_LIQUIDITY | PairConstants.PAUSE_EXECUTE_FOR)) return;
        this.transferLiquidityPosition(fromSeed, toSeed, cellSeed, amountSeed);
    }

    function distributeFeesWhileOpen(uint256 seed) external {
        if (_liquidationPaused(PairConstants.PAUSE_DISTRIBUTE_PROTOCOL_FEES)) return;
        this.distributeFees(seed);
    }

    function crashPastTheLowestLoanWhileOpen(bool isToken0) external {
        if (_liquidationPaused(PairConstants.PAUSE_SWAP)) return;
        this.crashPastTheLowestLoan(isToken0);
    }

    function assertAFullLiquidationLeavesNoTickDue() external returns (bool parked_, uint256 probed_) {
        (parked_, probed_) = _liquidationProbe();
    }

    function liquidationTally() public view returns (LiquidationTally memory tally_) {
        tally_ = _liquidationCounted;
        _liquidationAddPending(tally_);
        _liquidationAddDeadLoans(address(this), tally_);
        _liquidationAddDeadLoans(delegateOwner, tally_);
    }

    function liquidationTargetTick(bool isToken0, uint256 depth) public view returns (bool found_, int24 tick_) {
        int256 floor = type(int256).min;
        for (uint256 rung; rung < depth; ++rung) {
            (bool any, int24 next) = _liquidationLowestLiveTickAbove(isToken0, floor);
            if (!any) break;
            (found_, tick_, floor) = (true, next, next);
        }
    }

    function liquidationThreshold(bool isToken0) public view returns (bool priced_, int24 tick_) {
        try pair.spotWadUp() returns (uint256 spot) {
            (uint256 priceBuy, uint256 priceSell) = pairViews.getPriceBand();
            uint256 price = isToken0
                ? WAD.fullMulDivUp(WAD, FixedPointMathLib.max(priceBuy, spot))
                : FixedPointMathLib.min(priceSell, spot);
            tick_ = pairViews.calcTickAtPrice(
                price, isToken0 ? pairViews.getInterestMultiplier0() : pairViews.getInterestMultiplier1(), RAY, false
            );
            priced_ = true;
        } catch (bytes memory err) {
            _liquidationAdmit(err, CryptoSwapMath.CryptoSwapInvalidInput.selector);
        }
    }

    function liquidationPauseFlags(uint256 maskSeed) public pure returns (uint64 flags_) {
        uint256 kind = maskSeed % 4;
        if (kind == 0) flags_ = uint64(1) << uint64((maskSeed >> 2) % 31);
        else if (kind == 1) flags_ = PairConstants.PAUSE_ENTRY;
        else if (kind == 2) flags_ = PairConstants.PAUSE_EXIT;
        else flags_ = uint64(maskSeed >> 2);
        flags_ &= ~PairConstants.PAUSE_LIQUIDATION_GROUP;
        if (flags_ == 0) flags_ = PairConstants.PAUSE_SWAP;
    }

    function _initLiquidationCascade(IUniPoolFactory factory, address admin) internal {
        _liquidationFactory = factory;
        _liquidationAdmin = admin;
        _liquidationRamps = new CurveRampHandler(factory, pairViews, admin);
    }

    function _liquidationSettle() internal {
        if (_liquidationCensus() != 0) _liquidationProbeAndCount();
        _snap();
    }

    function _liquidationProbeAndCount() internal {
        (bool parked, uint256 probed) = _liquidationProbe();
        ++liquidationProbes;
        if (parked) ++liquidationParkedProbes;
        liquidationTicksProbed += probed;
    }

    function _liquidationProbe() internal returns (bool parked_, uint256 probed_) {
        uint256 snapshot = vm.snapshotState();
        LiquidationResult memory full = pairViews.liquidate(type(uint256).max);
        parked_ = full.parked0 || full.parked1;
        probed_ = _liquidationAssertDrainedOrParked(full);
        pairViews.updateState();
        _liquidationAssertQuoted(true);
        _liquidationAssertQuoted(false);
        _liquidationAssertFixedPoint(full);
        vm.revertToStateAndDelete(snapshot);
    }

    function _liquidationAssertFixedPoint(LiquidationResult memory full) internal {
        LiquidationResult memory pass = pairViews.liquidate(type(uint256).max);
        if (!full.parked0) {
            assertEq(pass.liquidatedTicks0, 0, "a full liquidation left token0 ticks due on a side it did not park");
        }
        if (!full.parked1) {
            assertEq(pass.liquidatedTicks1, 0, "a full liquidation left token1 ticks due on a side it did not park");
        }
        uint256 passes;
        while (pass.liquidatedTicks0 + pass.liquidatedTicks1 != 0) {
            assertLt(passes++, loanTicks.length, "full liquidations settled more ticks than the pair has loan ticks");
            pass = pairViews.liquidate(type(uint256).max);
        }
        _liquidationAssertDrainedOrParked(pass);
    }

    function _liquidationAssertDrainedOrParked(LiquidationResult memory pass) internal view returns (uint256 probed_) {
        probed_ =
            _liquidationAssertNoLiveTickDue(true, pass.parked0) + _liquidationAssertNoLiveTickDue(false, pass.parked1);
    }

    function _liquidationRestOrder(LoanTickKey memory key, int24 tick, bool wantsLent, uint256 amountSeed) internal {
        (bool priced, int24 spotTick) = _trySpotTick();
        if (!priced) return;
        int256 offset = key.isToken0 ? int256(spotTick) - tick : int256(tick) - spotTick;
        if (offset < 1 || offset > 60) return;
        uint256 placed = ordersPlaced;
        this.placeLimitOrder(key.isToken0, wantsLent, uint256(offset), amountSeed);
        if (ordersPlaced == placed) return;
        _liquidationRests[_liquidationKeyId(key)] = LiquidationRest({
            isSet: true,
            isCell: false,
            tick: tick,
            orderId: orderLists.ids[address(this)][orderLists.ids[address(this)].length - 1]
        });
        ++liquidationRestsPlaced;
    }

    function _liquidationRestCell(LoanTickKey memory key, int24 tick, uint256 amountSeed) internal {
        if (pairViews.getFlipCell(tick).totalShares != 0) return;
        (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
        uint128 amount = uint128(bound(amountSeed, key.isToken0 ? min0 : min1, 100_000e18));
        (key.isToken0 ? token0 : token1).mint(address(this), amount);
        try pair.placeLiquidity(
            tick, key.isToken0 ? amount : 0, key.isToken0 ? 0 : amount, 0, liquidityActor(amountSeed >> 128)
        ) {
            _recordLiquidityCell(tick);
            liquidityDeposits++;
            _liquidationRests[_liquidationKeyId(key)] =
                LiquidationRest({ isSet: true, isCell: true, tick: tick, orderId: 0 });
            ++liquidationRestsPlaced;
        } catch (bytes memory err) {
            if (!_liquidationPausedWith(err, PairConstants.PAUSE_PLACE_LIQUIDITY)) {
                _liquidationAdmit(err, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector);
            }
        }
    }

    function _liquidationCensus() internal returns (uint256 fresh_) {
        LiquidationTally memory tally = _liquidationCounted;
        fresh_ = _liquidationAddPending(tally);
        if (fresh_ != 0) {
            _liquidationCounted = tally;
            _liquidationMarkCounted();
        }
        _liquidationRampAtLastCensus = _liquidationRampInFlight();
        _liquidationTrackLoans(address(this));
        _liquidationTrackLoans(delegateOwner);
    }

    function _liquidationMarkCounted() internal {
        uint256 count = loanTicks.length;
        for (uint256 i; i < count; ++i) {
            LoanTickKey memory key = loanTicks[i];
            if (pairViews.getTickVersion(key.tick, key.isToken0) > key.version) {
                _liquidationTickCounted[_liquidationKeyId(key)] = true;
            }
        }
    }

    function _liquidationTrackLoans(address holder) internal {
        LoanId[] storage ids = loanLists.ids[holder];
        for (uint256 i; i < ids.length; ++i) {
            uint256 raw = LoanId.unwrap(ids[i]);
            if (_liquidationLoanSeen[raw]) continue;
            _liquidationLoanSeen[raw] = true;
            _liquidationLoanBirthTick[raw] = pairViews.getLoan(ids[i]).tick;
        }
    }

    function _liquidationAddPending(LiquidationTally memory tally) internal view returns (uint256 fresh_) {
        bool paused = pairViews.getPausedMask() != 0;
        bool ramping = _liquidationRampAtLastCensus && _liquidationRampInFlight();
        uint256 count = loanTicks.length;
        for (uint256 i; i < count; ++i) {
            LoanTickKey memory key = loanTicks[i];
            bytes32 id = _liquidationKeyId(key);
            if (_liquidationTickCounted[id] || pairViews.getTickVersion(key.tick, key.isToken0) <= key.version) {
                continue;
            }
            ++fresh_;
            TickData memory data = _liquidationTickData(key);
            if (key.isToken0) ++tally.ticks0;
            else ++tally.ticks1;
            tally.positions += data.loans;
            if (data.lentCollateral != 0) ++tally.lentTicks;
            if (paused) ++tally.pausedTicks;
            if (ramping) ++tally.rampTicks;
            if (_liquidationRestHolds(id)) ++tally.restedTicks;
        }
    }

    function _liquidationAddDeadLoans(address holder, LiquidationTally memory tally) internal view {
        LoanId[] storage ids = loanLists.ids[holder];
        for (uint256 i; i < ids.length; ++i) {
            LoanInfo memory loan = pairViews.getLoan(ids[i]);
            if (loan.owner == address(0) || pairViews.getIsLoanActive(ids[i])) continue;
            ++tally.deadLoans;
            if (holder == delegateOwner) ++tally.transferredLoans;
            uint256 raw = LoanId.unwrap(ids[i]);
            if (_liquidationLoanSeen[raw] && _liquidationLoanBirthTick[raw] != loan.tick) ++tally.movedLoans;
        }
    }

    function _liquidationAssertNoLiveTickDue(bool isToken0, bool parked) internal view returns (uint256 probed_) {
        if (parked) return 0;
        (bool priced, int24 threshold) = liquidationThreshold(isToken0);
        if (!priced) return 0;
        uint256 count = loanTicks.length;
        for (uint256 i; i < count; ++i) {
            LoanTickKey memory key = loanTicks[i];
            if (key.isToken0 != isToken0 || !_liquidationLive(key)) continue;
            assertGt(
                key.tick,
                threshold,
                isToken0
                    ? "a full liquidation left a live token0 loan tick at or below its threshold without parking the side"
                    : "a full liquidation left a live token1 loan tick at or below its threshold without parking the side"
            );
            ++probed_;
        }
    }

    function _liquidationAssertQuoted(bool isToken0Out) internal view {
        (uint256 reserve0, uint256 reserve1) = pairViews.getReserves();
        uint128 amountIn = uint128((isToken0Out ? reserve1 : reserve0) / 1000 + 1e12);
        try pairViews.quoteAmountOut(isToken0Out, amountIn) { }
        catch (bytes memory err) {
            bytes4 refusal = bytes4(err);
            bool guardOn = pairViews.getSwapPriceToleranceBps() != type(uint16).max;
            if (
                refusal != IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                    && !(guardOn && refusal == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector)
            ) {
                _liquidationAdmit(err, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
            }
        }
    }

    function _liquidationPickLiveTick(uint256 seed) internal view returns (bool found_, LoanTickKey memory key_) {
        uint256 count = loanTicks.length;
        for (uint256 i; i < count; ++i) {
            key_ = loanTicks[(seed % count + i) % count];
            if (_liquidationLive(key_)) return (true, key_);
        }
    }

    function _liquidationLowestLiveTickAbove(bool isToken0, int256 floor)
        internal
        view
        returns (bool found_, int24 tick_)
    {
        uint256 count = loanTicks.length;
        for (uint256 i; i < count; ++i) {
            LoanTickKey memory key = loanTicks[i];
            if (key.isToken0 != isToken0 || key.tick <= floor || (found_ && key.tick >= tick_)) continue;
            if (_liquidationLive(key)) (found_, tick_) = (true, key.tick);
        }
    }

    function _liquidationGridTick(LoanTickKey memory key) internal view returns (bool onGrid_, int24 tick_) {
        try pairViews.calcPriceAtTick(
            key.tick, key.isToken0 ? pairViews.getInterestMultiplier0() : pairViews.getInterestMultiplier1(), RAY, false
        ) returns (
            uint256 ownPrice
        ) {
            uint256 price = key.isToken0 ? WAD.fullMulDiv(WAD, ownPrice) : ownPrice;
            if (price < TickMath._minPrice(grid) * 2 || price > TickMath.MAX_PRICE / 2) return (false, 0);
            (onGrid_, tick_) = (true, TickMath._calcTickAtPrice(price, TickMath.Rounding.Down, grid));
        } catch (bytes memory err) {
            _liquidationAdmit(err, IUniPoolPairCore.UniPoolPairPriceTooSmall.selector);
        }
    }

    function _liquidationLive(LoanTickKey memory key) internal view returns (bool live_) {
        if (pairViews.getTickVersion(key.tick, key.isToken0) != key.version) return false;
        live_ = _liquidationTickData(key).loans != 0;
    }

    function _liquidationTickData(LoanTickKey memory key) internal view returns (TickData memory data_) {
        data_ = key.isToken0
            ? pairViews.getTickData0(key.tick, key.version)
            : pairViews.getTickData1(key.tick, key.version);
    }

    function _liquidationRestHolds(bytes32 id) internal view returns (bool holds_) {
        LiquidationRest memory rest = _liquidationRests[id];
        if (!rest.isSet) return false;
        holds_ = rest.isCell
            ? pairViews.getFlipCell(rest.tick).totalShares != 0
            : pairViews.getOrder(rest.orderId).owner != address(0);
    }

    function _liquidationRampInFlight() internal view returns (bool inFlight_) {
        (,,,,, uint64 endsAt) = pairViews.getAGammaRampState();
        inFlight_ = vm.getBlockTimestamp() < endsAt;
    }

    function _liquidationPaused(uint64 doors) internal view returns (bool paused_) {
        paused_ = pairViews.getPausedMask() & doors != 0;
    }

    function _liquidationPairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = pairViews;
    }

    function _liquidationPausedWith(bytes memory err, uint64 door) internal view returns (bool refused_) {
        refused_ = _liquidationPaused(door)
            && keccak256(err) == keccak256(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, door));
    }

    function _liquidationAdmit(bytes memory err, bytes4 refusal) internal pure {
        if (err.length >= 4 && bytes4(err) == refusal) return;
        assembly ("memory-safe") {
            revert(add(err, 0x20), mload(err))
        }
    }

    function _liquidationKeyId(LoanTickKey memory key) internal pure returns (bytes32 id_) {
        id_ = keccak256(abi.encode(key.isToken0, key.tick, key.version));
    }
}

contract LiquidationCascadeHandler is LiquidationCascadeActions {
    constructor(
        UniPoolPairFillHarness harness,
        MockERC20 mockToken0,
        MockERC20 mockToken1,
        IUniPoolFactory factory,
        address admin
    ) UniPoolPairInvariantHandler(harness, mockToken0, mockToken1) {
        _initLiquidationCascade(factory, admin);
    }
}

contract UniPoolPairStatefulLiquidationCascadeTest is UniPoolPairStatefulInvariantsBase {
    LiquidationCascadeHandler internal _cascade;

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_afterAFullLiquidationNoLoanTickIsDueUnlessItsSideIsParked() public {
        _assertEveryStatefulIdentity();
        _cascade.assertAFullLiquidationLeavesNoTickDue();
    }

    function test_priceShock_liquidatesLoansOnBothSidesAndLeavesNoTickDue() public {
        _openLoansOnBothSides();
        _cascade.priceShock(true, 2);
        _cascade.priceShock(false, 2);
        _cascade.warpAndAccrue(1 days);
        _cascade.liquidateDeep(400);

        LiquidationTally memory tally = _cascade.liquidationTally();
        assertGt(tally.ticks0, 0, "the shock liquidated no token0 loan tick");
        assertGt(tally.ticks1, 0, "the shock liquidated no token1 loan tick");
        assertGt(tally.lentTicks, 0, "no liquidated tick held lent collateral");
        assertGt(tally.deadLoans, 0, "no loan of the handler died");
        assertGt(_cascade.liquidationProbes(), 0, "no full liquidation was probed");
        _assertTheCascadeLeftThePairWhole();
    }

    function test_priceShock_liquidatesATickThatAlsoHoldsAnOrderAndOneThatHoldsACell() public {
        _openLoansOnBothSides();
        _cascade.restOnALoanTick(0, false, false, 40_000e18);
        _cascade.restOnALoanTick(1, true, false, 40_000e18);
        assertEq(_cascade.liquidationRestsPlaced(), 2, "arrangement: the order and the cell did not rest on loan ticks");
        _cascade.priceShock(true, 2);
        _cascade.priceShock(false, 2);

        assertEq(_cascade.liquidationTally().restedTicks, 2, "the liquidated ticks did not hold the order and the cell");
        _assertTheCascadeLeftThePairWhole();
    }

    function test_priceShock_liquidatesWhileEveryOtherDoorIsPaused() public {
        _openLoansOnBothSides();
        uint256 maskSeed = 3;
        while (_cascade.liquidationPauseFlags(maskSeed) & PairConstants.PAUSE_SWAP != 0) {
            maskSeed += 4;
        }
        _cascade.pauseDoors(maskSeed);
        assertGt(_pairViews().getPausedMask(), 0, "arrangement: nothing is paused");
        _cascade.priceShock(false, 2);
        _cascade.liquidateDeep(400);

        assertGt(_cascade.liquidationTally().pausedTicks, 0, "no tick was liquidated under the pause");
        _assertTheCascadeLeftThePairWhole();
        _cascade.unpauseDoors();
        assertEq(_pairViews().getPausedMask(), 0, "the pause was not lifted");
    }

    function test_priceShock_liquidatesMidRamp() public {
        _openLoansOnBothSides();
        _cascade.rampCurve(1, 1, type(uint256).max);
        _cascade.priceShock(false, 2);
        _cascade.liquidateDeep(400);

        assertGt(_cascade.liquidationTally().rampTicks, 0, "no tick was liquidated while the curve ramped");
        _assertTheCascadeLeftThePairWhole();
    }

    function test_priceShock_liquidatesALoanThatWasMovedAndOneThatWasTransferred() public {
        _cascade.openLoan(false, _aQuarterOfTheCapacity(false, 40), 40);
        _cascade.openLoan(true, _aQuarterOfTheCapacity(true, 30), 30);
        _cascade.unpauseDoors();
        _cascade.moveLoan(0, 9);
        _cascade.transferLoanToDelegate(1);
        assertEq(_cascade.loanMoves(), 1, "arrangement: the loan did not move");
        assertEq(_cascade.loanTransfers(), 1, "arrangement: the loan was not transferred");
        _cascade.priceShock(true, 3);
        _cascade.priceShock(false, 3);
        _cascade.warpAndAccrue(1 days);
        _cascade.liquidateDeep(400);

        LiquidationTally memory tally = _cascade.liquidationTally();
        assertGt(tally.movedLoans, 0, "no moved loan was liquidated");
        assertGt(tally.transferredLoans, 0, "no transferred loan was liquidated");
        _assertTheCascadeLeftThePairWhole();
    }

    function afterInvariant() external view override {
        LiquidationTally memory tally = _cascade.liquidationTally();
        console.log("liquidated ticks token0 / token1 / loans:", tally.ticks0, tally.ticks1, tally.positions);
        console.log(
            "of lent collateral / under a pause / mid-ramp:", tally.lentTicks, tally.pausedTicks, tally.rampTicks
        );
        console.log("on a tick with an order or a cell:", tally.restedTicks, _cascade.liquidationRestsPlaced());
        console.log("dead loans / of the delegate / moved:", tally.deadLoans, tally.transferredLoans, tally.movedLoans);
        console.log(
            "shocks / deep passes / deepest pass:",
            _cascade.liquidationShocks(),
            _cascade.liquidationDeepPasses(),
            _cascade.liquidationDeepestPass()
        );
        console.log("pauses / ramps:", _cascade.liquidationPauses(), _cascade.liquidationRampsStarted());
        console.log(
            "full probes / with a side parked / live ticks checked:",
            _cascade.liquidationProbes(),
            _cascade.liquidationParkedProbes(),
            _cascade.liquidationTicksProbed()
        );
    }

    function _openLoansOnBothSides() internal {
        _cascade.supplyLend(true, 10_000e18);
        _cascade.openLoan(true, 500_000e18, 40);
        _cascade.openLoan(true, 300_000e18, 30);
        _cascade.openLoan(false, 200_000e18, 12);
        _cascade.openLoan(false, 150_000e18, 20);
        assertEq(_cascade.loansOpened(), 4, "arrangement: the four loans did not open");
    }

    function _aQuarterOfTheCapacity(bool isToken0, uint256 tickSeed) internal view returns (uint256 amountSeed_) {
        (, int24 tick) = _cascade.loanTick(isToken0, tickSeed);
        (uint256 onTick, uint256 inRange) = _pairViews().getAvailableBorrow(tick, isToken0);
        amountSeed_ = FixedPointMathLib.min(onTick, inRange) / 8 * 2 + 1;
    }

    function _assertTheCascadeLeftThePairWhole() internal {
        _assertEveryStatefulIdentity();
        _cascade.assertAFullLiquidationLeavesNoTickDue();
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        _cascade = new LiquidationCascadeHandler(pair, token0, token1, IUniPoolFactory(address(factory)), owner);
        handler_ = _cascade;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory inherited = super._handlerSelectors();
        bytes4[] memory added = _cascadeSelectors();
        selectors_ = new bytes4[](inherited.length + added.length);
        for (uint256 i; i < inherited.length; ++i) {
            selectors_[i] = _pauseAware(inherited[i]);
        }
        for (uint256 i; i < added.length; ++i) {
            selectors_[inherited.length + i] = added[i];
        }
    }

    function _cascadeSelectors() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](18);
        selectors_[0] = LiquidationCascadeActions.priceShock.selector;
        selectors_[1] = LiquidationCascadeActions.priceShock.selector;
        selectors_[2] = LiquidationCascadeActions.priceShock.selector;
        selectors_[3] = LiquidationCascadeActions.liquidateDeep.selector;
        selectors_[4] = LiquidationCascadeActions.liquidateDeep.selector;
        selectors_[5] = LiquidationCascadeActions.pauseDoors.selector;
        selectors_[6] = LiquidationCascadeActions.unpauseDoors.selector;
        selectors_[7] = LiquidationCascadeActions.rampCurve.selector;
        selectors_[8] = LiquidationCascadeActions.stopCurveRamp.selector;
        selectors_[9] = LiquidationCascadeActions.restOnALoanTick.selector;
        selectors_[10] = LiquidationCascadeActions.restOnALoanTick.selector;
        selectors_[11] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors_[12] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors_[13] = UniPoolPairInvariantHandler.openLoanBatch.selector;
        selectors_[14] = UniPoolPairInvariantHandler.openLoanBatch.selector;
        selectors_[15] = UniPoolPairInvariantHandler.moveLoan.selector;
        selectors_[16] = UniPoolPairInvariantHandler.transferLoanToDelegate.selector;
        selectors_[17] = UniPoolPairInvariantHandler.toggleCollateralLend.selector;
    }

    function _pauseAware(bytes4 selector) internal pure returns (bytes4 selector_) {
        if (selector == UniPoolPairInvariantHandler.transferOrderToDelegate.selector) {
            return LiquidationCascadeActions.transferOrderToDelegateWhileOpen.selector;
        }
        if (selector == UniPoolPairInvariantHandler.transferOrderDelegated.selector) {
            return LiquidationCascadeActions.transferOrderDelegatedWhileOpen.selector;
        }
        if (selector == UniPoolPairInvariantHandler.transferLiquidityPosition.selector) {
            return LiquidationCascadeActions.transferLiquidityPositionWhileOpen.selector;
        }
        if (selector == UniPoolPairInvariantHandler.distributeFees.selector) {
            return LiquidationCascadeActions.distributeFeesWhileOpen.selector;
        }
        if (selector == UniPoolPairInvariantHandler.crashPastTheLowestLoan.selector) {
            return LiquidationCascadeActions.crashPastTheLowestLoanWhileOpen.selector;
        }
        selector_ = selector;
    }
}
