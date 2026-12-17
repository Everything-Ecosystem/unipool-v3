// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import {
    MAX_A,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MAX_X,
    MIN_A,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";

contract InvariantSymmetryHarness {
    function getD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_) {
        d_ = CryptoSwapMath._getD(ann, gamma, x0, x1);
    }

    function tryGetD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function tryGetDSeeded(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dSeed)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDSeeded(ann, gamma, x0, x1, dSeed);
    }

    function tryGetDVerified(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dCandidate)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDVerified(ann, gamma, x0, x1, dCandidate);
    }
}

contract CryptoSwapMathInvariantSymmetryTest is Test {
    InvariantSymmetryHarness internal h;

    function setUp() public {
        h = new InvariantSymmetryHarness();
    }

    function _curves() internal pure returns (uint256[2][7] memory curves_) {
        curves_ = [
            [MIN_A, MIN_GAMMA],
            [MIN_A, MAX_GAMMA],
            [MAX_A, MIN_GAMMA],
            [MAX_A, MAX_GAMMA],
            [MIN_A, MAX_GAMMA_SMALL],
            [MAX_A, MAX_GAMMA_SMALL],
            [uint256(DefaultPairConfig.ANN), uint256(DefaultPairConfig.GAMMA)]
        ];
    }

    function _balances() internal pure returns (uint256[2][10] memory balances_) {
        balances_ = [
            [uint256(2e24), 12e23],
            [uint256(1e24), 1e24 + 1],
            [uint256(3e24), 4e22],
            [uint256(1e33), 1e31],
            [uint256(1e17), 7e16],
            [uint256(4e16), 3e16],
            [uint256(9e32), 7e32],
            [uint256(1e24), 1],
            [MAX_X + 1, 1e24],
            [uint256(1e8), 1e8]
        ];
    }

    function _window(uint256 d) internal pure returns (uint256 window_) {
        window_ = (d >> 60) + 16;
    }

    function _assertSameOutcome(bytes memory ordered, bytes memory swapped, string memory what) internal view {
        (bool okOrdered, bytes memory retOrdered) = address(h).staticcall(ordered);
        (bool okSwapped, bytes memory retSwapped) = address(h).staticcall(swapped);
        assertEq(okOrdered, okSwapped, what);
        assertEq(retOrdered, retSwapped, what);
    }

    function _assertSymmetric(uint256 ann, uint256 gamma, uint256 a, uint256 b) internal view {
        _assertSameOutcome(
            abi.encodeCall(h.tryGetD, (ann, gamma, a, b)), abi.encodeCall(h.tryGetD, (ann, gamma, b, a)), "tryGetD"
        );
        _assertSameOutcome(
            abi.encodeCall(h.getD, (ann, gamma, a, b)), abi.encodeCall(h.getD, (ann, gamma, b, a)), "getD"
        );
        uint256[3] memory seeds = [a + b, a, 1];
        for (uint256 i; i < seeds.length; ++i) {
            _assertSameOutcome(
                abi.encodeCall(h.tryGetDSeeded, (ann, gamma, a, b, seeds[i])),
                abi.encodeCall(h.tryGetDSeeded, (ann, gamma, b, a, seeds[i])),
                "tryGetDSeeded"
            );
            _assertSameOutcome(
                abi.encodeCall(h.tryGetDVerified, (ann, gamma, a, b, seeds[i])),
                abi.encodeCall(h.tryGetDVerified, (ann, gamma, b, a, seeds[i])),
                "tryGetDVerified"
            );
        }
    }

    function test_tryGetD_swappingTheBalancesReturnsTheSameBytesAtEveryCornerOfTheBox() public view {
        uint256[2][7] memory curves = _curves();
        uint256[2][10] memory balances = _balances();
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < balances.length; ++k) {
                _assertSymmetric(curves[i][0], curves[i][1], balances[k][0], balances[k][1]);
            }
        }
    }

    function test_tryGetD_swappingTheBalancesOfAPricedStateReturnsTheSameInvariant() public view {
        uint256[2][7] memory curves = _curves();
        for (uint256 i; i < curves.length; ++i) {
            (uint256 d, bool ok) = h.tryGetD(curves[i][0], curves[i][1], 2e24, 12e23);
            (uint256 swapped, bool okSwapped) = h.tryGetD(curves[i][0], curves[i][1], 12e23, 2e24);
            assertTrue(ok && okSwapped, "the state prices in either order");
            assertEq(swapped, d);
            assertEq(h.getD(curves[i][0], curves[i][1], 12e23, 2e24), d);
        }
    }

    function _assertGrowsWithEitherBalance(uint256 ann, uint256 gamma, uint256 a, uint256 b) internal view {
        (uint256 d, bool ok) = h.tryGetD(ann, gamma, a, b);
        assertTrue(ok);
        (uint256 more, bool okMore) = h.tryGetD(ann, gamma, a + a / 1000, b);
        assertTrue(okMore);
        assertGt(more, d, "more of the larger balance raises D");
        assertLe(more, a + a / 1000 + b + _window(d), "never past the balances' sum");
        (more, okMore) = h.tryGetD(ann, gamma, a, b + b / 1000);
        assertTrue(okMore);
        assertGt(more, d, "more of the smaller balance raises D");
        assertLe(more, a + b + b / 1000 + _window(d), "never past the balances' sum");
    }

    function test_tryGetD_growsWhenEitherBalanceGrows() public view {
        uint256[2][7] memory curves = _curves();
        uint256[2][3] memory states = [[uint256(2e24), 12e23], [uint256(1e24), 1e24], [uint256(5e30), 3e30]];
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                _assertGrowsWithEitherBalance(curves[i][0], curves[i][1], states[k][0], states[k][1]);
            }
        }
    }

    function test_tryGetD_onABalancedStateAnAddedBalanceRaisesDByNoMoreThanItself() public view {
        uint256[2][7] memory curves = _curves();
        uint256 x = 1e24;
        uint256[3] memory added = [uint256(1e12), 1e18, 1e22];
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < added.length; ++k) {
                (uint256 d, bool ok) = h.tryGetD(curves[i][0], curves[i][1], x + added[k], x);
                assertTrue(ok);
                assertGt(d, 2 * x, "D grew");
                assertLe(d, 2 * x + added[k] + _window(d), "by no more than the balance added");
            }
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_tryGetD_isSymmetricAndNeverFallsWhenABalanceGrows(
        uint256 ann,
        uint256 gamma,
        uint256 a,
        uint256 ratio,
        uint256 grown,
        bool growTheSmaller
    ) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        a = bound(a, 1e18, 1e32);
        _assertSymmetric(ann, gamma, a, a * bound(ratio, 5e13, WAD) / WAD);

        uint256 b = a * bound(ratio, 3e17, WAD) / WAD;
        (uint256 d, bool ok) = h.tryGetD(ann, gamma, a, b);
        assertTrue(ok, "a state within a third of balance prices on every curve");
        grown = bound(grown, 1, a / 2);
        (uint256 more, bool okMore) =
            growTheSmaller ? h.tryGetD(ann, gamma, a, b + grown) : h.tryGetD(ann, gamma, a + grown, b);
        assertTrue(okMore, "and still prices with half as much again on either side");
        assertGe(more + _window(more) + _window(d), d, "D never falls by more than the solve's window");
    }
}
