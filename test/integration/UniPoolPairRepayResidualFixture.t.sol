// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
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
import {
    LiquidationEntryBasisHarness,
    deployLiquidationEntryBasisHarness
} from "./UniPoolPairLiquidationEntryBasis.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

abstract contract UniPoolPairRepayResidualFixture is Test {
    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0110);
    address internal heir = address(0x4E1B);

    UniPoolFactory internal factory;
    LiquidationEntryBasisHarness internal pair;
    IUniPoolPair internal ipair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public virtual {
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployLiquidationEntryBasisHarness()), owner);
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
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = LiquidationEntryBasisHarness(address(p));
        ipair = p;

        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());

        address[2] memory holders = [borrower, heir];
        for (uint256 i; i < holders.length; ++i) {
            token0.mint(holders[i], 1e36);
            token1.mint(holders[i], 1e36);
            vm.startPrank(holders[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = ipair;
    }

    function _borrow(bool isToken0, uint128 amount, int24 extraTicks)
        internal
        returns (LoanId loanId_, LoanInfo memory loan_)
    {
        BorrowParams memory bp = _borrowParams(isToken0, amount, extraTicks);
        vm.prank(borrower);
        (loanId_,) = ipair.borrowTracked(bp);
        loan_ = ipair.getLoan(loanId_);
    }

    function _borrowParams(bool isToken0, uint128 amount, int24 extraTicks) internal returns (BorrowParams memory bp_) {
        pair.updateState();
        (uint256 priceBuy, uint256 priceSell) = ipair.getPriceBand();
        int24 currentTick = isToken0
            ? ipair.calcTickAtPrice(
                FixedPointMathLib.fullMulDivUp(WAD, WAD, priceSell),
                ipair.getInterestMultiplier0(),
                ipair.previewYieldAccumulator(true),
                true
            )
            : ipair.calcTickAtPrice(
                priceBuy, ipair.getInterestMultiplier1(), ipair.previewYieldAccumulator(false), true
            );
        bp_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: amount,
                liquidationTick: currentTick + ipair.getTickBuffer() + extraTicks,
                maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
    }

    function _repayParams(LoanId id, uint128 amount) internal view returns (RepayParams memory rp_) {
        rp_ = RepayParams({
            loanId: id,
            amount: amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp()),
            requireCash: false,
            callbackData: ""
        });
    }

    function _repay(address payer, LoanId id, uint128 amount) internal {
        RepayParams memory rp = _repayParams(id, amount);
        vm.prank(payer);
        (bool ok,) = ipair.repay(rp);
        assertTrue(ok, "the loan repaid rather than liquidating");
    }

    function _expectRepayRevert(LoanId id, uint128 amount, bytes4 selector) internal {
        RepayParams memory rp = _repayParams(id, amount);
        vm.prank(borrower);
        vm.expectRevert(selector);
        ipair.repay(rp);
    }

    function _seasonToken0At(uint256 multiplier) internal {
        (uint128 min0,) = ipair.getMinTokenAmounts();
        _borrow(true, min0, 1200);
        pair.forceInterestMultiplier(true, multiplier);
    }

    function _setMinTokenAmount0(uint128 amount) internal {
        factory.setMinTokenAmount(true, amount, _pairs());
    }

    function _survivorScaled(LoanInfo memory loan, uint128 residual) internal pure returns (uint256 survivor_) {
        survivor_ = loan.scaledDebt - FixedPointMathLib.fullMulDiv(loan.scaledDebt, loan.amount - residual, loan.amount);
    }
}
