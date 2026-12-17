// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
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
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @notice Swaps on the pair while a flash loan of the swap's OUT token is outstanding.
contract FlashWrappedSwapper is IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair immutable PAIR;
    uint128 swapIn;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
    }

    function setSwapIn(uint128 amount) external {
        swapIn = amount;
    }

    function executeFlash(IUniPoolPair pair, address token, uint256 amount) external {
        pair.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        PAIR.swap(
            SwapParams({ amountIn: swapIn, amountOut: 0, isToken0Out: false, to: address(this), callBackData: "" })
        );
        IERC20(token).approve(msg.sender, amount + fee);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        token.transfer(msg.sender, amount);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @title A flash loan must not change which walls a concurrent swap fills.
/// @notice The sweep's order-leg delivery budget comes from {UniPoolPairClaim.orderEscrowPayoutBase}, which reads
/// `balanceOf`. A flash of the taker's OUT token lowers that balance, and before the flash-outstanding backing was
/// added the budget collapsed to zero and the sweep skipped EVERY wall — the same swap routed entirely through the
/// curve. These tests pin the parity in both directions.
contract UniPoolPairFlashSweepBackingParityTest is Test {
    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolPairFillHarness internal pair;
    FlashWrappedSwapper internal swapper;

    function setUp() public {
        address owner = address(this);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        UniPoolFactory factory = UniPoolFactory(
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
        (IUniPoolPair p,) = createOpenPair(
            factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, address(0xA11CE)
        );
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        _zeroFees(address(factory), pairs);
        swapper = new FlashWrappedSwapper(IUniPoolPair(address(pair)));
    }

    function _placeWall(uint128 amount, int16 offset) internal {
        int24 tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + offset;
        address maker = address(0x1A4E);
        token1.mint(maker, amount);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(false, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _countFills() internal returns (uint256 fills) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) ++fills;
        }
    }

    function _plainSwap(uint128 amountIn) internal returns (uint256 out, uint256 fills) {
        address taker = address(0xB0B);
        token0.mint(taker, amountIn);
        uint256 balBefore = token1.balanceOf(taker);
        vm.recordLogs();
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        out = token1.balanceOf(taker) - balBefore;
        fills = _countFills();
    }

    function _flashWrappedSwap(uint128 amountIn, uint128 flashAmount) internal returns (uint256 out, uint256 fills) {
        swapper.setSwapIn(amountIn);
        token0.mint(address(swapper), amountIn);
        token1.mint(address(swapper), flashAmount);
        uint256 balBefore = token1.balanceOf(address(swapper));
        vm.recordLogs();
        swapper.executeFlash(IUniPoolPair(address(pair)), address(token1), flashAmount);
        out = token1.balanceOf(address(swapper)) - balBefore;
        fills = _countFills();
    }

    function test_flashWrappedSwap_fillsSameWallsAsPlainSwap() public {
        _placeWall(400_000e18, 1);
        uint256 snap = vm.snapshotState();

        (uint256 plainOut, uint256 plainFills) = _plainSwap(200_000e18);
        assertGt(plainFills, 0, "the plain swap must fill the wall");

        vm.revertToState(snap);

        (uint256 flashOut, uint256 flashFills) = _flashWrappedSwap(200_000e18, 1_000_000e18);

        assertEq(flashFills, plainFills, "a flash must not change WHICH walls fill");
        assertEq(flashOut, plainOut, "a flash must not change the taker output");
    }

    function test_flashWrappedSwap_matchesPlainSwapWithoutWalls() public {
        uint256 snap = vm.snapshotState();
        (uint256 plainOut,) = _plainSwap(100_000e18);
        vm.revertToState(snap);
        (uint256 flashOut,) = _flashWrappedSwap(100_000e18, 500_000e18);
        assertEq(flashOut, plainOut, "curve-only swap is flash-invariant");
    }

    function testFuzz_flashWrappedSwap_fillsSameWallsAsPlainSwap(uint128 rawAmountIn, uint128 rawFlash) public {
        uint128 amountIn = uint128(bound(uint256(rawAmountIn), 1e18, 500_000e18));
        uint128 flashAmount = uint128(bound(uint256(rawFlash), 1e18, 1_000_000e18));
        _placeWall(400_000e18, 1);
        uint256 snap = vm.snapshotState();

        (uint256 plainOut, uint256 plainFills) = _plainSwap(amountIn);

        vm.revertToState(snap);

        (uint256 flashOut, uint256 flashFills) = _flashWrappedSwap(amountIn, flashAmount);

        assertEq(flashFills, plainFills, "fills identical for every flash size");
        assertEq(flashOut, plainOut, "output identical for every flash size");
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(address factory_, IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(factory_);
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}
