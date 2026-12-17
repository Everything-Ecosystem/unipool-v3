// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_SCALED_DEBT } from "../../src/libraries/UniPoolConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MarginalSpotProbe } from "./UniPoolPairBandSubLatticeSpot.t.sol";
import { MockCapacityModelUnlimited } from "./UniPoolPairCapacityModel.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import {
    LiquidationEntryBasisHarness,
    deployLiquidationEntryBasisHarness
} from "./UniPoolPairLiquidationEntryBasis.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using LoanBook for LiquidationEntryBasisHarness;

function deployGuardFactory(address owner, address beaconImpl, address feeCollector) returns (UniPoolFactory factory_) {
    UpgradeableBeacon beacon = deployUpgradeableBeacon(beaconImpl, owner);
    UniPoolFactory fi = deployUniPoolFactory();
    factory_ = UniPoolFactory(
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
}

contract UniPoolPairBorrowGuardToken1DustFloorTest is UniPoolPairFillFixture {
    function _token1DustParams(uint128 amount) internal returns (BorrowParams memory bp_) {
        bp_ = _token1BorrowParams(borrower, amount, 1);
    }

    function test_borrow_token1RevertsOneWeiUnderTheSideMinimumAndOpensAtIt() public {
        (, uint128 minTokenAmount1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertGt(minTokenAmount1, 1, "the dust floor must be live for this to bite");
        token0.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);

        BorrowParams memory under = _token1DustParams(minTokenAmount1 - 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
        pair.borrow(under);

        BorrowParams memory at = _token1DustParams(minTokenAmount1);
        vm.prank(borrower);
        (LoanId id,) = pair.borrowTracked(at);
        assertEq(IUniPoolPair(address(pair)).getLoan(id).amount, minTokenAmount1, "the side minimum opens");
    }

    function test_borrowMultiple_token1RevertsOneWeiUnderTheSideMinimumAndOpensAtIt() public {
        (, uint128 minTokenAmount1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        token0.mint(borrower, 1_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);

        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = _token1DustParams(minTokenAmount1).loanParams;
        loans[1] = _token1DustParams(minTokenAmount1 - 1).loanParams;
        BorrowMultipleParams memory batch = BorrowMultipleParams({
            isToken0: false, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector);
        pair.borrow(batch);

        loans[1].amountOut = minTokenAmount1;
        vm.prank(borrower);
        (, uint128 collateral) = pair.borrowTracked(batch);
        assertGt(collateral, 0, "a batch at the side minimum opens");
    }
}

contract UniPoolPairBorrowGuardToken1ScaledDebtFloorTest is Test {
    uint256 constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);

    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    UniPoolFactory internal factory;
    LiquidationEntryBasisHarness internal pair;

    function setUp() public {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        factory = deployGuardFactory(owner, address(deployLiquidationEntryBasisHarness()), feeCollector);
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(18);
        token1.setDecimals(6);
        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e6);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e6, lp);
        pair = LiquidationEntryBasisHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);

        token0.mint(borrower, 1_000_000e18);
        token1.mint(borrower, 1_000_000e6);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _token1Params(uint128 amount, int16 extraTicks) internal returns (BorrowParams memory bp_) {
        pair.updateState();
        IUniPoolPair p = IUniPoolPair(address(pair));
        (uint256 priceBuy,) = p.getPriceBand();
        int24 currentTick =
            p.calcTickAtPrice(priceBuy, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true);
        bp_ = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: currentTick + p.getTickBuffer() + extraTicks,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _seasonToken1() internal {
        BorrowParams memory seed = _token1Params(1e6, 1000);
        vm.prank(borrower);
        pair.borrowTracked(seed);
        pair.forceInterestMultiplier(false, 10 * RAY);
    }

    function test_borrow_token1RevertsOneWeiUnderTheMinimumScaledDebt() public {
        _seasonToken1();
        (, uint128 minTokenAmount1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertLe(minTokenAmount1, 9990, "setup: the dust floor would refuse first");
        BorrowParams memory bp = _token1Params(9990, 1000);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.borrow(bp);
    }

    function test_borrow_token1AdmitsTheSmallestPrincipalWhoseCeiledScaledDebtReachesTheFloor() public {
        _seasonToken1();
        BorrowParams memory bp = _token1Params(9991, 1000);
        vm.prank(borrower);
        (LoanId id,) = pair.borrowTracked(bp);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
        assertEq(loan.scaledDebt, MIN_SCALED_DEBT, "a token1 loan whose ceiled slice sits on the floor is admitted");
    }
}

contract UniPoolPairBorrowGuardToken1SpotRoundingTest is Test {
    uint256 internal constant WAD = 1e18;
    uint128 internal constant GEN0 = 20_000e18;
    uint128 internal constant GEN1 = 1e36;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B);
    address internal taker = address(0x7A4E2);

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;
    MarginalSpotProbe internal probe;

    function setUp() public {
        vm.warp(1_700_000_000);
        factory = deployGuardFactory(owner, address(deployUniPoolPair(address(deployUniPoolPairViews()))), feeCollector);
        probe = new MarginalSpotProbe();

        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, GEN0);
        token1.mint(owner, GEN1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, GEN0, GEN1, lp);

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        MockCapacityModelUnlimited unlimitedModel = new MockCapacityModelUnlimited();
        vm.prank(address(factory));
        pair.setCapacityModel(unlimitedModel);

        token1.mint(taker, 1e38);
        token0.mint(taker, 1e30);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        token0.mint(borrower, 1e30);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
    }

    function _spot(bool roundUp) internal view returns (uint256 spot_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,,,) = pair.getCurveParams();
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        spot_ = probe.spot(ann, gamma, reserve0, reserve1, priceScale, roundUp);
    }

    function _sellToken1Down(uint256 stopBelowSpot) internal {
        for (uint256 i; i < 400; ++i) {
            if (_spot(false) < stopBelowSpot) return;
            (, uint256 reserve1) = pair.getReserves();
            vm.warp(vm.getBlockTimestamp() + 121);
            vm.prank(taker);
            pair.swap(
                SwapParams({
                    amountIn: uint128(reserve1 * 200 / 10_000),
                    amountOut: 0,
                    isToken0Out: true,
                    to: taker,
                    callBackData: ""
                })
            );
        }
        revert("fixture: the sell-down never reached the grid's lowest decade");
    }

    function _ticksOfBothRoundings() internal view returns (int24 roundDownTick_, int24 strictTick_) {
        uint256 multiplier = pair.getInterestMultiplier1();
        uint256 yieldAcc = pair.previewYieldAccumulator(false);
        roundDownTick_ = pair.calcTickAtPrice(_spot(false), multiplier, yieldAcc, true);
        strictTick_ = pair.calcTickAtPrice(_spot(true), multiplier, yieldAcc, true);
    }

    function _buyToken1(uint256 bpsOfReserve0) internal {
        (uint256 reserve0,) = pair.getReserves();
        vm.prank(taker);
        pair.swap(
            SwapParams({
                amountIn: uint128(reserve0 * bpsOfReserve0 / 10_000),
                amountOut: 0,
                isToken0Out: false,
                to: taker,
                callBackData: ""
            })
        );
    }

    function _liftLiveSpotAboveBand() internal returns (int24 roundDownTick_, int24 strictTick_) {
        _sellToken1Down(160);
        vm.warp(vm.getBlockTimestamp() + 121);
        pair.updateState();
        (uint256 priceBuy,) = pair.getPriceBand();
        for (uint256 i; i < 20 && _spot(false) <= priceBuy; ++i) {
            _buyToken1(100);
        }
        for (uint256 i; i < 200; ++i) {
            (roundDownTick_, strictTick_) = _ticksOfBothRoundings();
            if (roundDownTick_ < strictTick_) break;
            _buyToken1(5);
        }
        (uint256 priceBuyAfter,) = pair.getPriceBand();
        assertEq(priceBuyAfter, priceBuy, "fixture: a same-block swap moved the band");
        uint256 spotDown = _spot(false);
        assertEq(_spot(true), spotDown + 1, "fixture: the live spot sits on the lattice");
        assertGt(spotDown, priceBuy, "fixture: the live spot does not bind above the band");
        assertGe(spotDown, OnePercentGrid.MIN_PRICE, "fixture: the live spot fell under the grid's lowest price");
        assertLt(spotDown, 2 * OnePercentGrid.MIN_PRICE, "fixture: the live spot left the grid's lowest decade");
        assertLt(roundDownTick_, strictTick_, "fixture: both roundings price the same tick");
    }

    function _token1Borrow(uint128 amount, int24 tick) internal view returns (BorrowParams memory params_) {
        params_ = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function test_borrow_token1RefusesATickOnlyTheRoundDownLiveSpotAdmits() public {
        (int24 roundDownTick, int24 strictTick) = _liftLiveSpotAboveBand();
        int16 buffer = pair.getTickBuffer();
        for (int24 t = roundDownTick + buffer + 1; t <= strictTick + buffer; ++t) {
            BorrowParams memory params = _token1Borrow(1e24, t);
            vm.prank(borrower);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
            pair.borrow(params);
        }

        BorrowParams memory above = _token1Borrow(1e24, strictTick + buffer + 1);
        vm.prank(borrower);
        (LoanId id,) = pair.borrowTracked(above);
        assertEq(pair.getLoan(id).tick, strictTick + buffer + 1, "the first tick above the strict frontier opens");
    }

    function test_borrowMultiple_token1RefusesATickOnlyTheRoundDownLiveSpotAdmits() public {
        (int24 roundDownTick,) = _liftLiveSpotAboveBand();
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = _token1Borrow(1e24, roundDownTick + pair.getTickBuffer() + 1).loanParams;
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: false, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.borrow(params);
    }

    function test_getAvailableBorrow_token1ZeroesTheTicksOnlyTheRoundDownLiveSpotOpens() public {
        (int24 roundDownTick, int24 strictTick) = _liftLiveSpotAboveBand();
        int16 buffer = pair.getTickBuffer();
        for (int24 t = roundDownTick + buffer + 1; t <= strictTick + buffer; ++t) {
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(t, false);
            assertEq(onTick, 0, "a tick inside the strict frontier reads borrowable on the tick");
            assertEq(inRange, 0, "a tick inside the strict frontier reads borrowable in the range");
        }
        (uint256 nextOnTick, uint256 nextInRange) = pair.getAvailableBorrow(strictTick + buffer + 1, false);
        assertGt(nextOnTick, 0, "the first tick past the strict frontier reads nothing on the tick");
        assertGt(nextInRange, 0, "the first tick past the strict frontier reads nothing in the range");
    }
}
