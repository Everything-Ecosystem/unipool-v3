// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairPriceSurfaceFixture } from "./UniPoolPairPriceSurfaceFixture.t.sol";

contract UniPoolPairPriceSurfaceHandler {
    UniPoolPairPriceSurfaceInvariantBase internal immutable SUITE;

    constructor(UniPoolPairPriceSurfaceInvariantBase suite) {
        SUITE = suite;
    }

    function swap(uint256 seed) external {
        SUITE.actSwap(seed);
    }

    function mint(uint256 seed) external {
        SUITE.actMint(seed);
    }

    function burn(uint256 seed) external {
        SUITE.actBurn(seed);
    }

    function donate(uint256 seed) external {
        SUITE.actDonate(seed);
    }

    function force() external {
        SUITE.actForce();
    }

    function ramp(uint256 seed) external {
        SUITE.actRamp(seed);
    }

    function stopRamp() external {
        SUITE.actStopRamp();
    }

    function nextBlock(uint256 seed) external {
        SUITE.actNextBlock(seed);
    }
}

abstract contract UniPoolPairPriceSurfaceInvariantBase is UniPoolPairPriceSurfaceFixture {
    uint64 internal constant LOWEST_ANN = 400_000;
    uint64 internal constant HIGHEST_ANN = 40_000_000;
    uint64 internal constant LOWEST_GAMMA = 1e15;
    uint64 internal constant HIGHEST_GAMMA = 2e16;

    struct Before {
        uint256 priceScale;
        uint256 virtualPrice;
        uint256 xcpProfit;
        bool rampDebtOpen;
        bool mintOrBurn;
    }

    address internal lp2 = address(0xA11CE2);
    UniPoolPairPriceSurfaceHandler internal handler;

    uint256 internal unexplainedScaleMoves;
    uint256 internal unexplainedVirtualPriceFalls;
    uint256 internal unexplainedProfitFalls;
    uint256 internal stepsUnderTheProfitGate;
    uint256 internal stepEventMismatches;
    uint256 internal refusedCallsThatMoved;
    uint256 internal callsTheVirtualPriceGateRefused;
    uint256 internal dustSwapsTheVirtualPriceGateRefused;

    uint256 internal swaps;
    uint256 internal mints;
    uint256 internal burns;
    uint256 internal donations;
    uint256 internal gatedSteps;
    uint256 internal forcedSteps;
    uint256 internal ramps;
    uint256 internal stops;
    uint256 internal passesThatSettledARampDebt;
    uint256 internal dustSwaps;
    uint256 internal mintsAndBurnsThatLoweredTheCheckpoint;

    function _atTheLowestFee() internal pure virtual returns (bool lowest_);

    function setUp() public virtual override {
        super.setUp();
        if (_atTheLowestFee()) {
            factory.setFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, 0, 0, 0, 0, 0, _pairs());
        }
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        handler = new UniPoolPairPriceSurfaceHandler(this);
        bytes4[] memory selectors = new bytes4[](12);
        selectors[0] = UniPoolPairPriceSurfaceHandler.swap.selector;
        selectors[1] = UniPoolPairPriceSurfaceHandler.swap.selector;
        selectors[2] = UniPoolPairPriceSurfaceHandler.swap.selector;
        selectors[3] = UniPoolPairPriceSurfaceHandler.swap.selector;
        selectors[4] = UniPoolPairPriceSurfaceHandler.mint.selector;
        selectors[5] = UniPoolPairPriceSurfaceHandler.burn.selector;
        selectors[6] = UniPoolPairPriceSurfaceHandler.donate.selector;
        selectors[7] = UniPoolPairPriceSurfaceHandler.force.selector;
        selectors[8] = UniPoolPairPriceSurfaceHandler.ramp.selector;
        selectors[9] = UniPoolPairPriceSurfaceHandler.stopRamp.selector;
        selectors[10] = UniPoolPairPriceSurfaceHandler.nextBlock.selector;
        selectors[11] = UniPoolPairPriceSurfaceHandler.nextBlock.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function _rampDebt() internal view returns (uint256 debt_) {
        (,,,,, debt_) = views.getAGammaRampState();
    }

    function _before() internal returns (Before memory b_) {
        Surface memory s = _surface();
        b_ = Before({
            priceScale: s.priceScale,
            virtualPrice: s.virtualPrice,
            xcpProfit: s.xcpProfit,
            rampDebtOpen: _rampDebt() != 0,
            mintOrBurn: false
        });
        vm.recordLogs();
    }

    function _note(bytes4 error_) internal {
        if (error_ == IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector) ++callsTheVirtualPriceGateRefused;
    }

    function _observe(Before memory b, bool succeeded) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Surface memory s = _surface();
        bool stepped;
        bool forced;
        bool refreshed;
        for (uint256 i; succeeded && i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic == IUniPoolPairCore.RepegCommitted.selector) {
                stepped = true;
                ++gatedSteps;
                _checkGatedStep(logs[i].data, b, s);
            } else if (topic == IUniPoolPairCore.RepegForced.selector) {
                forced = true;
                ++forcedSteps;
            } else if (topic == IUniPoolPairCore.CurveCheckpointRefreshed.selector) {
                refreshed = true;
            }
        }
        bool lowered = _loweredOntoTheVirtualPriceItLeaves(logs, b, s, succeeded);
        if (!succeeded && (s.priceScale != b.priceScale || s.virtualPrice != b.virtualPrice)) ++refusedCallsThatMoved;
        if (s.priceScale != b.priceScale && !stepped && !forced) ++unexplainedScaleMoves;
        if (s.virtualPrice < b.virtualPrice && !stepped && !forced && !refreshed && !b.rampDebtOpen && !lowered) {
            ++unexplainedVirtualPriceFalls;
        }
        if (s.xcpProfit < b.xcpProfit && !refreshed && !b.rampDebtOpen && !lowered) ++unexplainedProfitFalls;
        if (b.rampDebtOpen && _rampDebt() == 0) ++passesThatSettledARampDebt;
        _probeDustSwaps();
    }

    function _checkGatedStep(bytes memory data, Before memory b, Surface memory s) internal {
        (uint256 scaleOld, uint256 scaleNew,,, uint256 virtualPrice, uint256 xcpProfit) =
            abi.decode(data, (uint256, uint256, uint256, uint256, uint256, uint256));
        if (virtualPrice <= WAD || virtualPrice * virtualPrice <= xcpProfit * WAD) ++stepsUnderTheProfitGate;
        if (scaleOld != b.priceScale || scaleNew != s.priceScale || virtualPrice != s.virtualPrice) {
            ++stepEventMismatches;
        }
        if (xcpProfit != s.xcpProfit || scaleNew == scaleOld) ++stepEventMismatches;
    }

    function _loweredOntoTheVirtualPriceItLeaves(
        Vm.Log[] memory logs,
        Before memory b,
        Surface memory s,
        bool succeeded
    ) internal returns (bool lowered_) {
        if (!b.mintOrBurn || !succeeded || s.virtualPrice >= b.virtualPrice) return false;
        (bool synced, uint256 index) = _first(logs, IUniPoolPairCore.OracleSync.selector);
        if (!synced) return false;
        (,,, uint256 virtualPrice, uint256 xcpProfit,) =
            abi.decode(logs[index].data, (uint256, uint256, uint256, uint256, uint256, uint256));
        lowered_ = virtualPrice == s.virtualPrice && xcpProfit == s.xcpProfit
            && s.xcpProfit * b.virtualPrice >= b.xcpProfit * s.virtualPrice;
        if (lowered_) ++mintsAndBurnsThatLoweredTheCheckpoint;
    }

    function _probeDustSwaps() internal {
        uint256[2] memory sizes = [uint256(1e15), 1e18];
        for (uint256 i; i < 4; ++i) {
            uint256 snapshot = vm.snapshotState();
            (bool ok, bytes4 error_) = _trySwap(i % 2 == 0, sizes[i / 2]);
            vm.revertToStateAndDelete(snapshot);
            if (ok) {
                ++dustSwaps;
            } else if (error_ == IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector) {
                ++dustSwapsTheVirtualPriceGateRefused;
            }
        }
    }

    function actSwap(uint256 seed) external {
        bool isToken0In = seed % 2 == 0;
        Surface memory s = _surface();
        uint256 amountIn = (isToken0In ? s.reserve0 : s.reserve1) * (1 + (seed >> 8) % 1500) / 10_000;
        Before memory b = _before();
        (bool ok, bytes4 error_) = _trySwap(isToken0In, amountIn);
        if (ok) ++swaps;
        else _note(error_);
        _observe(b, ok);
    }

    function actMint(uint256 seed) external {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        uint256 share = 1 + (seed >> 8) % 1000;
        uint128 amount0 = uint128(basis0 * share / 10_000);
        uint128 amount1 = uint128(basis1 * share / 10_000 + 1);
        token0.mint(lp2, amount0);
        token1.mint(lp2, amount1);
        Before memory b = _before();
        b.mintOrBurn = true;
        bool ok;
        vm.prank(lp2);
        try views.mint(amount0, amount1, lp2, "") {
            ++mints;
            ok = true;
        } catch (bytes memory err) {
            _note(bytes4(err));
        }
        _observe(b, ok);
    }

    function actBurn(uint256 seed) external {
        uint256 own = lpOf(address(pair)).balanceOf(lp2);
        (address who, uint256 lpAmount) =
            own != 0 ? (lp2, own * (1 + (seed >> 8) % 50) / 100) : (lp, lpOf(address(pair)).balanceOf(lp) / 50);
        if (lpAmount == 0) return;
        Before memory b = _before();
        b.mintOrBurn = true;
        bool ok;
        vm.prank(who);
        try views.burn(lpAmount, who) {
            ++burns;
            ok = true;
        } catch (bytes memory err) {
            _note(bytes4(err));
        }
        _observe(b, ok);
    }

    function actDonate(uint256 seed) external {
        RepegPreview memory v = _preview();
        bool useToken0 = seed % 2 == 0;
        uint256 quoted = useToken0 ? v.donation0 : v.donation1;
        Surface memory s = _surface();
        if (quoted == 0 || quoted > (useToken0 ? s.reserve0 : s.reserve1)) return;
        (useToken0 ? token0 : token1).mint(donor, quoted);
        Before memory b = _before();
        bool ok;
        vm.prank(donor);
        try views.repegDonate(useToken0 ? uint128(quoted) : 0, useToken0 ? 0 : uint128(quoted)) {
            ++donations;
            ok = true;
        } catch (bytes memory err) {
            _note(bytes4(err));
        }
        _observe(b, ok);
    }

    function actForce() external {
        Before memory b = _before();
        bool ok;
        try factory.forceRepeg(_pairs()) {
            ok = true;
        } catch (bytes memory err) {
            _note(bytes4(err));
        }
        _observe(b, ok);
    }

    function _rampTarget(uint256 seed) internal view returns (uint64 ann_, uint64 gamma_, uint64 end_) {
        (uint64 ann, uint64 gamma,,,,) = views.getCurveParams();
        uint256[2][5] memory moves =
            [[uint256(1), 1], [uint256(2), 1], [uint256(1), 2], [uint256(5), 2], [uint256(2), 5]];
        uint256[2] memory annMove = moves[seed % 5];
        uint256[2] memory gammaMove = moves[(seed >> 8) % 5];
        ann_ = uint64(bound(uint256(ann) * annMove[0] / annMove[1], LOWEST_ANN, HIGHEST_ANN));
        gamma_ = uint64(bound(uint256(gamma) * gammaMove[0] / gammaMove[1], LOWEST_GAMMA, HIGHEST_GAMMA));
        end_ = uint64(vm.getBlockTimestamp() + MIN_RAMP_TIME + (seed >> 16) % 2 days);
    }

    function actRamp(uint256 seed) external {
        (,,,, uint64 startedAt,) = views.getAGammaRampState();
        if (vm.getBlockTimestamp() < startedAt + MIN_RAMP_TIME) return;
        (uint64 ann, uint64 gamma, uint64 end) = _rampTarget(seed);
        Before memory b = _before();
        bool ok;
        try factory.rampAGamma(ann, gamma, end, _pairs()) {
            ++ramps;
            ok = true;
        } catch (bytes memory err) {
            _note(bytes4(err));
        }
        _observe(b, ok);
    }

    function actStopRamp() external {
        if (vm.getBlockTimestamp() >= _rampDebt()) return;
        Before memory b = _before();
        factory.stopRampAGamma(_pairs());
        ++stops;
        _observe(b, true);
    }

    function actNextBlock(uint256 seed) external {
        uint256 wait = seed % 5 == 0 ? 1 + (seed >> 8) % 2 days : 1 + (seed >> 8) % 900;
        vm.warp(vm.getBlockTimestamp() + wait);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _assertEveryProperty() internal view {
        assertEq(unexplainedScaleMoves, 0, "the price scale moved with no announced step");
        assertEq(unexplainedVirtualPriceFalls, 0, "the virtual price fell with no step and no open ramp debt");
        assertEq(unexplainedProfitFalls, 0, "xcpProfit fell with no open ramp debt");
        assertEq(stepsUnderTheProfitGate, 0, "a gated step landed at or under break-even or into the reserved profit");
        assertEq(stepEventMismatches, 0, "a gated step's announcement is not the state it left");
        assertEq(refusedCallsThatMoved, 0, "a refused call moved the price scale or the virtual price");
        assertEq(callsTheVirtualPriceGateRefused, 0, "the virtual price gate refused a call");
        assertEq(dustSwapsTheVirtualPriceGateRefused, 0, "the virtual price gate refuses the next dust swap");
    }

    function afterInvariant() external view {
        console.log(
            "mints / burns / of them lowering the checkpoint:", mints, burns, mintsAndBurnsThatLoweredTheCheckpoint
        );
    }

    function invariant_thePriceScaleMovesOnlyThroughAnAnnouncedStep() public view {
        assertEq(unexplainedScaleMoves, 0, "the price scale moved with no announced step");
        assertEq(refusedCallsThatMoved, 0, "a refused call moved the price scale or the virtual price");
    }

    function invariant_theVirtualPriceFallsOnlyThroughAStepOrAnOpenRampDebt() public view {
        assertEq(unexplainedVirtualPriceFalls, 0, "the virtual price fell with no step and no open ramp debt");
    }

    function invariant_theProfitTrackerFallsOnlyWhileARampDebtIsOpen() public view {
        assertEq(unexplainedProfitFalls, 0, "xcpProfit fell with no open ramp debt");
    }

    function invariant_everyGatedStepLandsAboveBreakEvenWithTheReservedProfitWhole() public view {
        assertEq(stepsUnderTheProfitGate, 0, "a gated step landed at or under break-even or into the reserved profit");
        assertEq(stepEventMismatches, 0, "a gated step's announcement is not the state it left");
    }

    function invariant_theVirtualPriceGateRefusesNoCallAndNoDustSwapAfterIt() public view {
        assertEq(callsTheVirtualPriceGateRefused, 0, "the virtual price gate refused a call");
        assertEq(dustSwapsTheVirtualPriceGateRefused, 0, "the virtual price gate refuses the next dust swap");
    }

    function test_priceSurface_aFixedTourOfEveryActionKeepsEveryProperty() public {
        this.actSwap(uint256(900) << 8);
        for (uint256 i; i < 6; ++i) {
            this.actNextBlock(uint256(600) << 8 | 1);
            this.actSwap(uint256(40 + 10 * i) << 8 | (i % 2));
        }
        this.actMint(uint256(300) << 8);
        this.actBurn(uint256(20) << 8);
        this.actNextBlock(uint256(1 days) << 8);
        this.actRamp(1 | uint256(2) << 8 | uint256(1 days) << 16);
        this.actNextBlock(uint256(12 hours) << 8);
        this.actSwap(uint256(200) << 8);
        this.actMint(uint256(100) << 8);
        this.actBurn(uint256(10) << 8);
        this.actStopRamp();
        this.actSwap(uint256(100) << 8 | 1);
        this.actNextBlock(uint256(1 days) << 8);
        this.actRamp(2 | uint256(1) << 8);
        this.actNextBlock(uint256(2 days - 1) << 8 | 1);
        this.actSwap(uint256(100) << 8);
        this.actBurn(uint256(49) << 8);
        this.actNextBlock(uint256(60) << 8 | 1);
        pair.starveRepeg(9000, 100);
        this.actDonate(0);
        this.actNextBlock(uint256(60) << 8 | 1);
        pair.starveRepeg(9000, 5000);
        this.actForce();
        this.actSwap(uint256(30) << 8 | 1);

        _assertEveryProperty();
        assertGt(swaps, 8, "the tour swapped");
        assertGt(mints, 1, "the tour minted");
        assertGt(burns, 2, "the tour burned");
        assertEq(ramps, 2, "the tour ramped twice");
        assertEq(stops, 1, "the tour stopped a ramp");
        assertGt(passesThatSettledARampDebt, 1, "the tour settled both ramp debts");
        assertGt(gatedSteps, 0, "the tour took a gated step");
        assertEq(donations, 1, "the tour funded a step");
        assertEq(forcedSteps, 1, "the tour forced a step");
        assertGt(dustSwaps, 40, "the dust swaps after each action ran");
    }
}

/// forge-config: default.invariant.runs = 24
/// forge-config: default.invariant.depth = 40
/// forge-config: ci.invariant.runs = 24
/// forge-config: ci.invariant.depth = 40
contract UniPoolPairPriceSurfaceInvariantTest is UniPoolPairPriceSurfaceInvariantBase {
    function _atTheLowestFee() internal pure override returns (bool lowest_) {
        lowest_ = false;
    }
}

/// forge-config: default.invariant.runs = 24
/// forge-config: default.invariant.depth = 40
/// forge-config: ci.invariant.runs = 24
/// forge-config: ci.invariant.depth = 40
contract UniPoolPairPriceSurfaceAtTheLowestFeeInvariantTest is UniPoolPairPriceSurfaceInvariantBase {
    function _atTheLowestFee() internal pure override returns (bool lowest_) {
        lowest_ = true;
    }
}
