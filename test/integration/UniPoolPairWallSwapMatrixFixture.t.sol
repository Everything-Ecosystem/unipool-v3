// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    A_MULTIPLIER,
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_GAMMA
} from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

abstract contract UniPoolPairWallSwapMatrixFixture is UniPoolPairSwapWithHintFixture {
    uint256 internal constant CURVES = 10;
    uint256 internal constant TIERS = 6;
    uint8 internal constant STATIC_FEE = 0;
    uint8 internal constant DYNAMIC_FEE = 1;
    uint8 internal constant UTILIZATION_FEE = 2;
    uint8 internal constant MAKER_FEE = 3;

    struct Shape {
        uint24 tier;
        uint256 curve;
        uint8 fee;
        uint8 decimals0;
        uint8 decimals1;
    }

    int24[] internal cellTicks;

    function _matrixTier(uint256 i) internal pure returns (uint24 tier_) {
        uint24[TIERS] memory tiers = [uint24(17), 100, 500, 1000, 3000, 10_000];
        tier_ = tiers[i % TIERS];
    }

    function _matrixCurve(uint256 i) internal pure returns (uint64 ann_, uint64 gamma_) {
        i %= CURVES;
        if (i == 0) return (uint64(MIN_A), uint64(MIN_GAMMA));
        if (i == 1) return (uint64(MAX_A), uint64(MIN_GAMMA));
        if (i == 2) return (uint64(MIN_A), uint64(MAX_GAMMA));
        if (i == 3) return (uint64(10 * 4 * A_MULTIPLIER), 1e15);
        if (i == 4) return (DefaultPairConfig.ANN, DefaultPairConfig.GAMMA);
        if (i == 5) return (uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL));
        if (i == 6) return (uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL + 1));
        if (i == 7) return (uint64(1000 * 4 * A_MULTIPLIER), 1e17);
        if (i == 8) return (uint64(MAX_A), 1e17);
        return (uint64(MAX_A), uint64(MAX_GAMMA));
    }

    function _shapeName(Shape memory s) internal view returns (string memory name_) {
        name_ = string.concat(
            "tier ",
            vm.toString(uint256(s.tier)),
            ", curve ",
            vm.toString(s.curve),
            ", fee ",
            vm.toString(uint256(s.fee)),
            ", decimals ",
            vm.toString(uint256(s.decimals0)),
            "/",
            vm.toString(uint256(s.decimals1))
        );
    }

    function _seededShape(uint256 seed) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256 pick = (seed >> 32) % 5;
        s_ = Shape({
            tier: _matrixTier(seed),
            curve: (seed >> 8) % CURVES,
            fee: uint8((seed >> 24) % 4),
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1]
        });
    }

    function _openShape(Shape memory s) internal {
        delete cellTicks;
        (token0, token1) = _orderedTokens(s.decimals0, s.decimals1);
        (uint128 g0, uint128 g1) = _genesis();
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (config.curve.ann, config.curve.gamma) = _matrixCurve(s.curve);
        if (s.fee == DYNAMIC_FEE) (config.fees.lpSwapOutFeePips, config.fees.swapFeeGamma) = (140_000, 23e14);
        if (s.fee == UTILIZATION_FEE) config.fees.utilizationFeeMaxPips = 90_000;
        if (s.fee == MAKER_FEE) (config.fees.makerFeeLentPips, config.fees.makerFeeNonLentPips) = (300_000, 500_000);
        int256 minBuffer = int256(factory.minTickBuffer(s.tier, config));
        if (minBuffer > config.borrowRisk.tickBuffer) config.borrowRisk.tickBuffer = int16(minBuffer);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(token0), address(token1), s.tier, g0, g1, lp, config);
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairList());
        factory.setFillTicks(0, PairConstants.HARD_MAX_FILL_TICKS, _pairList());
        _leaveGenesis();
        _borrowFar();
    }

    function _liquidityWalls(uint256 n, uint256 units, bool isToken0Out) internal {
        int24 st = _spotTick();
        uint128 size = uint128(units * _unit(isToken0Out));
        MockERC20Flex tin = isToken0Out ? token0 : token1;
        for (uint256 i; i < n; ++i) {
            int24 tick = isToken0Out ? st - int24(int256(i)) : st + 1 + int24(int256(i));
            tin.mint(maker2, size);
            vm.startPrank(maker2);
            tin.approve(address(pair), type(uint256).max);
            try pair.placeLiquidity(tick, isToken0Out ? size : 0, isToken0Out ? 0 : size, 0, address(0)) {
                cellTicks.push(tick);
            } catch { }
            vm.stopPrank();
        }
    }

    function _randomBook(uint256 seed, bool isToken0Out) internal returns (uint256 n_) {
        n_ = bound(seed, 1, 20);
        uint256 units =
            (seed >> 60) % 4 == 0 ? bound(seed >> 8, 10, 400) : bound(seed >> 8, 1000, isToken0Out ? 300_000 : 150_000);
        bool lent = (seed >> 40) % 2 == 0;
        uint256 history = (seed >> 48) % 5;
        if (history == 1) _otherSwap(uint128(_reserveIn(!isToken0Out) / 100), !isToken0Out);
        if (history == 2) _nextBlock(bound(seed >> 56, 1, 3600));
        if (history == 3) _drainAndReopen(n_, units, isToken0Out, lent);
        else _walls(n_, units, isToken0Out, lent);
        if (history == 4) _liquidityWalls(n_ / 2 + 1, units, isToken0Out);
    }

    function _planReaching(bool isToken0Out, uint256 k) internal view returns (bool found_, uint256 lo_, uint256 hi_) {
        hi_ = _reserveIn(isToken0Out);
        (bool ok, uint16 plan) = _quotedPlan(isToken0Out, uint128(hi_));
        if (!ok || plan < k) return (false, 0, 0);
        lo_ = 1;
        while (hi_ - lo_ > 1) {
            uint256 mid = lo_ + (hi_ - lo_) / 2;
            (ok, plan) = _quotedPlan(isToken0Out, uint128(mid));
            if (ok && plan >= k) hi_ = mid;
            else lo_ = mid;
        }
        found_ = true;
    }

    function _amount(uint256 seed, bool isToken0Out, uint256 n) internal view returns (uint128 amountIn_) {
        uint256 reserveIn = _reserveIn(isToken0Out);
        amountIn_ = uint128(bound(seed, reserveIn / 10_000, reserveIn));
        uint256 mode = (seed >> 128) % 3;
        if (mode == 0) return amountIn_;
        uint256 k = mode == 1 ? bound(seed >> 136, 1, n) : n;
        (bool found, uint256 lo, uint256 hi) = _planReaching(isToken0Out, k);
        if (!found) return amountIn_;
        uint256[6] memory past = [uint256(0), 1, 2, hi / 1e12, hi / 1e6, hi / 1e2];
        uint256 offset = past[(seed >> 144) % 6];
        amountIn_ = uint128((seed >> 152) % 4 == 0 ? lo : hi + offset);
    }

    function _drainAndReopen(uint256 n, uint256 units, bool isToken0Out, bool lent) internal {
        _walls(n, units, isToken0Out, lent);
        _otherSwap(uint128(_reserveIn(isToken0Out) / 4), isToken0Out);
        _otherSwap(uint128(_reserveIn(!isToken0Out) / 3), !isToken0Out);
        _walls(n, units, isToken0Out, lent);
    }

    function _quotedOut(bool isToken0Out, uint128 amountIn) internal view returns (bool ok_, uint128 out_) {
        try _p().quoteAmountOut(isToken0Out, amountIn) returns (uint128 a, uint256, uint256, uint256) {
            (ok_, out_) = (true, a);
        } catch { }
    }

    function _quotedPlan(bool isToken0Out, uint128 amountIn) internal view returns (bool ok_, uint16 plan_) {
        try _p().quoteSwapPlan(isToken0Out, amountIn) returns (uint16 k) {
            (ok_, plan_) = (true, k);
        } catch { }
    }

    function _assertQuotesBookTheSwap(bool isToken0Out, uint128 amountIn, Run memory u, string memory what)
        internal
        view
    {
        (bool quoted, uint128 out) = _quotedOut(isToken0Out, amountIn);
        assertEq(quoted, u.ok, string.concat(what, ": the quote lands exactly when the swap does"));
        if (!u.ok) return;
        assertEq(out, u.out, string.concat(what, ": the quote is the swap's output"));
        try _p().quoteAmountIn(isToken0Out, out) returns (uint128 needIn, uint128 delivered) {
            assertGe(delivered, out, string.concat(what, ": the exact-out quote delivers the output"));
            (bool requoted, uint128 again) = _quotedOut(isToken0Out, needIn);
            assertTrue(requoted, string.concat(what, ": the exact-out input quotes"));
            assertEq(again, delivered, string.concat(what, ": the exact-out quote is its own input's output"));
        } catch { }
    }

    function _assertWallSwap(bool isToken0Out, uint128 amountIn, uint16 extraHint, string memory what)
        internal
        returns (bool ok_, uint16 plan_)
    {
        bool planned;
        (planned, plan_) = _quotedPlan(isToken0Out, amountIn);
        uint256 snap = vm.snapshotState();
        Run memory u = this.recordSwap(isToken0Out, amountIn, 0, false, 0);
        if (u.ok) _check(what);
        vm.revertToState(snap);
        _assertQuotesBookTheSwap(isToken0Out, amountIn, u, what);
        uint16[4] memory hints =
            [plan_, plan_ == type(uint16).max ? plan_ : plan_ + 1, plan_ > 0 ? plan_ - 1 : 0, extraHint];
        for (uint256 i; i < hints.length; ++i) {
            if (!planned && i < 3) continue;
            Run memory h = this.recordSwap(isToken0Out, amountIn, 0, true, hints[i]);
            _assertSameRun(u, h, string.concat(what, ", hint ", vm.toString(uint256(hints[i]))));
            vm.revertToState(snap);
        }
        ok_ = u.ok;
    }
}
