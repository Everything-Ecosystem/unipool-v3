// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { UniPoolCapacityModelCurve } from "../../../src/models/UniPoolCapacityModelCurve.sol";
import { CapacityHintForge as Forge } from "../../utils/CapacityHintForge.sol";
import { UniPoolCapacityModelCurveWideFixture } from "./UniPoolCapacityModelCurveWideFixture.sol";

contract UniPoolCapacityModelCurveHintsLowerBoundTest is UniPoolCapacityModelCurveWideFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant FAMILY_PRODUCED = 0;
    uint256 internal constant FAMILY_NUDGED = 1;
    uint256 internal constant FAMILY_EDGE = 2;
    uint256 internal constant FAMILY_WINDOW = 3;
    uint256 internal constant FAMILY_GARBAGE = 4;
    uint256 internal constant FAMILIES = 5;

    function _trySearch(ICapacityModel.BorrowCapacityContext memory ctx)
        internal
        view
        returns (bool ok, uint256 tickCap, uint256 rangeCap)
    {
        try model.curveBorrowCapacities(ctx) returns (uint256 t, uint256 r) {
            (ok, tickCap, rangeCap) = (true, t, r);
        } catch { }
    }

    function _trySearchOrder(ICapacityModel.OrderCapacityContext memory ctx)
        internal
        view
        returns (bool ok, uint256 tickCap, uint256 rangeCap)
    {
        try model.curveOrderCapacities(ctx) returns (uint256 t, uint256 r) {
            (ok, tickCap, rangeCap) = (true, t, r);
        } catch { }
    }

    function _isRejection(bytes memory reason) internal pure returns (bool rejection_) {
        bytes4 selector = bytes4(reason);
        rejection_ = selector == UniPoolCapacityModelCurve.UniPoolCapacityModelCurveHintRejected.selector
            || selector == UniPoolCapacityModelCurve.UniPoolCapacityModelCurveDomain.selector;
    }

    function _tryBorrow(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (bool ok, uint256 tickCap, uint256 rangeCap)
    {
        try model.curveBorrowCapacitiesHinted(ctx, legs) returns (uint256 t, uint256 r) {
            (ok, tickCap, rangeCap) = (true, t, r);
        } catch (bytes memory reason) {
            if (!_isRejection(reason)) {
                (bool searched,,) = _trySearch(ctx);
                assertFalse(searched, "a hinted query fails other than as rejected only where the search fails too");
            }
        }
    }

    function _tryOrder(ICapacityModel.OrderCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (bool ok, uint256 tickCap, uint256 rangeCap)
    {
        try model.curveOrderCapacitiesHinted(ctx, legs) returns (uint256 t, uint256 r) {
            (ok, tickCap, rangeCap) = (true, t, r);
        } catch (bytes memory reason) {
            if (!_isRejection(reason)) {
                (bool searched,,) = _trySearchOrder(ctx);
                assertFalse(searched, "a hinted query fails other than as rejected only where the search fails too");
            }
        }
    }

    function _producedBorrow(ICapacityModel.BorrowCapacityContext memory ctx) internal view returns (uint256 legs_) {
        try model.curveBorrowHints(ctx) returns (uint256 h) {
            legs_ = h;
        } catch {
            legs_ = _referenceBorrow(ctx, PRODUCER_POSITION);
        }
    }

    function _producedOrder(ICapacityModel.OrderCapacityContext memory ctx) internal view returns (uint256 legs_) {
        try model.curveOrderHints(ctx) returns (uint256 h) {
            legs_ = h;
        } catch {
            legs_ = _referenceOrder(ctx, PRODUCER_POSITION);
        }
    }

    function _nudged(uint256 legs, uint256 seed) internal pure returns (uint256 out) {
        out = legs;
        for (uint256 leg; leg < 4; ++leg) {
            uint256 k0 = Forge.lane(legs, leg);
            if (k0 == 0) continue;
            uint256 step = 1 << ((seed >> (8 * leg)) % 57);
            bool up = (seed >> (64 + leg)) & 1 == 1;
            uint256 k = up ? FixedPointMathLib.min(k0 + step, type(uint64).max) : (k0 > step ? k0 - step : 1);
            out = Forge.withLane(out, leg, k);
        }
    }

    function _movedLane(uint256 legs, uint256 leg, bool up, uint256 off) internal pure returns (uint256 k_) {
        uint256 k0 = Forge.lane(legs, leg);
        k_ = up ? k0 + off : (k0 > off ? k0 - off : 0);
        if (k_ >= (1 << 63)) k_ = 0;
    }

    function _acceptsBorrow(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs, uint256 leg, uint256 k)
        internal
        view
        returns (bool ok_)
    {
        if (k == 0) return false;
        (ok_,,) = _tryBorrow(ctx, Forge.withLane(legs, leg, k));
    }

    function _edgeBorrow(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs, uint256 leg, bool up)
        internal
        view
        returns (uint256 k_)
    {
        uint256 lo;
        uint256 hi = 1;
        while (hi < (1 << 62) && _acceptsBorrow(ctx, legs, leg, _movedLane(legs, leg, up, hi))) {
            lo = hi;
            hi <<= 1;
        }
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (_acceptsBorrow(ctx, legs, leg, _movedLane(legs, leg, up, mid))) lo = mid;
            else hi = mid;
        }
        k_ = _movedLane(legs, leg, up, lo);
    }

    function _borrowFamily(ICapacityModel.BorrowCapacityContext memory ctx, uint256 produced, uint256 seed)
        internal
        view
        returns (uint256 legs_)
    {
        uint256 family = seed % FAMILIES;
        if (family == FAMILY_PRODUCED) return produced;
        if (family == FAMILY_NUDGED) return _nudged(produced, seed >> 8);
        if (family == FAMILY_GARBAGE) return uint256(keccak256(abi.encode(seed)));
        if (family == FAMILY_WINDOW) return _referenceBorrow(ctx, int256(bound(seed >> 8, 0, 8e18)) - 3e18);
        legs_ = produced;
        for (uint256 leg; leg < 4; ++leg) {
            if (Forge.lane(produced, leg) == 0) continue;
            legs_ = Forge.withLane(legs_, leg, _edgeBorrow(ctx, produced, leg, (seed >> (16 + leg)) & 1 == 1));
        }
    }

    function _orderFamily(ICapacityModel.OrderCapacityContext memory ctx, uint256 produced, uint256 seed)
        internal
        view
        returns (uint256 legs_)
    {
        uint256 family = seed % FAMILIES;
        if (family == FAMILY_PRODUCED || family == FAMILY_EDGE) return produced;
        if (family == FAMILY_NUDGED) return _nudged(produced, seed >> 8);
        if (family == FAMILY_GARBAGE) return uint256(keccak256(abi.encode(seed)));
        legs_ = _referenceOrder(ctx, int256(bound(seed >> 8, 0, 8e18)) - 3e18);
    }

    function _assertBorrowLowerBound(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs) internal view {
        if (legs == 0) return;
        (bool ok, uint256 tickCap, uint256 rangeCap) = _tryBorrow(ctx, legs);
        if (!ok) return;
        (bool searched, uint256 searchTick, uint256 searchRange) = _trySearch(ctx);
        assertTrue(searched, "the search never fails closed where a hint certifies");
        assertLe(tickCap, searchTick, "a certified hint never prices more tick capacity than the search");
        assertLe(rangeCap, searchRange, "a certified hint never prices more range capacity than the search");
    }

    function _assertOrderLowerBound(ICapacityModel.OrderCapacityContext memory ctx, uint256 legs) internal view {
        if (legs == 0) return;
        (bool ok, uint256 tickCap, uint256 rangeCap) = _tryOrder(ctx, legs);
        if (!ok) return;
        (bool searched, uint256 searchTick, uint256 searchRange) = _trySearchOrder(ctx);
        assertTrue(searched, "the search never fails closed where a hint certifies");
        assertLe(tickCap, searchTick, "a certified hint never prices more tick capacity than the search");
        assertLe(rangeCap, searchRange, "a certified hint never prices more range capacity than the search");
    }

    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_curveBorrowCapacitiesHinted_anyCertifiedHintIsALowerBoundOfTheSearch(
        Shape memory z,
        uint256 hintSeed
    ) public view {
        (ICapacityModel.BorrowCapacityContext memory ctx, bool built) = _wideBorrowCtx(z, false);
        vm.assume(built);
        uint256 produced = _producedBorrow(ctx);
        _assertBorrowLowerBound(ctx, produced);
        _assertBorrowLowerBound(ctx, _referenceBorrow(ctx, PRODUCER_POSITION));
        _assertBorrowLowerBound(ctx, _borrowFamily(ctx, produced, hintSeed));
        _assertBorrowLowerBound(ctx, _borrowFamily(ctx, produced, uint256(keccak256(abi.encode(hintSeed)))));
    }

    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_curveBorrowCapacitiesHinted_anyCertifiedHintIsALowerBoundAcrossPriceScales(
        bool isToken0,
        uint256 exponentSeed,
        uint256 mantissaSeed,
        uint256 distanceSeed,
        uint256 hintSeed
    ) public view {
        uint256 priceScale = _priceScale(exponentSeed, mantissaSeed);
        vm.assume(isToken0 ? priceScale <= 1e24 : priceScale >= 1e12);
        (ICapacityModel.BorrowCapacityContext memory ctx,) =
            _balancedContext(isToken0, priceScale, bound(distanceSeed, MIN_SPOT_DISTANCE, 2600));
        uint256 produced = _producedBorrow(ctx);
        _assertBorrowLowerBound(ctx, produced);
        _assertBorrowLowerBound(ctx, _referenceBorrow(ctx, PRODUCER_POSITION));
        _assertBorrowLowerBound(ctx, _borrowFamily(ctx, produced, hintSeed));
    }

    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_curveOrderCapacitiesHinted_anyCertifiedHintIsALowerBoundOfTheSearch(
        Shape memory z,
        uint256 hintSeed
    ) public view {
        (ICapacityModel.OrderCapacityContext memory ctx, bool built) = _wideOrderCtx(z, false);
        vm.assume(built);
        uint256 produced = _producedOrder(ctx);
        _assertOrderLowerBound(ctx, produced);
        _assertOrderLowerBound(ctx, _referenceOrder(ctx, PRODUCER_POSITION));
        _assertOrderLowerBound(ctx, _orderFamily(ctx, produced, hintSeed));
        _assertOrderLowerBound(ctx, _orderFamily(ctx, produced, uint256(keccak256(abi.encode(hintSeed)))));
    }

    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_curveBorrowCapacities_neverFailsClosedWhereEveryLegIsPriceable(Shape memory z) public view {
        z.gammaSeed |= 1 << 128;
        ICapacityModel.BorrowCapacityContext memory ctx = _priceableBorrowCtx(z);
        assertTrue(
            _priceable(this.borrowLegsOf(ctx), ctx.rangeLower < ctx.rangeUpper, !ctx.isToken0),
            "every leg of the built loan is priceable"
        );
        (bool searched,,) = _trySearch(ctx);
        assertTrue(searched, "the search ends on every priceable leg of a curve up to the knee");
    }

    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_curveOrderCapacities_neverFailsClosedWhereEveryLegIsPriceable(Shape memory z) public view {
        z.gammaSeed |= 1 << 128;
        ICapacityModel.OrderCapacityContext memory ctx = _priceableOrderCtx(z);
        assertTrue(
            _priceable(this.orderLegsOf(ctx), ctx.rangeLower < ctx.rangeUpper, true),
            "every leg of the built order is priceable"
        );
        (bool searched,,) = _trySearchOrder(ctx);
        assertTrue(searched, "the search ends on every priceable leg of a curve up to the knee");
    }

    function _need(uint256 cap, uint256 seed) internal pure returns (uint256 need_) {
        uint256 mode = seed % 4;
        if (mode == 0) return cap;
        if (mode == 1) return cap + 1 + (seed >> 8) % (cap / 1000 + 1);
        if (mode == 2) return cap - (seed >> 8) % (cap / 100 + 1);
        need_ = (seed >> 8) % (cap + 2);
    }

    /// forge-config: default.isolate = false
    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_grossBorrowCapacityFor_admitsExactlyWhereTheSearchAdmits(Shape memory z, uint256 hintSeed)
        public
    {
        (ICapacityModel.BorrowCapacityContext memory ctx, bool built) = _wideBorrowCtx(z, false);
        vm.assume(built);
        uint256 legs = _borrowFamily(ctx, _producedBorrow(ctx), hintSeed);
        vm.assume(legs != 0);
        (uint256 searchTick, uint256 searchRange) = model.grossBorrowCapacity(ctx);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints[0] = IUniPoolCapacityModelCurve.CapacityHint({
            isOrder: false, isToken0: ctx.isToken0, tick: ctx.tick, legs: legs
        });
        model.setCapacityHints(address(this), hints);
        uint256 needOnTick = _need(searchTick, uint256(keccak256(abi.encode(hintSeed, 1))));
        uint256 needInRange = _need(searchRange, uint256(keccak256(abi.encode(hintSeed, 2))));
        (uint256 tickCap, uint256 rangeCap) = model.grossBorrowCapacityFor(ctx, needOnTick, needInRange);
        bool admitted = tickCap >= needOnTick && rangeCap >= needInRange;
        assertEq(admitted, searchTick >= needOnTick && searchRange >= needInRange, "the search's verdict");
        if (tickCap != searchTick || rangeCap != searchRange) {
            assertTrue(admitted, "a hinted answer is served only where it admits the need");
            assertLe(tickCap, searchTick, "under the search's tick cap");
            assertLe(rangeCap, searchRange, "under the search's range cap");
        }
    }

    /// forge-config: default.isolate = false
    /// forge-config: default.fuzz.runs = 1024
    function testFuzz_grossOrderCapacityFor_admitsExactlyWhereTheSearchAdmits(Shape memory z, uint256 hintSeed) public {
        (ICapacityModel.OrderCapacityContext memory ctx, bool built) = _wideOrderCtx(z, false);
        vm.assume(built);
        uint256 legs = _orderFamily(ctx, _producedOrder(ctx), hintSeed);
        vm.assume(legs != 0);
        (uint256 searchTick, uint256 searchRange) = model.grossOrderCapacity(ctx);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = new IUniPoolCapacityModelCurve.CapacityHint[](1);
        hints[0] = IUniPoolCapacityModelCurve.CapacityHint({
            isOrder: true, isToken0: ctx.inputIsToken0, tick: ctx.tick, legs: legs
        });
        model.setCapacityHints(address(this), hints);
        uint256 needOnTick = _need(searchTick, uint256(keccak256(abi.encode(hintSeed, 1))));
        uint256 needInRange = _need(searchRange, uint256(keccak256(abi.encode(hintSeed, 2))));
        (uint256 tickCap, uint256 rangeCap) = model.grossOrderCapacityFor(ctx, needOnTick, needInRange);
        bool admitted = tickCap >= needOnTick && rangeCap >= needInRange;
        assertEq(admitted, searchTick >= needOnTick && searchRange >= needInRange, "the search's verdict");
        if (tickCap != searchTick || rangeCap != searchRange) {
            assertTrue(admitted, "a hinted answer is served only where it admits the need");
            assertLe(tickCap, searchTick, "under the search's tick cap");
            assertLe(rangeCap, searchRange, "under the search's range cap");
        }
    }
}
