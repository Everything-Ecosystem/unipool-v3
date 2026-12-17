// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    A_MULTIPLIER,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { UniPoolPairEffectiveState as EffState } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { UniPoolPairSweep as Sweep } from "../../../src/libraries/UniPoolPairSweep.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { BracketCertificatesHarness } from "./BracketCertificates.t.sol";

contract BracketCertificatesEdgesHarness is BracketCertificatesHarness {
    function stopsShortEnd(CryptoSwapMath.CurveState memory c, bool isToken0Out, uint256 budget, uint256 b)
        external
        pure
        returns (bool short_, uint256 x0_, uint256 x1_, uint256 pEnd_)
    {
        Sweep.Ctx memory ctx;
        ctx.isToken0Out = isToken0Out;
        ctx.inCoin = isToken0Out ? 1 : 0;
        ctx.outCoin = isToken0Out ? 0 : 1;
        (short_, x0_, x1_, pEnd_) = Sweep._stopsShortEnd(ctx, c, budget, b);
    }

    function bracketFloor(uint256 gamma, uint256 d) external pure returns (uint256 floor_) {
        floor_ = EffState._bracketFloor(gamma, d);
    }
}

contract SweepBracketCertificatesEdgesTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant PRESETS = 10;

    struct Edges {
        uint256 lo;
        uint256 loIn;
        uint256 hiIn;
        uint256 floor;
        uint256 floorIn;
        uint256 pLo;
        uint256 pHi;
    }

    struct Probe {
        bool short;
        uint256 x0;
        uint256 x1;
        uint256 pEnd;
        uint256 cert;
        uint256 other;
    }

    struct Case {
        CryptoSwapMath.CurveState c;
        bool isToken0Out;
        uint256 b;
        Edges e;
    }

    BracketCertificatesEdgesHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new BracketCertificatesEdgesHarness();
    }

    function _preset(uint256 i) internal pure returns (uint256 ann_, uint256 gamma_) {
        if (i == 0) return (MIN_A, MIN_GAMMA);
        if (i == 1) return (MAX_A, MIN_GAMMA);
        if (i == 2) return (MIN_A, MAX_GAMMA);
        if (i == 3) return (10 * 4 * A_MULTIPLIER, 1e15);
        if (i == 4) return (DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        if (i == 5) return (1000 * 4 * A_MULTIPLIER, MAX_GAMMA_SMALL);
        if (i == 6) return (1000 * 4 * A_MULTIPLIER, MAX_GAMMA_SMALL + 1);
        if (i == 7) return (1000 * 4 * A_MULTIPLIER, 1e17);
        if (i == 8) return (MAX_A, 1e17);
        return (MAX_A, MAX_GAMMA);
    }

    function _case(uint256 i, bool isToken0Out) internal view returns (Case memory k_) {
        (uint256 ann, uint256 gamma) = _preset(i);
        uint256 priceScale = 2e18;
        uint256 reserve0 = 2_000_000e18;
        uint256 reserve1 = reserve0.fullMulDiv(WAD, priceScale);
        (uint256 d, bool ok) = CryptoSwapMath._tryGetD(ann, gamma, reserve0, reserve1.fullMulDiv(priceScale, WAD));
        assertTrue(ok, "setup: the balanced curve solves");
        k_.c = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: d,
            precision0: 1,
            precision1: 1,
            reserve0: reserve0,
            reserve1: reserve1
        });
        k_.isToken0Out = isToken0Out;
        uint256 spot = CryptoSwapMath._getP(ann, gamma, reserve0, reserve1.fullMulDiv(priceScale, WAD), d)
            .fullMulDiv(priceScale, WAD);
        int24 st = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, OnePercentGrid.GRID);
        k_.b = TickMath._calcPriceAtTick(isToken0Out ? st : st + 1, OnePercentGrid.GRID);
        uint256 floor = h.bracketFloor(gamma, d);
        uint256 lo = FixedPointMathLib.max(d / EffState.BRACKET_LO_DIV, floor);
        uint256 hi = d * EffState.BRACKET_HI_MUL;
        (uint256 pLo, uint256 pHi) = h.bracket(ann, gamma, d);
        k_.e = Edges({
            lo: lo,
            loIn: lo + lo / Sweep.CERT_MARGIN_DIV,
            hiIn: hi - hi / Sweep.CERT_MARGIN_DIV,
            floor: floor,
            floorIn: floor + floor / Sweep.CERT_MARGIN_DIV,
            pLo: pLo,
            pHi: pHi
        });
    }

    function _probe(Case memory k, uint256 budget) internal view returns (Probe memory q_) {
        (q_.short, q_.x0, q_.x1, q_.pEnd) = h.stopsShortEnd(k.c, k.isToken0Out, budget, k.b);
        (bool short, uint256 above, uint256 below) = h.stopsShortCerts(k.c, k.isToken0Out, budget, k.b);
        assertEq(short, q_.short, "setup: the probe and its certificates read one end point");
        (q_.cert, q_.other) = k.isToken0Out ? (above, below) : (below, above);
    }

    function _topBudget(Case memory k) internal pure returns (uint256 top_) {
        uint256 cap = k.c.d * EffState.BRACKET_HI_MUL;
        top_ = k.isToken0Out ? cap.fullMulDiv(WAD, k.c.priceScale) - k.c.reserve1 + 2 : cap - k.c.reserve0 + 2;
    }

    function _insideMargins(Case memory k, Probe memory q) internal pure returns (bool inside_) {
        inside_ =
            q.pEnd != 0 && !q.short && (k.isToken0Out ? q.x0 >= k.e.loIn : q.x0 <= k.e.hiIn && q.x1 >= k.e.floorIn);
    }

    function _firstReaching(Case memory k) internal view returns (uint256 first_) {
        uint256 lo;
        uint256 hi = _topBudget(k);
        assertTrue(_probe(k, lo).short, "setup: no budget stops short of the nearest wall");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (_probe(k, mid).short) lo = mid;
            else hi = mid;
        }
        first_ = hi;
        assertTrue(_insideMargins(k, _probe(k, first_)), "setup: the first budget reaching the wall is certified");
    }

    function _lastInside(Case memory k, uint256 first) internal view returns (uint256 last_) {
        uint256 lo = first;
        uint256 hi = _topBudget(k);
        assertFalse(_insideMargins(k, _probe(k, hi)), "setup: past the bracket cap");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (_insideMargins(k, _probe(k, mid))) lo = mid;
            else hi = mid;
        }
        last_ = lo;
    }

    function _assertFarEndCertified(Case memory k, Probe memory q, string memory where) internal pure {
        assertEq(q.cert, q.pEnd, string.concat(where, ": the certificate is the solved end price"));
        assertEq(q.other, 0, string.concat(where, ": the near end is never certified by the probe"));
        assertGe(q.cert, k.e.pLo, string.concat(where, ": the certificate is at or above the bracket floor price"));
        assertLe(q.cert, k.e.pHi, string.concat(where, ": the certificate is at or below the bracket ceiling price"));
    }

    function test_stopsShortCerts_aBudgetWellInsideTheBracketOnEveryPreset_certifiesTheFarEndOnly() public view {
        for (uint256 i; i < PRESETS; ++i) {
            for (uint256 dir; dir < 2; ++dir) {
                Case memory k = _case(i, dir == 0);
                uint256 first = _firstReaching(k);
                uint256 budget = first + (_lastInside(k, first) - first) / 2;
                Probe memory q = _probe(k, budget);
                assertTrue(_insideMargins(k, q), "the budget lands well inside the bracket");
                assertFalse(q.short, "the budget reaches the nearest wall");
                _assertFarEndCertified(
                    k, q, string.concat("preset ", vm.toString(i), dir == 0 ? " falling" : " rising")
                );
            }
        }
    }

    function test_stopsShortCerts_fallingBudgetOnEveryPreset_vanishesInsideTheFloorMargin() public view {
        uint256 margins;
        for (uint256 i; i < PRESETS; ++i) {
            Case memory k = _case(i, true);
            string memory where = string.concat("preset ", vm.toString(i));
            uint256 last = _lastInside(k, _firstReaching(k));
            Probe memory q = _probe(k, last);
            assertGe(q.x0, k.e.loIn, string.concat(where, ": the last certified end keeps the floor margin"));
            _assertFarEndCertified(k, q, where);
            Probe memory past = _probe(k, last + 1);
            assertEq(past.cert | past.other, 0, string.concat(where, ": one unit further certifies nothing"));
            if (past.pEnd == 0) continue;
            ++margins;
            assertFalse(past.short, string.concat(where, ": the end inside the margin still reaches the wall"));
            assertLt(past.x0, k.e.loIn, string.concat(where, ": the end lands inside the floor margin"));
            assertGe(past.x0, k.e.lo, string.concat(where, ": and not past the bracket floor"));
        }
        assertGt(margins, 0, "some preset reaches the floor margin inside the bracket cap");
    }

    function test_stopsShortCerts_risingBudgetOnEveryPreset_vanishesInsideTheCeilingOrBalanceFloorMargin() public view {
        uint256 ceilings;
        uint256 floors;
        for (uint256 i; i < PRESETS; ++i) {
            Case memory k = _case(i, false);
            string memory where = string.concat("preset ", vm.toString(i));
            uint256 last = _lastInside(k, _firstReaching(k));
            Probe memory q = _probe(k, last);
            _assertFarEndCertified(k, q, where);
            Probe memory past = _probe(k, last + 1);
            assertGt(past.pEnd, 0, string.concat(where, ": the end inside the margin is still priced"));
            assertFalse(past.short, string.concat(where, ": and still reaches the wall"));
            assertEq(past.cert | past.other, 0, string.concat(where, ": one unit into the margin certifies nothing"));
            if (past.x0 > k.e.hiIn) {
                ++ceilings;
                assertEq(q.x0, k.e.hiIn, string.concat(where, ": the end exactly at the ceiling margin certifies"));
                assertEq(past.x0, k.e.hiIn + 1, string.concat(where, ": one unit past it does not"));
            } else {
                ++floors;
                assertLt(past.x1, k.e.floorIn, string.concat(where, ": the out balance lands inside its floor margin"));
                assertGe(past.x1, k.e.floor, string.concat(where, ": and not under the floor"));
            }
        }
        assertGt(ceilings, 0, "some preset reaches the ceiling margin");
        assertGt(floors, 0, "some preset reaches the out balance's floor margin first");
    }
}
