// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { MAX_MAX_RATE, WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolMorphoSupplyAdapterForcedExitDeferralTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant PENALTY = 0.01e18;

    address internal depositor = address(0xDE90);

    VaultV2 internal vault;
    UniPoolMorphoSupplyAdapter internal adapter;
    bytes internal pairData;

    function setUp() public override {
        super.setUp();
        vault = new VaultV2(address(this), address(token0));
        vault.setCurator(address(this));
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(new VaultV2Factory())), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        pairData = abi.encode(IUniPoolPair(address(pair)));

        _exec(abi.encodeCall(vault.setIsAllocator, (address(this), true)));
        _exec(abi.encodeCall(vault.addAdapter, (address(adapter))));
        _cap(abi.encode("this", address(adapter)));
        _cap(abi.encode("collateralToken", address(token1)));
        _cap(abi.encode("this/pair", address(adapter), IUniPoolPair(address(pair))));
        _exec(abi.encodeCall(vault.setForceDeallocatePenalty, (address(adapter), PENALTY)));
        vault.setMaxRate(MAX_MAX_RATE);

        token0.mint(depositor, 1_000_000e18);
        vm.prank(depositor);
        token0.approve(address(vault), type(uint256).max);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_forceDeallocate_aboveTheDeliverableRevertsWholeThenTheDeliverableExitsAgainstItsOwnPenalty() public {
        _growToken0Index(100_000e18, 365 days, 20_000);
        vm.prank(depositor);
        vault.deposit(400_000e18, depositor);
        vault.allocate(address(adapter), pairData, 400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9900), 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        _stabilize();
        vault.accrueInterest();

        uint256 real = adapter.realAssets();
        uint256 deliverable = adapter.deliverableAssets();
        assertGt(deliverable, 0, "setup: nothing deliverable");
        assertLt(deliverable, real, "setup: the exit was not deferred");

        vm.prank(depositor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        vault.forceDeallocate(address(adapter), pairData, real, depositor);

        vm.prank(depositor);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        vault.forceDeallocate(address(adapter), pairData, deliverable + 1, depositor);

        uint256 sharesBefore = vault.balanceOf(depositor);
        vm.prank(depositor);
        uint256 penaltyShares = vault.forceDeallocate(address(adapter), pairData, deliverable, depositor);
        assertGt(penaltyShares, 0, "the deliverable exit pays its penalty");
        assertEq(vault.balanceOf(depositor), sharesBefore - penaltyShares, "and no other penalty was taken");
        assertEq(token0.balanceOf(address(vault)), deliverable, "the vault holds the deliverable");
    }

    function _exec(bytes memory data) internal {
        vault.submit(data);
        (bool ok,) = address(vault).call(data);
        assertTrue(ok, "timelocked vault call failed");
    }

    function _cap(bytes memory idData) internal {
        _exec(abi.encodeCall(vault.increaseAbsoluteCap, (idData, type(uint128).max)));
        _exec(abi.encodeCall(vault.increaseRelativeCap, (idData, VAULT_WAD)));
    }
}
