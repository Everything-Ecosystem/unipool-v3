// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { MAX_A, MAX_GAMMA, MAX_GAMMA_SMALL, MIN_A, MIN_GAMMA } from "../../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { BigSign } from "../../utils/BigSign.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";

contract TryGetDSeededBoxHarness {
    function cold(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }

    function warm(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dSeed)
        external
        pure
        returns (uint256 d_, bool ok_)
    {
        (d_, ok_) = CryptoSwapMath._tryGetDSeeded(ann, gamma, x0, x1, dSeed);
    }
}

contract CryptoSwapMathTryGetDSeededAcrossTheBoxTest is Test {
    TryGetDSeededBoxHarness internal h;

    function setUp() public {
        h = new TryGetDSeededBoxHarness();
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

    function _pricedStates() internal pure returns (uint256[2][5] memory states_) {
        states_ = [
            [uint256(2e24), 12e23],
            [uint256(1e24), 1e24],
            [uint256(3e23), 1e24],
            [uint256(5e31), 4e31],
            [uint256(3e17), 2e17]
        ];
    }

    function _window(uint256 d) internal pure returns (uint256 window_) {
        window_ = (d >> 60) + 16;
    }

    function _dist(uint256 a, uint256 b) internal pure returns (uint256 dist_) {
        dist_ = a > b ? a - b : b - a;
    }

    function _outcome(bytes memory call) internal view returns (bool called_, bytes memory ret_) {
        (called_, ret_) = address(h).staticcall(call);
    }

    function _assertSameVerdict(bytes memory coldRet, bytes memory warmRet)
        internal
        pure
        returns (uint256 pricedCold_, uint256 pricedWarm_)
    {
        (uint256 dCold, bool okCold) = abi.decode(coldRet, (uint256, bool));
        (uint256 dWarm, bool okWarm) = abi.decode(warmRet, (uint256, bool));
        assertEq(okWarm, okCold, "the same verdict");
        if (!okCold) {
            assertEq(dWarm, dCold, "the same failure value");
            return (0, 0);
        }
        (pricedCold_, pricedWarm_) = (dCold, dWarm);
    }

    function _assertInsideTheRootWindow(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d) internal pure {
        uint256 window = _window(d);
        assertLe(BigSign.signF(ann, gamma, x0, x1, d + window), 0, "the exact root is not above the solve's window");
        assertGe(BigSign.signF(ann, gamma, x0, x1, d - window), 0, "the exact root is not under the solve's window");
    }

    function _assertWarmKeepsTheColdOutcome(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 dSeed)
        internal
        view
        returns (uint256 apart_, uint256 dCold_, uint256 dWarm_)
    {
        (bool coldCall, bytes memory coldRet) = _outcome(abi.encodeCall(h.cold, (ann, gamma, x0, x1)));
        (bool warmCall, bytes memory warmRet) = _outcome(abi.encodeCall(h.warm, (ann, gamma, x0, x1, dSeed)));
        assertEq(warmCall, coldCall, "the same revert surface");
        if (!coldCall) {
            assertEq(warmRet, coldRet, "the same revert data");
            return (0, 0, 0);
        }
        (dCold_, dWarm_) = _assertSameVerdict(coldRet, warmRet);
        if (dCold_ == 0) return (0, 0, 0);
        apart_ = _dist(dWarm_, dCold_);
        // the solve's stopping rule `diff·1e14 < max(1e16, d)`: the distance {_tryGetDSeeded}'s NatSpec promises
        assertLt(
            apart_ * 10 ** 14,
            FixedPointMathLib.max(10 ** 16, dCold_),
            "a warm root within the Newton tolerance of the cold one"
        );
    }

    function _seeds(uint256 x0, uint256 x1, uint256 dCold) internal pure returns (uint256[9] memory seeds_) {
        seeds_ = [
            uint256(1),
            2 * FixedPointMathLib.sqrt(x0 * x1),
            x0 + x1,
            10 * (x0 + x1),
            dCold + 1,
            dCold + dCold / 100,
            dCold - dCold / 100,
            dCold - dCold / 1e9,
            type(uint128).max
        ];
    }

    function _farthestWarmRoot(uint256 ann, uint256 gamma, uint256 x0, uint256 x1)
        internal
        view
        returns (uint256 apart_, uint256 dCold_)
    {
        (dCold_,) = h.cold(ann, gamma, x0, x1);
        uint256[9] memory seeds = _seeds(x0, x1, dCold_);
        for (uint256 i; i < seeds.length; ++i) {
            (uint256 apart, uint256 priced, uint256 dWarm) =
                _assertWarmKeepsTheColdOutcome(ann, gamma, x0, x1, seeds[i]);
            assertEq(priced, dCold_, "the state prices");
            _assertInsideTheRootWindow(ann, gamma, x0, x1, dCold_);
            _assertInsideTheRootWindow(ann, gamma, x0, x1, dWarm);
            if (apart > apart_) apart_ = apart;
        }
    }

    function test_tryGetDSeeded_anySeedKeepsTheColdVerdictAndARootInsideTheSolveWindowAtEveryCornerOfTheBox()
        public
        view
    {
        uint256[2][7] memory curves = _curves();
        uint256[2][5] memory states = _pricedStates();
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                _farthestWarmRoot(curves[i][0], curves[i][1], states[k][0], states[k][1]);
            }
        }
    }

    function test_tryGetDSeeded_warmRootStaysWithinTheDocumentedDistanceOfTheColdOneAboveTheLowestAmplificationAndGamma()
        public
        view
    {
        uint256[2][7] memory curves = _curves();
        uint256[2][5] memory states = _pricedStates();
        for (uint256 i = 1; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                (uint256 apart, uint256 dCold) =
                    _farthestWarmRoot(curves[i][0], curves[i][1], states[k][0], states[k][1]);
                assertLe(apart, 4 + dCold / 1e25, "a warm root within 4 + D/1e25 of the cold one");
            }
        }
    }

    function test_tryGetDSeeded_anySeedKeepsTheColdFailureValueAtEveryCornerOfTheBox() public view {
        uint256[2][7] memory curves = _curves();
        uint256[2][4] memory states =
            [[uint256(1e24), 1], [uint256(4e16), 3e16], [uint256(6e32), 7e32], [uint256(1e24), 1e19]];
        for (uint256 i; i < curves.length; ++i) {
            for (uint256 k; k < states.length; ++k) {
                (uint256 x0, uint256 x1) = (states[k][0], states[k][1]);
                uint256[4] memory seeds = [uint256(1), x0 + x1, 2 * FixedPointMathLib.sqrt(x0 * x1), 10 * (x0 + x1)];
                for (uint256 s; s < seeds.length; ++s) {
                    (, uint256 priced,) = _assertWarmKeepsTheColdOutcome(curves[i][0], curves[i][1], x0, x1, seeds[s]);
                    assertEq(priced, 0, "the state does not price");
                }
            }
        }
    }

    function test_tryGetDSeeded_aboveTheKneeAStateTheBandRefusesFailsAsZeroWhateverTheSeed() public view {
        (uint256 dKnee, bool okKnee) = h.cold(MAX_A, MAX_GAMMA_SMALL, 1e24, 32e21);
        assertTrue(okKnee, "premise: the 3% side prices at the knee");
        uint256[4] memory seeds = [uint256(1), dKnee, 1e24 + 32e21, 3e24];
        for (uint256 s; s < seeds.length; ++s) {
            (uint256 d, bool ok) = h.warm(MAX_A, MAX_GAMMA, 1e24, 32e21, seeds[s]);
            assertFalse(ok, "at the ceiling the 3% side is under the band");
            assertEq(d, 0, "relative geometry fails as zero");
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_tryGetDSeeded_anySeedKeepsTheColdVerdictAcrossTheBox(
        uint256 annSeed,
        uint256 gammaSeed,
        uint256 x0,
        uint256 ratio,
        uint256 dSeed,
        bool swap
    ) public view {
        uint256 ann = FixedPointMathLib.max(bound(annSeed, MIN_A, MAX_A) >> (annSeed % 17), MIN_A);
        uint256 gamma = FixedPointMathLib.max(bound(gammaSeed, MIN_GAMMA, MAX_GAMMA) >> (gammaSeed % 25), MIN_GAMMA);
        x0 = bound(x0, 1e18, 1e32);
        uint256 x1 = x0 * bound(ratio, 5e13, WAD) / WAD;
        if (swap) (x0, x1) = (x1, x0);
        _assertWarmKeepsTheColdOutcome(ann, gamma, x0, x1, bound(dSeed, 1, 2 * (x0 + x1)));
    }
}
