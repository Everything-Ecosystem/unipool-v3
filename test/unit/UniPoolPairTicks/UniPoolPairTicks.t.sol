// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { TickGrid, TickId } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolBitmap } from "../../../src/libraries/UniPoolBitmap.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

/// @title The saturating price→tick sentinels. `Ticks.calcTickAtPrice` scales the price
/// UP by the interest multiplier (`price·M/RAY`) before the TickMath conversion; with the multiplier compounding
/// while positions idle, the adjusted price can exit TickMath's finite `[MIN_PRICE, MAX_PRICE]` domain. Forwarding the
/// out-of-domain price would revert (`TickMathInvalidPrice`) and brick the liquidation threshold, and with it every
/// liquidation/borrow preamble. The conversion saturates:
///  - above `MAX_PRICE` → `MAX_TICK`, at-or-above every storable tick (every stored tick, borrow and order alike, is
///    `< MAX_TICK` by {UniPoolPairTicks._calcTickRangeBounds}), so every stored loan is liquidatable and no new
///    borrow can clear
///    the `currentTick + tickBuffer` gate — and `+ 1` stays int24-safe for
/// {UniPoolPairAvailability.getAvailableBorrow}; - below `MIN_PRICE` → `MIN_TICK − 1`, strictly below every
/// storable tick, so nothing is liquidatable and
///    borrows above the sentinel stay valid — mirroring {UniPoolPairLiquidate._drainedOrientationTick}'s
///    orientation semantics at the tick-domain (rather than curve-domain) boundary.
/// The band helper is the ONE tick-domain policy — `[MIN_TICK, MAX_TICK)` for borrow liquidation ticks and order
/// ticks alike ({UniPoolPairLimitOrder.placeOrder} enforces the same bounds) — so the ceiling the sentinel relies on
/// is rejected for every caller, covered here alongside the sentinels.
contract UniPoolPairTicksTest is Test {
    uint256 constant RAY = 1e27;

    uint64 internal constant BASIS_POINT_LN_BASE = 99_995_000_333_308;

    uint256 internal constant BASIS_POINT_MIN_PRICE = 10_000;

    uint256 internal constant LAST_MULTIPLIER_ROUNDING_UP_TO_THE_FLOOR =
        (OnePercentGrid.MIN_PRICE * RAY - 1) / (OnePercentGrid.MIN_PRICE - 1);

    int24 internal constant INDEX_SPAN_MIN = -8_355_840;

    uint256 internal constant HOME = UniPoolBitmap.HOME_REGION;

    function test_tickAndPriceDomainCeilingsMatch() public pure {
        assertEq(TickMath._calcPriceAtTick(OnePercentGrid.MAX_TICK, OnePercentGrid.GRID), TickMath.MAX_PRICE);
        assertEq(TickMath._calcPriceAtTick(OnePercentGrid.MIN_TICK, OnePercentGrid.GRID), OnePercentGrid.MIN_PRICE);
    }

    function test_calcTickAtPrice_saturatesToMaxTickAboveDomain() public pure {
        assertEq(
            Ticks._calcTickAtPrice(TickMath.MAX_PRICE, 2 * RAY, RAY, false, OnePercentGrid.GRID),
            OnePercentGrid.MAX_TICK,
            "an in-domain price pushed out by the multiplier saturates"
        );
        assertEq(
            Ticks._calcTickAtPrice(TickMath.MAX_PRICE + 1, RAY, RAY, true, OnePercentGrid.GRID),
            OnePercentGrid.MAX_TICK,
            "a raw out-of-domain price saturates even at M == RAY"
        );
        assertEq(
            Ticks._calcTickAtPrice(2e27, 4e76, RAY, false, OnePercentGrid.GRID),
            OnePercentGrid.MAX_TICK,
            "a compounded multiplier: price ~2e27 with M ~4e76 saturates instead of reverting"
        );
        assertEq(
            Ticks._calcTickAtPrice(type(uint256).max, State.MAX_INTEREST_MULTIPLIER, RAY, true, OnePercentGrid.GRID),
            OnePercentGrid.MAX_TICK,
            "the extreme corner is overflow-free (the predicate compares in threshold space)"
        );
    }

    function test_calcTickAtPrice_saturatesBelowMinTickUnderDomain() public pure {
        assertEq(
            Ticks._calcTickAtPrice(OnePercentGrid.MIN_PRICE - 1, RAY, RAY, false, OnePercentGrid.GRID),
            OnePercentGrid.MIN_TICK - 1,
            "just under MIN_PRICE lands strictly below every storable tick"
        );
        assertEq(
            Ticks._calcTickAtPrice(1, RAY, RAY, true, OnePercentGrid.GRID),
            OnePercentGrid.MIN_TICK - 1,
            "1 wei saturates low"
        );
        assertEq(
            Ticks._calcTickAtPrice(0, RAY, RAY, false, OnePercentGrid.GRID),
            OnePercentGrid.MIN_TICK - 1,
            "zero saturates low"
        );
    }

    function test_calcTickAtPrice_domainBoundariesStayExact() public pure {
        assertEq(
            Ticks._calcTickAtPrice(TickMath.MAX_PRICE, RAY, RAY, false, OnePercentGrid.GRID),
            OnePercentGrid.MAX_TICK,
            "MAX_PRICE at M == RAY still resolves exactly (no early saturation)"
        );
        assertEq(
            Ticks._calcTickAtPrice(OnePercentGrid.MIN_PRICE, RAY, RAY, false, OnePercentGrid.GRID),
            OnePercentGrid.MIN_TICK,
            "MIN_PRICE at M == RAY still resolves exactly (the sentinel is strictly below it)"
        );
    }

    function testFuzz_calcTickAtPrice_neverRevertsAndStaysInSentinelRange(uint256 price, uint256 m, bool roundUp)
        public
        pure
    {
        m = bound(m, RAY, State.MAX_INTEREST_MULTIPLIER);
        int24 tick = Ticks._calcTickAtPrice(price, m, RAY, roundUp, OnePercentGrid.GRID);
        assertLe(tick, OnePercentGrid.MAX_TICK, "never above the high sentinel");
        assertGe(tick, OnePercentGrid.MIN_TICK - 1, "never below the low sentinel");
    }

    function testFuzz_calcTickAtPrice_monotoneInMultiplier(uint256 price, uint256 m1, uint256 m2, bool roundUp)
        public
        pure
    {
        price = bound(price, 1, TickMath.MAX_PRICE);
        m1 = bound(m1, RAY, State.MAX_INTEREST_MULTIPLIER);
        m2 = bound(m2, m1, State.MAX_INTEREST_MULTIPLIER);
        assertLe(
            Ticks._calcTickAtPrice(price, m1, RAY, roundUp, OnePercentGrid.GRID),
            Ticks._calcTickAtPrice(price, m2, RAY, roundUp, OnePercentGrid.GRID),
            "the liquidation clock only moves forward with interest, saturation included"
        );
    }

    function testFuzz_calcTickAtPrice_monotoneInPrice(uint256 price1, uint256 price2, uint256 m, bool roundUp)
        public
        pure
    {
        m = bound(m, RAY, State.MAX_INTEREST_MULTIPLIER);
        price2 = bound(price2, price1, type(uint256).max);
        assertLe(
            Ticks._calcTickAtPrice(price1, m, RAY, roundUp, OnePercentGrid.GRID),
            Ticks._calcTickAtPrice(price2, m, RAY, roundUp, OnePercentGrid.GRID),
            "tick ordering follows price ordering across the sentinel boundaries"
        );
    }

    function test_calcTickRangeBounds_rejectsTheCeilingTick() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        this.rangeBounds(OnePercentGrid.MAX_TICK);
    }

    function test_calcTickRangeBounds_rejectsOutsideTheTickDomain() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        this.rangeBounds(OnePercentGrid.MAX_TICK + 1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        this.rangeBounds(OnePercentGrid.MIN_TICK - 1);
    }

    function testFuzz_calcTickRangeBounds_priceableBandForEveryStoredTick(int16 tick) public pure {
        tick = int16(bound(int256(tick), OnePercentGrid.MIN_TICK, OnePercentGrid.MAX_TICK - 1));
        (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(tick, OnePercentGrid.GRID);
        assertLe(lower, tick, "the band starts at or below its tick");
        assertLt(tick, upper, "the band contains its tick");
        assertLe(upper, OnePercentGrid.MAX_TICK, "the band never prices above the ceiling");
        assertGe(lower, OnePercentGrid.MIN_TICK, "the band never starts below the floor");
    }

    function rangeBounds(int24 tick) external pure returns (int24 lower_, int24 upper_) {
        (lower_, upper_) = Ticks._calcTickRangeBounds(tick, OnePercentGrid.GRID);
    }

    function priceAtTick(int24 tick, uint256 multiplier, bool roundUp, TickGrid grid)
        external
        pure
        returns (uint256 price_)
    {
        price_ = Ticks._calcPriceAtTick(tick, multiplier, RAY, roundUp, grid);
    }

    function _expectPriceTooSmall(int24 tick, uint256 multiplier, bool roundUp, TickGrid grid) internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairPriceTooSmall.selector);
        this.priceAtTick(tick, multiplier, roundUp, grid);
    }

    function test_calcPriceAtTick_lowestTickAtParIsTheGridFloorInBothRoundings() public view {
        assertEq(TickMath._minPrice(OnePercentGrid.GRID), OnePercentGrid.MIN_PRICE);
        assertEq(this.priceAtTick(OnePercentGrid.MIN_TICK, RAY, false, OnePercentGrid.GRID), OnePercentGrid.MIN_PRICE);
        assertEq(this.priceAtTick(OnePercentGrid.MIN_TICK, RAY, true, OnePercentGrid.GRID), OnePercentGrid.MIN_PRICE);
    }

    function test_calcPriceAtTick_lowestTickRoundedDownRevertsPriceTooSmallOnOneWeiOfInterest() public {
        _expectPriceTooSmall(OnePercentGrid.MIN_TICK, RAY + 1, false, OnePercentGrid.GRID);
    }

    function test_calcPriceAtTick_lowestTickRoundedUpHoldsTheFloorUntilTheQuotientLosesAWholeWei() public {
        assertEq(
            this.priceAtTick(OnePercentGrid.MIN_TICK, RAY + 1, true, OnePercentGrid.GRID), OnePercentGrid.MIN_PRICE
        );
        assertEq(
            this.priceAtTick(
                OnePercentGrid.MIN_TICK, LAST_MULTIPLIER_ROUNDING_UP_TO_THE_FLOOR, true, OnePercentGrid.GRID
            ),
            OnePercentGrid.MIN_PRICE
        );

        _expectPriceTooSmall(
            OnePercentGrid.MIN_TICK, LAST_MULTIPLIER_ROUNDING_UP_TO_THE_FLOOR + 1, true, OnePercentGrid.GRID
        );
    }

    function test_calcPriceAtTick_lowestTickAtTwiceTheMultiplierRevertsPriceTooSmallInBothRoundings() public {
        _expectPriceTooSmall(OnePercentGrid.MIN_TICK, 2 * RAY, false, OnePercentGrid.GRID);
        _expectPriceTooSmall(OnePercentGrid.MIN_TICK, 2 * RAY, true, OnePercentGrid.GRID);
    }

    function test_calcPriceAtTick_atTwiceTheMultiplierTheFirstTickBackOnTheFloorIsSeventyTicksUpRoundedDown() public {
        assertEq(TickMath._calcPriceAtTick(OnePercentGrid.MIN_TICK + 69, OnePercentGrid.GRID), 199);
        assertEq(TickMath._calcPriceAtTick(OnePercentGrid.MIN_TICK + 70, OnePercentGrid.GRID), 201);
        assertEq(
            this.priceAtTick(OnePercentGrid.MIN_TICK + 70, 2 * RAY, false, OnePercentGrid.GRID),
            OnePercentGrid.MIN_PRICE
        );

        _expectPriceTooSmall(OnePercentGrid.MIN_TICK + 69, 2 * RAY, false, OnePercentGrid.GRID);
    }

    function test_calcPriceAtTick_atTwiceTheMultiplierTheFirstTickBackOnTheFloorIsSixtyNineTicksUpRoundedUp() public {
        assertEq(TickMath._calcPriceAtTick(OnePercentGrid.MIN_TICK + 68, OnePercentGrid.GRID), 197);
        assertEq(
            this.priceAtTick(OnePercentGrid.MIN_TICK + 69, 2 * RAY, true, OnePercentGrid.GRID), OnePercentGrid.MIN_PRICE
        );

        _expectPriceTooSmall(OnePercentGrid.MIN_TICK + 68, 2 * RAY, true, OnePercentGrid.GRID);
    }

    function test_calcPriceAtTick_twoAdjacentTicksResolveToOnePriceAboveTheFloorOnceInterestAccrues() public view {
        uint256 onePercentOfInterest = RAY * 101 / 100;
        assertEq(this.priceAtTick(OnePercentGrid.MIN_TICK + 1, RAY, false, OnePercentGrid.GRID), 101);
        assertEq(this.priceAtTick(OnePercentGrid.MIN_TICK + 2, RAY, false, OnePercentGrid.GRID), 102);

        assertEq(
            this.priceAtTick(OnePercentGrid.MIN_TICK + 1, onePercentOfInterest, false, OnePercentGrid.GRID),
            OnePercentGrid.MIN_PRICE
        );
        assertEq(
            this.priceAtTick(OnePercentGrid.MIN_TICK + 2, onePercentOfInterest, false, OnePercentGrid.GRID),
            OnePercentGrid.MIN_PRICE
        );
        assertEq(
            this.priceAtTick(OnePercentGrid.MIN_TICK, onePercentOfInterest, true, OnePercentGrid.GRID),
            OnePercentGrid.MIN_PRICE
        );
        assertEq(
            this.priceAtTick(OnePercentGrid.MIN_TICK + 1, onePercentOfInterest, true, OnePercentGrid.GRID),
            OnePercentGrid.MIN_PRICE
        );
    }

    function test_calcPriceAtTick_theFloorIsTheGridsOwnLowestPrice() public {
        TickGrid grid = TickMath._buildGrid(BASIS_POINT_LN_BASE, 10);
        int24 minTick = TickMath._minTick(grid);
        assertEq(TickMath._minPrice(grid), BASIS_POINT_MIN_PRICE);
        assertEq(this.priceAtTick(minTick, RAY, false, grid), BASIS_POINT_MIN_PRICE);
        assertEq(this.priceAtTick(minTick, RAY, true, grid), BASIS_POINT_MIN_PRICE);
        assertEq(
            this.priceAtTick(minTick, (BASIS_POINT_MIN_PRICE * RAY - 1) / (BASIS_POINT_MIN_PRICE - 1), true, grid),
            BASIS_POINT_MIN_PRICE
        );

        _expectPriceTooSmall(minTick, RAY + 1, false, grid);
        _expectPriceTooSmall(minTick, (BASIS_POINT_MIN_PRICE * RAY - 1) / (BASIS_POINT_MIN_PRICE - 1) + 1, true, grid);
    }

    function test_calcTickId_minTickDecodesWithItsSign() public pure {
        uint256 id = TickId.unwrap(Ticks._calcTickId(OnePercentGrid.MIN_TICK, type(uint232).max));
        assertEq(int24(uint24(id >> 232)), OnePercentGrid.MIN_TICK, "tick");
        assertEq(id & type(uint232).max, type(uint232).max, "version");
        assertEq(id >> 232, (uint256(1) << 24) - 3702, "the 24-bit two's complement of -3702");
    }

    function testFuzz_calcTickId_packsTheTickAboveTheVersion(int24 tick, uint232 version) public pure {
        uint256 id = TickId.unwrap(Ticks._calcTickId(tick, version));
        assertEq(int24(uint24(id >> 232)), tick, "tick in the top 24 bits");
        assertEq(id & type(uint232).max, version, "version in the low 232 bits");
        assertEq(id, (uint256(int256(tick)) << 232) | version, "the sign-extended tick shifted above the version");
    }

    function testFuzz_calcBitmapIndex_roundTripsOverItsSpan(int24 tick) public pure {
        tick = int24(bound(int256(tick), INDEX_SPAN_MIN, type(int24).max));
        uint256 index = Utils._calcBitmapIndex(tick);
        assertGe(index, 32_768, "above the wrapped indices");
        assertLe(index, type(uint24).max, "inside the bitmap");
        assertEq(Utils._calcTickFromIndex(index), tick, "round trip");
    }

    function testFuzz_calcBitmapIndex_strictlyDecreasesOverItsSpan(int24 lower, int24 higher) public pure {
        lower = int24(bound(int256(lower), INDEX_SPAN_MIN, int256(type(int24).max) - 1));
        higher = int24(bound(int256(higher), int256(lower) + 1, type(int24).max));
        assertGt(Utils._calcBitmapIndex(lower), Utils._calcBitmapIndex(higher), "a higher tick gets a lower index");
    }

    function testFuzz_calcBitmapIndex_homeRegionIsExactlyTheInt16Range(int24 tick) public pure {
        bool inHome = Utils._calcBitmapIndex(tick) >> 16 == HOME;
        assertEq(inHome, tick >= type(int16).min && tick <= type(int16).max, "home region <=> int16 tick");
    }

    function testFuzz_calcBitmapIndex_everyInt24StaysInsideTheBitmap(int24 tick) public pure {
        assertLe(Utils._calcBitmapIndex(tick), type(uint24).max, "inside the bitmap");
    }

    function test_calcBitmapIndex_spanEdges() public pure {
        assertEq(Utils._calcBitmapIndex(type(int24).max), 32_768, "int24 max");
        assertEq(Utils._calcBitmapIndex(type(int24).max) >> 16, 0, "int24 max lands in region 0");
        assertEq(Utils._calcBitmapIndex(INDEX_SPAN_MIN), type(uint24).max, "span floor");
        assertEq(Utils._calcBitmapIndex(INDEX_SPAN_MIN - 1), 0, "first wrapped tick");
        assertEq(Utils._calcBitmapIndex(type(int24).min), 32_767, "int24 min wraps below int24 max");
        assertEq(Utils._calcBitmapIndex(type(int16).min), (HOME << 16) | 0xffff, "int16 min");
        assertEq(Utils._calcBitmapIndex(type(int16).max), HOME << 16, "int16 max");
    }

    function test_calcBitmapIndex_tickDomainLiesInTheHomeRegion() public pure {
        assertEq(Utils._calcBitmapIndex(OnePercentGrid.MIN_TICK) >> 16, HOME, "MIN_TICK");
        assertEq(Utils._calcBitmapIndex(OnePercentGrid.MAX_TICK) >> 16, HOME, "MAX_TICK");
    }

    /// @notice The tick-price `Y` pin. Under this pin the liquidation-price kernel prices
    /// INTEREST-ONLY: `A = 1.01^tick / M`, with the collateral-side yield accumulator `Y` pinned to `RAY`. Collateral
    /// yield therefore no longer geometrically loosens the liquidation clock / required collateral (it is paid as CASH
    /// at exit instead — the productive-collateral fold), and the clock cannot be manipulated by pumping
    /// collateral-side
    /// utilization to grow `L_c`. {UniPoolPairTicks._calcPriceAtTick}/{_calcTickAtPrice} keep the `yieldAccumulator`
    /// parameter for ABI/signature compatibility but IGNORE it, so no caller can un-pin the clock. These unit tests
    /// prove the kernel is `Y`-independent (the single chokepoint every price site flows through) and round-trip
    /// consistent.
    /* ─────────────────────────── calcPriceAtTick ignores Y
    ─────────────────────────── */

    /// @notice The liquidation price is INDEPENDENT of the passed `yieldAccumulator`: two arbitrary `Y` values give
    /// the exact same price (or revert identically), because the kernel prices interest-only at `Y ≡ RAY`.
    function testFuzz_calcPriceAtTick_ignoresY(int16 tick, uint256 m, uint256 y1, uint256 y2, bool roundUp) public {
        tick = int16(bound(int256(tick), OnePercentGrid.MIN_TICK, OnePercentGrid.MAX_TICK));
        m = bound(m, RAY, 1000 * RAY); // interest multiplier ≥ RAY (monotone up-only)
        y1 = bound(y1, 1, type(uint128).max);
        y2 = bound(y2, 1, type(uint128).max);
        (bool ok1, uint256 p1) = _tryPrice(tick, m, y1, roundUp);
        (bool ok2, uint256 p2) = _tryPrice(tick, m, y2, roundUp);
        assertEq(ok1, ok2, "Y must not change revert behavior (kernel ignores Y)");
        if (ok1) {
            assertEq(p1, p2, "calcPriceAtTick prices interest-only: Y is inert");
            // and both equal the explicit RAY-pinned price
            assertEq(
                p1, Ticks._calcPriceAtTick(tick, m, RAY, roundUp, OnePercentGrid.GRID), "price == the Y==RAY price"
            );
        }
    }

    /// @notice The tick-at-price conversion is likewise `Y`-independent (the inverse kernel, pinned in lockstep).
    function testFuzz_calcTickAtPrice_ignoresY(uint256 price, uint256 m, uint256 y1, uint256 y2, bool roundUp) public {
        price = bound(price, OnePercentGrid.MIN_PRICE, TickMath.MAX_PRICE);
        m = bound(m, RAY, 1000 * RAY);
        y1 = bound(y1, 1, type(uint128).max);
        y2 = bound(y2, 1, type(uint128).max);
        (bool ok1, int24 t1) = _tryTick(price, m, y1, roundUp);
        (bool ok2, int24 t2) = _tryTick(price, m, y2, roundUp);
        assertEq(ok1, ok2, "Y must not change revert behavior");
        if (ok1) {
            assertEq(t1, t2, "calcTickAtPrice is interest-only: Y is inert");
        }
    }

    /* ─────────────────────────── manipulation resistance (the
    point) ─────────────────────────── */

    /// @notice THE GUARANTEE: growing the collateral-side supply index `L_c` (what pumping collateral-side
    /// utilization does) does NOT move a loan's liquidation price. Before the pin, `A = 1.01^tick · L_c / M` rose with
    /// `L_c`, handing the borrower an unearned longer runway; with the pin the price is frozen to interest-only
    /// regardless of `L_c`. Concrete: a tick priced with `L_c = RAY`, `2·RAY`, `10·RAY`, `type(uint128).max` is
    /// identical.
    function test_calcPriceAtTick_insensitiveToCollateralYield() public pure {
        int24 tick = 200;
        uint256 m = 2 * RAY; // some accrued borrower interest
        uint256 base = Ticks._calcPriceAtTick(tick, m, RAY, true, OnePercentGrid.GRID);
        assertEq(
            Ticks._calcPriceAtTick(tick, m, 2 * RAY, true, OnePercentGrid.GRID),
            base,
            "2x collateral yield: price unchanged"
        );
        assertEq(
            Ticks._calcPriceAtTick(tick, m, 10 * RAY, true, OnePercentGrid.GRID),
            base,
            "10x collateral yield: price unchanged"
        );
        assertEq(
            Ticks._calcPriceAtTick(tick, m, type(uint128).max, true, OnePercentGrid.GRID),
            base,
            "extreme collateral yield: price unchanged"
        );
        // and it is exactly the interest-only price 1.01^tick / M (rounded up)
        assertEq(
            base,
            _mulDivUp(TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), RAY, m),
            "price == 1.01^tick * RAY / M (interest-only)"
        );
    }

    /* ─────────────────────────── round-trip consistency
    ─────────────────────────── */

    /// @notice tick -> price -> tick recovers the tick within 1 (the pin keeps the two kernels inverse, so the
    /// current-tick and per-loan liquidation tick live in the SAME space — the pin<->price-band consistency need).
    /// The
    /// residual +/-1 is TickMath's inherent boundary rounding of the interest-multiplier division, NOT the pin
    /// (which uses the SAME RAY constant in both kernels, so they are inverse by construction).
    function testFuzz_tickPriceRoundTrip(int16 tick, uint256 m) public {
        tick = int16(bound(int256(tick), OnePercentGrid.MIN_TICK, OnePercentGrid.MAX_TICK - 1));
        m = bound(m, RAY, _maxMultiplierKeepingResolution(tick));
        (bool ok, uint256 price) = _tryPrice(tick, m, RAY, false);
        vm.assume(ok);
        int24 back = Ticks._calcTickAtPrice(price, m, RAY, false, OnePercentGrid.GRID);
        assertApproxEqAbs(int256(back), int256(tick), 1, "tick -> price -> tick recovers the tick within rounding");
    }

    /* ─────────────────────────── helpers
    ─────────────────────────── */

    function _maxMultiplierKeepingResolution(int24 tick) internal pure returns (uint256 mMax_) {
        uint256 floorPrice = 10 * OnePercentGrid.MIN_PRICE;
        uint256 p = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        if (p >= 1000 * floorPrice) return 1000 * RAY;
        mMax_ = p * RAY / floorPrice;
        if (mMax_ < RAY) mMax_ = RAY;
    }

    function _tryPrice(int24 tick, uint256 m, uint256 y, bool up) internal view returns (bool ok_, uint256 price_) {
        try this.priceAt(tick, m, y, up) returns (uint256 p) {
            return (true, p);
        } catch {
            return (false, 0);
        }
    }

    function _tryTick(uint256 price, uint256 m, uint256 y, bool up) internal view returns (bool ok_, int24 tick_) {
        try this.tickAt(price, m, y, up) returns (int24 t) {
            return (true, t);
        } catch {
            return (false, int16(0));
        }
    }

    function priceAt(int24 tick, uint256 m, uint256 y, bool up) external pure returns (uint256) {
        return Ticks._calcPriceAtTick(tick, m, y, up, OnePercentGrid.GRID);
    }

    function tickAt(uint256 price, uint256 m, uint256 y, bool up) external pure returns (int24) {
        return Ticks._calcTickAtPrice(price, m, y, up, OnePercentGrid.GRID);
    }

    function _mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256) {
        return (a * b + d - 1) / d;
    }
}
