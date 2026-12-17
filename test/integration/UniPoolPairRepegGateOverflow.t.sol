// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test, Vm } from "forge-std/Test.sol";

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
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

/// @title Permanent regression suite for the REPEG PROFIT-GATE OVERFLOW: a near-total fee-bearing burn leaves the
/// virtual price far above WAD, and the Curve gate's raw `uint256` square then panicked 0x11 on a state the curve
/// can still price.
/// @notice THE RECIPE: a large balanced pool, then a burn of `totalSupply − lockedLiquidity − 1` LP. One wei
/// short of the last-LP threshold, so {UniPoolPairBurn.burn} takes the FEE-BEARING branch: it retains
/// `burnFeePips/PIPS` of the reserves as profit for the survivors while the wrapper burns ~100% of the supply. The
/// remaining `lockedLiquidity + 1` LP wei then legitimately own ~1e27 of reserves, so
/// `virtualPrice = WAD·xcp/supply` lands around 1e41 — past `2^128`, where a uint256 square no longer fits.
/// Raw-squaring that value in the two profit gates would brick swaps: `margin * margin` in
/// {UniPoolPairRepeg.tweakPrice} every residual-bearing swap, and `newVirtualPrice * newVirtualPrice` in
/// {UniPoolPairRepeg._tryRepeg} every swap that additionally cleared the adjustment step. Nothing in the protocol
/// bounds the virtual price: the supply floor is the genesis lock and the reserve ceiling is `MAX_D`, so the ratio's
/// domain reaches ~1e55.
/// In {UniPoolPairRepeg._profitGatePassed} both comparisons run on the exact 512-bit products — total over the whole
/// uint256 domain.
contract UniPoolPairRepegGateOverflowTest is Test {
    uint128 internal constant GENESIS = 1e30;
    uint128 internal constant SWAP_IN = 1e18;
    uint128 internal constant PRICE_MOVE_IN = 2e25;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal taker = address(0x7A4E2);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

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

        token0.mint(owner, GENESIS);
        token1.mint(owner, GENESIS);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS, GENESIS, lp);
        pair = UniPoolPair(address(p));
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
    }

    function _virtualPrice() internal view returns (uint256 virtualPrice_) {
        (,,,, virtualPrice_) = IUniPoolPair(address(pair)).getOracleState();
    }

    function _burnAllButDust() internal {
        uint256 supply = lpOf(address(pair)).totalSupply();
        uint256 lock = IUniPoolPair(address(pair)).getLockedLiquidity();
        vm.prank(lp);
        pair.burn(supply - lock - 1, lp);
        assertEq(lpOf(address(pair)).totalSupply(), lock + 1, "residual supply");

        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        assertGt(reserve0, 1e26, "retained token0");
        assertGt(reserve1, 1e26, "retained token1");
    }

    function test_swap_afterNearTotalFeeBearingBurn() public {
        _burnAllButDust();

        (uint128 quotedOut,,, uint256 residualOut) = IUniPoolPair(address(pair)).quoteAmountOut(true, SWAP_IN);
        assertGt(quotedOut, 0, "quotable");
        assertGt(residualOut, 0, "nonzero residual leg");

        _swap(SWAP_IN, true);

        assertGt(_virtualPrice(), uint256(type(uint128).max), "virtual price past the raw-square domain");
    }

    function test_swap_repegCommitsAfterNearTotalFeeBearingBurn() public {
        _burnAllButDust();

        for (uint256 i; i < 4; ++i) {
            _swap(PRICE_MOVE_IN, true);
            vm.warp(vm.getBlockTimestamp() + 4000);
        }

        vm.recordLogs();
        _swap(SWAP_IN, true);

        bool committed;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IUniPoolPairCore.RepegCommitted.selector) committed = true;
        }
        assertTrue(committed, "repeg gate reached and committed");
        assertGt(_virtualPrice(), uint256(type(uint128).max), "virtual price past the raw-square domain");
    }

    function testFuzz_profitGate_matchesRawSquareWhereverItFits(uint128 value, uint128 xcpProfit) public pure {
        assertEq(
            _profitGatePassedMirror(value, xcpProfit),
            uint256(value) * uint256(value) > uint256(xcpProfit) * 1e18,
            "boundary moved"
        );
    }

    function _profitGatePassedMirror(uint256 value, uint256 xcpProfit) internal pure returns (bool passed_) {
        (uint256 squareHi, uint256 squareLo) = _fullMul(value, value);
        (uint256 boundHi, uint256 boundLo) = _fullMul(xcpProfit, 1e18);
        passed_ = squareHi == boundHi ? squareLo > boundLo : squareHi > boundHi;
    }

    function _fullMul(uint256 x, uint256 y) internal pure returns (uint256 hi_, uint256 lo_) {
        unchecked {
            uint256 mm = mulmod(x, y, type(uint256).max);
            lo_ = x * y;
            hi_ = mm - lo_ - (mm < lo_ ? 1 : 0);
        }
    }
}
