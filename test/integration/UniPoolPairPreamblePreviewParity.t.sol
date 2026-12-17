// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, InterestParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairPreamblePreviewParityTest is Test {
    uint256 internal constant WAD = 1e18;
    uint128 internal constant RESERVE0 = 2_000_000e18;
    uint128 internal constant RESERVE1 = 1_000_000e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower0 = address(0xB000);
    address internal borrower1 = address(0xB111);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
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
        token0.mint(owner, uint256(RESERVE0) + 1e24);
        token1.mint(owner, uint256(RESERVE1) + 1e24);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, RESERVE0, RESERVE1, lp);
        pair = UniPoolPairFillHarness(address(p));
        views = IUniPoolPair(address(pair));

        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = views;
        factory.setSwapPriceToleranceBps(type(uint16).max, only);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
        vm.startPrank(address(factory));
        pair.setInterestRates(_maxRates(), true);
        pair.setInterestRates(_maxRates(), false);
        vm.stopPrank();
    }

    function test_previewReserves_matchTheCommitOnATwoSidedCascade() public {
        uint256[4] memory horizons = [uint256(120 days), 365 days, 1095 days, 3650 days];
        for (uint256 i; i < horizons.length; ++i) {
            uint256 snap = vm.snapshotState();
            _seasonBothSides(horizons[i]);

            (uint256 loans0, uint256 loans1) = LiveLoans.count(views);
            (uint256 previewed0, uint256 previewed1) = views.previewReserves();
            pair.distributeProtocolFees();
            (uint256 committed0, uint256 committed1) = views.getReserves();

            assertGt(loans0 + loans1, 0, "arrangement: no cascade on either side");
            assertGt(loans1, 0, "arrangement: the token1 side is empty, the two-sided path is untested");
            assertEq(previewed0, committed0, "previewReserves disagrees with the same-block committed reserve0");
            assertEq(previewed1, committed1, "previewReserves disagrees with the same-block committed reserve1");
            vm.revertToState(snap);
        }
    }

    function test_preamble_settlesWhatItReportsSettled() public {
        uint256[4] memory horizons = [uint256(120 days), 365 days, 1095 days, 3650 days];
        for (uint256 i; i < horizons.length; ++i) {
            uint256 snap = vm.snapshotState();
            _seasonBothSides(horizons[i]);

            pair.distributeProtocolFees();
            (uint256 after0, uint256 after1) = LiveLoans.count(views);
            uint256 leftover = _drainCompletely();

            assertEq(leftover, 0, "a keeper still found work the preamble left behind");
            assertEq(after0 + after1, 0, "the preamble stopped short of the fixed point");
            vm.revertToState(snap);
        }
    }

    /// @dev A senior book on the token0 side makes the door take several re-based passes (the gross-dead budget
    /// refuses a tick the next pass admits), while the token1 side has no senior book, drains in pass one and
    /// previews nothing from pass two on. From the third pass the preview must RESUME the idle side above its last
    /// previewed tick: restarting it at `lowestTick` counts that ladder twice and reports reserves the commit never
    /// holds — and `previewReserves` is the router's min-out floor.
    function test_previewReserves_matchTheCommitWhenOneSideIdlesBeforeTheFixedPoint() public {
        _lend0(400_000e18);
        _borrow(true, borrower0, 40_000e18, 8);
        _borrow(true, borrower0, 40_000e18, 14);
        _borrow(true, borrower0, 40_000e18, 20);
        _borrow(true, borrower0, 40_000e18, 26);
        _borrow(true, borrower0, 40_000e18, 32);
        _borrow(false, borrower1, 20_000e18, 8);
        _borrow(false, borrower1, 20_000e18, 14);
        (uint256 loans0, uint256 loans1) = LiveLoans.count(views);
        assertEq(loans0, 5, "arrangement: the token0 ladder is short");
        assertEq(loans1, 2, "arrangement: the token1 ladder is short");
        vm.warp(vm.getBlockTimestamp() + 730 days);
        pair.updateState();

        // arrangement, probed on a snapshot with the single-pass keeper: the token1 side drains in pass one and the
        // token0 side still holds work after two passes, so the door's loop takes a third pass with the token1 side
        // idle — the geometry the resume-point carry exists for
        uint256 snap = vm.snapshotState();
        pair.liquidate(type(uint256).max);
        (uint256 afterOne0, uint256 afterOne1) = LiveLoans.count(views);
        pair.liquidate(type(uint256).max);
        (uint256 afterTwo0,) = LiveLoans.count(views);
        vm.revertToState(snap);
        assertEq(afterOne1, 0, "arrangement: the token1 side did not drain in one pass");
        assertGt(afterOne0, 0, "arrangement: the token0 side drained in one pass, no re-based pass is needed");

        (uint256 previewed0, uint256 previewed1) = views.previewReserves();
        pair.distributeProtocolFees();
        (uint256 committed0, uint256 committed1) = views.getReserves();
        (uint256 settled0,) = LiveLoans.count(views);

        assertLt(settled0, afterTwo0, "arrangement: two passes already reach the fixed point, no third pass runs");
        assertEq(previewed0, committed0, "previewReserves disagrees with the same-block committed reserve0");
        assertEq(previewed1, committed1, "previewReserves disagrees with the same-block committed reserve1");
    }

    function _seasonBothSides(uint256 horizon) internal {
        _borrow(true, borrower0, 40_000e18, 8);
        _borrow(true, borrower0, 40_000e18, 14);
        _borrow(true, borrower0, 40_000e18, 20);
        _borrow(false, borrower1, 20_000e18, 8);
        _borrow(false, borrower1, 20_000e18, 14);
        vm.warp(vm.getBlockTimestamp() + horizon);
        pair.updateState();
    }

    function _borrow(bool isToken0, address who, uint128 amount, int16 margin) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        int24 tick = views.calcTickAtPrice(
            price,
            isToken0 ? views.getInterestMultiplier0() : views.getInterestMultiplier1(),
            views.previewYieldAccumulator(isToken0),
            true
        ) + views.getTickBuffer() + margin;
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: who,
            to: who,
            callbackData: ""
        });
        MockERC20 collateral = isToken0 ? token1 : token0;
        collateral.mint(who, 5_000_000e18);
        vm.startPrank(who);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
        } catch { }
        vm.stopPrank();
    }

    function _lend0(uint128 amount) internal {
        vm.prank(address(factory));
        pair.setLendFactor(true, 50_000);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, amount, address(0));
    }

    function _drainCompletely() internal returns (uint256 drained_) {
        for (uint256 i; i < 16; ++i) {
            uint256 got =
                pair.liquidate(type(uint256).max).liquidatedTicks0 + pair.liquidate(type(uint256).max).liquidatedTicks1;
            if (got == 0) break;
            drained_ += got;
        }
    }

    function _maxRates() internal pure returns (InterestParams memory params_) {
        params_ = InterestParams({
            protocolInterestFeePips: 150_000,
            optimalPointBps: 9000,
            interestRateBaseBps: 100_000,
            interestRateOptimalBps: 0,
            interestRateAddBps: 0
        });
    }
}
