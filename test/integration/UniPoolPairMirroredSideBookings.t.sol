// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import {
    UniPoolPairFrontLedgerHarness,
    deployUniPoolPairFrontLedgerHarness
} from "../harness/UniPoolPairFrontLedgerHarness.t.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";

contract UniPoolPairWedgeCashBothSidesTest is UniPoolPairLockFixture {
    using FixedPointMathLib for uint256;

    struct Unwound {
        uint256 count;
        uint128 unwound;
        int128 frontedYieldAfter;
        bool isLoss;
    }

    function _pairImplementation() internal override returns (address impl_) {
        impl_ = address(deployUniPoolPairFrontLedgerHarness());
    }

    function setUp() public override {
        super.setUp();
        _deployPair(18, 18, 2_000_000e18, 1_000_000e18);
    }

    function _seasonWedge(bool isToken0) internal {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        for (uint256 m = 60; m < 90; m += 2) {
            _openLoan(isToken0, m, 50_000);
        }
        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();
        assertTrue(_tryLiquidateUntilStable(), "no liquidation is due");
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        assertGt(isToken0 ? basis0 : basis1, isToken0 ? reserve0 : reserve1, "the seasoned side's claim tops its curve");
    }

    function _proportionalMint(uint256 amount0) internal returns (uint256 amount1_, uint256 lpMinted_) {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        amount1_ = amount0.fullMulDiv(basis1, basis0);
        lpMinted_ = _mintAs(newcomer, amount0, amount1_);
    }

    function _unwoundOn(Vm.Log[] memory logs, bool isToken0) internal view returns (Unwound memory u_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.FrontingUnwound.selector) {
                continue;
            }
            (bool side, uint128 unwound, int128 frontedYieldAfter, bool isLoss) =
                abi.decode(logs[i].data, (bool, uint128, int128, bool));
            if (side != isToken0) continue;
            ++u_.count;
            (u_.unwound, u_.frontedYieldAfter, u_.isLoss) = (unwound, frontedYieldAfter, isLoss);
        }
    }

    function test_mint_booksAToken0WedgeShareAsCreditAndEmitsFrontingUnwoundOnce() public {
        _seasonWedge(true);
        (uint256 reserveBefore,) = views.getReserves();
        int256 frontBefore = views.getFrontedYield(true);

        vm.recordLogs();
        _proportionalMint(1_000_000e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint256 reserveAfter,) = views.getReserves();
        uint256 wedgeShare = 1_000_000e18 - (reserveAfter - reserveBefore);
        assertGt(wedgeShare, 1, "the token0 deposit carries a wedge share beyond its curve credit");
        assertEq(views.getFrontedYield(true), frontBefore - int256(wedgeShare), "the wedge share is booked as credit");
        Unwound memory u = _unwoundOn(logs, true);
        assertEq(u.count, 1, "one token0 FrontingUnwound");
        assertEq(u.unwound, wedgeShare, "it carries the wedge share");
        assertEq(u.frontedYieldAfter, frontBefore - int256(wedgeShare), "and the ledger after the booking");
        assertFalse(u.isLoss, "a mint's wedge cash is no loss");
        _assertNotShort();
    }

    function _assertSaturates(bool isToken0) internal {
        _seasonWedge(isToken0);
        UniPoolPairFrontLedgerHarness(address(pair)).forceFrontedYield(isToken0, type(int128).min + 1);
        (uint256 reserve0Before, uint256 reserve1Before) = views.getReserves();
        uint256 supplyBefore = _supply();

        vm.recordLogs();
        (uint256 amount1, uint256 lpMinted) = _proportionalMint(1_000_000e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint256 reserve0After, uint256 reserve1After) = views.getReserves();
        uint256 wedgeShare =
            isToken0 ? 1_000_000e18 - (reserve0After - reserve0Before) : amount1 - (reserve1After - reserve1Before);
        assertGt(wedgeShare, 1, "the wedge share would carry the ledger past int128.min");
        assertEq(views.getFrontedYield(isToken0), type(int128).min, "the ledger saturates at int128.min");
        Unwound memory u = _unwoundOn(logs, isToken0);
        assertEq(u.count, 1, "one FrontingUnwound on the saturated side");
        assertEq(u.unwound, 1, "it reports only what the ledger could absorb");
        assertEq(u.frontedYieldAfter, type(int128).min, "and the saturated ledger");
        assertGt(lpMinted, 0, "the mint still issues LP");
        assertEq(_supply(), supplyBefore + lpMinted, "and the supply grows by it");
    }

    function test_mint_aToken0WedgeShareBeyondInt128MinSaturatesTheFrontLedgerAndStillMints() public {
        _assertSaturates(true);
    }

    function test_mint_aToken1WedgeShareBeyondInt128MinSaturatesTheFrontLedgerAndStillMints() public {
        _assertSaturates(false);
    }
}

