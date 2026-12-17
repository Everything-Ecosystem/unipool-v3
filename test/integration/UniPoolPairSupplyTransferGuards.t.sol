// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolPairSupplyTransferGuardsTest is UniPoolPairFillFixture {
    uint128 internal constant SHARES = 1000e18;
    uint256 internal constant PAST_UINT128 = uint256(type(uint128).max) + 1;

    address internal lender = address(0x1E4D);
    address internal other = address(0x07E4);

    IUniPoolPair internal views;
    UniPoolSupplyToken internal supply0;

    function setUp() public override {
        super.setUp();
        views = IUniPoolPair(address(pair));
        (address s0,) = views.getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
        token0.mint(lender, 10_000_000e18);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        token0.approve(address(supply0), type(uint256).max);
        pair.lendShares(true, SHARES, address(0));
        vm.stopPrank();
    }

    function test_transferSupply_toTheZeroAddressRevertsZeroAddressEvenFromTheSatellite() public {
        vm.prank(address(supply0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        pair.transferSupply(true, lender, address(0), 1);

        vm.prank(address(supply0));
        pair.transferSupply(true, lender, other, 1);
        (, uint128 moved,) = views.getSupplyPosition(other, true);
        assertEq(moved, 1, "a named recipient receives the share");
    }

    function test_transferSupply_zeroSharesRevertsInvalidAmountEvenFromTheSatellite() public {
        vm.prank(address(supply0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.transferSupply(true, lender, other, 0);

        (, uint128 kept,) = views.getSupplyPosition(lender, true);
        assertEq(kept, SHARES, "the refused move left the position whole");
    }

    function test_transfer_aValuePastUint128RevertsOverflowWhereTheWholePositionMoves() public {
        vm.prank(lender);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        supply0.transfer(other, PAST_UINT128);

        vm.prank(lender);
        supply0.transfer(other, SHARES);
        assertEq(supply0.balanceOf(other), SHARES, "the whole position moves");
    }

    function test_deposit_assetsPastUint128RevertOverflow() public {
        vm.prank(lender);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        supply0.deposit(PAST_UINT128, lender);
    }

    function test_mint_sharesPastUint128RevertOverflow() public {
        vm.prank(lender);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        supply0.mint(PAST_UINT128, lender);
    }

    function test_withdraw_assetsPastUint128RevertOverflow() public {
        vm.prank(lender);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        supply0.withdraw(PAST_UINT128, lender, lender);
    }

    function test_redeem_sharesPastUint128RevertOverflow() public {
        vm.prank(lender);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        supply0.redeem(PAST_UINT128, lender, lender);
    }
}
