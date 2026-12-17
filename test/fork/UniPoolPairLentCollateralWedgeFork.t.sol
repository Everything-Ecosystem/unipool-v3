// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairLentCollateralWedgeForkTest is Test {
    uint256 internal constant ARBITRUM_CHAIN_ID = 42_161;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;

    address internal lp = makeAddr("lp");
    address internal borrower = makeAddr("borrower");
    address internal seasoner = makeAddr("seasoner");

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolPairFillHarness internal harness;
    IERC20 internal token0;
    IERC20 internal token1;

    function setUp() public {
        if (bytes(vm.envOr("URL_ARBITRUM_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum");
        assertEq(block.chainid, ARBITRUM_CHAIN_ID, "URL_ARBITRUM_MAINNET is not an Arbitrum RPC");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), address(this));
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_usdcCollateral_wedgeIsStoredPaidAtTheCloseAndTheOptOut() public {
        _createPair(WETH, 1000e18, USDC, 2_400_000e6);
        _scenario(USDC, 0.5e18 + 7);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_wethCollateral_wedgeIsStoredPaidAtTheCloseAndTheOptOut() public {
        _createPair(WETH, 1000e18, USDC, 2_400_000e6);
        _scenario(WETH, 1000e6 + 7);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_wbtcCollateral_wedgeIsStoredPaidAtTheCloseAndTheOptOut() public {
        _createPair(WBTC, 50e8, USDC, 5_000_000e6);
        _scenario(WBTC, 2000e6 + 7);
    }

    function _scenario(address collateral, uint128 amount) internal {
        bool collateralIs0 = address(token0) == collateral;
        _season(collateralIs0);
        uint256 index = pair.previewYieldAccumulator(!collateralIs0);
        assertGt(index, RAY, "setup: the collateral index was seasoned by real accrual");

        LoanId closeId = _borrowLentWedged(!collateralIs0, amount);
        LoanInfo memory closing = pair.getLoan(closeId);
        LoanId toggleId = _borrowLentWedged(!collateralIs0, amount + amount / 3);
        LoanInfo memory toggling = pair.getLoan(toggleId);
        for (uint256 k; k < 2; ++k) {
            LoanInfo memory loan = k == 0 ? closing : toggling;
            assertEq(
                uint256(loan.collateralWedge),
                loan.collateral - SupplyIndex._priceOfShares(loan.collateralShares, index),
                "the opt-in stores the custody past the shares' price"
            );
            assertLe(
                SupplyIndex._toUnderlying(loan.collateralShares, index) + loan.collateralWedge,
                loan.collateral,
                "the claim at the opt-in never tops the custody"
            );
            assertGt(loan.collateralWedge, 0, "COVERAGE: the opt-in left a wedge");
        }
        _assertNotShort(collateralIs0, "after the opt-ins");

        _accrueCollateralSide(collateralIs0);
        uint256 nowIndex = pair.previewYieldAccumulator(!collateralIs0);
        uint256 expectedClose = SupplyIndex._toUnderlying(closing.collateralShares, nowIndex) + closing.collateralWedge;
        uint256 back = _repayAll(closeId);
        assertEq(back, expectedClose, "the close pays the shares' image plus the wedge");
        assertLe(
            back * RAY,
            uint256(closing.collateral) * RAY + uint256(closing.collateralShares) * (nowIndex - index),
            "never more than the custody plus the shares' growth"
        );
        _assertNotShort(collateralIs0, "after the close");

        uint256 expectedToggle =
            SupplyIndex._toUnderlying(toggling.collateralShares, nowIndex) + toggling.collateralWedge;
        vm.prank(borrower);
        pair.unlendCollateral(toggleId);
        LoanInfo memory plain = pair.getLoan(toggleId);
        assertEq(plain.collateral, expectedToggle, "the opt-out books the shares' image plus the wedge");
        assertLe(
            uint256(plain.collateral) * RAY,
            uint256(toggling.collateral) * RAY + uint256(toggling.collateralShares) * (nowIndex - index),
            "the opt-out never books more than the custody plus the shares' growth"
        );
        assertEq(plain.collateralWedge, 0, "and zeroes the wedge");
        _assertNotShort(collateralIs0, "after the opt-out");

        console2.log("collateral token", collateral);
        console2.log("index at the opt-in (RAY)", index);
        console2.log("wedges stored", closing.collateralWedge, toggling.collateralWedge);
        console2.log("custody / paid at the close", closing.collateral, back);
    }

    function _createPair(address a, uint128 amountA, address b, uint128 amountB) internal {
        (address t0, address t1, uint128 g0, uint128 g1) = a < b ? (a, b, amountA, amountB) : (b, a, amountB, amountA);
        deal(t0, address(this), g0);
        deal(t1, address(this), g1);
        IERC20(t0).approve(address(factory), g0);
        IERC20(t1).approve(address(factory), g1);
        (pair,) = createOpenPair(factory, t0, t1, 10_000, g0, g1, lp);
        harness = UniPoolPairFillHarness(address(pair));
        (token0, token1) = (IERC20(t0), IERC20(t1));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = pair;
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, one);
        address[2] memory actors = [borrower, seasoner];
        for (uint256 i; i < 2; ++i) {
            deal(t0, actors[i], type(uint128).max / 4);
            deal(t1, actors[i], type(uint128).max / 4);
            vm.startPrank(actors[i]);
            IERC20(t0).approve(address(pair), type(uint256).max);
            IERC20(t1).approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _rates(bool isToken0, uint32 baseBps) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: pair, isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
    }

    function _tick(bool isToken0, int16 offset) internal view returns (int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        tick_ = isToken0
            ? pair.calcTickAtPrice(WAD * WAD / priceSell, pair.getInterestMultiplier0(), RAY, true)
            : pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
        tick_ += pair.getTickBuffer() + offset;
    }

    function _borrow(address who, bool isToken0, uint128 amount, int16 offset) internal returns (LoanId id_) {
        int24 tick = _tick(isToken0, offset);
        vm.prank(who);
        (id_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
    }

    function _borrowLentWedged(bool isToken0, uint128 amount) internal returns (LoanId id_) {
        for (uint256 k; k < 512; ++k) {
            uint256 snap = vm.snapshotState();
            id_ = _borrow(borrower, isToken0, amount + uint128(k) * (amount / 999_983 + 1), 40);
            vm.prank(borrower);
            pair.lendCollateral(id_);
            if (pair.getLoan(id_).collateralWedge > 0) return id_;
            vm.revertToStateAndDelete(snap);
        }
        revert("setup: no opt-in leaves a wedge");
    }

    function _spread(bool isToken0, int16 offset, uint256 divisor) internal {
        for (uint256 j; j < 6; ++j) {
            int16 at = offset + int16(int256(j));
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(_tick(isToken0, at), isToken0);
            uint256 room = (onTick < inRange ? onTick : inRange) / divisor;
            if (room > 1000) _borrow(seasoner, isToken0, uint128(room - 3), at);
        }
    }

    function _repaySeasoner() internal {
        LoanId[] memory owned = OwnedLoans.ids(pair, seasoner);
        for (uint256 n = owned.length; n > 0; --n) {
            LoanId id = owned[n - 1];
            LoanInfo memory loan = pair.getLoan(id);
            vm.prank(seasoner);
            pair.repay(
                RepayParams({
                    loanId: id,
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: ""
                })
            );
        }
    }

    function _season(bool collateralIs0) internal {
        _rates(collateralIs0, 100_000);
        _spread(collateralIs0, 400, 2);
        vm.warp(vm.getBlockTimestamp() + 30 days + 17);
        pair.updateState();
        _repaySeasoner();
        _rates(collateralIs0, 500);
    }

    function _accrueCollateralSide(bool collateralIs0) internal {
        _spread(collateralIs0, 300, 4);
        vm.warp(vm.getBlockTimestamp() + 7 days + 3);
        pair.updateState();
        _repaySeasoner();
    }

    function _repayAll(LoanId id) internal returns (uint256 back_) {
        LoanInfo memory loan = pair.getLoan(id);
        IERC20 collateral = loan.isToken0 ? token1 : token0;
        uint256 before = collateral.balanceOf(borrower);
        vm.prank(borrower);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        back_ = collateral.balanceOf(borrower) - before;
    }

    function _assertSideNotShort(bool side, string memory where) internal view {
        Ledger memory l = side ? harness.ledger0() : harness.ledger1();
        (uint256 order, uint256 collateral, uint256 supply) = harness.committedEscrowAvailability(side);
        uint256 reserved = harness.committedFreeReserve(side) + pair.getRealizedFeeReserve(side) + order + collateral
            + supply + l.fillClaimsOwed;
        uint256 balance = (side ? token0 : token1).balanceOf(address(pair));
        assertGe(balance, reserved, string.concat("the pool is short of backing ", where));
        assertGe(uint256(l.collateralBalance), uint256(l.lentCollatTotal), string.concat("INV-CLASS ", where));
    }

    function _assertNotShort(bool isToken0, string memory where) internal view {
        _assertSideNotShort(isToken0, where);
        _assertSideNotShort(!isToken0, where);
    }
}
