// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LiquidationResult, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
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
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairGateDecimalMatrixTest is Test {
    struct Layout {
        IUniPoolPair pair;
        DecimalMockERC20 token0;
        DecimalMockERC20 token1;
        uint8 dec0;
        uint8 dec1;
    }

    struct Outcome {
        LiquidationResult result;
        uint256 preview0;
        uint256 preview1;
        uint256 reserve0;
        uint256 reserve1;
        bool deepAlive;
        uint256 smallAlive;
    }

    struct Ladder {
        IUniPoolPair pair;
        bool isToken0;
        uint256 unit;
        LoanId[] small;
        LoanId deep;
        int24 deepTick;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0110);

    uint256 internal constant SMALL_TICKS = 4;
    uint256 internal constant PARKING_CASH = 10;
    uint256 internal constant SETTLING_CASH0 = 400_000;
    uint256 internal constant SETTLING_CASH1 = 200_000;

    UniPoolFactory internal factory;

    function setUp() public {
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
    }

    function _deployPair(uint8 dec0, uint8 dec1) internal returns (Layout memory l_) {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (l_.token0, l_.token1) = address(a) < address(b) ? (a, b) : (b, a);
        (l_.dec0, l_.dec1) = (dec0, dec1);
        l_.token0.setDecimals(dec0);
        l_.token1.setDecimals(dec1);
        uint128 genesis0 = uint128(2_000_000 * 10 ** dec0);
        uint128 genesis1 = uint128(1_000_000 * 10 ** dec1);
        l_.token0.mint(owner, genesis0);
        l_.token1.mint(owner, genesis1);
        l_.token0.approve(address(factory), type(uint256).max);
        l_.token1.approve(address(factory), type(uint256).max);
        (l_.pair,) = createOpenPairWithConfig(
            factory,
            address(l_.token0),
            address(l_.token1),
            10_000,
            genesis0,
            genesis1,
            lp,
            unguardedPairCreationConfig()
        );
        l_.token0.mint(trader, 1e40);
        l_.token1.mint(trader, 1e40);
        vm.startPrank(trader);
        l_.token0.approve(address(l_.pair), type(uint256).max);
        l_.token1.approve(address(l_.pair), type(uint256).max);
        vm.stopPrank();
    }

    function _borrowTick(IUniPoolPair pair, bool isToken0) internal view returns (int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        tick_ = isToken0
            ? pair.calcTickAtPrice(WAD * WAD / priceSell, pair.getInterestMultiplier0(), RAY, true)
            : pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
    }

    function _decimals() internal pure returns (uint8[2][5] memory decimals_) {
        decimals_ = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
    }

    function _loanWhole(bool isToken0) internal pure returns (uint256 whole_) {
        whole_ = isToken0 ? 200_000 : 100_000;
    }

    function _roomy(IUniPoolPair pair) internal {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
    }

    function _liquidationTick(IUniPoolPair pair, bool isToken0) internal view returns (int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        tick_ = isToken0
            ? pair.calcTickAtPrice(WAD * WAD / priceBuy, pair.getInterestMultiplier0(), RAY, false)
            : pair.calcTickAtPrice(priceSell, pair.getInterestMultiplier1(), RAY, false);
    }

    function _borrow(IUniPoolPair pair, bool isToken0, uint256 amount, int24 tick) internal returns (LoanId id_) {
        vm.prank(trader);
        (id_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: trader,
                to: trader,
                callbackData: ""
            })
        );
    }

    function _drainCashTo(IUniPoolPair pair, bool isToken0, uint256 loans, uint256 cash) internal {
        (uint256 r0, uint256 r1) = pair.getReserves();
        uint128 amountOut = uint128((isToken0 ? r0 : r1) - loans - cash);
        (uint128 amountIn,) = pair.quoteAmountIn(isToken0, amountOut);
        vm.prank(trader);
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: amountOut, isToken0Out: isToken0, to: trader, callBackData: ""
            })
        );
    }

    function _seedLadder(uint8 dec0, uint8 dec1, bool isToken0, uint256 cashWhole)
        internal
        returns (Ladder memory ladder_)
    {
        ladder_.pair = _deployPair(dec0, dec1).pair;
        ladder_.isToken0 = isToken0;
        ladder_.unit = 10 ** (isToken0 ? dec0 : dec1);
        _roomy(ladder_.pair);
        uint256 loan = _loanWhole(isToken0) * ladder_.unit;
        int24 base = _borrowTick(ladder_.pair, isToken0) + ladder_.pair.getTickBuffer();
        ladder_.small = new LoanId[](SMALL_TICKS);
        for (uint256 j; j < SMALL_TICKS; ++j) {
            ladder_.small[j] = _borrow(ladder_.pair, isToken0, loan, base + int24(int256(j + 1)));
        }
        ladder_.deepTick = base + int24(int256(SMALL_TICKS + 1));
        ladder_.deep = _borrow(ladder_.pair, isToken0, loan, ladder_.deepTick);
        _drainCashTo(ladder_.pair, isToken0, (SMALL_TICKS + 1) * loan, cashWhole * ladder_.unit);
    }

    function _carryTheBandPastTheDeepTick(Ladder memory ladder) internal {
        for (uint256 k; k < 8 && _liquidationTick(ladder.pair, ladder.isToken0) < ladder.deepTick; ++k) {
            vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);
            ladder.pair.updateState();
        }
        assertGe(
            _liquidationTick(ladder.pair, ladder.isToken0),
            ladder.deepTick,
            "the band carried the threshold past the deep tick"
        );
    }

    function _run(uint8 dec0, uint8 dec1, bool isToken0, uint256 cashWhole) internal returns (Outcome memory o_) {
        Ladder memory ladder = _seedLadder(dec0, dec1, isToken0, cashWhole);
        _carryTheBandPastTheDeepTick(ladder);
        (o_.preview0, o_.preview1) = ladder.pair.previewReserves();
        o_.result = ladder.pair.liquidate(type(uint256).max);
        (o_.reserve0, o_.reserve1) = ladder.pair.getReserves();
        o_.deepAlive = ladder.pair.getIsLoanActive(ladder.deep);
        for (uint256 j; j < SMALL_TICKS; ++j) {
            if (ladder.pair.getIsLoanActive(ladder.small[j])) ++o_.smallAlive;
        }
    }

    function _scale(uint256 raw, uint8 dec) internal pure returns (uint256 value_) {
        value_ = raw * 10 ** (18 - dec);
    }

    function _label(uint8 dec0, uint8 dec1, string memory what) internal pure returns (string memory label_) {
        label_ = string.concat(vm.toString(dec0), "/", vm.toString(dec1), ": ", what);
    }

    function _assertPreviewMatches(Outcome memory o, uint8 dec0, uint8 dec1) internal pure {
        assertEq(o.preview0, o.reserve0, _label(dec0, dec1, "previewReserves announced the token0 reserve"));
        assertEq(o.preview1, o.reserve1, _label(dec0, dec1, "previewReserves announced the token1 reserve"));
    }

    function _assertParkedResult(LiquidationResult memory r, bool isToken0, uint8 dec0, uint8 dec1) internal pure {
        assertEq(
            isToken0 ? r.liquidatedTicks0 : r.liquidatedTicks1,
            SMALL_TICKS,
            _label(dec0, dec1, "the ticks below the deep one settle")
        );
        assertEq(isToken0 ? r.liquidatedTicks1 : r.liquidatedTicks0, 0, _label(dec0, dec1, "the other side idles"));
        assertTrue(isToken0 ? r.parked0 : r.parked1, _label(dec0, dec1, "the gate parks the deep tick"));
        assertFalse(isToken0 ? r.parked1 : r.parked0, _label(dec0, dec1, "the other side does not park"));
        assertEq(
            _scale(isToken0 ? r.totalAmount0 : r.totalAmount1, isToken0 ? dec0 : dec1),
            SMALL_TICKS * _loanWhole(isToken0) * 1e18,
            _label(dec0, dec1, "the settled principal on the value axis")
        );
    }

    function _assertLayoutParks(bool isToken0, uint8 dec0, uint8 dec1) internal returns (uint256 collateralSide_) {
        uint256 snap = vm.snapshotState();
        Outcome memory o = _run(dec0, dec1, isToken0, PARKING_CASH);
        vm.revertToState(snap);
        _assertParkedResult(o.result, isToken0, dec0, dec1);
        assertTrue(o.deepAlive, _label(dec0, dec1, "the deep loan survives the pass"));
        assertEq(o.smallAlive, 0, _label(dec0, dec1, "every loan below the deep tick is closed"));
        uint256 borrowedSide = isToken0 ? _scale(o.reserve0, dec0) : _scale(o.reserve1, dec1);
        assertGe(
            borrowedSide,
            _loanWhole(isToken0) * 1e18,
            _label(dec0, dec1, "the reserve still covers the deep principal: the domain stage refused it")
        );
        _assertPreviewMatches(o, dec0, dec1);
        collateralSide_ = isToken0 ? _scale(o.reserve1, dec1) : _scale(o.reserve0, dec0);
    }

    function _assertDeepTickParks(bool isToken0) internal {
        uint8[2][5] memory d = _decimals();
        uint256 collateralSide18;
        for (uint256 i; i < d.length; ++i) {
            uint256 collateralSide = _assertLayoutParks(isToken0, d[i][0], d[i][1]);
            if (i == 0) collateralSide18 = collateralSide;
            assertApproxEqRel(
                collateralSide,
                collateralSide18,
                1e9,
                _label(d[i][0], d[i][1], "the collateral-side reserve agrees with 18/18 on the value axis")
            );
        }
    }

    function _assertLayoutSettles(bool isToken0, uint8 dec0, uint8 dec1) internal {
        uint256 snap = vm.snapshotState();
        Outcome memory o = _run(dec0, dec1, isToken0, isToken0 ? SETTLING_CASH0 : SETTLING_CASH1);
        vm.revertToState(snap);
        LiquidationResult memory r = o.result;
        assertEq(
            isToken0 ? r.liquidatedTicks0 : r.liquidatedTicks1,
            SMALL_TICKS + 1,
            _label(dec0, dec1, "every due tick settles")
        );
        assertEq(isToken0 ? r.liquidatedTicks1 : r.liquidatedTicks0, 0, _label(dec0, dec1, "the other side idles"));
        assertFalse(r.parked0 || r.parked1, _label(dec0, dec1, "nothing parks"));
        assertFalse(o.deepAlive, _label(dec0, dec1, "the deep loan is closed"));
        assertEq(o.smallAlive, 0, _label(dec0, dec1, "every loan below the deep tick is closed"));
        _assertPreviewMatches(o, dec0, dec1);
    }

    function _assertDeepTickSettles(bool isToken0) internal {
        uint8[2][5] memory d = _decimals();
        for (uint256 i; i < d.length; ++i) {
            _assertLayoutSettles(isToken0, d[i][0], d[i][1]);
        }
    }

    function test_liquidate_domainGateParksTheSameDeepToken0TickOnEveryDecimalLayout() public {
        _assertDeepTickParks(true);
    }

    function test_liquidate_domainGateParksTheSameDeepToken1TickOnEveryDecimalLayout() public {
        _assertDeepTickParks(false);
    }

    function test_liquidate_deepToken0TickSettlesOnEveryDecimalLayoutWhenTheCashKeepsTheCurveInDomain() public {
        _assertDeepTickSettles(true);
    }

    function test_liquidate_deepToken1TickSettlesOnEveryDecimalLayoutWhenTheCashKeepsTheCurveInDomain() public {
        _assertDeepTickSettles(false);
    }
}
