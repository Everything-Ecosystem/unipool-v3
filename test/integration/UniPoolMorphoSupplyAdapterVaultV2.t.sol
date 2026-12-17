// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { MAX_MAX_RATE, WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { ErrorsLib } from "../vendor/morpho-vault-v2/libraries/ErrorsLib.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolMorphoSupplyAdapterVaultV2Test is UniPoolPairSupplyExitDriver {
    address internal depositor = address(0xDE90);

    VaultV2 internal vault;
    UniPoolMorphoSupplyAdapterFactory internal adapterFactory;
    UniPoolMorphoSupplyAdapter internal adapter;
    IUniPoolPair internal p;
    bytes internal pairData;
    bytes internal pairIdData;

    function setUp() public override {
        super.setUp();
        vault = new VaultV2(address(this), address(token0));
        vault.setCurator(address(this));
        adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(new VaultV2Factory())), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        p = IUniPoolPair(address(pair));
        pairData = abi.encode(p);
        pairIdData = abi.encode("this/pair", address(adapter), p);

        _exec(abi.encodeCall(vault.setIsAllocator, (address(this), true)));
        _exec(abi.encodeCall(vault.addAdapter, (address(adapter))));
        _cap(abi.encode("this", address(adapter)));
        _cap(abi.encode("collateralToken", address(token1)));
        _cap(pairIdData);
        vault.setMaxRate(MAX_MAX_RATE);

        token0.mint(depositor, 1_000_000e18);
        vm.prank(depositor);
        token0.approve(address(vault), type(uint256).max);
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

    function _deposit(uint256 assets) internal returns (uint256 shares) {
        vm.prank(depositor);
        shares = vault.deposit(assets, depositor);
    }

    function _give(uint128 assets) internal {
        address donor = makeAddr("donor");
        token0.mint(donor, assets);
        vm.startPrank(donor);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, assets, address(adapter));
        vm.stopPrank();
    }

    function _value() internal view returns (uint256 value) {
        (,, value) = p.getSupplyPosition(address(adapter), true);
    }

    function _quantum() internal view returns (uint256) {
        return pair.ledger0().supplyIndex / RAY + 1;
    }

    function _pairWithTheAssetAsToken1() internal returns (IUniPoolPair other) {
        MockERC20 low;
        for (uint256 i; i < 64; ++i) {
            low = new MockERC20("Low", "LOW");
            if (address(low) < address(token0)) break;
        }
        assertLt(uint160(address(low)), uint160(address(token0)));
        low.mint(owner, 1_000_000e18);
        low.approve(address(factory), type(uint256).max);
        token0.mint(owner, 1_000_000e18);
        (other,) = createOpenPair(factory, address(low), address(token0), 10_000, 1_000_000e18, 1_000_000e18, lp);
        bytes[] memory idData = adapter.getIdData(other);
        for (uint256 i; i < idData.length; ++i) {
            _cap(idData[i]);
        }
    }

    function _assertTheAdapterHoldsNothing(IUniPoolPair other) internal view {
        assertEq(token0.balanceOf(address(adapter)), 0);
        assertEq(token0.allowance(address(adapter), address(p)), 0);
        assertEq(token0.allowance(address(adapter), address(other)), 0);
    }

    function test_setUp_capIdsMatchTheAdapterIds() public view {
        bytes32[] memory ids = adapter.getIds(p);
        assertEq(ids[0], keccak256(abi.encode("this", address(adapter))));
        assertEq(ids[1], keccak256(abi.encode("collateralToken", address(token1))));
        assertEq(ids[2], keccak256(pairIdData));
        for (uint256 i; i < ids.length; ++i) {
            assertEq(vault.absoluteCap(ids[i]), type(uint128).max);
            assertEq(vault.relativeCap(ids[i]), VAULT_WAD);
        }
    }

    /// forge-config: default.isolate = true
    function test_vaultAllocate_recordsThePositionValueAndRealizesTheEntryDust() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);

        uint256 value = _value();
        bytes32[] memory ids = adapter.getIds(p);
        for (uint256 i; i < ids.length; ++i) {
            assertEq(vault.allocation(ids[i]), value);
        }
        assertEq(adapter.realAssets(), value);
        assertLe(100_000e18 - value, _quantum());
        assertEq(token0.balanceOf(address(vault)), 0);
        assertEq(vault.totalAssets(), value);
    }

    /// forge-config: default.isolate = true
    function test_vaultAccruesTheSupplyIndexBoundedByTheMaxRate() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);
        vault.accrueInterest();
        uint256 before = vault.totalAssets();

        _growToken0Index(1000e18, 30 days, 1000);
        vault.accrueInterest();

        uint256 real = adapter.realAssets();
        assertGt(real, before);
        assertGt(vault.totalAssets(), before);
        assertLe(vault.totalAssets(), real);
    }

    /// forge-config: default.isolate = true
    function test_vaultDeallocate_returnsAssetsTheDepositorCanWithdraw() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);

        vault.deallocate(address(adapter), pairData, 40_000e18);
        assertEq(token0.balanceOf(address(vault)), 40_000e18);
        assertEq(vault.allocation(adapter.getPairId(p)), _value());

        uint256 walletBefore = token0.balanceOf(depositor);
        vm.prank(depositor);
        vault.withdraw(40_000e18, depositor, depositor);
        assertEq(token0.balanceOf(depositor) - walletBefore, 40_000e18);
    }

    function test_vaultAllocate_revertsWhenThePairCapIsExceeded() public {
        vault.decreaseAbsoluteCap(pairIdData, 10_000e18);
        _deposit(100_000e18);

        vm.expectRevert(ErrorsLib.AbsoluteCapExceeded.selector);
        vault.allocate(address(adapter), pairData, 20_000e18);
    }

    /// forge-config: default.isolate = true
    function test_forceDeallocate_letsADepositorExitInKindAgainstAPenalty() public {
        _exec(abi.encodeCall(vault.setForceDeallocatePenalty, (address(adapter), 0.01e18)));
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);
        uint256 sharesBefore = vault.balanceOf(depositor);

        vm.prank(depositor);
        uint256 penaltyShares = vault.forceDeallocate(address(adapter), pairData, 50_000e18, depositor);

        assertGt(penaltyShares, 0);
        assertEq(vault.balanceOf(depositor), sharesBefore - penaltyShares);
        assertEq(token0.balanceOf(address(vault)), 50_000e18);
        assertEq(vault.allocation(adapter.getPairId(p)), _value());
    }

    /// forge-config: default.isolate = true
    function test_vaultDeallocate_isDeferredWhileTheSupplyIsBorrowedOut() public {
        _growToken0Index(100_000e18, 365 days, 20_000);
        _deposit(400_000e18);
        vault.allocate(address(adapter), pairData, 400_000e18);
        uint256 borrowed = _ladderBorrowT0(borrower, 9900);
        assertGt(borrowed, 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        _stabilize();
        vault.accrueInterest();

        uint256 real = adapter.realAssets();
        uint256 deliverable = adapter.deliverableAssets();
        assertGt(deliverable, 0, "setup: nothing deliverable");
        assertLt(deliverable, real, "setup: the exit was not deferred");
        assertEq(vault.totalAssets(), real);

        try vault.deallocate(address(adapter), pairData, real) {
            fail("a full exit of a borrowed-out supply was admitted");
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                "the refusal is not an exit-gate revert"
            );
        }
        assertEq(vault.totalAssets(), real);

        vault.deallocate(address(adapter), pairData, deliverable);
        assertEq(token0.balanceOf(address(vault)), deliverable);
    }

    /// forge-config: default.isolate = true
    function test_givenPosition_neverRaisesTheVaultTotalAssets() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);
        vault.accrueInterest();
        uint256 before = vault.totalAssets();

        _give(50_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.accrueInterest();

        assertEq(adapter.realAssets(), before);
        assertEq(vault.totalAssets(), before);
    }

    function test_givenPosition_leavesThePairCapToTheAllocator() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 10_000e18);
        vault.decreaseAbsoluteCap(pairIdData, 11_000e18);

        _give(50_000e18);
        vault.allocate(address(adapter), pairData, 1000e18);

        assertEq(vault.allocation(adapter.getPairId(p)), 11_000e18);
        assertEq(adapter.realAssets(), 11_000e18);
    }

    /// forge-config: default.isolate = true
    function test_writeOff_keepsTheVaultLiveWhenAPairViewReverts() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);
        uint128 shares = adapter.getSupplyShares(p);
        vm.mockCallRevert(address(p), bytes(""), bytes(""));

        vm.prank(depositor);
        vm.expectRevert();
        vault.deposit(1000e18, depositor);

        adapter.submit(abi.encodeCall(adapter.writeOff, (p, shares)));
        adapter.writeOff(p, shares);
        _deposit(1000e18);
        vault.deallocate(address(adapter), pairData, 0);

        assertEq(vault.totalAssets(), 1000e18);
        assertEq(vault.allocation(adapter.getPairId(p)), 0);
        assertEq(vault.allocation(adapter.getAdapterId()), 0);
    }

    function test_writeOff_ofEveryShareRunsAfterAForceDeallocateDuringItsTimelock() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);
        adapter.submit(abi.encodeCall(adapter.increaseTimelock, (adapter.writeOff.selector, 1 days)));
        adapter.increaseTimelock(adapter.writeOff.selector, 1 days);
        uint128 shares = adapter.getSupplyShares(p);
        adapter.submit(abi.encodeCall(adapter.writeOff, (p, shares)));

        address anyone = makeAddr("anyone");
        vm.prank(anyone);
        vault.forceDeallocate(address(adapter), pairData, 1, anyone);
        assertEq(adapter.getSupplyShares(p), shares - 1, "the forced exit burned one counted share");
        vm.warp(vm.getBlockTimestamp() + 1 days);

        adapter.writeOff(p, shares);

        assertEq(adapter.getSupplyShares(p), 0, "every counted share is written off");
    }

    /// forge-config: default.isolate = true
    function test_restore_returnsTheValueNoFasterThanTheMaxRate() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);
        uint128 half = adapter.getSupplyShares(p) / 2;
        adapter.submit(abi.encodeCall(adapter.writeOff, (p, half)));
        adapter.writeOff(p, half);
        vault.accrueInterest();
        uint256 marked = vault.totalAssets();
        assertEq(marked, adapter.realAssets());
        assertLe(marked, 50_001e18);

        adapter.submit(abi.encodeCall(adapter.restore, (p, half)));
        adapter.restore(p, half);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vault.accrueInterest();

        assertEq(vault.totalAssets(), marked + marked * 1 days * MAX_MAX_RATE / VAULT_WAD);
        assertGt(adapter.realAssets(), vault.totalAssets());
    }

    /// forge-config: default.isolate = true
    function test_restore_cannotRaiseAVaultAFullWriteOffTookToZero() public {
        uint256 shares = _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);
        uint256 position = adapter.realAssets();
        uint128 own = adapter.getSupplyShares(p);
        adapter.submit(abi.encodeCall(adapter.writeOff, (p, own)));
        adapter.writeOff(p, own);
        vault.accrueInterest();
        assertEq(vault.totalAssets(), 0);

        adapter.submit(abi.encodeCall(adapter.restore, (p, own)));
        adapter.restore(p, own);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vault.accrueInterest();

        assertEq(adapter.realAssets(), position);
        assertEq(vault.totalAssets(), 0);
        assertEq(vault.previewRedeem(shares), 0);
    }

    function test_liquidityAdapter_refusesTheFirstUserDeposit() public {
        vault.setLiquidityAdapterAndData(address(adapter), pairData);

        vm.prank(depositor);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterLiquidityPathRefused.selector);
        vault.deposit(10_000e18, depositor);
    }

    /// forge-config: default.isolate = true
    function test_liquidityAdapter_refusesAUserWithdrawalThatNeedsTheAdapter() public {
        _deposit(100_000e18);
        vault.allocate(address(adapter), pairData, 100_000e18);
        vault.setLiquidityAdapterAndData(address(adapter), pairData);

        vm.prank(depositor);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterLiquidityPathRefused.selector);
        vault.withdraw(10_000e18, depositor, depositor);

        vault.setLiquidityAdapterAndData(address(0), "");
        vault.deallocate(address(adapter), pairData, 10_000e18);
        vm.prank(depositor);
        vault.withdraw(10_000e18, depositor, depositor);
        assertEq(token0.balanceOf(depositor), 900_000e18 + 10_000e18);
    }

    /// forge-config: default.isolate = true
    function test_realAssets_neverFallsThroughALiquidationPass() public {
        _growToken0Index(100_000e18, 365 days, 20_000);
        _deposit(400_000e18);
        vault.allocate(address(adapter), pairData, 400_000e18);
        _ladderBorrowT0(borrower, 9000);
        uint256 before = adapter.realAssets();

        _setToken0BaseRate(80_000);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        LiquidationResult memory res = pair.liquidate(400);
        assertGt(res.liquidatedTicks0, 0, "setup: the price move liquidated no token0 loan");
        _stabilize();

        assertGe(adapter.realAssets(), before);
        vault.accrueInterest();
        assertGe(vault.totalAssets(), before);
    }

    function testFuzz_vaultFlows_leaveNothingInTheAdapter(
        uint128 deposited,
        uint128 intoFirst,
        uint128 intoSecond,
        uint128 outOfFirst,
        uint128 forcedOutOfSecond
    ) public {
        IUniPoolPair other = _pairWithTheAssetAsToken1();
        deposited = uint128(bound(deposited, 2e18, 800_000e18));
        _deposit(deposited);
        intoFirst = uint128(bound(intoFirst, 1e18, deposited - 1e18));
        intoSecond = uint128(bound(intoSecond, 1e18, deposited - intoFirst));

        uint256 idle = token0.balanceOf(address(vault));
        vault.allocate(address(adapter), pairData, intoFirst);
        assertEq(idle - token0.balanceOf(address(vault)), intoFirst);
        _assertTheAdapterHoldsNothing(other);

        idle = token0.balanceOf(address(vault));
        vault.allocate(address(adapter), abi.encode(other), intoSecond);
        assertEq(idle - token0.balanceOf(address(vault)), intoSecond);
        _assertTheAdapterHoldsNothing(other);

        outOfFirst = uint128(bound(outOfFirst, 1, adapter.deliverableAssets(p)));
        idle = token0.balanceOf(address(vault));
        vault.deallocate(address(adapter), pairData, outOfFirst);
        assertEq(token0.balanceOf(address(vault)) - idle, outOfFirst);
        _assertTheAdapterHoldsNothing(other);

        forcedOutOfSecond = uint128(bound(forcedOutOfSecond, 1, adapter.deliverableAssets(other)));
        idle = token0.balanceOf(address(vault));
        vm.prank(depositor);
        vault.forceDeallocate(address(adapter), abi.encode(other), forcedOutOfSecond, depositor);
        assertEq(token0.balanceOf(address(vault)) - idle, forcedOutOfSecond);
        _assertTheAdapterHoldsNothing(other);

        uint256 held = token0.balanceOf(address(vault)) + adapter.realAssets();
        assertLe(held, deposited);
        assertGe(held + 4 * _quantum(), deposited);
    }
}
