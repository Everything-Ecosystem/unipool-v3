// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowMultipleParams, InterestParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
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
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

/// @title Dedicated coverage for the multi-loan `borrow(BorrowMultipleParams)` entrypoint.
contract UniPoolPairBorrowTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        uint128 genesis0 = 2_000_000e18;
        uint128 genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPair(address(p));
    }

    /// @dev Builds a single-loan `BorrowMultipleParams` for `amountOut` of token0, at a liquidation tick
    /// a few ticks above the current price (mirrors the single-borrow helper used across the other Borrow/Swap tests).
    function _multiBorrowParams(uint128 amountOut) internal returns (BorrowMultipleParams memory) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * 1e18) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 4;

        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] =
            LoanParams({ amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });

        return BorrowMultipleParams({
            isToken0: true, loanParams: loanParams, owner: borrower, to: borrower, callbackData: ""
        });
    }

    function test_getRealizedFeeReserve_netsUnpaidInterestCut() public {
        (uint256 grossBefore,) = IUniPoolPair(address(pair)).getAccumulatedProtocolFees();
        assertEq(IUniPoolPair(address(pair)).getRealizedFeeReserve(true), grossBefore, "no debt: realized == gross");

        BorrowMultipleParams memory params = _multiBorrowParams(1e21);
        token1.mint(borrower, 5_000_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.prank(borrower);
        (LoanId[] memory loanIds,) = pair.borrowTracked(params);

        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();

        (uint256 gross,) = IUniPoolPair(address(pair)).getAccumulatedProtocolFees();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 borrowed0 = IUniPoolPair(address(pair)).getTotalBorrowed0();
        uint256 scaledDebt = IUniPoolPair(address(pair)).getLoan(loanIds[0]).scaledDebt;
        (InterestParams memory interest0,) = IUniPoolPair(address(pair)).getInterestParams();

        uint256 aggregateDebt = (scaledDebt * m0 + 1e27 - 1) / 1e27;
        uint256 unpaid = aggregateDebt - borrowed0;
        uint256 unrealizedCut = (unpaid * interest0.protocolInterestFeePips + PIPS - 1) / PIPS;
        assertGt(unpaid, 0, "interest accrued unpaid");
        assertGt(unrealizedCut, 0, "phantom cut booked");
        uint256 expected = gross > unrealizedCut ? gross - unrealizedCut : 0;
        uint256 realized = IUniPoolPair(address(pair)).getRealizedFeeReserve(true);
        assertEq(realized, expected, "realized nets the phantom cut off the gross pot");
        assertLt(realized, gross, "strictly below the gross pot while interest is unpaid");
    }

    function test_borrowMultiple_revertsWhenBorrowMultiplePaused() public {
        uint128 amountOut = 1e19;
        BorrowMultipleParams memory params = _multiBorrowParams(amountOut);

        token1.mint(borrower, 5_000_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);

        vm.prank(address(factory));
        pair.setPaused(Constants.PAUSE_BORROW_MULTIPLE, true);

        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_BORROW_MULTIPLE)
        );
        pair.borrow(params);
    }
}
