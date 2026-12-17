// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";

import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

abstract contract UniPoolPairSwapWithHintExtremesTest is UniPoolPairSwapWithHintFixture {
    uint256 internal constant WALLS = 8;

    function setUp() public override {
        super.setUp();
        _leaveGenesis();
    }

    function _wallUnits(bool isToken0Out) internal pure returns (uint256 units_) {
        units_ = isToken0Out ? 20_000 : 10_000;
    }

    function _pick(bool isToken0Out) internal view returns (uint128[] memory amounts_, uint16[] memory plans_) {
        uint256 reserveIn = _reserveIn(isToken0Out);
        uint128[4] memory a;
        uint16[4] memory k;
        uint256 n;
        uint16 last;
        uint128 lastAmount;
        for (uint256 i; i <= 14 && n < 4; ++i) {
            uint128 amountIn = uint128(reserveIn * (1 << i) / (1 << 13));
            uint16 plan;
            try _p().quoteSwapPlan(isToken0Out, amountIn) returns (uint16 quoted) {
                plan = quoted;
            } catch {
                break;
            }
            if (plan != 0 && last == 0 && lastAmount != 0 && n < 4) {
                (a[n], k[n]) = (lastAmount, 0);
                ++n;
            }
            if (((plan != 0 && plan < WALLS) || (plan == WALLS && last < WALLS)) && n < 4) {
                (a[n], k[n]) = (amountIn, plan);
                ++n;
            }
            (last, lastAmount) = (plan, amountIn);
        }
        amounts_ = new uint128[](n);
        plans_ = new uint16[](n);
        for (uint256 i; i < n; ++i) {
            (amounts_[i], plans_[i]) = (a[i], k[i]);
        }
    }

    function _book(bool isToken0Out, bool lent, string memory what) internal returns (uint256 reached_) {
        uint256 snap = vm.snapshotState();
        _walls(WALLS, _wallUnits(isToken0Out), isToken0Out, lent);
        (uint128[] memory amounts, uint16[] memory plans) = _pick(isToken0Out);
        for (uint256 i; i < amounts.length; ++i) {
            if (plans[i] != 0) ++reached_;
            _assertHintsBookTheSwap(
                isToken0Out, amounts[i], plans[i], plans[i], string.concat(what, " #", vm.toString(i))
            );
        }
        vm.revertToState(snap);
    }

    function test_extremePool_everyHintBooksTheSwap_lentAndDeadWalls_bothDirections() public {
        uint256 reached = _book(true, true, "lent walls, token0 out");
        reached += _book(true, false, "dead walls, token0 out");
        reached += _book(false, true, "lent walls, token1 out");
        reached += _book(false, false, "dead walls, token1 out");
        assertGt(reached, 0, "the walls are reached on this pool");
    }

    function _routed(bool isToken0Out, bool exactOut, string memory what) internal {
        uint256 snap = vm.snapshotState();
        _walls(WALLS, _wallUnits(isToken0Out), isToken0Out, false);
        (uint128[] memory amounts, uint16[] memory plans) = _pick(isToken0Out);
        for (uint256 i; i < amounts.length; ++i) {
            (bool ok, uint128 amountIn, uint128 amountOut) = _sized(isToken0Out, amounts[i], exactOut);
            if (ok) {
                _routedCase(
                    isToken0Out, amountIn, amountOut, exactOut, plans[i], string.concat(what, " #", vm.toString(i))
                );
            }
        }
        vm.revertToState(snap);
    }

    function _sized(bool isToken0Out, uint128 amountIn, bool exactOut)
        internal
        view
        returns (bool ok_, uint128 amountIn_, uint128 amountOut_)
    {
        if (!exactOut) return (true, amountIn, 0);
        try _p().quoteAmountOut(isToken0Out, amountIn) returns (uint128 quoted, uint256, uint256, uint256) {
            amountOut_ = quoted - quoted / 100;
        } catch {
            return (false, 0, 0);
        }
        try _p().quoteAmountIn(isToken0Out, amountOut_) returns (uint128 needed, uint128) {
            (ok_, amountIn_) = (true, needed);
        } catch {
            return (false, 0, 0);
        }
    }

    function _routedCase(
        bool isToken0Out,
        uint128 amountIn,
        uint128 amountOut,
        bool exactOut,
        uint16 plan,
        string memory what
    ) internal {
        uint256 s = vm.snapshotState();
        Run memory u = this.recordRoute(isToken0Out, amountIn, amountOut, exactOut, 0, false);
        if (u.ok) _check(string.concat(what, " plain"));
        vm.revertToState(s);
        uint256[4] memory words = [uint256(plan) + 1, uint256(plan) + 4, 0, 65_535];
        for (uint256 w; w < words.length; ++w) {
            Run memory r = this.recordRoute(isToken0Out, amountIn, amountOut, exactOut, words[w], true);
            string memory label = string.concat(what, " word ", vm.toString(words[w]));
            _assertSameRun(u, r, label);
            if (r.ok) _check(label);
            console2.log(string.concat("IDENTITY|", label));
            vm.revertToState(s);
        }
    }

    function test_extremePool_routedExactOut_hintedCommandBooksThePlainOne() public {
        _routed(true, true, "exact out, token0 out");
        _routed(false, true, "exact out, token1 out");
    }

    function test_extremePool_routedExactIn_hintedCommandBooksThePlainOne() public {
        _routed(true, false, "exact in, token0 out");
        _routed(false, false, "exact in, token1 out");
    }
}

