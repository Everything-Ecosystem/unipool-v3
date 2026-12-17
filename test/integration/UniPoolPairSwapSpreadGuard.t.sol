// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

/// @title Coverage for the swap spread guard ({UniPoolPairFees.validateSpreads}, `swapPriceToleranceBps`).
/// @notice Proves the guard on the public {UniPoolPair.swap} path: a single
/// swap that pushes the post-swap Curve V2 spot past the lagging opposite band anchor by more than
/// `swapPriceToleranceBps` reverts {UniPoolPairExcessiveSpread}; normal-size swaps pass; and the `type(uint16).max`
/// sentinel disables the guard. The band starts collapsed at the genesis spot (first-mint init), so within
/// the setUp block the anchor for either direction is the genesis spot and a large swap exceeds the 10% default
/// tolerance. The healing property (only the OPPOSITE side is checked, so a heal back toward the band is not blocked)
/// is a structural consequence of the opposite-anchor selection, documented on {_validateSpreads}.
contract UniPoolPairSwapSpreadGuardTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    // A single swap moving the spot well past the 10% default tolerance, and a normal-size one that does not. The two
    // directions need different nominals: near the balanced genesis peg the Curve V2 curve is flat, and the token1-OUT
    // direction adds token0 to the LARGER (2M) reserve, so it needs a bigger input than the token0-OUT direction (which
    // draws the 1M token1 reserve) to shift the spot the same 10%.
    uint128 internal constant LARGE_BUY_IN = 400_000e18; // token1 in (token0 out) → >10% spot move
    uint128 internal constant LARGE_SELL_IN = 1_200_000e18; // token0 in (token1 out) → >10% spot move
    uint128 internal constant SMALL_IN = 1000e18; // ~0.1% of a reserve → well within tolerance

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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
        // the default test config sets the tolerance (DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS = 1000 = 10%) — the
        // guard is ACTIVE for this suite (unlike the fill/seam mechanism suites, which disable it in their setUp).
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(p));

        // fund + approve the trader once, so the swap is the FIRST external call in each test (lets `vm.expectRevert`
        // target the swap itself, not a preceding mint/approve).
        token0.mint(trader, 10_000_000e18);
        token1.mint(trader, 10_000_000e18);
        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _swapParams(uint128 amountIn, bool isToken0Out) internal view returns (SwapParams memory) {
        return SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" });
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal {
        vm.prank(trader);
        pair.swap(_swapParams(amountIn, isToken0Out));
    }

    function _disableGuard() internal {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
    }

    /* ─────────────────────────── public swap() path
    ─────────────────────────── */

    /// @custom:scenario A large token0-OUT swap (spot falls) drops the post-swap spot > 10% below the lagging upper
    /// anchor `priceBuy` → reverts.
    function test_guard_revertsOnLargeBuy() public {
        vm.prank(trader);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        pair.swap(_swapParams(LARGE_BUY_IN, true));
    }

    /// @custom:scenario A large token1-OUT swap (spot rises) lifts the post-swap spot > 10% above the lagging lower
    /// anchor `priceSell` → reverts.
    function test_guard_revertsOnLargeSell() public {
        vm.prank(trader);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExcessiveSpread.selector);
        pair.swap(_swapParams(LARGE_SELL_IN, false));
    }

    /// @custom:scenario Normal-size swaps in both directions stay within tolerance → no revert.
    function test_guard_smallSwapWithinToleranceOk() public {
        _swap(SMALL_IN, true);
        _swap(SMALL_IN, false);
    }

    /// @custom:scenario The `type(uint16).max` sentinel disables the guard: the same swap that reverts in
    /// {test_guard_revertsOnLargeBuy} succeeds.
    function test_guard_disabledSentinelAllowsLargeSwap() public {
        _disableGuard();
        _swap(LARGE_BUY_IN, true);
    }
}