contract UniPoolPairSupplyRoundingToken1SideTest is UniPoolPairLockFixture {
    using FixedPointMathLib for uint256;

    function setUp() public override {
        super.setUp();
        _deployPair(18, 6, 1000e18 + 7, 2_400_000e6 + 3);
    }

    function _seasonToken1Index() internal returns (uint256 index_) {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        _setInterest(false, 100_000);
        _lend(false, 5000);
        (bool ok,) = _openLoan(false, 60, 5000);
        assertTrue(ok, "a token1 loan opens");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        _repayAll(borrower);
        index_ = pair.ledger1().supplyIndex;
        assertGt(index_, RAY, "the token1 supply index grew");
        _give(token1, newcomer, 1_000_000e6);
    }

    function test_lendShares_onToken1Of18x6_pullsTheCeiledPriceAndBooksTheFlooredImage() public {
        uint256 l = _seasonToken1Index();
        uint128 shares = 7777e6 + 3;
        assertGt(uint256(shares) * l % RAY, 0, "the shares' price is not a whole raw unit");
        uint256 walletBefore = token1.balanceOf(newcomer);

        vm.prank(newcomer);
        (uint128 pulled, uint128 booked) = pair.lendShares(false, shares, address(0));

        assertEq(walletBefore - token1.balanceOf(newcomer), pulled, "the pull is what left the wallet");
        assertEq(pulled, uint256(shares).fullMulDivUp(l, RAY), "the pull is the shares' price, ceiled");
        assertEq(booked, uint256(shares).fullMulDiv(l, RAY), "the booked principal is the shares' image, floored");
        assertEq(pulled - booked, 1, "naming the shares forfeits exactly one raw unit here");
        (uint128 raw, uint128 held, uint256 value) = views.getSupplyPosition(newcomer, false);
        assertEq(held, shares, "the position holds exactly the shares named");
        assertEq(raw, booked, "and books their floored image");
        assertEq(value, booked, "worth exactly what it booked at an unmoved index");
        _assertNotShort();
    }

    function test_lendAssets_onToken1Of18x6_mintsTheFlooredSharesAndBooksTheirFlooredImage() public {
        uint256 l = _seasonToken1Index();
        uint128 offer = 5555e6 + 1;

        vm.prank(newcomer);
        (uint128 minted, uint128 booked) = pair.lendAssets(false, offer, address(0));

        assertEq(minted, uint256(offer).fullMulDiv(RAY, l), "the shares are the offer's image, floored");
        assertEq(booked, uint256(minted).fullMulDiv(l, RAY), "the booked principal is the shares' image, floored");
        assertLt(booked, offer, "the sub-share remainder of the offer is forfeited");
        (uint128 raw, uint128 held,) = views.getSupplyPosition(newcomer, false);
        assertEq(held, minted, "the position holds the minted shares");
        assertEq(raw, booked, "and books their image, never the offer");
        _assertNotShort();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendAssets_onToken1Of18x6_paysTheNamedAssetsExactlyAndCeilsTheBurn() public {
        uint256 l = _seasonToken1Index();
        vm.prank(newcomer);
        pair.lendAssets(false, 100_000e6, address(0));
        (, uint128 held,) = views.getSupplyPosition(newcomer, false);
        uint128 assets = 40_000e6 + 1;
        uint256 walletBefore = token1.balanceOf(newcomer);

        vm.prank(newcomer);
        (uint128 burned,) = pair.unlendAssets(false, assets, address(0));

        assertEq(token1.balanceOf(newcomer) - walletBefore, assets, "the caller received exactly what it named");
        assertEq(burned, uint256(assets).fullMulDivUp(RAY, l), "the burn is the covering share count, ceiled");
        assertEq(burned, uint256(assets).fullMulDiv(RAY, l) + 1, "one share above the floored count");
        assertGe(uint256(burned).fullMulDiv(l, RAY), assets, "the burn is worth at least the payout");
        (, uint128 heldAfter,) = views.getSupplyPosition(newcomer, false);
        assertEq(held - heldAfter, burned, "the position lost exactly the reported burn");
        _assertNotShort();
    }
}

contract UniPoolPairLpBurnRoundingToken1SideTest is UniPoolPairActorRoundingFixture {
    function test_burn_aToken1InterestLegOnA6x18PairLeavesNoOverBurnForTheLPsWhoStay() public {
        _deploy(_config(1));
        _zeroFees();
        uint128 reserve = uint128(_ledger(false).pricingReserve);
        pair.forceSideLedger(false, reserve, 3, 0, 5e20 * RAY);
        token1.mint(address(pair), 15e20 - uint256(reserve));
        uint256 basisBefore = _lpBasis(false);
        uint256 supply = lpOf(address(pair)).totalSupply();
        (, uint128 out1) = _burn(lp, supply / 3);
        assertGt(out1, reserve / 3, "the payout carries an interest leg");
        assertEq(basisBefore - _lpBasis(false), out1, "the LP basis drops by exactly the payout");
        assertEq(_ledger(false).reserveShares, 2, "one share burned for a payout worth under one share");
        _assertNotShort();
    }

    function test_burn_aDepletingToken1PayoutOnA6x18PairCarriesTheReserveRemnantAsDust() public {
        _deploy(_config(1));
        _zeroFees();
        uint128 reserve = uint128(_ledger(false).pricingReserve);
        pair.forceSideLedger(false, reserve, 2, 0, 75e19 * RAY);
        token1.mint(address(pair), 15e20 - uint256(reserve));
        _burn(lp, _lpBalance(lp));
        assertEq(_ledger(false).reserveShares, 0, "the full exit took every reserve share");
        assertGt(_ledger(false).pricingReserve, 0, "the dead LP's principal stays on the curve");
        assertGe(
            _ledger(false).reserveDust,
            _ledger(false).pricingReserve,
            "the remnant is carried as dust, never orphaned under the basis"
        );
        _assertNotShort();
    }
}
