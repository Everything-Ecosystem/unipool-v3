// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import "../UniPoolTypes.sol";
import { IUniPoolPairCore } from "../interfaces/IUniPoolPairCore.sol";
import { BPS, RAY } from "./UniPoolConstants.sol";
import { UniPoolPairAvailability as Availability } from "./UniPoolPairAvailability.sol";
import { UniPoolPairClaim as Claim } from "./UniPoolPairClaim.sol";
import { UniPoolPairFlip as Flip } from "./UniPoolPairFlip.sol";
import { UniPoolPairLimitOrderExit as LimitOrderExit } from "./UniPoolPairLimitOrderExit.sol";
import { UniPoolPairLiquidatePreview as LiquidatePreview } from "./UniPoolPairLiquidatePreview.sol";
import { UniPoolPairLoanBatch as LoanBatch } from "./UniPoolPairLoanBatch.sol";
import { UniPoolPairOrderBatch as OrderBatch } from "./UniPoolPairOrderBatch.sol";
import { UniPoolPairPriceEma as PriceEma } from "./UniPoolPairPriceEma.sol";
import { UniPoolPairSlot as Slot } from "./UniPoolPairSlot.sol";
import { UniPoolPairState as State } from "./UniPoolPairState.sol";
import { UniPoolPairSupply as Supply } from "./UniPoolPairSupply.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "./UniPoolPairSupplyIndex.sol";
import { UniPoolPairUtils as Utils } from "./UniPoolPairUtils.sol";

