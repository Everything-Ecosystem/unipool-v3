// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { MAX_A, MAX_GAMMA_SMALL } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { BigSign } from "../../utils/BigSign.sol";

contract ColdIterateOverRootWindowHarness {
    function cold(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function verified(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dCandidate)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDVerified(ann, gamma, x0, x1, dCandidate);
    }

    function dWithin(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d, uint256 below, uint256 above)
        external
        pure
        returns (bool within_)
    {
        within_ = CryptoSwapMath._dWithin(ann, gamma, x0, x1, d, below, above);
    }
}

contract ColdIterateOverRootWindowTest is Test {
    uint256 internal constant X0 = 432e15;
    uint256 internal constant X1 = 1e15;
    uint256 internal constant EXACT_ROOT_FLOOR = 193_986_218_767_962_546;
    uint256 internal constant D_SHIFT = 60;
    uint256 internal constant D_WEI = 16;

    ColdIterateOverRootWindowHarness internal _harness;

    function setUp() public {
        _harness = new ColdIterateOverRootWindowHarness();
    }

    function test_tryGetD_coldIterateLands22WeiOverTheExactRoot_highestAmplificationImbalancedSmallPool() public view {
        (uint256 d, bool ok) = _harness.cold(MAX_A, MAX_GAMMA_SMALL, X0, X1);
        assertTrue(ok);
        assertEq(d, EXACT_ROOT_FLOOR + 22);
        assertEq(BigSign.signF(MAX_A, MAX_GAMMA_SMALL, X0, X1, EXACT_ROOT_FLOOR), 1);
        assertEq(BigSign.signF(MAX_A, MAX_GAMMA_SMALL, X0, X1, EXACT_ROOT_FLOOR + 1), -1);

        uint256 window = (d >> D_SHIFT) + D_WEI;
        assertEq(window, 16);
        assertFalse(_harness.dWithin(MAX_A, MAX_GAMMA_SMALL, X0, X1, d, window, window));
        assertTrue(_harness.dWithin(MAX_A, MAX_GAMMA_SMALL, X0, X1, d, window, 22));

        (uint256 served, bool okServed) = _harness.verified(MAX_A, MAX_GAMMA_SMALL, X0, X1, d);
        assertEq(served, d);
        assertTrue(okServed);
    }
}
