// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { MAX_A, MAX_D, MAX_GAMMA, MIN_A, MIN_D, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";

contract TryGetYZeroBalanceHarness {
    function coldY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y, bool ok) {
        return CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function seededY(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 seed)
        external
        pure
        returns (uint256 y, bool ok)
    {
        return CryptoSwapMath._tryGetYSeeded(ann, gamma, x, d, seed);
    }

    function analyticY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y, bool ok) {
        return CryptoSwapMath._tryGetYAnalytic(ann, gamma, x, d);
    }

    function strictY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256 y) {
        return CryptoSwapMath._getY(ann, gamma, x, d);
    }
}

contract CryptoSwapMathTryGetYZeroBalanceTest is Test {
    uint256 constant ANN = 100 * 4 * 10_000;
    uint256 constant GAMMA = 1e16;
    uint256 constant D = 2e24;

    TryGetYZeroBalanceHarness internal h;

    function setUp() public {
        h = new TryGetYZeroBalanceHarness();
    }

    function test_tryGetY_zeroBalanceReturnsNotOk() public view {
        (uint256 y, bool ok) = h.coldY(ANN, GAMMA, 0, D);
        assertFalse(ok);
        assertEq(y, 0);
    }

    function test_tryGetYSeeded_coldZeroBalanceReturnsNotOk() public view {
        (uint256 y, bool ok) = h.seededY(ANN, GAMMA, 0, D, 0);
        assertFalse(ok);
        assertEq(y, 0);
    }

    function test_tryGetYAnalytic_zeroBalanceReturnsNotOk() public view {
        (uint256 y, bool ok) = h.analyticY(ANN, GAMMA, 0, D);
        assertFalse(ok);
        assertEq(y, 0);
    }

    function test_getY_zeroBalanceRevertsInvalidInput() public {
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        h.strictY(ANN, GAMMA, 0, D);
    }

    function testFuzz_tryGetY_zeroBalanceReturnsNotOkAcrossDomain(uint256 ann, uint256 gamma, uint256 d, uint256 seed)
        public
        view
    {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        d = bound(d, MIN_D, MAX_D);

        (uint256 y, bool ok) = h.coldY(ann, gamma, 0, d);
        assertFalse(ok, "cold");
        assertEq(y, 0, "cold");

        (y, ok) = h.seededY(ann, gamma, 0, d, seed);
        assertFalse(ok, "seeded");
        assertEq(y, 0, "seeded");

        (y, ok) = h.analyticY(ann, gamma, 0, d);
        assertFalse(ok, "analytic");
        assertEq(y, 0, "analytic");
    }
}
