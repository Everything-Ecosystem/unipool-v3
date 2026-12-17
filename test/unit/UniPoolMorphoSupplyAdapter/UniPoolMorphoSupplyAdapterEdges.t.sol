// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { UniPoolMorphoSupplyAdapter } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { MockERC20 } from "../../integration/UniPoolPairOrders.t.sol";
import { UniPoolPairSupplyExitDriver } from "../../integration/UniPoolPairSupplyExitDriver.t.sol";
import {
    deployUniPoolMorphoSupplyAdapter,
    deployUniPoolMorphoSupplyAdapterFactory
} from "../../utils/MorphoSupplyAdapter.sol";
import { MockMorphoVaultV2 } from "./MockMorphoVaultV2.sol";

contract TokensOnlyPair {
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;

    constructor(IERC20 token0, IERC20 token1) {
        TOKEN0 = token0;
        TOKEN1 = token1;
    }

    function getTokens() external view returns (IERC20 token0_, IERC20 token1_) {
        (token0_, token1_) = (TOKEN0, TOKEN1);
    }
}

contract UniPoolMorphoSupplyAdapterEdgesTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant ABOVE_UINT128 = uint256(type(uint128).max) + 1;

    address internal curator = address(0xC04A);

    MockMorphoVaultV2 internal vault;
    UniPoolMorphoSupplyAdapterFactory internal adapterFactory;
    UniPoolMorphoSupplyAdapter internal adapter;
    IUniPoolPair internal p;

    function setUp() public override {
        super.setUp();
        vault = new MockMorphoVaultV2(address(token0), curator);
        adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(makeAddr("vaultFactory")), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        p = IUniPoolPair(address(pair));
        token0.mint(address(vault), 1_000_000e18);
    }

    function _foreignPair() internal returns (IUniPoolPair foreign_) {
        MockERC20 other = new MockERC20("Other", "OTH");
        foreign_ = IUniPoolPair(address(new TokensOnlyPair(IERC20(address(other)), IERC20(address(token1)))));
    }

    function _unlistedPair() internal returns (IUniPoolPair unlisted_) {
        unlisted_ = IUniPoolPair(address(new TokensOnlyPair(IERC20(address(token0)), IERC20(address(token1)))));
    }

    function test_constructor_revertsOnAZeroUniPoolFactory() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterZeroAddress.selector);
        deployUniPoolMorphoSupplyAdapter(IMorphoVaultV2(address(vault)), IUniPoolFactory(address(0)));
    }

    function test_constructor_revertsOnAZeroParentVault() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterZeroAddress.selector);
        deployUniPoolMorphoSupplyAdapter(IMorphoVaultV2(address(0)), factory);
    }

    function test_constructor_deployedDirectlyRecordsItsDeployerAsTheFactory() public {
        UniPoolMorphoSupplyAdapter direct = deployUniPoolMorphoSupplyAdapter(IMorphoVaultV2(address(vault)), factory);

        assertEq(direct.getFactory(), address(this), "the deployer is the adapter's factory");
        assertEq(address(direct.getParentVault()), address(vault), "the vault it serves");
        assertEq(address(direct.getUniPoolFactory()), address(factory), "the factory it admits pairs from");
        assertFalse(adapterFactory.isAdapter(address(direct)), "a direct deployment is in no registry");
    }

    function test_allocate_ofAssetsAboveUint128RevertsWithTheCastOverflow() public {
        token0.mint(address(vault), ABOVE_UINT128);

        vm.expectRevert(SafeCastLib.Overflow.selector);
        vault.allocate(adapter, abi.encode(p), ABOVE_UINT128);

        assertEq(token0.balanceOf(address(vault)), 1_000_000e18 + ABOVE_UINT128, "the vault keeps its assets");
    }

    function test_allocate_ofTheLargestUint128ReachesThePairWhichRefusesItByItsOwnRule() public {
        token0.mint(address(vault), type(uint128).max);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        vault.allocate(adapter, abi.encode(p), type(uint128).max);
    }

    function test_deallocate_ofAssetsAboveUint128RevertsWithTheCastOverflow() public {
        vault.allocate(adapter, abi.encode(p), 10_000e18);
        uint128 shares = adapter.getSupplyShares(p);

        vm.expectRevert(SafeCastLib.Overflow.selector);
        vault.deallocate(adapter, abi.encode(p), ABOVE_UINT128);

        assertEq(adapter.getSupplyShares(p), shares, "no share was burned");
    }

    function test_deallocate_namingAPairThatDoesNotHoldTheAssetRevertsAssetMismatch() public {
        IUniPoolPair foreign = _foreignPair();

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAssetMismatch.selector);
        vault.deallocate(adapter, abi.encode(foreign), 1e18);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAssetMismatch.selector);
        vault.deallocate(adapter, abi.encode(foreign), 0);

        assertFalse(adapter.getPairInfo(foreign).known, "a refused pair is not recorded");
    }

    function test_deallocate_namingAPairTheFactoryNeverCreatedRevertsUnknownPair() public {
        IUniPoolPair unlisted = _unlistedPair();

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterUnknownPair.selector);
        vault.deallocate(adapter, abi.encode(unlisted), 1e18);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterUnknownPair.selector);
        vault.deallocate(adapter, abi.encode(unlisted), 0);

        assertFalse(adapter.getPairInfo(unlisted).known, "a refused pair is not recorded");
    }

    function test_deallocate_ofZeroAssetsFromAnAdmissiblePairNeverLentToRecordsItAndListsNothing() public {
        (bytes32[] memory ids, int256 change) = vault.deallocate(adapter, abi.encode(p), 0);

        assertEq(change, 0, "nothing to report");
        assertEq(ids.length, 3, "the pair's three cap ids");
        assertTrue(adapter.getPairInfo(p).known, "admission is recorded on first sight");
        assertEq(adapter.getPairs().length, 0, "a pair with no position is not listed");
    }
}
