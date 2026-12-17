// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test, Vm } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { MIN_X } from "../../src/libraries/CryptoSwapConstants.sol";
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
import { UniPoolPairDrainHarness, deployUniPoolPairDrainHarness } from "./UniPoolPairOutOfRatioTerminal.t.sol";

contract GenesisProbeToken is IERC20 {
    string public constant name = "Mock Probe";
    string public constant symbol = "MCKP";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    address public payer;
    bool public previewed;
    bytes public preview;
    bytes public reserves;

    function arm(address newPayer) external {
        payer = newPayer;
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
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        if (from == payer) {
            (, reserves) = to.staticcall(abi.encodeCall(IUniPoolPairViews.getReserves, ()));
            (previewed, preview) = to.staticcall(abi.encodeCall(IUniPoolPairViews.previewRepeg, ()));
        }
        return true;
    }
}

contract UniPoolPairRepegDoorsUnpriceableTest is Test {
    uint8 internal constant OUT_OF_RATIO = 1;
    uint8 internal constant OUT_OF_BOUNDS = 2;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal donor = address(0xD0D0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairDrainHarness internal pair;
    IUniPoolPair internal views;
    uint256 internal lpMinted;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairDrainHarness impl = deployUniPoolPairDrainHarness();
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
        (views, lpMinted) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairDrainHarness(address(views));

        token0.mint(donor, 1e18);
        token1.mint(donor, 1e18);
        vm.startPrank(donor);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function test_forceRepeg_onADrainedCurveReturnsFalseAndSyncsNothing() public {
        _drain();
        _assertForceRepegCommitsAndSyncsNothing();
    }

    function test_forceRepeg_onADustCurveReturnsFalseAndSyncsNothing() public {
        _burnToDust();
        _assertForceRepegCommitsAndSyncsNothing();
    }

    function test_repegDonate_onADrainedCurveRevertsRepegDonationInsufficient() public {
        _drain();

        vm.prank(donor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        pair.repegDonate(0, 1e18);

        vm.prank(donor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        pair.repegDonate(uint128(MIN_X), 0);

        assertEq(token0.balanceOf(donor), 1e18, "the refused donation kept token0");
        assertEq(token1.balanceOf(donor), 1e18, "the refused donation kept token1");
    }

    function test_repegDonate_onADustCurveRevertsRepegDonationInsufficient() public {
        _burnToDust();

        vm.prank(donor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        pair.repegDonate(1, 0);

        vm.prank(donor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector);
        pair.repegDonate(0, 1);

        assertEq(token0.balanceOf(donor), 1e18, "the refused donation kept token0");
        assertEq(token1.balanceOf(donor), 1e18, "the refused donation kept token1");
    }

    function test_previewRepeg_onADrainedCurveReportsUnavailable() public {
        _drain();
        _assertPreviewReportsUnavailable();
    }

    function test_previewRepeg_onADustCurveReportsUnavailable() public {
        _burnToDust();
        _assertPreviewReportsUnavailable();
    }

    function test_previewRepeg_beforeTheFirstMintReportsUnavailable() public {
        GenesisProbeToken probe = new GenesisProbeToken();
        probe.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        probe.approve(address(factory), type(uint256).max);
        probe.arm(address(factory));

        createOpenPair(factory, address(probe), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);

        assertEq(probe.reserves(), abi.encode(uint256(0), uint256(0)), "arrangement: the pair was already seeded");
        assertTrue(probe.previewed(), "the preview reverted on the unseeded pair");
        assertEq(
            probe.preview(),
            abi.encode(
                false, uint256(0), uint256(0), false, uint256(0), uint256(type(uint128).max), uint256(type(uint128).max)
            ),
            "the unseeded pair announced a step"
        );
    }

    function _drain() internal {
        pair.drainPricingReserve(true);
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        assertEq(reserve0, 0, "arrangement: token0 is not drained");
        assertGt(reserve1, MIN_X, "arrangement: token1 left the absolute scale");
        assertEq(views.getCurveStatus(), OUT_OF_RATIO, "arrangement: the drained curve is not out of ratio");
    }

    function _burnToDust() internal {
        vm.prank(lp);
        pair.burn(lpMinted, lp);
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        assertGt(reserve0, 0, "arrangement: the burn left no token0 dust");
        assertGt(reserve1, 0, "arrangement: the burn left no token1 dust");
        assertEq(views.getCurveStatus(), OUT_OF_BOUNDS, "arrangement: the dust curve is not out of bounds");
    }

    function _assertForceRepegCommitsAndSyncsNothing() internal {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        (,, uint256 priceScaleBefore, uint256 invariantBefore,,) = views.getCurveParams();
        (uint256 oracleBefore, uint256 lastPricesBefore, uint256 timestampBefore) = pair.repegOracle();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = views;

        vm.recordLogs();
        bool[] memory committed = factory.forceRepeg(pairs);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertFalse(committed[0], "the unpriceable curve committed a repeg");
        assertFalse(_emitted(logs, IUniPoolPairCore.ReserveSync.selector), "the skipped repeg synced the reserves");
        assertFalse(_emitted(logs, IUniPoolPairCore.OracleSync.selector), "the skipped repeg synced the oracle");
        assertFalse(_emitted(logs, IUniPoolPairCore.RepegForced.selector), "the skipped repeg announced a commit");
        (,, uint256 priceScaleAfter, uint256 invariantAfter,,) = views.getCurveParams();
        (uint256 oracleAfter, uint256 lastPricesAfter, uint256 timestampAfter) = pair.repegOracle();
        assertEq(priceScaleAfter, priceScaleBefore, "the price scale moved");
        assertEq(invariantAfter, invariantBefore, "the checkpointed invariant moved");
        assertEq(oracleAfter, oracleBefore, "the price oracle moved");
        assertEq(lastPricesAfter, lastPricesBefore, "the held spot moved");
        assertEq(timestampAfter, timestampBefore, "the oracle clock moved");
    }

    function _assertPreviewReportsUnavailable() internal view {
        (
            bool available,
            uint256 priceScaleCandidate,
            uint256 virtualPriceCandidate,
            bool profitGatePassed,
            uint256 valueLostIfForced,
            uint256 donationRequired0,
            uint256 donationRequired1
        ) = views.previewRepeg();
        assertFalse(available, "a step is announced");
        assertEq(priceScaleCandidate, 0, "a candidate scale is announced");
        assertEq(virtualPriceCandidate, 0, "a candidate virtual price is announced");
        assertFalse(profitGatePassed, "the profit gate is announced as passed");
        assertEq(valueLostIfForced, 0, "a forced loss is announced");
        assertEq(donationRequired0, type(uint128).max, "a token0 donation is announced as funding");
        assertEq(donationRequired1, type(uint128).max, "a token1 donation is announced as funding");
    }

    function _emitted(Vm.Log[] memory logs, bytes32 selector) internal view returns (bool found_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) return true;
        }
    }
}
