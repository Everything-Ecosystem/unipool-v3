// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, InterestParams, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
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
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairSwapCollateralFoldRisingTest is Test {
    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant PENALTY = 1500;
    uint128 internal constant GENESIS = 2e32;
    uint128 internal constant SWAP_IN = 1.5e32;
    int16 internal constant LIQ_TICK = 2000;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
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
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS, GENESIS, lp);
        pair = UniPoolPairFillHarness(address(p));
        vm.prank(address(factory));
        pair.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            false
        );

        token0.mint(borrower, type(uint256).max / 2);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
    }

    function _borrowToken1ForCollateral(uint256 targetCollateral) internal {
        pair.updateState();
        IUniPoolPair views = IUniPoolPair(address(pair));
        uint256 priceWad = views.calcPriceAtTick(
            LIQ_TICK, views.getInterestMultiplier1(), views.previewYieldAccumulator(false), true
        );
        uint128 amountOut = uint128((targetCollateral * BPS * WAD) / ((BPS + PENALTY) * priceWad));

        vm.prank(borrower);
        pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: LIQ_TICK, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }

    function _foldedValueSum() internal view returns (uint256 sum_) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        sum_ = uint256(l0.pricingReserve) + l0.collateralBalance + uint256(l1.pricingReserve) + l1.collateralBalance;
    }

    function _assertToken0CollateralNearTheBound() internal view {
        assertGt(pair.ledger0().collateralBalance, 5.8e32, "setup: the collateral sits on the token0 (in) side");
        assertEq(pair.ledger1().collateralBalance, 0, "setup: no collateral on the token1 (out) side");
        assertLe(_foldedValueSum(), MAX_D, "setup: the committed fold is inside the domain");
    }

    function test_swap_revertsWhenCollateralFoldWouldLeaveDomain_token1Out() public {
        _borrowToken1ForCollateral(5.9e32);
        _assertToken0CollateralNearTheBound();
        uint256 foldBefore = _foldedValueSum();

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        pair.swap(SwapParams({ amountIn: SWAP_IN, amountOut: 0, isToken0Out: false, to: borrower, callBackData: "" }));

        assertEq(_foldedValueSum(), foldBefore, "the refused swap left the folded balances unchanged");
    }

    function test_quoteAmountOut_refusesTheSwapTheCollateralFoldRejects_token1Out() public {
        _borrowToken1ForCollateral(5.9e32);
        _assertToken0CollateralNearTheBound();

        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector);
        IUniPoolPair(address(pair)).quoteAmountOut(false, SWAP_IN);
    }
}
