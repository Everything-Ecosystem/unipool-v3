// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairLentValueMeter } from "./UniPoolPairLentValueMeter.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

/// @title Direct coverage for the two ERC-4626 doors the four-primitive split ADDED: `lendShares` (mint) and
/// `unlendAssets` (withdraw). The index is moved by REAL accrual only — {UniPoolPairLentValueMeter._growToken0Index}
/// cranks the rate, borrows, warps and REPAYS, so the growth arrives as physical cash the exits can be paid from.
/// `forceSupplyIndex` would move `L` with nothing behind it, the availability gates would then block every exit, and
/// the measurement would be of an insolvent pool rather than of these doors.
contract UniPoolPairSupplyPrimitivesTest is UniPoolPairLentValueMeter {
    using FixedPointMathLib for uint256;

    address internal lender = address(0x1E4D);
    address internal seeder = address(0x5EED);

    function _bal(bool isT0) internal view returns (uint256) {
        return (isT0 ? token0 : token1).balanceOf(address(pair));
    }

    function _reserved(bool isT0) internal view returns (uint256) {
        IUniPoolPair p = IUniPoolPair(address(pair));
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        return p.getFreeReserve(isT0) + p.getRealizedFeeReserve(isT0) + p.getAvailableOrderEscrow(isT0)
            + p.getAvailableCollateralEscrow(isT0) + p.getAvailableSupplyEscrow(isT0) + l.fillClaimsOwed;
    }

    function _S(bool isT0) internal view returns (int256) {
        return int256(_bal(isT0)) - int256(_reserved(isT0));
    }

    function _X(bool isT0) internal view returns (int256) {
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        uint256 assets = _bal(isT0) + uint256(l.totalBorrowed) + l.frontedYield;
        uint256 claims = uint256(l.pricingReserve) + l.orderBalance + l.collateralBalance + l.supplyBalance
            + IUniPoolPair(address(pair)).getRealizedFeeReserve(isT0) + l.fillClaimsOwed;
        return int256(assets) - int256(claims);
    }

    function _margin(bool isT0) internal view returns (int256) {
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        uint256 lendable = FixedPointMathLib.min(l.lentOrderTotal, l.orderBalance)
            + FixedPointMathLib.min(l.lentCollatTotal, l.collateralBalance) + l.supplyBalance;
        return int256(uint256(l.pricingReserve) + lendable) - int256(uint256(l.totalBorrowed) + l.frontedYield);
    }

    function _invClass(bool isT0) internal view returns (bool ok_) {
        Ledger memory l = isT0 ? pair.ledger0() : pair.ledger1();
        ok_ = l.orderBalance >= l.lentOrderTotal && l.collateralBalance >= l.lentCollatTotal;
    }

    function _check(string memory where) internal view {
        int256 x0 = _X(true);
        int256 x1 = _X(false);
        int256 m0 = _margin(true);
        int256 m1 = _margin(false);
        assertTrue(_invClass(true), string.concat("INV-CLASS token0 @", where));
        assertTrue(_invClass(false), string.concat("INV-CLASS token1 @", where));
        assertGe(_S(true), 0, string.concat("S0 < 0 @", where));
        assertGe(_S(false), 0, string.concat("S1 < 0 @", where));
        assertEq(_S(true), x0 + (m0 < 0 ? m0 : int256(0)), string.concat("base identity token0 @", where));
        assertEq(_S(false), x1 + (m1 < 0 ? m1 : int256(0)), string.concat("base identity token1 @", where));
    }

    function _fund(address who, uint256 amount) internal {
        token0.mint(who, amount);
        vm.prank(who);
        token0.approve(address(pair), type(uint256).max);
    }

    function _seasonToken0Index() internal returns (uint256 index_) {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        _fund(seeder, 400_000e18);
        vm.prank(seeder);
        pair.lendAssets(true, 200_000e18, address(0));
        for (uint256 i; i < 12 && pair.ledger0().supplyIndex / RAY < 8; ++i) {
            _growToken0Index(100_000e18, 600 days, 100_000);
        }
        index_ = pair.ledger0().supplyIndex;
        assertGe(index_ / RAY, 8, "seasoning: the share price must be several wei or the two doors coincide");
    }

    function _ceilMulDiv(uint256 a, uint256 b, uint256 c) internal pure returns (uint256 q) {
        q = (a * b + c - 1) / c;
    }

    function test_lendShares_pullsTheCeiledPriceAndBooksTheFlooredImage() public {
        uint256 l = _seasonToken0Index();
        _fund(lender, 200_000e18);
        uint256 walletBefore = token0.balanceOf(lender);

        uint128 shares = 7777e18 + 3;
        vm.prank(lender);
        (uint128 pulled, uint128 booked) = pair.lendShares(true, shares, address(0));

        assertEq(walletBefore - token0.balanceOf(lender), uint256(pulled), "the pull is what left the wallet");
        assertEq(uint256(pulled), _ceilMulDiv(shares, l, RAY), "the pull is the shares' price, CEILED");
        assertEq(uint256(booked), (uint256(shares) * l) / RAY, "the booked principal is the shares' image, FLOORED");
        assertLe(uint256(pulled) - uint256(booked), 1, "naming the shares forfeits AT MOST one wei");

        (uint128 raw, uint128 held, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(uint256(held), uint256(shares), "the position holds exactly the shares named");
        assertEq(uint256(raw), uint256(booked), "and books their floored image");
        assertEq(value, uint256(booked), "L unmoved in-block: the position is worth exactly what it booked");
        assertEq(pair.ledger0().supplyIndex, l, "L moved during the deposit");
        _check("lendShares");
        _assertWedgeBoth();
    }

    function test_lendAssets_forfeitsUpToAWholeSharePriceWhereLendShares_forfeitsOneWei() public {
        uint256 l = _seasonToken0Index();
        uint256 quantum = l / RAY;
        _fund(lender, 400_000e18);

        uint128 offer = uint128((uint256(7777e18) * l) / RAY + quantum - 1);
        vm.prank(lender);
        (uint128 minted, uint128 bookedAssets) = pair.lendAssets(true, offer, address(0));
        uint256 assetsForfeit = uint256(offer) - uint256(bookedAssets);

        vm.prank(lender);
        (uint128 pulled, uint128 bookedShares) = pair.lendShares(true, minted, address(0));
        uint256 sharesForfeit = uint256(pulled) - uint256(bookedShares);

        assertEq(uint256(bookedShares), uint256(bookedAssets), "the same share count books the same image");
        assertLe(sharesForfeit, 1, "the shares door forfeits at most ONE WEI");
        assertLe(assetsForfeit, quantum, "the assets door's forfeit is bounded by one share price");
        assertGt(assetsForfeit, 1, "and this offer actually exercises a forfeit above the one-wei bound");
        assertGt(assetsForfeit, sharesForfeit, "the assets door forfeits strictly more than the shares door");
        _check("lendAssets vs lendShares");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendAssets_paysTheNamedAssetsExactlyAndCeilsTheBurn() public {
        uint256 l = _seasonToken0Index();
        _fund(lender, 200_000e18);
        vm.prank(lender);
        pair.lendAssets(true, 100_000e18, address(0));

        (uint128 raw, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        uint128 assets = 40_000e18 + 1;
        uint256 walletBefore = token0.balanceOf(lender);

        vm.prank(lender);
        (uint128 burned, uint128 debited) = pair.unlendAssets(true, assets, address(0));

        assertEq(token0.balanceOf(lender) - walletBefore, uint256(assets), "the caller received EXACTLY what it named");
        assertEq(uint256(burned), _ceilMulDiv(assets, RAY, l), "the burn is the covering share count, CEILED");
        assertGt(uint256(burned) * l / RAY, uint256(assets), "the burn is worth strictly more than the payout");
        (uint128 rawAfter, uint128 heldAfter,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(uint256(held) - heldAfter, uint256(burned), "the position lost exactly the reported burn");
        assertEq(uint256(raw) - rawAfter, uint256(debited), "and exactly the reported principal");
        assertEq(uint256(debited), _ceilMulDiv(burned, raw, held), "the debit follows the burned shares, UP");
        assertEq(pair.ledger0().supplyIndex, l, "L moved during the withdrawal");
        _check("unlendAssets");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lendSharesThenUnlendShares_isWeiExactAtAStaticIndex() public {
        _seasonToken0Index();
        _fund(lender, 400_000e18);
        uint256 walletBefore = token0.balanceOf(lender);

        uint128 shares = 3333e18 + 7;
        vm.prank(lender);
        (uint128 pulled, uint128 booked) = pair.lendShares(true, shares, address(0));

        uint256 indexMid = pair.ledger0().supplyIndex;
        vm.prank(lender);
        (uint256 received, uint128 debited) = pair.unlendShares(true, shares, address(0));

        assertEq(pair.ledger0().supplyIndex, indexMid, "L moved during an in-block round trip");
        assertEq(received, uint256(booked), "the round trip returned something other than the booked image");
        assertEq(uint256(debited), uint256(booked), "the full exit debited something other than the whole principal");
        assertEq(
            walletBefore - token0.balanceOf(lender),
            uint256(pulled) - uint256(booked),
            "the round trip cost more than the at-most-one-wei mint premium"
        );
        assertLe(walletBefore - token0.balanceOf(lender), 1, "the `lendShares` round trip is wei-exact");

        (uint128 rawAfter, uint128 heldAfter, uint256 valueAfter) =
            IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(uint256(rawAfter) + heldAfter + valueAfter, 0, "a residue survived the round trip");
        _check("lendShares/unlendShares round trip");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lendAssetsThenUnlendShares_leavesTheSubShareRemainderBehind() public {
        uint256 l = _seasonToken0Index();
        uint256 quantum = l / RAY;
        _fund(lender, 400_000e18);
        uint256 walletBefore = token0.balanceOf(lender);

        uint128 offer = uint128((uint256(3333e18) * l) / RAY + quantum - 1);
        vm.prank(lender);
        (uint128 minted, uint128 booked) = pair.lendAssets(true, offer, address(0));

        vm.prank(lender);
        (uint256 received,) = pair.unlendShares(true, minted, address(0));

        assertEq(received, uint256(booked), "the exit paid the booked image");
        assertEq(
            walletBefore - token0.balanceOf(lender),
            uint256(offer) - uint256(booked),
            "the round trip cost something other than the forfeited sub-share remainder"
        );
        assertGt(walletBefore - token0.balanceOf(lender), 1, "the assets door's round trip is NOT wei-exact");
        _check("lendAssets/unlendShares round trip");
        _assertWedgeBoth();
    }
}
