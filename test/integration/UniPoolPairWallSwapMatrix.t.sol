// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

contract UniPoolPairWallSwapMatrixTest is UniPoolPairWallSwapMatrixFixture {
    uint256 internal constant WALLS = 6;

    function _book(uint256 curve, bool isToken0Out) internal {
        uint256 units = isToken0Out ? 40_000 : 20_000;
        uint256 variant = curve % 3;
        if (variant == 2) _drainAndReopen(WALLS, units, isToken0Out, true);
        else _walls(WALLS, units, isToken0Out, true);
        if (variant == 1) _liquidityWalls(WALLS / 2, units / 2, isToken0Out);
    }

    function _everyCurve(uint256 tierIndex) internal {
        uint256 reached;
        for (uint256 c; c < CURVES; ++c) {
            uint256 root = vm.snapshotState();
            Shape memory s =
                Shape({ tier: _matrixTier(tierIndex), curve: c, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
            _openShape(s);
            bool isToken0Out = c % 2 == 0;
            _book(c, isToken0Out);
            uint256 reserveIn = _reserveIn(isToken0Out);
            for (uint256 e = 1; e <= 13; e += 2) {
                string memory what = string.concat(_shapeName(s), ", input reserve / 2^", vm.toString(e));
                (bool ok, uint16 plan) = _assertWallSwap(isToken0Out, uint128(reserveIn >> e), 65_535, what);
                if (ok && plan != 0) ++reached;
            }
            vm.revertToState(root);
        }
        assertGt(reached, CURVES, "the walls are reached across the curves");
    }

    function test_wallSwap_finestGridCurveModel_everyCurveBooksAsQuotedAndHinted() public {
        _everyCurve(0);
    }

    function test_wallSwap_basisPointGridCurveModel_everyCurveBooksAsQuotedAndHinted() public {
        _everyCurve(1);
    }

    function test_wallSwap_fiveBasisPointGridCurveModel_everyCurveBooksAsQuotedAndHinted() public {
        _everyCurve(2);
    }

    function test_wallSwap_tenBasisPointGridCurveModel_everyCurveBooksAsQuotedAndHinted() public {
        _everyCurve(3);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_wallSwap_thirtyBasisPointGridCurveModel_everyCurveBooksAsQuotedAndHinted() public {
        _everyCurve(4);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_wallSwap_onePercentGridCurveModel_everyCurveBooksAsQuotedAndHinted() public {
        _everyCurve(5);
    }

    /// forge-config: default.fuzz.runs = 200
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_wallSwap_anyMatrixPairAndBook_booksAsQuotedAndHinted(
        uint256 shapeSeed,
        uint256 bookSeed,
        uint256 amountSeed,
        uint16 hint,
        bool isToken0Out
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openShape(s);
        uint256 n = _randomBook(bookSeed, isToken0Out);
        uint128 amountIn = _amount(amountSeed, isToken0Out, n);
        _assertWallSwap(isToken0Out, amountIn, hint, _shapeName(s));
    }
}
