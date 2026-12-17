// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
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
import { atMinTickBuffer, openPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

abstract contract HumanSpecRepegGuardFixture is BackingSurplusOracle {
    uint256 internal constant BLOCK = 12;
    uint24 internal constant TIER = 10_000;
    uint128 internal constant RESERVE0 = 2_000_000e18;
    uint128 internal constant RESERVE1 = 1_000_000e18;
    uint256 internal constant LEG_BLOCKS = 300;
    uint256 internal constant CATCH_UP_BLOCKS = 40;
    uint256 internal constant TREND_BLOCKS = 101;

    struct Case {
        uint256 curve;
        uint16 tolBps;
        uint64 adjustmentStep;
        uint64 priceDecay;
        bool down;
        uint256 depth;
    }

    struct Quote {
        bool available;
        uint256 scale;
        uint256 virtualPrice;
        bool gatePassed;
        uint256 valueLost;
        uint256 donation0;
        uint256 donation1;
    }

    struct Tally {
        uint256 cases;
        uint256 trades;
        uint256 steps;
        uint256 largestStepBps;
        uint256 stepsPastTheToleranceUncapped;
        uint256 refusedTrades;
        uint256 refusedPushes;
        uint256 otherWaySteps;
        uint256 zeroSides;
        uint256 refusedSidesWithTheGateOpen;
        uint256 finiteSides;
        uint256 forced;
    }

    struct Trend {
        uint256 steps;
        uint256 trades;
        uint256 refusedTrades;
        uint256 blockedBlocks;
        uint256 longestStall;
        uint256 spotMoveBps;
        uint256 oracleMoveBps;
        uint256 scaleMoveBps;
        uint256 gapBps;
    }

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal donor = address(0xD0D0);

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;
    uint16 internal tolerance;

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
        token_ = isT0 ? token0 : token1;
    }

    function _p() internal view returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(pair));
    }

    function _pairList() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _p();
    }

    function _name(Case memory k) internal pure returns (string memory name_) {
        name_ = string.concat(
            CurvePresets.every()[k.curve].name,
            ", tolerance ",
            vm.toString(k.tolBps),
            " bp, ",
            k.down ? "spot down" : "spot up"
        );
    }

    function _open(Case memory k) internal {
        MockERC20 a = new MockERC20("Repeg A", "RPA");
        MockERC20 b = new MockERC20("Repeg B", "RPB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        CurvePreset memory preset = CurvePresets.every()[k.curve];
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.curve.ann = preset.ann;
        config.curve.gamma = preset.gamma;
        config.curve.swapPriceToleranceBps = k.tolBps;
        config.curve.adjustmentStep = k.adjustmentStep;
        config.curve.priceDecay = k.priceDecay;
        config = atMinTickBuffer(factory, TIER, config);
        token0.mint(owner, RESERVE0);
        token1.mint(owner, RESERVE1);
        token0.approve(address(factory), RESERVE0);
        token1.approve(address(factory), RESERVE1);
        (IUniPoolPair created,) =
            factory.createPairWithConfig(address(token0), address(token1), TIER, RESERVE0, RESERVE1, lp, config);
        openPair(factory, created);
        pair = UniPoolPairFillHarness(address(created));
        tolerance = k.tolBps;
        for (uint256 i; i < 2; ++i) {
            address who = i == 0 ? trader : donor;
            token0.mint(who, 1e30);
            token1.mint(who, 1e30);
            vm.startPrank(who);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _scale() internal view returns (uint256 scale_) {
        (,, scale_,,,) = _p().getCurveParams();
    }

    function _ratio() internal view returns (uint256 ratio_) {
        ratio_ = pair.spotWad() * WAD / _scale();
    }

    function _oracleGap() internal view returns (uint256 gap_) {
        (uint256 oracle,,) = pair.repegOracle();
        gap_ = _dist(oracle, _scale()) * WAD / _scale();
    }

    function _oracleGapBps() internal view returns (uint256 gapBps_) {
        gapBps_ = _oracleGap() * BPS / WAD;
    }

    function _reserveIn(bool isToken0Out) internal view returns (uint256 reserve_) {
        (uint256 reserve0, uint256 reserve1) = _p().getReserves();
        reserve_ = isToken0Out ? reserve1 : reserve0;
    }

    function _tiny(bool isToken0Out) internal view returns (uint256 amountIn_) {
        amountIn_ = _reserveIn(isToken0Out) / 1_000_000 + 1;
    }

    function _dist(uint256 a, uint256 b) internal pure returns (uint256 d_) {
        d_ = a > b ? a - b : b - a;
    }

    function _withinHalfTheTolerance(uint256 from, uint256 to) internal view returns (bool within_) {
        within_ = _dist(from, to) * 2 * BPS <= uint256(tolerance) * from + 2 * BPS * (from / WAD + 1);
    }

    function _quoted(bool isToken0Out, uint256 amountIn) internal view returns (bool ok_) {
        try _p().quoteAmountOut(isToken0Out, uint128(amountIn)) returns (uint128, uint256, uint256, uint256) {
            ok_ = true;
        } catch { }
    }

    function _largestQuoted(bool isToken0Out) internal view returns (uint256 amountIn_) {
        amountIn_ = _reserveIn(isToken0Out) / 4;
        for (uint256 i; i < 20 && amountIn_ != 0; ++i) {
            if (_quoted(isToken0Out, amountIn_)) return amountIn_;
            amountIn_ /= 2;
        }
        amountIn_ = 0;
    }

    function _steps(Vm.Log[] memory logs, string memory what, Tally memory t) internal returns (uint256 n_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.RepegCommitted.selector) continue;
            (uint256 scaleOld, uint256 scaleNew) = abi.decode(logs[i].data, (uint256, uint256));
            assertTrue(_withinHalfTheTolerance(scaleOld, scaleNew), string.concat(what, ": a step moves at most half"));
            uint256 stepBps = _dist(scaleOld, scaleNew) * BPS / scaleOld;
            if (stepBps > t.largestStepBps) t.largestStepBps = stepBps;
            ++t.steps;
            ++n_;
        }
    }

    function _trade(bool isToken0Out, uint256 amountIn, string memory what, Tally memory t)
        internal
        returns (bool ok_, bytes4 refusal_, uint256 steps_)
    {
        vm.recordLogs();
        vm.prank(trader);
        try _p()
            .swap(
                SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: ""
            })
            ) {
            ok_ = true;
        } catch (bytes memory err) {
            refusal_ = bytes4(err);
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (ok_) steps_ = _steps(logs, what, t);
        ++t.trades;
    }

    function _refusedBySpread(bytes4 refusal, string memory what) internal pure {
        assertEq(
            refusal,
            IUniPoolPairCore.UniPoolPairExcessiveSpread.selector,
            string.concat(what, ": only the spread guard refuses a quoted trade")
        );
    }

    function _tradeOrSmaller(bool isToken0Out, uint256 amountIn, string memory what, Tally memory t)
        internal
        returns (bool landed_, uint256 steps_)
    {
        uint256 floor = _tiny(isToken0Out);
        for (uint256 i; i < 64; ++i) {
            bool ok;
            bytes4 refusal;
            (ok, refusal, steps_) = _trade(isToken0Out, amountIn, what, t);
            if (ok) return (true, steps_);
            _refusedBySpread(refusal, what);
            ++t.refusedTrades;
            if (amountIn <= floor) return (false, 0);
            amountIn = amountIn / 2 < floor ? floor : amountIn / 2;
        }
    }

    function _theOtherWayTakesTheStep(bool isToken0Out, string memory what, Tally memory t) internal {
        Quote memory q = _quote();
        (bool ok, bytes4 refusal, uint256 steps) = _trade(isToken0Out, _tiny(isToken0Out), what, t);
        assertEq(refusal, bytes4(0), string.concat(what, ": a small trade the other way is not refused"));
        assertTrue(ok, string.concat(what, ": a small trade the other way lands"));
        if (q.gatePassed) {
            assertEq(steps, 1, string.concat(what, ": a small trade the other way takes the paid step"));
            assertEq(_scale(), q.scale, string.concat(what, ": the other way commits the previewed scale"));
        }
        if (steps != 0) ++t.otherWaySteps;
        ++t.refusedPushes;
        _check(what);
    }

    function _leg(bool isToken0Out, uint256 target, string memory what, Tally memory t) internal {
        for (uint256 i; i < LEG_BLOCKS; ++i) {
            uint256 ratio = _ratio();
            if (isToken0Out ? ratio <= target : ratio >= target) return;
            vm.warp(vm.getBlockTimestamp() + BLOCK);
            uint256 amountIn = _largestQuoted(isToken0Out);
            if (amountIn == 0) return;
            (bool landed,) = _tradeOrSmaller(isToken0Out, amountIn, what, t);
            if (!landed) _theOtherWayTakesTheStep(!isToken0Out, what, t);
        }
    }

    function _trip(Case memory k, Tally memory t) internal {
        string memory what = _name(k);
        _leg(k.down, k.down ? WAD - k.depth : WAD + k.depth, string.concat(what, ", out"), t);
        _leg(!k.down, k.down ? 0.995e18 : 1.005e18, string.concat(what, ", back"), t);
        vm.warp(vm.getBlockTimestamp() + BLOCK);
        _check(string.concat(what, ", after the trip"));
    }

    function _quote() internal view returns (Quote memory q_) {
        (q_.available, q_.scale, q_.virtualPrice, q_.gatePassed, q_.valueLost, q_.donation0, q_.donation1) =
            _p().previewRepeg();
    }

    function _uncappedStepPastTheTolerance() internal returns (bool past_) {
        uint256 snap = vm.snapshotState();
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairList());
        (bool available, uint256 candidate,,,,,) = _p().previewRepeg();
        uint256 scale = _scale();
        vm.revertToStateAndDelete(snap);
        past_ = available && _dist(scale, candidate) * BPS > uint256(tolerance) * scale;
    }

    function _forcedEvent(Vm.Log[] memory logs)
        internal
        view
        returns (bool found_, uint256 scale_, uint256 virtualPrice_, uint256 valueLost_)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.RepegForced.selector) continue;
            (, scale_,,, virtualPrice_,, valueLost_) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
            found_ = true;
        }
    }

    function _assertForcedKept(Quote memory q, string memory what, Tally memory t) internal {
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        bool committed = factory.forceRepeg(_pairList())[0];
        (bool found, uint256 scale, uint256 virtualPrice, uint256 valueLost) = _forcedEvent(vm.getRecordedLogs());
        uint256 scaleAfter = _scale();
        if (committed) _check(what);
        vm.revertToStateAndDelete(snap);
        assertTrue(committed && found, string.concat(what, ": a step the preview shows commits when forced"));
        assertEq(scaleAfter, q.scale, string.concat(what, ": forced, at the previewed scale"));
        assertEq(scale, q.scale, string.concat(what, ": the event names the previewed scale"));
        assertEq(virtualPrice, q.virtualPrice, string.concat(what, ": forced, at the previewed virtual price"));
        assertEq(valueLost, q.valueLost, string.concat(what, ": forced, at the previewed cost"));
        ++t.forced;
    }

    function _donate(bool donateToken0, uint256 amount, string memory what)
        internal
        returns (bool committed_, bytes4 refusal_, uint256 scaleAfter_)
    {
        uint256 snap = vm.snapshotState();
        vm.prank(donor);
        try _p().repegDonate(donateToken0 ? uint128(amount) : 0, donateToken0 ? 0 : uint128(amount)) returns (
            bool committed
        ) {
            committed_ = committed;
        } catch (bytes memory err) {
            refusal_ = bytes4(err);
        }
        scaleAfter_ = _scale();
        if (committed_) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _assertDonationKept(Quote memory q, bool donateToken0, string memory what, Tally memory t) internal {
        uint256 amount = donateToken0 ? q.donation0 : q.donation1;
        if (amount >= type(uint128).max) {
            if (q.gatePassed) ++t.refusedSidesWithTheGateOpen;
            return;
        }
        if (amount == 0) {
            assertTrue(q.gatePassed, string.concat(what, ": no donation is shown only with the gate open"));
            (bool committedByOneWei, bytes4 refusal, uint256 scaleAfterOneWei) =
                _donate(donateToken0, 1, string.concat(what, ", one wei"));
            assertEq(refusal, bytes4(0), string.concat(what, ": no donation shown, one wei is not refused"));
            assertTrue(committedByOneWei, string.concat(what, ": no donation shown, one wei commits"));
            assertEq(scaleAfterOneWei, q.scale, string.concat(what, ": one wei commits the previewed scale"));
            ++t.zeroSides;
            return;
        }
        console2.log(string.concat("REPEG-GUARD|", what, "|donation shown (wei)"), amount);
        (bool committed,, uint256 scaleAfter) = _donate(donateToken0, amount, what);
        assertTrue(committed, string.concat(what, ": the donation shown commits"));
        assertEq(scaleAfter, q.scale, string.concat(what, ": the donation shown commits the previewed scale"));
        (bool committedBelow,,) = _donate(donateToken0, amount - 1, string.concat(what, ", one wei below"));
        assertFalse(committedBelow, string.concat(what, ": one wei below the donation shown does not commit"));
        ++t.finiteSides;
    }

    function _assertNextTradeKept(Quote memory q, bool isToken0Out, string memory what, Tally memory t)
        internal
        returns (bool landed_)
    {
        uint256 amountIn = _tiny(isToken0Out);
        if (!_quoted(isToken0Out, amountIn)) return false;
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 refusal, uint256 steps) = _trade(isToken0Out, amountIn, what, t);
        uint256 scaleAfter = _scale();
        if (ok) _check(what);
        vm.revertToStateAndDelete(snap);
        bool sideShowsNoDonation = isToken0Out ? q.donation1 == 0 : q.donation0 == 0;
        if (!ok) {
            _refusedBySpread(refusal, what);
            assertFalse(
                q.gatePassed && sideShowsNoDonation,
                string.concat(what, ": a trade on a side the preview shows paid is not refused")
            );
            return false;
        }
        landed_ = true;
        if (q.gatePassed) {
            assertEq(steps, 1, string.concat(what, ": a trade that lands takes the paid step"));
            assertEq(scaleAfter, q.scale, string.concat(what, ": the trade commits the previewed scale"));
        }
    }

    function _assertPreviewKept(string memory what, Tally memory t) internal {
        Quote memory q = _quote();
        if (!q.available) return;
        assertTrue(
            _withinHalfTheTolerance(_scale(), q.scale), string.concat(what, ": the previewed step moves at most half")
        );
        _assertForcedKept(q, string.concat(what, ", forced"), t);
        _assertDonationKept(q, true, string.concat(what, ", token0 donation"), t);
        _assertDonationKept(q, false, string.concat(what, ", token1 donation"), t);
        bool landed0 = _assertNextTradeKept(q, true, string.concat(what, ", next token0-out trade"), t);
        bool landed1 = _assertNextTradeKept(q, false, string.concat(what, ", next token1-out trade"), t);
        if (q.gatePassed) {
            assertTrue(landed0 || landed1, string.concat(what, ": a small trade one way or the other takes the step"));
        }
    }

    function _catchUp(Case memory k, Tally memory t) internal returns (uint256 normBefore_, uint256 normAfter_) {
        string memory what = string.concat(_name(k), ", catching up");
        normBefore_ = _oracleGap();
        for (uint256 i; i < CATCH_UP_BLOCKS; ++i) {
            bool isToken0Out = i % 2 == 0;
            if (_quoted(isToken0Out, _tiny(isToken0Out))) {
                (bool landed,) = _tradeOrSmaller(isToken0Out, _tiny(isToken0Out), what, t);
                if (!landed) _theOtherWayTakesTheStep(!isToken0Out, what, t);
            }
            vm.warp(vm.getBlockTimestamp() + BLOCK);
        }
        normAfter_ = _oracleGap();
        _check(what);
    }

    function _pushInTheStepsDirection(Case memory k, Tally memory t) internal returns (bool refused_) {
        string memory what = string.concat(_name(k), ", pushed in the step's direction");
        Quote memory q = _quote();
        if (!q.available || !q.gatePassed) return false;
        bool isToken0Out = q.scale < _scale();
        uint256 amountIn = _largestQuoted(isToken0Out);
        if (amountIn == 0) return false;
        uint256 snap = vm.snapshotState();
        (bool ok, bytes4 refusal, uint256 steps) = _trade(isToken0Out, amountIn, what, t);
        if (ok) {
            assertEq(steps, 1, string.concat(what, ": a push that lands takes the paid step"));
            _check(what);
        }
        vm.revertToStateAndDelete(snap);
        if (ok) return false;
        _refusedBySpread(refusal, what);
        refused_ = true;
        _assertPreviewKept(string.concat(what, ", same block"), t);
        _theOtherWayTakesTheStep(!isToken0Out, string.concat(what, ", the other way"), t);
    }

    function _run(Case memory k, Tally memory t) internal {
        _open(k);
        _trip(k, t);
        if (_uncappedStepPastTheTolerance()) ++t.stepsPastTheToleranceUncapped;
        _assertPreviewKept(_name(k), t);
        uint256 snap = vm.snapshotState();
        _pushInTheStepsDirection(k, t);
        vm.revertToStateAndDelete(snap);
        ++t.cases;
    }

    function _log(string memory what, Tally memory t) internal pure {
        console2.log(string.concat("REPEG-GUARD|", what, "|cases, trades, steps"), t.cases, t.trades, t.steps);
        console2.log(
            string.concat("REPEG-GUARD|", what, "|largest step bps, uncapped past the tolerance, refused trades"),
            t.largestStepBps,
            t.stepsPastTheToleranceUncapped,
            t.refusedTrades
        );
        console2.log(
            string.concat("REPEG-GUARD|", what, "|pushes refused at every size, steps taken the other way"),
            t.refusedPushes,
            t.otherWaySteps
        );
        console2.log(
            string.concat("REPEG-GUARD|", what, "|sides shown 0, refused with the gate open, finite"),
            t.zeroSides,
            t.refusedSidesWithTheGateOpen,
            t.finiteSides
        );
    }

    function _everyCurve(uint16 tolBps, uint64 priceDecay, uint256 depth, Tally memory t) internal {
        CurvePreset[] memory presets = CurvePresets.every();
        for (uint256 c; c < presets.length; ++c) {
            for (uint256 d; d < 2; ++d) {
                uint256 snap = vm.snapshotState();
                _run(
                    Case({
                        curve: c,
                        tolBps: tolBps,
                        adjustmentStep: DefaultPairConfig.ADJUSTMENT_STEP,
                        priceDecay: priceDecay,
                        down: d == 0,
                        depth: depth
                    }),
                    t
                );
                vm.revertToStateAndDelete(snap);
            }
        }
    }

    function _trend(Case memory k) internal returns (Trend memory r_) {
        _open(k);
        Tally memory t;
        string memory what = string.concat(_name(k), ", one-way trend");
        (uint256 spot0, uint256 scale0) = (pair.spotWad(), _scale());
        uint256 stall;
        for (uint256 b; b < TREND_BLOCKS; ++b) {
            vm.warp(vm.getBlockTimestamp() + BLOCK);
            uint256 stepsBefore = t.steps;
            uint256 amountIn = _largestQuoted(k.down);
            if (amountIn == 0) break;
            (bool landed,) = _tradeOrSmaller(k.down, amountIn, what, t);
            if (!landed) {
                ++r_.blockedBlocks;
                _theOtherWayTakesTheStep(!k.down, string.concat(what, ", the other way"), t);
            }
            stall = t.steps == stepsBefore ? stall + 1 : 0;
            if (stall > r_.longestStall) r_.longestStall = stall;
        }
        _check(what);
        (uint256 oracle,,) = pair.repegOracle();
        (r_.steps, r_.trades, r_.refusedTrades) = (t.steps, t.trades - t.refusedTrades, t.refusedTrades);
        r_.spotMoveBps = _dist(pair.spotWad(), spot0) * BPS / spot0;
        r_.oracleMoveBps = _dist(oracle, scale0) * BPS / scale0;
        r_.scaleMoveBps = _dist(_scale(), scale0) * BPS / scale0;
        r_.gapBps = _oracleGapBps();
        console2.log(
            string.concat("REPEG-GUARD|", what, "|steps, refused trades, blocks pushed back, longest stall (blocks)")
        );
        console2.log(r_.steps, r_.refusedTrades, r_.blockedBlocks, r_.longestStall);
        console2.log(string.concat("REPEG-GUARD|", what, "|spot, oracle, scale moves, oracle gap at the end (bps)"));
        console2.log(r_.spotMoveBps, r_.oracleMoveBps, r_.scaleMoveBps, r_.gapBps);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecRepegGuardTest is HumanSpecRepegGuardFixture {
    function _pocCase(bool down, uint256 depth) internal pure returns (Case memory k_) {
        k_ = Case({
            curve: 4,
            tolBps: FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS,
            adjustmentStep: DefaultPairConfig.ADJUSTMENT_STEP,
            priceDecay: 12,
            down: down,
            depth: depth
        });
    }

    function _intoTheStateWhereAStepLeftTheTolerance(bool down, Tally memory t) internal returns (Case memory k_) {
        uint256[4] memory depths = [uint256(0.3e18), 0.43e18, 0.35e18, 0.5e18];
        for (uint256 i; i < depths.length; ++i) {
            uint256 snap = vm.snapshotState();
            k_ = _pocCase(down, depths[i]);
            _open(k_);
            _trip(k_, t);
            Quote memory q = _quote();
            if (q.available && q.gatePassed && _uncappedStepPastTheTolerance()) return k_;
            vm.revertToStateAndDelete(snap);
        }
        revert("no trip reaches a paid step past the tolerance");
    }

    function _assertTheStateWhereAStepLeftTheToleranceTrades(bool down) internal {
        Tally memory t;
        Case memory k = _intoTheStateWhereAStepLeftTheTolerance(down, t);
        string memory what = _name(k);
        Quote memory q = _quote();
        assertApproxEqRel(
            _dist(_scale(), q.scale),
            _scale() * tolerance / BPS / 2,
            1e9,
            string.concat(what, ": the step is capped at half the tolerance")
        );
        for (uint256 i; i < 2; ++i) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes4 refusal, uint256 steps) = _trade(i == 0, 1e18, string.concat(what, ", one token"), t);
            assertEq(refusal, bytes4(0), string.concat(what, ": a one-token trade is not refused"));
            assertTrue(ok, string.concat(what, ": a one-token trade lands"));
            assertEq(steps, 1, string.concat(what, ": a one-token trade takes the capped step"));
            assertEq(_scale(), q.scale, string.concat(what, ": at the previewed scale"));
            _check(what);
            vm.revertToStateAndDelete(snap);
        }
        for (uint256 i; i < 2; ++i) {
            (bool committed, bytes4 refusal, uint256 scaleAfter) = _donate(i == 0, 1e18, string.concat(what, ", 1e18"));
            assertEq(refusal, bytes4(0), string.concat(what, ": a one-token donation is not refused"));
            assertTrue(committed, string.concat(what, ": a one-token donation commits the step"));
            assertEq(scaleAfter, q.scale, string.concat(what, ": the donation commits the previewed scale"));
        }
        assertEq(q.donation0, 0, string.concat(what, ": no token0 donation is needed"));
        assertEq(q.donation1, 0, string.concat(what, ": no token1 donation is needed"));
        _assertPreviewKept(what, t);
        (uint256 gapBefore, uint256 gapAfter) = _catchUp(k, t);
        console2.log(string.concat("REPEG-GUARD|", what, "|oracle gap before, after (1e18)"), gapBefore, gapAfter);
        _log(what, t);
        assertGe(t.steps, 5, string.concat(what, ": the scale keeps stepping"));
        assertLt(gapAfter, gapBefore / 2, string.concat(what, ": the capped steps catch up the oracle"));
    }

    function _pushToTheEdge(bool isToken0Out, string memory what, Tally memory t) internal {
        Tally memory scratch;
        uint256 lo;
        uint256 hi = _largestQuoted(isToken0Out) * 2;
        for (uint256 i; i < 48 && hi - lo > hi / 1000; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            (bool ok,,) = _trade(isToken0Out, mid, what, scratch);
            vm.revertToStateAndDelete(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        (bool landed, bytes4 refusal, uint256 steps) = _trade(isToken0Out, lo, what, t);
        assertEq(refusal, bytes4(0), string.concat(what, ": the push to the edge is not refused"));
        assertTrue(landed && lo != 0, string.concat(what, ": a push lands"));
        assertEq(steps, 1, string.concat(what, ": the push takes the paid step"));
        _check(what);
    }

    function _assertARefusedTokenWithTheGateOpen(bool down) internal {
        Tally memory t;
        Case memory k = _intoTheStateWhereAStepLeftTheTolerance(down, t);
        string memory what = string.concat(_name(k), ", band over ten blocks");
        factory.setPriceDecay(10 * uint64(BLOCK), _pairList());
        bool isToken0Out = _quote().scale < _scale();
        _pushToTheEdge(isToken0Out, string.concat(what, ", push to the edge"), t);
        vm.warp(vm.getBlockTimestamp() + BLOCK);
        Quote memory q = _quote();
        assertTrue(q.available && q.gatePassed, string.concat(what, ": the next block's step is paid"));
        assertEq(q.scale < _scale(), isToken0Out, string.concat(what, ": the step keeps its direction"));
        uint256 pushSide = isToken0Out ? q.donation1 : q.donation0;
        uint256 otherSide = isToken0Out ? q.donation0 : q.donation1;
        assertEq(pushSide, type(uint128).max, string.concat(what, ": the preview refuses the push's token"));
        assertEq(otherSide, 0, string.concat(what, ": the preview shows the other token paid"));
        _assertPreviewKept(what, t);
        (bool landed,) = _tradeOrSmaller(isToken0Out, _largestQuoted(isToken0Out), string.concat(what, ", push"), t);
        assertFalse(landed, string.concat(what, ": the push in the step's direction is refused at every size"));
        _theOtherWayTakesTheStep(!isToken0Out, string.concat(what, ", the other way"), t);
        _log(what, t);
        assertEq(t.refusedSidesWithTheGateOpen, 1, string.concat(what, ": one token refused with the gate open"));
        assertEq(t.otherWaySteps, 1, string.concat(what, ": the step is taken the other way"));
    }

    function _assertTheScaleFollowsAOneWayTrend(Case memory k) internal {
        uint256 snap = vm.snapshotState();
        Trend memory r = _trend(k);
        vm.revertToStateAndDelete(snap);
        string memory what = string.concat(_name(k), ", one-way trend");
        assertGt(r.steps, 0, string.concat(what, ": the scale steps"));
        assertLt(2 * r.longestStall, TREND_BLOCKS, string.concat(what, ": the scale never stalls half the trend"));
        assertGe(3 * r.scaleMoveBps, r.oracleMoveBps, string.concat(what, ": the scale covers a third of its move"));
    }

    function test_repeg_theStateWhereAStepLeftTheTolerance_oneTokenTradesAndDonationsTakeTheCappedStep_spotDown()
        public
    {
        _assertTheStateWhereAStepLeftTheToleranceTrades(true);
    }

    function test_repeg_theStateWhereAStepLeftTheTolerance_oneTokenTradesAndDonationsTakeTheCappedStep_spotUp() public {
        _assertTheStateWhereAStepLeftTheToleranceTrades(false);
    }

    function test_repeg_aBandSlowerThanABlock_thePushedTokenRefusedByThePreview_theOtherWayTakesTheStep_spotDown()
        public
    {
        _assertARefusedTokenWithTheGateOpen(true);
    }

    function test_repeg_aBandSlowerThanABlock_thePushedTokenRefusedByThePreview_theOtherWayTakesTheStep_spotUp()
        public
    {
        _assertARefusedTokenWithTheGateOpen(false);
    }

    function test_repeg_aRefusedPushLeavesTheOtherWayOpen_stepsWithinHalfTheTolerance_previewKept_everyCurve_floor()
        public
    {
        Tally memory t;
        _everyCurve(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, 12, 0.3e18, t);
        _log("floor tolerance", t);
        assertEq(t.cases, 20, "every curve, both directions");
        assertGt(t.stepsPastTheToleranceUncapped, 0, "uncapped, a step leaves the tolerance on some curve");
    }

    function test_repeg_aRefusedPushLeavesTheOtherWayOpen_stepsWithinHalfTheTolerance_previewKept_everyCurve_default()
        public
    {
        Tally memory t;
        _everyCurve(DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS, 12, 0.5e18, t);
        _log("default tolerance", t);
        assertEq(t.cases, 20, "every curve, both directions");
    }

    function test_repeg_oneWayTrend_thePriceScaleFollowsTheOracle_everyCurveBothDirections_floorTolerance() public {
        CurvePreset[] memory presets = CurvePresets.every();
        for (uint256 c; c < presets.length; ++c) {
            for (uint256 d; d < 2; ++d) {
                _assertTheScaleFollowsAOneWayTrend(
                    Case({
                        curve: c,
                        tolBps: FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS,
                        adjustmentStep: DefaultPairConfig.ADJUSTMENT_STEP,
                        priceDecay: DefaultPairConfig.PRICE_DECAY,
                        down: d == 0,
                        depth: 0
                    })
                );
            }
        }
    }

    function test_settings_aStepAboveHalfTheTolerance_acceptedByCreationAndTheSetters_everyStepStaysWithinHalf()
        public
    {
        Tally memory t;
        uint64 wholeTolerance = uint64(uint256(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS) * (WAD / BPS));
        Case memory k = _pocCase(true, 0.3e18);
        k.adjustmentStep = wholeTolerance;
        _open(k);
        (, uint64 stored,) = _p().getRepegParams();
        assertEq(stored, wholeTolerance, "creation stores a step of the whole tolerance");
        factory.setRepegParams(
            DefaultPairConfig.ALLOWED_EXTRA_PROFIT, uint64(WAD - 1), DefaultPairConfig.MA_TIME, _pairList()
        );
        (, stored,) = _p().getRepegParams();
        assertEq(stored, WAD - 1, "the setter stores any step below one");
        factory.setRepegParams(
            DefaultPairConfig.ALLOWED_EXTRA_PROFIT, wholeTolerance, DefaultPairConfig.MA_TIME, _pairList()
        );
        factory.setSwapPriceToleranceBps(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, _pairList());
        _trip(k, t);
        _assertPreviewKept(_name(k), t);
        _log(_name(k), t);
        assertGt(t.steps, 0, "the scale still steps");
    }

    function testFuzz_repeg_stepsWithinHalfTheTolerance_aRefusedPushLeavesTheOtherWayOpen_anyToleranceStepAndDrift(uint256 seed)
        public
    {
        Tally memory t;
        uint16 tolBps =
            uint16(bound(seed, FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, (seed >> 8) % 4 == 0 ? 3000 : 300));
        Case memory k = Case({
            curve: (seed >> 16) % 10,
            tolBps: tolBps,
            adjustmentStep: uint64(bound(seed >> 32, 0, uint256(tolBps) * (WAD / BPS))),
            priceDecay: (seed >> 96) % 4 == 0 ? DefaultPairConfig.PRICE_DECAY : 12,
            down: (seed >> 104) % 2 == 0,
            depth: bound(seed >> 112, 0.05e18, 0.45e18)
        });
        _run(k, t);
    }
}
