// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, FillTickParams, LoanId, LoanParams, RepayParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import {
    UniPoolPairActorRoundingHarness,
    deployUniPoolPairActorRoundingHarness
} from "../harness/UniPoolPairActorRoundingHarness.t.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, GridPreset, defaultPairCreationConfig, withCurve } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

abstract contract UniPoolPairActorRoundingFixture is Test {
    using FixedPointMathLib for uint256;

    struct Config {
        uint8 dec0;
        uint8 dec1;
        uint128 genesis0;
        uint128 genesis1;
    }

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x2A4E);
    address internal taker = address(0xB0B);
    address internal entrant = address(0xE47);
    address internal borrower = address(0xB0B0);

    UniPoolFactory internal factory;
    UniPoolPairActorRoundingHarness internal pair;
    IUniPoolPair internal ipair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    uint64 internal curveAnn = DefaultPairConfig.ANN;
    uint64 internal curveGamma = DefaultPairConfig.GAMMA;
    uint24 internal curveTier = GridPreset.ONE_PERCENT_TIER;

    function setUp() public virtual {
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairActorRoundingHarness()), owner);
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
    }

    function _config(uint256 pick) internal pure returns (Config memory c_) {
        pick %= 6;
        if (pick == 0) return Config({ dec0: 18, dec1: 18, genesis0: 2_000_000e18, genesis1: 1_000_000e18 });
        if (pick == 1) return Config({ dec0: 6, dec1: 18, genesis0: 3_000_000e6, genesis1: 1000e18 });
        if (pick == 2) return Config({ dec0: 6, dec1: 18, genesis0: 1000e6, genesis1: 3_000_000e18 });
        if (pick == 3) return Config({ dec0: 18, dec1: 6, genesis0: 1000e18, genesis1: 3_000_000e6 });
        if (pick == 4) return Config({ dec0: 8, dec1: 18, genesis0: 50e8, genesis1: 3_000_000e18 });
        return Config({ dec0: 6, dec1: 6, genesis0: 1_000_000e6, genesis1: 2_000_000e6 });
    }

    function _deploy(Config memory c) internal {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(c.dec0);
        token1.setDecimals(c.dec1);
        token0.mint(owner, c.genesis0);
        token1.mint(owner, c.genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (ipair,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            curveTier,
            c.genesis0,
            c.genesis1,
            lp,
            atMinTickBuffer(factory, curveTier, withCurve(defaultPairCreationConfig(), curveAnn, curveGamma))
        );
        pair = UniPoolPairActorRoundingHarness(address(ipair));
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
    }

    function _pairs() internal view returns (IUniPoolPair[] memory ps_) {
        ps_ = new IUniPoolPair[](1);
        ps_[0] = ipair;
    }

    function _zeroFees() internal {
        vm.prank(address(factory));
        ipair.setFees(0, 0, 0, 0);
    }

    function _token(bool isToken0) internal view returns (DecimalMockERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _precision(bool isToken0) internal view returns (uint256 precision_) {
        precision_ = 10 ** (18 - _token(isToken0).decimals());
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair))));
    }

    function _minOrder(bool isToken0) internal view returns (uint128 min_) {
        (uint128 min0, uint128 min1) = ipair.getMinTokenAmounts();
        min_ = isToken0 ? min0 : min1;
    }

    function _place(address who, bool isToken0, int24 tick, uint128 amount, bool lent) internal returns (uint256 id_) {
        _token(isToken0).mint(who, amount);
        vm.startPrank(who);
        _token(isToken0).approve(address(pair), type(uint256).max);
        (id_,) = ipair.placeOrderTracked(isToken0, tick, amount, lent, address(0));
        vm.stopPrank();
    }

    function _fillTick(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (uint128 out_, uint128 used_) {
        DecimalMockERC20 tokenIn = _token(!isToken0Out);
        tokenIn.mint(taker, amountIn);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        (out_, used_) = ipair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _swap(bool isToken0Out, uint128 amountIn) internal returns (uint256 out_) {
        DecimalMockERC20 tokenIn = _token(!isToken0Out);
        DecimalMockERC20 tokenOut = _token(isToken0Out);
        tokenIn.mint(taker, amountIn);
        uint256 before = tokenOut.balanceOf(taker);
        vm.startPrank(taker);
        tokenIn.approve(address(pair), type(uint256).max);
        ipair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out_ = tokenOut.balanceOf(taker) - before;
    }

    function _mint(address who, uint128 amount0, uint128 amount1) internal returns (uint256 lp_) {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        lp_ = ipair.mint(amount0, amount1, who, "");
        vm.stopPrank();
    }

    function _burn(address who, uint256 lpAmount) internal returns (uint128 out0_, uint128 out1_) {
        vm.prank(who);
        (out0_, out1_) = ipair.burn(lpAmount, who);
    }

    function _lpBalance(address who) internal view returns (uint256 balance_) {
        balance_ = lpOf(address(pair)).balanceOf(who);
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory l_) {
        l_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _valueFloor(bool isToken0Out, uint256 amountOut, int24 tick) internal view returns (uint256 value_) {
        value_ = Sweep._outToIn(
            isToken0Out,
            amountOut,
            TickMath._calcPriceAtTick(tick, gridOf(IUniPoolPair(address(pair)))),
            _precision(true),
            _precision(false)
        );
    }

    function _valueCeil(bool isToken0Out, uint256 amountOut, int24 tick) internal view returns (uint256 value_) {
        value_ = Sweep._outToInCeil(
            isToken0Out,
            amountOut,
            TickMath._calcPriceAtTick(tick, gridOf(IUniPoolPair(address(pair)))),
            _precision(true),
            _precision(false)
        );
    }

    function _lpBasis(bool isToken0) internal view returns (uint256 basis_) {
        Ledger memory l = _ledger(isToken0);
        basis_ = SupplyIndex._lpPricingBasis(l.reserveShares, l.supplyIndex, l.reserveDust, l.reserveDustFraction);
    }

    function _openLoan(bool isToken0, uint128 amountOut) internal returns (LoanId id_) {
        (uint256 priceBuy, uint256 priceSell) = ipair.getPriceBand();
        int24 tick = isToken0
            ? ipair.calcTickAtPrice(WAD * WAD / priceSell, ipair.getInterestMultiplier0(), RAY, true)
            : ipair.calcTickAtPrice(priceBuy, ipair.getInterestMultiplier1(), RAY, true);
        tick += ipair.getTickBuffer() + 100;
        DecimalMockERC20 collateral = _token(!isToken0);
        collateral.mint(borrower, type(uint128).max / 4);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        (id_,) = ipair.borrowTracked(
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
        vm.stopPrank();
    }

    function _repayLoan(bool isToken0, LoanId id) internal returns (uint256 paid_) {
        DecimalMockERC20 debtToken = _token(isToken0);
        uint128 principal = ipair.getLoan(id).amount;
        debtToken.mint(borrower, uint256(principal) * 2 + 1e18);
        uint256 before = debtToken.balanceOf(borrower);
        vm.startPrank(borrower);
        debtToken.approve(address(pair), type(uint256).max);
        ipair.repay(
            RepayParams({
                loanId: id,
                amount: principal,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        paid_ = before - debtToken.balanceOf(borrower);
    }

    function _slack(bool isToken0) internal view returns (uint256 slack_) {
        uint256 balance = _token(isToken0).balanceOf(address(pair));
        uint256 reserved = _reservedAvailability(isToken0);
        assertGe(balance, reserved, "availability backing identity: the pool is short");
        assertGe(balance, _reservedAggregate(isToken0), "aggregate backing identity: the pool is short");
        slack_ = balance - reserved;
    }

    function _reservedAvailability(bool isToken0) internal view returns (uint256 reserved_) {
        (uint256 availOrder, uint256 availCollat, uint256 availSupply) = pair.committedEscrowAvailability(isToken0);
        reserved_ = pair.committedFreeReserve(isToken0) + ipair.getRealizedFeeReserve(isToken0) + availOrder
            + availCollat + availSupply + _ledger(isToken0).fillClaimsOwed;
    }

    function _reservedAggregate(bool isToken0) internal view returns (uint256 reserved_) {
        Ledger memory l = _ledger(isToken0);
        uint256 grossBorrowed = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 escrow = uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance;
        reserved_ = uint256(l.pricingReserve).zeroFloorSub(grossBorrowed) + ipair.getRealizedFeeReserve(isToken0)
            + escrow.zeroFloorSub(grossBorrowed.zeroFloorSub(l.pricingReserve)) + l.fillClaimsOwed;
    }

    function _assertNotShort() internal view {
        _slack(true);
        _slack(false);
    }
}
