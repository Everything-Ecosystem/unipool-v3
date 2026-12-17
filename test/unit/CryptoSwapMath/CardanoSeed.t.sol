// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_D, MAX_GAMMA, MIN_A, MIN_D, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";

contract CardanoSeedHarness {
    function seed(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256) {
        return CryptoSwapMath._cardanoYSeed(ann, gamma, x, d);
    }

    function coldY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y, bool ok) {
        return CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function analyticY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y, bool ok) {
        return CryptoSwapMath._tryGetYAnalytic(ann, gamma, x, d);
    }

    function dOf(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d, bool ok) {
        return CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }
}

contract CryptoSwapMathCardanoSeedTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant WAD = 1e18;
    uint256 constant ANN = 100 * 4 * 10_000;
    uint256 constant GAMMA = 1e16;

    CardanoSeedHarness internal h;

    function setUp() public {
        h = new CardanoSeedHarness();
    }

    function _xGrid() internal pure returns (uint256[9] memory xs) {
        xs = [uint256(WAD / 64), WAD / 16, WAD / 4, (WAD * 45) / 100, WAD / 2, (WAD * 6) / 10, WAD, 2 * WAD, 4 * WAD];
    }

    function test_seed_qualityAndHitRate_defaultParams() public view {
        uint256 d = 3_000_000e18;
        uint256[9] memory xs = _xGrid();
        for (uint256 i = 0; i < xs.length; i++) {
            uint256 x = d.fullMulDiv(xs[i], WAD);
            uint256 s = h.seed(ANN, GAMMA, x, d);
            assertGt(s, 0, "default-params seed must fire across the bracket window");
            (uint256 y, bool ok) = h.coldY(ANN, GAMMA, x, d);
            assertTrue(ok, "cold reference solvable");
            uint256 diff = s > y ? s - y : y - s;
            assertLe(diff, y / 1000 + 10, "seed within 0.1% of the Newton root");
        }
    }

    function test_seed_hitRate_paramGrid() public view {
        uint256[4] memory anns = [MIN_A, 40 * 10_000, ANN, MAX_A];
        uint256[4] memory gammas = [MIN_GAMMA, 1e14, GAMMA, MAX_GAMMA];
        uint256 hits;
        uint256 total;
        for (uint256 a = 0; a < anns.length; a++) {
            for (uint256 g = 0; g < gammas.length; g++) {
                (uint256 hit, uint256 counted) = _gridRow(anns[a], gammas[g]);
                hits += hit;
                total += counted;
            }
        }
        assertGe(hits * 100, total * 50, "seed fires on at least half the param grid");
    }

    function _gridRow(uint256 ann, uint256 gamma) internal view returns (uint256 hits, uint256 total) {
        uint256 d = 1e24;
        uint256[9] memory xs = _xGrid();
        for (uint256 i = 0; i < xs.length; i++) {
            uint256 x = d.fullMulDiv(xs[i], WAD);
            (uint256 y, bool ok) = h.coldY(ann, gamma, x, d);
            if (!ok) continue;
            total++;
            uint256 s = h.seed(ann, gamma, x, d);
            if (s == 0) continue;
            uint256 diff = s > y ? s - y : y - s;
            assertLe(diff, y / 100 + 10, "a fired seed is within 1% of the Newton root");
            hits++;
        }
    }

    function testFuzz_analyticY_matchesColdContract(uint256 ann, uint256 gamma, uint256 x0v, uint256 ratioBps)
        public
        view
    {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        x0v = bound(x0v, 1e18, 1e30);
        ratioBps = bound(ratioBps, 10, 10_000);
        uint256 x1v = x0v.fullMulDiv(ratioBps, 10_000);

        (uint256 d, bool okD) = h.dOf(ann, gamma, x0v, x1v);
        vm.assume(okD && d >= MIN_D && d <= MAX_D);

        (uint256 yCold, bool okCold) = h.coldY(ann, gamma, x0v, d);
        (uint256 yA, bool okA) = h.analyticY(ann, gamma, x0v, d);
        assertEq(okA, okCold, "ok parity");
        if (!okCold) return;
        uint256 tol = FixedPointMathLib.max(FixedPointMathLib.max(x0v, d) / 1e14, 100);
        uint256 diff = yA > yCold ? yA - yCold : yCold - yA;
        assertLe(diff, 4 * (tol + yCold / 1e14), "seeded fixed point within the Newton acceptance tolerance");
    }

    function testFuzz_seed_neverRevertsAcrossTheBox(uint256 ann, uint256 gamma, uint256 xr, uint256 d) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        xr = bound(xr, WAD / 128, 8 * WAD);
        d = bound(d, MIN_D, MAX_D);
        h.seed(ann, gamma, d.fullMulDiv(xr, WAD), d);
    }

    function test_seed_neverRevertsAtTheBoxCornersAndWindowEdges() public view {
        uint256[2] memory anns = [MIN_A, MAX_A];
        uint256[3] memory gammas = [MIN_GAMMA, 2e16, MAX_GAMMA];
        uint256[4] memory xrs = [WAD / 128, WAD / 2, WAD, 8 * WAD];
        uint256[3] memory ds = [MIN_D, 1e24, MAX_D];
        for (uint256 a; a < anns.length; ++a) {
            for (uint256 g; g < gammas.length; ++g) {
                for (uint256 i; i < xrs.length; ++i) {
                    for (uint256 k; k < ds.length; ++k) {
                        h.seed(anns[a], gammas[g], ds[k].fullMulDiv(xrs[i], WAD), ds[k]);
                    }
                }
            }
        }
    }
}

