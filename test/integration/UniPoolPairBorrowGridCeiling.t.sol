// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowMultipleParams, BorrowParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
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
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockCapacityModelUnlimited } from "./UniPoolPairCapacityModel.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairBorrowGridCeilingTest is Test {
    uint256 internal constant WAD = 1e18;
    uint128 internal constant AMOUNT = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    int24 internal maxTick;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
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
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = pair;
        factory.setCapacityModel(address(new MockCapacityModelUnlimited()), one);
        (,, maxTick,) = pair.getTickGrid();

        token0.mint(borrower, 100_000_000e18);
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_borrow_revertsInvalidTickAtTheGridCeilingOnEitherSide() public {
        for (uint256 i; i < 2; ++i) {
            bool isToken0 = i == 0;
            vm.startPrank(borrower);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
            pair.borrow(_params(isToken0, maxTick));
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
            pair.borrow(_params(isToken0, maxTick + 1));
            vm.stopPrank();
        }
    }

    function test_borrow_topInteriorTickClearsTheGridCheckAndStopsOnTheCollateralCast() public {
        for (uint256 i; i < 2; ++i) {
            bool isToken0 = i == 0;
            vm.prank(borrower);
            vm.expectRevert(SafeCastLib.Overflow.selector);
            pair.borrow(_params(isToken0, maxTick - 1));
        }
    }

    function test_borrowMultiple_revertsInvalidTickOnAOneLoanBatchOnTheGridCeiling() public {
        for (uint256 i; i < 2; ++i) {
            bool isToken0 = i == 0;
            LoanParams[] memory alone = new LoanParams[](1);
            alone[0] = _loan(maxTick);
            vm.prank(borrower);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
            pair.borrow(_multi(isToken0, alone));
        }
    }

    function test_borrowMultiple_revertsInvalidTickWhenALaterLoanSitsOnTheGridCeiling() public {
        for (uint256 i; i < 2; ++i) {
            bool isToken0 = i == 0;
            LoanParams[] memory behind = new LoanParams[](2);
            behind[0] = _loan(_openTick(isToken0));
            behind[1] = _loan(maxTick);
            vm.prank(borrower);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
            pair.borrow(_multi(isToken0, behind));
        }
    }

    function test_borrowMultiple_admitsTheSameBatchWithItsLastLoanOffTheCeiling() public {
        for (uint256 i; i < 2; ++i) {
            bool isToken0 = i == 0;
            uint256 snap = vm.snapshotState();
            LoanParams[] memory loans = new LoanParams[](2);
            loans[0] = _loan(_openTick(isToken0));
            loans[1] = _loan(_openTick(isToken0) + 1);
            vm.prank(borrower);
            (LoanId[] memory ids,,) = pair.borrow(_multi(isToken0, loans));
            assertEq(ids.length, 2, "both loans book once neither sits on the ceiling");
            vm.revertToState(snap);
        }
    }

    function test_getAvailableBorrow_revertsInvalidTickAtAndPastTheGridCeilingOnEitherSide() public {
        for (uint256 i; i < 2; ++i) {
            bool isToken0 = i == 0;
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
            pair.getAvailableBorrow(maxTick, isToken0);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTick.selector);
            pair.getAvailableBorrow(maxTick + 1, isToken0);
        }
    }

    function test_getAvailableBorrow_quotesTheTopInteriorTickOnEitherSide() public view {
        for (uint256 i; i < 2; ++i) {
            bool isToken0 = i == 0;
            (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(maxTick - 1, isToken0);
            assertGe(onTick, AMOUNT, "the top interior tick is priced, not refused (tick leg)");
            assertGe(inRange, AMOUNT, "the top interior tick is priced, not refused (range leg)");
        }
    }

    function _openTick(bool isToken0) internal returns (int24 tick_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = pair.getReserves();
        uint256 price = isToken0 ? r1 * WAD / r0 : r0 * WAD / r1;
        uint256 multiplier = isToken0 ? pair.getInterestMultiplier0() : pair.getInterestMultiplier1();
        tick_ = pair.calcTickAtPrice(price, multiplier, pair.previewYieldAccumulator(isToken0), true)
            + pair.getTickBuffer() + 10;
    }

    function _loan(int24 tick) internal pure returns (LoanParams memory loan_) {
        loan_ = LoanParams({ amountOut: AMOUNT, liquidationTick: tick, maxCollateralIn: type(uint128).max });
    }

    function _params(bool isToken0, int24 tick) internal view returns (BorrowParams memory params_) {
        params_ = BorrowParams({
            isToken0: isToken0, loanParams: _loan(tick), owner: borrower, to: borrower, callbackData: ""
        });
    }

    function _multi(bool isToken0, LoanParams[] memory loans)
        internal
        view
        returns (BorrowMultipleParams memory params_)
    {
        params_ = BorrowMultipleParams({
            isToken0: isToken0, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
        });
    }
}
