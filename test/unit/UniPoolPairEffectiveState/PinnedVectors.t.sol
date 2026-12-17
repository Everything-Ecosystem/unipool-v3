// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";
import { CanonicalBisectionGridHarness } from "./CanonicalBisectionGrid.t.sol";

contract EffectiveStatePinnedVectorsTest is Test {
    struct FastVector {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 targetP;
        bool favorCredit;
        uint256 uWarm;
        bool ok;
        uint256 x0;
        uint256 x1;
        uint256 p;
    }

    struct CanonicalVector {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 targetP;
        bool favorCredit;
        bool ok;
        uint256 x0;
        uint256 x1;
    }

    uint256 internal constant U_7E47 = 700_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000;
    uint256 internal constant U_1E48 = 1_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000;
    uint256 internal constant U_14E47 = 1_400_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000;

    CanonicalBisectionGridHarness internal h;

    function setUp() public {
        placePinnedLibraries();
        h = new CanonicalBisectionGridHarness();
    }

    function _assertFast(FastVector memory v) internal view {
        (bool ok, uint256 x0, uint256 x1, uint256 p) =
            h.tryFastReconstruct(v.ann, v.gamma, v.d, v.targetP, v.favorCredit, v.uWarm);
        assertEq(ok, v.ok, "the fast tier's verdict");
        assertEq(x0, v.x0, "the fast tier's x0");
        assertEq(x1, v.x1, "the fast tier's x1");
        assertEq(p, v.p, "the fast tier's anchored price");
        if (ok) _assertFastHitContract(v);
        else _assertMissLeftToTheWindow(v);
    }

    function _assertFastHitContract(FastVector memory v) internal view {
        (uint256 lo, uint256 hi,,) = h.window(v.ann, v.gamma, v.d);
        assertGe(v.x0, lo, "a fast hit lies inside the canonical bracket");
        assertLe(v.x0, hi, "a fast hit lies inside the canonical bracket");
        assertEq(v.p, h.getP(v.ann, v.gamma, v.x0, v.x1, v.d), "the anchored price is the canonical get_p of the point");
        if (v.favorCredit) assertGe(v.p, v.targetP, "credit: at or above the target");
        else assertLe(v.p, v.targetP, "debt: at or below the target");
    }

    function _assertMissLeftToTheWindow(FastVector memory v) internal view {
        (,, uint256 pLo, uint256 pHi) = h.window(v.ann, v.gamma, v.d);
        (bool okCanonical,,) = h.reconstruct(v.ann, v.gamma, v.d, v.targetP, v.favorCredit);
        assertEq(okCanonical, v.targetP >= pLo && v.targetP <= pHi, "a fast miss leaves the verdict to the window");
    }

    function _assertCanonical(CanonicalVector memory v) internal view {
        (bool ok, uint256 x0, uint256 x1) = h.reconstruct(v.ann, v.gamma, v.d, v.targetP, v.favorCredit);
        assertEq(ok, v.ok, "the canonical tier's verdict");
        assertEq(x0, v.x0, "the canonical tier's x0");
        assertEq(x1, v.x1, "the canonical tier's x1");
        if (!ok) return;
        assertEq(x1, h.getY(v.ann, v.gamma, x0, v.d), "x1 is the exact curve partner of x0");
        uint256 p = h.priceAt(v.ann, v.gamma, v.d, x0);
        if (v.favorCredit) assertGe(p, v.targetP, "credit: at or above the target");
        else assertLe(p, v.targetP, "debt: at or below the target");
    }

    function test_tryFastReconstruct_pegVectorsLandOnTheirPinnedPoints() public view {
        uint256 dSmall = 200_903_992_401_470_486_957_793;
        uint256 uSmall = 8_072_482_832_570_022_232_237_530_063_487_887_862_432_686_169;
        uint256 uLarge = 200_000_000_000_000_008_769_168_609_015_239_470_926_809_530_368;
        _assertFast(
            FastVector({
                ann: 4_000_000,
                gamma: 1e16,
                d: dSmall,
                targetP: 1e18,
                favorCredit: true,
                uWarm: uSmall,
                ok: true,
                x0: 100_451_996_301_187_239_679_632,
                x1: 100_451_996_100_283_247_356_415,
                p: 1_000_000_000_009_950_248
            })
        );
        _assertFast(
            FastVector({
                ann: 4_000_000,
                gamma: 1e16,
                d: dSmall,
                targetP: 1e18,
                favorCredit: false,
                uWarm: uSmall,
                ok: true,
                x0: 100_451_996_200_735_243_478_897,
                x1: 100_451_996_200_735_243_512_771,
                p: 999_999_999_999_999_999
            })
        );
        _assertFast(
            FastVector({
                ann: 4_000_000,
                gamma: 1e16,
                d: 1e24,
                targetP: 1e18,
                favorCredit: true,
                uWarm: uLarge,
                ok: true,
                x0: 500_000_000_500_000_000_000_000,
                x1: 499_999_999_500_000_000_216_707,
                p: 1_000_000_000_009_950_248
            })
        );
        _assertFast(
            FastVector({
                ann: 4_000_000,
                gamma: 1e16,
                d: 1e24,
                targetP: 1e18,
                favorCredit: false,
                uWarm: uLarge,
                ok: true,
                x0: 500_000_000_000_000_000_000_000,
                x1: 500_000_000_000_000_000_263_682,
                p: 999_999_999_999_999_999
            })
        );
    }

    function test_tryFastReconstruct_offPegVectorsLandOnTheirPinnedPoints() public view {
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 1e17,
                d: 2e24,
                targetP: 974e15,
                favorCredit: true,
                uWarm: U_1E48,
                ok: true,
                x0: 259_580_156_980_901_461_610_809,
                x1: 1_742_957_363_669_975_050_211_843,
                p: 974_000_000_000_000_000
            })
        );
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 1e17,
                d: 1_699_997_650_912_112_482_641_372,
                targetP: 1_031_048_664_581_365_259,
                favorCredit: false,
                uWarm: U_7E47,
                ok: true,
                x0: 1_493_182_982_842_466_997_838_138,
                x1: 209_298_367_447_571_633_221_096,
                p: 1_031_048_664_581_365_258
            })
        );
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 1e17,
                d: 2_399_997_201_395_782_372_399_711,
                targetP: 964_960_483_045_521_871,
                favorCredit: false,
                uWarm: U_14E47,
                ok: true,
                x0: 279_305_239_655_220_711_152_313,
                x1: 2_124_741_829_758_337_576_212_265,
                p: 964_960_483_045_521_870
            })
        );
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 1e17,
                d: 2e24,
                targetP: 967e15,
                favorCredit: true,
                uWarm: U_1E48,
                ok: true,
                x0: 238_053_921_084_626_749_362_896,
                x1: 1_765_134_408_120_372_068_567_135,
                p: 967_000_000_000_000_000
            })
        );
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 1e17,
                d: 1_699_997_650_912_112_482_641_372,
                targetP: 1_038_048_994_990_744_073,
                favorCredit: false,
                uWarm: U_7E47,
                ok: true,
                x0: 1_508_506_641_748_766_341_273_368,
                x1: 194_484_442_607_752_681_319_119,
                p: 1_038_048_994_990_744_072
            })
        );
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 2e24,
                targetP: 1002e15,
                favorCredit: true,
                uWarm: U_1E48,
                ok: true,
                x0: 1_595_457_853_205_825_788_574_939,
                x1: 404_752_772_535_104_233_469_107,
                p: 1_002_000_000_029_844_846
            })
        );
    }

    function test_tryFastReconstruct_flatAndSteepVectorsLandOnTheirPinnedPointsOrMiss() public view {
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 2_399_997_776_640_564_742_772_124,
                targetP: 1_020_971_115_499_216_423,
                favorCredit: false,
                uWarm: U_14E47,
                ok: true,
                x0: 2_182_808_156_019_871_393_720_850,
                x1: 219_453_359_383_475_762_405_049,
                p: 1_020_971_115_499_216_423
            })
        );
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 2e24,
                targetP: 967e15,
                favorCredit: true,
                uWarm: U_1E48,
                ok: false,
                x0: 0,
                x1: 0,
                p: 0
            })
        );
        (,, uint256 pLo,) = h.window(400_000_000, 2e17, 2e24);
        assertLt(967e15, pLo, "the missed target lies below the canonical window");
        _assertFast(
            FastVector({
                ann: 40_000_000,
                gamma: 2e17,
                d: 1_699_981_769_914_186_167_835_322,
                targetP: 1_025_324_227_164_952_838,
                favorCredit: false,
                uWarm: U_7E47,
                ok: true,
                x0: 1_380_493_641_307_115_887_260_439,
                x1: 321_767_518_197_358_867_454_894,
                p: 1_025_324_227_164_952_837
            })
        );
        _assertFast(
            FastVector({
                ann: 400_000_000,
                gamma: 5e16,
                d: 1_699_996_403_172_702_398_369_956,
                targetP: 1_028_088_718_686_394_467,
                favorCredit: false,
                uWarm: U_7E47,
                ok: true,
                x0: 1_387_122_615_693_786_147_323_683,
                x1: 315_073_418_279_522_165_988_596,
                p: 1_028_088_718_221_513_991
            })
        );
        _assertFast(
            FastVector({
                ann: 40_000_000,
                gamma: 1e17,
                d: 2e24,
                targetP: 956e15,
                favorCredit: true,
                uWarm: U_1E48,
                ok: true,
                x0: 427_019_821_749_854_615_841_330,
                x1: 1_577_386_254_237_576_093_768_003,
                p: 956_000_000_000_000_000
            })
        );
    }

    function test_tryReconstruct_vectorsLandOnTheirPinnedPoints() public view {
        uint256 pLo = 967_557_775_234_754_288;
        uint256 pMid = 993_946_670_333_978_904;
        uint256 pHi = 1_033_530_012_982_815_830;
        uint256 pSteep = 6_217_937_152_368_011_074;
        _assertCanonical(
            CanonicalVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 1e24,
                targetP: pLo,
                favorCredit: true,
                ok: true,
                x0: 75_000_000_000_774_326_239_867,
                x1: 926_380_704_425_536_971_948_901
            })
        );
        _assertCanonical(
            CanonicalVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 1e24,
                targetP: pLo,
                favorCredit: false,
                ok: true,
                x0: 75_000_000_000_000_000_000_000,
                x1: 926_380_704_426_337_261_512_785
            })
        );
        _assertCanonical(
            CanonicalVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 1e24,
                targetP: pMid,
                favorCredit: true,
                ok: true,
                x0: 145_136_089_407_108_522_734_911,
                x1: 855_177_659_242_467_635_089_940
            })
        );
        _assertCanonical(
            CanonicalVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 1e24,
                targetP: pMid,
                favorCredit: false,
                ok: true,
                x0: 145_136_089_400_913_912_815_972,
                x1: 855_177_659_248_699_971_644_817
            })
        );
        _assertCanonical(
            CanonicalVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 1e24,
                targetP: pHi,
                favorCredit: true,
                ok: true,
                x0: 926_380_704_426_337_261_512_785,
                x1: 74_999_999_999_999_999_389_142
            })
        );
        _assertCanonical(
            CanonicalVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 1e24,
                targetP: pHi,
                favorCredit: false,
                ok: true,
                x0: 926_380_704_425_562_935_272_917,
                x1: 75_000_000_000_749_204_705_644
            })
        );
        _assertCanonical(
            CanonicalVector({
                ann: 400_000_000,
                gamma: 2e17,
                d: 2_000_000_123_456_789_012_345,
                targetP: 950e15,
                favorCredit: true,
                ok: false,
                x0: 0,
                x1: 0
            })
        );
        _assertCanonical(
            CanonicalVector({
                ann: 40_000_000,
                gamma: 5e16,
                d: 1e24,
                targetP: pSteep,
                favorCredit: true,
                ok: true,
                x0: 1_148_532_525_615_304_648_553_878,
                x1: 53_067_578_777_837_888_486_882
            })
        );
        _assertCanonical(
            CanonicalVector({
                ann: 40_000_000,
                gamma: 5e16,
                d: 1e24,
                targetP: pSteep,
                favorCredit: false,
                ok: true,
                x0: 1_148_532_525_615_123_743_055_152,
                x1: 53_067_578_777_866_982_701_681
            })
        );
    }

    function test_tryReconstruct_windowEdgeVectorsAreTheBracketEnds() public view {
        (uint256 lo, uint256 hi, uint256 pLo, uint256 pHi) = h.window(400_000_000, 2e17, 1e24);
        assertEq(pLo, 967_557_775_234_754_288, "the window's lower price is the vector's");
        assertEq(pHi, 1_033_530_012_982_815_830, "the window's upper price is the vector's");
        (, uint256 debtAtLo,) = h.reconstruct(400_000_000, 2e17, 1e24, pLo, false);
        (, uint256 creditAtHi,) = h.reconstruct(400_000_000, 2e17, 1e24, pHi, true);
        assertEq(debtAtLo, lo, "debt at the lower edge is the bracket floor");
        assertEq(creditAtHi, hi, "credit at the upper edge is the bracket ceiling");
    }
}
