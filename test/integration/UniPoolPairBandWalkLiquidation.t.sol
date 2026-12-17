// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanParams, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BandSpreadHarness, deployBandSpreadHarness } from "./UniPoolPairBandSpread.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairBandWalkLiquidationTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BLOCK_TIME = 12;
    uint256 internal constant MAX_BLOCKS = 40;
    uint128 internal constant LOAN = 1000e18;
    uint128 internal constant ROUND_TRIP_IN = 200_000e18;
    uint128 internal constant MIN_ROUND_TRIP_IN = 1000e18;
    uint128 internal constant MAX_ROUND_TRIP_IN = 300_000e18;
    uint128 internal constant PROBE_BUY_IN = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    BandSpreadHarness internal harness;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        BandSpreadHarness impl = deployBandSpreadHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.lpSwapFeePips = 7000;
        config.borrowRisk.tickBuffer = 4;
        (pair,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp, config
        );
        harness = BandSpreadHarness(address(pair));

        token0.mint(borrower, 10_000_000e18);
        token1.mint(borrower, 10_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        token0.mint(trader, 10_000_000e18);
        token1.mint(trader, 10_000_000e18);
        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _params(uint128 amountIn, bool isToken0Out) internal view returns (SwapParams memory params_) {
        params_ =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" });
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal returns (uint128 out_) {
        MockERC20 outToken = isToken0Out ? token0 : token1;
        uint256 before = outToken.balanceOf(trader);
        vm.prank(trader);
        pair.swap(_params(amountIn, isToken0Out));
        out_ = uint128(outToken.balanceOf(trader) - before);
    }

    function _trySwap(uint128 amountIn, bool isToken0Out) internal returns (bool ok_) {
        vm.prank(trader);
        try pair.swap(_params(amountIn, isToken0Out)) {
            ok_ = true;
        } catch { }
    }

    function _pushToTheSpreadLimit(bool isToken0Out) internal {
        uint128 lo;
        uint128 hi = 2_000_000e18;
        for (uint256 i; i < 48; ++i) {
            uint128 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _trySwap(mid, isToken0Out);
            vm.revertToState(snap);
            if (ok) lo = mid;
            else hi = mid;
        }
        assertTrue(_trySwap(lo, isToken0Out), "the largest push the spread guard admits");
    }

    function _crashToTheSpreadLimit() internal {
        _pushToTheSpreadLimit(true);
    }

    function _nextBlock() internal {
        vm.warp(vm.getBlockTimestamp() + BLOCK_TIME);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
    }

    function _borrowAboveTheFloor() internal returns (LoanId loanId_) {
        loanId_ = _borrowAboveTheFloor(true);
    }

    function _borrowAboveTheFloor(bool isToken0) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = pair.getReserves();
        int24 tick = pair.calcTickAtPrice(
            isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1,
            isToken0 ? pair.getInterestMultiplier0() : pair.getInterestMultiplier1(),
            pair.previewYieldAccumulator(isToken0),
            true
        ) + pair.getTickBuffer() + 1;
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: LOAN, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(bp);
    }

    function _priceBuy() internal view returns (uint256 priceBuy_) {
        (priceBuy_,) = pair.getPriceBand();
    }

    function _lastSpot() internal view returns (uint256 spot_) {
        (, spot_,,,) = pair.getOracleState();
    }

    function _afterACrash() internal {
        _crashToTheSpreadLimit();
        _nextBlock();
    }

    function _roundTrip(uint128 amountIn, bool frozen) internal {
        _roundTrip(amountIn, frozen, false);
    }

    function _roundTrip(uint128 amountIn, bool frozen, bool firstIsToken0Out) internal {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        _swap(_swap(amountIn, firstIsToken0Out), !firstIsToken0Out);
        if (frozen) harness.extSetBand(priceBuy, priceSell);
    }

    function _blocksUntilLiquidated(LoanId loanId) internal returns (uint256 blocks_) {
        for (; blocks_ < MAX_BLOCKS; ++blocks_) {
            pair.liquidate();
            if (!pair.getIsLoanActive(loanId)) return blocks_;
            _nextBlock();
        }
    }

    function _blocksUntilABuyPasses() internal returns (uint256 blocks_) {
        for (; blocks_ < MAX_BLOCKS; ++blocks_) {
            uint256 snap = vm.snapshotState();
            bool ok = _trySwap(PROBE_BUY_IN, false);
            vm.revertToState(snap);
            if (ok) return blocks_;
            _nextBlock();
        }
    }

    function _liquidationBlocks(uint128 amountIn) internal returns (uint256 frozen_, uint256 walked_) {
        (frozen_, walked_) = _liquidationBlocks(amountIn, true);
    }

    function _liquidationBlocks(uint128 amountIn, bool isToken0) internal returns (uint256 frozen_, uint256 walked_) {
        LoanId loanId = _borrowAboveTheFloor(isToken0);
        _pushToTheSpreadLimit(isToken0);
        _nextBlock();
        uint256 snap = vm.snapshotState();
        _roundTrip(amountIn, true, !isToken0);
        frozen_ = _blocksUntilLiquidated(loanId);
        vm.revertToState(snap);
        _roundTrip(amountIn, false, !isToken0);
        walked_ = _blocksUntilLiquidated(loanId);
    }

    function test_buyHeldIntoTheNextBlock_raisesPriceBuyNoFurtherThanItsWalkOvershootsTheSpot() public {
        _afterACrash();
        _swap(ROUND_TRIP_IN, false);
        uint256 spot = _lastSpot();
        uint256 overshoot = _priceBuy() > spot ? _priceBuy() - spot : 0;
        _nextBlock();
        assertGe(_priceBuy(), spot);
        assertLe(_priceBuy() - spot, overshoot);
    }

    function test_buyReversedInItsBlock_keepsItsHighInPriceBuy() public {
        _afterACrash();
        uint256 before = _priceBuy();
        _roundTrip(ROUND_TRIP_IN, false);
        _nextBlock();
        assertGt(_priceBuy(), before);
    }

    function test_roundTripAfterACrash_delaysAToken0LoanLiquidationByTwoBlocks() public {
        (uint256 frozen, uint256 walked) = _liquidationBlocks(ROUND_TRIP_IN);
        assertLt(walked, MAX_BLOCKS);
        assertEq(walked, frozen + 2);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_roundTripAfterACrash_neverLiquidatesAToken0LoanEarlier(uint128 amountIn) public {
        (uint256 frozen, uint256 walked) =
            _liquidationBlocks(uint128(bound(amountIn, MIN_ROUND_TRIP_IN, MAX_ROUND_TRIP_IN)));
        assertGe(walked, frozen);
    }

    /// forge-config: default.fuzz.runs = 256
    /// forge-config: ci.fuzz.runs = 256
    function testFuzz_roundTripAfterAPump_neverLiquidatesAToken1LoanEarlier(uint128 amountIn) public {
        (uint256 frozen, uint256 walked) =
            _liquidationBlocks(uint128(bound(amountIn, MIN_ROUND_TRIP_IN / 2, MAX_ROUND_TRIP_IN / 2)), false);
        assertLt(frozen, MAX_BLOCKS);
        assertGe(walked, frozen);
    }

    function test_roundTripAfterACrash_refusesEveryBuyUntilItsWalkedPriceSellDecays() public {
        _afterACrash();
        uint256 snap = vm.snapshotState();
        _roundTrip(ROUND_TRIP_IN, true);
        assertEq(_blocksUntilABuyPasses(), 0);
        vm.revertToState(snap);
        _roundTrip(ROUND_TRIP_IN, false);
        vm.prank(trader);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        pair.swap(_params(PROBE_BUY_IN, false));
        assertGt(_blocksUntilABuyPasses(), 1);
    }
}
