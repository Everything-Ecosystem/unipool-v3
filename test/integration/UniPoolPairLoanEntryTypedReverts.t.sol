// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowMultipleParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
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
import { OwnedLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairLoanEntryTypedRevertsTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0x11);
    address internal borrower = address(0xB0B0);
    address internal recipient = address(0xCAFE);
    address internal mallory = address(0xBAD);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    LoanId internal loanA;
    LoanId internal loanB;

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

        token1.mint(borrower, 5_000_000e18);
        token0.mint(borrower, 1e20);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        vm.stopPrank();

        loanA = _openLoan();
        loanB = _openLoan();
        assertEq(OwnedLoans.ids(IUniPoolPair(address(pair)), borrower).length, 2, "borrower holds two loans");
    }

    function test_repay_byNonOwnerRevertsWithUnauthorized() public {
        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.repay(_repayParams(loanA, 1e18));
    }

    function test_transferLoan_byNonOwnerRevertsWithUnauthorized() public {
        vm.prank(mallory);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.transferLoan(loanA, mallory);
    }

    function test_repay_fullyRepaidLoanRevertsWithLoanNotFound() public {
        _fullyRepay(loanA);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.repay(_repayParams(loanA, 1e18));
    }

    function test_transferLoan_fullyRepaidLoanRevertsWithLoanNotFound() public {
        _fullyRepay(loanA);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.transferLoan(loanA, recipient);
    }

    function test_transferLoan_neverOpenedLoanIdRevertsWithLoanNotFound() public {
        LoanId unknown = LoanId.wrap(type(uint256).max);
        assertEq(IUniPoolPair(address(pair)).getLoan(unknown).owner, address(0), "unknown loan has no record");

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.transferLoan(unknown, recipient);
    }

    function test_lendCollateral_fullyRepaidLoanRevertsWithLoanNotFound() public {
        _fullyRepay(loanA);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.lendCollateral(loanA);
    }

    function test_unlendCollateral_fullyRepaidLoanRevertsWithLoanNotFound() public {
        _fullyRepay(loanA);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.unlendCollateral(loanA);
    }

    function test_lendCollateral_neverOpenedLoanIdRevertsWithLoanNotFound() public {
        LoanId unknown = LoanId.wrap(type(uint256).max);
        assertEq(IUniPoolPair(address(pair)).getLoan(unknown).owner, address(0), "unknown loan has no record");

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.lendCollateral(unknown);
    }

    function test_unlendCollateral_neverOpenedLoanIdRevertsWithLoanNotFound() public {
        LoanId unknown = LoanId.wrap(type(uint256).max);
        assertEq(IUniPoolPair(address(pair)).getLoan(unknown).owner, address(0), "unknown loan has no record");

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLoanNotFound.selector);
        pair.unlendCollateral(unknown);
    }

    function _fullyRepay(LoanId loanId) internal {
        uint128 amount = IUniPoolPair(address(pair)).getLoan(loanId).amount;

        vm.prank(borrower);
        (bool success, uint256 remaining) = pair.repay(_repayParams(loanId, amount));
        assertTrue(success, "full repay succeeds");
        assertEq(remaining, 0, "nothing left to repay");

        LoanInfo memory deleted = IUniPoolPair(address(pair)).getLoan(loanId);
        assertEq(deleted.owner, address(0), "record deleted: owner zeroed");
        assertEq(deleted.tickVersion, 0, "record deleted: tickVersion zeroed");
        assertEq(deleted.tick, 0, "record deleted: tick zeroed");
        assertFalse(deleted.isToken0, "record deleted: isToken0 zeroed");
        assertEq(OwnedLoans.ids(IUniPoolPair(address(pair)), borrower).length, 1, "one loan left on the borrower");
    }

    function _repayParams(LoanId loanId, uint128 amount) internal view returns (RepayParams memory params_) {
        params_ = RepayParams({
            loanId: loanId,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp()),
            requireCash: false,
            callbackData: ""
        });
    }

    function _openLoan() internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * 1e18) / r0;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 4;

        LoanParams[] memory loanParams = new LoanParams[](1);
        loanParams[0] = LoanParams({ amountOut: 1e19, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });

        vm.prank(borrower);
        (LoanId[] memory loanIds,) = pair.borrowTracked(
            BorrowMultipleParams({
                isToken0: true, loanParams: loanParams, owner: borrower, to: borrower, callbackData: ""
            })
        );
        loanId_ = loanIds[0];
    }
}
