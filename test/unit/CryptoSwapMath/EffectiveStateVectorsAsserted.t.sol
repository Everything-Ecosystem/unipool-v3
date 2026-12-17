// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairEffectiveState as EffState } from "../../../src/libraries/UniPoolPairEffectiveState.sol";
import { BigSign } from "../../utils/BigSign.sol";
import { placePinnedLibraries } from "../../utils/PinnedLibraries.sol";

contract EffectiveStateVectorsAssertedTest is Test {
    uint256 internal constant PRICE_TOLERANCE = 1e9;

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

    struct Reconstruction {
        uint256 ann;
        uint256 gamma;
        uint256 d;
        uint256 targetP;
        bool favorCredit;
        bool ok;
        uint256 x0;
        uint256 x1;
    }

    function setUp() public {
        placePinnedLibraries();
    }

    function _fastVectors() internal pure returns (FastVector[17] memory vectors_) {
        vectors_[0] = FastVector({
            ann: 4_000_000,
            gamma: 10_000_000_000_000_000,
            d: 200_903_992_401_470_486_957_793,
            targetP: 1_000_000_000_000_000_000,
            favorCredit: true,
            uWarm: 8_072_482_832_570_022_232_237_530_063_487_887_862_432_686_169,
            ok: true,
            x0: 100_451_996_301_187_239_679_632,
            x1: 100_451_996_100_283_247_356_415,
            p: 1_000_000_000_009_950_248
        });
        vectors_[1] = FastVector({
            ann: 4_000_000,
            gamma: 10_000_000_000_000_000,
            d: 200_903_992_401_470_486_957_793,
            targetP: 1_000_000_000_000_000_000,
            favorCredit: false,
            uWarm: 8_072_482_832_570_022_232_237_530_063_487_887_862_432_686_169,
            ok: true,
            x0: 100_451_996_200_735_243_478_897,
            x1: 100_451_996_200_735_243_512_771,
            p: 999_999_999_999_999_999
        });
        vectors_[2] = FastVector({
            ann: 4_000_000,
            gamma: 10_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 1_000_000_000_000_000_000,
            favorCredit: true,
            uWarm: 200_000_000_000_000_008_769_168_609_015_239_470_926_809_530_368,
            ok: true,
            x0: 500_000_000_500_000_000_000_000,
            x1: 499_999_999_500_000_000_216_707,
            p: 1_000_000_000_009_950_248
        });
        vectors_[3] = FastVector({
            ann: 4_000_000,
            gamma: 10_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 1_000_000_000_000_000_000,
            favorCredit: false,
            uWarm: 200_000_000_000_000_008_769_168_609_015_239_470_926_809_530_368,
            ok: true,
            x0: 500_000_000_000_000_000_000_000,
            x1: 500_000_000_000_000_000_263_682,
            p: 999_999_999_999_999_999
        });
        vectors_[4] = FastVector({
            ann: 400_000_000,
            gamma: 100_000_000_000_000_000,
            d: 2_000_000_000_000_000_000_000_000,
            targetP: 974_000_000_000_000_000,
            favorCredit: true,
            uWarm: 1_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 259_580_156_980_901_461_610_809,
            x1: 1_742_957_363_669_975_050_211_843,
            p: 974_000_000_000_000_000
        });
        vectors_[5] = FastVector({
            ann: 400_000_000,
            gamma: 100_000_000_000_000_000,
            d: 1_699_997_650_912_112_482_641_372,
            targetP: 1_031_048_664_581_365_259,
            favorCredit: false,
            uWarm: 700_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 1_493_182_982_842_466_997_838_138,
            x1: 209_298_367_447_571_633_221_096,
            p: 1_031_048_664_581_365_258
        });
        vectors_[6] = FastVector({
            ann: 400_000_000,
            gamma: 100_000_000_000_000_000,
            d: 2_399_997_201_395_782_372_399_711,
            targetP: 964_960_483_045_521_871,
            favorCredit: false,
            uWarm: 1_400_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 279_305_239_655_220_711_152_313,
            x1: 2_124_741_829_758_337_576_212_265,
            p: 964_960_483_045_521_870
        });
        vectors_[7] = FastVector({
            ann: 400_000_000,
            gamma: 100_000_000_000_000_000,
            d: 2_000_000_000_000_000_000_000_000,
            targetP: 967_000_000_000_000_000,
            favorCredit: true,
            uWarm: 1_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 238_053_921_084_626_749_362_896,
            x1: 1_765_134_408_120_372_068_567_135,
            p: 967_000_000_000_000_000
        });
        vectors_[8] = FastVector({
            ann: 400_000_000,
            gamma: 100_000_000_000_000_000,
            d: 1_699_997_650_912_112_482_641_372,
            targetP: 1_038_048_994_990_744_073,
            favorCredit: false,
            uWarm: 700_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 1_508_506_641_748_766_341_273_368,
            x1: 194_484_442_607_752_681_319_119,
            p: 1_038_048_994_990_744_072
        });
        vectors_[9] = FastVector({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 2_000_000_000_000_000_000_000_000,
            targetP: 1_002_000_000_000_000_000,
            favorCredit: true,
            uWarm: 1_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 1_595_457_853_205_825_788_574_939,
            x1: 404_752_772_535_104_233_469_107,
            p: 1_002_000_000_029_844_846
        });
        vectors_[10] = FastVector({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 2_399_997_776_640_564_742_772_124,
            targetP: 1_020_971_115_499_216_423,
            favorCredit: false,
            uWarm: 1_400_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 2_182_808_156_019_871_393_720_850,
            x1: 219_453_359_383_475_762_405_049,
            p: 1_020_971_115_499_216_423
        });
        vectors_[11] = FastVector({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 2_000_000_000_000_000_000_000_000,
            targetP: 967_000_000_000_000_000,
            favorCredit: true,
            uWarm: 1_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: false,
            x0: 0,
            x1: 0,
            p: 0
        });
        vectors_[12] = FastVector({
            ann: 40_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_699_981_769_914_186_167_835_322,
            targetP: 1_025_324_227_164_952_838,
            favorCredit: false,
            uWarm: 700_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 1_380_493_641_307_115_887_260_439,
            x1: 321_767_518_197_358_867_454_894,
            p: 1_025_324_227_164_952_837
        });
        vectors_[13] = FastVector({
            ann: 400_000_000,
            gamma: 50_000_000_000_000_000,
            d: 1_699_996_403_172_702_398_369_956,
            targetP: 1_028_088_718_686_394_467,
            favorCredit: false,
            uWarm: 700_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 1_387_122_615_693_786_147_323_683,
            x1: 315_073_418_279_522_165_988_596,
            p: 1_028_088_718_221_513_991
        });
        vectors_[14] = FastVector({
            ann: 40_000_000,
            gamma: 100_000_000_000_000_000,
            d: 2_000_000_000_000_000_000_000_000,
            targetP: 956_000_000_000_000_000,
            favorCredit: true,
            uWarm: 1_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 427_019_821_749_854_615_841_330,
            x1: 1_577_386_254_237_576_093_768_003,
            p: 956_000_000_000_000_000
        });
        vectors_[15] = FastVector({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 1_033_530_012_982_815_830,
            favorCredit: true,
            uWarm: 70_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: false,
            x0: 0,
            x1: 0,
            p: 0
        });
        vectors_[16] = FastVector({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 1_033_530_012_982_815_830,
            favorCredit: false,
            uWarm: 70_000_000_000_000_000_000_000_000_000_000_000_000_000_000_000,
            ok: true,
            x0: 926_380_703_499_956_560_745_453,
            x1: 75_000_000_896_326_849_598_629,
            p: 1_033_530_012_058_714_799
        });
    }

    function _reconstructions() internal pure returns (Reconstruction[9] memory vectors_) {
        vectors_[0] = Reconstruction({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 967_557_775_234_754_288,
            favorCredit: true,
            ok: true,
            x0: 75_000_000_000_774_326_239_867,
            x1: 926_380_704_425_536_971_948_901
        });
        vectors_[1] = Reconstruction({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 967_557_775_234_754_288,
            favorCredit: false,
            ok: true,
            x0: 75_000_000_000_000_000_000_000,
            x1: 926_380_704_426_337_261_512_785
        });
        vectors_[2] = Reconstruction({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 993_946_670_333_978_904,
            favorCredit: true,
            ok: true,
            x0: 145_136_089_407_108_522_734_911,
            x1: 855_177_659_242_467_635_089_940
        });
        vectors_[3] = Reconstruction({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 993_946_670_333_978_904,
            favorCredit: false,
            ok: true,
            x0: 145_136_089_400_913_912_815_972,
            x1: 855_177_659_248_699_971_644_817
        });
        vectors_[4] = Reconstruction({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 1_033_530_012_982_815_830,
            favorCredit: true,
            ok: true,
            x0: 926_380_704_426_337_261_512_785,
            x1: 74_999_999_999_999_999_389_142
        });
        vectors_[5] = Reconstruction({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 1_033_530_012_982_815_830,
            favorCredit: false,
            ok: true,
            x0: 926_380_704_425_562_935_272_917,
            x1: 75_000_000_000_749_204_705_644
        });
        vectors_[6] = Reconstruction({
            ann: 400_000_000,
            gamma: 200_000_000_000_000_000,
            d: 2_000_000_123_456_789_012_345,
            targetP: 950_000_000_000_000_000,
            favorCredit: true,
            ok: false,
            x0: 0,
            x1: 0
        });
        vectors_[7] = Reconstruction({
            ann: 40_000_000,
            gamma: 50_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 6_217_937_152_368_011_074,
            favorCredit: true,
            ok: true,
            x0: 1_148_532_525_615_304_648_553_878,
            x1: 53_067_578_777_837_888_486_882
        });
        vectors_[8] = Reconstruction({
            ann: 40_000_000,
            gamma: 50_000_000_000_000_000,
            d: 1_000_000_000_000_000_000_000_000,
            targetP: 6_217_937_152_368_011_074,
            favorCredit: false,
            ok: true,
            x0: 1_148_532_525_615_123_743_055_152,
            x1: 53_067_578_777_866_982_701_681
        });
    }

    function _assertOnTheInvariant(uint256 ann, uint256 gamma, uint256 d, uint256 x0, uint256 x1) internal pure {
        uint256 tolerance = FixedPointMathLib.max(FixedPointMathLib.max(x0, d), x1) / 1e14;
        if (tolerance < 100) tolerance = 100;
        assertGe(BigSign.signF(ann, gamma, x0, x1 + tolerance, d), 0, "the exact coin1 balance is not above the point");
        assertLe(BigSign.signF(ann, gamma, x0, x1 - tolerance, d), 0, "the exact coin1 balance is not under the point");
        assertApproxEqAbs(x1, CryptoSwapMath._getY(ann, gamma, x0, d), 2 * tolerance, "x1 is get_y of x0");
    }

    function _assertOnTheSolvencySide(uint256 p, uint256 targetP, bool favorCredit) internal pure {
        if (favorCredit) assertGe(p, targetP, "credit: the implied price is not under the target");
        else assertLe(p, targetP, "debt: the implied price is not above the target");
        assertApproxEqRel(p, targetP, PRICE_TOLERANCE, "and within a billionth of it");
    }

    function _assertOutsideTheRepresentableWindow(uint256 ann, uint256 gamma, uint256 d, uint256 targetP)
        internal
        pure
    {
        (,, uint256 pLo, uint256 pHi) = EffState._canonicalBracket(ann, gamma, d);
        assertTrue(targetP < pLo || targetP > pHi, "a refused target lies outside the price window of the bracket");
    }

    function _assertAtOrPastTheEdgeOfTheWindow(FastVector memory v) internal pure {
        (,, uint256 pLo, uint256 pHi) = EffState._canonicalBracket(v.ann, v.gamma, v.d);
        if (v.targetP < pLo || v.targetP > pHi) return;
        assertTrue(v.targetP == pLo || v.targetP == pHi, "a target inside the price window is not missed");
        (bool ok, uint256 x0, uint256 x1) = v.favorCredit
            ? EffState._tryReconstructForCredit(v.ann, v.gamma, v.d, v.targetP)
            : EffState._tryReconstructForDebt(v.ann, v.gamma, v.d, v.targetP);
        assertTrue(ok, "the bisection still answers on the window's edge");
        assertLt(
            FixedPointMathLib.min(x0, x1),
            EffState._bracketFloor(v.gamma, v.d),
            "with a balance under the floor the fast path answers above"
        );
    }

    function _assertFastVector(FastVector memory v) internal pure {
        (bool ok, uint256 x0, uint256 x1, uint256 p) =
            EffState.tryFastReconstruct(v.ann, v.gamma, v.d, v.targetP, v.favorCredit, v.uWarm);
        assertEq(ok, v.ok, "ok");
        assertEq(x0, v.x0, "x0");
        assertEq(x1, v.x1, "x1");
        assertEq(p, v.p, "p");
        if (!ok) {
            assertEq(x0 + x1 + p, 0, "a miss returns nothing");
            _assertAtOrPastTheEdgeOfTheWindow(v);
            return;
        }
        _assertOnTheInvariant(v.ann, v.gamma, v.d, x0, x1);
        assertEq(p, CryptoSwapMath._getP(v.ann, v.gamma, x0, x1, v.d), "p is the spot of the returned point");
        _assertOnTheSolvencySide(p, v.targetP, v.favorCredit);
        uint256 floor = EffState._bracketFloor(v.gamma, v.d);
        assertGe(x0, FixedPointMathLib.max(v.d / EffState.BRACKET_LO_DIV, floor), "x0 inside the bracket");
        assertLe(x0, v.d * EffState.BRACKET_HI_MUL);
        assertGe(x1, floor, "x1 above the bracket's floor");
    }

    function _assertReconstruction(Reconstruction memory v) internal pure {
        (bool ok, uint256 x0, uint256 x1) = v.favorCredit
            ? EffState._tryReconstructForCredit(v.ann, v.gamma, v.d, v.targetP)
            : EffState._tryReconstructForDebt(v.ann, v.gamma, v.d, v.targetP);
        assertEq(ok, v.ok, "ok");
        assertEq(x0, v.x0, "x0");
        assertEq(x1, v.x1, "x1");
        if (!ok) {
            assertEq(x0 + x1, 0, "a refusal returns nothing");
            _assertOutsideTheRepresentableWindow(v.ann, v.gamma, v.d, v.targetP);
            return;
        }
        assertEq(x1, CryptoSwapMath._getY(v.ann, v.gamma, x0, v.d), "x1 is get_y of x0");
        _assertOnTheInvariant(v.ann, v.gamma, v.d, x0, x1);
        _assertOnTheSolvencySide(CryptoSwapMath._getP(v.ann, v.gamma, x0, x1, v.d), v.targetP, v.favorCredit);
    }

    function test_tryFastReconstruct_vectorsMatchTheCommittedExpectations() public pure {
        FastVector[17] memory vectors = _fastVectors();
        uint256 anchored;
        for (uint256 i; i < vectors.length; ++i) {
            _assertFastVector(vectors[i]);
            if (vectors[i].ok) ++anchored;
        }
        assertEq(anchored, 15, "every vector anchors but the one past the price window and the one on its edge");
    }

    function test_tryReconstruct_vectorsMatchTheCommittedExpectations() public pure {
        Reconstruction[9] memory vectors = _reconstructions();
        uint256 bracketed;
        for (uint256 i; i < vectors.length; ++i) {
            _assertReconstruction(vectors[i]);
            if (vectors[i].ok) ++bracketed;
        }
        assertEq(bracketed, 8, "every vector but the one past the tradeable window is bracketed");
    }

    function test_tryReconstruct_creditAndDebtStraddleTheTargetOnAdjacentPoints() public pure {
        Reconstruction[9] memory vectors = _reconstructions();
        uint256 pairs;
        for (uint256 i; i + 1 < vectors.length; ++i) {
            Reconstruction memory credit = vectors[i];
            Reconstruction memory debt = vectors[i + 1];
            if (!credit.favorCredit || debt.favorCredit || credit.targetP != debt.targetP || !credit.ok) continue;
            ++pairs;
            assertGe(credit.x0, debt.x0, "the credit point holds no less coin0: its price is no lower");
            assertLe(credit.x1, debt.x1, "and no more coin1");
            assertApproxEqRel(credit.x0, debt.x0, PRICE_TOLERANCE, "the two points are a rounding apart");
        }
        assertEq(pairs, 4, "four targets are reconstructed on both sides");
    }
}
