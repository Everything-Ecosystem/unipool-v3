// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { Deploy } from "../../script/01_Deploy.s.sol";
import { CreatePair } from "../../script/06_CreatePair.s.sol";
import { LiveActions } from "../../script/07_LiveActions.s.sol";
import { DeployTestTokens } from "../../script/13_DeployTestTokens.s.sol";
import { OpenPair } from "../../script/17_OpenPair.s.sol";

import { InterestParams, LoanId, Order, PairToken } from "../../src/UniPoolTypes.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { MockERC20 } from "../integration/UniPoolPairOrders.t.sol";
import { MockAggregator } from "../integration/UniPoolRouter/utils/Mocks.sol";
import { deployArtifact } from "../utils/DeployArtifact.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

abstract contract LiveActionsDeployFixture is Test {
    uint24 internal constant ONE_PERCENT = 10_000;
    uint24 internal constant BASIS_POINT = 100;
    uint128 internal constant GENESIS0 = 2_000_000e18;
    uint128 internal constant GENESIS1 = 1_000_000e18;
    uint256 internal constant RAY = 1e27;

    IUniPoolFactory internal factory;
    IUniPoolPair internal pair;
    MockERC20 internal tic;
    MockERC20 internal tac;
    CreatePair internal createScript;
    OpenPair internal openScript;
    LiveActions internal live;

    function setUp() public {
        Deploy deployScript = Deploy(deployArtifact("script/01_Deploy.s.sol:Deploy", ""));
        address weth = address(new WETH9());
        address aggregator = address(new MockAggregator());
        (, factory,,,,,,) = deployScript.run(
            Deploy.Inputs({
                owner: address(this),
                feeCollector: address(0xFEE),
                correctionDelay: DefaultPairConfig.CORRECTION_DELAY,
                weth: weth,
                enso: aggregator,
                morpho: address(0),
                nordstern: address(0),
                kyber: aggregator,
                vaultFactory: IMorphoVaultV2Factory(address(0)),
                minTimelock: 0,
                router: IUniPoolRouter(address(0))
            })
        );

        tic = new MockERC20("Tic", "TIC");
        tac = new MockERC20("Tac", "TAC");
        if (address(tic) > address(tac)) (tic, tac) = (tac, tic);
        tic.mint(address(this), GENESIS0 * 3);
        tac.mint(address(this), GENESIS1 * 3);

        createScript = CreatePair(deployArtifact("script/06_CreatePair.s.sol:CreatePair", ""));
        openScript = OpenPair(deployArtifact("script/17_OpenPair.s.sol:OpenPair", ""));
        IUniPoolPair onePercent = _createPair(ONE_PERCENT);
        IUniPoolPair basisPoint = _createPair(BASIS_POINT);
        pair = _tier() == ONE_PERCENT ? onePercent : basisPoint;

        live = LiveActions(deployArtifact("script/07_LiveActions.s.sol:LiveActions", ""));
    }

    function test_setUp_actsOnOneOfTheTwoPairsOfTheCouple() public view {
        address[] memory pairs = factory.getPairsOf(address(tic), address(tac));
        assertEq(pairs.length, 2);
        assertEq(factory.getPairTier(pairs[0]), ONE_PERCENT);
        assertEq(factory.getPairTier(pairs[1]), BASIS_POINT);
        assertEq(factory.getPairTier(address(pair)), _tier());
    }

    function test_mintLiquidity_thenBurnLiquidity() public {
        uint256 lp = live.mintLiquidity(pair, 10_000e18, 5000e18);
        assertTrue(lp > 0);

        (uint128 out0, uint128 out1) = live.burnLiquidity(pair, lp / 4);
        assertTrue(out0 > 0);
        assertTrue(out1 > 0);
    }

    function test_mintLiquidity_quotesTheAccruedBasis() public {
        live.borrow(pair, true, _sized(1000e18), _ticks(1000));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 lp = live.mintLiquidity(pair, 10_000e18, 5000e18);
        assertTrue(lp > 0);
    }

    function test_swap_exactInRespectsMinOut() public {
        (IERC20 token0,) = pair.getTokens();
        uint256 balanceBefore = token0.balanceOf(address(this));

        live.swap(pair, true, 1000e18, 1);

        assertTrue(token0.balanceOf(address(this)) > balanceBefore);
    }

    function test_lend_thenUnlend() public {
        (uint128 shares,) = live.lend(pair, true, 10_000e18);
        assertTrue(shares > 0);

        (uint128 raw, uint128 held,) = pair.getSupplyPosition(address(this), true);
        (uint256 withdrawn,) = live.unlend(pair, true, uint128((uint256(5000e18) * held + raw - 1) / raw));
        assertTrue(withdrawn >= 5000e18);
    }

    function test_borrow_collateralLending_thenRepay() public {
        uint128 amount = _sized(1000e18);
        (uint256 loanId, uint128 collateral, bytes memory batch) = live.borrow(pair, true, amount, _ticks(1000));
        assertTrue(collateral > 0);

        batch = live.lendCollateral(pair, loanId, batch);
        batch = live.unlendCollateral(pair, loanId, batch);

        (bool success, uint256 remaining,) = live.repay(pair, loanId, amount, batch);
        assertTrue(success);
        assertEq(remaining, 0);
    }

    function test_borrow_token1Side() public {
        (, uint128 collateral,) = live.borrow(pair, false, _sized(500e18), _ticks(1000));
        assertTrue(collateral > 0);
    }

    function test_borrow_oneTickOffsetIsTheFirstTickThePairAdmits() public {
        _assertBorrowsOnTheFirstAdmittedTick(pair, true, _sized(100e18));
        _assertBorrowsOnTheFirstAdmittedTick(pair, false, _sized(50e18));
    }

    function test_borrow_afterSwapsMovedTheSpotOffTheReserveRatio() public {
        live.swap(pair, true, 100_000e18, 1);
        live.swap(pair, false, 50_000e18, 1);

        _assertBorrowsOnTheFirstAdmittedTick(pair, true, _sized(100e18));
        _assertBorrowsOnTheFirstAdmittedTick(pair, false, _sized(50e18));
    }

    function test_borrow_whileTheBandDecaysTowardTheSpot() public {
        live.swap(pair, true, 100_000e18, 1);
        vm.warp(vm.getBlockTimestamp() + 60);

        _assertBorrowsOnTheFirstAdmittedTick(pair, false, _sized(50e18));
    }

    function test_borrow_afterInterestAccruedSinceTheLastUpdate() public {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: pair, isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 1,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        live.borrow(pair, true, _sized(100e18), _ticks(3000));
        vm.warp(vm.getBlockTimestamp() + 1 days);

        _assertBorrowsOnTheFirstAdmittedTick(pair, true, _sized(100e18));
    }

    function test_borrow_onAMixedDecimalsPair() public {
        IUniPoolPair mixed = _createMixedDecimalsPair();
        uint128 amount6 = _sized(1000e6);
        uint128 amount8 = _sized(1000e8);

        (, uint128 collateral8,) = live.borrow(mixed, true, amount6, _ticks(1000));
        assertGt(collateral8, amount8);
        assertLt(collateral8, amount8 * 2);

        (, uint128 collateral6,) = live.borrow(mixed, false, amount8, _ticks(1000));
        assertGt(collateral6, amount6);
        assertLt(collateral6, amount6 * 2);

        _assertBorrowsOnTheFirstAdmittedTick(mixed, true, amount6 / 10);
        _assertBorrowsOnTheFirstAdmittedTick(mixed, false, amount8 / 10);
    }

    function test_placeOrder_thenCancel() public {
        uint128 amount = _sized(1000e18);
        (uint256 orderId,, bytes memory batch) = live.placeOrder(pair, true, _ticks(2000), amount, true);

        (uint256 cancelled,) = live.cancelOrder(pair, orderId, batch);
        assertEq(cancelled, amount);
    }

    function test_placeOrder_token1Side() public {
        live.placeOrder(pair, false, _ticks(2000), _sized(500e18), false);
        assertEq(_restingOrders(), 1);
    }

    function test_placeOrder_oneTickOffTheSpotRestsOnEitherSide() public {
        (uint256 bidId,, bytes memory bid) = live.placeOrder(pair, true, 1, _sized(100e18), false);
        (uint256 askId,, bytes memory ask) = live.placeOrder(pair, false, 1, _sized(100e18), false);

        assertEq(pair.getOrder(ask, askId).tick - pair.getOrder(bid, bidId).tick, 2);
    }

    function test_collectOrder_afterSwapFill() public {
        (uint256 orderId,, bytes memory batch) = live.placeOrder(pair, true, _ticks(200), _sized(1000e18), true);

        live.swap(pair, true, 200_000e18, 1);

        (uint256 collected, uint256 claimed,) = live.collectOrder(pair, orderId, batch);
        assertTrue(collected + claimed > 0);
    }

    function test_liquidate_noopWhenNothingDue() public {
        live.liquidate(pair);
    }

    function test_journey_runsEveryAction() public {
        _journeyTracked(100_000e18, 50_000e18);

        assertEq(OwnedLoans.countActive(pair, address(this)), 0);
        assertEq(_restingOrders(), 1);
    }

    function test_journey_restsItsOrderAFifthUnderTheSpotOnThePairsGrid() public {
        _journeyTracked(100_000e18, 50_000e18);

        Order memory order = pair.getOrder(pair.getNextOrderId() - 1);
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        uint256 orderPrice = pair.calcPriceAtTick(order.tick, RAY, RAY, false);
        assertLe(orderPrice, priceBuy * 80 / 100);
        assertGt(orderPrice, priceSell * 79 / 100);
    }

    function test_journey_sizesItsOrderAndLoanWithinWhatThePairAdmits() public {
        tic.mint(address(this), GENESIS0);
        tac.mint(address(this), GENESIS1);

        _journeyTracked(GENESIS0, GENESIS1);

        assertEq(OwnedLoans.countActive(pair, address(this)), 0);
        assertEq(_restingOrders(), 1);
    }

    function _tier() internal pure virtual returns (uint24 tier_);

    function _restingOrders() internal view returns (uint256 count_) {
        for (uint256 orderId = 1; orderId < pair.getNextOrderId(); ++orderId) {
            if (pair.getOrderBatch(orderId | OrderBook.ORDER) != 0) ++count_;
        }
    }

    function _ticks(uint256 bps) internal pure returns (int24 ticks_) {
        ticks_ = int24(int256(bps * 100 / _tier()));
    }

    function _sized(uint128 amount) internal pure returns (uint128 sized_) {
        sized_ = amount * _tier() / ONE_PERCENT;
    }

    function _createPair(uint24 tier) internal returns (IUniPoolPair pair_) {
        (pair_,) =
            createScript.run(factory, tic, tac, tier, GENESIS0, GENESIS1, address(this), defaultPairCreationConfig());
        openScript.run(factory, pair_);
    }

    function _createMixedDecimalsPair() internal returns (IUniPoolPair mixed_) {
        string[] memory symbols = new string[](2);
        symbols[0] = "TUC6";
        symbols[1] = "TEC8";
        uint8[] memory decimals = new uint8[](2);
        decimals[0] = 6;
        decimals[1] = 8;
        address[] memory tokens = DeployTestTokens(
                deployArtifact("script/13_DeployTestTokens.s.sol:DeployTestTokens", "")
            ).run(symbols, decimals);
        (mixed_,) = createScript.run(
            factory,
            IERC20(tokens[0]),
            IERC20(tokens[1]),
            _tier(),
            1_000_000e6,
            1_000_000e8,
            address(this),
            defaultPairCreationConfig()
        );
        openScript.run(factory, mixed_);
    }

    function _assertBorrowsOnTheFirstAdmittedTick(IUniPoolPair target, bool isToken0, uint128 amount) internal {
        (uint256 loanId,, bytes memory batch) = live.borrow(target, isToken0, amount, 1);
        int24 tick = target.getLoan(batch, LoanId.wrap(loanId)).tick;
        (uint256 onTick, uint256 inRange) = target.getAvailableBorrow(tick - 1, isToken0);
        assertEq(onTick + inRange, 0);
    }

    function _journeyTracked(uint128 amount0, uint128 amount1) internal {
        vm.recordLogs();
        live.journey(pair, amount0, amount1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        LoanBook.ingest(LoanBook.BOOK, address(pair), logs);
        OrderBook.ingest(OrderBook.BOOK, address(pair), logs);
    }
}

contract LiveActionsDeployTest is LiveActionsDeployFixture {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = ONE_PERCENT;
    }
}

contract LiveActionsBasisPointTierDeployTest is LiveActionsDeployFixture {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = BASIS_POINT;
    }
}