/// @title Getter functions for the pair
library UniPoolPairGetters {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    /// @notice One supply position's exit state, read ONCE so {_unlendAdmits} is pure arithmetic per candidate.
    /// @param raw The position's booked principal.
    /// @param held The position's share balance.
    /// @param index The side's supply index.
    /// @param gross The side's gross debt (`totalBorrowed + max(frontedYield, 0)`).
    /// @param backing The side's flash-adjusted physical balance.
    /// @param reserved The side's reservation sum against that balance, BEFORE the exit's debit.
    /// @param ceilingPre The side's fronting ceiling before the debit.
    /// @param reserve The side's pricing reserve.
    /// @param borrowLimitBps The reserve bucket's haircut.
    /// @param lendBorrowBps The lent bucket's haircut.
    /// @param lendFactorBps The side's lend-budget factor.
    /// @param lentOrderTotal The side's admitted-lent order underlying.
    /// @param lentCollatTotal The side's admitted-lent collateral underlying.
    /// @param supplyBalance The side's standalone supply escrow.
    struct SupplyExitProbe {
        uint128 raw;
        uint128 held;
        uint256 index;
        uint256 gross;
        uint256 backing;
        uint256 reserved;
        uint256 ceilingPre;
        uint256 reserve;
        uint256 borrowLimitBps;
        uint256 lendBorrowBps;
        uint256 lendFactorBps;
        uint256 lentOrderTotal;
        uint256 lentCollatTotal;
        uint256 supplyBalance;
    }

    /// @param token Pointer to the token storage.
    /// @return params_ The parameters of the interest rate model.
    function _getInterestParams(TokenStorage storage token) internal view returns (InterestParams memory params_) {
        params_.protocolInterestFeePips = token.protocolInterestFeePips;
        params_.optimalPointBps = token.optimalPointBps;
        params_.interestRateBaseBps = token.interestRateBaseBps;
        params_.interestRateOptimalBps = token.interestRateOptimalBps;
        params_.interestRateAddBps = token.interestRateAddBps;
    }

    /// @notice Previews the interest multiplier for a token side at the given timestamp.
    /// @param isToken0 Whether to consider the token0 loans.
    /// @param timestamp The evaluation timestamp; must be >= `lastUpdateTimestamp`.
    /// @return multiplier_ The expected multiplier at `timestamp` if no action is performed.
    function previewInterestMultiplier(bool isToken0, uint256 timestamp) external view returns (uint256 multiplier_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        uint256 lastUpdateTimestamp = s.lastUpdateTimestamp;
        require(timestamp >= lastUpdateTimestamp, IUniPoolPairCore.UniPoolPairTimestampTooOld());
        uint256 elapsed = timestamp.rawSub(lastUpdateTimestamp); // cannot underflow, checked above
        multiplier_ = _previewInterestMultiplierElapsed(isToken0, elapsed);
    }

    /// @param isToken0 Whether to consider the token0 loans.
    /// @param elapsed How many seconds elapsed since the last state update.
    /// @return multiplier_ The expected value of the interest multiplier after `elapsed` seconds if no action is
    /// performed.
    function _previewInterestMultiplierElapsed(bool isToken0, uint256 elapsed)
        internal
        view
        returns (uint256 multiplier_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        uint128 totalBorrowed = token.totalBorrowed;
        // mirrors {State._calcInterestMultiplier}'s first three branches: none of them read `grossBorrowed`,
        // `maxBorrowable` or the rate parameters, so returning here skips the storage reads that price them
        if (totalBorrowed == 0) return RAY;
        uint256 interestMultiplier = token.interestMultiplier;
        if (elapsed == 0) return interestMultiplier;
        if (interestMultiplier >= State.MAX_INTEREST_MULTIPLIER) return State.MAX_INTEREST_MULTIPLIER;
        InterestParams memory params = _getInterestParams(token);
        // utilization denominator = the side's TOTAL capacity (reserve cap + lendable escrow), rounded DOWN: the
        // rate rounds UP, against the borrower; usage past 100% prices at the cap inside {State._calcInterestRate}
        multiplier_ = State._calcInterestMultiplier(
            elapsed,
            totalBorrowed,
            uint256(totalBorrowed) + Availability._posFront(token),
            Availability._sideCap(token, false),
            params,
            interestMultiplier
        );
    }

    /// @notice Calculates the current variable interest rate for a token side.
    /// @param isToken0 Whether to consider token0 loans.
    /// @return rate_ Current interest rate in RAY (1e27).
    function calcVariableInterestRate(bool isToken0) external view returns (uint256 rate_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        // round the side capacity DOWN: the rate rounds UP, against the borrower
        uint256 maxBorrowable = Availability._sideCap(token, false);
        rate_ = State._calcInterestRate(
            uint256(token.totalBorrowed) + Availability._posFront(token), maxBorrowable, _getInterestParams(token)
        );
    }

    /// @notice Previews the amount borrowable at a liquidation tick and over its containing tick range.
    /// @dev Priced on the ledger `borrow`'s preamble leaves behind, clamped by the side gate and zeroed at the
    /// tick-validity frontier the same call applies, so `min` of the two legs is the size the door takes (the pause
    /// bits, the parked fence, the borrow-cost floor and the collateral fold-domain guard aside).
    /// @param tick The tick number for the liquidation price.
    /// @param isToken0 Whether token0 would be borrowed.
    /// @return availableOnTick_ The max borrowable at `tick`.
    /// @return availableInRange_ The max borrowable over the containing range.
    function getAvailableBorrow(int24 tick, bool isToken0)
        external
        view
        returns (uint256 availableOnTick_, uint256 availableInRange_)
    {
        (Availability.BorrowLedger memory led, State.UpdatedState memory state) = _projectBorrowLedger(isToken0);
        (availableOnTick_, availableInRange_) = Availability.previewAvailableBorrow(tick, isToken0, state, led);
    }

    /// @notice Previews the LENT limit-order principal placeable at an execution tick and over its containing range.
    /// @dev Priced on the ledger `placeOrder`'s preamble leaves behind, clamped by the global lend budget the same
    /// call applies, and with the tick leg zeroed on a tick its anti-crossed gate refuses (the range leg is not).
    /// Both legs read zero when the gate admits nothing — a zero `lentOrderFactorBps` blocks LENT placement
    /// outright, and is read before the cascade preview and any spot solve, so an unpriceable curve still answers
    /// zero.
    /// @param tick The execution tick the order would rest at.
    /// @param inputIsToken0 Whether the maker input (sold) token is token0.
    /// @return availableOnTick_ The lent principal placeable at `tick`; zero on a traversed tick.
    /// @return availableInRange_ The lent principal placeable over the containing range.
    function getAvailableLentOrder(int24 tick, bool inputIsToken0)
        external
        view
        returns (uint256 availableOnTick_, uint256 availableInRange_)
    {
        // kill switch BEFORE the cascade preview and the spot solve: the solve reverts on an unpriceable curve (no
        // genesis mint yet, or a sub-MIN_D burn checkpoint)
        if (Utils._getMainStorage().lentOrderFactorBps == 0) return (0, 0);
        (LiquidationResult memory result,, ProjectedSide memory p) =
            LiquidatePreview.projectSideWithPreamble(inputIsToken0);
        bool refreshed = result.liquidatedTicks0 + result.liquidatedTicks1 != 0;
        (availableOnTick_, availableInRange_) = Availability.previewAvailableLentOrder(
            inputIsToken0,
            tick,
            Availability.OrderLedger({
                reserve0: result.reserve0,
                reserve1: result.reserve1,
                // SAFETY: a clamped subtraction of a uint128-born ledger field
                // forge-lint: disable-next-line(unsafe-typecast)
                lentCollatTotal: uint128(p.lentCollatTotal),
                invariantD: PriceEma.previewInvariantD(
                    Utils._getMainStorage(), result.reserve0, result.reserve1, refreshed
                )
            }),
            refreshed
        );
    }

    /// @notice One side's TOTAL borrow capacity: reserve cap + lendable escrow, rounded down (borrow gate).
    /// @dev Projected onto the ledger the borrow preamble leaves. It is a CAP, not headroom: the gate subtracts
    /// `totalBorrowed + max(frontedYield, 0)` from it, and neither term is exposed projected — read
    /// {getAvailableBorrow} for the headroom itself.
    /// @param isToken0 Whether to read the token0 side.
    /// @return cap_ The side's total borrow capacity.
    function getSideCap(bool isToken0) external view returns (uint256 cap_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        (ProjectedSide memory p,) = LiquidatePreview.projectSide(isToken0);
        cap_ = Availability._calcSideCap(
            p.pricingReserve,
            s.borrowLimitBps,
            s.lendBorrowBps,
            side.lendFactorBps,
            side.lentOrderTotal,
            p.lentCollatTotal,
            side.supplyBalance,
            false
        );
    }

    /// @notice Max raw lent principal the capacity gate alone lets exit one side now, on the exit preamble's ledger.
    /// @dev Past the lend budget a unit costs its worst-case fronted yield, within it `lendBorrowBps` on top.
    /// @param isToken0 Whether to read the token0 side.
    /// @return maxPrincipal_ That principal: 0 over the cap, `type(uint256).max` when no exit can breach it.
    function getLentExitCapacity(bool isToken0) external view returns (uint256 maxPrincipal_) {
        if (Utils._lentExitAfterDebt(isToken0)) return 0;
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        (ProjectedSide memory p, uint256 grownIndex) = LiquidatePreview.projectSide(isToken0);
        uint256 grossBorrowed = p.totalBorrowed + p.posFront;
        uint256 lendBorrowBps = s.lendBorrowBps;
        uint256 lentTotal = uint256(side.lentOrderTotal) + p.lentCollatTotal + side.supplyBalance;
        uint256 cap = Availability._calcSideCap(
            p.pricingReserve,
            s.borrowLimitBps,
            lendBorrowBps,
            side.lendFactorBps,
            side.lentOrderTotal,
            p.lentCollatTotal,
            side.supplyBalance,
            false
        );
        // per raw unit the exit costs a worst-case `(L − RAY)/RAY` fronted yield, plus `lendBorrowBps/BPS` of
        // capacity while it is lent within the budget (the cap counts no lent past it); both charges draw the SAME
        // headroom (the front's envelope is the capacity headroom)
        uint256 denom = lendBorrowBps * RAY + BPS * (grownIndex - RAY);
        if (denom == 0) {
            // lendBorrowBps == 0 with no yield accrued: capacity-neutral exits — unlimited while the invariant
            // holds, fully blocked while violated
            return grossBorrowed <= cap ? type(uint256).max : 0;
        }
        // over the cap no exit passes, the lent past the budget included: its exit leaves the cap where it is
        if (grossBorrowed > cap) return 0;
        uint256 counted = Availability._calcCountedLent(p.pricingReserve, side.lendFactorBps, lentTotal);
        // the headroom scaled by BPS, plus the remainder the cap's lent term floors away: the gate compares an
        // integer debt with that floor, so at L == RAY the quote is the gate's exact edge
        uint256 headroom = (cap - grossBorrowed) * BPS + (counted * lendBorrowBps) % BPS;
        uint256 yieldBound = type(uint256).max;
        if (grownIndex > RAY) {
            // the gate and the front each round against the exiter (<= 1 wei each): shave the ceil dust so the
            // returned amount always passes; exact (no shave) at L == RAY where the front is provably zero
            headroom = headroom.zeroFloorSub(2 * BPS);
            // round DOWN: the lent past the budget frees no capacity, so its fronted yield alone draws the headroom
            yieldBound = headroom.fullMulDiv(RAY, BPS * (grownIndex - RAY));
        }
        // round DOWN (favour the pool) and clamp to the live lent principal
        maxPrincipal_ = (headroom + lendBorrowBps * (lentTotal - counted)).fullMulDiv(RAY, denom);
        maxPrincipal_ = FixedPointMathLib.min(FixedPointMathLib.min(maxPrincipal_, yieldBound), lentTotal);
    }

    /// @notice The largest deposit {IUniPoolPairCore.lendAssets} admits on one token side now: the shared lend
    /// budget's headroom on the projected ledger, 0 while the deposit preamble would leave either side parked or
    /// while the headroom is worth less than one share.
    /// @param isToken0 Whether to read the token0 side.
    /// @return assets_ The max underlying depositable right now (ignores the pause mask).
    function getMaxLendAssets(bool isToken0) external view returns (uint128 assets_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        // a zero factor admits nothing: answered before the cascade preview
        if (side.lendFactorBps == 0) return 0;
        (LiquidationResult memory result,, ProjectedSide memory p) = LiquidatePreview.projectSideWithPreamble(isToken0);
        // the admission fence refuses while the walk leaves EITHER side parked
        if (result.parked0 || result.parked1) return 0;
        uint256 headroom = Availability._lendBudget(side, p.pricingReserve)
            .zeroFloorSub(uint256(side.lentOrderTotal) + p.lentCollatTotal + side.supplyBalance);
        // {IUniPoolPairCore.lendAssets} refuses a deposit that floors to zero shares; the cascade never moves `L`
        if (SupplyIndex._toShares(headroom, State._previewSupplyIndexOf(isToken0)) == 0) return 0;
        assets_ = FixedPointMathLib.min(headroom, type(uint128).max).toUint128();
    }

    /// @notice The largest share burn {IUniPoolPairCore.unlendShares} accepts from `supplier` on one token side now.
    /// @dev ERC-4626 `maxRedeem` for the supply side — the supply satellite returns this, or 0 while the door's pause
    /// bit is set (this quote ignores the pause mask). OpenZeppelin's default `maxRedeem == balanceOf(owner)` would
    /// be a LIE here: both exits are gated (front admission
    /// {UniPoolPairClaim._admitFrontOrRevert} and the two-bucket capacity gate
    /// {UniPoolPairClaim._requireLentExitCapacity}), so a share balance is an upper bound, never a quote.
    /// {getLentExitCapacity} quotes only the capacity gate on a side-level worst case; this evaluates BOTH gates
    /// on the post-debit ledger {UniPoolPairLiquidatePreview.projectSide} projects, through the same
    /// {UniPoolPairSupply._principalFollowing} ceil the exit applies, so `shares_` is admitted and `shares_ + 1` is
    /// refused — by construction, not by margin, and with no same-block accrue-and-stabilize needed to make it so.
    /// Inside a flash of the token, an admitted burn can still revert in the token's transfer.
    /// @param supplier The supply position's owner.
    /// @param isToken0 Whether to read the token0 side.
    /// @return shares_ The max supply shares redeemable right now (0 when the side can deliver none).
    function getMaxUnlendShares(address supplier, bool isToken0) external view returns (uint128 shares_) {
        SupplyExitProbe memory probe = _readExitProbe(supplier, isToken0);
        if (probe.held == 0) {
            return 0;
        }
        if (_unlendAdmits(probe, probe.held, SupplyIndex._toUnderlying(probe.held, probe.index))) {
            return probe.held;
        }
        // bisect carrying BOTH invariants — `lo - 1` admitted, `hi` refused — so the answer is attainable AND its
        // successor is refused without assuming the admitted set is an interval
        uint256 lo = 1;
        uint256 hi = probe.held;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            // SAFETY: `mid < hi <= probe.held`, a uint128 ledger field
            // forge-lint: disable-next-line(unsafe-typecast)
            if (_unlendAdmits(probe, uint128(mid), SupplyIndex._toUnderlying(mid, probe.index))) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        // SAFETY: `lo - 1 < probe.held`, a uint128 ledger field
        // forge-lint: disable-next-line(unsafe-typecast)
        shares_ = uint128(lo - 1);
    }

    /// @notice The largest withdrawal {IUniPoolPairCore.unlendAssets} accepts from `supplier` on one token side now.
    /// @dev ERC-4626 `maxWithdraw` for the supply side, and NOT derivable from {getMaxUnlendShares}: the two doors
    /// are different operations, not one operation seen from two sides. `unlendShares(s)` burns `s` and must pay
    /// `toUnderlying(s, L)`; `unlendAssets(a)` pays `a` and burns `ceil(a·RAY/L)` — so the SAME burn demands less
    /// cash through this door, and `convertToAssets(getMaxUnlendShares(...))` is only a LOWER BOUND on this quote.
    /// Same bisection, same predicate, priced in the assets currency: `assets_` is admitted and `assets_ + 1` is
    /// refused. Prices the same projected ledger as its share-side twin.
    /// @param supplier The supply position's owner.
    /// @param isToken0 Whether to read the token0 side.
    /// @return assets_ The max underlying withdrawable right now (0 when the side can deliver none).
    function getMaxUnlendAssets(address supplier, bool isToken0) external view returns (uint128 assets_) {
        SupplyExitProbe memory probe = _readExitProbe(supplier, isToken0);
        if (probe.held == 0) {
            return 0;
        }
        // the door's own domain: `ceil(a·RAY/L) <= held` is exactly `a <= toUnderlying(held, L)`, and the ledger
        // the exit charges is uint128
        uint256 hi =
            FixedPointMathLib.min(SupplyIndex._toUnderlying(probe.held, probe.index), uint256(type(uint128).max));
        if (hi == 0) {
            return 0;
        }
        if (_unlendAdmitsAssets(probe, hi)) {
            // SAFETY: `hi` is min-clamped to `type(uint128).max` above
            // forge-lint: disable-next-line(unsafe-typecast)
            return uint128(hi);
        }
        uint256 lo = 1;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_unlendAdmitsAssets(probe, mid)) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        // SAFETY: `lo - 1 < hi`, itself min-clamped to `type(uint128).max`
        // forge-lint: disable-next-line(unsafe-typecast)
        assets_ = uint128(lo - 1);
    }

    /// @notice One read of the exit state both sizers bisect on.
    /// @param supplier The supply position's owner.
    /// @param isToken0 Whether to read the token0 side.
    /// @return probe_ The position's exit state (`held == 0` when there is no position).
    function _readExitProbe(address supplier, bool isToken0) private view returns (SupplyExitProbe memory probe_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage side = isToken0 ? s.token0 : s.token1;
        SupplyPosition storage pos = isToken0 ? s.supply0[supplier] : s.supply1[supplier];
        // the exits refuse every size in a transaction that booked a loan of this token on capacity this supply adds
        probe_.held = Utils._lentExitAfterDebt(isToken0) ? 0 : pos.shares;
        if (probe_.held == 0) {
            return probe_;
        }
        probe_.raw = pos.raw;
        (ProjectedSide memory p, uint256 index) = LiquidatePreview.projectSide(isToken0);
        probe_.index = index;
        probe_.gross = p.totalBorrowed + p.posFront;
        (probe_.backing, probe_.reserved, probe_.ceilingPre) = Claim.projectedExitState(isToken0, p);
        probe_.reserve = p.pricingReserve;
        probe_.borrowLimitBps = s.borrowLimitBps;
        probe_.lendBorrowBps = s.lendBorrowBps;
        probe_.lendFactorBps = side.lendFactorBps;
        probe_.lentOrderTotal = side.lentOrderTotal;
        probe_.lentCollatTotal = p.lentCollatTotal;
        probe_.supplyBalance = side.supplyBalance;
    }

    /// @notice The projected ledger the borrow gate prices a tick against, plus the multipliers it prices with.
    /// @param isToken0 Whether the borrowed side is token0.
    /// @return led_ The previewed post-preamble borrow ledger.
    /// @return state_ The projected interest multipliers and yield accumulators.
    function _projectBorrowLedger(bool isToken0)
        private
        view
        returns (Availability.BorrowLedger memory led_, State.UpdatedState memory state_)
    {
        LiquidationResult memory result;
        ProjectedSide memory p;
        (result, state_, p) = LiquidatePreview.projectSideWithPreamble(isToken0);
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (uint256 priceBuy, uint256 priceSell) = PriceEma.previewBand(s);
        led_.reserve0 = result.reserve0;
        led_.reserve1 = result.reserve1;
        led_.priceBuy = priceBuy;
        led_.priceSell = priceSell;
        // SAFETY: each is a clamped subtraction of a uint128-born ledger field
        // forge-lint: disable-next-line(unsafe-typecast)
        led_.totalBorrowed = uint128(p.totalBorrowed);
        led_.posFront = p.posFront;
        // forge-lint: disable-next-line(unsafe-typecast)
        led_.collateralBalance = uint128(p.collateralBalance);
        // forge-lint: disable-next-line(unsafe-typecast)
        led_.lentCollatTotal = uint128(p.lentCollatTotal);
    }

    /// @notice Whether {UniPoolPairSupply.unlendAssets} would admit a withdrawal of `assetsOut`.
    /// @param probe The position's exit state.
    /// @param assetsOut The candidate payout (`>= 1`, so the ceil burn is never zero).
    /// @return ok_ True when the burn fits the position and both exit gates pass.
    function _unlendAdmitsAssets(SupplyExitProbe memory probe, uint256 assetsOut) private pure returns (bool ok_) {
        uint256 burn = SupplyIndex._sharesToBurnFor(assetsOut, probe.index);
        if (burn > probe.held) {
            return false;
        }
        // SAFETY: `burn <= probe.held`, a uint128 ledger field, checked just above
        // forge-lint: disable-next-line(unsafe-typecast)
        ok_ = _unlendAdmits(probe, uint128(burn), assetsOut);
    }

    /// @notice Whether a supply exit burning `sharesOut` and paying `payout` clears both gates.
    /// @param probe The position's exit state.
    /// @param sharesOut The candidate share burn.
    /// @param payout The underlying that burn must pay — the ONLY term that differs between the two doors.
    /// @return ok_ True when both exit gates pass.
    function _unlendAdmits(SupplyExitProbe memory probe, uint128 sharesOut, uint256 payout)
        private
        pure
        returns (bool ok_)
    {
        uint256 principalOut = Supply._principalFollowing(probe.raw, probe.held, sharesOut);
        uint256 capAfter = Availability._calcSideCap(
            probe.reserve,
            probe.borrowLimitBps,
            probe.lendBorrowBps,
            probe.lendFactorBps,
            probe.lentOrderTotal,
            probe.lentCollatTotal,
            probe.supplyBalance.zeroFloorSub(principalOut),
            false
        );
        if (capAfter < probe.gross) {
            // the capacity gate is already false with no advance booked, and no advance can restore it
            return false;
        }
        // the debit moves the reservation by exactly `-principalOut` ({UniPoolPairClaim._escrowExitPayoutBase}),
        // and the post-debit ceiling is the pre-debit one re-clamped by the post-debit envelope
        uint256 fronted = payout.zeroFloorSub(probe.backing.zeroFloorSub(probe.reserved.zeroFloorSub(principalOut)));
        ok_ = fronted <= FixedPointMathLib.min(probe.ceilingPre, capAfter - probe.gross);
    }

    /// @notice Gets a loan from its batch detail once it matches its record (the views satellite's twin).
    /// @param batch The loan's batch detail.
    /// @param loanId The loan ID.
    /// @return info_ The loan (all zero for a detail with no record, an id outside it, or a closed loan).
    function getLoan(bytes memory batch, LoanId loanId) external view returns (LoanInfo memory info_) {
        (info_,) = LoanBatch._load(Utils._getMainStorage(), batch, loanId);
    }

    /// @notice Gets a limit order from its batch detail once it matches its record (the views satellite's twin).
    /// @param batch The order's batch detail.
    /// @param orderId The order ID.
    /// @return order_ The order (all zero for a detail with no record, an id outside it, or a pruned order).
    function getOrder(bytes memory batch, uint256 orderId) external view returns (Order memory order_) {
        (order_,) = OrderBatch._load(Utils._getMainStorage(), batch, orderId);
    }

    /// @notice What an order's exits pay in this block, off the exits' own legs and output reconstructions.
    /// @param batch The order's batch detail.
    /// @param orderId The order ID.
    /// @return value_ The whole cancel's resting legs and the filled output (all zero for an unknown or pruned ID).
    function getOrderValue(bytes memory batch, uint256 orderId) external view returns (OrderValue memory value_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (Order memory order,) = OrderBatch._load(s, batch, orderId);
        if (order.owner == address(0)) return value_;
        TokenStorage storage inputSide = order.inputIsToken0 ? s.token0 : s.token1;
        ExecBucket storage bucket = LimitOrderExit._orderBucket(inputSide, order);
        value_.closed = order.bucketVersion != LimitOrderExit._orderVersion(inputSide, order);
        if (!value_.closed) {
            // every exit door accrues before it prices, so the legs read the index projected to this block
            LimitOrderExit.RestingLegs memory r =
                LimitOrderExit._wholeResting(order, bucket, State._previewSupplyIndexOf(order.inputIsToken0));
            (value_.principal, value_.shares, value_.value) = (r.principal, r.shares, r.value);
        }
        uint256 output = LimitOrderExit._cappedSlices(
            bucket,
            LimitOrderExit._ownerYieldOutput(s, order, bucket),
            LimitOrderExit._ownerFixedOutput(s, inputSide, order)
        );
        if (order.isLent) value_.yieldOutput = output;
        else value_.fixedOutput = output;
    }

    /// @notice Gets a tick's current-version LENT exec sub-bucket.
    /// @param tick The exec tick.
    /// @param isToken0 Whether to read the token0 (sell-token0) grid.
    /// @return bucket_ The sub-bucket.
    function getExecBucket(int24 tick, bool isToken0) external view returns (ExecBucket memory bucket_) {
        bucket_ =
            Slot._currentView(isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1, tick, true);
    }

    /// @notice Gets a tick's current-version NON-LENT exec sub-bucket.
    /// @param tick The exec tick.
    /// @param isToken0 Whether to read the token0 (sell-token0) grid.
    /// @return bucket_ The sub-bucket.
    function getExecBucketDead(int24 tick, bool isToken0) external view returns (ExecBucket memory bucket_) {
        bucket_ =
            Slot._currentView(isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1, tick, false);
    }

    /// @notice The pricing-reserve slice not attributed to debt — the depth a curve residual may draw.
    /// @dev The swap residual gate reads exactly this ({UniPoolPairAvailability._freeReserve}) AFTER its own
    /// preamble, so the quote is projected onto that ledger; with the {getAvailableOrderEscrow} family it forms the
    /// per-side backing partition on that same projected ledger: the two sum to
    /// `pricingReserve + Σescrow − (totalBorrowed + max(frontedYield, 0))` only while `free_` has not floored
    /// at zero, which it does above 100% utilization.
    /// @param isToken0 Whether to read the token0 side.
    /// @return free_ The unattributed pricing reserve.
    function getFreeReserve(bool isToken0) external view returns (uint256 free_) {
        (ProjectedSide memory p,) = LiquidatePreview.projectSide(isToken0);
        (free_,,,) = Availability.projectedPartition(isToken0, p);
    }

    /// @notice One side's order escrow under the two-bucket pro-rata attribution, projected onto the ledger the
    /// escrow gates' preambles leave behind.
    /// @dev A LEDGER split, not a payout budget: it is one term of {UniPoolPairClaim.orderEscrowPayoutBase}, which
    /// the non-lent cancel gate actually spends and which additionally nets `fillClaimsOwed`, the realized fee
    /// and the free reserve off the PHYSICAL balance. The two agree exactly at zero backing surplus and part
    /// otherwise — {getEscrowPayoutBase} returns the spendable figure. Never below
    /// `orderBalance − lentOrderTotal`; see {UniPoolPairAvailability._calcEscrowAvailability}.
    /// @param isToken0 Whether to read the token0 side.
    /// @return available_ The order escrow's projected pro-rata share.
    function getAvailableOrderEscrow(bool isToken0) external view returns (uint256 available_) {
        (ProjectedSide memory p,) = LiquidatePreview.projectSide(isToken0);
        (, available_,,) = Availability.projectedPartition(isToken0, p);
    }

    /// @notice One side's collateral escrow under the pro-rata attribution, on the same projected ledger.
    /// @dev A LEDGER split, not a payout budget — a collateral return spends
    /// {UniPoolPairClaim._escrowExitPayoutBase}, read POST-debit of the exiting principal ({getEscrowPayoutBase}).
    /// @param isToken0 Whether to read the token0 side.
    /// @return available_ The collateral escrow's projected pro-rata share.
    function getAvailableCollateralEscrow(bool isToken0) external view returns (uint256 available_) {
        (ProjectedSide memory p,) = LiquidatePreview.projectSide(isToken0);
        (,, available_,) = Availability.projectedPartition(isToken0, p);
    }

    /// @notice One side's standalone supply escrow under the pro-rata attribution, on the same projected ledger.
    /// @dev A LEDGER split, not a payout budget — {UniPoolPairSupply.unlendShares} spends
    /// {UniPoolPairClaim._escrowExitPayoutBase} ({getEscrowPayoutBase}); the attainable exit size for a NAMED
    /// position is {getMaxUnlendShares} / {getMaxUnlendAssets}, which price both exit gates.
    /// @param isToken0 Whether to read the token0 side.
    /// @return available_ The supply escrow's projected pro-rata share.
    function getAvailableSupplyEscrow(bool isToken0) external view returns (uint256 available_) {
        (ProjectedSide memory p,) = LiquidatePreview.projectSide(isToken0);
        (,,, available_) = Availability.projectedPartition(isToken0, p);
    }

    /// @notice The two escrow budgets the gates actually spend, projected onto the ledger their preambles leave.
    /// @dev `orderBase_` is {UniPoolPairClaim.orderEscrowPayoutBase} — the non-lent cancel's admission, a
    /// class-level figure a caller can act on; a lent fill draws as a lent cancel does. `exitBase_` is
    /// {UniPoolPairClaim._escrowExitPayoutBase} PRE-debit: every grown-value exit debits its principal before
    /// reading it, and the debit returns that principal to the base, so this prices the GROWTH leg's cash cover —
    /// an exit paying `principal + yield` fronts `yield − exitBase_` and needs the fronting ceiling for it.
    /// @param isToken0 Whether to read the token0 side.
    /// @return orderBase_ The order class's projected payout budget.
    /// @return exitBase_ The grown-value exit classes' projected payout budget, pre-debit.
    function getEscrowPayoutBase(bool isToken0) external view returns (uint256 orderBase_, uint256 exitBase_) {
        (ProjectedSide memory p,) = LiquidatePreview.projectSide(isToken0);
        (orderBase_, exitBase_) = _projectedPayoutBases(isToken0, p);
    }

    /// @notice What {UniPoolPairFlip.placeLiquidity} would mint and pull, gated at the spot its preamble leaves.
    /// @param tick The cell's tick.
    /// @param amount0Max The most token0 to pull.
    /// @param amount1Max The most token1 to pull.
    /// @return shares_ The shares minted.
    /// @return amount0_ The token0 pulled.
    /// @return amount1_ The token1 pulled.
    function previewLiquidityDeposit(int24 tick, uint128 amount0Max, uint128 amount1Max)
        external
        view
        returns (uint256 shares_, uint256 amount0_, uint256 amount1_)
    {
        LiquidationResult memory settled = LiquidatePreview.previewPreamble();
        uint256 spot = PriceEma.previewSpotPriceWad(
            Utils._getMainStorage(),
            settled.reserve0,
            settled.reserve1,
            settled.liquidatedTicks0 + settled.liquidatedTicks1 != 0
        );
        (shares_, amount0_, amount1_) = Flip.previewLiquidityDeposit(tick, amount0Max, amount1Max, spot);
    }

    /// @notice What {UniPoolPairFlip.closeLiquidity} would pay, all-or-nothing on the order bases its preamble leaves.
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
        (amount0_, amount1_) = Flip.previewLiquidityClose(owner, tick, fractionWad);
        if (amount0_ == 0 && amount1_ == 0) return (0, 0);
        (, ProjectedSide memory side0, ProjectedSide memory side1) = LiquidatePreview.projectPreamble();
        require(
            (amount0_ == 0 || _projectedOrderBase(true, side0) >= amount0_)
                && (amount1_ == 0 || _projectedOrderBase(false, side1) >= amount1_),
            IUniPoolPairCore.UniPoolPairInsufficientLiquidity()
        );
    }

    /// @param isToken0 Whether `p` is the token0 side.
    /// @param p The side's projected ledger.
    /// @return orderBase_ The order class's payout budget on `p`.
    function _projectedOrderBase(bool isToken0, ProjectedSide memory p) private view returns (uint256 orderBase_) {
        (orderBase_,) = _projectedPayoutBases(isToken0, p);
    }

    /// @param isToken0 Whether `p` is the token0 side.
    /// @param p The side's projected ledger.
    /// @return orderBase_ The order class's payout budget on `p`.
    /// @return exitBase_ The grown-value exit classes' payout budget on `p`, pre-debit.
    function _projectedPayoutBases(bool isToken0, ProjectedSide memory p)
        private
        view
        returns (uint256 orderBase_, uint256 exitBase_)
    {
        (uint256 backing, uint256 reserved,) = Claim.projectedExitState(isToken0, p);
        (, uint256 availOrder,,) = Availability.projectedPartition(isToken0, p);
        exitBase_ = backing.zeroFloorSub(reserved);
        // the order class draws its own pro-rata floor plus any true surplus, then a ledger cap: spill-masked
        // surplus is not spendable on growth ({UniPoolPairClaim.orderEscrowPayoutBase})
        uint256 physical = backing.zeroFloorSub(reserved - availOrder);
        uint256 orderBalance = (isToken0 ? Utils._getMainStorage().token0 : Utils._getMainStorage().token1).orderBalance;
        orderBase_ = FixedPointMathLib.min(physical, availOrder + physical.zeroFloorSub(orderBalance));
    }

    /// @notice One side's supply index `L` projected to `block.timestamp` — the value the next state update commits
    /// and an exit in this block prices at ({UniPoolPairState._previewSupplyIndexOf}'s delegatecall twin, so the
    /// views satellite does not inline the multiplier solve).
    /// @param isToken0 Whether to read the token0 side.
    /// @return index_ The side's projected supply index.
    function previewSupplyIndex(bool isToken0) external view returns (uint256 index_) {
        index_ = State._previewSupplyIndexOf(isToken0);
    }

    /// @notice Gets a supplier's standalone single-asset lending position on one token side.
    /// @param supplier The lender address.
    /// @param isToken0 Whether to read the token0 side.
    /// @return raw_ The raw principal still supplied.
    /// @return shares_ The supply shares (yield claim).
    /// @return value_ The underlying value the shares redeem for at the PROJECTED supply index — what an exit in
    /// this block is paid, since every exit door accrues before it prices (the cascade never moves `L`).
    function getSupplyPosition(address supplier, bool isToken0)
        external
        view
        returns (uint128 raw_, uint128 shares_, uint256 value_)
    {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        SupplyPosition storage pos = isToken0 ? s.supply0[supplier] : s.supply1[supplier];
        raw_ = pos.raw;
        shares_ = pos.shares;
        value_ = SupplyIndex._toUnderlying(shares_, State._previewSupplyIndexOf(isToken0));
    }

    /// @notice The two supply satellites ({IUniPoolSupplyToken}) fronting the sides' positions.
    /// @return supplyToken0_ The token0-side satellite.
    /// @return supplyToken1_ The token1-side satellite.
    function getSupplyTokens() external view returns (address supplyToken0_, address supplyToken1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        (supplyToken0_, supplyToken1_) = (s.supplyToken0, s.supplyToken1);
    }

    /// @notice The LP token ({IUniPoolLPToken}) the pair mints and burns liquidity through.
    /// @return lpToken_ The LP token.
    function getLPToken() external view returns (address lpToken_) {
        lpToken_ = Utils._getMainStorage().lpToken;
    }

    /// @notice The supply shares held by all of a side's positions — the side's satellite `totalSupply`.
    /// @param isToken0 Whether to read the token0 side.
    /// @return shares_ The aggregate position shares (`Σ SupplyPosition.shares`, a subset of `totalSupplyShares`).
    function getSupplyPositionShares(bool isToken0) external view returns (uint128 shares_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        shares_ = (isToken0 ? s.token0 : s.token1).supplyPositionShares;
    }

    /// @notice The per-side LP claim basis a mint prices against ({UniPoolPairState._lpMintBasis}), off the
    /// satellite so the mint-basis math is linked rather than compiled into it.
    /// @return basis0_ The token0 basis (raw units).
    /// @return basis1_ The token1 basis (raw units).
    function getMintBasis() external view returns (uint256 basis0_, uint256 basis1_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        basis0_ = State._lpMintBasis(s.token0);
        basis1_ = State._lpMintBasis(s.token1);
    }

    /// @notice One supplier's position shares — the satellite `balanceOf`, without {getSupplyPosition}'s projection.
    /// @param supplier The lender address.
    /// @param isToken0 Whether to read the token0 side.
    /// @return shares_ The supply shares of the position.
    function getSupplyPositionSharesOf(address supplier, bool isToken0) external view returns (uint128 shares_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        shares_ = (isToken0 ? s.supply0[supplier] : s.supply1[supplier]).shares;
    }

    /// @notice Lowest populated loan tick at or above the side's `lowestTick` bound; `type(int24).max` when none.
    /// @param isToken0 Whether to consider token0 loans.
    /// @return tick_ The lowest populated tick at or above the bound.
    function findLowestTick(bool isToken0) external view returns (int24 tick_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        TokenStorage storage token = isToken0 ? s.token0 : s.token1;
        // the no-loan sentinel `int24.max` indexes below the search floor: found as none, returned as is
        tick_ = State._findLowestTick(token.tickBitmap, token.lowestTick, s.tickGrid);
    }
}
