// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowMultipleParams, BorrowParams, LoanParams, PairToken, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { PIPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../src/libraries/UniPoolPairTicks.sol";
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
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

contract MarginalSpotProbe {
    function spot(uint256 ann, uint256 gamma, uint256 reserve0, uint256 reserve1, uint256 priceScale, bool roundUp)
        external
        pure
        returns (uint256 spot_)
    {
        uint256 x1 = reserve1 * priceScale / 1e18;
        uint256 d = CryptoSwapMath._getD(ann, gamma, reserve0, x1);
        uint256 scaled = CryptoSwapMath._getP(ann, gamma, reserve0, x1, d) * priceScale;
        spot_ = roundUp ? (scaled + 1e18 - 1) / 1e18 : scaled / 1e18;
    }

    function tickAtPrice(uint256 price, uint256 multiplier) external pure returns (int24) {
        return Ticks._calcTickAtPrice(price, multiplier, RAY, true, OnePercentGrid.GRID);
    }
}

contract UniPoolPairBandSubLatticeSpotTest is Test {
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
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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

        token1.mint(taker, 1e38);
        vm.prank(taker);
        token1.approve(address(pair), type(uint256).max);
        token1.mint(borrower, 1e38);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
    }

    function _spot(bool roundUp) internal view returns (uint256 spot_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,,,) = pair.getCurveParams();
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        spot_ = probe.spot(ann, gamma, reserve0, reserve1, priceScale, roundUp);
    }

    function _sellDown(uint256 stopBelowSpot) internal returns (uint256 lowestSpot_) {
        lowestSpot_ = type(uint256).max;
        for (uint256 i; i < 400; ++i) {
            if (lowestSpot_ < stopBelowSpot) return lowestSpot_;
            (, uint256 reserve1) = pair.getReserves();
            vm.warp(vm.getBlockTimestamp() + 121);
            vm.prank(taker);
            try pair.swap(
                SwapParams({
                    amountIn: uint128(reserve1 * 200 / 10_000),
                    amountOut: 0,
                    isToken0Out: true,
                    to: taker,
                    callBackData: ""
                })
            ) { }
            catch (bytes memory reason) {
                assertGt(i, 0, "fixture: the first sell was refused");
                assertEq(
                    bytes4(reason),
                    IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector,
                    "fixture: the sell-down ended on something other than the curve's ratio edge"
                );
                return lowestSpot_;
            }
            uint256 spot = _spot(false);
            (uint256 priceOracle, uint256 lastPrices,,,) = pair.getOracleState();
            (,, uint256 priceScale,,,) = pair.getCurveParams();
            assertGe(spot, 1, "the committed spot floored to zero");
            assertGe(lastPrices, 1, "the repeg oracle's hold floored to zero");
            assertGe(priceOracle, 1, "the repeg oracle decayed to zero");
            assertGe(priceScale, Constants.MIN_PRICE_SCALE, "the repeg walked the scale below its floor");
            if (spot < lowestSpot_) lowestSpot_ = spot;
        }
        revert("fixture: the curve never refused a sell");
    }

    function test_swap_sellDownToRatioEdgeKeepsSpotAndRepegOracleNonzero() public {
        assertLt(_sellDown(0), 20, "fixture: the sell-down never reached the lattice's bottom decade");
    }

    function test_borrow_tokenZeroDoorPricesAtBottomDecadeSpot() public {
        assertLt(_sellDown(20), 20, "fixture: the sell-down never reached the lattice's bottom decade");

        vm.warp(vm.getBlockTimestamp() + 121);
        pair.updateState();
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        assertGe(priceSell, 1, "priceSell left the lattice");
        assertGe(priceBuy, priceSell, "the band inverted");

        uint256 spotUp = _spot(true);
        uint256 anchor = priceSell < spotUp ? priceSell : spotUp;
        int24 currentTick = probe.tickAtPrice(WAD * WAD / anchor, pair.getInterestMultiplier0());
        uint256 amount;
        int24 tick;
        for (int24 t = currentTick + 5; t < currentTick + 200; ++t) {
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(t, true);
            uint256 cap = onTick < inRange ? onTick : inRange;
            if (cap >= 1e15) {
                (amount, tick) = (cap, t);
                break;
            }
        }
        assertGt(amount, 0, "no token0 capacity found above the threshold");

        uint256 balanceBefore = token0.balanceOf(borrower);
        vm.prank(borrower);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        assertEq(token0.balanceOf(borrower) - balanceBefore, amount, "the token0 loan did not pay out");
    }

    function test_borrow_tokenZeroRefusesATickOnlyTheRoundUpLiveSpotAdmits() public {
        (, int24 roundUpTick) = _sinkLiveSpotBelowBand();
        BorrowParams memory params = _tokenZeroBorrow(1e15, roundUpTick + pair.getTickBuffer() + 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.borrow(params);
    }

    function test_borrowMultiple_tokenZeroRefusesATickOnlyTheRoundUpLiveSpotAdmits() public {
        (, int24 roundUpTick) = _sinkLiveSpotBelowBand();
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = _tokenZeroBorrow(1e15, roundUpTick + pair.getTickBuffer() + 1).loanParams;
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
        pair.borrow(params);
    }

    function test_getAvailableBorrow_tokenZeroZeroesTheTicksOnlyTheRoundUpLiveSpotOpens() public {
        (int24 strictTick, int24 roundUpTick) = _sinkLiveSpotBelowBand();
        int16 buffer = pair.getTickBuffer();
        for (int24 t = roundUpTick + buffer + 1; t <= strictTick + buffer; ++t) {
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(t, true);
            assertEq(onTick, 0, "a tick inside the strict frontier reads borrowable on the tick");
            assertEq(inRange, 0, "a tick inside the strict frontier reads borrowable in the range");
        }
    }

    function test_borrow_tokenZeroChargesTheLoanFeeOnTheRoundDownLiveSpot() public {
        uint24 feePips = 1000;
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: pair, isToken0: true });
        factory.setProtocolLoanFeePips(feePips, tokens);
        (int24 strictTick,) = _sinkLiveSpotBelowBand();
        uint256 strictPrice = FixedPointMathLib.fullMulDivUp(WAD, WAD, _spot(false));

        uint256 amount;
        int24 tick;
        for (int24 t = strictTick + pair.getTickBuffer() + 1; t < strictTick + 200; ++t) {
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(t, true);
            uint256 cap = onTick < inRange ? onTick : inRange;
            if (cap >= 1e15) {
                (amount, tick) = (cap, t);
                break;
            }
        }
        assertGt(amount, 0, "no token0 capacity found above the strict frontier");

        (, uint256 feesBefore) = pair.getAccumulatedProtocolFees();
        uint256 balanceBefore = token1.balanceOf(borrower);
        BorrowParams memory params = _tokenZeroBorrow(uint128(amount), tick);
        vm.prank(borrower);
        (, uint128 collateral) = pair.borrowTracked(params);
        (, uint256 feesAfter) = pair.getAccumulatedProtocolFees();
        assertEq(feesAfter - feesBefore, FixedPointMathLib.fullMulDiv(amount * feePips, strictPrice, PIPS * WAD));
        assertEq(
            balanceBefore - token1.balanceOf(borrower) - collateral,
            FixedPointMathLib.fullMulDivUp(amount * feePips, strictPrice, PIPS * WAD)
        );
    }

    function _sinkLiveSpotBelowBand() internal returns (int24 strictTick_, int24 roundUpTick_) {
        _sellDown(40);
        vm.warp(vm.getBlockTimestamp() + 121);
        pair.updateState();
        (, uint256 priceSell) = pair.getPriceBand();
        for (uint256 i; i < 20 && _spot(true) >= priceSell; ++i) {
            (, uint256 reserve1) = pair.getReserves();
            vm.prank(taker);
            pair.swap(
                SwapParams({
                    amountIn: uint128(reserve1 * 100 / 10_000),
                    amountOut: 0,
                    isToken0Out: true,
                    to: taker,
                    callBackData: ""
                })
            );
        }
        (, uint256 priceSellAfter) = pair.getPriceBand();
        assertEq(priceSellAfter, priceSell, "fixture: a same-block swap moved the band");
        uint256 spotDown = _spot(false);
        uint256 spotUp = _spot(true);
        assertEq(spotUp, spotDown + 1, "fixture: the live spot sits on the lattice");
        assertLt(spotUp, priceSell, "fixture: the live spot does not bind below the band");
        uint256 multiplier = pair.getInterestMultiplier0();
        strictTick_ = probe.tickAtPrice(FixedPointMathLib.fullMulDivUp(WAD, WAD, spotDown), multiplier);
        roundUpTick_ = probe.tickAtPrice(FixedPointMathLib.fullMulDivUp(WAD, WAD, spotUp), multiplier);
        assertLt(roundUpTick_, strictTick_, "fixture: both roundings price the same tick");
    }

    function _tokenZeroBorrow(uint128 amount, int24 tick) internal view returns (BorrowParams memory params_) {
        params_ = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }
}
