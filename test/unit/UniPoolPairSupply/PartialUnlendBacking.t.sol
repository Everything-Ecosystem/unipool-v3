// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { PartialUnlendHarness, deployPartialUnlendHarness } from "../../harness/PartialUnlendHarness.t.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../../utils/LPToken.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../../utils/SupplyTokenBeacon.sol";

contract PartialUnlendBackingTest is Test {
    uint128 internal constant RESERVE = 1000e18;
    uint128 internal constant SURPLUS = 999;

    PartialUnlendHarness internal pair;
    MockERC20 internal token0;
    MockERC20 internal token1;
    address internal supplier = address(0xBEEF);

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        PartialUnlendHarness impl = deployPartialUnlendHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), address(this));
        UniPoolFactory fi = deployUniPoolFactory();
        UniPoolFactory factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(address(this), RESERVE);
        token1.mint(address(this), RESERVE);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, RESERVE, RESERVE, address(0xA11CE));
        pair = PartialUnlendHarness(address(p));
        pair.seedToken0Index(1000 * RAY);
        token0.mint(address(pair), SURPLUS);
    }

    function _supply(uint128 amount) internal returns (uint128 shares_) {
        token0.mint(supplier, amount);
        vm.startPrank(supplier);
        token0.approve(address(pair), type(uint256).max);
        (shares_,) = pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    function test_unlendShares_burningTheOnlyShareReleasesTheWholePrincipal() public {
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        uint256 sharesBefore = pair.totalSupplyShares0();

        assertEq(_supply(1000), 1, "a 1000-wei deposit mints exactly one share at L = 1000 RAY");
        assertEq(pair.supplyBalance0(), 1000, "the deposit occupies the lend budget");
        assertGt(IUniPoolPair(address(pair)).getSideCap(true), capBefore, "the deposit lifts borrow capacity");

        vm.prank(supplier);
        (uint256 withdrawn,) = pair.unlendShares(true, 1, address(0));

        assertEq(withdrawn, 1000, "the burned share pays its full grown value");
        (uint128 raw, uint128 shares, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
        assertEq(shares, 0, "the single share was burned");
        assertEq(raw, 0, "the principal left with the share");
        assertEq(value, 0, "nothing redeemable remains");
        assertEq(pair.supplyBalance0(), 0, "no share-less principal survives in the aggregate");
        assertEq(pair.totalSupplyShares0(), sharesBefore, "the minted share was fully retired");
        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true), capBefore, "borrow capacity returns to its pre-supply value"
        );
        assertEq(token0.balanceOf(supplier), 1000, "the supplier got exactly the deposit back");
        assertEq(token0.balanceOf(address(pair)), uint256(RESERVE) + SURPLUS, "the surplus stayed unreserved");
    }

    function test_unlendShares_partialRemainderStaysWithdrawable() public {
        assertEq(_supply(3000), 3, "a 3000-wei deposit mints three shares at L = 1000 RAY");

        vm.prank(supplier);
        (uint256 first,) = pair.unlendShares(true, 1, address(0));

        (uint128 raw, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(supplier, true);
        assertEq(first, 1000, "the burned share pays its grown value");
        assertEq(shares, 2, "two shares remain");
        assertEq(raw, 2000, "the debit follows the burned share");
        assertEq(pair.supplyBalance0(), 2000, "the aggregate tracks the position");

        vm.prank(supplier);
        (uint256 second,) = pair.unlendShares(true, shares, address(0));

        assertEq(second, 2000, "the remainder redeems in full");
        assertEq(pair.supplyBalance0(), 0, "the aggregate is clear");
        assertEq(token0.balanceOf(supplier), 3000, "every wei of the deposit came back");
    }

    function test_lend_revertsWhenTheDepositBuysNoShare() public {
        token0.mint(supplier, 999);
        vm.startPrank(supplier);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.lendAssets(true, 999, address(0));
        vm.stopPrank();
    }
}
