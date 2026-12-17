// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { MAX_X, MIN_X } from "../../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairPriceEma as PriceEma } from "../../../src/libraries/UniPoolPairPriceEma.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { AdvanceBandHarness } from "./AdvanceBand.t.sol";
import { PriceEmaHarness } from "./PriceEma.t.sol";

contract BandFreezeHarness is AdvanceBandHarness {
    constructor(uint256 ann, uint256 gamma) AdvanceBandHarness(ann, gamma) { }

    function setReserves(uint128 reserve0, uint128 reserve1) external {
        (s.token0.pricingReserve, s.token1.pricingReserve) = (reserve0, reserve1);
    }

    function advanceReturning(uint256 elapsed) external returns (bool classified_, uint8 status_, uint256 spot_) {
        PriceEma.Priceability status;
        (classified_, status, spot_) = PriceEma._advanceBand(s, elapsed);
        status_ = uint8(status);
    }
}

contract BandDecayExamplesTest is Test {
    uint8 internal constant PRICED = 0;
    uint8 internal constant OUT_OF_RATIO = 1;
    uint8 internal constant OUT_OF_BOUNDS = 2;

    uint256 internal constant ANN = 4_000_000;
    uint256 internal constant GAMMA = 1e16;
    uint256 internal constant PRICE_DECAY = 120;
    uint128 internal constant PEG = 1_000_000e18;
    uint128 internal constant SKEWED = 1_100_000e18;

    PriceEmaHarness internal law;
    BandFreezeHarness internal h;
    uint256 internal pegSpot;
    uint256 internal spotAbove;
    uint256 internal spotBelow;

    function setUp() public {
        placePinnedLibraries();
        law = new PriceEmaHarness();
        h = new BandFreezeHarness(ANN, GAMMA);
        h.setCurve(SKEWED, PEG);
        spotAbove = h.spot();
        h.setCurve(PEG, SKEWED);
        spotBelow = h.spot();
        h.setCurve(PEG, PEG);
        pegSpot = h.spot();
        h.seedBand();
        assertGt(spotAbove, pegSpot, "scarce token1 prices above the peg");
        assertLt(spotBelow, pegSpot, "abundant token1 prices below the peg");
    }

    function _band() internal view returns (uint256 priceBuy_, uint256 priceSell_) {
        (priceBuy_, priceSell_) = h.band();
    }

    function _assertBand(uint256 priceBuy, uint256 priceSell, string memory where) internal view {
        (uint256 buy, uint256 sell) = h.band();
        assertEq(buy, priceBuy, string.concat(where, ": priceBuy"));
        assertEq(sell, priceSell, string.concat(where, ": priceSell"));
    }

    function _assertHeld(uint256 elapsed, uint8 status, string memory where) internal {
        (uint256 buy, uint256 sell) = h.band();
        (bool classified, uint8 status_, uint256 spot) = h.advanceReturning(elapsed);
        assertTrue(classified, string.concat(where, ": the curve was not classified"));
        assertEq(status_, status, string.concat(where, ": the status"));
        assertEq(spot, 0, string.concat(where, ": an unpriceable curve reported a spot"));
        _assertBand(buy, sell, where);
    }

    function test_calcDecayedPrice_isTheFlooredLinearStepFromEitherSide() public view {
        assertEq(law.calcDecayedPrice(1000, 1007, 1, 3), 1002, "a third of 7 up, floored");
        assertEq(law.calcDecayedPrice(1007, 1000, 1, 3), 1005, "a third of 7 down, floored");
        assertEq(law.calcDecayedPrice(1000, 1007, 2, 3), 1004, "two thirds of 7 up, floored");
        assertEq(law.calcDecayedPrice(1007, 1000, 2, 3), 1003, "two thirds of 7 down, floored");
        assertEq(law.calcDecayedPrice(1000, 1007, 0, 3), 1000, "no time, no move");
        assertEq(law.calcDecayedPrice(1000, 1007, 3, 3), 1007, "the whole window lands on the spot");
        assertEq(law.calcDecayedPrice(1000, 1007, 4, 3), 1007, "past the window stays on the spot");
        assertEq(law.calcDecayedPrice(1000, 1000, 1, 3), 1000, "an anchor on the spot stays");
        assertEq(law.calcDecayedPrice(1000, 1002, 1, 3), 1000, "a step under one unit floors to none");
        assertEq(law.calcDecayedPrice(1002, 1000, 1, 3), 1002, "a step under one unit floors to none, down");
        assertEq(law.calcDecayedPrice(2e27, 3e27, 40, 120), 2_333_333_333_333_333_333_333_333_333, "a third of 1e27 up");
        assertEq(
            law.calcDecayedPrice(3e27, 2e27, 40, 120), 2_666_666_666_666_666_666_666_666_667, "a third of 1e27 down"
        );
    }

    function test_calcDecayedPrice_twoHalfStepsMoveLessThanOneWholeStep() public view {
        uint256 once = law.calcDecayedPrice(1000, 1007, 2, 3);
        uint256 twice = law.calcDecayedPrice(law.calcDecayedPrice(1000, 1007, 1, 3), 1007, 1, 3);
        assertEq(once, 1004);
        assertEq(twice, 1003, "the second step decays what the first left");

        once = law.calcDecayedPrice(1007, 1000, 2, 3);
        twice = law.calcDecayedPrice(law.calcDecayedPrice(1007, 1000, 1, 3), 1000, 1, 3);
        assertEq(once, 1003);
        assertEq(twice, 1004, "the second step decays what the first left, down");
    }

    function test_calcDecayedPrice_atTheShortestAndTheLongestWindow() public view {
        uint256 longest = FactoryConstants.MAX_PRICE_DECAY;
        assertEq(longest, 3600);

        assertEq(law.calcDecayedPrice(1e18, 2e18, 1, 1), 2e18, "a one second window closes in one second");
        assertEq(law.calcDecayedPrice(2e18, 1e18, 1, 1), 1e18, "a one second window closes in one second, down");
        assertEq(law.calcDecayedPrice(1e18, 2e18, 1, longest), 1e18 + 277_777_777_777_777, "one second of an hour");
        assertEq(law.calcDecayedPrice(2e18, 1e18, 1, longest), 2e18 - 277_777_777_777_777, "one second, down");
        assertEq(
            law.calcDecayedPrice(1e18, 2e18, longest - 1, longest),
            1e18 + 999_722_222_222_222_222,
            "one second short of an hour"
        );
        assertEq(law.calcDecayedPrice(1e18, 2e18, longest, longest), 2e18, "the whole hour");
    }

    function test_advanceBand_decaysTheLaggingAnchorByTheFlooredLinearStep_spotAbove() public {
        h.setCurve(SKEWED, PEG);

        h.advance(40);
        uint256 lagging = pegSpot + (spotAbove - pegSpot) * 40 / PRICE_DECAY;
        _assertBand(spotAbove, lagging, "a third of the window");

        h.advance(40);
        lagging += (spotAbove - lagging) * 40 / PRICE_DECAY;
        _assertBand(spotAbove, lagging, "a second third, from where the first left it");
        assertLt(lagging, pegSpot + (spotAbove - pegSpot) * 80 / PRICE_DECAY, "two steps moved as far as one");

        h.advance(PRICE_DECAY - 1);
        lagging += (spotAbove - lagging) * (PRICE_DECAY - 1) / PRICE_DECAY;
        _assertBand(spotAbove, lagging, "one second short of a window");
        assertLt(lagging, spotAbove, "the band closed before a whole window");

        h.advance(PRICE_DECAY);
        _assertBand(spotAbove, spotAbove, "a whole window");
    }

    function test_advanceBand_decaysTheLaggingAnchorByTheFlooredLinearStep_spotBelow() public {
        h.setCurve(PEG, SKEWED);

        h.advance(40);
        uint256 lagging = pegSpot - (pegSpot - spotBelow) * 40 / PRICE_DECAY;
        _assertBand(lagging, spotBelow, "a third of the window");

        h.advance(40);
        lagging -= (lagging - spotBelow) * 40 / PRICE_DECAY;
        _assertBand(lagging, spotBelow, "a second third, from where the first left it");
        assertGt(lagging, pegSpot - (pegSpot - spotBelow) * 80 / PRICE_DECAY, "two steps moved as far as one");

        h.advance(PRICE_DECAY);
        _assertBand(spotBelow, spotBelow, "a whole window");
    }

    function test_advanceBand_keepsBothAnchorsOnOutOfRatioReserves() public {
        h.setCurve(SKEWED, PEG);
        h.advance(12);
        (uint256 buy, uint256 sell) = _band();
        assertGt(buy, sell, "the band is open");

        h.setReserves(1e17, 1e22);
        _assertHeld(12, OUT_OF_RATIO, "token0 drained, one block");
        _assertHeld(PRICE_DECAY, OUT_OF_RATIO, "token0 drained, a whole window");
        _assertHeld(10 * PRICE_DECAY, OUT_OF_RATIO, "token0 drained, ten windows");
        h.setReserves(1e22, 1e17);
        _assertHeld(PRICE_DECAY, OUT_OF_RATIO, "token1 drained");
        h.setReserves(0, PEG);
        _assertHeld(PRICE_DECAY, OUT_OF_RATIO, "token0 empty");
        h.setReserves(PEG, 0);
        _assertHeld(PRICE_DECAY, OUT_OF_RATIO, "token1 empty");

        h.setCurve(SKEWED, PEG);
        h.advance(40);
        _assertBand(buy, sell + (spotAbove - sell) * 40 / PRICE_DECAY, "restored: the advance decays its own elapsed");
    }

    function test_advanceBand_keepsBothAnchorsOnReservesOutsideTheSolversScale() public {
        h.setCurve(PEG, SKEWED);
        h.advance(12);
        (uint256 buy, uint256 sell) = _band();
        assertGt(buy, sell, "the band is open");

        h.setReserves(100, 100);
        _assertHeld(PRICE_DECAY, OUT_OF_BOUNDS, "dust");
        h.setReserves(uint128(MIN_X - 1), uint128(MIN_X - 1));
        _assertHeld(PRICE_DECAY, OUT_OF_BOUNDS, "one unit under the smallest balance");
        h.setReserves(1e10, 1e10);
        _assertHeld(PRICE_DECAY, OUT_OF_BOUNDS, "an invariant under the smallest");
        h.setReserves(uint128(MAX_X + 1), 1e32);
        _assertHeld(PRICE_DECAY, OUT_OF_BOUNDS, "one unit above the largest balance");
        h.setReserves(2e33, 2e33);
        _assertHeld(PRICE_DECAY, OUT_OF_BOUNDS, "both balances above the largest");

        h.setCurve(PEG, SKEWED);
        h.advance(40);
        _assertBand(buy - (buy - spotBelow) * 40 / PRICE_DECAY, sell, "restored: the advance decays its own elapsed");
    }

    function test_advanceBand_reportsNoClassificationInTheSameBlock() public {
        h.setCurve(SKEWED, PEG);

        (bool classified, uint8 status, uint256 spot) = h.advanceReturning(0);

        assertFalse(classified, "a same-block advance classified the curve");
        assertEq(status, PRICED);
        assertEq(spot, 0);
        _assertBand(pegSpot, pegSpot, "a same-block advance");

        (classified, status, spot) = h.advanceReturning(12);
        assertTrue(classified);
        assertEq(status, PRICED);
        assertEq(spot, spotAbove, "the advance reports the spot it decayed toward");
    }
}
