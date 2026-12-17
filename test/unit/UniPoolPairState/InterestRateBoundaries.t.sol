// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { InterestParams } from "../../../src/UniPoolTypes.sol";
import { BPS, BPS_TO_RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";

contract InterestRateBoundariesTest is Test {
    uint256 internal constant MAX_BPS = FactoryConstants.MAX_INTEREST_RATE_BPS;
    uint256 internal constant MAX_RAY = MAX_BPS * BPS_TO_RAY;

    function _params(uint16 kink, uint32 base, uint32 optimal, uint32 add)
        internal
        pure
        returns (InterestParams memory p_)
    {
        p_ = InterestParams({
            protocolInterestFeePips: 150_000,
            optimalPointBps: kink,
            interestRateBaseBps: base,
            interestRateOptimalBps: optimal,
            interestRateAddBps: add
        });
    }

    function _ray(uint256 bps) internal pure returns (uint256 ray_) {
        ray_ = bps * BPS_TO_RAY;
    }

    function _kinks() internal pure returns (uint16[3] memory kinks_) {
        kinks_ = [uint16(1), uint16(9000), uint16(BPS - 1)];
    }

    function _caps() internal pure returns (uint256[4] memory caps_) {
        caps_ = [uint256(1), 3, 1e18 + 7, uint256(type(uint128).max)];
    }

    function test_calcInterestRate_zeroUsageIsTheBaseAtEveryKinkAndCapacity() public pure {
        uint32[3] memory bases = [uint32(0), uint32(2500), uint32(MAX_BPS)];
        uint16[3] memory kinks = _kinks();
        uint256[4] memory caps = _caps();
        for (uint256 b; b < bases.length; ++b) {
            for (uint256 k; k < kinks.length; ++k) {
                for (uint256 c; c < caps.length; ++c) {
                    uint32 optimal = bases[b] == MAX_BPS ? 0 : 1500;
                    uint32 add = bases[b] == MAX_BPS ? 0 : 18_500;
                    assertEq(
                        State._calcInterestRate(0, caps[c], _params(kinks[k], bases[b], optimal, add)),
                        _ray(bases[b]),
                        "no debt against a capacity: the base rate"
                    );
                }
            }
        }
    }

    function test_calcInterestRate_fullUsageIsTheSumOfTheThreeLegs() public pure {
        uint32[3][5] memory legs = [
            [uint32(300), uint32(1500), uint32(18_500)],
            [uint32(0), uint32(0), uint32(18_500)],
            [uint32(2500), uint32(1500), uint32(0)],
            [uint32(10_000), uint32(20_000), uint32(70_000)],
            [uint32(0), uint32(0), uint32(0)]
        ];
        uint16[3] memory kinks = _kinks();
        uint256[4] memory caps = _caps();
        for (uint256 l; l < legs.length; ++l) {
            for (uint256 k; k < kinks.length; ++k) {
                for (uint256 c; c < caps.length; ++c) {
                    InterestParams memory p = _params(kinks[k], legs[l][0], legs[l][1], legs[l][2]);
                    assertEq(
                        State._calcInterestRate(caps[c], caps[c], p),
                        _ray(uint256(legs[l][0]) + legs[l][1] + legs[l][2]),
                        "exactly 100% usage: base + optimal + add"
                    );
                }
            }
        }
    }

    function test_calcInterestRate_fullUsageWithTheSumAtTheMaximumIsTheMaximumUnclamped() public pure {
        InterestParams memory p = _params(9000, 10_000, 20_000, 70_000);
        assertEq(State._calcInterestRate(1e18, 1e18, p), MAX_RAY, "the sum at the maximum reaches it at 100%");
        assertEq(
            State._calcInterestRate(1e18 - 1, 1e18, p),
            MAX_RAY - 7e10,
            "one wei under 100% prices one wei of usage under the maximum"
        );
    }

    function test_calcInterestRate_atTheKinkIsBasePlusOptimalAtEveryKink() public pure {
        uint16[3] memory kinks = _kinks();
        for (uint256 k; k < kinks.length; ++k) {
            InterestParams memory p = _params(kinks[k], 2500, 1500, 18_500);
            uint256 cap = 1e22;
            uint256 atKink = cap * kinks[k] / BPS;
            assertEq(State._calcInterestRate(atKink, cap, p), _ray(2500 + 1500), "at the kink: base + optimal");
            assertLt(State._calcInterestRate(atKink - 1, cap, p), _ray(2500 + 1500), "one wei under it: below");
            assertGt(State._calcInterestRate(atKink + 1, cap, p), _ray(2500 + 1500), "one wei past it: above");
        }
    }

    function test_calcInterestRate_kinkAtOneBasisPointPricesTheAddLegFromTheSecond() public pure {
        InterestParams memory p = _params(1, 2500, 1500, 18_500);
        uint256 cap = 1e8;
        assertEq(State._calcInterestRate(5000, cap, p), _ray(2500 + 750), "half a basis point: half the optimal leg");
        assertEq(State._calcInterestRate(1e4, cap, p), _ray(2500 + 1500), "one basis point: the kink");
        assertEq(
            State._calcInterestRate(50_005_000, cap, p),
            _ray(2500 + 1500 + 9250),
            "half way from the kink to 100%: half the add leg"
        );
    }

    function test_calcInterestRate_kinkOneBelowFullPricesTheLastBasisPointOnTheAddLeg() public pure {
        InterestParams memory p = _params(uint16(BPS - 1), 2500, 1500, 18_500);
        uint256 cap = 1e8;
        assertEq(
            State._calcInterestRate(99_985_000, cap, p),
            _ray(2500) + FixedPointMathLib.mulDivUp(_ray(1500), 99_985, 99_990),
            "under the kink: the optimal leg pro rata, rounded up"
        );
        assertEq(State._calcInterestRate(99_990_000, cap, p), _ray(2500 + 1500), "at the kink: base + optimal");
        assertEq(
            State._calcInterestRate(99_995_000, cap, p),
            _ray(2500 + 1500 + 9250),
            "half a basis point past the kink: half the add leg"
        );
    }

    function test_calcInterestRate_zeroOptimalLegIsFlatUpToTheKink() public pure {
        InterestParams memory p = _params(9000, 2500, 0, 18_500);
        uint256 cap = 1e18;
        assertEq(State._calcInterestRate(0, cap, p), _ray(2500), "no usage: the base");
        assertEq(State._calcInterestRate(5e17 + 3, cap, p), _ray(2500), "half usage: still the base");
        assertEq(State._calcInterestRate(9e17, cap, p), _ray(2500), "at the kink: still the base");
        assertEq(State._calcInterestRate(95e16, cap, p), _ray(2500 + 9250), "half way past the kink: half the add");
    }

    function test_calcInterestRate_zeroAddLegIsFlatPastTheKink() public pure {
        InterestParams memory p = _params(9000, 2500, 1500, 0);
        assertEq(State._calcInterestRate(95e16, 1e18, p), _ray(2500 + 1500), "past the kink: base + optimal");
        assertEq(State._calcInterestRate(1e18, 1e18, p), _ray(2500 + 1500), "at 100%: base + optimal");
        assertEq(State._calcInterestRate(125e16, 1e18, p), _ray(2500 + 1500), "at 125%: base + optimal");
        assertEq(State._calcInterestRate(type(uint128).max, 1, p), _ray(2500 + 1500), "at any usage: base + optimal");
    }

    function test_calcInterestRate_eachLegAloneAtTheGovernanceMaximum() public pure {
        InterestParams memory onlyBase = _params(9000, uint32(MAX_BPS), 0, 0);
        assertEq(State._calcInterestRate(0, 1e18, onlyBase), MAX_RAY, "a maximal base: the maximum at no usage");
        assertEq(State._calcInterestRate(2e18, 1e18, onlyBase), MAX_RAY, "and at 200%");

        InterestParams memory onlyOptimal = _params(9000, 0, uint32(MAX_BPS), 0);
        assertEq(State._calcInterestRate(0, 1e18, onlyOptimal), 0, "a maximal optimal leg: zero at no usage");
        assertEq(State._calcInterestRate(45e16, 1e18, onlyOptimal), MAX_RAY / 2, "half of it at half the kink");
        assertEq(State._calcInterestRate(9e17, 1e18, onlyOptimal), MAX_RAY, "the maximum at the kink");
        assertEq(State._calcInterestRate(2e18, 1e18, onlyOptimal), MAX_RAY, "and flat past it");

        InterestParams memory onlyAdd = _params(9000, 0, 0, uint32(MAX_BPS));
        assertEq(State._calcInterestRate(9e17, 1e18, onlyAdd), 0, "a maximal add leg: zero at the kink");
        assertEq(State._calcInterestRate(95e16, 1e18, onlyAdd), MAX_RAY / 2, "half of it half way to 100%");
        assertEq(State._calcInterestRate(1e18, 1e18, onlyAdd), MAX_RAY, "the maximum at 100%");
        assertEq(State._calcInterestRate(125e16, 1e18, onlyAdd), MAX_RAY, "clamped at 125%");
    }

    function test_calcInterestRate_pastFullUsageClampsOnlyWhenTheSumIsAtTheMaximum() public pure {
        uint256 cap = 1e18;
        InterestParams memory atMax = _params(9000, 10_000, 20_000, 70_000);
        assertEq(State._calcInterestRate(cap + 1, cap, atMax), MAX_RAY, "the sum at the maximum: one wei past clamps");
        assertEq(State._calcInterestRate(2 * cap, cap, atMax), MAX_RAY, "and so does 200%");

        InterestParams memory underMax = _params(9000, 300, 1500, 18_500);
        assertEq(
            State._calcInterestRate(cap + 1, cap, underMax),
            _ray(300 + 1500 + 18_500) + 1.85e10,
            "the sum under the maximum: one wei past 100% prices above the sum, unclamped"
        );
        assertEq(
            State._calcInterestRate(11e17, cap, underMax),
            _ray(300 + 1500) + _ray(18_500) * 2,
            "110% runs the add leg twice its 100% value, under the maximum"
        );
        assertEq(
            State._calcInterestRate(2 * cap, cap, underMax),
            MAX_RAY,
            "200% runs it eleven times: clamped at the maximum"
        );
    }
}
