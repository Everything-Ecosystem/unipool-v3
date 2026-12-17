// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    MAX_A,
    MAX_D,
    MAX_GAMMA,
    MAX_GAMMA_SMALL,
    MIN_A,
    MIN_D,
    MIN_GAMMA
} from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairEffectiveState as EffState } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract BracketDomainHarness {
    function tryGetY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256, bool) {
        return CryptoSwapMath._tryGetY(ann, gamma, x, d);
    }

    function getY(uint256 ann, uint256 gamma, uint256 x, uint256 d) external pure returns (uint256) {
        return CryptoSwapMath._getY(ann, gamma, x, d);
    }

    function getD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256) {
        return CryptoSwapMath._getD(ann, gamma, x0, x1);
    }

    function bracket(uint256 ann, uint256 gamma, uint256 d) external pure returns (EffState.Bracket memory) {
        return EffState.bracket(ann, gamma, d);
    }

    function bracketFloor(uint256 gamma, uint256 d) external pure returns (uint256) {
        return EffState._bracketFloor(gamma, d);
    }

    function canonicalBracket(uint256 ann, uint256 gamma, uint256 d)
        external
        pure
        returns (uint256, uint256, uint256, uint256)
    {
        return EffState._canonicalBracket(ann, gamma, d);
    }
}

