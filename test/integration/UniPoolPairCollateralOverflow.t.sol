// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    LoanId,
    LoanParams,
    MoveLoanTickParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    UniPoolPairCollateralOverflowHarness,
    deployUniPoolPairCollateralOverflowHarness
} from "../harness/UniPoolPairCollateralOverflowHarness.t.sol";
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

using LoanBook for IUniPoolPairCore;

contract UniPoolPairCollateralOverflowTest is Test {
    uint128 internal constant LOAN = 1000e18;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairCollateralOverflowHarness internal pair;
    IUniPoolPair internal views;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairCollateralOverflowHarness()), owner);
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
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (views,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairCollateralOverflowHarness(address(views));

        token0.mint(borrower, 100_000_000e18);
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_borrow_token0LoanRevertsCollateralOverflowOneWeiPastTheTicksRoom() public {
        _assertSingleLoanBindsAtTheTicksRoom(true);
    }

    function test_borrow_token1LoanRevertsCollateralOverflowOneWeiPastTheTicksRoom() public {
        _assertSingleLoanBindsAtTheTicksRoom(false);
    }

    function test_borrowMultiple_secondLoanOnTheSameTickRevertsCollateralOverflowOneWeiPastTheRoom() public {
        int24 tick = _admittedTick(true);
        LoanParams[] memory lps = new LoanParams[](2);
        lps[0] = LoanParams({ amountOut: LOAN, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        lps[1] = LoanParams({ amountOut: LOAN / 2, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        BorrowMultipleParams memory params =
            BorrowMultipleParams({ isToken0: true, loanParams: lps, owner: borrower, to: borrower, callbackData: "" });
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (LoanId[] memory ids, uint128 total,) = pair.borrow(params);
        uint128 first = views.getLoan(LoanBook.batchOf(address(pair), ids[0]), ids[0]).collateral;
        vm.revertToState(snap);
        assertLt(first, total, "arrangement: the second loan posts no collateral");

        pair.seedTickCollateral(true, tick, type(uint128).max - total + 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralOverflow.selector);
        pair.borrow(params);

        pair.seedTickCollateral(true, tick, type(uint128).max - total);
        vm.prank(borrower);
        (, uint128 posted,) = pair.borrow(params);
        assertEq(posted, total, "the admitted batch posts other collateral");
        assertEq(_tick(true, tick).collateral, type(uint128).max, "the tick did not fill its uint128 room");
    }

    function test_moveLoanTick_revertsCollateralOverflowOneWeiPastTheDestinationTicksRoom() public {
        int24 from = _admittedTick(true);
        int24 to = from + 10;
        vm.prank(borrower);
        (LoanId loanId,) = IUniPoolPairCore(address(pair))
            .borrowTracked(
                BorrowParams({
                isToken0: true,
                loanParams: LoanParams({ amountOut: LOAN, liquidationTick: from, maxCollateralIn: type(uint128).max }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
            );
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: loanId, tick: to, maxCollateralIn: type(uint128).max, to: borrower, callbackData: ""
        });
        bytes memory batch = LoanBook.batchOf(address(pair), loanId);
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (uint128 moved,) = pair.moveLoanTick(params, batch);
        vm.revertToState(snap);

        pair.seedTickCollateral(true, to, type(uint128).max - moved + 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralOverflow.selector);
        pair.moveLoanTick(params, batch);

        pair.seedTickCollateral(true, to, type(uint128).max - moved);
        vm.prank(borrower);
        (uint128 posted,) = pair.moveLoanTick(params, batch);
        assertEq(posted, moved, "the admitted move posts other collateral");
        assertEq(_tick(true, to).collateral, type(uint128).max, "the destination did not fill its uint128 room");
    }

    function _assertSingleLoanBindsAtTheTicksRoom(bool isToken0) internal {
        int24 tick = _admittedTick(isToken0);
        BorrowParams memory params = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: LOAN, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        (, uint128 collateral,) = pair.borrow(params);
        vm.revertToState(snap);

        pair.seedTickCollateral(isToken0, tick, type(uint128).max - collateral + 1);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairCollateralOverflow.selector);
        pair.borrow(params);

        pair.seedTickCollateral(isToken0, tick, type(uint128).max - collateral);
        vm.prank(borrower);
        (, uint128 posted,) = pair.borrow(params);
        assertEq(posted, collateral, "the admitted loan posts other collateral");
        assertEq(_tick(isToken0, tick).collateral, type(uint128).max, "the tick did not fill its uint128 room");
    }

    function _admittedTick(bool isToken0) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = views.getReserves();
        tick_ = views.calcTickAtPrice(
            isToken0 ? (r1 * 1e18) / r0 : (r0 * 1e18) / r1,
            isToken0 ? views.getInterestMultiplier0() : views.getInterestMultiplier1(),
            views.previewYieldAccumulator(isToken0),
            true
        ) + views.getTickBuffer() + 2;
    }

    function _tick(bool isToken0, int24 tick) internal view returns (TickData memory data_) {
        data_ = isToken0 ? views.getTickData0(tick, 0) : views.getTickData1(tick, 0);
    }
}
