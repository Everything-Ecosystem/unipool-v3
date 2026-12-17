// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { BandActivationHarness, deployBandActivationHarness } from "../harness/BandActivationHarness.t.sol";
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
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

contract UniPoolPairBandActivationLatticeTest is Test {
    uint128 internal constant RESERVE0_18DEC = 2_000_000e18;
    uint128 internal constant RESERVE1_18DEC_INEXACT = 1_370_000e18;
    uint128 internal constant RESERVE0_6DEC = 100_000e6;
    uint128 internal constant RESERVE1_18DEC_COARSE = 2e29;
    uint256 internal constant IDLE_PAST_DECAY = 12_000;
    uint256 internal constant INACTIVE_BASIS_GAS_CAP = 200_000;
    uint256 internal constant DISPLACED_TOKEN0_OUT_QUOTE = 1_886_880_452_085_969_743_905;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);

    UniPoolFactory internal factory;

    function setUp() public {
        BandActivationHarness impl = deployBandActivationHarness();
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
    }

    function _deployPair(uint8 dec0, uint8 dec1, uint128 reserve0, uint128 reserve1)
        internal
        returns (BandActivationHarness pair_, DecimalMockERC20 token0_, DecimalMockERC20 token1_)
    {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0_, token1_) = address(a) < address(b) ? (a, b) : (b, a);
        token0_.setDecimals(dec0);
        token1_.setDecimals(dec1);
        token0_.mint(owner, reserve0);
        token1_.mint(owner, reserve1);
        token0_.approve(address(factory), type(uint256).max);
        token1_.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0_), address(token1_), 10_000, reserve0, reserve1, lp);
        pair_ = BandActivationHarness(address(p));

        token0_.mint(trader, uint256(reserve0) * 10);
        token1_.mint(trader, uint256(reserve1) * 10);
        vm.startPrank(trader);
        token0_.approve(address(pair_), type(uint256).max);
        token1_.approve(address(pair_), type(uint256).max);
        vm.stopPrank();
    }

    function _swap(BandActivationHarness pair, uint128 amountIn, bool isToken0Out) internal {
        vm.prank(trader);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" })
        );
    }

    function _collapseBand(BandActivationHarness pair, uint128 displaceIn, bool displaceToken0Out) internal {
        _swap(pair, displaceIn, displaceToken0Out);
        vm.warp(vm.getBlockTimestamp() + IDLE_PAST_DECAY);
        vm.roll(vm.getBlockNumber() + 1);
        pair.updateState();
    }

    function _deployInexactPairCollapsed()
        internal
        returns (BandActivationHarness pair_, DecimalMockERC20 token0_, DecimalMockERC20 token1_)
    {
        (pair_, token0_, token1_) = _deployPair(18, 18, RESERVE0_18DEC, RESERVE1_18DEC_INEXACT);
        _collapseBand(pair_, RESERVE1_18DEC_INEXACT / 10, true);
    }

    function _assertBasisIsRaw(BandActivationHarness pair, bool isToken0Out) internal view {
        (uint256 raw0, uint256 raw1, uint256 basis0, uint256 basis1, uint256 gasUsed) =
            pair.extExecutionBasis(isToken0Out);
        assertEq(basis0, raw0);
        assertEq(basis1, raw1);
        assertLt(gasUsed, INACTIVE_BASIS_GAS_CAP);
    }

    function _assertBasisIsActive(BandActivationHarness pair, bool isToken0Out) internal view {
        (uint256 raw0, uint256 raw1, uint256 basis0, uint256 basis1,) = pair.extExecutionBasis(isToken0Out);
        assertTrue(basis0 != raw0 || basis1 != raw1);
    }

    function test_collapsedBand_inexactSpot_anchorsSitOnFloorLatticeOneWeiUnderCeil() public {
        (BandActivationHarness pair,,) = _deployInexactPairCollapsed();
        (uint256 spotFloor, uint256 spotCeil) = pair.extSpotLattice();
        (uint256 priceBuy, uint256 priceSell) = IUniPoolPair(address(pair)).getPriceBand();

        assertEq(spotCeil, spotFloor + 1);
        assertEq(priceBuy, spotFloor);
        assertEq(priceSell, spotFloor);
    }

    function test_executionBasis_collapsedBand_inexactSpot_token0OutIsRaw() public {
        (BandActivationHarness pair,,) = _deployInexactPairCollapsed();
        _assertBasisIsRaw(pair, true);
    }

    function test_executionBasis_collapsedBand_inexactSpot_token1OutIsRaw() public {
        (BandActivationHarness pair,,) = _deployInexactPairCollapsed();
        _assertBasisIsRaw(pair, false);
    }

    function test_getAmountOut_collapsedBand_inexactSpot_matchesRawBothLegs() public {
        (BandActivationHarness pair,,) = _deployInexactPairCollapsed();
        uint128 probeIn1 = RESERVE1_18DEC_INEXACT / 1000;
        uint128 probeIn0 = RESERVE0_18DEC / 1000;

        assertEq(pair.extGetAmountOut(true, probeIn1), pair.extGetAmountOutRaw(true, probeIn1));
        assertEq(pair.extGetAmountOut(false, probeIn0), pair.extGetAmountOutRaw(false, probeIn0));
    }

    function test_getAmountIn_collapsedBand_inexactSpot_matchesRawBothLegs() public {
        (BandActivationHarness pair,,) = _deployInexactPairCollapsed();
        uint128 wantOut0 = RESERVE0_18DEC / 2000;
        uint128 wantOut1 = RESERVE1_18DEC_INEXACT / 2000;

        assertEq(pair.extGetAmountIn(true, wantOut0), pair.extGetAmountInRaw(true, wantOut0));
        assertEq(pair.extGetAmountIn(false, wantOut1), pair.extGetAmountInRaw(false, wantOut1));
    }

    function test_swap_collapsedBand_inexactSpot_firstSwapOfBlockDeliversRawQuote() public {
        (BandActivationHarness pair, DecimalMockERC20 token0,) =
            _deployPair(18, 18, RESERVE0_18DEC, RESERVE1_18DEC_INEXACT);
        _swap(pair, RESERVE1_18DEC_INEXACT / 10, true);
        vm.warp(vm.getBlockTimestamp() + IDLE_PAST_DECAY);
        vm.roll(vm.getBlockNumber() + 1);
        uint128 probeIn1 = RESERVE1_18DEC_INEXACT / 1000;
        uint256 snapshot = vm.snapshotState();
        pair.updateState();
        uint256 rawQuote = pair.extGetAmountOutRaw(true, probeIn1);
        vm.revertToState(snapshot);

        uint256 before = token0.balanceOf(trader);
        _swap(pair, probeIn1, true);

        assertEq(token0.balanceOf(trader) - before, rawQuote);
    }

    function test_executionBasis_collapsedBand_exactSpot_bothLegsRaw() public {
        (BandActivationHarness pair,,) = _deployPair(18, 18, RESERVE0_18DEC, 1_000_000e18);
        _collapseBand(pair, 100_000e18, true);
        (uint256 spotFloor, uint256 spotCeil) = pair.extSpotLattice();

        assertEq(spotCeil, spotFloor);
        _assertBasisIsRaw(pair, true);
        _assertBasisIsRaw(pair, false);
    }

    function test_executionBasis_collapsedBand_mixedDecimals_bothLegsRaw() public {
        (BandActivationHarness pair,,) = _deployPair(18, 8, 1e27, 1.99e9);
        _collapseBand(pair, 1e8, true);
        (uint256 spotFloor, uint256 spotCeil) = pair.extSpotLattice();

        assertEq(spotCeil, spotFloor + 1);
        _assertBasisIsRaw(pair, true);
        _assertBasisIsRaw(pair, false);
    }

    function test_executionBasis_collapsedBand_coarseCell_bothLegsRaw() public {
        (BandActivationHarness pair,,) = _deployPair(6, 18, RESERVE0_6DEC, RESERVE1_18DEC_COARSE);
        _collapseBand(pair, RESERVE1_18DEC_COARSE / 10, true);
        (uint256 spotFloor, uint256 spotCeil) = pair.extSpotLattice();

        assertEq(spotCeil, spotFloor + 1);
        assertLt(spotCeil, 1e12);
        _assertBasisIsRaw(pair, true);
        _assertBasisIsRaw(pair, false);
    }

    function test_executionBasis_displacedBand_token0OutReversalChargedWeiIdentically() public {
        (BandActivationHarness pair, DecimalMockERC20 token0,) = _deployInexactPairCollapsed();
        _swap(pair, RESERVE0_18DEC / 20, false);
        uint128 probeIn1 = RESERVE1_18DEC_INEXACT / 1000;
        uint256 quoted = pair.extGetAmountOut(true, probeIn1);

        _assertBasisIsActive(pair, true);
        assertLt(quoted, pair.extGetAmountOutRaw(true, probeIn1));
        assertEq(quoted, DISPLACED_TOKEN0_OUT_QUOTE);

        uint256 before = token0.balanceOf(trader);
        _swap(pair, probeIn1, true);
        assertEq(token0.balanceOf(trader) - before, quoted);
    }

    function test_executionBasis_displacedBand_token1OutContinuationIsRaw() public {
        (BandActivationHarness pair,,) = _deployInexactPairCollapsed();
        _swap(pair, RESERVE0_18DEC / 20, false);
        uint128 probeIn0 = RESERVE0_18DEC / 1000;

        _assertBasisIsRaw(pair, false);
        assertEq(pair.extGetAmountOut(false, probeIn0), pair.extGetAmountOutRaw(false, probeIn0));
    }

    function test_executionBasis_sameBlockReversalFromRest_token1OutStillCharged() public {
        (BandActivationHarness pair,,) = _deployInexactPairCollapsed();
        _swap(pair, RESERVE1_18DEC_INEXACT / 10, true);
        uint128 probeIn0 = RESERVE0_18DEC / 1000;

        _assertBasisIsActive(pair, false);
        assertLt(pair.extGetAmountOut(false, probeIn0), pair.extGetAmountOutRaw(false, probeIn0));
    }

    /// forge-config: default.fuzz.runs = 128
    function testFuzz_executionBasis_collapsedBand_anyGenesisRatio_bothLegsRaw(uint128 reserve1, bool displaceToken0Out)
        public
    {
        reserve1 = uint128(bound(reserve1, 500_000e18, 4_000_000e18));
        (BandActivationHarness pair,,) = _deployPair(18, 18, RESERVE0_18DEC, reserve1);
        _collapseBand(pair, displaceToken0Out ? reserve1 / 10 : RESERVE0_18DEC / 10, displaceToken0Out);

        _assertBasisIsRaw(pair, true);
        _assertBasisIsRaw(pair, false);
    }

    /// forge-config: default.fuzz.runs = 128
    function testFuzz_executionBasis_collapsedBand_anyDecimals_bothLegsRaw(uint8 dec0, uint8 dec1, uint64 reserve1)
        public
    {
        dec0 = uint8(bound(dec0, 6, 18));
        dec1 = uint8(bound(dec1, 6, 18));
        uint128 reserve0 = uint128(10 ** (uint256(dec0) + 9));
        reserve1 = uint64(bound(reserve1, 2e6, 1e12));
        (BandActivationHarness pair,,) = _deployPair(dec0, dec1, reserve0, reserve1);
        _collapseBand(pair, reserve1 / 10, true);

        _assertBasisIsRaw(pair, true);
        _assertBasisIsRaw(pair, false);
    }
}
