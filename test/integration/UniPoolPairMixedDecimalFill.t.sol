// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { FillTickParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract DecimalMockERC20 is IERC20 {
    string public name = "Mock";
    string public symbol = "MCK";
    uint8 public decimals;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function setDecimals(uint8 d) external {
        decimals = d;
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
        require(allowed >= amount);
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(balanceOf[from] >= amount);
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

contract UniPoolPairMixedDecimalFillTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    UniPoolFactory internal factory;
    UpgradeableBeacon internal beacon;

    function setUp() public {
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        beacon = deployUpgradeableBeacon(address(impl), owner);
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
    }

    function _deployPair(uint8 dec0, uint8 dec1)
        internal
        returns (UniPoolPairFillHarness pair, DecimalMockERC20 token0, DecimalMockERC20 token1)
    {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(dec0);
        token1.setDecimals(dec1);

        uint128 genesis0 = uint128(1_000_000 * 10 ** dec0);
        uint128 genesis1 = uint128(1_000_000 * 10 ** dec1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        _zeroFees(one);
    }

    function _fillLowSideOrderAndCollect(uint8 dec0, uint8 dec1) internal returns (uint256 makerOutRaw, uint8 outDec) {
        (UniPoolPairFillHarness pair, DecimalMockERC20 token0, DecimalMockERC20 token1) = _deployPair(dec0, dec1);

        bool sellToken0 = dec0 <= dec1;
        DecimalMockERC20 sellToken = sellToken0 ? token0 : token1;
        DecimalMockERC20 buyToken = sellToken0 ? token1 : token0;
        uint8 sellDec = sellToken0 ? dec0 : dec1;
        outDec = sellToken0 ? dec1 : dec0;

        int16 tick = sellToken0 ? int16(-1) : int16(1);
        uint128 orderRaw = uint128(100 * 10 ** sellDec);
        sellToken.mint(maker, orderRaw);
        vm.startPrank(maker);
        sellToken.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(sellToken0, tick, orderRaw, false, address(0));
        vm.stopPrank();

        uint128 fillIn = uint128(1_000_000 * 10 ** outDec);
        buyToken.mint(taker, fillIn);
        vm.startPrank(taker);
        buyToken.approve(address(pair), type(uint256).max);
        pair.fillTick(
            FillTickParams({ isToken0Out: sellToken0, tick: tick, amountIn: fillIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();

        uint256 before = buyToken.balanceOf(maker);
        vm.prank(maker);
        pair.collectOrder(orderId, address(0));
        makerOutRaw = buyToken.balanceOf(maker) - before;
    }

    function _assertParityFill(uint8 dec0, uint8 dec1) internal {
        (uint256 makerOutRaw, uint8 outDec) = _fillLowSideOrderAndCollect(dec0, dec1);
        uint256 parityRaw = 100 * 10 ** outDec;
        assertGe(makerOutRaw, parityRaw * 90 / 100, "maker underpaid relative to whole-token parity");
        assertLe(makerOutRaw, parityRaw * 110 / 100, "maker overpaid relative to whole-token parity");
    }

    function test_mixedDecimal6_18_makerPaidWholeTokenParity() public {
        _assertParityFill(6, 18);
    }

    function test_mixedDecimal18_6_makerPaidWholeTokenParity() public {
        _assertParityFill(18, 6);
    }

    function test_mixedDecimal8_18_makerPaidWholeTokenParity() public {
        _assertParityFill(8, 18);
    }

    function test_mixedDecimal6_8_makerPaidWholeTokenParity() public {
        _assertParityFill(6, 8);
    }

    function test_equalDecimal18_18_makerPaidWholeTokenParity() public {
        _assertParityFill(18, 18);
    }

    function test_mixedDecimal6_18_swapSweepPaysMakerParity() public {
        (UniPoolPairFillHarness pair, DecimalMockERC20 token0, DecimalMockERC20 token1) = _deployPair(6, 18);

        int16 tick = -1;
        uint128 orderRaw = 100e6;
        token0.mint(maker, orderRaw);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, orderRaw, false, address(0));
        vm.stopPrank();

        uint128 amountIn = 50_000e18;
        bool crossed;
        for (uint256 i; i < 40; ++i) {
            (, uint256 wallOut,,) = IUniPoolPair(address(pair)).quoteAmountOut(true, amountIn);
            if (wallOut >= orderRaw) {
                crossed = true;
                break;
            }
            amountIn = uint128(uint256(amountIn) * 2);
        }
        assertTrue(crossed, "no swap size crossed the wall");

        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();

        vm.prank(maker);
        pair.collectOrder(orderId, address(0));
        uint256 makerDai = token1.balanceOf(maker);
        assertGe(makerDai, 90e18, "maker underpaid on the swap sweep path");
        assertLe(makerDai, 110e18, "maker overpaid on the swap sweep path");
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
