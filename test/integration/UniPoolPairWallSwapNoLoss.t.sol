// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairWallSwapNoLossFixture } from "./UniPoolPairWallSwapNoLossFixture.t.sol";

contract UniPoolPairWallSwapNoLossTest is UniPoolPairWallSwapNoLossFixture {
    uint256 internal constant WALLS = 6;

    function _rotatedShape(uint256 tierIndex, uint256 curve) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256 pick = (curve + 2 * tierIndex) % 5;
        s_ = Shape({
            tier: _matrixTier(tierIndex),
            curve: curve,
            fee: uint8((curve + tierIndex) % 4),
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1]
        });
    }

    function _book(uint256 variant, bool isToken0Out) internal {
        uint256 units = isToken0Out ? 40_000 : 20_000;
        if (variant == 2) _drainAndReopen(WALLS, units, isToken0Out, true);
        else _walls(WALLS, units, isToken0Out, true);
        if (variant == 1) _liquidityWalls(WALLS / 2, units / 2, isToken0Out);
    }

    function _everyCurve(uint256 tierIndex) internal {
        Coverage memory cov;
        for (uint256 c; c < CURVES; ++c) {
            uint256 root = vm.snapshotState();
            _oneCurve(tierIndex, c, cov);
            vm.revertToStateAndDelete(root);
        }
        _logCoverage(string.concat("tier ", vm.toString(uint256(_matrixTier(tierIndex)))), cov);
        _assertCovered(cov);
    }

    function _oneCurve(uint256 tierIndex, uint256 c, Coverage memory cov) internal {
        Shape memory s = _rotatedShape(tierIndex, c);
        _openShape(s);
        bool isToken0Out = c % 2 == 0;
        _book((c + tierIndex) % 3, isToken0Out);
        string memory name = _shapeName(s);
        uint128 midBook = uint128(_reserveIn(isToken0Out) >> (3 + c % 5));
        _assertNoLoss(isToken0Out, midBook, 65_535, string.concat(name, ", mid-book"), cov);
        (bool found, uint256 whole) = _wholeBookInput(isToken0Out);
        if (!found) return;
        _assertNoLoss(isToken0Out, uint128(whole), 0, string.concat(name, ", the wei that books the whole book"), cov);
        _assertNoLoss(isToken0Out, uint128(whole + whole / 100), 1, string.concat(name, ", past the whole book"), cov);
    }

    function _assertCovered(Coverage memory cov) internal pure {
        assertGt(cov.swaps, 0, "swaps landed");
        assertGt(cov.fills, 0, "walls were filled");
        assertGt(cov.filledWhole, 0, "walls were filled whole");
        assertGt(cov.keptEveryWei, 0, "makers left unfilled were checked");
        assertGt(cov.exits, 0, "makers exited against the views");
        assertGt(cov.cells, 0, "liquidity cells closed against the views");
        assertGt(cov.hints, 0, "hinted swaps were compared");
        assertGt(cov.exactOuts, 0, "exact-outs through the Router were compared");
        assertGt(cov.shortByOne, 0, "one wei under an exact-out quote was tried");
        assertGt(cov.stale, 0, "stale hints were tried");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noLoss_finestGridCurveModel_everyCurve() public {
        _everyCurve(0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noLoss_basisPointGridCurveModel_everyCurve() public {
        _everyCurve(1);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noLoss_fiveBasisPointGridCurveModel_everyCurve() public {
        _everyCurve(2);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noLoss_tenBasisPointGridCurveModel_everyCurve() public {
        _everyCurve(3);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noLoss_thirtyBasisPointGridCurveModel_everyCurve() public {
        _everyCurve(4);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_noLoss_onePercentGridCurveModel_everyCurve() public {
        _everyCurve(5);
    }
}
