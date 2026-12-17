// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Metadata.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, FillTickParams, LoanId, LoanParams, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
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
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;

contract UniPoolPairActorRoundingForkTest is Test {
    using FixedPointMathLib for uint256;

    uint256 internal constant ARBITRUM_CHAIN_ID = 42_161;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant FEE_COLLECTOR = address(0xFEE);

    address internal lp = makeAddr("lp");
    address internal maker = makeAddr("maker");
    address internal taker = makeAddr("taker");
    address internal entrant = makeAddr("entrant");
    address internal borrower = makeAddr("borrower");

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    IERC20 internal token0;
    IERC20 internal token1;

    function setUp() public {
        if (bytes(vm.envOr("URL_ARBITRUM_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum");
        assertEq(block.chainid, ARBITRUM_CHAIN_ID, "URL_ARBITRUM_MAINNET is not an Arbitrum RPC");
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), address(this));
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            FEE_COLLECTOR,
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

    function _createPair(address a, uint128 amountA, address b, uint128 amountB) internal {
        (address t0, address t1, uint128 g0, uint128 g1) = a < b ? (a, b, amountA, amountB) : (b, a, amountB, amountA);
        deal(t0, address(this), g0);
        deal(t1, address(this), g1);
        IERC20(t0).approve(address(factory), g0);
        IERC20(t1).approve(address(factory), g1);
        (pair,) = createOpenPair(factory, t0, t1, 10_000, g0, g1, lp);
        (token0, token1) = (IERC20(t0), IERC20(t1));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, one);
        vm.prank(address(factory));
        pair.setFees(0, 0, 0, 0);
    }

    function _token(bool isToken0) internal view returns (IERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _precision(bool isToken0) internal view returns (uint256 precision_) {
        precision_ = 10 ** (18 - IERC20Metadata(address(_token(isToken0))).decimals());
    }

    function _fund(address who, bool isToken0, uint256 amount) internal {
        IERC20 token = _token(isToken0);
        deal(address(token), who, token.balanceOf(who) + amount);
        vm.prank(who);
        token.approve(address(pair), type(uint256).max);
    }

    function _spotTick() internal view returns (int24 tick_) {
        (uint256 priceBuy,) = pair.getPriceBand();
        tick_ = TickMath._calcTickAtPrice(priceBuy, TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _value(bool isToken0Out, uint256 amountOut, int24 tick, bool up) internal view returns (uint256 v_) {
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        v_ = up
            ? Sweep._outToInCeil(isToken0Out, amountOut, b, _precision(true), _precision(false))
            : Sweep._outToIn(isToken0Out, amountOut, b, _precision(true), _precision(false));
    }

    function _claims(bool isToken0) internal view returns (uint256 claims_) {
        (,,,,, claims_) = pair.getSideLedger(isToken0);
    }

    function _slack(bool isToken0) internal view returns (uint256 slack_) {
        uint256 reserved = pair.getFreeReserve(isToken0) + pair.getRealizedFeeReserve(isToken0)
            + pair.getAvailableOrderEscrow(isToken0) + pair.getAvailableCollateralEscrow(isToken0)
            + pair.getAvailableSupplyEscrow(isToken0) + _claims(isToken0);
        uint256 balance = _token(isToken0).balanceOf(address(pair));
        assertGe(balance, reserved, "the pool is short");
        slack_ = balance - reserved;
    }

    function _place(bool isToken0, int24 tick, uint128 amount) internal returns (uint256 id_) {
        _fund(maker, isToken0, amount);
        vm.prank(maker);
        (id_,) = pair.placeOrderTracked(isToken0, tick, amount, false, address(0));
    }

    function _fillTick(bool isToken0Out, int24 tick, uint128 budget) internal returns (uint128 out_, uint128 used_) {
        _fund(taker, !isToken0Out, budget);
        (uint128 quotedOut, uint128 quotedUsed) = pair.quoteFillTick(isToken0Out, tick, budget);
        vm.prank(taker);
        (out_, used_) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: budget, amountOut: 0, to: taker })
        );
        assertEq(out_, quotedOut, "quote == execution (out)");
        assertEq(used_, quotedUsed, "quote == execution (used)");
    }

    function _unit(bool isToken0) internal view returns (uint128 unit_) {
        (uint128 min0, uint128 min1) = pair.getMinTokenAmounts();
        unit_ = isToken0 ? min0 : min1;
    }

    function _wallLimitedFill(bool isToken0Out) internal {
        int24 tick = isToken0Out ? _spotTick() - 3 : _spotTick() + 4;
        uint128 wall = _unit(isToken0Out) * 9 + 7;
        _place(isToken0Out, tick, wall);
        uint256 slackBefore = _slack(!isToken0Out);
        uint256 claimsBefore = _claims(!isToken0Out);
        (uint128 out, uint128 used) = _fillTick(isToken0Out, tick, uint128(_value(isToken0Out, wall, tick, true) * 2));
        assertEq(out, wall, "wall-limited");
        assertEq(used, _value(isToken0Out, wall, tick, true), "the taker pays the ceiling");
        uint256 credit = _claims(!isToken0Out) - claimsBefore;
        assertEq(credit, _value(isToken0Out, wall, tick, false), "the maker is credited the floor");
        assertEq(_slack(!isToken0Out) - slackBefore, used - credit, "the crumb stays in the pair");
    }

    function _takerLimitedFill(bool isToken0Out) internal {
        int24 tick = isToken0Out ? _spotTick() - 5 : _spotTick() + 6;
        uint128 big = _unit(isToken0Out) * 1000 + 13;
        _place(isToken0Out, tick, big);
        uint256 slackBefore = _slack(!isToken0Out);
        uint256 claimsBefore = _claims(!isToken0Out);
        uint128 budget = uint128(_value(isToken0Out, big, tick, true) / 3 + 7);
        (uint128 out, uint128 used) = _fillTick(isToken0Out, tick, budget);
        assertLt(out, big, "taker-limited");
        assertEq(used, budget, "the whole budget is spent");
        uint256 credit = _claims(!isToken0Out) - claimsBefore;
        assertEq(credit, _value(isToken0Out, out, tick, false), "the makers are credited the floor");
        assertLe(used - credit, _value(isToken0Out, 1, tick, true), "under one OUT unit's value stays");
        assertEq(_slack(!isToken0Out) - slackBefore, used - credit, "the crumb stays in the pair");
    }

    function _wallFills(bool isToken0Out) internal {
        _wallLimitedFill(isToken0Out);
        _takerLimitedFill(isToken0Out);
    }

    function _swapThroughEightWalls(bool isToken0Out, uint128 amountIn) internal {
        uint128 unit = _unit(isToken0Out);
        int24 spot = _spotTick();
        for (uint256 i; i < 8; ++i) {
            int24 tick = isToken0Out ? spot - 2 - int16(uint16(i)) : spot + 3 + int16(uint16(i));
            _place(isToken0Out, tick, unit * uint128(3 + i) + uint128(11 * i + 7));
        }
        uint256 slackBefore = _slack(!isToken0Out);
        uint256 claimsBefore = _claims(!isToken0Out);
        (uint128 quotedOut,, uint256 residualNetIn,) = pair.quoteAmountOut(isToken0Out, amountIn);
        _fund(taker, !isToken0Out, amountIn);
        uint256 before = _token(isToken0Out).balanceOf(taker);
        vm.prank(taker);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        assertEq(_token(isToken0Out).balanceOf(taker) - before, quotedOut, "exact-in quote == execution");
        for (uint256 i; i < 8; ++i) {
            int24 tick = isToken0Out ? spot - 2 - int16(uint16(i)) : spot + 3 + int16(uint16(i));
            assertEq(pair.getExecTickVersionDead(tick, isToken0Out), 1, "every wall consumed whole");
        }
        uint256 crumb = uint256(amountIn) - residualNetIn - (_claims(!isToken0Out) - claimsBefore);
        assertLe(crumb, 8, "under one raw unit per wall-limited fill");
        assertEq(_slack(!isToken0Out) - slackBefore, crumb, "the crumbs stay in the pair");
        _slack(isToken0Out);
    }

    function _interestCycle(bool isToken0, uint128 amountOut) internal {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        int24 tick = isToken0
            ? pair.calcTickAtPrice(WAD * WAD / priceSell, pair.getInterestMultiplier0(), RAY, true)
            : pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
        _fund(borrower, !isToken0, _token(!isToken0).balanceOf(address(pair)));
        tick += pair.getTickBuffer() + 100;
        vm.prank(borrower);
        (LoanId id,) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.warp(vm.getBlockTimestamp() + 30 days + 17);
        pair.updateState();
        _slack(true);
        _slack(false);
        _fund(borrower, isToken0, uint256(amountOut) * 2);
        uint128 principal = pair.getLoan(id).amount;
        vm.prank(borrower);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: principal,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        pair.updateState();
    }

    function _incumbentExit() internal returns (uint128 out0_, uint128 out1_) {
        uint256 snap = vm.snapshotState();
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 2;
        vm.prank(lp);
        (out0_, out1_) = pair.burn(lpAmount, lp);
        vm.revertToState(snap);
    }

    function _lpCycle(uint128 amount0) internal {
        (uint128 incumbent0Before, uint128 incumbent1Before) = _incumbentExit();
        (uint256 basis0, uint256 basis1) = pair.previewMintBasis();
        uint128 amount1 = uint128(uint256(amount0).fullMulDiv(basis1, basis0));
        _fund(entrant, true, amount0);
        _fund(entrant, false, amount1);
        vm.prank(entrant);
        uint256 minted = pair.mint(amount0, amount1, entrant, "");
        vm.prank(entrant);
        (uint128 out0, uint128 out1) = pair.burn(minted, entrant);
        assertLe(out0, amount0, "the minter never redeems more token0 than it deposited");
        assertLe(out1, amount1, "the minter never redeems more token1 than it deposited");
        (uint128 incumbent0After, uint128 incumbent1After) = _incumbentExit();
        assertGe(incumbent0After, incumbent0Before, "the round trip never takes token0 from the incumbents");
        assertGe(incumbent1After, incumbent1Before, "the round trip never takes token1 from the incumbents");

        (uint256 mintBasis0Before,) = pair.getMintBasis();
        uint256 lpThird = lpOf(address(pair)).balanceOf(lp) / 3;
        vm.prank(lp);
        (uint128 paid0,) = pair.burn(lpThird, lp);
        (uint256 mintBasis0After,) = pair.getMintBasis();
        assertGe(mintBasis0Before - mintBasis0After + 1, paid0, "the burn never leaves a paid claim behind");
        assertLe(mintBasis0Before - mintBasis0After, uint256(paid0) + 2, "and never over-burns a share");
        _slack(true);
        _slack(false);
    }

    function _scenario(uint128 swapIn1, uint128 swapIn0, uint128 loan1, uint128 loan0, uint128 lpDeposit0) internal {
        uint256 snap = vm.snapshotState();
        _wallFills(true);
        vm.revertToState(snap);
        _wallFills(false);
        vm.revertToState(snap);
        _swapThroughEightWalls(true, swapIn1);
        vm.revertToState(snap);
        _swapThroughEightWalls(false, swapIn0);
        vm.revertToState(snap);
        _interestCycle(false, loan1);
        _interestCycle(true, loan0);
        _lpCycle(lpDeposit0);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fork_wethUsdc_wallsInterestAndLp() public {
        _createPair(WETH, 1000e18, USDC, 3_000_000e6);
        _scenario(2_000_000e6, 300e18, 120_000e6 + 7, 40e18 + 3, 10e18 + 7);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fork_wbtcUsdc_wallsInterestAndLp() public {
        _createPair(WBTC, 50e8, USDC, 3_000_000e6);
        _scenario(2_000_000e6, 12e8, 120_000e6 + 7, 2e8 + 3, 1e8 + 7);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fork_wbtcWeth_wallsInterestAndLp() public {
        _createPair(WBTC, 50e8, WETH, 1000e18);
        _scenario(300e18, 12e8, 40e18 + 7, 2e8 + 3, 1e8 + 7);
    }
}
