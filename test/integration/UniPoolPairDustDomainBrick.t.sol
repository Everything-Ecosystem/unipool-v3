// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LiquidationResult, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_D, MIN_X } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolPairDustDomainBrickTest is Test {
    using FixedPointMathLib for uint256;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    uint256 internal lpMinted;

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

        (IUniPoolPair p, uint256 lpAmount) =
            createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPair(address(p));
        lpMinted = lpAmount;
    }

    function _burnAs(address from, uint256 lpAmount, address to) internal returns (uint128 amount0_, uint128 amount1_) {
        vm.prank(from);
        (amount0_, amount1_) = pair.burn(lpAmount, to);
    }

    function _openToken0Loan(uint128 borrowAmount) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * 1e18) / r0, m0, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + 40;

        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });

        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _pairsOf(UniPoolPair p) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(p));
    }

    function _valueUnits() internal view returns (uint256 value0_, uint256 value1_) {
        (,, uint256 priceScale,, uint256 prec0, uint256 prec1) = IUniPoolPair(address(pair)).getCurveParams();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        value0_ = r0 * prec0;
        value1_ = (r1 * prec1).fullMulDiv(priceScale, 1e18);
    }

    function test_burn_nearTotalBurnDustStaysLiveAndMintRevives() public {
        _burnAs(lp, lpMinted, lp);

        (uint256 value0, uint256 value1) = _valueUnits();
        assertGt(value0, 0, "dust, not zero: the proportional burn floors the residue above zero");
        assertLt(FixedPointMathLib.max(value0, value1), MIN_X, "the residue sits below the absolute MIN_X domain");
        (,,, uint256 cachedD,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertGt(cachedD, 0, "invariantD stays nonzero (scaled, not re-solved) - advanceBand does not early-out");

        (uint256 pbBefore, uint256 psBefore) = IUniPoolPair(address(pair)).getPriceBand();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        (uint256 pbAfter, uint256 psAfter) = IUniPoolPair(address(pair)).getPriceBand();
        assertEq(pbAfter, pbBefore, "the unpriceable dust state FREEZES the band upper anchor");
        assertEq(psAfter, psBefore, "and the lower anchor - skipped advance, not a decay onto garbage");
        IUniPoolPair(address(pair)).previewReserves();

        (uint256 r0d, uint256 r1d) = IUniPoolPair(address(pair)).getReserves();
        address lp2 = address(0x11F2);
        uint128 a0 = uint128(r0d * 1e21);
        uint128 a1 = uint128(r1d * 1e21);
        token0.mint(lp2, a0);
        token1.mint(lp2, a1);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        uint256 revived = pair.mint(a0, a1, lp2, "");
        vm.stopPrank();
        assertGt(revived, 0, "the proportional mint revives the dust pool (no dead end)");

        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        assertEq(r0, r0d + a0, "token0 reserve restored to a healthy scale");
        assertEq(r1, r1d + a1, "token1 reserve restored to a healthy scale");
    }

    function test_placements_onASubMinDPool_revertInTheSolverUntilAMintRevivesIt() public {
        _burnAs(lp, lpMinted, lp);
        (,,, uint256 cachedD,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertLt(cachedD, MIN_D, "the near-total burn leaves D under MIN_D");
        address maker = address(0x3A4E);
        token0.mint(maker, 2e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);

        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        pair.placeOrderTracked(true, 0, 1e18, false, address(0));
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        pair.placeLiquidity(0, 1e18, 0, 0, address(0));
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        IUniPoolPair(address(pair)).previewLiquidityDeposit(0, 1e18, 0);
        vm.stopPrank();

        (uint256 r0d, uint256 r1d) = IUniPoolPair(address(pair)).getReserves();
        address lp2 = address(0x11F2);
        token0.mint(lp2, r0d * 1e21);
        token1.mint(lp2, r1d * 1e21);
        vm.startPrank(lp2);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(uint128(r0d * 1e21), uint128(r1d * 1e21), lp2, "");
        vm.stopPrank();

        vm.prank(maker);
        (uint256 orderId,) = pair.placeOrderTracked(true, 0, 1e18, false, address(0));
        assertGt(orderId, 0, "the mint's re-solve heals the placement doors");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidate_subMinDBalancedWindowSparesHealthyLoanInsteadOfMassLiquidating() public {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        factory.setFees(lpSwapFeePips, protocolSwapFeePips, 0, 0, 0, 0, 0, _pairsOf(pair));

        LoanId loanId = _openToken0Loan(1e18);
        token0.mint(owner, 5e18);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 5e18, address(0));

        token1.mint(owner, 2000e18);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 2000e18, amountOut: 0, isToken0Out: true, to: owner, callBackData: "" }));

        uint256 ts = lpOf(address(pair)).totalSupply();
        (uint256 r0,) = IUniPoolPair(address(pair)).getReserves();
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(ts - ts.fullMulDiv(2e12, r0), lp);

        (uint256 value0, uint256 value1) = _valueUnits();
        uint256 hi = FixedPointMathLib.max(value0, value1);
        assertGe(hi, MIN_X, "the refused burn left the pair inside tryGetD's absolute acceptance");
        assertGe(200 * hi, MIN_D, "and outside the sub-MIN_D window it would have committed");

        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertEq(res.liquidatedTicks0 + res.liquidatedTicks1, 0, "the band-priced pass sweeps nothing: no tick is due");
        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 1, "the loan survives, on a pair that can still price it");
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).owner, borrower, "loan intact, not written off");
    }
}
