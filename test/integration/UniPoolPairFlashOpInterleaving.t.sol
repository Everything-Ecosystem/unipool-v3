// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract SwapThenFlashLegit is IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;
    address internal immutable T0;
    uint128 internal immutable FLASH_AMT;

    constructor(IUniPoolPair pair, address token0_, uint128 flashAmount) {
        PAIR = pair;
        T0 = token0_;
        FLASH_AMT = flashAmount;
    }

    function run(uint128 swapIn) external {
        PAIR.swap(
            SwapParams({ amountIn: swapIn, amountOut: 0, isToken0Out: false, to: address(this), callBackData: "" })
        );
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        token.transfer(msg.sender, amount);
        PAIR.flashLoan(T0, FLASH_AMT, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        IERC20(token).approve(address(PAIR), amount + fee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract SwapPaidByFlashClawback is IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function run(uint128 swapIn) external {
        PAIR.swap(
            SwapParams({ amountIn: swapIn, amountOut: 0, isToken0Out: false, to: address(this), callBackData: "" })
        );
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        PAIR.flashLoan(address(token), amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        IERC20(token).transfer(address(PAIR), amount);
        IERC20(token).approve(address(PAIR), amount + fee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract UnlendAtLoweredBalance is IUniPoolFlashBorrower {
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function flash(IUniPoolPair initPair, address initToken, uint256 initAmount) external {
        initPair.flashLoan(initToken, initAmount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        (, uint128 held,) = PAIR.getSupplyPosition(address(this), true);
        try PAIR.unlendShares(true, held, address(0)) returns (uint256, uint128) { } catch { }
        IERC20(token).approve(address(PAIR), amount + fee);
    }
}

contract UniPoolPairFlashOpInterleavingTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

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
        token0.mint(owner, 4_000_000e18);
        token1.mint(owner, 2_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
    }

    function _poolStateHash() internal view returns (bytes32) {
        return keccak256(
            abi.encode(token0.balanceOf(address(pair)), token1.balanceOf(address(pair)), pair.ledger0(), pair.ledger1())
        );
    }

    function test_opThenFlash_swapCallbackSourcesFlash_valueNeutral() public {
        uint128 x = 10_000e18;
        uint256 snap = vm.snapshotState();

        address user = address(0xB0B);
        token0.mint(user, x);
        vm.startPrank(user);
        token0.approve(address(pair), x);
        pair.swap(SwapParams({ amountIn: x, amountOut: 0, isToken0Out: false, to: user, callBackData: "" }));
        vm.stopPrank();
        bytes32 stateA = _poolStateHash();
        uint256 userOut = token1.balanceOf(user);

        vm.revertToState(snap);

        SwapThenFlashLegit mock = new SwapThenFlashLegit(IUniPoolPair(address(pair)), address(token0), 30_000e18);
        token0.mint(address(mock), x);
        mock.run(x);
        bytes32 stateB = _poolStateHash();
        uint256 mockOut = token1.balanceOf(address(mock));

        assertEq(stateB, stateA, "op->flash value-neutral: pool state == standalone swap");
        assertEq(mockOut, userOut, "swap output identical - the inner flash confers no advantage");
    }

    function test_opThenFlash_flashFundedSwapPaymentClawedBack_reverts() public {
        uint128 x = 10_000e18;
        SwapPaidByFlashClawback mock = new SwapPaidByFlashClawback(IUniPoolPair(address(pair)));
        vm.expectRevert();
        mock.run(x);
    }

    function test_exit_unlendAtLoweredBalanceDuringFlash_solventAndNoAdvantage() public {
        uint128 supplyAmt = 100_000e18;
        uint128 flashAmt = 400_000e18;

        uint256 snap = vm.snapshotState();
        UnlendAtLoweredBalance actorA = new UnlendAtLoweredBalance(IUniPoolPair(address(pair)));
        token0.mint(address(actorA), supplyAmt);
        vm.startPrank(address(actorA));
        token0.approve(address(pair), type(uint256).max);
        (uint128 mintedA,) = pair.lendAssets(true, supplyAmt, address(0));
        (uint256 withdrawnA,) = pair.unlendShares(true, mintedA, address(0));
        vm.stopPrank();
        int256 netA = int256(token0.balanceOf(address(actorA))) - int256(uint256(supplyAmt));
        assertEq(withdrawnA, uint256(supplyAmt), "standalone unlend returns the lent principal");
        vm.revertToState(snap);

        UnlendAtLoweredBalance mock = new UnlendAtLoweredBalance(IUniPoolPair(address(pair)));
        token0.mint(address(mock), supplyAmt);
        vm.startPrank(address(mock));
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, supplyAmt, address(0));
        vm.stopPrank();

        mock.flash(IUniPoolPair(address(pair)), address(token0), flashAmt);

        int256 netB = int256(token0.balanceOf(address(mock))) - int256(uint256(supplyAmt));
        assertLe(netB, netA, "flash-lowered unlend nets no more than a standalone unlend");
    }
}
