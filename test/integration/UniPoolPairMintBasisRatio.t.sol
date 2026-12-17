// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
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
import {
    SideView,
    UniPoolPairInternalsHarness,
    deployUniPoolPairInternalsHarness
} from "./UniPoolPairReserveBacking.t.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairInternalsHarness;

contract UniPoolPairMintBasisRatioTest is Test {
    using FixedPointMathLib for uint256;
    using SafeCastLib for uint256;

    uint256 internal constant RAY = 1e27;
    uint256 internal constant WAD = 1e18;
    uint128 internal constant GENESIS = 1000e18;
    uint128 internal constant DEPOSIT0 = 110e18;
    uint256 internal constant ROUNDING_WEI = 128;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal entrant = address(0xE47);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairInternalsHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairInternalsHarness impl = deployUniPoolPairInternalsHarness();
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
        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS, GENESIS, lp);
        pair = UniPoolPairInternalsHarness(address(p));

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(0, 0, 0, 0);
    }

    function _seedRealizedWedge0(uint256 L0) internal {
        pair.forceSupplyIndex(true, L0);
        SideView memory v = pair.sideView(true);
        uint256 claim0 = (uint256(v.reserveShares) * L0) / RAY;
        uint256 have = token0.balanceOf(address(pair));
        if (claim0 > have) token0.mint(address(pair), claim0 - have);
    }

    function _basis() internal view returns (uint256 basis0_, uint256 basis1_) {
        (basis0_, basis1_) = IUniPoolPair(address(pair)).getMintBasis();
    }

    function _reserves() internal view returns (uint256 reserve0_, uint256 reserve1_) {
        (reserve0_, reserve1_) = IUniPoolPair(address(pair)).getReserves();
    }

    function _basisAmount1(uint128 amount0) internal view returns (uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = _basis();
        amount1_ = uint256(amount0).fullMulDiv(basis1, basis0).toUint128();
    }

    function _reserveAmount1(uint128 amount0) internal view returns (uint128 amount1_) {
        (uint256 reserve0, uint256 reserve1) = _reserves();
        amount1_ = uint256(amount0).fullMulDiv(reserve1, reserve0).toUint128();
    }

    function _mintAs(address who, uint128 amount0, uint128 amount1) internal returns (uint256 minted_) {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        minted_ = pair.mint(amount0, amount1, who, "");
        vm.stopPrank();
    }

    function _burnAll(address who, uint256 minted) internal returns (uint128 out0_, uint128 out1_) {
        vm.startPrank(who);
        (out0_, out1_) = pair.burn(minted, who);
        vm.stopPrank();
    }

    function _roundTrip(address who, uint128 amount0, uint128 amount1) internal returns (uint128 out0_, uint128 out1_) {
        uint256 minted = _mintAs(who, amount0, amount1);
        (out0_, out1_) = _burnAll(who, minted);
    }

    function _incumbentClaim(bool isToken0) internal view returns (uint256 claim_) {
        (uint256 basis0, uint256 basis1) = _basis();
        uint256 totalSupply = lpOf(address(pair)).totalSupply();
        claim_ = (isToken0 ? basis0 : basis1).fullMulDiv(lpOf(address(pair)).balanceOf(lp), totalSupply);
    }

    function _liqTick0(int16 extraTicks) internal view returns (int24 tick_) {
        (uint256 reserve0, uint256 reserve1) = _reserves();
        uint256 mult = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick =
            IUniPoolPair(address(pair)).calcTickAtPrice((reserve1 * WAD) / reserve0, mult, yieldAcc, true);
        tick_ = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + extraTicks;
    }

    function _openMaxToken0Loans() internal returns (LoanId[] memory ids_, uint256 count_) {
        token1.mint(borrower, 50_000_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
        int16[6] memory offsets = [int16(6), 20, 50, 100, 200, 400];
        ids_ = new LoanId[](offsets.length);
        for (uint256 i = 0; i < offsets.length; i++) {
            pair.updateState();
            int24 liqTick = _liqTick0(offsets[i]);
            (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(liqTick, true);
            uint256 amount = FixedPointMathLib.min(onTick, inRange);
            if (amount < 1e18) continue;
            BorrowParams memory bp = BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            });
            vm.prank(borrower);
            (ids_[count_],) = pair.borrowTracked(bp);
            count_++;
        }
    }

    function _repayToken0(LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 mult = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, mult);
        token0.mint(borrower, amountToRepay + 1e18);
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

    function _divergeIndicesByLending() internal {
        (LoanId[] memory ids, uint256 count) = _openMaxToken0Loans();
        assertGt(count, 0);
        vm.warp(vm.getBlockTimestamp() + 3 * 365 days);
        pair.updateState();
        for (uint256 i = 0; i < count; i++) {
            if (IUniPoolPair(address(pair)).getIsLoanActive(ids[i])) _repayToken0(ids[i]);
        }
        pair.updateState();
    }

    function test_getMintBasis_equalsReservesAtGenesisIndex() public view {
        (uint256 basis0, uint256 basis1) = _basis();
        (uint256 reserve0, uint256 reserve1) = _reserves();
        assertEq(basis0, reserve0);
        assertEq(basis1, reserve1);
    }

    function test_getMintBasis_equalsShareClaimPlusDust() public {
        _seedRealizedWedge0(11 * RAY / 10);
        SideView memory v0 = pair.sideView(true);
        SideView memory v1 = pair.sideView(false);
        (uint256 basis0, uint256 basis1) = _basis();
        assertEq(basis0, (uint256(v0.reserveShares) * v0.supplyIndex) / RAY + v0.reserveDust);
        assertEq(basis1, (uint256(v1.reserveShares) * v1.supplyIndex) / RAY + v1.reserveDust);
        assertEq(basis0, 1100e18);
        assertEq(basis1, 1000e18);
    }

    function test_mint_acceptsReserveRatioAtGenesisIndex() public {
        uint256 minted = _mintAs(entrant, 100e18, _reserveAmount1(100e18));
        assertEq(minted, 100e18);
    }

    function test_mint_revertsOnReserveRatioWhenIndicesDiverge() public {
        _seedRealizedWedge0(11 * RAY / 10);
        uint128 amount1 = _reserveAmount1(DEPOSIT0);
        token0.mint(entrant, DEPOSIT0);
        token1.mint(entrant, amount1);
        vm.startPrank(entrant);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMintNotProportional.selector);
        pair.mint(DEPOSIT0, amount1, entrant, "");
        vm.stopPrank();
    }

    function test_mint_pricesBothSidesEquallyAtBasisRatio() public {
        _seedRealizedWedge0(11 * RAY / 10);
        (uint256 basis0, uint256 basis1) = _basis();
        uint256 totalSupply = lpOf(address(pair)).totalSupply();
        uint128 amount1 = _basisAmount1(DEPOSIT0);
        assertEq(amount1, 100e18);
        uint256 minted = _mintAs(entrant, DEPOSIT0, amount1);
        assertEq(minted, uint256(DEPOSIT0).fullMulDiv(totalSupply, basis0));
        assertEq(minted, uint256(amount1).fullMulDiv(totalSupply, basis1));
    }

    function test_mint_creditsCurveSupplyProportionallyAtBasisRatio() public {
        _seedRealizedWedge0(11 * RAY / 10);
        (uint256 reserve0Before, uint256 reserve1Before) = _reserves();
        (uint256 basis0Before, uint256 basis1Before) = _basis();
        uint256 totalSupplyBefore = lpOf(address(pair)).totalSupply();
        uint256 minted = _mintAs(entrant, DEPOSIT0, _basisAmount1(DEPOSIT0));
        (uint256 reserve0, uint256 reserve1) = _reserves();
        (uint256 basis0, uint256 basis1) = _basis();
        assertEq(reserve0, reserve0Before + reserve0Before.fullMulDivUp(minted, totalSupplyBefore));
        assertEq(reserve1, reserve1Before + reserve1Before.fullMulDivUp(minted, totalSupplyBefore));
        assertEq(reserve0 * reserve1Before, reserve1 * reserve0Before);
        assertEq(basis0 * reserve0Before, basis0Before * reserve0);
        assertEq(basis1 * reserve1Before, basis1Before * reserve1);
    }

    function test_mint_roundTripReturnsDepositWhenIndicesDiverge() public {
        _seedRealizedWedge0(11 * RAY / 10);
        uint128 amount1 = _basisAmount1(DEPOSIT0);
        (uint128 out0, uint128 out1) = _roundTrip(entrant, DEPOSIT0, amount1);
        assertEq(out0, DEPOSIT0);
        assertEq(out1, amount1);
    }

    function test_mint_roundTripLeavesIncumbentClaimUnchanged() public {
        _seedRealizedWedge0(11 * RAY / 10);
        uint256 claim0Before = _incumbentClaim(true);
        uint256 claim1Before = _incumbentClaim(false);
        _roundTrip(entrant, DEPOSIT0, _basisAmount1(DEPOSIT0));
        assertApproxEqAbs(_incumbentClaim(true), claim0Before, 2);
        assertApproxEqAbs(_incumbentClaim(false), claim1Before, 2);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_mint_roundTripReturnsDepositAfterBorrowWarpRepay() public {
        _divergeIndicesByLending();
        (uint256 basis0, uint256 basis1) = _basis();
        (uint256 reserve0, uint256 reserve1) = _reserves();
        assertGt(basis0 * reserve1, basis1 * reserve0);
        uint128 amount1 = _basisAmount1(DEPOSIT0);
        (uint128 out0, uint128 out1) = _roundTrip(entrant, DEPOSIT0, amount1);
        assertLe(out0, DEPOSIT0);
        assertLe(out1, amount1);
        assertGe(uint256(out0) + ROUNDING_WEI, DEPOSIT0);
        assertGe(uint256(out1) + ROUNDING_WEI, amount1);
    }

    function testFuzz_mint_roundTripIsNeutralAtBasisRatio(uint256 extraIndex, uint128 depositAmount) public {
        uint256 L0 = RAY + bound(extraIndex, 0, 19 * RAY);
        uint128 amount0 = uint128(bound(depositAmount, 1e18, GENESIS));
        _seedRealizedWedge0(L0);
        uint128 amount1 = _basisAmount1(amount0);
        (uint128 out0, uint128 out1) = _roundTrip(entrant, amount0, amount1);
        assertLe(out0, amount0);
        assertLe(out1, amount1);
        assertGe(uint256(out0) + ROUNDING_WEI, amount0);
        assertGe(uint256(out1) + ROUNDING_WEI, amount1);
    }
}