contract CryptoSwapMathBracketDomainTest is Test {
    using FixedPointMathLib for uint256;

    BracketDomainHarness internal harness;

    uint256 internal constant D_REF = 1_000_000e18;
    uint256 internal constant LEGACY_MAX_A = 4 * 10_000 * 1000;
    uint256 internal constant LEGACY_MAX_GAMMA = 2 * 10 ** 16;

    function setUp() public {
        placePinnedLibraries();
        harness = new BracketDomainHarness();
    }

    function _solveFloorWad(uint256 gamma) internal pure returns (uint256 floor_) {
        uint256 limMul = 100 * WAD;
        if (gamma > MAX_GAMMA_SMALL) limMul = limMul * MAX_GAMMA_SMALL / gamma;
        floor_ = 10 ** 36 / 2 / limMul;
    }

    function _anns() internal pure returns (uint256[7] memory anns_) {
        anns_ = [MIN_A, 4 * 10_000, 1_681_243, 4_000_000, LEGACY_MAX_A, 4 * 10_000 * 5000, MAX_A];
    }

    function _gammas() internal pure returns (uint256[8] memory gammas_) {
        gammas_ = [MIN_GAMMA, 1e14, 1e16, MAX_GAMMA_SMALL, 4e16, 1e17, 15e16, MAX_GAMMA];
    }

    function _assertEndpointsInsideTheFloor(uint256 ann, uint256 gamma, uint256 d) internal view {
        EffState.Bracket memory b = harness.bracket(ann, gamma, d);
        uint256 floor = harness.bracketFloor(gamma, d);
        string memory at = string.concat(" at ann=", vm.toString(ann), " gamma=", vm.toString(gamma));
        assertLt(b.lo, b.hi, string.concat("empty bracket", at));
        assertLt(b.pLo, b.pHi, string.concat("empty price window", at));
        assertGe(b.lo, floor, string.concat("lo below the floor", at));
        assertGe(b.yHi + b.yHi / 1e12, floor, string.concat("get_y(hi) below the floor", at));
        assertLe(b.hi, d * EffState.BRACKET_HI_MUL, string.concat("hi above the 4D cap", at));
        assertGe(b.lo, d / EffState.BRACKET_LO_DIV, string.concat("lo below the D/64 cap", at));
        (, bool okLo) = harness.tryGetY(ann, gamma, b.lo, d);
        (, bool okHi) = harness.tryGetY(ann, gamma, b.hi, d);
        assertTrue(okLo, string.concat("the cold solve rejects lo", at));
        assertTrue(okHi, string.concat("the cold solve rejects hi", at));
    }

    function test_bracket_endpointsClearTheSolveFloorAcrossTheBox() public view {
        uint256[7] memory anns = _anns();
        uint256[8] memory gammas = _gammas();
        for (uint256 i; i < anns.length; ++i) {
            for (uint256 j; j < gammas.length; ++j) {
                _assertEndpointsInsideTheFloor(anns[i], gammas[j], D_REF);
            }
        }
    }

    function test_bracket_cornersClearTheSolveFloorOverTheWholeDRange() public view {
        uint256 d = MIN_D;
        while (d <= MAX_D / 10) {
            _assertEndpointsInsideTheFloor(MAX_A, MAX_GAMMA, d);
            _assertEndpointsInsideTheFloor(MAX_A, MIN_GAMMA, d);
            _assertEndpointsInsideTheFloor(MIN_A, MAX_GAMMA, d);
            _assertEndpointsInsideTheFloor(MIN_A, MIN_GAMMA, d);
            d *= 10;
        }
        _assertEndpointsInsideTheFloor(MAX_A, MAX_GAMMA, MAX_D);
    }

    function testFuzz_bracket_endpointsClearTheSolveFloorEverywhere(uint256 ann, uint256 gamma, uint256 d) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        d = bound(d, MIN_D, MAX_D);
        _assertEndpointsInsideTheFloor(ann, gamma, d);
    }

    function testFuzz_bracket_isTheLegacyWindowAcrossTheLegacyBox(uint256 ann, uint256 gamma, uint256 d) public view {
        ann = bound(ann, MIN_A, LEGACY_MAX_A);
        gamma = bound(gamma, MIN_GAMMA, LEGACY_MAX_GAMMA);
        d = bound(d, MIN_D, MAX_D);
        EffState.Bracket memory b = harness.bracket(ann, gamma, d);
        assertEq(b.lo, d / EffState.BRACKET_LO_DIV, "lo moved off D/64");
        assertEq(b.hi, d * EffState.BRACKET_HI_MUL, "hi moved off 4D");
    }

    function test_bracket_hiIsTheFloorsMirrorWhereFourDFallsBelowIt() public view {
        uint256 floor = harness.bracketFloor(MAX_GAMMA, D_REF);
        (uint256 y4, bool ok4) = harness.tryGetY(MAX_A, MAX_GAMMA, D_REF * EffState.BRACKET_HI_MUL, D_REF);
        assertTrue(!ok4 || y4 < floor, "premise: 4D does not clear the floor at the ceiling corner");
        EffState.Bracket memory b = harness.bracket(MAX_A, MAX_GAMMA, D_REF);
        assertLt(b.hi, D_REF * EffState.BRACKET_HI_MUL, "hi left the 4D cap");
        assertApproxEqRel(b.yHi, floor, 1e6, "get_y(hi) is the floor");
        assertEq(b.hi, CryptoSwapMath.getYAnalytic(MAX_A, MAX_GAMMA, floor, D_REF), "hi is get_y(floor)");
    }

    function test_bracket_fixedFourDEndpointIsRejectedAtTheCeiling() public view {
        (, bool ok) = harness.tryGetY(MAX_A, MAX_GAMMA, D_REF * EffState.BRACKET_HI_MUL, D_REF);
        assertFalse(ok, "the pre-derivation 4D endpoint bricks the ceiling corner");
        (, bool okLo) = harness.tryGetY(MIN_A, MAX_GAMMA, D_REF / EffState.BRACKET_LO_DIV, D_REF);
        assertFalse(okLo, "the pre-derivation D/64 endpoint bricks the low-A ceiling corner");
    }

    function test_bracket_loRisesWithTheFloorAboveTheKnee() public view {
        EffState.Bracket memory b = harness.bracket(MIN_A, MAX_GAMMA, D_REF);
        uint256 floor = harness.bracketFloor(MAX_GAMMA, D_REF);
        assertGt(floor, D_REF / EffState.BRACKET_LO_DIV, "premise: the floor overtakes D/64 at the ceiling");
        assertEq(b.lo, floor, "lo is the floor");
    }

    function test_bracketFloor_isOneAndAHalfTheSolveFloor() public view {
        uint256[8] memory gammas = _gammas();
        for (uint256 j; j < gammas.length; ++j) {
            uint256 expected = D_REF.fullMulDiv(3 * _solveFloorWad(gammas[j]), 2 * WAD);
            assertEq(harness.bracketFloor(gammas[j], D_REF), expected, "floor is 1.5x the solve floor");
        }
        assertEq(_solveFloorWad(MAX_GAMMA_SMALL), 5e15, "the gamma-independent floor below the knee");
        assertEq(_solveFloorWad(MAX_GAMMA), MAX_GAMMA / 4, "gamma/4 above the knee");
    }

    function test_bracket_windowNarrowsAsGammaRises() public view {
        uint256[7] memory anns = _anns();
        uint256[8] memory gammas = _gammas();
        for (uint256 i; i < anns.length; ++i) {
            EffState.Bracket memory prev = harness.bracket(anns[i], gammas[0], D_REF);
            for (uint256 j = 1; j < gammas.length; ++j) {
                EffState.Bracket memory b = harness.bracket(anns[i], gammas[j], D_REF);
                assertGe(b.lo, prev.lo, "lo fell as gamma rose");
                assertLe(b.hi, prev.hi, "hi rose as gamma rose");
                prev = b;
            }
        }
    }

    function test_getY_neverRevertsAtEitherEndpointOnAnAdmittedConfig() public view {
        for (uint256 i; i <= 8; ++i) {
            uint256 ann = MIN_A + (MAX_A - MIN_A) * i / 8;
            for (uint256 j; j <= 8; ++j) {
                uint256 gamma = MIN_GAMMA + (MAX_GAMMA - MIN_GAMMA) * j / 8;
                EffState.Bracket memory b = harness.bracket(ann, gamma, D_REF);
                harness.getY(ann, gamma, b.lo, D_REF);
                harness.getY(ann, gamma, b.hi, D_REF);
            }
        }
    }

    function test_bracket_factoryDefaultsKeepTheLegacyWindow() public view {
        EffState.Bracket memory b = harness.bracket(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA, D_REF);
        assertEq(b.lo, D_REF / EffState.BRACKET_LO_DIV, "lo");
        assertEq(b.hi, D_REF * EffState.BRACKET_HI_MUL, "hi");
    }

    function test_getD_bracketEndpointRootsRoundTripToDAtTheCeiling() public view {
        EffState.Bracket memory b = harness.bracket(MAX_A, MAX_GAMMA, D_REF);
        uint256 dLo = harness.getD(MAX_A, MAX_GAMMA, b.lo, b.yLo);
        uint256 dHi = harness.getD(MAX_A, MAX_GAMMA, b.hi, b.yHi);
        uint256 errLo = dLo > D_REF ? dLo - D_REF : D_REF - dLo;
        uint256 errHi = dHi > D_REF ? dHi - D_REF : D_REF - dHi;
        assertLe(errLo.fullMulDiv(1e12, D_REF), 1, "lo round-trips through getD to within 1e-12 relative");
        assertLe(errHi.fullMulDiv(1e12, D_REF), 1, "hi round-trips through getD to within 1e-12 relative");
    }

    function testFuzz_canonicalBracket_sharesTheBracketEndpoints(uint256 ann, uint256 gamma, uint256 d) public view {
        ann = bound(ann, MIN_A, MAX_A);
        gamma = bound(gamma, MIN_GAMMA, MAX_GAMMA);
        d = bound(d, MIN_D, MAX_D);
        EffState.Bracket memory b = harness.bracket(ann, gamma, d);
        (uint256 lo, uint256 hi, uint256 pLo, uint256 pHi) = harness.canonicalBracket(ann, gamma, d);
        assertEq(lo, b.lo, "the same lo");
        if (b.hi == d * EffState.BRACKET_HI_MUL) assertEq(hi, b.hi, "the same 4D cap");
        else assertApproxEqRel(hi, b.hi, 1e6, "the same floor mirror to the solve tolerance");
        assertApproxEqRel(pLo, b.pLo, 1e6, "pLo to the solve tolerance");
        assertApproxEqRel(pHi, b.pHi, 1e6, "pHi to the solve tolerance");
        (, bool okLo) = harness.tryGetY(ann, gamma, lo, d);
        (, bool okHi) = harness.tryGetY(ann, gamma, hi, d);
        assertTrue(okLo && okHi, "the canonical endpoints solve");
    }

    function testFuzz_canonicalBracket_isTheLegacyWindowAcrossTheLegacyBox(uint256 ann, uint256 gamma, uint256 d)
        public
        view
    {
        ann = bound(ann, MIN_A, LEGACY_MAX_A);
        gamma = bound(gamma, MIN_GAMMA, LEGACY_MAX_GAMMA);
        d = bound(d, MIN_D, MAX_D);
        (uint256 lo, uint256 hi,,) = harness.canonicalBracket(ann, gamma, d);
        assertEq(lo, d / EffState.BRACKET_LO_DIV, "lo moved off D/64");
        assertEq(hi, d * EffState.BRACKET_HI_MUL, "hi moved off 4D");
    }
}
