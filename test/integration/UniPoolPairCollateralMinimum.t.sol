// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_COLLATERAL_RAW_UNITS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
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
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

/// @title The borrow path keeps a loan's DERIVED collateral clear of the one-raw-unit cliff.
/// @notice `amountOut` is named by the caller and gated by the borrowed side's floor; the collateral is derived
/// from it and the liquidation tick, and was bounded only by the round-up to one raw unit. A collateral that small
/// sits under one supply share from the first accrual step onward at ANY rate, which denies
/// {UniPoolPairLend.lendCollateral}: that opt-in mints `floor(collateral·RAY/L)` against a monotone `L`, rejects a
/// zero result, and only a move to a higher tick tops a loan's collateral up.
contract UniPoolPairCollateralMinimumTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);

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

    function _deployPair(uint8 dec0, uint8 dec1, uint256 whole0, uint256 whole1) internal returns (IUniPoolPair pair) {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (DecimalMockERC20 token0, DecimalMockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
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

    function _bandTick(IUniPoolPair pair) internal view returns (int24 tick_) {
        (, uint256 priceSell) = pair.getPriceBand();
        tick_ = pair.calcTickAtPrice(WAD * WAD / priceSell, RAY, RAY, false);
    }

    /// @dev `vm.prank` arms only the next CALL and building these params calls the pair, so never inline this.
    function _borrowParams(IUniPoolPair pair, uint128 amountOut) internal view returns (BorrowParams memory bp_) {
        bp_ = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: amountOut, liquidationTick: _bandTick(pair) + 100, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    /// @notice THE GATE: a pair whose borrowed unit is worth far less than one raw unit of the collateral token
    /// derives a sub-cliff collateral at the minimum borrow, and that borrow is refused with a typed error rather
    /// than opening a loan whose collateral can never be opted in.
    function test_borrow_rejectsTheSubCliffDerivedCollateral() public {
        IUniPoolPair pair = _deployPair(18, 6, 1_000_000_000, 1000);
        BorrowParams memory bp = _borrowParams(pair, 1e15);

        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector);
        pair.borrow(bp);
    }

    /// @notice The gate must NOT reach ordinary pairs: the smallest legal borrow still opens. The floor is the
    /// decimals-independent raw constant rather than the collateral side's own `minTokenAmount` precisely so that
    /// it cannot couple the minimum borrow to the pair's price ratio — pinned by the wide margin asserted here.
    function test_borrow_admitsTheMinimumBorrowOnAnOrdinaryPair() public {
        IUniPoolPair pair = _deployPair(18, 18, 2_000_000, 1_000_000);
        (uint128 min0,) = pair.getMinTokenAmounts();
        BorrowParams memory bp = _borrowParams(pair, min0);

        vm.prank(borrower);
        (LoanId id, uint128 posted) = pair.borrowTracked(bp);

        assertTrue(LoanId.unwrap(id) != 0, "the smallest legal borrow still opens");
        assertGt(
            posted, MIN_COLLATERAL_RAW_UNITS * 1e9, "the cliff is orders of magnitude away from an ordinary position"
        );
    }

    /// @notice The property the gate buys: an admitted loan holds enough collateral to buy shares with room to
    /// spare, so the opt-in the protocol advertises is actually available to it.
    function test_everyAdmittedLoanCanOptItsCollateralIn() public {
        IUniPoolPair pair = _deployPair(18, 18, 2_000_000, 1_000_000);
        BorrowParams memory bp = _borrowParams(pair, 1e18);

        vm.prank(borrower);
        (LoanId id, uint128 posted) = pair.borrowTracked(bp);

        assertGe(posted, MIN_COLLATERAL_RAW_UNITS, "an admitted loan clears the cliff");
        assertGe(
            SupplyIndex._toShares(posted, RAY),
            MIN_COLLATERAL_RAW_UNITS,
            "so at the genesis index it buys at least as many shares as the floor's raw units"
        );

        vm.prank(borrower);
        pair.lendCollateral(id);
        assertTrue(pair.getLoan(id).isLent, "the opt-in the gate protects is available");
    }
}
