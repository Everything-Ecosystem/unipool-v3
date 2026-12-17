// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    BorrowParams,
    FeeParams,
    FillTickParams,
    LoanId,
    LoanParams,
    PairCreationConfig,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { BPS_TO_PIPS, PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolQuoterBounds as QuoterBounds } from "../../src/libraries/UniPoolQuoterBounds.sol";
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
import { LiveLoans } from "../utils/LoanLists.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPair, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig, logUniform } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract CapacityRoundTrip is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN0;

    uint128 internal supplyAssets;
    uint128 internal swapIn;
    uint256 public swapOut;

    constructor(IUniPoolPair pair, IERC20 token0, IERC20 token1) {
        PAIR = pair;
        TOKEN0 = token0;
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function flashSupplySwapUnlend(uint128 assets, uint128 amountIn) external {
        supplyAssets = assets;
        swapIn = amountIn;
        PAIR.flashLoan(address(TOKEN0), assets, "");
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata) external {
        PAIR.lendAssets(true, supplyAssets, address(0));
        uint256 balanceBefore = TOKEN0.balanceOf(address(this));
        PAIR.swap(
            SwapParams({ amountIn: swapIn, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
        );
        swapOut = TOKEN0.balanceOf(address(this)) - balanceBefore;
        (, uint128 shares,) = PAIR.getSupplyPosition(address(this), true);
        PAIR.unlendShares(true, shares, address(0));
    }
}

contract UniPoolPairDynamicFeeTest is Test {
    uint24 internal constant MID_LP_PIPS = 42_500;

    uint24 internal constant POOL_PIPS = 7500;

    uint24 internal constant OUT_LP_PIPS = 140_000;

    uint64 internal constant SWAP_FEE_GAMMA = 23e14;

    address internal owner = address(this);

    address internal feeCollector = address(0xFEE);

    address internal lp = address(0xA11CE);

    address internal taker = address(0xB0B);

    address internal attacker = address(0xBAD);

    MockERC20 internal token0;

    MockERC20 internal token1;

    UniPoolFactory internal factory;

    UniPoolPair internal pair;

    uint24 internal constant LP_PIPS = 42_500;

    uint24 internal constant STATIC_PIPS = LP_PIPS + POOL_PIPS;

    uint16 internal constant PENALTY_BPS = 1500;

    uint24 internal constant PENALTY_PIPS = uint24(PENALTY_BPS * BPS_TO_PIPS);

    uint16 internal constant KINK_BPS = 10_000;

    uint16 internal constant BORROW_LIMIT_BPS = 8500;

    uint24 internal constant UTIL_MAX_PIPS = 90_000;

    address internal borrower = address(0xB0B0);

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

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPair(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs) {
        pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
    }

    function _noPairs() internal pure returns (IUniPoolPair[] memory pairs) {
        pairs = new IUniPoolPair[](0);
    }

    function _enableDynamicFee(uint24 outPips, uint64 gamma) internal {
        factory.setDynamicFee(outPips, gamma, _pairs());
    }

    function _liveCurve() internal view returns (CryptoSwapMath.CurveState memory st) {
        (uint128 r0, uint128 r1,) = IUniPoolPair(address(pair)).getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        st = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _liveFees() internal view returns (FeeParams memory fees) {
        (,, fees) = IUniPoolPair(address(pair)).getReservesAndFees();
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal returns (uint256 out) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        MockERC20 tout = isToken0Out ? token0 : token1;
        tin.mint(taker, amountIn);
        uint256 balOutBefore = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out = tout.balanceOf(taker) - balOutBefore;
    }

    function _imbalance() internal {
        _swap(400_000e18, true);
    }

    function test_setDynamicFee_updatesPairAndEmits() public {
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.DynamicFeeUpdated(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);

        (uint24 outPips, uint64 gamma) = IUniPoolPair(address(pair)).getDynamicFeeParams();
        assertEq(outPips, OUT_LP_PIPS);
        assertEq(gamma, SWAP_FEE_GAMMA);
    }

    function test_setDynamicFee_revertsOnEmptyPairs() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA, _noPairs());
    }

    function test_setDynamicFee_revertsWhenNotConfigurator() public {
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, attacker, keccak256("CONFIGURATOR_ROLE")
            )
        );
        factory.setDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA, _pairs());
    }

    function test_setDynamicFee_revertsWhenGammaAboveMax() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setDynamicFee(OUT_LP_PIPS, uint64(1e18) + 1, _pairs());
    }

    function test_setDynamicFee_revertsWhenOutBelowMid() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setDynamicFee(MID_LP_PIPS - 1, SWAP_FEE_GAMMA, _pairs());
    }

    function test_setDynamicFee_revertsWhenWorstFeeReachesPenalty() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setDynamicFee(150_000 - POOL_PIPS, SWAP_FEE_GAMMA, _pairs());

        _enableDynamicFee(150_000 - POOL_PIPS - 1, SWAP_FEE_GAMMA);
    }

    function test_setDynamicFee_disableSkipsBoundsAndRestoresStaticRate() public {
        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        _imbalance();
        uint24 dynamicRate = FeesLib._totalSwapFeePips(_liveCurve(), 1, 10_000e18, _liveFees());
        assertGt(dynamicRate, MID_LP_PIPS + POOL_PIPS);

        factory.setDynamicFee(0, 0, _pairs());
        uint24 staticRate = FeesLib._totalSwapFeePips(_liveCurve(), 1, 10_000e18, _liveFees());
        assertEq(staticRate, MID_LP_PIPS + POOL_PIPS);
    }

    function test_setFees_revertsWhenMidAboveOutWithDynamicOn() public {
        _enableDynamicFee(85_000, SWAP_FEE_GAMMA);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setFees(85_100, POOL_PIPS, 1000, 0, 0, 0, 0, _pairs());

        factory.setFees(85_000, POOL_PIPS, 1000, 0, 0, 0, 0, _pairs());
    }

    /// @notice `setFees` refuses a static LP fee under `MIN_LP_SWAP_FEE_PIPS` and accepts exactly the floor.
    function test_setFees_revertsBelowLpFeeFloor() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryLpSwapFeeBelowFloor.selector);
        factory.setFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS - 1, POOL_PIPS, 1000, 0, 0, 0, 0, _pairs());
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryLpSwapFeeBelowFloor.selector);
        factory.setFees(0, POOL_PIPS, 1000, 0, 0, 0, 0, _pairs());

        factory.setFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, POOL_PIPS, 1000, 0, 0, 0, 0, _pairs());
        (uint24 lpSwapFeePips,,) = IUniPoolPair(address(pair)).getFeesPips();
        assertEq(lpSwapFeePips, FactoryConstants.MIN_LP_SWAP_FEE_PIPS, "floor value accepted verbatim");
    }

    function test_setLiquidationPenaltyBps_checksWorstCaseFee() public {
        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setLiquidationPenaltyBps(uint16((OUT_LP_PIPS + POOL_PIPS) / BPS_TO_PIPS), _pairs());

        factory.setLiquidationPenaltyBps(uint16((OUT_LP_PIPS + POOL_PIPS) / BPS_TO_PIPS + 1), _pairs());
    }

    function test_swapFee_balancedPoolChargesMid() public {
        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        uint24 rate = FeesLib._totalSwapFeePips(_liveCurve(), 0, 1000e18, _liveFees());
        assertGe(rate, MID_LP_PIPS + POOL_PIPS);
        assertLe(rate, MID_LP_PIPS + POOL_PIPS + 100);
    }

    function test_swapFee_directionAsymmetryAfterImbalance() public {
        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        _imbalance();

        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees = _liveFees();

        uint24 rateImproving = FeesLib._totalSwapFeePips(curve, 0, 50_000e18, fees);
        uint24 rateWorsening = FeesLib._totalSwapFeePips(curve, 1, 25_000e18, fees);

        assertLt(rateImproving, rateWorsening);
        assertGe(rateImproving, MID_LP_PIPS + POOL_PIPS);
        assertLe(rateWorsening, OUT_LP_PIPS + POOL_PIPS);
    }

    function test_swap_dynamicFeeQuoteMatchesExecution_bothDirections() public {
        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        _imbalance();

        uint128 amountIn = 10_000e18;
        uint128 predictedToken0Out = FeesLib.getAmountOut(_liveCurve(), true, amountIn, _liveFees());
        assertEq(_swap(amountIn, true), predictedToken0Out);

        uint128 predictedToken1Out = FeesLib.getAmountOut(_liveCurve(), false, amountIn, _liveFees());
        assertEq(_swap(amountIn, false), predictedToken1Out);
    }

    function test_swap_dynamicChargesMoreThanStaticInWorseningDirection() public {
        _imbalance();

        uint256 snap = vm.snapshotState();
        uint256 outStatic = _swap(10_000e18, true);
        vm.revertToState(snap);

        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        uint256 outDynamic = _swap(10_000e18, true);

        assertLt(outDynamic, outStatic);
    }

    function testFuzz_getAmountIn_alwaysSufficientWithDynamicFee(uint128 amountOut, bool isToken0Out) public {
        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        _imbalance();
        vm.warp(vm.getBlockTimestamp() + 121);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();

        amountOut = uint128(bound(amountOut, 1e18, 200_000e18));
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees = _liveFees();

        uint128 requiredIn = FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
        uint128 achievedOut = FeesLib.getAmountOut(curve, isToken0Out, requiredIn, fees);

        // the fee-layer gross-up never under-quotes (the rate loop exits only when the exec rate is covered); the
        // residual one-sided wobble is the getDx/getDy Newton round-trip tolerance, same as the static inverse fuzz
        assertGe(achievedOut, amountOut - amountOut / 1e9 - 1);
        assertApproxEqRel(achievedOut, amountOut, 1e16);
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_getAmountIn_coversADustTargetWithDynamicFee(uint256 targetSeed, bool isToken0Out) public {
        _imbalanceThenSettleTheBand();
        _assertDustTargetCovered(isToken0Out, uint128(logUniform(targetSeed, 1, 1e18 - 1)));
    }

    /// forge-config: default.fuzz.runs = 128
    /// forge-config: ci.fuzz.runs = 128
    function testFuzz_quoteAmountIn_deliversADustTargetWithDynamicFee(uint256 targetSeed, bool isToken0Out) public {
        _imbalanceThenSettleTheBand();
        _assertDustExactOutDelivered(isToken0Out, uint128(logUniform(targetSeed, 1, 1e18 - 1)));
    }

    function test_quoteAmountIn_deliversTheDustEdgeTargetsWithDynamicFee() public {
        _imbalanceThenSettleTheBand();
        uint128[3] memory targets = [uint128(1), 2, 1e18 - 1];
        for (uint256 k; k < targets.length; ++k) {
            _assertDustTargetCovered(true, targets[k]);
            _assertDustTargetCovered(false, targets[k]);
            _assertDustExactOutDelivered(true, targets[k]);
            _assertDustExactOutDelivered(false, targets[k]);
        }
    }

    function _imbalanceThenSettleTheBand() internal {
        _enableDynamicFee(OUT_LP_PIPS, SWAP_FEE_GAMMA);
        _imbalance();
        vm.warp(vm.getBlockTimestamp() + 121);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
    }

    function _what(bool isToken0Out, uint128 target) internal pure returns (string memory what_) {
        what_ = string.concat(isToken0Out ? "token0 out, target " : "token1 out, target ", vm.toString(target));
    }

    function _assertDustTargetCovered(bool isToken0Out, uint128 amountOut) internal view {
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees = _liveFees();
        uint128 requiredIn = FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
        uint128 achievedOut = FeesLib.getAmountOut(curve, isToken0Out, requiredIn, fees);
        string memory what = _what(isToken0Out, amountOut);
        assertGe(achievedOut, amountOut, string.concat(what, ": the input never under-quotes a dust target"));
        assertLe(
            requiredIn,
            _marginedInputCeiling(curve, isToken0Out, amountOut, fees),
            string.concat(what, ": the input stays within the stated precision margin, grossed up at the rate bound")
        );
    }

    function _marginedInputCeiling(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) internal pure returns (uint256 gross_) {
        (uint256 solvedD,) = CryptoSwapMath._trySolveReserveD(curve);
        (, CryptoSwapMath.CurveState memory basis) =
            FeesLib.getAmountInAndBasisAtSolvedD(curve, isToken0Out, amountOut, fees, solvedD);
        uint256 dx = CryptoSwapMath._getDx(basis, isToken0Out ? 1 : 0, isToken0Out ? 0 : 1, amountOut);
        uint256 net = dx + FixedPointMathLib.max(dx / 1e14, (isToken0Out ? basis.reserve1 : basis.reserve0) / 1e16) + 1;
        uint256 bound = uint256(fees.swapFeeGamma == 0 ? fees.lpSwapFeePips : fees.lpSwapOutFeePips)
            + fees.protocolSwapFeePips + fees.utilizationFeeMaxPips;
        gross_ = (net * PIPS + PIPS - bound - 1) / (PIPS - bound);
    }

    function _assertDustExactOutDelivered(bool isToken0Out, uint128 target) internal {
        string memory what = _what(isToken0Out, target);
        (uint128 amountIn, uint128 delivered) = IUniPoolPair(address(pair)).quoteAmountIn(isToken0Out, target);
        assertGe(delivered, target, string.concat(what, ": the exact-out quote names at least the target"));
        (uint128 quotedOut,,,) = IUniPoolPair(address(pair)).quoteAmountOut(isToken0Out, amountIn);
        assertEq(quotedOut, delivered, string.concat(what, ": the exact-out quote is its own input's output"));
        uint256 snap = vm.snapshotState();
        assertEq(_swap(amountIn, isToken0Out), delivered, string.concat(what, ": the swap delivers the quote"));
        vm.revertToState(snap);
        assertLe(
            amountIn,
            QuoterBounds._amountInCeiling(_liveCurve(), isToken0Out, target, _liveFees()),
            string.concat(what, ": the exact-out input never exceeds the quoter's curve-only ceiling")
        );
    }

    function _enableUtilizationFee(uint24 maxPips) internal {
        factory.setUtilizationFee(maxPips, KINK_BPS, _pairs());
    }

    function _feesWith(uint24 maxPips, uint16 startBps, uint256 free0, uint256 free1)
        internal
        view
        returns (FeeParams memory fees)
    {
        fees = _liveFees();
        fees.utilizationFeeMaxPips = maxPips;
        fees.utilizationStartBps = startBps;
        fees.freeReserve0 = free0;
        fees.freeReserve1 = free1;
    }

    function _swapSplit(uint128 amountIn, uint256 parts) internal returns (uint256 out) {
        for (uint256 k; k < parts; k++) {
            out += _swap(amountIn / uint128(parts), true);
        }
    }

    function _tryBorrowToken0(uint128 amount, int16 margin) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r1 * 1e18) / r0,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 10_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
        } catch { }
        vm.stopPrank();
    }

    function _grossBorrowed0() internal view returns (uint256 gross_) {
        int128 front = IUniPoolPair(address(pair)).getFrontedYield(true);
        gross_ = IUniPoolPair(address(pair)).getTotalBorrowed0() + (front > 0 ? uint256(uint128(front)) : 0);
    }

    function _reserve0() internal view returns (uint256 reserve0_) {
        (reserve0_,) = IUniPoolPair(address(pair)).getReserves();
    }

    function _utilizationBps0() internal view returns (uint256) {
        return _grossBorrowed0() * 10_000 / IUniPoolPair(address(pair)).getSideCap(true);
    }

    function _borrowToken0ToUtilization(uint256 targetBps) internal {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        for (uint256 m; m < 120; m++) {
            uint256 goal = IUniPoolPair(address(pair)).getSideCap(true) * targetBps / 10_000;
            uint256 gross = _grossBorrowed0();
            if (gross + goal / 2000 >= goal) return;
            uint256 chunk = goal - gross;
            _tryBorrowToken0(uint128(chunk < 60_000e18 ? chunk : 60_000e18), int16(uint16(m * 6)));
        }
        revert("setup: the ladder never reached the target utilization");
    }

    function _placeToken0Wall(int24 tick, uint128 amount) internal {
        token0.mint(lp, amount);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _fillTick(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (uint128 out_, uint128 used_) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        (out_, used_) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _displaceTheSellAnchorThenWait(uint256 elapsed) internal {
        _swap(300_000e18, false);
        vm.warp(vm.getBlockTimestamp() + elapsed);
    }

    function _projectedRate(uint128 amountIn) internal view returns (uint24) {
        return FeesLib._totalSwapFeePips(_liveCurve(), 1, amountIn, _liveFees());
    }

    function _storedBandRate(uint128 amountIn) internal view returns (uint24) {
        FeeParams memory fees = _liveFees();
        (fees.priceBuy, fees.priceSell) = IUniPoolPair(address(pair)).getPriceBand();
        return FeesLib._totalSwapFeePips(_liveCurve(), 1, amountIn, fees);
    }

    function _lendToken0(address supplier, uint128 assets) internal {
        token0.mint(supplier, assets);
        vm.startPrank(supplier);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, assets, address(0));
        vm.stopPrank();
    }

    function _modelSurchargeToken0Out(FeeParams memory fees, uint256 reserve0, uint256 amountIn)
        internal
        pure
        returns (uint256)
    {
        uint256 attributed = reserve0 - fees.freeReserve0;
        uint256 drain = (amountIn * fees.priceSell + 1e18 - 1) / 1e18;
        uint256 reserveAfter = drain < fees.freeReserve0 ? reserve0 - drain : attributed;
        uint256 before = Availability._utilizationFeePipsAt(
            attributed, reserve0, fees.utilizationStartBps, fees.utilizationFeeMaxPips
        );
        uint256 after_ = Availability._utilizationFeePipsAt(
            attributed, reserveAfter, fees.utilizationStartBps, fees.utilizationFeeMaxPips
        );
        return (before + after_ + 1) / 2;
    }

    function test_setUtilizationFee_updatesPairAndEmits() public {
        (uint24 maxBefore, uint16 kinkBefore) = IUniPoolPair(address(pair)).getUtilizationFee();
        assertEq(maxBefore, 0);
        assertEq(kinkBefore, DefaultPairConfig.UTILIZATION_KINK_BPS);
        assertEq(kinkBefore, 10_000);

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.UtilizationFeeUpdated(UTIL_MAX_PIPS, 10_500);
        factory.setUtilizationFee(UTIL_MAX_PIPS, 10_500, _pairs());

        (uint24 maxAfter, uint16 kinkAfter) = IUniPoolPair(address(pair)).getUtilizationFee();
        assertEq(maxAfter, UTIL_MAX_PIPS);
        assertEq(kinkAfter, 10_500);
    }

    function test_setUtilizationFee_revertsOnEmptyPairs() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setUtilizationFee(UTIL_MAX_PIPS, KINK_BPS, _noPairs());
    }

    function test_setUtilizationFee_revertsWhenNotConfigurator() public {
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, attacker, keccak256("CONFIGURATOR_ROLE")
            )
        );
        factory.setUtilizationFee(UTIL_MAX_PIPS, KINK_BPS, _pairs());
    }

    function test_setUtilizationFee_revertsWhenKinkBelowTheBorrowCap() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryUtilizationKinkBelowCap.selector);
        factory.setUtilizationFee(UTIL_MAX_PIPS, 9999, _pairs());

        factory.setUtilizationFee(UTIL_MAX_PIPS, 10_000, _pairs());
        (, uint16 kink) = IUniPoolPair(address(pair)).getUtilizationFee();
        assertEq(kink, 10_000);

        factory.setUtilizationFee(UTIL_MAX_PIPS, 12_000, _pairs());
        (, kink) = IUniPoolPair(address(pair)).getUtilizationFee();
        assertEq(kink, 12_000);
    }

    function test_setUtilizationFee_revertsWhenWorstFeeReachesPenalty() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setUtilizationFee(PENALTY_PIPS - STATIC_PIPS, KINK_BPS, _pairs());

        _enableUtilizationFee(PENALTY_PIPS - STATIC_PIPS - 100);
    }

    function test_setUtilizationFee_disableSkipsBounds() public {
        _enableUtilizationFee(UTIL_MAX_PIPS);
        factory.setLiquidationPenaltyBps(uint16((STATIC_PIPS + UTIL_MAX_PIPS) / BPS_TO_PIPS + 1), _pairs());

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setUtilizationFee(UTIL_MAX_PIPS + 100, KINK_BPS, _pairs());

        factory.setUtilizationFee(0, KINK_BPS, _pairs());
        (uint24 maxAfter,) = IUniPoolPair(address(pair)).getUtilizationFee();
        assertEq(maxAfter, 0);
    }

    function test_setFees_countsUtilizationSurcharge() public {
        _enableUtilizationFee(UTIL_MAX_PIPS);

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setFees(PENALTY_PIPS - POOL_PIPS - UTIL_MAX_PIPS, POOL_PIPS, 1000, 0, 0, 0, 0, _pairs());

        factory.setFees(PENALTY_PIPS - POOL_PIPS - UTIL_MAX_PIPS - 100, POOL_PIPS, 1000, 0, 0, 0, 0, _pairs());
    }

    function test_setDynamicFee_countsUtilizationSurcharge() public {
        _enableUtilizationFee(UTIL_MAX_PIPS);

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setDynamicFee(PENALTY_PIPS - POOL_PIPS - UTIL_MAX_PIPS, 23e14, _pairs());

        factory.setDynamicFee(PENALTY_PIPS - POOL_PIPS - UTIL_MAX_PIPS - 100, 23e14, _pairs());
    }

    function test_setLiquidationPenaltyBps_countsUtilizationSurcharge() public {
        _enableUtilizationFee(UTIL_MAX_PIPS);

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setLiquidationPenaltyBps(uint16((STATIC_PIPS + UTIL_MAX_PIPS) / BPS_TO_PIPS), _pairs());

        factory.setLiquidationPenaltyBps(uint16((STATIC_PIPS + UTIL_MAX_PIPS) / BPS_TO_PIPS + 1), _pairs());
    }

    function test_createPairWithConfig_validatesAndStoresUtilizationFee() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.utilizationFeeMaxPips = PENALTY_PIPS - STATIC_PIPS;
        config.fees.utilizationKinkBps = KINK_BPS;

        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        tokenC.mint(owner, 1_000_000e18);
        tokenC.approve(address(factory), type(uint256).max);
        token0.mint(owner, 1_000_000e18);

        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.createPairWithConfig(address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp, config);

        config.fees.utilizationFeeMaxPips = PENALTY_PIPS - STATIC_PIPS - 100;
        config.fees.utilizationKinkBps = 9999;
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryUtilizationKinkBelowCap.selector);
        factory.createPairWithConfig(address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp, config);

        config.fees.utilizationKinkBps = 10_500;
        config = atMinTickBuffer(factory, 10_000, config);
        (IUniPoolPair newPair,) = createOpenPairWithConfig(
            factory, address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp, config
        );
        (uint24 storedMax, uint16 storedKink) = newPair.getUtilizationFee();
        assertEq(storedMax, PENALTY_PIPS - STATIC_PIPS - 100);
        assertEq(storedKink, 10_500);
    }

    function test_utilizationStartBps_mapsTheKinkThroughTheBorrowLimit() public pure {
        assertEq(Availability._utilizationStartBps(10_000, 8500), 8500);
        assertEq(Availability._utilizationStartBps(11_000, 8500), 9350);
        assertEq(Availability._utilizationStartBps(10_000, 7500), 7500);
        assertEq(Availability._utilizationStartBps(20_000, 8500), 17_000);
    }

    function test_utilizationFeePipsAt_zeroAtOrBelowTheStart() public pure {
        assertEq(Availability._utilizationFeePipsAt(0, 1_000_000e18, 8500, UTIL_MAX_PIPS), 0);
        assertEq(Availability._utilizationFeePipsAt(0, 0, 8500, UTIL_MAX_PIPS), 0);
        assertEq(Availability._utilizationFeePipsAt(500_000e18, 1_000_000e18, 8500, UTIL_MAX_PIPS), 0);
        assertEq(Availability._utilizationFeePipsAt(850_000e18, 1_000_000e18, 8500, UTIL_MAX_PIPS), 0);
        assertEq(Availability._utilizationFeePipsAt(850_000e18 + 1, 1_000_000e18, 8500, UTIL_MAX_PIPS), 1);
    }

    function test_utilizationFeePipsAt_linearToTheMaxAtFullDepletion() public pure {
        assertEq(Availability._utilizationFeePipsAt(925_000e18, 1_000_000e18, 8500, UTIL_MAX_PIPS), 45_000);
        assertEq(Availability._utilizationFeePipsAt(1_000_000e18 - 1, 1_000_000e18, 8500, UTIL_MAX_PIPS), UTIL_MAX_PIPS);
        assertEq(Availability._utilizationFeePipsAt(1_000_000e18, 1_000_000e18, 8500, UTIL_MAX_PIPS), UTIL_MAX_PIPS);
        assertEq(Availability._utilizationFeePipsAt(1_000_000e18, 0, 8500, UTIL_MAX_PIPS), UTIL_MAX_PIPS);
    }

    function test_utilizationFeePipsAt_neverRampsFromAStartAtOrAboveBps() public pure {
        assertEq(Availability._utilizationFeePipsAt(1_000_000e18, 1_000_000e18, 10_000, UTIL_MAX_PIPS), 0);
        assertEq(Availability._utilizationFeePipsAt(1_000_000e18, 1_000_000e18, 17_000, UTIL_MAX_PIPS), 0);
    }

    function testFuzz_utilizationFeePipsAt_monotoneInDepletionAndBounded(
        uint128 reserve,
        uint128 attributedLow,
        uint128 attributedHigh,
        uint128 drain,
        uint16 startBps
    ) public pure {
        reserve = uint128(bound(reserve, 1, 1e30));
        attributedLow = uint128(bound(attributedLow, 0, reserve));
        attributedHigh = uint128(bound(attributedHigh, attributedLow, reserve));
        drain = uint128(bound(drain, 0, reserve - attributedHigh));
        startBps = uint16(bound(startBps, 0, 12_000));

        uint256 low = Availability._utilizationFeePipsAt(attributedLow, reserve, startBps, UTIL_MAX_PIPS);
        uint256 high = Availability._utilizationFeePipsAt(attributedHigh, reserve, startBps, UTIL_MAX_PIPS);
        uint256 drained = Availability._utilizationFeePipsAt(attributedHigh, reserve - drain, startBps, UTIL_MAX_PIPS);

        assertLe(low, high);
        assertLe(high, drained);
        assertLe(drained, UTIL_MAX_PIPS);
    }

    function test_utilizationFee_zeroWhenDisabled() public view {
        FeeParams memory fees = _feesWith(0, 0, 0, 0);
        assertEq(FeesLib._totalSwapFeePips(_liveCurve(), 1, 10_000e18, fees), STATIC_PIPS);
        assertEq(FeesLib._totalSwapFeePips(_liveCurve(), 0, 10_000e18, fees), STATIC_PIPS);
    }

    function test_utilizationFee_chargesOnlyTheDrainedOutSide() public view {
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees = _feesWith(UTIL_MAX_PIPS, BORROW_LIMIT_BPS, curve.reserve0 / 10, curve.reserve1);

        assertGt(FeesLib._totalSwapFeePips(curve, 1, 10_000e18, fees), STATIC_PIPS);
        assertEq(FeesLib._totalSwapFeePips(curve, 0, 10_000e18, fees), STATIC_PIPS);
    }

    function test_utilizationFee_isTheRampMeanOverTheSwapDrain() public view {
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        uint256 free0 = curve.reserve0 * 16 / 100;
        FeeParams memory fees = _feesWith(UTIL_MAX_PIPS, BORROW_LIMIT_BPS, free0, curve.reserve1);

        for (uint256 k = 1; k <= 8; k++) {
            uint256 amountIn = 10_000e18 * k * k;
            uint256 expected = _modelSurchargeToken0Out(fees, curve.reserve0, amountIn);
            assertEq(FeesLib._totalSwapFeePips(curve, 1, amountIn, fees), STATIC_PIPS + expected);
        }
    }

    function test_utilizationFee_risesWithTheSwapDrainUpToTheMax() public view {
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        uint256 free0 = curve.reserve0 * 14 / 100;
        FeeParams memory fees = _feesWith(UTIL_MAX_PIPS, BORROW_LIMIT_BPS, free0, curve.reserve1);

        uint256 preRate = Availability._utilizationFeePipsAt(curve.reserve0 - free0, curve.reserve0, 8500, 90_000);
        uint24 small = FeesLib._totalSwapFeePips(curve, 1, 1000e18, fees);
        uint24 mid = FeesLib._totalSwapFeePips(curve, 1, 60_000e18, fees);
        uint24 drained = FeesLib._totalSwapFeePips(curve, 1, 400_000e18, fees);

        assertGe(small, STATIC_PIPS + preRate);
        assertGt(mid, small);
        assertGt(drained, mid);
        assertEq(drained, STATIC_PIPS + (preRate + UTIL_MAX_PIPS + 1) / 2);
    }

    function testFuzz_utilizationFee_nonDecreasingInAmountIn(uint128 amountLow, uint128 amountHigh, uint16 freeBps)
        public
        view
    {
        amountLow = uint128(bound(amountLow, 1, 1_000_000e18));
        amountHigh = uint128(bound(amountHigh, amountLow, 1_000_000e18));
        freeBps = uint16(bound(freeBps, 0, 10_000));

        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees =
            _feesWith(UTIL_MAX_PIPS, BORROW_LIMIT_BPS, uint256(curve.reserve0) * freeBps / 10_000, curve.reserve1);

        uint24 low = FeesLib._totalSwapFeePips(curve, 1, amountLow, fees);
        uint24 high = FeesLib._totalSwapFeePips(curve, 1, amountHigh, fees);
        assertLe(low, high);
        assertLe(high, STATIC_PIPS + UTIL_MAX_PIPS);
    }

    function testFuzz_getAmountIn_neverUnderQuotesWithTheSurcharge(uint128 amountOut, uint16 freeBps, bool isToken0Out)
        public
        view
    {
        amountOut = uint128(bound(amountOut, 1e18, 200_000e18));
        freeBps = uint16(bound(freeBps, 0, 10_000));

        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees = _feesWith(
            UTIL_MAX_PIPS,
            BORROW_LIMIT_BPS,
            uint256(curve.reserve0) * freeBps / 10_000,
            uint256(curve.reserve1) * freeBps / 10_000
        );

        uint128 requiredIn = FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
        uint128 achievedOut = FeesLib.getAmountOut(curve, isToken0Out, requiredIn, fees);

        assertGe(achievedOut, amountOut - amountOut / 1e9 - 1);
    }

    function test_feeParams_carryTheLiveFreeReservesOnlyWhileEnabled() public {
        _borrowToken0ToUtilization(9000);
        FeeParams memory disabled = _liveFees();
        assertEq(disabled.utilizationFeeMaxPips, 0);
        assertEq(disabled.utilizationStartBps, 0);
        assertEq(disabled.freeReserve0, 0);
        assertEq(disabled.freeReserve1, 0);

        _enableUtilizationFee(UTIL_MAX_PIPS);
        FeeParams memory fees = _liveFees();
        assertEq(fees.utilizationFeeMaxPips, UTIL_MAX_PIPS);
        assertEq(fees.utilizationStartBps, BORROW_LIMIT_BPS);
        assertEq(fees.freeReserve0, IUniPoolPair(address(pair)).getFreeReserve(true));
        assertEq(fees.freeReserve1, IUniPoolPair(address(pair)).getFreeReserve(false));
        assertLt(fees.freeReserve0, _reserve0());
    }

    function test_swap_noSurchargeWhileTheSwapStaysWithinTheBorrowCap() public {
        _borrowToken0ToUtilization(9000);
        uint128 amountIn = 10_000e18;

        uint256 snap = vm.snapshotState();
        uint256 outDisabled = _swap(amountIn, true);
        vm.revertToState(snap);

        _enableUtilizationFee(UTIL_MAX_PIPS);
        assertEq(FeesLib._totalSwapFeePips(_liveCurve(), 1, amountIn, _liveFees()), STATIC_PIPS);
        assertEq(_swap(amountIn, true), outDisabled);
    }

    function test_swap_drainPastTheBorrowCapPaysTheRampMeanAndQuotesExactly() public {
        _borrowToken0ToUtilization(9990);
        uint128 amountIn = 100_000e18;

        uint256 snap = vm.snapshotState();
        uint256 outDisabled = _swap(amountIn, true);
        vm.revertToState(snap);

        _enableUtilizationFee(UTIL_MAX_PIPS);
        FeeParams memory fees = _liveFees();
        uint24 rate = FeesLib._totalSwapFeePips(_liveCurve(), 1, amountIn, fees);
        assertEq(rate, STATIC_PIPS + _modelSurchargeToken0Out(fees, _reserve0(), amountIn));
        assertGt(rate, STATIC_PIPS);

        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);
        uint128 predicted = FeesLib.getAmountOut(_liveCurve(), true, amountIn, fees);
        uint256 executed = _swap(amountIn, true);
        assertEq(executed, quoted);
        assertEq(executed, predicted);
        assertLt(executed, outDisabled);
        assertGt(_utilizationBps0(), 10_000);
    }

    function test_quoteAmountIn_neverUnderQuotesADrainPastTheBorrowCap() public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        uint128 amountOut = 150_000e18;

        (uint128 amountIn,) = IUniPoolPair(address(pair)).quoteAmountIn(true, amountOut);
        assertGe(_swap(amountIn, true), amountOut);
    }

    function test_quoteAmountOut_matchesTheSwapOnceTheBandAdvancesIntoTheSurcharge() public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _displaceTheSellAnchorThenWait(240);
        uint128 amountIn = 150_000e18;
        assertGt(_projectedRate(amountIn), _storedBandRate(amountIn), "the band advance must feed the surcharge");

        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);
        assertEq(_swap(amountIn, true), quoted);
    }

    function test_quoteAmountIn_neverUnderQuotesOnceTheBandAdvancesIntoTheSurcharge() public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _displaceTheSellAnchorThenWait(240);
        uint128 amountOut = 286_000e18;

        (uint128 amountIn, uint128 outDelivered) = IUniPoolPair(address(pair)).quoteAmountIn(true, amountOut);
        assertGt(_projectedRate(amountIn), _storedBandRate(amountIn), "the band advance must feed the surcharge");
        uint256 got = _swap(amountIn, true);
        assertGe(got, amountOut);
        assertEq(got, outDelivered);
    }

    function test_quoteFillTick_matchesTheFillOnceTheBandAdvancesIntoTheSurcharge() public {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 tick = TickMath._calcTickAtPrice(r0 * 1e18 / r1, TickMath.Rounding.Down, OnePercentGrid.GRID) - 2;
        _placeToken0Wall(tick, 300_000e18);
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _displaceTheSellAnchorThenWait(240);
        uint128 amountIn = 150_000e18;
        assertGt(_projectedRate(amountIn), _storedBandRate(amountIn), "the band advance must feed the surcharge");

        (uint128 quotedOut, uint128 quotedUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, amountIn);
        (uint128 out, uint128 used) = _fillTick(true, tick, amountIn);
        assertEq(out, quotedOut);
        assertEq(used, quotedUsed);
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_quoteAmountOut_matchesTheSwapWhileTheBandDecays(uint32 elapsed, uint128 amountIn) public {
        elapsed = uint32(bound(elapsed, 1, 600));
        amountIn = uint128(bound(amountIn, 20_000e18, 200_000e18));
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _displaceTheSellAnchorThenWait(elapsed);

        (uint128 quoted,,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);
        uint256 snap = vm.snapshotState();
        assertEq(_swap(amountIn, true), quoted);
        vm.revertToState(snap);
        (uint128 grossIn,) = IUniPoolPair(address(pair)).quoteAmountIn(true, quoted);
        assertGe(_swap(grossIn, true), quoted);
    }

    /// forge-config: default.fuzz.runs = 48
    /// forge-config: ci.fuzz.runs = 48
    function testFuzz_quoteAmountOut_matchesTheSwapWhileTheBandDecays_smallTradesAndLongGaps(
        uint256 elapsedSeed,
        uint256 amountSeed
    ) public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _displaceTheSellAnchorThenWait(logUniform(elapsedSeed, 1, 30 days));
        _assertQuoteIsTheSwap(uint128(logUniform(amountSeed, 1, 200_000e18)));
    }

    function test_quoteAmountOut_matchesTheSwapWhileTheBandDecays_atTheSmallTradeAndLongGapEdges() public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _swap(300_000e18, false);
        uint256 displacedAt = vm.getBlockTimestamp();
        uint256[4] memory gaps = [uint256(1), DefaultPairConfig.PRICE_DECAY - 1, 601, 7 days];
        uint128[4] memory amounts = [uint128(1), 25, 1e18, 20_000e18 - 1];
        for (uint256 g; g < gaps.length; ++g) {
            for (uint256 a; a < amounts.length; ++a) {
                uint256 snap = vm.snapshotState();
                vm.warp(displacedAt + gaps[g]);
                _assertQuoteIsTheSwap(amounts[a]);
                vm.revertToState(snap);
            }
        }
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_getAmountIn_coversADustTargetWithTheSurcharge(
        uint256 targetSeed,
        uint16 freeBps,
        bool isToken0Out
    ) public view {
        freeBps = uint16(bound(freeBps, 0, 10_000));
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees = _feesWith(
            UTIL_MAX_PIPS,
            BORROW_LIMIT_BPS,
            uint256(curve.reserve0) * freeBps / 10_000,
            uint256(curve.reserve1) * freeBps / 10_000
        );
        uint128 amountOut = uint128(logUniform(targetSeed, 1, 1e18 - 1));
        uint128 requiredIn = FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
        uint128 achievedOut = FeesLib.getAmountOut(curve, isToken0Out, requiredIn, fees);
        assertGe(achievedOut, amountOut, "the input never under-quotes a dust target");
        assertLe(
            requiredIn,
            _marginedInputCeiling(curve, isToken0Out, amountOut, fees),
            "the input stays within the stated precision margin, grossed up at the rate bound"
        );
    }

    /// forge-config: default.fuzz.runs = 32
    /// forge-config: ci.fuzz.runs = 32
    function testFuzz_quoteAmountIn_deliversADustTargetAtNearFullUtilization(
        uint256 targetSeed,
        uint256 elapsedSeed,
        bool isToken0Out
    ) public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _displaceTheSellAnchorThenWait(bound(elapsedSeed, 1, 600));
        _assertDustExactOutDelivered(isToken0Out, uint128(logUniform(targetSeed, 1, 1e18 - 1)));
    }

    function test_quoteAmountIn_deliversTheDustEdgeTargetsAtNearFullUtilization() public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _displaceTheSellAnchorThenWait(60);
        uint128[3] memory targets = [uint128(1), 2, 1e18 - 1];
        for (uint256 k; k < targets.length; ++k) {
            _assertDustExactOutDelivered(true, targets[k]);
            _assertDustExactOutDelivered(false, targets[k]);
        }
    }

    function _quoteProbe(uint128 amountIn) internal view returns (bool ok_, uint256 out_, bytes4 err_) {
        try IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn) returns (
            uint128 out, uint256, uint256, uint256
        ) {
            (ok_, out_) = (true, out);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
    }

    function _swapProbe(uint128 amountIn) internal returns (bool ok_, uint256 out_, bytes4 err_) {
        uint256 snap = vm.snapshotState();
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            (ok_, out_) = (true, token0.balanceOf(taker) - before);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
        vm.revertToState(snap);
    }

    function _assertQuoteIsTheSwap(uint128 amountIn) internal {
        string memory what = string.concat("amountIn ", vm.toString(amountIn));
        (bool quoted, uint256 quotedOut, bytes4 quoteErr) = _quoteProbe(amountIn);
        (bool swapped, uint256 out, bytes4 swapErr) = _swapProbe(amountIn);
        if (quoted && swapped) {
            assertEq(out, quotedOut, string.concat(what, ": the swap delivers the quote"));
            (uint128 grossIn,) = IUniPoolPair(address(pair)).quoteAmountIn(true, uint128(quotedOut));
            assertGe(_swap(grossIn, true), quotedOut, string.concat(what, ": the exact-out input delivers the quote"));
        } else if (!quoted && !swapped) {
            assertEq(quoteErr, swapErr, string.concat(what, ": the quote refuses with the swap's own error"));
        } else {
            assertTrue(quoted, string.concat(what, ": the quote never refuses a swap that lands"));
            assertEq(
                swapErr,
                IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector,
                string.concat(what, ": the only quote-then-revert is the virtual-price check")
            );
            assertLe(uint256(amountIn) * LP_PIPS / PIPS, 1, string.concat(what, ": only a trade whose fee is dust"));
        }
    }

    function test_swap_splittingTheDrainOnlyLowersTheSurchargeTowardItsPathAverage() public {
        _borrowToken0ToUtilization(9990);
        uint128 amountIn = 120_000e18;
        uint256 snap = vm.snapshotState();

        uint256 off1 = _swap(amountIn, true);
        vm.revertToState(snap);
        uint256 off4 = _swapSplit(amountIn, 4);
        vm.revertToState(snap);
        uint256 off16 = _swapSplit(amountIn, 16);
        vm.revertToState(snap);

        _enableUtilizationFee(UTIL_MAX_PIPS);
        uint256 snapOn = vm.snapshotState();
        uint256 paid1 = off1 - _swap(amountIn, true);
        vm.revertToState(snapOn);
        uint256 paid4 = off4 - _swapSplit(amountIn, 4);
        vm.revertToState(snapOn);
        uint256 paid16 = off16 - _swapSplit(amountIn, 16);

        assertGt(paid16, 0);
        assertGe(paid4, paid16);
        assertGe(paid1, paid4);
    }

    function test_swap_oppositeDirectionUnaffectedByToken0Depletion() public {
        _borrowToken0ToUtilization(9990);
        uint128 amountIn = 50_000e18;

        uint256 snap = vm.snapshotState();
        uint256 outDisabled = _swap(amountIn, false);
        vm.revertToState(snap);

        _enableUtilizationFee(UTIL_MAX_PIPS);
        assertEq(_swap(amountIn, false), outDisabled);
    }

    function test_swap_supplyThatRefillsTheBorrowCapLowersTheSurchargeAtOnce() public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        uint128 amountIn = 10_000e18;
        assertGt(FeesLib._totalSwapFeePips(_liveCurve(), 1, amountIn, _liveFees()), STATIC_PIPS);

        _lendToken0(address(0x5A11), 250_000e18);
        assertLt(_utilizationBps0(), 9000);
        assertEq(FeesLib._totalSwapFeePips(_liveCurve(), 1, amountIn, _liveFees()), STATIC_PIPS);

        uint256 snap = vm.snapshotState();
        uint256 outEnabled = _swap(amountIn, true);
        vm.revertToState(snap);
        factory.setUtilizationFee(0, KINK_BPS, _pairs());
        assertEq(outEnabled, _swap(amountIn, true));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swap_flashFundedRoundTripCannotExitAfterDrainingPastTheBorrowCap() public {
        _borrowToken0ToUtilization(9990);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        uint128 amountIn = 100_000e18;

        CapacityRoundTrip roundTrip = new CapacityRoundTrip(IUniPoolPair(address(pair)), token0, token1);
        token1.mint(address(roundTrip), amountIn);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        roundTrip.flashSupplySwapUnlend(250_000e18, amountIn);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swap_flashFundedRoundTripThatExitsSavesNothing() public {
        _borrowToken0ToUtilization(9000);
        _enableUtilizationFee(UTIL_MAX_PIPS);
        uint128 amountIn = 10_000e18;

        uint256 snap = vm.snapshotState();
        uint256 honest = _swap(amountIn, true);
        vm.revertToState(snap);

        CapacityRoundTrip roundTrip = new CapacityRoundTrip(IUniPoolPair(address(pair)), token0, token1);
        token1.mint(address(roundTrip), amountIn);
        roundTrip.flashSupplySwapUnlend(300_000e18, amountIn);
        assertEq(roundTrip.swapOut(), honest);
        (, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(address(roundTrip), true);
        assertEq(shares, 0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_feeParams_readTheFreeReserveAnOutstandingFrontDepletes() public {
        _enableUtilizationFee(UTIL_MAX_PIPS);
        _borrowToken0ToUtilization(9000);
        address supplier = address(0x5A11);
        _lendToken0(supplier, 100_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
        vm.prank(supplier);
        pair.unlendShares(true, held, address(0));

        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "setup: the exit left an outstanding front");
        assertEq(_liveFees().freeReserve0, IUniPoolPair(address(pair)).getFreeReserve(true));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getReservesAndFees_previewPricesTheFreeReserveTheStabilizeLeaves() public {
        _enableUtilizationFee(UTIL_MAX_PIPS);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        _tryBorrowToken0(100_000e18, 6);
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), 100_000e18, "setup: the loan is open");
        address supplier = address(0x5A11);
        _lendToken0(supplier, 100_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        (, uint128 held,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
        vm.prank(supplier);
        pair.unlendShares(true, held, address(0));
        assertGt(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "setup: an outstanding front");
        assertTrue(_trySwapToken1In(_swapSizeThatDuesTheLoan()), "setup: the price move executes");
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
        pair.updateState();
        uint256 quoted = _liveFees().freeReserve0;

        pair.stabilize();

        (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(totalLoans0, 0, "the settle liquidates the loan");
        assertEq(IUniPoolPair(address(pair)).getFrontedYield(true), 0, "the settle writes the whole front off");
        assertEq(quoted, _liveFees().freeReserve0, "the quote prices the settled free reserve");
    }

    function _trySwapToken1In(uint128 amountIn) internal returns (bool ok_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _swapSizeThatDuesTheLoan() internal returns (uint128 amountIn_) {
        amountIn_ = 10_000e18;
        for (uint256 i; i < 12; ++i) {
            uint256 snap = vm.snapshotState();
            bool ok = _trySwapToken1In(amountIn_);
            if (ok) {
                vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY);
                pair.stabilize();
            }
            (uint256 totalLoans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
            vm.revertToState(snap);
            assertTrue(ok, "setup: the swap ladder outgrew the pool before the loan was due");
            if (totalLoans0 == 0) return amountIn_;
            amountIn_ *= 2;
        }
        revert("setup: no swap size dues the loan");
    }
}
