// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams,
    SwapParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

interface ITokenModel {
    function mint(address to, uint256 amount) external;

    function approve(address spender, uint256 amount) external;

    function balanceOf(address account) external view returns (uint256 balance_);
}

abstract contract UniPoolPairTokenModelFixture is BackingSurplusOracle {
    uint256 internal constant WAD = 1e18;
    uint128 internal constant GENESIS0 = 2_000_000e18;
    uint128 internal constant GENESIS1 = 1_000_000e18;
    uint128 internal constant FUNDING = 100_000_000e18;
    uint128 internal constant LOAN = 1000e18;
    uint128 internal constant ORDER = 5000e18;

    address internal _owner = address(this);
    address internal _feeCollector = address(0xFEE);
    address internal _lp = address(0xA11CE);
    address internal _maker = address(0x1A4E);
    address internal _taker = address(0xB0B);
    address internal _borrower = address(0xB0B0);
    address internal _lender = address(0x1E4D);

    ITokenModel internal _token0;
    ITokenModel internal _token1;
    UniPoolFactory internal _factory;
    UniPoolPairFillHarness internal _pair;
    TickGrid internal _tickGrid;

    function setUp() public virtual {
        (_token0, _token1) = _deployTokens();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), _owner);
        _factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            _owner,
                            address(beacon),
                            _feeCollector,
                            deploySupplyTokenBeacon(_owner),
                            deployLPTokenBeacon(_owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        _token0.mint(_owner, GENESIS0);
        _token1.mint(_owner, GENESIS1);
        _token0.approve(address(_factory), type(uint256).max);
        _token1.approve(address(_factory), type(uint256).max);
        (IUniPoolPair created,) = createOpenPairWithConfig(
            _factory,
            address(_token0),
            address(_token1),
            OnePercentGrid.TIER,
            GENESIS0,
            GENESIS1,
            _lp,
            atMinTickBuffer(_factory, OnePercentGrid.TIER, unguardedPairCreationConfig())
        );
        _pair = UniPoolPairFillHarness(address(created));
        (uint64 lnBase,,, uint16 rangeSize) = created.getTickGrid();
        _tickGrid = TickMath._buildGrid(lnBase, rangeSize);
        vm.prank(address(_factory));
        created.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        _factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _only());
        _fund(_lp);
        _fund(_maker);
        _fund(_taker);
        _fund(_borrower);
        _fund(_lender);
    }

    function _deployTokens() internal virtual returns (ITokenModel token0_, ITokenModel token1_);

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = _pair;
    }

    function _oracleToken(bool isToken0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(_token(isToken0)));
    }

    function _v() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(_pair));
    }

    function _only() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _v();
    }

    function _token(bool isToken0) internal view returns (ITokenModel token_) {
        token_ = isToken0 ? _token0 : _token1;
    }

    function _fund(address who) internal {
        _token0.mint(who, FUNDING);
        _token1.mint(who, FUNDING);
        vm.startPrank(who);
        _token0.approve(address(_pair), type(uint256).max);
        _token1.approve(address(_pair), type(uint256).max);
        vm.stopPrank();
    }

    function _liquidationTick(bool debtIsToken0) internal view returns (int24 tick_) {
        (uint256 reserve0, uint256 reserve1) = _v().getReserves();
        uint256 price = debtIsToken0 ? reserve1 * WAD / reserve0 : reserve0 * WAD / reserve1;
        uint256 multiplier = debtIsToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1();
        tick_ = _v().calcTickAtPrice(price, multiplier, _v().previewYieldAccumulator(debtIsToken0), true)
            + _v().getTickBuffer() + 1;
    }

    function _borrowParams(address who, bool debtIsToken0, address to) internal returns (BorrowParams memory params_) {
        _pair.updateState();
        params_ = BorrowParams({
            isToken0: debtIsToken0,
            loanParams: LoanParams({
                amountOut: LOAN, liquidationTick: _liquidationTick(debtIsToken0), maxCollateralIn: type(uint128).max
            }),
            owner: who,
            to: to,
            callbackData: ""
        });
    }

    function _openLoan(address who, bool debtIsToken0) internal returns (LoanId loanId_) {
        BorrowParams memory params = _borrowParams(who, debtIsToken0, who);
        vm.prank(who);
        (loanId_,) = _pair.borrowTracked(params);
    }

    function _repayInFull(LoanId loanId, address to) internal view returns (RepayParams memory params_) {
        LoanInfo memory loan = _v().getLoan(loanId);
        params_ = RepayParams({
            loanId: loanId,
            amount: loan.amount,
            to: to,
            deadline: uint40(vm.getBlockTimestamp() + 1),
            requireCash: false,
            callbackData: ""
        });
    }

    function _restingTick(bool inputIsToken0) internal view returns (int24 tick_) {
        int24 spotTick = TickMath._calcTickAtPrice(_pair.spotWad(), TickMath.Rounding.Down, _tickGrid);
        tick_ = inputIsToken0 ? spotTick - 5 : spotTick + 5;
    }

    function _placeOrder(address who, bool inputIsToken0, bool isLent) internal returns (uint256 orderId_) {
        int24 tick = _restingTick(inputIsToken0);
        vm.prank(who);
        (orderId_,) = _pair.placeOrderTracked(inputIsToken0, tick, ORDER, isLent, address(0));
    }

    function _swapParams(bool isToken0Out, uint128 amountIn, address to)
        internal
        pure
        returns (SwapParams memory params_)
    {
        params_ = SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: to, callBackData: "" });
    }

    function _swap(address who, bool isToken0Out, uint128 amountIn) internal {
        vm.prank(who);
        _pair.swap(_swapParams(isToken0Out, amountIn, who));
    }

    function _fillOrdersOf(bool inputIsToken0) internal {
        _swap(_taker, inputIsToken0, inputIsToken0 ? GENESIS1 / 5 : GENESIS0 / 5);
    }

    function _makeLoansDue(bool debtIsToken0) internal {
        _swap(_taker, debtIsToken0, debtIsToken0 ? 1_400_000e18 : 2_800_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    function _liquidate() internal returns (LiquidationResult memory result_) {
        _pair.updateState();
        result_ = _pair.liquidate(100);
    }

    function _lpBalance(address who) internal view returns (uint256 balance_) {
        balance_ = lpOf(address(_pair)).balanceOf(who);
    }
}
