// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, FrontReason, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { UniPoolPairMintBurnHarness, deployUniPoolPairMintBurnHarness } from "./UniPoolPairMintBurnNeutrality.t.sol";
import { SideView } from "./UniPoolPairReserveBacking.t.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairMintBurnHarness;

abstract contract UniPoolPairBurnLegsFixture is Test {
    using FixedPointMathLib for uint256;

    struct BurnLog {
        uint128 amount0;
        uint128 amount1;
        uint128 fronted0;
        uint128 fronted1;
        bool feeExempt;
        uint256 yieldFrontedBurns;
        uint128 yieldFronted0;
    }

    uint128 internal constant GENESIS = 1000e18;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal entrant = address(0xE47);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairMintBurnHarness internal pair;

    function setUp() public virtual {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairMintBurnHarness()), owner);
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
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS, GENESIS, lp);
        pair = UniPoolPairMintBurnHarness(address(p));
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _setBurnFee(uint24 burnFeePips) internal {
        (uint24 lpFee, uint24 protocolFee,) = IUniPoolPair(address(pair)).getFeesPips();
        factory.setFees(lpFee, protocolFee, burnFeePips, 0, 0, 0, 0, _pairs());
    }

    function _openToken0Loan(uint128 amountOut, int16 extraTicks) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        int24 liquidationTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (reserve1 * WAD) / reserve0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + extraTicks;
        token1.mint(borrower, 10 * GENESIS);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _repayWhole(LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 owed = Repay._calcAmountToRepay(loan.scaledDebt, IUniPoolPair(address(pair)).getInterestMultiplier0());
        token0.mint(borrower, owed + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _fraction(uint256 lpAmount) internal view returns (uint256 numerator_, uint256 denominator_) {
        uint256 supply = IUniPoolPair(address(pair)).getLPSupply();
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        if (lpAmount < supply - IUniPoolPair(address(pair)).getLockedLiquidity()) {
            numerator_ = lpAmount * (PIPS - burnFeePips);
            denominator_ = supply * PIPS;
        } else {
            numerator_ = lpAmount;
            denominator_ = supply;
        }
    }

    function _legs(bool isToken0, uint256 lpAmount) internal view returns (uint256 principal_, uint256 claim_) {
        (uint256 numerator, uint256 denominator) = _fraction(lpAmount);
        SideView memory v = pair.sideView(isToken0);
        principal_ = uint256(v.pricingReserve).fullMulDiv(numerator, denominator);
        claim_ = uint256(v.reserveShares).fullMulDiv(v.supplyIndex, RAY).fullMulDiv(numerator, denominator);
    }

    function _burnLogged(address who, uint256 lpAmount) internal returns (BurnLog memory b_) {
        vm.recordLogs();
        vm.prank(who);
        pair.burn(lpAmount, who);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 burns;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.Burn.selector) {
                (, b_.amount0, b_.amount1, b_.fronted0, b_.fronted1, b_.feeExempt) =
                    abi.decode(logs[i].data, (uint256, uint128, uint128, uint128, uint128, bool));
                ++burns;
            } else if (logs[i].topics[0] == IUniPoolPairCore.YieldFronted.selector) {
                (bool isToken0, FrontReason reason, uint128 fronted,) =
                    abi.decode(logs[i].data, (bool, FrontReason, uint128, int128));
                assertEq(uint8(reason), uint8(FrontReason.BURN), "a burn books under the BURN tag");
                assertTrue(isToken0, "only the token0 side books");
                b_.yieldFronted0 = fronted;
                ++b_.yieldFrontedBurns;
            }
        }
        assertEq(burns, 1, "one Burn event");
    }

    function _mintAs(address who, uint128 amount0) internal returns (uint256 minted_) {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        minted_ = pair.mint(amount0, amount1, who, "");
        vm.stopPrank();
    }
}

contract UniPoolPairBurnInterestLegTest is UniPoolPairBurnLegsFixture {
    using FixedPointMathLib for uint256;

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_booksTheWholeInterestLegOfTheAccruedSideAndDisclosesItPerSide() public {
        _openToken0Loan(50e18, 50);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 10;
        (uint256 principal0, uint256 claim0) = _legs(true, lpAmount);
        (uint256 principal1, uint256 claim1) = _legs(false, lpAmount);
        assertGt(claim0, principal0, "token0 carries an unrealized interest leg");
        assertLe(claim1, principal1, "token1 carries none");
        int128 front0 = IUniPoolPair(address(pair)).getFrontedYield(true);
        int128 front1 = IUniPoolPair(address(pair)).getFrontedYield(false);

        BurnLog memory b = _burnLogged(lp, lpAmount);

        assertEq(b.amount0, claim0, "token0 pays principal plus the whole interest leg");
        assertEq(b.amount1, principal1, "token1 pays the principal leg alone");
        assertEq(b.fronted0, claim0 - principal0, "Burn.fronted0 is the payout less the principal leg");
        assertEq(b.fronted1, 0, "Burn.fronted1 is zero: nothing accrued on token1");
        assertEq(b.yieldFrontedBurns, 1, "one YieldFronted, on token0");
        assertEq(b.yieldFronted0, b.fronted0, "YieldFronted mirrors the Burn field");
        assertEq(
            int256(IUniPoolPair(address(pair)).getFrontedYield(true)) - front0,
            int256(uint256(b.fronted0)),
            "frontedYield0 moves by exactly the booked leg"
        );
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(false), front1, "frontedYield1 does not move");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_aPrepaidCreditAbsorbsTheInterestLegOfARepaidWedge() public {
        LoanId loanId = _openToken0Loan(50e18, 50);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        _repayWhole(loanId);
        pair.updateState();

        int128 front = IUniPoolPair(address(pair)).getFrontedYield(true);
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 10;
        (uint256 principal0, uint256 claim0) = _legs(true, lpAmount);
        uint256 leg = claim0 - principal0;
        assertGt(leg, 0, "the repaid wedge still pays an interest leg");
        assertLt(front, 0, "the repay left a prepaid credit");
        assertGe(uint256(-int256(front)), leg, "the credit covers the leg");

        BurnLog memory b = _burnLogged(lp, lpAmount);

        assertEq(b.amount0, claim0, "the payout is principal plus the whole interest leg");
        assertEq(b.fronted0, leg, "the whole leg is booked against the credit");
        assertEq(
            int256(IUniPoolPair(address(pair)).getFrontedYield(true)),
            int256(front) + int256(leg),
            "the credit shrinks by exactly the leg"
        );
    }

    function test_burn_aWedgeNoReceivableBacksIsPaidAndBooksNothing() public {
        pair.forceSupplyIndex(true, 11 * RAY / 10);
        SideView memory v = pair.sideView(true);
        uint256 claim = uint256(v.reserveShares).fullMulDiv(11 * RAY / 10, RAY);
        token0.mint(address(pair), claim - token0.balanceOf(address(pair)));
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "no front and no credit");

        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 10;
        (uint256 principal0, uint256 claim0) = _legs(true, lpAmount);
        assertGt(claim0, principal0, "the realized wedge pays an interest leg");

        BurnLog memory b = _burnLogged(lp, lpAmount);

        assertEq(b.amount0, claim0, "the payout is principal plus the whole interest leg");
        assertEq(b.fronted0, 0, "no receivable backs the leg: the capped booking admits nothing");
        assertEq(b.yieldFrontedBurns, 0, "and no YieldFronted is emitted");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "frontedYield does not move");
    }
}
