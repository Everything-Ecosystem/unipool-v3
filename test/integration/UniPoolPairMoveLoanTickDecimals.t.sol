// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanId, LoanParams, MoveLoanTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_COLLATERAL_RAW_UNITS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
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

contract UniPoolPairMoveLoanTickDecimalsTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal alice = address(0xA71CE);
    address internal bob = address(0xB0B1);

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

    function _deployPair(uint8 dec0, uint8 dec1, uint256 whole0, uint256 whole1) internal returns (IUniPoolPair pair_) {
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
        (pair_,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        address[2] memory borrowers = [alice, bob];
        for (uint256 i; i < 2; ++i) {
            token0.mint(borrowers[i], 1e36);
            token1.mint(borrowers[i], 1e36);
            vm.startPrank(borrowers[i]);
            token0.approve(address(pair_), type(uint256).max);
            token1.approve(address(pair_), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _token0Tick(IUniPoolPair pair, int16 offset) internal view returns (int24 tick_) {
        (, uint256 priceSell) = pair.getPriceBand();
        tick_ = pair.calcTickAtPrice(WAD * WAD / priceSell, RAY, RAY, false) + offset;
    }

    function _token1Tick(IUniPoolPair pair, int16 offset) internal view returns (int24 tick_) {
        (uint256 priceBuy,) = pair.getPriceBand();
        tick_ = pair.calcTickAtPrice(priceBuy, RAY, RAY, true) + offset;
    }

    function _borrow(IUniPoolPair pair, address who, bool isToken0, uint128 amount, int24 tick)
        internal
        returns (LoanId loanId_, uint128 collateral_)
    {
        BorrowParams memory params = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: who,
            to: who,
            callbackData: ""
        });
        vm.prank(who);
        (loanId_, collateral_) = pair.borrowTracked(params);
    }

    function _move(IUniPoolPair pair, address who, LoanId loanId, int24 tick) internal returns (uint128 collateral_) {
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
        vm.prank(who);
        collateral_ = pair.moveLoanTick(params);
    }

    function _assertParityBothWays(IUniPoolPair pair, bool isToken0, uint128 amount, int24 base) internal {
        (LoanId id,) = _borrow(pair, alice, isToken0, amount, base);
        uint256 snap = vm.snapshotState();
        (, uint128 freshUp) = _borrow(pair, bob, isToken0, amount, base + 10);
        (, uint128 freshDown) = _borrow(pair, bob, isToken0, amount, base - 10);
        vm.revertToState(snap);

        assertEq(_move(pair, alice, id, base + 10), freshUp, "up: the same collateral as a fresh borrow there");
        assertEq(_move(pair, alice, id, base - 10), freshDown, "down: the same collateral as a fresh borrow there");
    }

    function test_moveLoanTick_sixDecimalCollateral_postsWhatAFreshBorrowPosts() public {
        IUniPoolPair pair = _deployPair(18, 6, 1_000_000, 1_000_000);
        _assertParityBothWays(pair, true, 1000e18, _token0Tick(pair, 100));
    }

    function test_moveLoanTick_sixDecimalBorrowedSide_postsWhatAFreshBorrowPosts() public {
        IUniPoolPair pair = _deployPair(18, 6, 1_000_000, 1_000_000);
        _assertParityBothWays(pair, false, 1000e6, _token1Tick(pair, 100));
    }

    function test_moveLoanTick_belowTheCollateralFloor_reverts() public {
        IUniPoolPair pair = _deployPair(18, 6, 1_000_000_000, 1000);
        (LoanId id, uint128 posted) = _borrow(pair, alice, true, 500e18, _token0Tick(pair, 100));
        assertGe(posted, MIN_COLLATERAL_RAW_UNITS, "precondition: the loan opened over the floor");
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: id,
            tick: _token0Tick(pair, 10),
            maxCollateralIn: type(uint128).max,
            to: address(0),
            callbackData: ""
        });

        vm.prank(alice);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector);
        pair.moveLoanTick(params);
    }

    function test_moveLoanTick_up_aReleaseUnderTheCollateralFloor_keepsTheExcess() public {
        IUniPoolPair pair = _deployPair(18, 6, 1_000_000_000, 1000);
        int24 tick = _token0Tick(pair, 10);
        LoanId id;
        uint128 posted;
        while (posted == 0 && tick < _token0Tick(pair, 100)) {
            ++tick;
            BorrowParams memory params = BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 500e18, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: alice,
                to: alice,
                callbackData: ""
            });
            vm.prank(alice);
            try pair.borrow(params) returns (LoanId loanId, uint128 collateral, bytes memory lbBatch1) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
                (id, posted) = (loanId, collateral);
            } catch { }
        }
        assertGe(posted, MIN_COLLATERAL_RAW_UNITS, "precondition: the loan opened on the floor's first tick");
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setLiquidationPenaltyBps(501, pairs);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector);
        _borrow(pair, bob, true, 500e18, tick + 1);

        assertEq(_move(pair, alice, id, tick + 1), posted, "a release under the floor is refused: the loan keeps it");
    }
}
