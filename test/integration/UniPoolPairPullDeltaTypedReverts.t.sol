// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { FlashBorrowerMock } from "./UniPoolPairFlash.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { SwapCallbackPayer } from "./UniPoolPairSwap.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract ReceiverDebitToken is IERC20 {
    string public name = "Receiver Debit";
    string public symbol = "RDT";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    address public debitTarget;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function setDebitTarget(address target) external {
        debitTarget = target;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        balanceOf[from] -= amount;
        if (to == debitTarget) {
            balanceOf[to] -= amount;
        } else {
            balanceOf[to] += amount;
        }
        emit Transfer(from, to, amount);
    }
}

contract UniPoolPairPullDeltaTypedRevertsTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    MockERC20 internal normalToken;
    ReceiverDebitToken internal debitToken;
    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    bool internal debitIsToken0;

    function setUp() public {
        normalToken = new MockERC20("Mock A", "MCKA");
        debitToken = new ReceiverDebitToken();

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

        normalToken.mint(owner, 1_000_000e18);
        debitToken.mint(owner, 1_000_000e18);
        normalToken.approve(address(factory), type(uint256).max);
        debitToken.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(normalToken), address(debitToken), 10_000, 1_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(p));
        (IERC20 token0,) = p.getTokens();
        debitIsToken0 = address(token0) == address(debitToken);

        debitToken.setDebitTarget(address(pair));
    }

    function test_swap_transferFromPullThatLowersTheBalanceRevertsInsufficientInput() public {
        debitToken.mint(taker, 1000e18);
        vm.startPrank(taker);
        debitToken.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        pair.swap(_swapDebitIn(1000e18, taker));
        vm.stopPrank();
    }

    function test_swap_callbackPullThatLowersTheBalanceRevertsInsufficientInput() public {
        SwapCallbackPayer payer = new SwapCallbackPayer(address(pair));
        debitToken.mint(address(payer), 1000e18);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        payer.doSwap(_swapDebitIn(1000e18, address(payer)));
    }

    function test_flashLoan_pullThatLowersTheBalanceRevertsInsufficientPayment() public {
        FlashBorrowerMock borrower = new FlashBorrowerMock();
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        uint256 pairBefore = debitToken.balanceOf(address(pair));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        borrower.flash(IUniPoolPair(address(pair)), address(debitToken), 25_000e18);

        assertEq(debitToken.balanceOf(address(pair)), pairBefore, "the flash rolled back");
    }

    function test_fillTick_pullThatLowersTheBalanceRevertsInsufficientInput() public {
        int24 tick = debitIsToken0 ? _spotTick() + 20 : _spotTick() - 20;
        normalToken.mint(maker, 1000e18);
        vm.startPrank(maker);
        normalToken.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(!debitIsToken0, tick, 1000e18, false, address(0));
        vm.stopPrank();

        debitToken.mint(taker, 1e30);
        vm.startPrank(taker);
        debitToken.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        pair.fillTick(
            FillTickParams({ isToken0Out: !debitIsToken0, tick: tick, amountIn: 1e30, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function test_mint_pullThatLowersTheBalanceRevertsInsufficientPayment() public {
        normalToken.mint(owner, 100e18);
        debitToken.mint(owner, 100e18);
        normalToken.approve(address(pair), type(uint256).max);
        debitToken.approve(address(pair), type(uint256).max);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        pair.mint(10e18, 10e18, owner, "");
    }

    function test_swap_callbackShortPayOfAStandardTokenRevertsInsufficientInput() public {
        SwapCallbackPayer payer = new SwapCallbackPayer(address(pair));
        payer.setPayFractionBps(5000);
        normalToken.mint(address(payer), 1000e18);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        payer.doSwap(
            SwapParams({
                amountIn: 1000e18, amountOut: 0, isToken0Out: debitIsToken0, to: address(payer), callBackData: ""
            })
        );
    }

    function test_swap_transferFromPullOnASaturatedBalanceRevertsInsufficientInput() public {
        normalToken.mint(taker, 1000e18);
        _mockPairBalance(normalToken, type(uint256).max);

        vm.startPrank(taker);
        normalToken.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        pair.swap(_swapNormalIn(1000e18, taker));
        vm.stopPrank();
    }

    function test_swap_callbackPullOnASaturatedBalanceRevertsInsufficientInput() public {
        SwapCallbackPayer payer = new SwapCallbackPayer(address(pair));
        normalToken.mint(address(payer), 1000e18);
        _mockPairBalance(normalToken, type(uint256).max);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        payer.doSwap(_swapNormalIn(1000e18, address(payer)));
    }

    function test_flashLoan_pullOnASaturatedBalanceRevertsInsufficientPayment() public {
        FlashBorrowerMock borrower = new FlashBorrowerMock();
        borrower.setMode(FlashBorrowerMock.Mode.RepayFull);
        _mockPairBalance(normalToken, type(uint256).max);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientPayment.selector);
        borrower.flash(IUniPoolPair(address(pair)), address(normalToken), 25_000e18);
    }

    function test_fillTick_pullOnASaturatedBalanceRevertsInsufficientInput() public {
        debitToken.setDebitTarget(address(0));
        int24 tick = debitIsToken0 ? _spotTick() + 20 : _spotTick() - 20;
        normalToken.mint(maker, 1000e18);
        vm.startPrank(maker);
        normalToken.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(!debitIsToken0, tick, 1000e18, false, address(0));
        vm.stopPrank();

        debitToken.mint(taker, 1e30);
        _mockPairBalance(debitToken, type(uint256).max);
        vm.startPrank(taker);
        debitToken.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        pair.fillTick(
            FillTickParams({ isToken0Out: !debitIsToken0, tick: tick, amountIn: 1e30, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _swapDebitIn(uint128 amountIn, address to) internal view returns (SwapParams memory params_) {
        params_ =
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: !debitIsToken0, to: to, callBackData: "" });
    }

    function _swapNormalIn(uint128 amountIn, address to) internal view returns (SwapParams memory params_) {
        params_ = SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: debitIsToken0, to: to, callBackData: "" });
    }

    function _mockPairBalance(IERC20 token, uint256 balance) internal {
        vm.mockCall(
            address(token), abi.encodeWithSelector(IERC20.balanceOf.selector, address(pair)), abi.encode(balance)
        );
    }

    function _spotTick() internal view returns (int24 tick_) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        tick_ = TickMath._calcTickAtPrice((r1 * 1e18) / r0, TickMath.Rounding.Down, OnePercentGrid.GRID);
    }
}
