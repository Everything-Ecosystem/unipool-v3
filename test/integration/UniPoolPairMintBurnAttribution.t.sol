// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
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

contract UniPoolPairMintBurnAttributionTest is Test {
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
    address internal entrant2 = address(0xE48);
    address internal borrower = address(0xB0B0);
    address internal trader = address(0x7124DE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairMintBurnHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairMintBurnHarness impl = deployUniPoolPairMintBurnHarness();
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
        pair = UniPoolPairMintBurnHarness(address(p));

        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(0, 0, 0, 0);
    }

    function _seedRealizedWedge(bool isToken0, uint256 L) internal {
        pair.forceSupplyIndex(isToken0, L);
        SideView memory v = pair.sideView(isToken0);
        MockERC20 token = isToken0 ? token0 : token1;
        uint256 claim = (uint256(v.reserveShares) * L) / RAY;
        uint256 have = token.balanceOf(address(pair));
        if (claim > have) token.mint(address(pair), claim - have);
    }

    function _liqTick0(int16 extraTicks) internal view returns (int24 tick_) {
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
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
        assertGt(count_, 0, "fixture: no loan opened");
    }

    function _repayAll(LoanId[] memory ids, uint256 count) internal {
        for (uint256 i = 0; i < count; i++) {
            if (!IUniPoolPair(address(pair)).getIsLoanActive(ids[i])) continue;
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(ids[i]);
            uint256 mult = IUniPoolPair(address(pair)).getInterestMultiplier0();
            uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, mult);
            token0.mint(borrower, amountToRepay + 1e18);
            vm.startPrank(borrower);
            token0.approve(address(pair), type(uint256).max);
            pair.repay(
                RepayParams({
                    loanId: ids[i],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
            vm.stopPrank();
        }
        pair.updateState();
    }

    function _swapToken1In(uint128 amountIn) internal {
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    function _claimOf(address who, bool isToken0) internal view returns (uint256 claim_) {
        SideView memory v = pair.sideView(isToken0);
        uint256 reserveClaim = (uint256(v.reserveShares) * v.supplyIndex) / RAY;
        claim_ = reserveClaim.fullMulDiv(lpOf(address(pair)).balanceOf(who), lpOf(address(pair)).totalSupply());
    }

    function _pendingValueOf(address who, bool isToken0) internal view returns (uint256 value_) {
        SideView memory v = pair.sideView(isToken0);
        uint256 basis = (uint256(v.reserveShares) * v.supplyIndex) / RAY + v.reserveDust;
        value_ = basis.fullMulDiv(lpOf(address(pair)).balanceOf(who), lpOf(address(pair)).totalSupply());
    }

    function _oneShare(bool isToken0) internal view returns (uint256 share_) {
        share_ = pair.sideView(isToken0).supplyIndex / RAY + 1;
    }

    struct Incumbent {
        uint256 claim0;
        uint256 claim1;
        uint256 value0;
        uint256 value1;
    }

    function _incumbent() internal view returns (Incumbent memory i_) {
        i_ = Incumbent({
            claim0: _claimOf(lp, true),
            claim1: _claimOf(lp, false),
            value0: _pendingValueOf(lp, true),
            value1: _pendingValueOf(lp, false)
        });
    }

    function _basisAmount1(uint128 amount0) internal view returns (uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).previewMintBasis();
        amount1_ = uint256(amount0).fullMulDiv(basis1, basis0).toUint128();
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

    function _burnAll(address who) internal returns (uint128 out0_, uint128 out1_) {
        vm.startPrank(who);
        (out0_, out1_) = pair.burn(lpOf(address(pair)).balanceOf(who), who);
        vm.stopPrank();
    }

    function _assertEntrantWhole(uint128 out0, uint128 out1, uint128 in0, uint128 in1) internal pure {
        assertLe(out0, in0, "entrant over-paid on token0");
        assertLe(out1, in1, "entrant over-paid on token1");
        assertGe(uint256(out0) + ROUNDING_WEI, in0, "entrant lost token0 beyond rounding");
        assertGe(uint256(out1) + ROUNDING_WEI, in1, "entrant lost token1 beyond rounding");
    }

    function _assertIncumbentWhole(Incumbent memory before) internal view {
        assertGe(_pendingValueOf(lp, true) + _oneShare(true) + 1, before.value0, "incumbent lost token0 value");
        assertGe(_pendingValueOf(lp, false) + _oneShare(false) + 1, before.value1, "incumbent lost token1 value");
        assertGe(
            _claimOf(lp, true) + 2 * _oneShare(true) + 1, before.claim0, "incumbent token0 claim moved past a share"
        );
        assertGe(
            _claimOf(lp, false) + 2 * _oneShare(false) + 1, before.claim1, "incumbent token1 claim moved past a share"
        );
    }

    function test_symmetricIndicesAboveRay_roundTripWhole() public {
        _seedRealizedWedge(true, 11 * RAY / 10);
        _seedRealizedWedge(false, 11 * RAY / 10);
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).getMintBasis();
        assertEq(basis0 * reserve1, basis1 * reserve0, "symmetric: ratios coincide");
        assertGt(basis0, reserve0, "but the basis is above the reserve");

        Incumbent memory before = _incumbent();
        uint128 amount1 = _basisAmount1(DEPOSIT0);
        _mintAs(entrant, DEPOSIT0, amount1);
        _assertIncumbentWhole(before);
        (uint128 out0, uint128 out1) = _burnAll(entrant);
        _assertEntrantWhole(out0, out1, DEPOSIT0, amount1);
        _assertIncumbentWhole(before);
    }

    function test_token1SideIndex_roundTripWhole() public {
        _seedRealizedWedge(false, 13 * RAY / 10);
        Incumbent memory before = _incumbent();
        uint128 amount1 = _basisAmount1(DEPOSIT0);
        assertGt(amount1, DEPOSIT0, "token1 basis is the larger one");
        _mintAs(entrant, DEPOSIT0, amount1);
        (uint128 out0, uint128 out1) = _burnAll(entrant);
        _assertEntrantWhole(out0, out1, DEPOSIT0, amount1);
        _assertIncumbentWhole(before);
    }

    function testFuzz_anyIndices_roundTripWholeForBoth(uint256 extra0, uint256 extra1, uint128 depositAmount) public {
        _seedRealizedWedge(true, RAY + bound(extra0, 0, 19 * RAY));
        _seedRealizedWedge(false, RAY + bound(extra1, 0, 19 * RAY));
        uint128 amount0 = uint128(bound(depositAmount, 1e18, GENESIS));
        uint128 amount1 = _basisAmount1(amount0);
        vm.assume(amount1 >= 1e18);

        Incumbent memory before = _incumbent();
        _mintAs(entrant, amount0, amount1);
        _assertIncumbentWhole(before);
        (uint128 out0, uint128 out1) = _burnAll(entrant);
        _assertEntrantWhole(out0, out1, amount0, amount1);
        _assertIncumbentWhole(before);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unrealizedWedge_immediateRoundTripWhole() public {
        (LoanId[] memory ids, uint256 count) = _openMaxToken0Loans();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        SideView memory v = pair.sideView(true);
        assertGt((uint256(v.reserveShares) * v.supplyIndex) / RAY, v.pricingReserve, "token0 wedge present");
        assertGt(v.totalBorrowed, 0, "wedge is unrealized (loans open)");

        Incumbent memory before = _incumbent();
        uint128 amount1 = _basisAmount1(DEPOSIT0);
        _mintAs(entrant, DEPOSIT0, amount1);
        _assertIncumbentWhole(before);
        (uint128 out0, uint128 out1) = _burnAll(entrant);
        _assertEntrantWhole(out0, out1, DEPOSIT0, amount1);
        _assertIncumbentWhole(before);

        _repayAll(ids, count);
        _assertIncumbentWhole(before);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unrealizedWedge_largeDepositRoundTripWhole() public {
        _openMaxToken0Loans();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        Incumbent memory before = _incumbent();
        uint128 amount0 = 10 * GENESIS;
        uint128 amount1 = _basisAmount1(amount0);
        _mintAs(entrant, amount0, amount1);
        (uint128 out0, uint128 out1) = _burnAll(entrant);
        _assertEntrantWhole(out0, out1, amount0, amount1);
        _assertIncumbentWhole(before);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_entrantStays_earnsOnlyPostJoinInterest() public {
        (LoanId[] memory ids, uint256 count) = _openMaxToken0Loans();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        Incumbent memory atJoin = _incumbent();
        uint256 claim0AtJoin = atJoin.claim0;
        uint256 claim1AtJoin = atJoin.claim1;
        uint256 indexAtJoin = pair.sideView(true).supplyIndex;

        uint128 amount1 = _basisAmount1(DEPOSIT0);
        _mintAs(entrant, DEPOSIT0, amount1);
        _assertIncumbentWhole(atJoin);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        _repayAll(ids, count); // realize the second year so every claim is cash-backed
        uint256 indexAtExit = pair.sideView(true).supplyIndex;
        assertGt(indexAtExit, indexAtJoin, "second year accrued");

        uint256 expectedEntrant0 = uint256(DEPOSIT0).fullMulDiv(indexAtExit, indexAtJoin);
        uint256 expectedIncumbent0 = claim0AtJoin.fullMulDiv(indexAtExit, indexAtJoin);
        assertApproxEqAbs(_claimOf(entrant, true), expectedEntrant0, ROUNDING_WEI, "entrant: deposit x growth");
        assertApproxEqAbs(_claimOf(lp, true), expectedIncumbent0, ROUNDING_WEI, "incumbent: claim x growth");
        assertApproxEqAbs(_claimOf(entrant, false), amount1, ROUNDING_WEI, "entrant token1 unchanged");
        assertApproxEqAbs(_claimOf(lp, false), claim1AtJoin, ROUNDING_WEI, "incumbent token1 unchanged");

        (uint128 out0, uint128 out1) = _burnAll(entrant);
        assertApproxEqAbs(out0, expectedEntrant0, ROUNDING_WEI, "entrant burn pays deposit x growth");
        assertApproxEqAbs(out1, amount1, ROUNDING_WEI, "entrant burn pays token1 deposit");
        assertGt(out0, DEPOSIT0, "the entrant did earn the post-join interest");
        assertApproxEqAbs(_claimOf(lp, true), expectedIncumbent0, ROUNDING_WEI, "incumbent keeps claim x growth");
        assertApproxEqAbs(_claimOf(lp, false), claim1AtJoin, ROUNDING_WEI, "incumbent token1 unchanged after exit");
    }

    function test_entrantStays_sharesPostJoinSwapAndFeeByLpShare() public {
        _seedRealizedWedge(true, 11 * RAY / 10);
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(3000, 0, 0, 0); // 30 bps LP swap fee
        uint128 amount1 = _basisAmount1(DEPOSIT0);
        _mintAs(entrant, DEPOSIT0, amount1);
        uint256 entrant0Before = _claimOf(entrant, true);
        uint256 entrant1Before = _claimOf(entrant, false);
        Incumbent memory before = _incumbent();

        _swapToken1In(50e18);

        assertGt(_claimOf(entrant, false), entrant1Before, "entrant shares the token1 inflow and fee");
        assertGt(_claimOf(lp, false), before.claim1, "incumbent shares the token1 inflow and fee");
        assertApproxEqRel(
            _claimOf(entrant, false) * before.claim1,
            _claimOf(lp, false) * entrant1Before,
            1e9,
            "token1 growth factor equal for both"
        );
        assertApproxEqRel(
            _claimOf(entrant, true) * before.claim0,
            _claimOf(lp, true) * entrant0Before,
            1e9,
            "token0 shrink factor equal for both"
        );
    }

    function test_twoEntrants_eachRoundTripWhole() public {
        _seedRealizedWedge(true, 11 * RAY / 10);
        Incumbent memory before = _incumbent();

        uint128 amount1 = _basisAmount1(DEPOSIT0);
        _mintAs(entrant, DEPOSIT0, amount1);
        uint128 second0 = 250e18;
        uint128 second1 = _basisAmount1(second0);
        _mintAs(entrant2, second0, second1);

        (uint128 out0, uint128 out1) = _burnAll(entrant);
        _assertEntrantWhole(out0, out1, DEPOSIT0, amount1);
        (uint128 out0b, uint128 out1b) = _burnAll(entrant2);
        _assertEntrantWhole(out0b, out1b, second0, second1);
        _assertIncumbentWhole(before);
    }

    function test_burnFee_isTheOnlyRoundTripCostAndGoesToIncumbents() public {
        _seedRealizedWedge(true, 11 * RAY / 10);
        uint24 burnFeePips = 5000;
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(0, 0, burnFeePips, 0);
        Incumbent memory before = _incumbent();

        uint128 amount1 = _basisAmount1(DEPOSIT0);
        _mintAs(entrant, DEPOSIT0, amount1);
        (uint128 out0, uint128 out1) = _burnAll(entrant);

        uint256 expected0 = uint256(DEPOSIT0) * (PIPS - burnFeePips) / PIPS;
        uint256 expected1 = uint256(amount1) * (PIPS - burnFeePips) / PIPS;
        assertApproxEqAbs(out0, expected0, ROUNDING_WEI, "entrant pays exactly the burn fee on token0");
        assertApproxEqAbs(out1, expected1, ROUNDING_WEI, "entrant pays exactly the burn fee on token1");
        assertApproxEqAbs(
            _claimOf(lp, true), before.claim0 + (DEPOSIT0 - expected0), ROUNDING_WEI, "incumbent gains the token0 fee"
        );
        assertApproxEqAbs(
            _claimOf(lp, false), before.claim1 + (amount1 - expected1), ROUNDING_WEI, "incumbent gains the token1 fee"
        );
    }
}
