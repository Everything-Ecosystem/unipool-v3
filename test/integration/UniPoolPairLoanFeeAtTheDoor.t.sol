// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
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
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairLoanFeeAtTheDoorTest is Test {
    struct Opened {
        uint128 collateral;
        uint256 fee;
        uint256 booked;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);
    address internal recipient = address(0xCAFE);

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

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

    function test_borrow_token1LoanAtTheMaximumRateChargesTheFeeItPulls() public {
        _deployPair(18, 18, 2_000_000, 1_000_000);
        uint128 amount = 1000e18;
        BorrowParams memory params = _token1Loan(amount);

        uint256 snap = vm.snapshotState();
        _setLoanFeePips(false, 1000);
        uint256 tenthPercentFee = _open(params).fee;
        vm.revertToState(snap);

        _setLoanFeePips(false, FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS);
        (uint256 priceBuy,) = pair.getPriceBand();
        Opened memory opened = _open(params);

        assertLe(opened.booked, opened.fee, "the pot books at most the charged fee");
        assertLe(opened.fee - opened.booked, 1, "the pot books the charged fee less at most one wei");
        assertEq(token1.balanceOf(recipient), amount, "the principal reaches the recipient");
        assertLe(opened.fee, 100 * tenthPercentFee, "the 10% fee is at most 100 times the 0.1% fee");
        assertGe(opened.fee + 99, 100 * tenthPercentFee, "and under 100 wei less, both rounded up");
        assertGe(opened.fee, amount * priceBuy / (10 * WAD), "10% of the loan at no less than the band's buy anchor");
    }

    function test_borrow_aFeeUnderOneRawUnitOfSixDecimalCollateralChargesOneWei() public {
        _deployPair(18, 6, 2_000_000, 1_000_000);
        BorrowParams memory params = _token0Loan(1e18);

        uint256 snap = vm.snapshotState();
        _setLoanFeePips(true, 0);
        Opened memory free = _open(params);
        vm.revertToState(snap);

        _setLoanFeePips(true, 1);
        Opened memory opened = _open(params);

        assertEq(free.fee, 0, "a zero rate charges nothing");
        assertEq(opened.fee, 1, "one pip of this loan is half a raw collateral unit and charges one wei");
        assertEq(opened.collateral, free.collateral, "the rate leaves the collateral alone");
        assertEq(opened.booked, 0, "the pot books none of a fee under one raw unit");
    }

    function _open(BorrowParams memory params) internal returns (Opened memory opened_) {
        DecimalMockERC20 collateralToken = params.isToken0 ? token1 : token0;
        (uint256 pot0Before, uint256 pot1Before) = pair.getAccumulatedProtocolFees();
        uint256 balanceBefore = collateralToken.balanceOf(borrower);
        vm.prank(borrower);
        (, opened_.collateral) = pair.borrowTracked(params);
        (uint256 pot0After, uint256 pot1After) = pair.getAccumulatedProtocolFees();
        opened_.booked = params.isToken0 ? pot1After - pot1Before : pot0After - pot0Before;
        opened_.fee = balanceBefore - collateralToken.balanceOf(borrower) - opened_.collateral;
    }

    function _setLoanFeePips(bool isToken0, uint24 pips) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: pair, isToken0: isToken0 });
        factory.setProtocolLoanFeePips(pips, tokens);
    }

    function _token1Loan(uint128 amount) internal returns (BorrowParams memory params_) {
        pair.updateState();
        (uint256 priceBuy,) = pair.getPriceBand();
        int24 liquidationTick = pair.calcTickAtPrice(
            priceBuy, pair.getInterestMultiplier1(), pair.previewYieldAccumulator(false), true
        ) + pair.getTickBuffer() + 10;
        params_ = _params(false, amount, liquidationTick);
    }

    function _token0Loan(uint128 amount) internal returns (BorrowParams memory params_) {
        pair.updateState();
        (, uint256 priceSell) = pair.getPriceBand();
        int24 liquidationTick = pair.calcTickAtPrice(
            WAD * WAD / priceSell, pair.getInterestMultiplier0(), pair.previewYieldAccumulator(true), true
        ) + pair.getTickBuffer() + 10;
        params_ = _params(true, amount, liquidationTick);
    }

    function _params(bool isToken0, uint128 amount, int24 liquidationTick)
        internal
        view
        returns (BorrowParams memory params_)
    {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: recipient,
            callbackData: ""
        });
    }

    function _deployPair(uint8 dec0, uint8 dec1, uint256 whole0, uint256 whole1) internal {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);
        uint128 genesis0 = uint128(whole0 * 10 ** dec0);
        uint128 genesis1 = uint128(whole1 * 10 ** dec1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);

        token0.mint(borrower, 1e36);
        token1.mint(borrower, 1e36);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }
}
