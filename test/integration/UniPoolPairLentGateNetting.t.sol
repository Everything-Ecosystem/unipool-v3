// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, FillTickParams, LoanParams, TickGrid } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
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
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;
using OrderBook for UniPoolPairFillHarness;

contract LentGateFixedCapacityModel is ICapacityModel {
    uint256 internal constant TICK_CAP = 100_000e18;
    uint256 internal constant RANGE_CAP = 150_000e18;

    function grossBorrowCapacity(BorrowCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (type(uint256).max, type(uint256).max);
    }

    function grossOrderCapacity(OrderCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (TICK_CAP, RANGE_CAP);
    }

    function grossBorrowCapacityFor(BorrowCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (type(uint256).max, type(uint256).max);
    }

    function grossOrderCapacityFor(OrderCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (TICK_CAP, RANGE_CAP);
    }
}

contract UniPoolPairLentGateNettingTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant TICK_CAP = 100_000e18;
    uint256 internal constant RANGE_CAP = 150_000e18;
    uint128 internal constant LENT_SIZE = 20_000e18;
    uint128 internal constant PLAIN_SIZE = 50_000e18;
    uint128 internal constant FILL_IN = 5000e18;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal filler = address(0xF111);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    int24 internal tick;
    int24 internal rangeTick;

    struct Avail {
        uint256 onTick;
        uint256 inRange;
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());

        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = _view().getTickGrid();
        TickGrid grid = TickGrid.wrap(
            uint128(rangeSize) << 112 | uint128(uint24(maxTick)) << 88 | uint128(uint24(minTick)) << 64
                | uint128(lnBase)
        );
        tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, grid) - 1;
        int24 lower = tick - tick % int24(uint24(rangeSize));
        rangeTick = tick == lower ? tick + 1 : lower;
    }

    function test_getAvailableLentOrder_nonLentOrdersOnTheTickAndInItsRangeMoveNeitherLeg() public {
        _place(LENT_SIZE, tick, true);
        Avail memory before = _avail(tick);
        assertLt(before.onTick, before.inRange, "the tick leg is the model's, under the budget");
        assertEq(before.inRange, _view().getMaxLendAssets(true), "the range leg is the lend budget's headroom");

        _place(PLAIN_SIZE, tick, false);
        _assertAvail(_avail(tick), before, "a non-lent order on the tick");

        _place(PLAIN_SIZE, rangeTick, false);
        _assertAvail(_avail(tick), before, "a non-lent order elsewhere in the range");
    }

    function test_getAvailableLentOrder_nonLentOrdersStayOutOfTheNettingOfAFixedLadder() public {
        _setModel(new LentGateFixedCapacityModel());
        _place(LENT_SIZE, tick, true);
        Avail memory before = _avail(tick);
        _assertAvail(before, TICK_CAP - LENT_SIZE, RANGE_CAP - LENT_SIZE, "the lent order nets off both legs");

        _place(PLAIN_SIZE, tick, false);
        _place(PLAIN_SIZE, rangeTick, false);
        _assertAvail(_avail(tick), before, "non-lent orders on the tick and in the range");

        _place(7000e18, rangeTick, true);
        _assertAvail(
            _avail(tick), before.onTick, before.inRange - 7000e18, "a lent order in the range nets off the range"
        );
    }

    function test_getAvailableLentOrder_unmovedByAYearOfInterestOnTheLentOrdersSide() public {
        _place(LENT_SIZE, tick, true);
        _borrowToken0(100_000e18);
        Avail memory before = _avail(tick);
        assertLt(before.onTick, before.inRange, "the tick leg is the model's, under the budget");
        (uint256 r0, uint256 r1) = _view().getReserves();
        uint256 multiplier = _view().getInterestMultiplier0();
        uint256 supplyIndex = pair.ledger0().supplyIndex;

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        assertGt(_view().getInterestMultiplier0(), multiplier, "a year of interest accrued on token0");
        assertGt(pair.ledger0().supplyIndex, supplyIndex, "the lent order's side earned yield");
        (uint256 r0After, uint256 r1After) = _view().getReserves();
        assertEq(r0After, r0, "accrual leaves reserve0 alone");
        assertEq(r1After, r1, "accrual leaves reserve1 alone");
        _assertAvail(_avail(tick), before, "a year of interest");
    }

    function test_getAvailableLentOrder_aPartialFillFreesTheFilledPrincipalOnBothLegsOfAFixedLadder() public {
        _setModel(new LentGateFixedCapacityModel());
        _place(LENT_SIZE, tick, true);
        Avail memory before = _avail(tick);

        uint128 filled = _fillTick(FILL_IN);

        assertGt(filled, 0, "the fill takes part of the wall");
        Avail memory got = _avail(tick);
        _assertAvail(got, before.onTick + filled, before.inRange + filled, "the first partial fill");

        uint128 filledAgain = _fillTick(2331e18 + 13);

        assertLt(filled + filledAgain, LENT_SIZE, "the fills leave part of the wall resting");
        _assertAvail(_avail(tick), got.onTick + filledAgain, got.inRange + filledAgain, "an odd-sized second fill");
    }

    function test_getAvailableLentOrder_aPartialFillGivesTheFilledPrincipalBackToTheLendBudget() public {
        _place(LENT_SIZE, tick, true);
        Avail memory before = _avail(tick);
        assertEq(before.inRange, _view().getMaxLendAssets(true), "the range leg is the lend budget's headroom");

        uint128 filled = _fillTick(FILL_IN);

        assertEq(_avail(tick).inRange - before.inRange, filled, "the budget leg frees the filled principal exactly");
        assertEq(pair.ledger0().lentOrderTotal, LENT_SIZE - filled, "the lent total drops by the filled principal");
    }

    function _place(uint128 amount, int24 at, bool lent) internal {
        token0.mint(maker, amount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, at, amount, lent, address(0));
        vm.stopPrank();
    }

    function _fillTick(uint128 amountIn) internal returns (uint128 filled_) {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        (filled_,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler })
        );
        vm.stopPrank();
    }

    function _borrowToken0(uint128 amount) internal {
        (uint32 perTick, uint32 perRange) = _view().getMaxBorrowPerTickAndRange();
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        int24 liquidationTick = _view()
            .calcTickAtPrice(
                r1 * WAD / r0, _view().getInterestMultiplier0(), _view().previewYieldAccumulator(true), true
            ) + _view().getTickBuffer() + 40;
        token1.mint(borrower, 10_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
        factory.setMaxBorrowPerTickAndRange(perTick, perRange, _pairs());
    }

    function _avail(int24 at) internal view returns (Avail memory avail_) {
        (avail_.onTick, avail_.inRange) = _view().getAvailableLentOrder(at, true);
    }

    function _assertAvail(Avail memory got, Avail memory expected, string memory what) internal pure {
        _assertAvail(got, expected.onTick, expected.inRange, what);
    }

    function _assertAvail(Avail memory got, uint256 onTick, uint256 inRange, string memory what) internal pure {
        assertEq(got.onTick, onTick, string.concat(what, ": tick leg"));
        assertEq(got.inRange, inRange, string.concat(what, ": range leg"));
    }

    function _setModel(ICapacityModel model) internal {
        factory.setCapacityModel(address(model), _pairs());
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }
}
