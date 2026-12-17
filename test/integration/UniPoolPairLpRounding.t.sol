// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairLpRoundingTest is UniPoolPairActorRoundingFixture {
    using FixedPointMathLib for uint256;

    function _forceIndex(bool isToken0, uint256 index) internal {
        pair.forceSupplyIndex(isToken0, index);
        Ledger memory l = _ledger(isToken0);
        uint256 claim = SupplyIndex._lpPricingBasis(l.reserveShares, index, l.reserveDust, l.reserveDustFraction);
        uint256 have = _token(isToken0).balanceOf(address(pair));
        if (claim > have) _token(isToken0).mint(address(pair), claim - have);
    }

    function _basisAmount1(uint128 amount0) internal view returns (uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = ipair.previewMintBasis();
        amount1_ = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
    }

    function _roundTrip(uint128 amount0) internal {
        uint128 amount1 = _basisAmount1(amount0);
        uint256 basis0Before = _lpBasis(true);
        uint256 basis1Before = _lpBasis(false);
        uint256 minted = _mint(entrant, amount0, amount1);
        _assertNotShort();
        (uint128 out0, uint128 out1) = _burn(entrant, minted);
        assertLe(out0, amount0, "the minter never redeems more token0 than it deposited");
        assertLe(out1, amount1, "the minter never redeems more token1 than it deposited");
        assertGe(_lpBasis(true), basis0Before, "the round trip never takes token0 from the incumbents");
        assertGe(_lpBasis(false), basis1Before, "the round trip never takes token1 from the incumbents");
        _assertNotShort();
    }

    function test_getMintBasis_roundsTheShareClaimUp() public {
        _deploy(_config(0));
        _zeroFees();
        _forceIndex(true, RAY + RAY / 3 + 11);
        Ledger memory l = _ledger(true);
        (uint256 basis0, uint256 basis1) = ipair.getMintBasis();
        assertEq(basis0, SupplyIndex._priceOfShares(l.reserveShares, l.supplyIndex) + l.reserveDust, "ceiled claim");
        assertEq(basis0, _lpBasis(true) + 1, "one unit above the floored claim on a non-integer share value");
        assertEq(basis1, _lpBasis(false), "an integer claim is unchanged");
        (uint256 preview0, uint256 preview1) = ipair.previewMintBasis();
        assertEq(preview0, basis0, "the preview twin");
        assertEq(preview1, basis1, "the preview twin");
    }

    function test_mint_pricesOnTheCeiledBasis() public {
        _deploy(_config(0));
        _zeroFees();
        _forceIndex(true, RAY + RAY / 3 + 11);
        uint256 supply = lpOf(address(pair)).totalSupply();
        (uint256 basis0, uint256 basis1) = ipair.getMintBasis();
        uint128 amount0 = 1000e18 + 7;
        uint128 amount1 = _basisAmount1(amount0);
        uint256 minted = _mint(entrant, amount0, amount1);
        assertEq(
            minted,
            FixedPointMathLib.min(
                uint256(amount0).fullMulDiv(supply, basis0), uint256(amount1).fullMulDiv(supply, basis1)
            ),
            "the LP amount is the two-side floor on the ceiled basis"
        );
    }

    function test_mint_roundTripAtAForcedIndex_18_18() public {
        _deploy(_config(0));
        _zeroFees();
        _forceIndex(true, RAY + RAY / 3 + 11);
        _forceIndex(false, 2 * RAY + 7);
        _roundTrip(1000e18 + 7);
        _roundTrip(3);
    }

    function test_mint_roundTripAtAForcedIndex_cheap6_18() public {
        _deploy(_config(1));
        _zeroFees();
        _forceIndex(true, RAY + RAY / 7 + 3);
        _forceIndex(false, RAY + 13);
        _roundTrip(5000e6 + 7);
        _roundTrip(1e6 + 1);
    }

    function test_mint_roundTripAtAForcedIndex_18_6() public {
        _deploy(_config(3));
        _zeroFees();
        _forceIndex(true, RAY + 17);
        _forceIndex(false, RAY + RAY / 9 + 1);
        _roundTrip(1e18 + 7);
    }

    function test_mint_roundTripAtAForcedIndex_8_18() public {
        _deploy(_config(4));
        _zeroFees();
        _forceIndex(true, 3 * RAY + 5);
        _forceIndex(false, RAY + RAY / 11);
        _roundTrip(1e8 + 3);
    }

    function test_mint_roundTripAtAForcedIndex_6_6() public {
        _deploy(_config(5));
        _zeroFees();
        _forceIndex(true, RAY + RAY / 3);
        _forceIndex(false, RAY + RAY / 5 + 1);
        _roundTrip(1000e6 + 7);
    }

    function _interestCycle(bool isToken0, uint128 amountOut) internal {
        LoanId id = _openLoan(isToken0, amountOut);
        _assertNotShort();
        vm.warp(vm.getBlockTimestamp() + 37 days + 11);
        ipair.updateState();
        _assertNotShort();
        _repayLoan(isToken0, id);
        _assertNotShort();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_mint_roundTripAfterARealInterestCycle_18_18() public {
        _deploy(_config(0));
        _zeroFees();
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        _interestCycle(true, 80_000e18 + 7);
        _interestCycle(false, 40_000e18 + 3);
        assertGt(_ledger(true).supplyIndex, RAY, "the cycle grew the token0 index");
        _roundTrip(1000e18 + 7);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_mint_roundTripAfterARealInterestCycle_cheap6_18() public {
        _deploy(_config(1));
        _zeroFees();
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        _interestCycle(true, 120_000e6 + 7);
        _interestCycle(false, 40e18 + 3);
        _roundTrip(5000e6 + 7);
    }

    function test_burn_interestLegLeavesNoOverBurnForTheLPsWhoStay() public {
        _deploy(_config(0));
        _zeroFees();
        uint128 reserve = uint128(_ledger(true).pricingReserve);
        pair.forceSideLedger(true, reserve, 3, 0, 1e24 * RAY);
        token0.mint(address(pair), 3e24 - uint256(reserve));
        uint256 basisBefore = _lpBasis(true);
        uint256 supply = lpOf(address(pair)).totalSupply();
        (uint128 out0,) = _burn(lp, supply / 3);
        assertGt(out0, reserve / 3, "the payout carries an interest leg");
        assertEq(basisBefore - _lpBasis(true), out0, "the LP basis drops by exactly the payout");
        assertEq(_ledger(true).reserveShares, 2, "one share burned for a payout worth under one share");
        _assertNotShort();
    }

    function test_burn_depletingPayoutCarriesTheReserveRemnantAsDust() public {
        _deploy(_config(0));
        _zeroFees();
        uint128 reserve = uint128(_ledger(true).pricingReserve);
        pair.forceSideLedger(true, reserve, 2, 0, 15e23 * RAY);
        token0.mint(address(pair), 3e24 - uint256(reserve));
        _burn(lp, _lpBalance(lp));
        Ledger memory l = _ledger(true);
        assertEq(l.reserveShares, 0, "the full exit took every reserve share");
        assertGt(l.pricingReserve, 0, "the dead LP's principal stays on the curve");
        assertGe(l.reserveDust, l.pricingReserve, "the remnant is carried as dust, never orphaned under the basis");
        _assertNotShort();
    }

    function testFuzz_mint_roundTripNeverRedeemsAboveTheDepositNorTakesFromTheIncumbents(
        uint8 pick,
        uint256 index0,
        uint256 index1,
        uint256 amountSeed
    ) public {
        _deploy(_config(pick));
        _zeroFees();
        _forceIndex(true, bound(index0, RAY, 8 * RAY));
        _forceIndex(false, bound(index1, RAY, 8 * RAY));
        uint128 amount0 = uint128(bound(amountSeed, _config(pick).genesis0 / 10_000, _config(pick).genesis0 / 2));
        (uint256 basis0, uint256 basis1) = ipair.previewMintBasis();
        (uint256 committed0, uint256 committed1) = ipair.getMintBasis();
        assertEq(basis0, committed0, "the preview twin (token0)");
        assertEq(basis1, committed1, "the preview twin (token1)");
        assertLe(basis0 - _lpBasis(true), 1, "the ceiled basis is under one unit above the claim");
        assertLe(basis1 - _lpBasis(false), 1, "the ceiled basis is under one unit above the claim");
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));

        uint256 lpBasis0Before = _lpBasis(true);
        uint256 lpBasis1Before = _lpBasis(false);
        uint256 minted = _mint(entrant, amount0, amount1);
        _assertNotShort();
        (uint128 out0, uint128 out1) = _burn(entrant, minted);
        assertLe(out0, amount0, "the minter never redeems more token0 than it deposited");
        assertLe(out1, amount1, "the minter never redeems more token1 than it deposited");
        assertGe(_lpBasis(true), lpBasis0Before, "the round trip never takes token0 from the incumbents");
        assertGe(_lpBasis(false), lpBasis1Before, "the round trip never takes token1 from the incumbents");
        _assertNotShort();
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_mint_dustDepositOfUnderTwoLpUnitsNeverRedeemsAboveItNorTakesFromTheIncumbents(
        uint8 pick,
        uint256 index0,
        uint256 index1,
        uint256 amountSeed,
        bool ceilToken1
    ) public {
        _deploy(_config(pick));
        _zeroFees();
        _forceIndex(true, bound(index0, RAY, 8 * RAY));
        _forceIndex(false, bound(index1, RAY, 8 * RAY));
        (uint256 basis0, uint256 basis1) = ipair.getMintBasis();
        uint256 supply = ipair.getLPSupply();
        uint128 amount0 = uint128(bound(amountSeed, 1, FixedPointMathLib.max(basis0.fullMulDivUp(2, supply), 1)));
        uint128 amount1 = uint128(
            ceilToken1 ? uint256(amount0).fullMulDivUp(basis1, basis0) : uint256(amount0).fullMulDiv(basis1, basis0)
        );
        if (amount1 == 0) amount1 = 1;
        _assertDustRoundTrip(amount0, amount1, false);
    }

    function test_mint_aDepositOneRawUnitShortOfAnLpUnitIsRefusedAsMintingNothing() public {
        _deploy(_config(0));
        _zeroFees();
        _forceIndex(true, 8 * RAY);
        _forceIndex(false, 8 * RAY);
        (uint256 basis0, uint256 basis1) = ipair.getMintBasis();
        uint256 supply = ipair.getLPSupply();
        assertGt(basis0, supply, "an LP unit is worth more than one raw unit of token0 here");
        uint128 amount0 = uint128(basis0.divUp(supply) - 1);
        uint128 amount1 = uint128(uint256(amount0).fullMulDivUp(basis1, basis0));
        token0.mint(entrant, amount0);
        token1.mint(entrant, amount1);
        vm.startPrank(entrant);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector);
        ipair.mint(amount0, amount1, entrant, "");
        vm.stopPrank();
    }

    function test_mint_aDepositOfOneLpUnitAtAnEightfoldIndexRedeemsNoMoreThanItPaid() public {
        _deploy(_config(0));
        _zeroFees();
        _forceIndex(true, 8 * RAY);
        _forceIndex(false, 8 * RAY);
        (uint256 basis0, uint256 basis1) = ipair.getMintBasis();
        uint128 amount0 = uint128(basis0.divUp(ipair.getLPSupply()));
        uint128 amount1 = uint128(uint256(amount0).fullMulDivUp(basis1, basis0));
        assertEq(_assertDustRoundTrip(amount0, amount1, true), 1, "the deposit mints exactly one LP unit");
    }

    function _assertDustRoundTrip(uint128 amount0, uint128 amount1, bool burnPays) internal returns (uint256 minted_) {
        (uint256 basis0, uint256 basis1) = ipair.getMintBasis();
        uint256 supply = ipair.getLPSupply();
        uint256 quoted = FixedPointMathLib.min(
            uint256(amount0).fullMulDiv(supply, basis0), uint256(amount1).fullMulDiv(supply, basis1)
        );
        uint256 lpBasis0Before = _lpBasis(true);
        uint256 lpBasis1Before = _lpBasis(false);
        token0.mint(entrant, amount0);
        token1.mint(entrant, amount1);
        vm.startPrank(entrant);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try ipair.mint(amount0, amount1, entrant, "") returns (uint256 minted) {
            minted_ = minted;
        } catch (bytes memory err) {
            assertEq(
                bytes4(err),
                IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector,
                "a dust mint is refused only as minting nothing"
            );
            assertEq(quoted, 0, "a refused dust mint is one worth no LP unit");
            vm.stopPrank();
            return 0;
        }
        vm.stopPrank();
        assertEq(minted_, quoted, "the dust mint issues the floored LP quote");
        _assertNotShort();
        assertGe(
            _lpBasis(true).fullMulDiv(supply, supply + minted_),
            lpBasis0Before,
            "a dust mint never dilutes the incumbents' token0 claim"
        );
        assertGe(
            _lpBasis(false).fullMulDiv(supply, supply + minted_),
            lpBasis1Before,
            "a dust mint never dilutes the incumbents' token1 claim"
        );
        _assertDustBurn(minted_, amount0, amount1, lpBasis0Before, lpBasis1Before, burnPays);
        _assertNotShort();
    }

    function _assertDustBurn(
        uint256 minted,
        uint128 amount0,
        uint128 amount1,
        uint256 lpBasis0Before,
        uint256 lpBasis1Before,
        bool burnPays
    ) internal {
        uint128 out0;
        uint128 out1;
        if (burnPays) {
            (out0, out1) = _burn(entrant, minted);
        } else {
            vm.prank(entrant);
            try ipair.burn(minted, entrant) returns (uint128 paid0, uint128 paid1) {
                (out0, out1) = (paid0, paid1);
            } catch (bytes memory err) {
                assertEq(
                    bytes4(err),
                    IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector,
                    "a dust burn is refused only as paying nothing on a side"
                );
                assertTrue(
                    _burnShareFloorsToZero(true, minted) || _burnShareFloorsToZero(false, minted),
                    "a dust burn is refused only while its share of a non-empty side is worth under one raw unit"
                );
                return;
            }
        }
        assertLe(out0, amount0, "the dust minter never redeems more token0 than it deposited");
        assertLe(out1, amount1, "the dust minter never redeems more token1 than it deposited");
        assertGe(_lpBasis(true), lpBasis0Before, "the dust round trip never takes token0 from the incumbents");
        assertGe(_lpBasis(false), lpBasis1Before, "the dust round trip never takes token1 from the incumbents");
    }

    function _burnShareFloorsToZero(bool isToken0, uint256 lpAmount) internal view returns (bool floors_) {
        Ledger memory l = _ledger(isToken0);
        (,, uint24 burnFeePips) = ipair.getFeesPips();
        uint256 numerator = lpAmount * (PIPS - burnFeePips);
        uint256 denominator = ipair.getLPSupply() * PIPS;
        floors_ = (l.pricingReserve != 0 || l.reserveShares != 0)
            && uint256(l.pricingReserve).fullMulDiv(numerator, denominator) == 0
            && uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY).fullMulDiv(numerator, denominator) == 0;
    }

    function testFuzz_burn_lpBasisDropsByExactlyThePayout(
        uint256 sharesSeed,
        uint256 valueSeed,
        uint256 dustSeed,
        uint256 lpSeed
    ) public {
        _deploy(_config(0));
        _zeroFees();
        uint256 reserve = _ledger(true).pricingReserve;
        uint256 shares = bound(sharesSeed, 1, 1e6);
        uint256 shareValue = bound(valueSeed, reserve / shares + 1, 4 * (reserve / shares) + 1);
        uint256 dust = bound(dustSeed, 0, shareValue - 1);
        pair.forceSideLedger(true, uint128(reserve), uint128(shares), uint128(dust), shareValue * RAY);
        token0.mint(address(pair), shares * shareValue + dust - reserve);
        uint256 basisBefore = _lpBasis(true);

        (uint128 out0,) = _burn(lp, bound(lpSeed, _lpBalance(lp) / 1000, _lpBalance(lp)));
        Ledger memory l = _ledger(true);
        assertEq(basisBefore - _lpBasis(true), out0, "the LP basis drops by exactly the payout");
        if (l.reserveShares == 0) {
            assertGe(l.reserveDust, l.pricingReserve, "a depleting burn carries the reserve remnant as dust");
        }
        _assertNotShort();
    }

    function testFuzz_burn_lpBasisDropsByThePayoutAtANonIntegerShareValue(uint256 indexSeed, uint256 lpSeed) public {
        _deploy(_config(0));
        _zeroFees();
        _forceIndex(true, bound(indexSeed, RAY, 50 * RAY));
        uint256 basisBefore = _lpBasis(true);
        (uint128 out0,) = _burn(lp, bound(lpSeed, _lpBalance(lp) / 1000, _lpBalance(lp)));
        uint256 drop = basisBefore - _lpBasis(true);
        assertGe(drop, out0, "the burn never leaves a paid claim behind");
        assertLe(drop, uint256(out0) + 1, "and never over-burns more than the floors' merge");
        _assertNotShort();
    }
}
