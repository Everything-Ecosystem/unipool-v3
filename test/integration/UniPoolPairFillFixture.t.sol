// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    PairCreationConfig,
    SwapParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import {
    DefaultPairConfig,
    defaultPairCreationConfig,
    unguardedPairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;

/// @title Non-TP integration fixture: genesis pool (2M token0 / 1M token1) + the TP-agnostic borrow/swap/liquidate
/// helpers, deploying the plain {UniPoolPairFillHarness}. Base for the invariant/mechanism suites that must not
/// depend on the take-profit test harness.
abstract contract UniPoolPairFillFixture is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    TickGrid internal tickGrid;

    function setUp() public virtual {
        (MockERC20 a, MockERC20 b) = _genesisTokens();
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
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
        (uint128 genesis0, uint128 genesis1) = _genesis();
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        IUniPoolPair p = _createGenesisPair(genesis0, genesis1);
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        tickGrid = TickMath._buildGrid(lnBase, rangeSize);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        if (_spreadGuardOff()) factory.setSwapPriceToleranceBps(type(uint16).max, only);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
    }

    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = OnePercentGrid.TIER;
    }

    function _createGenesisPair(uint128 genesis0, uint128 genesis1) internal virtual returns (IUniPoolPair pair_) {
        (pair_,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            _tier(),
            genesis0,
            genesis1,
            lp,
            atMinTickBuffer(factory, _tier(), _pairConfig())
        );
    }

    function _spreadGuardOff() internal view virtual returns (bool off_) { }

    function _pairConfig() internal view virtual returns (PairCreationConfig memory config_) {
        config_ = _spreadGuardOff() ? unguardedPairCreationConfig() : defaultPairCreationConfig();
    }

    function _genesisTokens() internal virtual returns (MockERC20 a_, MockERC20 b_) {
        a_ = new MockERC20("Mock A", "MCKA");
        b_ = new MockERC20("Mock B", "MCKB");
    }

    function _genesis() internal pure virtual returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (2_000_000e18, 1_000_000e18);
    }

    function _assertWedge(Ledger memory l, string memory side) internal pure {
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        assertGe(claim + 64, l.pricingReserve, string.concat("WEDGE inverted on ", side));
    }

    function _assertWedgeBoth() internal view {
        _assertWedge(pair.ledger0(), "token0");
        _assertWedge(pair.ledger1(), "token1");
    }

    function _openToken1Loan(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (LoanId loanId, uint128 collateral)
    {
        return _openToken1Loan(who, borrowAmount, tickOffset, false);
    }

    /// @dev `collateralLent` is NOT a borrow parameter: {IUniPoolPairCore.borrow} admits collateral as pure
    /// custody, and opting it into the shared lend budget is the separate owner-only
    /// {IUniPoolPairCore.lendCollateral}. The helper keeps the flag and issues both calls, so a caller asking
    /// for a lent loan gets one and its revert is VISIBLE (the budget gate is all-or-nothing).
    function _openToken1Loan(address who, uint128 borrowAmount, int16 tickOffset, bool collateralLent)
        internal
        returns (LoanId loanId, uint128 collateral)
    {
        BorrowParams memory bp = _token1BorrowParams(who, borrowAmount, tickOffset);
        token0.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (loanId, collateral) = pair.borrowTracked(bp);
        if (collateralLent) pair.lendCollateral(loanId);
        vm.stopPrank();
    }

    function _token1BorrowParams(address who, uint128 borrowAmount, int16 tickOffset)
        internal
        returns (BorrowParams memory bp)
    {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(false);
        uint256 price = (r0 * WAD) / r1;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m1, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        bp = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({
                amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: who,
            callbackData: ""
        });
    }

    function _swapToken0Out(uint128 amountIn) internal returns (uint256 out) {
        token1.mint(taker, amountIn);
        uint256 balBefore = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        out = token0.balanceOf(taker) - balBefore;
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, tickGrid);
    }

    function _crashToken0In(uint128 amountIn) internal {
        token0.mint(taker, amountIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function _crashAndLiquidate() internal returns (LiquidationResult memory r) {
        _crashToken0In(2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        r = pair.liquidate(100);
    }
}