contract UniPoolPairSwapWithHintMinATest is UniPoolPairSwapWithHintExtremesTest {
    function _ann() internal pure override returns (uint64 ann_) {
        ann_ = uint64(MIN_A);
    }
}

contract UniPoolPairSwapWithHintMaxATest is UniPoolPairSwapWithHintExtremesTest {
    function _ann() internal pure override returns (uint64 ann_) {
        ann_ = uint64(MAX_A);
    }
}

contract UniPoolPairSwapWithHintMinGammaTest is UniPoolPairSwapWithHintExtremesTest {
    function _gamma() internal pure override returns (uint64 gamma_) {
        gamma_ = uint64(MIN_GAMMA);
    }
}

contract UniPoolPairSwapWithHintMaxGammaTest is UniPoolPairSwapWithHintExtremesTest {
    function _gamma() internal pure override returns (uint64 gamma_) {
        gamma_ = uint64(MAX_GAMMA);
    }
}

contract UniPoolPairSwapWithHintSixSixDecimalsTest is UniPoolPairSwapWithHintExtremesTest {
    function _decimals0() internal pure override returns (uint8 decimals_) {
        decimals_ = 6;
    }

    function _decimals1() internal pure override returns (uint8 decimals_) {
        decimals_ = 6;
    }
}

contract UniPoolPairSwapWithHintSixEighteenDecimalsTest is UniPoolPairSwapWithHintExtremesTest {
    function _decimals0() internal pure override returns (uint8 decimals_) {
        decimals_ = 6;
    }
}

contract UniPoolPairSwapWithHintEightEighteenDecimalsTest is UniPoolPairSwapWithHintExtremesTest {
    function _decimals0() internal pure override returns (uint8 decimals_) {
        decimals_ = 8;
    }
}

contract UniPoolPairSwapWithHintFinestGridTest is UniPoolPairSwapWithHintExtremesTest {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }
}

contract UniPoolPairSwapWithHintFinestGridMinATest is UniPoolPairSwapWithHintExtremesTest {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }

    function _ann() internal pure override returns (uint64 ann_) {
        ann_ = uint64(MIN_A);
    }
}

contract UniPoolPairSwapWithHintFinestGridMaxATest is UniPoolPairSwapWithHintExtremesTest {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }

    function _ann() internal pure override returns (uint64 ann_) {
        ann_ = uint64(MAX_A);
    }
}

contract UniPoolPairSwapWithHintFinestGridExtremeGammaTest is UniPoolPairSwapWithHintExtremesTest {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }

    function _gamma() internal pure override returns (uint64 gamma_) {
        gamma_ = uint64(MAX_GAMMA);
    }
}

contract UniPoolPairSwapWithHintFinestGridSixEighteenDecimalsTest is UniPoolPairSwapWithHintExtremesTest {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }

    function _decimals0() internal pure override returns (uint8 decimals_) {
        decimals_ = 6;
    }
}
