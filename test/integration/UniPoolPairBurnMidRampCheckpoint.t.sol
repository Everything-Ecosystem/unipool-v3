// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MAX_X, MIN_RAMP_TIME, MIN_X } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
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
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

contract UniPoolPairBurnMidRampCheckpointTest is Test {
    using FixedPointMathLib for uint256;

    enum Status {
        Priced,
        OutOfRatio,
        OutOfBounds
    }

    bytes32 internal constant STORAGE_MAIN = 0x437b3950e7479785ca551c4cb45c62a70cbd1a37f13845eeab0b7f480290cd00;
    uint256 internal constant STAMP_SLOT = 4;
    uint256 internal constant INVARIANT_D_SLOT = 9;
    uint64 internal constant CHECKPOINT_UNSOLVED = 1 << 63;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0110);

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public {
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(18);
        token1.setDecimals(18);
        token0.mint(owner, 3000e18 + 7);
        token1.mint(owner, 1000e18 + 11);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, 3000e18 + 7, 1000e18 + 11, lp);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);

        token1.mint(trader, 400e18);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 400e18, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    function _startRampAndWarpToItsMiddle() internal returns (uint64 ann_, uint64 gamma_) {
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME + 1);
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.rampAGamma(ann * 4, gamma * 3, uint64(vm.getBlockTimestamp() + 10 days), pairs);
        vm.warp(vm.getBlockTimestamp() + 5 days + 7);
        (ann_, gamma_,,,,) = pair.getCurveParams();
        assertTrue(ann_ != ann && gamma_ != gamma, "the ramp moved both parameters off the start");
        (uint64 stampAnn, uint64 stampGamma) = _stamp();
        assertTrue(stampAnn != ann_ || stampGamma != gamma_, "the stored checkpoint is stale at the burn's block");
    }

    function _stamp() internal view returns (uint64 ann_, uint64 gamma_) {
        uint256 word = uint256(vm.load(address(pair), bytes32(uint256(STORAGE_MAIN) + STAMP_SLOT)));
        ann_ = uint64(word);
        gamma_ = uint64(word >> 64);
    }

    function _storedD() internal view returns (uint256 d_) {
        d_ = uint256(vm.load(address(pair), bytes32(uint256(STORAGE_MAIN) + INVARIANT_D_SLOT)));
    }

    function _coldSolve(uint64 ann, uint64 gamma) internal view returns (uint256 d_) {
        (,, uint256 priceScale,, uint64 prec0, uint64 prec1) = pair.getCurveParams();
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        uint256 value0 = reserve0 * prec0;
        uint256 value1 = (reserve1 * prec1).fullMulDiv(priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        assertTrue(hi >= MIN_X && hi <= MAX_X, "the committed reserves are inside the solve's scale domain");
        bool ok;
        (d_, ok) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
        assertTrue(ok, "the committed reserves price");
    }

    function _burn(uint256 lpAmount) internal {
        vm.prank(lp);
        pair.burn(lpAmount, lp);
    }

    function test_burn_midRampCheckpointsTheColdSolveAtTheInterpolatedParameters() public {
        (uint64 ann, uint64 gamma) = _startRampAndWarpToItsMiddle();

        _burn(lpOf(address(pair)).balanceOf(lp) / 10);

        assertEq(uint256(pair.getCurveStatus()), uint256(Status.Priced), "the partial burn leaves a priced curve");
        (uint64 stampAnn, uint64 stampGamma) = _stamp();
        assertEq(stampAnn, ann, "the checkpoint is stamped with the interpolated ann");
        assertEq(stampGamma, gamma, "the checkpoint is stamped with the interpolated gamma, the solved flag clear");
        assertEq(_storedD(), _coldSolve(ann, gamma), "invariantD is the cold solve at the ramp's current parameters");
    }

    function test_burn_midRampUnpriceableExitScalesTheReconciledD() public {
        (uint64 ann, uint64 gamma) = _startRampAndWarpToItsMiddle();
        (,,, uint256 reconciledD,,) = pair.getCurveParams();
        assertTrue(reconciledD != _storedD(), "the stale checkpoint differs from its reconciliation");

        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp);
        uint256 supply = pair.getLPSupply();
        assertEq(lpAmount, supply - pair.getLockedLiquidity(), "the last LP's fee-exempt exit");
        _burn(lpAmount);

        assertEq(uint256(pair.getCurveStatus()), uint256(Status.OutOfBounds), "the lock slice does not price");
        assertEq(
            _storedD(),
            reconciledD.fullMulDiv(supply - lpAmount, supply),
            "invariantD is the reconciled pre-burn D scaled by the fraction left"
        );
        (uint64 stampAnn, uint64 stampGamma) = _stamp();
        assertEq(stampAnn, ann, "the scaled checkpoint is stamped with the interpolated ann");
        assertEq(stampGamma, gamma | CHECKPOINT_UNSOLVED, "and the interpolated gamma, flagged as not a solve");
    }
}
