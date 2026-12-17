// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import {
    SideView,
    UniPoolPairInternalsHarness,
    deployUniPoolPairInternalsHarness
} from "./UniPoolPairReserveBacking.t.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

contract UniPoolPairReserveOutflowFoldTest is Test {
    uint256 constant RAY = 1e27;
    uint256 constant HIGH_INDEX = 1e9 * RAY;
    uint256 constant SHARE_VALUE = 1e9;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0x7124D);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairInternalsHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairInternalsHarness impl = deployUniPoolPairInternalsHarness();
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
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairInternalsHarness(address(p));

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        _zeroFees(pairs);

        pair.forceSupplyIndex(true, HIGH_INDEX);
        SideView memory v = pair.sideView(true);
        token0.mint(address(pair), uint256(v.reserveShares) * SHARE_VALUE - token0.balanceOf(address(pair)));

        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_swap_subShareOutputsBurnSharesAndKeepWedgeExact() public {
        uint256 wedgeBefore = _wedge0();
        SideView memory pre = pair.sideView(true);
        for (uint256 i; i < 5; ++i) {
            uint256 out = _swapToken0Out(1e6);
            assertGt(out, 0, "swap paid real output");
            assertLt(out, SHARE_VALUE, "output stays below one share's value");
            assertEq(_wedge0(), wedgeBefore, "outflow minted no phantom claim");
        }
        SideView memory post = pair.sideView(true);
        assertLt(post.reserveShares, pre.reserveShares, "sub-share outputs still burned shares");
        assertEq(
            pre.totalSupplyShares - uint256(pre.reserveShares),
            post.totalSupplyShares - uint256(post.reserveShares),
            "share ledgers debited in lockstep"
        );
    }

    function test_swap_staleDustNeverRemintsAfterOutflow() public {
        uint256 wedgeBefore = _wedge0();

        _swapToken0In(950_000_000);
        SideView memory afterInflow = pair.sideView(true);
        assertEq(afterInflow.reserveDust, 950_000_000, "sub-share inflow banked as dust");
        assertEq(_wedge0(), wedgeBefore, "inflow conserved the wedge");

        uint256 out = _swapToken0Out(900_000_000);
        SideView memory afterOutflow = pair.sideView(true);
        assertLe(out, 950_000_000, "outflow within the banked dust");
        assertEq(afterOutflow.reserveDust, 950_000_000 - out, "outflow spent the banked dust first");
        assertEq(afterOutflow.reserveShares, afterInflow.reserveShares, "dust covered the outflow, no share burn");
        assertEq(_wedge0(), wedgeBefore, "outflow conserved the wedge");

        _swapToken0In(960_000_000);
        assertEq(_wedge0(), wedgeBefore, "later inflow minted only against live backing");
    }

    function test_burn_spendsBankedDustAndDropsWedgeByPaidInterest() public {
        _swapToken0In(950_000_000);
        SideView memory pre = pair.sideView(true);
        uint256 wedgeBefore = _wedge0();
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 10;
        uint256 totalSupply = lpOf(address(pair)).totalSupply();

        vm.startPrank(lp);
        (uint128 amount0,) = pair.burn(lpAmount, lp);
        vm.stopPrank();

        uint256 principal0 = (uint256(pre.pricingReserve) * lpAmount) / totalSupply;
        uint256 interest0 = amount0 - principal0;
        uint256 wedgeDrop = wedgeBefore - _wedge0();
        assertEq(wedgeDrop, interest0, "the claim drops by exactly the paid interest");
        SideView memory post = pair.sideView(true);
        assertEq(
            uint256(pre.reserveShares) * SHARE_VALUE + pre.reserveDust
                - (uint256(post.reserveShares) * SHARE_VALUE + post.reserveDust),
            amount0,
            "the LP basis drops by exactly the payout"
        );

        uint256 remainder = amount0 - pre.reserveDust;
        uint256 expectedDust = (SHARE_VALUE - (remainder % SHARE_VALUE)) % SHARE_VALUE;
        assertEq(post.reserveDust, expectedDust, "one fold spent the banked dust and re-banked the over-burn");
    }

    function test_burn_fullExitStaysSolventAtGrownIndex() public {
        for (uint256 i; i < 3; ++i) {
            _swapToken0Out(1e6);
        }
        uint256 wedgeBefore = _wedge0();
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);
        uint256 pairToken0 = token0.balanceOf(address(pair));

        vm.startPrank(lp);
        (uint128 amount0,) = pair.burn(lpBalance, lp);
        vm.stopPrank();

        assertLe(amount0, pairToken0, "full exit paid from real backing only");
        assertLt(_wedge0(), wedgeBefore / 1e6, "no residual phantom claim after the full exit");
    }

    function _wedge0() internal view returns (uint256 wedge_) {
        SideView memory v = pair.sideView(true);
        wedge_ = uint256(v.reserveShares) * SHARE_VALUE + v.reserveDust - v.pricingReserve;
    }

    function _swapToken0Out(uint128 amountIn) internal returns (uint256 out_) {
        token1.mint(trader, amountIn);
        uint256 balanceBefore = token0.balanceOf(trader);
        vm.prank(trader);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        out_ = token0.balanceOf(trader) - balanceBefore;
    }

    function _swapToken0In(uint128 amountIn) internal returns (uint256 out_) {
        token0.mint(trader, amountIn);
        uint256 balanceBefore = token1.balanceOf(trader);
        vm.prank(trader);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" }));
        out_ = token1.balanceOf(trader) - balanceBefore;
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(address(factory));
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}
