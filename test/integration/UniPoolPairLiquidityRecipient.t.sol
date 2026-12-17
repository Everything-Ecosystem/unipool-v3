// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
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
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairLiquidityRecipientTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal attacker = address(0xBEEF);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    uint256 internal lpMinted;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);
        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p, uint256 lpAmount) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(p));
        lpMinted = lpAmount;

        token0.mint(owner, 100e18);
        token1.mint(owner, 50e18);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function test_burn_zeroRecipientPaysTheCaller() public {
        uint256 lpAmount = lpMinted / 4;
        uint256 lpBefore = lpOf(address(pair)).balanceOf(lp);
        uint256 caller0Before = token0.balanceOf(lp);
        uint256 caller1Before = token1.balanceOf(lp);

        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = pair.burn(lpAmount, address(0));

        assertEq(lpBefore - lpOf(address(pair)).balanceOf(lp), lpAmount, "the caller's LP is debited");
        assertEq(token0.balanceOf(lp) - caller0Before, amount0, "token0 paid to the caller");
        assertEq(token1.balanceOf(lp) - caller1Before, amount1, "token1 paid to the caller");
        assertEq(token0.balanceOf(address(0)), 0, "nothing reached the zero address");
        assertEq(token1.balanceOf(address(0)), 0, "nothing reached the zero address");
    }

    function test_burn_tokenRecipientReceivesThePayout() public {
        uint256 held0 = token0.balanceOf(address(token1));
        uint256 held1 = token1.balanceOf(address(token1));

        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = pair.burn(lpMinted / 4, address(token1));

        assertGt(amount0, 0, "token0 paid");
        assertGt(amount1, 0, "token1 paid");
        assertEq(token0.balanceOf(address(token1)) - held0, amount0, "token0 paid to the token address");
        assertEq(token1.balanceOf(address(token1)) - held1, amount1, "token1 paid to the token address");
    }

    function test_burn_burnsOnlyTheCallersLp() public {
        address holder = address(0xB0B);
        uint256 half = lpMinted / 2;
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(holder, half);
        vm.stopPrank();
        uint256 supplyBefore = lpOf(address(pair)).totalSupply();

        vm.prank(lp);
        pair.burn(half / 2, lp);

        assertEq(lpOf(address(pair)).balanceOf(lp), lpMinted - half - half / 2, "the caller's LP is burned");
        assertEq(lpOf(address(pair)).balanceOf(holder), half, "another holder's LP is untouched");
        assertEq(lpOf(address(pair)).totalSupply(), supplyBefore - half / 2, "supply shrinks by exactly lpAmount");
    }

    function test_burn_revertsWhenLpAmountExceedsCallersBalance() public {
        address holder = address(0xB0B);
        uint256 half = lpMinted / 2;
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(holder, half);
        vm.stopPrank();

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, holder, half, half + 1));
        pair.burn(half + 1, holder);
    }

    function test_burn_lpMintedToThePairIsNotBurnableByAThirdParty() public {
        uint256 parked = pair.mint(20e18, 10e18, address(pair), "");

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, attacker, 0, parked));
        pair.burn(parked, attacker);

        assertEq(lpOf(address(pair)).balanceOf(address(pair)), parked, "the LP on the pair is intact");
        assertEq(token0.balanceOf(attacker), 0, "the attacker received no token0");
        assertEq(token1.balanceOf(attacker), 0, "the attacker received no token1");
    }

    function test_mint_zeroRecipientRevertsInvalidTo() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTo.selector);
        pair.mint(20e18, 10e18, address(0), "");
    }

    function test_mint_tokenRecipientReceivesTheLp() public {
        uint256 lpAmount = pair.mint(20e18, 10e18, address(token0), "");

        assertGt(lpAmount, 0, "lp minted");
        assertEq(lpOf(address(pair)).balanceOf(address(token0)), lpAmount, "the token address holds the lp");
    }

    function test_burn_toTheLpPaysBothTokens() public {
        vm.prank(lp);
        (uint128 out0, uint128 out1) = pair.burn(lpMinted, lp);

        assertGt(out0, 0, "token0 paid");
        assertGt(out1, 0, "token1 paid");
        assertEq(token0.balanceOf(lp), out0, "the lp holds the token0 payout");
        assertEq(token1.balanceOf(lp), out1, "the lp holds the token1 payout");
    }
}
