// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_D } from "../../../src/libraries/CryptoSwapConstants.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";

contract CollateralFoldDomainHarness {
    function seed(uint64 precision0, uint64 precision1, uint128 collateral0, uint128 collateral1) external {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        s.precision0 = precision0;
        s.precision1 = precision1;
        s.token0.collateralBalance = collateral0;
        s.token1.collateralBalance = collateral1;
    }

    function within(uint256 priceScale, uint256 reserve0, uint256 reserve1) external view returns (bool ok_) {
        ok_ = Utils._collateralFoldWithinDomainAt(Utils._getMainStorage(), priceScale, reserve0, reserve1);
    }
}

contract CollateralFoldDomainEarlyReturnsTest is Test {
    uint256 internal constant U128 = type(uint128).max;
    uint256 internal constant SUB_WAD_SCALE = 1e12;

    CollateralFoldDomainHarness internal h;

    function setUp() public {
        h = new CollateralFoldDomainHarness();
    }

    function test_collateralFoldWithinDomainAt_token0FoldAtMaxDPassesTheFirstBound() public {
        h.seed(1, 1, 4e32, 0);
        assertTrue(h.within(WAD, MAX_D - 4e32, 0), "a token0 fold of exactly MAX_D with nothing on token1 fits");
        assertFalse(h.within(WAD, MAX_D - 4e32, 1), "one token1 unit past it does not");
    }

    function test_collateralFoldWithinDomainAt_token0FoldAloneOnePastMaxDIsRefusedWithoutUnderflow() public {
        h.seed(1, 1, 4e32, 0);
        assertFalse(h.within(WAD, MAX_D - 4e32 + 1, 0), "a token0 fold one past MAX_D is refused");
        assertFalse(h.within(WAD, MAX_D, 0), "with the reserve alone at MAX_D the escrow pushes it past");
        assertFalse(h.within(SUB_WAD_SCALE, type(uint128).max, 0), "at any scale, whatever the token1 side");
    }

    function test_collateralFoldWithinDomainAt_token0FoldOnASixDecimalToken0ScalesByItsPrecision() public {
        h.seed(1e12, 1, 4e20, 0);
        assertTrue(h.within(WAD, 6e20, 0), "1e21 raw six-decimal units fold to exactly MAX_D");
        assertFalse(h.within(WAD, 6e20 + 1, 0), "one raw unit more folds 1e12 past MAX_D and is refused");
    }

    function test_collateralFoldWithinDomainAt_token1RawSumAtUint128MaxFitsAtASubWadScale() public {
        h.seed(1, 1, 0, 1e30);
        assertTrue(h.within(SUB_WAD_SCALE, 0, U128 - 1e30), "a token1 sum of exactly uint128.max fits");
        assertGe(MAX_D * WAD / SUB_WAD_SCALE, U128 + 1, "the value bound alone would admit a sum one past uint128");
    }

    function test_collateralFoldWithinDomainAt_token1RawSumOnePastUint128IsRefusedAtASubWadScale() public {
        h.seed(1, 1, 0, 1e30);
        assertFalse(h.within(SUB_WAD_SCALE, 0, U128 - 1e30 + 1), "a token1 sum one past uint128.max is refused");
        assertFalse(h.within(1, 0, U128 - 1e30 + 1), "at the smallest scale too");
    }

    function test_collateralFoldWithinDomainAt_token1SumUnderUint128IsLeftToTheValueBoundAtWad() public {
        h.seed(1, 1, 0, 0);
        assertTrue(h.within(WAD, 0, MAX_D), "at WAD the value bound admits a token1 fold of MAX_D");
        assertFalse(h.within(WAD, 0, MAX_D + 1), "and refuses one unit more, far under uint128");
    }
}
