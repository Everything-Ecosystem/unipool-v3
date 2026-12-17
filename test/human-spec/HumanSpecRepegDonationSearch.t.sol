// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { console2 } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_GAMMA, MIN_A } from "../../src/libraries/CryptoSwapConstants.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import { BackingSurplusOracle } from "../integration/BackingSurplusOracle.t.sol";
import { MockERC20 } from "../integration/UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { atMinTickBuffer, openPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig, logUniform } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

abstract contract HumanSpecRepegDonationSearchFixture is BackingSurplusOracle {
    uint256 internal constant BLOCK = 120;
    uint24 internal constant TIER = 10_000;
    uint256 internal constant WALK_BLOCKS = 600;
    uint256 internal constant WAIT = 1 hours;
    uint16 internal constant GUARD_OFF = type(uint16).max;
    uint256 internal constant NONE = type(uint128).max;

    struct Case {
        uint64 ann;
        uint64 gamma;
        uint16 tolBps;
        uint8 decimals0;
        uint8 decimals1;
        uint256 genesis;
    }

    struct Quote {
        bool available;
        uint256 scale;
        bool gatePassed;
        uint256 donation0;
        uint256 donation1;
    }

    struct Tally {
        uint256 cases;
        uint256 shown;
        uint256 shownUnderAReserveTheDomainRefuses;
        uint256 noneShown;
        uint256 zeroShown;
        uint256 ladderDonations;
    }

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal donor = address(0xD0D0);

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    uint256 internal refusedPushes;

    function setUp() public virtual {
        vm.warp(1_700_000_000);
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? token0 : token1));
    }

    function _p() internal view returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(pair));
    }

    function _pairList() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _p();
    }

    function _token(bool isT0) internal view returns (MockERC20Flex token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _case(uint64 ann, uint64 gamma, uint16 tolBps, uint256 genesis) internal pure returns (Case memory k_) {
        k_ = Case({ ann: ann, gamma: gamma, tolBps: tolBps, decimals0: 18, decimals1: 18, genesis: genesis });
    }

    function _open(Case memory k) internal {
        MockERC20Flex a = new MockERC20Flex("Search A", "SRA", k.decimals0);
        MockERC20Flex b = new MockERC20Flex("Search B", "SRB", k.decimals1);
        while (address(b) < address(a)) {
            b = new MockERC20Flex("Search B", "SRB", k.decimals1);
        }
        (token0, token1) = (a, b);
        uint128 g0 = uint128(k.genesis * 10 ** k.decimals0);
        uint128 g1 = uint128(k.genesis * 10 ** k.decimals1);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = k.ann;
        config.curve.gamma = k.gamma;
        config.curve.swapPriceToleranceBps = k.tolBps;
        config.fees.lpSwapFeePips = FactoryConstants.MIN_LP_SWAP_FEE_PIPS;
        config.fees.protocolSwapFeePips = 0;
        config.fees.burnFeePips = 0;
        config = atMinTickBuffer(factory, TIER, config);
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), g0);
        token1.approve(address(factory), g1);
        (IUniPoolPair created,) =
            factory.createPairWithConfig(address(token0), address(token1), TIER, g0, g1, lp, config);
        openPair(factory, created);
        pair = UniPoolPairFillHarness(address(created));
        for (uint256 i; i < 2; ++i) {
            address who = i == 0 ? trader : donor;
            vm.startPrank(who);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _reserve(bool isT0) internal view returns (uint256 reserve_) {
        (uint256 reserve0, uint256 reserve1) = _p().getReserves();
        reserve_ = isT0 ? reserve0 : reserve1;
    }

    function _scale() internal view returns (uint256 scale_) {
        (,, scale_,,,) = _p().getCurveParams();
    }

    function _valueRatioX100(bool token0Heavy) internal view returns (uint256 ratio_) {
        (uint256 reserve0, uint256 reserve1) = _p().getReserves();
        (,, uint256 scale,, uint64 precision0, uint64 precision1) = _p().getCurveParams();
        uint256 value0 = reserve0 * precision0;
        uint256 value1 = reserve1 * precision1 * scale / WAD;
        ratio_ = token0Heavy ? value0 * 100 / value1 : value1 * 100 / value0;
    }

    function _trySwap(bool token0In, uint256 amountIn) internal returns (bool ok_, bytes4 refusal_) {
        _token(token0In).mint(trader, amountIn);
        vm.prank(trader);
        try _p()
            .swap(
                SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: !token0In, to: trader, callBackData: ""
            })
            ) {
            ok_ = true;
        } catch (bytes memory err) {
            refusal_ = bytes4(err);
        }
    }

    function _swapIn(bool token0In, uint256 amountIn) internal returns (bool ok_) {
        uint256 floor = _reserve(token0In) / 1_000_000 + 1;
        for (uint256 i; i < 64; ++i) {
            bytes4 refusal;
            (ok_, refusal) = _trySwap(token0In, amountIn);
            // the swap commits the block's step, then guards the spot: a push the trade or the step carries past the
            // tolerance reverts, and a smaller one can land
            if (ok_ || refusal != IUniPoolPairCore.UniPoolPairExcessiveSpread.selector || amountIn <= floor) {
                return ok_;
            }
            ++refusedPushes;
            amountIn = amountIn / 2 < floor ? floor : amountIn / 2;
        }
    }

    function _walk(bool token0In, uint256 targetRatioX100, uint256 percent, uint256 maxBlocks)
        internal
        returns (uint256 blocks_)
    {
        for (; blocks_ < maxBlocks; ++blocks_) {
            if (_valueRatioX100(token0In) >= targetRatioX100) break;
            vm.warp(vm.getBlockTimestamp() + BLOCK);
            if (!_swapIn(token0In, _reserve(token0In) * percent / 100)) break;
        }
        console2.log("DONATION-SEARCH|walk|blocks, pushes refused then halved", blocks_, refusedPushes);
        _check("after the walk");
    }

    function _quote() internal view returns (Quote memory q_) {
        (q_.available, q_.scale,, q_.gatePassed,, q_.donation0, q_.donation1) = _p().previewRepeg();
    }

    function _donate(bool isT0, uint256 amount, string memory what)
        internal
        returns (bool committed_, bytes4 refusal_, uint256 scaleAfter_)
    {
        uint256 snap = vm.snapshotState();
        _token(isT0).mint(donor, amount);
        vm.prank(donor);
        try _p().repegDonate(isT0 ? uint128(amount) : 0, isT0 ? 0 : uint128(amount)) returns (bool committed) {
            committed_ = committed;
        } catch (bytes memory err) {
            refusal_ = bytes4(err);
        }
        scaleAfter_ = _scale();
        if (committed_) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _refusedByTheDomain(bytes4 refusal) internal pure returns (bool domain_) {
        domain_ = refusal == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector
            || refusal == IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector;
    }

    function _assertNoAmountCommits(bool isT0, string memory what, Tally memory t) internal {
        for (uint256 k; k < 128; ++k) {
            for (uint256 quarter; quarter < 4; ++quarter) {
                uint256 amount = (uint256(1) << k) + ((uint256(1) << k) * quarter / 4);
                if (amount > NONE) break;
                (bool committed,,) = _donate(isT0, amount, what);
                assertFalse(committed, string.concat(what, ": none shown, yet a donation commits"));
                ++t.ladderDonations;
            }
        }
    }

    function _assertShownKept(bool isT0, uint256 amount, Quote memory q, string memory what, Tally memory t) internal {
        (bool committed, bytes4 refusal, uint256 scaleAfter) = _donate(isT0, amount, what);
        assertEq(refusal, bytes4(0), string.concat(what, ": the donation shown is not refused"));
        assertTrue(committed, string.concat(what, ": the donation shown commits"));
        assertEq(scaleAfter, q.scale, string.concat(what, ": the donation shown commits the previewed scale"));
        if (amount > 1) {
            (bool committedBelow,,) = _donate(isT0, amount - 1, string.concat(what, ", one wei below"));
            assertFalse(committedBelow, string.concat(what, ": one wei below the donation shown does not commit"));
        }
        uint256 reserve = _reserve(isT0);
        if (amount < reserve) {
            (bool committedReserve, bytes4 reserveRefusal,) = _donate(isT0, reserve, string.concat(what, ", reserve"));
            if (!committedReserve && _refusedByTheDomain(reserveRefusal)) ++t.shownUnderAReserveTheDomainRefuses;
        }
        ++t.shown;
    }

    function _assertSideKept(bool isT0, Quote memory q, string memory what, Tally memory t) internal {
        uint256 amount = isT0 ? q.donation0 : q.donation1;
        if (amount == NONE) {
            _assertNoAmountCommits(isT0, what, t);
            ++t.noneShown;
        } else if (amount == 0) {
            assertTrue(q.gatePassed, string.concat(what, ": no donation is shown only with the gate open"));
            (bool committed,, uint256 scaleAfter) = _donate(isT0, 1, string.concat(what, ", one wei"));
            assertTrue(committed, string.concat(what, ": no donation shown, one wei commits"));
            assertEq(scaleAfter, q.scale, string.concat(what, ": one wei commits the previewed scale"));
            ++t.zeroShown;
        } else {
            console2.log(string.concat("DONATION-SEARCH|", what, "|shown (wei), reserve"), amount, _reserve(isT0));
            _assertShownKept(isT0, amount, q, what, t);
        }
    }

    function _assertSearchKept(string memory what, Tally memory t) internal returns (Quote memory q_) {
        q_ = _quote();
        if (!q_.available) {
            assertEq(q_.donation0, NONE, string.concat(what, ": no step, no token0 donation"));
            assertEq(q_.donation1, NONE, string.concat(what, ": no step, no token1 donation"));
            return q_;
        }
        _assertSideKept(true, q_, string.concat(what, ", token0"), t);
        _assertSideKept(false, q_, string.concat(what, ", token1"), t);
        ++t.cases;
    }

    function _log(string memory what, Tally memory t) internal pure {
        console2.log(
            string.concat("DONATION-SEARCH|", what, "|cases, shown, shown under a reserve the domain refuses"),
            t.cases,
            t.shown,
            t.shownUnderAReserveTheDomainRefuses
        );
        console2.log(
            string.concat("DONATION-SEARCH|", what, "|none shown, zero shown, ladder donations refused"),
            t.noneShown,
            t.zeroShown,
            t.ladderDonations
        );
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRepegDonationSearchTest is HumanSpecRepegDonationSearchFixture {
    function _heavyPoolAtTheFloorA(bool token0Heavy) internal returns (Quote memory q_, Tally memory t_) {
        _open(_case(uint64(MIN_A), 1e16, DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, 1_000_000));
        _walk(token0Heavy, 600_000, 1, WALK_BLOCKS);
        vm.warp(vm.getBlockTimestamp() + WAIT);
        q_ = _assertSearchKept(
            token0Heavy ? "A 0.1, token0 6,000 times token1" : "A 0.1, token1 6,000 times token0", t_
        );
    }

    function _assertTheHeavyReserveLeavesTheDomain(bool isT0, uint256 shown) internal {
        uint256 reserve = _reserve(isT0);
        assertLt(shown, reserve / 10, "the heavy token's donation is under a tenth of its reserve");
        (bool committed, bytes4 refusal,) = _donate(isT0, reserve, "the heavy reserve");
        assertFalse(committed, "a donation of the heavy reserve leaves the curve's domain");
        assertEq(refusal, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, "the reserve is unpriceable");
    }

    function test_donationSearch_poolPast5000To1_showsTheHeavyTokensDonation_token1Heavy() public {
        (Quote memory q, Tally memory t) = _heavyPoolAtTheFloorA(false);
        assertTrue(q.available && !q.gatePassed, "a step waits on a donation");
        assertEq(q.donation1, 143_907_148_438_431_837_561_644, "the token1 donation shown");
        assertEq(q.donation0, 24_792_299_974_859_228_988, "the token0 donation shown");
        _assertTheHeavyReserveLeavesTheDomain(false, q.donation1);
        assertEq(t.shown, 2, "both tokens show a donation that commits");
    }

    function test_donationSearch_poolPast5000To1_showsTheHeavyTokensDonation_token0Heavy() public {
        (Quote memory q, Tally memory t) = _heavyPoolAtTheFloorA(true);
        assertTrue(q.available && !q.gatePassed, "a step waits on a donation");
        assertEq(q.donation0, 136_887_632_729_902_708_864_671, "the token0 donation shown");
        assertEq(q.donation1, 23_583_656_951_392_002_472, "the token1 donation shown");
        _assertTheHeavyReserveLeavesTheDomain(true, q.donation0);
        assertEq(t.shown, 2, "both tokens show a donation that commits");
    }

    function _highGammaPool(bool token0Heavy) internal returns (Quote memory q_, Tally memory t_) {
        _open(
            _case(CurvePresets.ceiling().ann, uint64(MAX_GAMMA), DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, 1_000_000)
        );
        _walk(token0Heavy, 1500, 1, WALK_BLOCKS);
        vm.warp(vm.getBlockTimestamp() + WAIT);
        q_ = _assertSearchKept(token0Heavy ? "A 10000, token0 15 times token1" : "A 10000, token1 15 times token0", t_);
    }

    function test_donationSearch_gammaAboveTheSmallRegime_15To1_showsTheHeavyTokensDonation_token1Heavy() public {
        (Quote memory q, Tally memory t) = _highGammaPool(false);
        assertTrue(q.available && !q.gatePassed, "a step waits on a donation");
        assertEq(q.donation1, 20_691_186_709_515_900_407_647, "the token1 donation shown");
        assertEq(q.donation0, 19_237_606_932_644_826_804_333, "the token0 donation shown");
        _assertTheHeavyReserveLeavesTheDomain(false, q.donation1);
        assertEq(t.shown, 2, "both tokens show a donation that commits");
    }

    function test_donationSearch_gammaAboveTheSmallRegime_15To1_showsTheHeavyTokensDonation_token0Heavy() public {
        (Quote memory q, Tally memory t) = _highGammaPool(true);
        assertTrue(q.available && !q.gatePassed, "a step waits on a donation");
        assertEq(q.donation0, 21_718_104_130_910_078_560_535, "the token0 donation shown");
        assertEq(q.donation1, 20_178_305_584_952_780_882_911, "the token1 donation shown");
        _assertTheHeavyReserveLeavesTheDomain(true, q.donation0);
        assertEq(t.shown, 2, "both tokens show a donation that commits");
    }

    function test_donationSearch_poolPastHalfTheFoldBudget_showsBothTokensDonations() public {
        Tally memory t;
        _open(_case(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA, DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, 380e12));
        _walk(false, 200, 2, 10);
        vm.warp(vm.getBlockTimestamp() + WAIT);
        Quote memory q = _assertSearchKept("default curve past half the fold budget", t);
        assertTrue(q.available && !q.gatePassed, "a step waits on a donation");
        assertEq(q.donation0, 2_448_870_193_379_137_749_706_728_570_229, "the token0 donation shown");
        assertEq(q.donation1, 2_769_860_054_931_411_843_975_529_212_523, "the token1 donation shown");
        assertEq(t.shown, 2, "both tokens show a donation that commits");
        assertEq(t.shownUnderAReserveTheDomainRefuses, 2, "a donation of either reserve leaves the fold budget");
        for (uint256 i; i < 2; ++i) {
            (, bytes4 refusal,) = _donate(i == 0, _reserve(i == 0), "a reserve");
            assertEq(
                refusal, IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector, "the fold budget refuses it"
            );
        }
    }

    function _windowAboveTheReserve(bool isT0, uint256 genesis) internal returns (uint256 shown_) {
        Tally memory t;
        _open(_case(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA, GUARD_OFF, genesis));
        _walk(false, 200, 2, 10);
        vm.warp(vm.getBlockTimestamp() + WAIT);
        factory.setRepegParams(0.35e18, DefaultPairConfig.ADJUSTMENT_STEP, DefaultPairConfig.MA_TIME, _pairList());
        Quote memory q = _assertSearchKept("a window between the reserve and twice it", t);
        shown_ = isT0 ? q.donation0 : q.donation1;
        uint256 reserve = _reserve(isT0);
        assertGt(shown_, reserve, "the donation shown is above the reserve");
        assertLt(shown_, 2 * reserve, "the donation shown is below twice the reserve");
        (bool committed, bytes4 refusal,) = _donate(isT0, reserve, "the reserve");
        assertFalse(committed, "the reserve is too little");
        assertEq(refusal, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, "the gate refuses it");
        (committed, refusal,) = _donate(isT0, 2 * reserve, "twice the reserve");
        assertFalse(committed, "twice the reserve is too much");
        assertEq(refusal, IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector, "the fold budget refuses it");
    }

    function test_donationSearch_windowBetweenTheReserveAndTwiceIt_isShown_token0() public {
        assertEq(_windowAboveTheReserve(true, 280e12), 353_440_483_602_729_140_893_738_584_027_954, "token0 shown");
    }

    function test_donationSearch_windowBetweenTheReserveAndTwiceIt_isShown_token1() public {
        assertEq(_windowAboveTheReserve(false, 260e12), 422_790_387_085_917_905_445_877_025_327_323, "token1 shown");
    }

    function _matrixCase(uint256 i) internal pure returns (Case memory k_, bool token0Heavy_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        CurvePreset memory preset = CurvePresets.every()[i % 10];
        k_ = Case({
            ann: preset.ann,
            gamma: preset.gamma,
            tolBps: DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS,
            decimals0: decimals[i % 5][0],
            decimals1: decimals[i % 5][1],
            genesis: 1_000_000
        });
        token0Heavy_ = i >= 10;
    }

    function test_donationSearch_everyCurveBothTokens_aShownDonationCommits_noneShownMeansNoneCommits() public {
        Tally memory t;
        for (uint256 i; i < 20; ++i) {
            uint256 snap = vm.snapshotState();
            (Case memory k, bool token0Heavy) = _matrixCase(i);
            _open(k);
            _walk(token0Heavy, 1_000_000, 1, WALK_BLOCKS);
            vm.warp(vm.getBlockTimestamp() + WAIT);
            _assertSearchKept(
                string.concat(CurvePresets.every()[i % 10].name, token0Heavy ? ", token0 heavy" : ", token1 heavy"), t
            );
            vm.revertToStateAndDelete(snap);
        }
        _log("every curve", t);
        assertEq(t.cases, 20, "a step waits on every curve, both directions");
        assertEq(t.shown, 30, "sides showing a donation that commits");
        assertEq(t.shownUnderAReserveTheDomainRefuses, 14, "sides shown under a reserve the domain refuses");
        assertEq(t.noneShown, 10, "sides showing none, where no donation of the ladder commits");
    }

    function _settingsAfterTheWalk(uint16 tolBps, uint64 allowedExtraProfit) internal {
        if (tolBps != GUARD_OFF) {
            PairCreationConfig memory config = defaultPairCreationConfig();
            config.curve.swapPriceToleranceBps = tolBps;
            config.fees.lpSwapFeePips = FactoryConstants.MIN_LP_SWAP_FEE_PIPS;
            config.fees.protocolSwapFeePips = 0;
            uint256 tickBuffer = factory.minTickBuffer(TIER, config);
            if (tickBuffer > uint256(int256(_p().getTickBuffer()))) {
                factory.setTickBuffer(int16(int256(tickBuffer)), _pairList());
            }
        }
        if (tolBps != DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS) {
            factory.setSwapPriceToleranceBps(tolBps, _pairList());
        }
        factory.setRepegParams(
            allowedExtraProfit, DefaultPairConfig.ADJUSTMENT_STEP, DefaultPairConfig.MA_TIME, _pairList()
        );
    }

    function test_donationSearch_toleranceAndProfitBufferChangedAfterTheWalk_shownCommits_noneShownMeansNoneCommits()
        public
    {
        Tally memory t;
        uint16[4] memory tolerances = [FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, 1000, 10_000, GUARD_OFF];
        uint64[4] memory buffers = [uint64(0), DefaultPairConfig.ALLOWED_EXTRA_PROFIT, 0.25e18, uint64(WAD - 1)];
        _open(_case(uint64(MIN_A), 1e16, DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, 1_000_000));
        _walk(false, 600_000, 1, WALK_BLOCKS);
        vm.warp(vm.getBlockTimestamp() + WAIT);
        for (uint256 i; i < tolerances.length; ++i) {
            for (uint256 j; j < buffers.length; ++j) {
                uint256 snap = vm.snapshotState();
                _settingsAfterTheWalk(tolerances[i], buffers[j]);
                _assertSearchKept(
                    string.concat("tolerance ", vm.toString(tolerances[i]), ", buffer ", vm.toString(buffers[j])), t
                );
                vm.revertToStateAndDelete(snap);
            }
        }
        _log("settings", t);
        assertEq(t.shown, 18, "sides showing a donation that commits");
        assertEq(t.shownUnderAReserveTheDomainRefuses, 8, "sides shown under a reserve the domain refuses");
        assertEq(t.noneShown, 14, "sides showing none, where no donation of the ladder commits");
    }

    function _largestLandingPush(bool token0In) internal returns (uint256 amountIn_) {
        uint256 hi = _reserve(token0In) / 4;
        for (uint256 i; i < 48 && hi - amountIn_ > hi / 1000; ++i) {
            uint256 mid = amountIn_ + (hi - amountIn_) / 2;
            uint256 snap = vm.snapshotState();
            (bool ok,) = _trySwap(token0In, mid);
            vm.revertToStateAndDelete(snap);
            if (ok) amountIn_ = mid;
            else hi = mid;
        }
    }

    function _nearEdgeWindow(bool spotDown, uint16 tolBps, Tally memory t) internal returns (uint256 shown_) {
        string memory what = string.concat(
            spotDown ? "spot down" : "spot up",
            ", a push past the frozen anchor, tolerance cut to ",
            vm.toString(tolBps)
        );
        _open(
            _case(DefaultPairConfig.ANN, DefaultPairConfig.GAMMA, DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, 1_000_000)
        );
        _walk(!spotDown, 200, 2, 10);
        vm.warp(vm.getBlockTimestamp() + WAIT);
        uint256 scale = _scale();
        (bool pushed, bytes4 refusal) = _trySwap(!spotDown, _largestLandingPush(!spotDown));
        assertTrue(pushed && refusal == bytes4(0), string.concat(what, ": the push to the guard's edge lands"));
        assertEq(_scale(), scale, string.concat(what, ": the push takes no step, its gate waits on a donation"));
        _settingsAfterTheWalk(tolBps, DefaultPairConfig.ALLOWED_EXTRA_PROFIT);
        Quote memory q = _assertSearchKept(what, t);
        assertTrue(q.available && !q.gatePassed, string.concat(what, ": a step waits on a donation"));
        shown_ = spotDown ? q.donation0 : q.donation1;
        assertLt(shown_, NONE, string.concat(what, ": the token that brings the spot back shows a donation"));
        (bool committed, bytes4 below,) = _donate(spotDown, shown_ - 1, string.concat(what, ", one wei below"));
        assertFalse(committed, string.concat(what, ": one wei below does not commit"));
        assertEq(
            below,
            IUniPoolPairCore.UniPoolPairExcessiveSpread.selector,
            string.concat(what, ": one wei below stops short of the guard's near edge")
        );
        console2.log(string.concat("DONATION-SEARCH|", what, "|shown (wei), reserve"), shown_, _reserve(spotDown));
    }

    function test_donationSearch_aPushPastTheFrozenAnchorThenATighterTolerance_showsTheNearEdgeMinimum() public {
        Tally memory t;
        uint16[2] memory tolerances = [FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, 150];
        uint256[4] memory shown = [
            uint256(70_452_373_392_900_231_283_195),
            70_448_415_777_788_564_112_407,
            66_081_881_485_572_362_972_434,
            66_073_515_722_748_613_907_501
        ];
        for (uint256 i; i < 4; ++i) {
            uint256 snap = vm.snapshotState();
            assertEq(_nearEdgeWindow(i % 2 == 0, tolerances[i / 2], t), shown[i], "the near edge's minimum shown");
            vm.revertToStateAndDelete(snap);
        }
        _log("near edge", t);
        assertEq(t.shown, 4, "the token that brings the spot back shows a donation that commits");
        assertEq(t.noneShown, 4, "the token that pushes the spot further shows none, and no donation of it commits");
    }

    function testFuzz_donationSearch_aShownDonationCommits_oneWeiLessDoesNot_noneShownMeansNoneCommits(uint256 seed)
        public
    {
        Tally memory t;
        seed = uint256(keccak256(abi.encode(seed)));
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint16[4] memory tolerances = [FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, 1000, 10_000, GUARD_OFF];
        CurvePreset memory preset = CurvePresets.every()[seed % 10];
        uint256 pick = (seed >> 8) % 5;
        Case memory k = Case({
            ann: preset.ann,
            gamma: preset.gamma,
            tolBps: tolerances[(seed >> 16) % 4],
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1],
            genesis: (seed >> 32) % 4 == 0 ? 380e12 : 1_000_000
        });
        bool token0Heavy = (seed >> 40) % 2 == 1;
        _open(k);
        _walk(token0Heavy, logUniform(seed >> 48, 150, 1_000_000), 1 + (seed >> 112) % 3, WALK_BLOCKS);
        vm.warp(vm.getBlockTimestamp() + bound(seed >> 120, 10 minutes, 1 days));
        if ((seed >> 160) % 3 == 0) {
            factory.setRepegParams(
                uint64(bound(seed >> 168, 0, 0.5e18)),
                DefaultPairConfig.ADJUSTMENT_STEP,
                DefaultPairConfig.MA_TIME,
                _pairList()
            );
        }
        _assertSearchKept(preset.name, t);
        _log("fuzz", t);
    }
}
