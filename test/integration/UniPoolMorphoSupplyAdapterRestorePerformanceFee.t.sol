// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { MAX_MAX_RATE, WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolMorphoSupplyAdapterRestorePerformanceFeeTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant FEE = 0.1e18;
    uint256 internal constant DEPOSITED = 100_000e18;
    uint256 internal constant STEP = 7 days;
    uint256 internal constant MAX_STEPS = 40;

    address internal depositor = address(0xDE90);
    address internal feeRecipient = address(0xFEE5);

    VaultV2 internal vault;
    UniPoolMorphoSupplyAdapter internal adapter;
    IUniPoolPair internal p;
    bytes internal pairData;

    function setUp() public override {
        super.setUp();
        vault = new VaultV2(address(this), address(token0));
        vault.setCurator(address(this));
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(new VaultV2Factory())), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        p = IUniPoolPair(address(pair));
        pairData = abi.encode(p);

        _exec(abi.encodeCall(vault.setIsAllocator, (address(this), true)));
        _exec(abi.encodeCall(vault.addAdapter, (address(adapter))));
        bytes[] memory idData = adapter.getIdData(p);
        for (uint256 i; i < idData.length; ++i) {
            _exec(abi.encodeCall(vault.increaseAbsoluteCap, (idData[i], type(uint128).max)));
            _exec(abi.encodeCall(vault.increaseRelativeCap, (idData[i], VAULT_WAD)));
        }
        vault.setMaxRate(MAX_MAX_RATE);
        _exec(abi.encodeCall(vault.setPerformanceFeeRecipient, (feeRecipient)));
        _exec(abi.encodeCall(vault.setPerformanceFee, (FEE)));

        token0.mint(depositor, DEPOSITED);
        vm.prank(depositor);
        token0.approve(address(vault), type(uint256).max);
    }

    function _exec(bytes memory data) internal {
        vault.submit(data);
        (bool ok,) = address(vault).call(data);
        assertTrue(ok, "timelocked vault call failed");
    }

    function _depositAndWriteOffHalf() internal returns (uint128 half_, uint256 marked_) {
        vm.prank(depositor);
        vault.deposit(DEPOSITED, depositor);
        vault.allocate(address(adapter), pairData, DEPOSITED);
        half_ = adapter.getSupplyShares(p) / 2;
        adapter.submit(abi.encodeCall(adapter.writeOff, (p, half_)));
        adapter.writeOff(p, half_);
        vault.accrueInterest();
        marked_ = vault.totalAssets();
        assertEq(marked_, adapter.realAssets(), "the write-off landed at once");
    }

    function _restore(uint128 shares) internal {
        adapter.submit(abi.encodeCall(adapter.restore, (p, shares)));
        adapter.restore(p, shares);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_writeOff_underAPerformanceFee_mintsTheFeeRecipientNothing() public {
        _depositAndWriteOffHalf();

        assertEq(vault.balanceOf(feeRecipient), 0, "a loss pays no performance fee");
        assertEq(vault.totalSupply(), vault.balanceOf(depositor), "the depositor holds every share");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_restore_underAPerformanceFee_mintsTheFeeRecipientItsShareOfTheBookedGain() public {
        (uint128 half, uint256 marked) = _depositAndWriteOffHalf();
        uint256 supply = vault.totalSupply();

        _restore(half);
        assertEq(vault.balanceOf(feeRecipient), 0, "a restore mints nothing by itself");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.accrueInterest();

        uint256 booked = marked * 1 days * MAX_MAX_RATE / VAULT_WAD;
        assertEq(vault.totalAssets(), marked + booked, "the restored value comes back at the max rate");
        uint256 feeAssets = booked * FEE / VAULT_WAD;
        uint256 feeShares = feeAssets * (supply + vault.virtualShares()) / (marked + booked - feeAssets + 1);
        assertGt(feeShares, 0, "the fee is not dust");
        assertEq(vault.balanceOf(feeRecipient), feeShares, "the recipient is minted the fee as new shares");
        assertEq(vault.totalSupply(), supply + feeShares, "the fee shares are the only new shares");
        assertLe(vault.previewRedeem(feeShares), feeAssets, "the fee shares are worth the fee at most");
        assertGe(vault.previewRedeem(feeShares) + 2, feeAssets, "the fee shares are worth the fee to the wei");
        assertApproxEqAbs(
            vault.previewRedeem(vault.balanceOf(depositor)),
            marked + booked - feeAssets,
            2,
            "the holders share the rest of the booked gain"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_restore_underAPerformanceFee_onceTheWholeValueIsBackTheHoldersHoldLessThanTheyDeposited() public {
        (uint128 half, uint256 marked) = _depositAndWriteOffHalf();
        _restore(half);
        uint256 real = adapter.realAssets();
        assertGe(real + 2, DEPOSITED, "the restore put the whole position back in the count");

        uint256 steps;
        while (vault.totalAssets() < real && steps < MAX_STEPS) {
            vm.warp(vm.getBlockTimestamp() + STEP);
            vault.accrueInterest();
            ++steps;
        }
        assertEq(vault.totalAssets(), real, "the whole restored value is booked");
        assertEq(adapter.realAssets(), real, "the position itself never moved");

        uint256 restored = real - marked;
        uint256 feeFloor = restored * FEE / VAULT_WAD;
        uint256 recipientValue = vault.previewRedeem(vault.balanceOf(feeRecipient));
        uint256 holdersValue = vault.previewRedeem(vault.balanceOf(depositor));
        assertGt(recipientValue, feeFloor, "the recipient holds at least the fee on the restored value");
        assertLt(recipientValue, 2 * feeFloor, "the recipient holds a bounded part of the restored value");
        assertLt(holdersValue + feeFloor, DEPOSITED, "the holders do not get the fee's share of the restore back");
        assertLe(holdersValue + recipientValue, real + 1, "the two claims do not exceed the vault's assets");
        assertGe(holdersValue + recipientValue + 3, real, "the two claims are the vault's assets");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_restore_underAZeroPerformanceFee_returnsTheWholeBookedGainToTheHolders() public {
        vault.submit(abi.encodeCall(vault.setPerformanceFee, (0)));
        vault.setPerformanceFee(0);
        (uint128 half, uint256 marked) = _depositAndWriteOffHalf();

        _restore(half);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.accrueInterest();

        uint256 booked = marked * 1 days * MAX_MAX_RATE / VAULT_WAD;
        assertEq(vault.totalAssets(), marked + booked, "the same value is booked");
        assertEq(vault.balanceOf(feeRecipient), 0, "no fee share is minted");
        assertApproxEqAbs(
            vault.previewRedeem(vault.balanceOf(depositor)), marked + booked, 2, "the holders take the whole gain"
        );
    }
}
