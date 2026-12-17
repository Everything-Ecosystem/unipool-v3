// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_D } from "../../src/libraries/CryptoSwapConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairCollateralFoldEarlyReturnsTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant PENALTY = 1500;
    uint256 internal constant U128 = type(uint128).max;
    int24 internal constant TOKEN0_COLLATERAL_TICK = 2000;
    int24 internal constant TOKEN1_COLLATERAL_TICK = 3500;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    UniPoolFactory internal factory;
    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;

    function setUp() public {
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

    function _open(uint8 decimals0, uint128 amount0, uint128 amount1) internal {
        deployCodeTo("MockERC20Flex.sol:MockERC20Flex", abi.encode("Token0", "T0", decimals0), address(0x1000));
        deployCodeTo("MockERC20Flex.sol:MockERC20Flex", abi.encode("Token1", "T1", uint8(18)), address(0x2000));
        (token0, token1) = (MockERC20Flex(address(0x1000)), MockERC20Flex(address(0x2000)));
        token0.mint(owner, amount0);
        token1.mint(owner, amount1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, amount0, amount1, lp);
        pair = UniPoolPairFillHarness(address(p));
        views = p;
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = views;
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
        token0.mint(borrower, type(uint256).max / 4);
        token1.mint(borrower, type(uint256).max / 4);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _collateralFor(bool isToken0, uint256 amountOut, int24 tick) internal view returns (uint256 collateral_) {
        (,,,, uint64 precision0, uint64 precision1) = views.getCurveParams();
        uint256 multiplier = isToken0 ? views.getInterestMultiplier0() : views.getInterestMultiplier1();
        uint256 price = views.calcPriceAtTick(tick, multiplier, views.previewYieldAccumulator(isToken0), true);
        (uint256 precisionBorrowed, uint256 precisionCollateral) =
            isToken0 ? (precision0, precision1) : (precision1, precision0);
        collateral_ =
            ((BPS + PENALTY) * amountOut * precisionBorrowed).fullMulDivUp(price, BPS * WAD * precisionCollateral);
    }

    function _params(bool isToken0, uint256 amountOut, int24 tick) internal view returns (BorrowParams memory p_) {
        p_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amountOut), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _borrow(bool isToken0, uint256 amountOut, int24 tick) internal {
        vm.prank(borrower);
        pair.borrow(_params(isToken0, amountOut, tick));
    }

    function _expectFoldRefused(bool isToken0, uint256 amountOut, int24 tick) internal {
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.borrow(_params(isToken0, amountOut, tick));
    }

    function _largestToken1CollateralBorrowWithin(uint256 room) internal view returns (uint256 amountOut_) {
        (uint256 lo, uint256 hi) = (0, 1e24);
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (_collateralFor(true, mid, TOKEN1_COLLATERAL_TICK) <= room) lo = mid;
            else hi = mid;
        }
        amountOut_ = lo;
    }

    function test_borrow_token1CollateralSumPastUint128IsRefusedAtASubWadScale() public {
        _open(18, 9e30, 3.4e36);
        pair.updateState();
        (,, uint256 priceScale,,,) = views.getCurveParams();
        assertLt(priceScale, 3e12, "arrangement: token1 is priced far below WAD");
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        uint256 room = U128 - l1.pricingReserve - l1.collateralBalance;
        uint256 a = _largestToken1CollateralBorrowWithin(room);
        uint256 past =
            uint256(l1.pricingReserve) + l1.collateralBalance + _collateralFor(true, a + 1, TOKEN1_COLLATERAL_TICK);
        assertGt(past, U128, "one more wei borrowed pushes the token1 sum past uint128");
        assertLe(
            past,
            (MAX_D - uint256(l0.pricingReserve) - l0.collateralBalance) * WAD / priceScale,
            "while the value bound alone would still admit it"
        );

        _expectFoldRefused(true, a + 1, TOKEN1_COLLATERAL_TICK);

        _borrow(true, a, TOKEN1_COLLATERAL_TICK);
        Ledger memory after1 = pair.ledger1();
        assertEq(
            after1.collateralBalance,
            l1.collateralBalance + _collateralFor(true, a, TOKEN1_COLLATERAL_TICK),
            "the escrow grew by the loan's collateral"
        );
        assertLe(uint256(after1.pricingReserve) + after1.collateralBalance, U128, "the token1 sum fits uint128");
    }

    function test_borrow_token0CollateralFoldAlonePastMaxDIsRefused() public {
        _open(18, 2e32, 2e32);
        pair.updateState();
        uint256 a = uint256(8.5e32).fullMulDiv(BPS * WAD, (BPS + PENALTY) * _priceAt(false));
        uint256 collateral = _collateralFor(false, a, TOKEN0_COLLATERAL_TICK);
        assertGt(uint256(pair.ledger0().pricingReserve) + collateral, MAX_D, "the token0 fold alone passes MAX_D");
        _expectFoldRefused(false, a, TOKEN0_COLLATERAL_TICK);

        uint256 small = uint256(4e32).fullMulDiv(BPS * WAD, (BPS + PENALTY) * _priceAt(false));
        _borrow(false, small, TOKEN0_COLLATERAL_TICK);
        assertEq(
            pair.ledger0().collateralBalance,
            _collateralFor(false, small, TOKEN0_COLLATERAL_TICK),
            "a token0 fold inside the bound is booked"
        );
    }

    function test_borrow_token0CollateralFoldPastMaxDIsRefusedOnASixDecimalToken0() public {
        _open(6, 2e20, 2e32);
        pair.updateState();
        (,,,, uint64 precision0,) = views.getCurveParams();
        assertEq(precision0, 1e12, "arrangement: token0 has six decimals");
        uint256 a = uint256(8.5e20 * 1e12).fullMulDiv(BPS * WAD, (BPS + PENALTY) * _priceAt(false));
        uint256 collateral = _collateralFor(false, a, TOKEN0_COLLATERAL_TICK);
        assertGt(
            (uint256(pair.ledger0().pricingReserve) + collateral) * precision0,
            MAX_D,
            "the token0 fold alone passes MAX_D once scaled by its precision"
        );
        assertLt(uint256(pair.ledger0().pricingReserve) + collateral, MAX_D, "though its raw sum is far under it");
        _expectFoldRefused(false, a, TOKEN0_COLLATERAL_TICK);

        uint256 small = uint256(4e20 * 1e12).fullMulDiv(BPS * WAD, (BPS + PENALTY) * _priceAt(false));
        _borrow(false, small, TOKEN0_COLLATERAL_TICK);
        assertEq(
            pair.ledger0().collateralBalance,
            _collateralFor(false, small, TOKEN0_COLLATERAL_TICK),
            "a token0 fold inside the bound is booked"
        );
    }

    function _priceAt(bool isToken0) internal view returns (uint256 price_) {
        uint256 multiplier = isToken0 ? views.getInterestMultiplier0() : views.getInterestMultiplier1();
        price_ = views.calcPriceAtTick(
            isToken0 ? TOKEN1_COLLATERAL_TICK : TOKEN0_COLLATERAL_TICK,
            multiplier,
            views.previewYieldAccumulator(isToken0),
            true
        );
    }
}
