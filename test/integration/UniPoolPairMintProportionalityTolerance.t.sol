// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairMintProportionalityToleranceTest is UniPoolPairActorRoundingFixture {
    using FixedPointMathLib for uint256;

    function _forceIndex(bool isToken0, uint256 index) internal {
        pair.forceSupplyIndex(isToken0, index);
        Ledger memory l = _ledger(isToken0);
        uint256 claim = SupplyIndex._lpPricingBasis(l.reserveShares, index, l.reserveDust, l.reserveDustFraction);
        uint256 have = _token(isToken0).balanceOf(address(pair));
        if (claim > have) _token(isToken0).mint(address(pair), claim - have);
    }

    function _divergedPair(uint256 pick, uint256 index0, uint256 index1) internal {
        _deploy(_config(pick));
        _zeroFees();
        _forceIndex(true, index0);
        _forceIndex(false, index1);
        (uint256 basis0, uint256 basis1) = ipair.previewMintBasis();
        (uint256 reserve0, uint256 reserve1) = ipair.getReserves();
        assertTrue(basis0 * reserve1 != basis1 * reserve0, "the basis ratio departs from the reserve ratio");
        (uint256 stored0, uint256 stored1) = ipair.getMintBasis();
        assertEq(stored0, basis0, "nothing to settle: the stored basis is the previewed one");
        assertEq(stored1, basis1, "nothing to settle: the stored basis is the previewed one");
    }

    function _inverseMod(uint256 a, uint256 m) internal pure returns (uint256 inverse_) {
        int256 t;
        int256 nextT = 1;
        uint256 r = m;
        uint256 nextR = a % m;
        while (nextR != 0) {
            uint256 q = r / nextR;
            (t, nextT) = (nextT, t - int256(q) * nextT);
            (r, nextR) = (nextR, r - q * nextR);
        }
        assertEq(r, 1, "coprime bases: every distance is reachable");
        inverse_ = t < 0 ? uint256(t + int256(m)) : uint256(t);
    }

    function _depositAtDistance(int256 distance) internal view returns (uint128 amount0_, uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = ipair.previewMintBasis();
        uint256 residue = distance >= 0 ? uint256(distance) % basis0 : (basis0 - uint256(-distance) % basis0) % basis0;
        uint256 amount0 = mulmod(residue, _inverseMod(basis1, basis0), basis0);
        if (amount0 < basis0 / 10) amount0 += basis0;
        int256 scaled = int256(basis1 * amount0) - distance;
        assertEq(uint256(scaled) % basis0, 0, "the solved leg is exact");
        (amount0_, amount1_) = (uint128(amount0), uint128(uint256(scaled) / basis0));
        assertEq(
            int256(basis1 * amount0_) - int256(basis0 * amount1_), distance, "the deposit sits at the asked distance"
        );
    }

    function _tryMint(uint128 amount0, uint128 amount1) internal returns (bool ok_, bytes4 selector_) {
        uint256 snapshot = vm.snapshotState();
        token0.mint(entrant, amount0);
        token1.mint(entrant, amount1);
        vm.startPrank(entrant);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try ipair.mint(amount0, amount1, entrant, "") returns (uint256 minted) {
            ok_ = minted > 0;
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
        vm.stopPrank();
        vm.revertToStateAndDelete(snapshot);
    }

    function _assertMintsAt(int256 distance) internal {
        (uint128 amount0, uint128 amount1) = _depositAtDistance(distance);
        (bool ok, bytes4 selector) = _tryMint(amount0, amount1);
        assertTrue(ok, string.concat("a deposit at the tolerance mints: ", vm.toString(selector)));
    }

    function _assertRefusedAt(int256 distance) internal {
        (uint128 amount0, uint128 amount1) = _depositAtDistance(distance);
        (bool ok, bytes4 selector) = _tryMint(amount0, amount1);
        assertFalse(ok, "a deposit one past the tolerance is refused");
        assertEq(selector, IUniPoolPairCore.UniPoolPairMintNotProportional.selector, "refused as not proportional");
    }

    function _assertToleranceBoundary() internal {
        (uint256 basis0, uint256 basis1) = ipair.previewMintBasis();
        int256 tolerance = int256(basis0 + basis1);
        _assertMintsAt(tolerance);
        _assertMintsAt(-tolerance);
        _assertRefusedAt(tolerance + 1);
        _assertRefusedAt(-tolerance - 1);
    }

    function _assertUnitWalk() internal {
        (uint256 basis0, uint256 basis1) = ipair.previewMintBasis();
        uint256 amount0 = basis0 / 10 + 7;
        uint256 amount1 = amount0.fullMulDiv(basis1, basis0);
        uint256 accepted;
        uint256 refused;
        for (uint256 leg; leg < 2; ++leg) {
            for (uint256 k; k <= 6; ++k) {
                (uint256 a0, uint256 a1) = leg == 0 ? (amount0, amount1 + k - 3) : (amount0 + k - 3, amount1);
                bool within = FixedPointMathLib.dist(basis1 * a0, basis0 * a1) <= basis0 + basis1;
                (bool ok, bytes4 selector) = _tryMint(uint128(a0), uint128(a1));
                assertEq(ok, within, "a unit step mints exactly while the deposit is within the tolerance");
                if (ok) {
                    ++accepted;
                } else {
                    ++refused;
                    assertEq(selector, IUniPoolPairCore.UniPoolPairMintNotProportional.selector, "refused by the gate");
                }
            }
        }
        assertGt(accepted, 0, "the walk crosses accepted deposits");
        assertGt(refused, 0, "the walk crosses refused deposits");
    }

    function test_mint_acceptsAtTheToleranceAndRefusesOnePast_18_18() public {
        _divergedPair(0, RAY + RAY / 7 + 3, RAY + 13);
        _assertToleranceBoundary();
    }

    function test_mint_acceptsAtTheToleranceAndRefusesOnePast_cheap6_18() public {
        _divergedPair(1, RAY + RAY / 7 + 3, RAY + 13);
        _assertToleranceBoundary();
    }

    function test_mint_acceptsAtTheToleranceAndRefusesOnePast_18_6() public {
        _divergedPair(3, RAY + 17, RAY + RAY / 9 + 1);
        _assertToleranceBoundary();
    }

    function test_mint_unitWalkAroundTheBasisRatioMintsExactlyWithinTheTolerance_18_18() public {
        _divergedPair(0, RAY + RAY / 7 + 3, RAY + 13);
        _assertUnitWalk();
    }

    function test_mint_unitWalkAroundTheBasisRatioMintsExactlyWithinTheTolerance_cheap6_18() public {
        _divergedPair(1, RAY + RAY / 7 + 3, RAY + 13);
        _assertUnitWalk();
    }
}
