// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    UniPoolPairGrowthCapHarness,
    deployUniPoolPairGrowthCapHarness
} from "../harness/UniPoolPairGrowthCapHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairGrowthCapHarness;

/// @title End-to-end proof of the LENT wall-fill GROWTH cap ({UniPoolPairSweep._lentDeliveryCap}).
/// @notice A lent order accrues yield through `supplyIndex`. When a fill must deliver that yield but the side has no
/// realized surplus and no fronting room, the pre-cap code funded the gap by debiting the SHARED `orderBalance` —
/// co-resident makers' escrow — while reducing `lentOrderTotal` only by the filled raw principal. That left the
/// side with `orderBalance < lentOrderTotal`: unbacked lent claims plus borrow capacity priced off principal no
/// escrow stands behind. The cap sizes the fill to what the surplus and the front can actually fund and leaves the
/// rest resting, so the custody debit is principal-exact on every path.
contract UniPoolPairLentFillGrowthCapTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal coResident = address(0x3A22);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairGrowthCapHarness internal pair;

    uint128 internal constant WALL = 50_000e18;
    uint128 internal constant CO_RESIDENT = 40_000e18;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairGrowthCapHarness impl = deployUniPoolPairGrowthCapHarness();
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
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairGrowthCapHarness(address(p));
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, only);
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, uint128 amount, int24 tick) internal returns (uint256 id) {
        id = _place(who, amount, tick, true);
    }

    function _place(address who, uint128 amount, int24 tick, bool wantsLent) internal returns (uint256 id) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(true, tick, amount, wantsLent, address(0));
        vm.stopPrank();
    }

    function _swapToken0Out(uint128 amountIn) internal returns (uint256 out) {
        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        out = token0.balanceOf(taker) - before;
    }

    function _assertEscrowBacksLentPrincipal(string memory tag) internal view {
        Ledger memory l = pair.ledger0();
        assertGe(l.orderBalance, l.lentOrderTotal, string.concat("orderBalance fell below lentOrderTotal: ", tag));
    }

    function test_lentFill_unfundedGrowthLeavesTheWallResting() public {
        _place(maker, WALL, _spotTick());
        _place(coResident, CO_RESIDENT, _spotTick() - 3000, false);

        Ledger memory pre = pair.ledger0();
        assertEq(pre.frontedYield, 0, "precondition: no fronting room");
        assertEq(pre.orderBalance, WALL + CO_RESIDENT, "precondition: both escrows are custodied");
        assertEq(pre.lentOrderTotal, WALL, "precondition: only the wall is admitted lent");

        pair.setSupplyIndex(true, pre.supplyIndex.fullMulDiv(102, 100));

        uint256 out = _swapToken0Out(400_000e18);

        Ledger memory post = pair.ledger0();
        assertGt(out, 0, "the taker is still served off the curve");
        assertEq(post.orderBalance, pre.orderBalance, "no escrow left custody for unfundable growth");
        assertEq(post.lentOrderTotal, pre.lentOrderTotal, "the wall stayed resting for a later, funded pass");
        assertEq(post.frontedYield, 0, "nothing was fronted");
        _assertEscrowBacksLentPrincipal("after the unfunded pass");
    }

    function test_lentFill_coResidentEscrowSurvivesAnUnfundedPass() public {
        _place(maker, WALL, _spotTick());
        uint256 coResidentId = _place(coResident, CO_RESIDENT, _spotTick() - 3000, false);

        pair.setSupplyIndex(true, pair.ledger0().supplyIndex.fullMulDiv(102, 100));
        _swapToken0Out(400_000e18);

        uint256 before = token0.balanceOf(coResident);
        vm.prank(coResident);
        pair.cancelOrder(coResidentId, 0, false, address(0));
        assertEq(
            token0.balanceOf(coResident) - before,
            CO_RESIDENT,
            "the untouched maker's escrow was consumed to fund someone else's yield"
        );
        _assertEscrowBacksLentPrincipal("after the co-resident cancel");
    }

    function test_lentFill_ungrownWallStillFillsWhole() public {
        int24 wallTick = _spotTick();
        _place(maker, WALL, wallTick);

        Ledger memory pre = pair.ledger0();
        assertEq(pre.supplyIndex, RAY, "precondition: no accrued growth, the cap cannot bind");

        uint256 out = _swapToken0Out(400_000e18);

        Ledger memory post = pair.ledger0();
        assertGt(out, 0, "the taker was served");
        assertLt(post.lentOrderTotal, pre.lentOrderTotal, "the ungrown wall still fills");
        _assertEscrowBacksLentPrincipal("after the funded fill");
    }

    function test_quoteAmountOut_matchesExecutionUnderTheGrowthCap() public {
        int24 wallTick = _spotTick();
        _place(maker, WALL, wallTick);
        _place(coResident, CO_RESIDENT, _spotTick() - 3000, false);

        Ledger memory pre = pair.ledger0();
        pair.setSupplyIndex(true, pre.supplyIndex.fullMulDiv(102, 100));

        (uint128 quoted, uint256 quotedWall,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, 400_000e18);
        uint256 executed = _swapToken0Out(400_000e18);

        assertEq(executed, quoted, "quote and execution diverged under the growth cap");
        assertEq(
            quotedWall,
            uint256(pre.orderBalance) - pair.ledger0().orderBalance,
            "the quoted wall leg diverged from the executed custody debit"
        );
    }
}
