// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { UniPoolMorphoSupplyAdapter } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../../src/interfaces/IMorphoVaultV2Factory.sol";
import { AdapterPairInfo, IUniPoolMorphoSupplyAdapter } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { MockERC20 } from "../../integration/UniPoolPairOrders.t.sol";
import { UniPoolPairSupplyExitDriver } from "../../integration/UniPoolPairSupplyExitDriver.t.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../../utils/MorphoSupplyAdapter.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { MockMorphoVaultV2 } from "./MockMorphoVaultV2.sol";

contract FakePair {
    IERC20 internal immutable T0;
    IERC20 internal immutable T1;

    constructor(IERC20 t0, IERC20 t1) {
        T0 = t0;
        T1 = t1;
    }

    function getTokens() external view returns (IERC20, IERC20) {
        return (T0, T1);
    }
}

contract UniPoolMorphoSupplyAdapterTest is UniPoolPairSupplyExitDriver {
    address internal curator = address(0xC04A);
    address internal sentinel = address(0x5E47);
    address internal depositor = address(0xDE90);

    MockMorphoVaultV2 internal vault;
    UniPoolMorphoSupplyAdapterFactory internal adapterFactory;
    UniPoolMorphoSupplyAdapter internal adapter;
    IUniPoolPair internal p;

    function setUp() public override {
        super.setUp();
        vault = new MockMorphoVaultV2(address(token0), curator);
        vault.setIsSentinel(sentinel, true);
        adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(makeAddr("vaultFactory")), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        p = IUniPoolPair(address(pair));
        token0.mint(address(vault), 1_000_000e18);
    }

    function _allocate(uint256 assets) internal returns (bytes32[] memory ids, int256 change) {
        return vault.allocate(adapter, abi.encode(p), assets);
    }

    function _deallocate(uint256 assets) internal returns (bytes32[] memory ids, int256 change) {
        return vault.deallocate(adapter, abi.encode(p), assets);
    }

    function _value() internal view returns (uint256 value) {
        (,, value) = p.getSupplyPosition(address(adapter), true);
    }

    function _quantum() internal view returns (uint256) {
        return pair.ledger0().supplyIndex / RAY + 1;
    }

    function _submitAndExecute(bytes memory data) internal {
        vm.prank(curator);
        adapter.submit(data);
        (bool ok,) = address(adapter).call(data);
        assertTrue(ok, "timelocked call failed");
    }

    function _lowerToken() internal returns (MockERC20 low) {
        for (uint256 i; i < 64; ++i) {
            MockERC20 t = new MockERC20("Low", "LOW");
            if (address(t) < address(token0)) return t;
        }
        revert("no lower token");
    }

    function _only(IUniPoolPair pair) internal pure returns (IUniPoolPair[] memory pairs) {
        pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
    }

    function _give(uint128 assets) internal returns (uint128 shares) {
        address donor = makeAddr("donor");
        token0.mint(donor, assets);
        vm.startPrank(donor);
        token0.approve(address(pair), type(uint256).max);
        (shares,) = pair.lendAssets(true, assets, address(adapter));
        vm.stopPrank();
    }

    function _newToken0Pair() internal returns (IUniPoolPair other) {
        MockERC20 t = new MockERC20("T", "T");
        t.mint(owner, 1_000_000e18);
        t.approve(address(factory), type(uint256).max);
        token0.mint(owner, 1_000_000e18);
        (address a, address b) =
            address(t) < address(token0) ? (address(t), address(token0)) : (address(token0), address(t));
        (other,) = createOpenPair(factory, a, b, 10_000, 1_000_000e18, 1_000_000e18, lp);
    }

    function test_constructor_wiresImmutablesAndApprovesTheParentVault() public view {
        assertEq(address(adapter.getParentVault()), address(vault));
        assertEq(address(adapter.getAsset()), address(token0));
        assertEq(address(adapter.getUniPoolFactory()), address(factory));
        assertEq(adapter.getFactory(), address(adapterFactory));
        assertEq(adapter.getAdapterId(), keccak256(abi.encode("this", address(adapter))));
        assertEq(token0.allowance(address(adapter), address(vault)), type(uint256).max);
        assertEq(adapter.getPairs().length, 0);
        assertEq(adapter.getMaxPairs(), 250);
        assertEq(adapter.realAssets(), 0);
        assertEq(adapter.deliverableAssets(), 0);
    }

    function test_allocate_revertsWhenCallerIsNotTheParentVault() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterUnauthorized.selector);
        adapter.allocate(abi.encode(p), 1e18, bytes4(0), address(this));
    }

    function test_deallocate_revertsWhenCallerIsNotTheParentVault() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterUnauthorized.selector);
        adapter.deallocate(abi.encode(p), 1e18, bytes4(0), address(this));
    }

    function _liquidityPathSelectors() internal pure returns (bytes4[4] memory sels) {
        sels[0] = IERC4626.deposit.selector;
        sels[1] = IERC4626.mint.selector;
        sels[2] = IERC4626.withdraw.selector;
        sels[3] = IERC4626.redeem.selector;
    }

    function test_allocate_refusesTheLiquidityAdapterPath() public {
        bytes4[4] memory sels = _liquidityPathSelectors();
        for (uint256 i; i < sels.length; ++i) {
            vm.prank(address(vault));
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterLiquidityPathRefused.selector);
            adapter.allocate(abi.encode(p), 0, sels[i], depositor);
        }
    }

    function test_deallocate_refusesTheLiquidityAdapterPath() public {
        _allocate(1000e18);
        bytes4[4] memory sels = _liquidityPathSelectors();
        for (uint256 i; i < sels.length; ++i) {
            vm.prank(address(vault));
            vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterLiquidityPathRefused.selector);
            adapter.deallocate(abi.encode(p), 0, sels[i], depositor);
        }
    }

    function test_deallocate_servesTheForceDeallocatePath() public {
        _allocate(1000e18);
        bytes4 forceSel = bytes4(keccak256("forceDeallocate(address,bytes,uint256,address)"));
        vm.prank(address(vault));
        (bytes32[] memory ids, int256 change) = adapter.deallocate(abi.encode(p), 0, forceSel, depositor);
        assertEq(ids.length, 3);
        assertEq(change, 0);
    }

    function test_allocate_revertsWhenThePairDoesNotHoldTheAsset() public {
        MockERC20 a = new MockERC20("C", "C");
        MockERC20 b = new MockERC20("D", "D");
        (MockERC20 c, MockERC20 d) = address(a) < address(b) ? (a, b) : (b, a);
        c.mint(owner, 1_000_000e18);
        d.mint(owner, 1_000_000e18);
        c.approve(address(factory), type(uint256).max);
        d.approve(address(factory), type(uint256).max);
        (IUniPoolPair other,) = createOpenPair(factory, address(c), address(d), 10_000, 1_000_000e18, 1_000_000e18, lp);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAssetMismatch.selector);
        vault.allocate(adapter, abi.encode(other), 1e18);
    }

    function test_allocate_revertsWhenThePairIsNotFromTheFactory() public {
        FakePair fake = new FakePair(IERC20(address(token0)), IERC20(address(token1)));

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterUnknownPair.selector);
        vault.allocate(adapter, abi.encode(fake), 1e18);
    }

    function test_allocate_lendsAndReportsThePositionValue() public {
        uint256 assets = 10_000e18;
        (bytes32[] memory ids, int256 change) = _allocate(assets);

        uint256 value = _value();
        assertGt(value, 0);
        assertEq(uint256(change), value);
        assertLe(assets - value, _quantum());
        assertEq(ids.length, 3);
        assertEq(ids[0], adapter.getAdapterId());
        assertEq(ids[1], keccak256(abi.encode("collateralToken", address(token1))));
        assertEq(ids[2], adapter.getPairId(p));
        assertEq(ids[2], keccak256(abi.encode("this/pair", address(adapter), address(p))));
        assertEq(vault.allocation(ids[0]), value);
        assertEq(vault.allocation(ids[1]), value);
        assertEq(vault.allocation(ids[2]), value);
        assertEq(adapter.getAllocation(p), value);
        assertEq(adapter.realAssets(), value);
        assertEq(adapter.deliverableAssets(), value);
        assertEq(adapter.deliverableAssets(p), value);
        assertEq(adapter.getPairs().length, 1);
        assertEq(address(adapter.getPairs()[0]), address(p));
        assertEq(token0.balanceOf(address(adapter)), 0);
        assertEq(token0.allowance(address(adapter), address(p)), 0);

        AdapterPairInfo memory info = adapter.getPairInfo(p);
        assertTrue(info.known);
        assertTrue(info.isToken0);
        assertEq(address(info.counterToken), address(token1));
    }

    function test_allocate_withZeroAssetsReportsAccruedInterest() public {
        _allocate(10_000e18);
        uint256 before = adapter.getAllocation(p);
        _growToken0Index(1000e18, 30 days, 1000);

        uint256 value = _value();
        assertGt(value, before);
        (, int256 change) = _allocate(0);

        assertGt(change, 0);
        assertEq(uint256(change), value - before);
        assertEq(adapter.getAllocation(p), adapter.realAssets());
        assertEq(adapter.getPairs().length, 1);
    }

    function test_allocate_keepsOnePairEntryAcrossRepeatedAllocations() public {
        _allocate(1000e18);
        _allocate(2000e18);
        _allocate(0);
        assertEq(adapter.getPairs().length, 1);
        assertEq(adapter.getAllocation(p), _value());
    }

    function test_allocate_revertsWhenTheLendBudgetIsExhausted() public {
        token0.mint(address(vault), 20_000_000e18);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        _allocate(10_000_001e18);
    }

    function test_deallocate_paysExactlyTheRequestedAssetsToTheVault() public {
        _allocate(10_000e18);
        uint256 vaultBefore = token0.balanceOf(address(vault));
        uint256 allocationBefore = adapter.getAllocation(p);

        (, int256 change) = _deallocate(4000e18);

        assertEq(token0.balanceOf(address(vault)) - vaultBefore, 4000e18);
        assertEq(token0.balanceOf(address(adapter)), 0);
        assertLt(change, 0);
        assertEq(uint256(-change), allocationBefore - _value());
        assertEq(adapter.getAllocation(p), _value());
        assertEq(adapter.getPairs().length, 1);
    }

    function test_deallocate_dropsAnEmptiedPairFromTheList() public {
        assertEq(pair.ledger0().supplyIndex, RAY);
        _allocate(10_000e18);
        assertEq(_value(), 10_000e18);

        _deallocate(10_000e18);

        assertEq(_value(), 0);
        assertEq(adapter.getPairs().length, 0);
        assertEq(adapter.realAssets(), 0);
        assertEq(adapter.getAllocation(p), 0);
        assertTrue(adapter.getPairInfo(p).known);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_deallocate_isDeferredWhileTheSupplyIsBorrowedOut() public {
        _growToken0Index(100_000e18, 365 days, 20_000);
        token0.mint(address(vault), 400_000e18);
        _allocate(400_000e18);
        uint256 borrowed = _ladderBorrowT0(borrower, 9900);
        assertGt(borrowed, 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        _stabilize();

        uint256 real = adapter.realAssets();
        uint256 deliverable = adapter.deliverableAssets();
        assertGt(deliverable, 0, "setup: nothing deliverable");
        assertLt(deliverable, real, "setup: the exit was not deferred");
        assertEq(adapter.deliverableAssets(p), deliverable);

        try vault.deallocate(adapter, abi.encode(p), real) {
            fail("a full exit of a borrowed-out supply was admitted");
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                "the refusal is not an exit-gate revert"
            );
        }
        assertEq(adapter.realAssets(), real);

        uint256 vaultBefore = token0.balanceOf(address(vault));
        _deallocate(deliverable);
        assertEq(token0.balanceOf(address(vault)) - vaultBefore, deliverable);
    }

    function test_deliverableAssets_readsZeroWhileThePairPausesAssetWithdrawals() public {
        _allocate(10_000e18);
        uint256 deliverable = adapter.deliverableAssets(p);
        assertGt(deliverable, 0);

        factory.pause(Constants.PAUSE_UNLEND_ASSETS, _only(p));
        assertEq(adapter.deliverableAssets(), 0);
        assertEq(adapter.deliverableAssets(p), 0);
        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_UNLEND_ASSETS)
        );
        _deallocate(deliverable);

        factory.unpause(Constants.PAUSE_UNLEND_ASSETS, _only(p));
        assertEq(adapter.deliverableAssets(), deliverable);
        assertEq(adapter.deliverableAssets(p), deliverable);
        uint256 vaultBefore = token0.balanceOf(address(vault));
        _deallocate(deliverable);
        assertEq(token0.balanceOf(address(vault)) - vaultBefore, deliverable);
    }

    function test_deliverableAssets_keepsQuotingWhileOnlyShareWithdrawalsArePaused() public {
        _allocate(10_000e18);
        uint256 deliverable = adapter.deliverableAssets(p);

        factory.pause(Constants.PAUSE_UNLEND_SHARES, _only(p));
        assertEq(adapter.deliverableAssets(p), deliverable);
        uint256 vaultBefore = token0.balanceOf(address(vault));
        _deallocate(deliverable);
        assertEq(token0.balanceOf(address(vault)) - vaultBefore, deliverable);
    }

    function test_deliverableAssets_sumsOnlyThePairsWhoseAssetWithdrawalsAreOpen() public {
        MockERC20 low = _lowerToken();
        low.mint(owner, 1_000_000e18);
        low.approve(address(factory), type(uint256).max);
        token0.mint(owner, 1_000_000e18);
        (IUniPoolPair pair2,) =
            createOpenPair(factory, address(low), address(token0), 10_000, 1_000_000e18, 1_000_000e18, lp);
        _allocate(10_000e18);
        vault.allocate(adapter, abi.encode(pair2), 5000e18);
        uint256 deliverable2 = adapter.deliverableAssets(pair2);
        assertGt(deliverable2, 0);

        factory.pause(Constants.PAUSE_UNLEND_ASSETS, _only(p));
        assertEq(adapter.deliverableAssets(p), 0);
        assertEq(adapter.deliverableAssets(), deliverable2);
        uint256 vaultBefore = token0.balanceOf(address(vault));
        vault.deallocate(adapter, abi.encode(pair2), deliverable2);
        assertEq(token0.balanceOf(address(vault)) - vaultBefore, deliverable2);
    }

    function test_realAssets_sumsPositionsAcrossPairsOnBothSides() public {
        MockERC20 low = _lowerToken();
        low.mint(owner, 1_000_000e18);
        low.approve(address(factory), type(uint256).max);
        token0.mint(owner, 1_000_000e18);
        (IUniPoolPair pair2,) =
            createOpenPair(factory, address(low), address(token0), 10_000, 1_000_000e18, 1_000_000e18, lp);

        _allocate(10_000e18);
        (bytes32[] memory ids2, int256 change2) = vault.allocate(adapter, abi.encode(pair2), 5000e18);

        (,, uint256 value2) = pair2.getSupplyPosition(address(adapter), false);
        assertGt(value2, 0);
        assertEq(uint256(change2), value2);
        assertEq(ids2[0], adapter.getAdapterId());
        assertEq(ids2[1], keccak256(abi.encode("collateralToken", address(low))));
        assertEq(ids2[2], adapter.getPairId(pair2));
        assertEq(vault.allocation(ids2[0]), _value() + value2);
        assertEq(adapter.realAssets(), _value() + value2);
        assertEq(adapter.deliverableAssets(), _value() + value2);
        assertEq(adapter.getPairs().length, 2);

        AdapterPairInfo memory info = adapter.getPairInfo(pair2);
        assertTrue(info.known);
        assertFalse(info.isToken0);
        assertEq(address(info.counterToken), address(low));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getSupplyShares_tracksTheSharesTheAdapterMintsAndBurns() public {
        _allocate(10_000e18);
        assertGt(adapter.getSupplyShares(p), 0);
        assertEq(adapter.getSupplyShares(p), p.getSupplyPositionSharesOf(address(adapter), true));

        _growToken0Index(1000e18, 30 days, 1000);
        _deallocate(4000e18);
        assertEq(adapter.getSupplyShares(p), p.getSupplyPositionSharesOf(address(adapter), true));
        assertEq(adapter.realAssets(), _value());
    }

    function test_realAssets_ignoresAPositionLentToTheAdapter() public {
        _allocate(10_000e18);
        uint256 own = adapter.realAssets();
        uint128 sharesBefore = adapter.getSupplyShares(p);

        _give(5000e18);

        assertEq(_value(), own + 5000e18);
        assertEq(adapter.realAssets(), own);
        assertEq(adapter.getSupplyShares(p), sharesBefore);
        (, int256 change) = _allocate(0);
        assertEq(change, 0);
        assertEq(adapter.getAllocation(p), own);
    }

    function test_realAssets_ignoresSupplyTokensTransferredToTheAdapter() public {
        _allocate(10_000e18);
        uint256 own = adapter.realAssets();
        address holder = makeAddr("holder");
        _lend0(holder, 5000e18);
        (address supplyToken0,) = p.getSupplyTokens();
        uint256 shares = IERC20(supplyToken0).balanceOf(holder);

        vm.prank(holder);
        IERC20(supplyToken0).transfer(address(adapter), shares);

        assertEq(_value(), own + 5000e18);
        assertEq(adapter.realAssets(), own);
        (, int256 change) = _allocate(0);
        assertEq(change, 0);
    }

    function test_allocate_doesNotListAPairHoldingOnlyAGivenPosition() public {
        _give(5000e18);

        (, int256 change) = _allocate(0);

        assertEq(change, 0);
        assertEq(adapter.getPairs().length, 0);
        assertEq(adapter.realAssets(), 0);
        assertEq(adapter.deliverableAssets(p), 0);
    }

    function test_deallocate_revertsPastTheSharesTheAdapterMinted() public {
        assertEq(pair.ledger0().supplyIndex, RAY);
        _allocate(10_000e18);
        uint128 given = _give(5000e18);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterSharesExceeded.selector);
        _deallocate(10_000e18 + 1);

        _deallocate(10_000e18);
        assertEq(adapter.getSupplyShares(p), 0);
        assertEq(adapter.getPairs().length, 0);
        assertEq(adapter.realAssets(), 0);
        assertEq(p.getSupplyPositionSharesOf(address(adapter), true), given);
    }

    function test_deliverableAssets_capsAtTheValueOfTheAdapterOwnShares() public {
        _allocate(10_000e18);
        uint256 own = adapter.realAssets();
        _give(5000e18);

        assertGt(p.getMaxUnlendAssets(address(adapter), true), own);
        assertEq(adapter.deliverableAssets(p), own);
        assertEq(adapter.deliverableAssets(), own);

        uint256 vaultBefore = token0.balanceOf(address(vault));
        _deallocate(own);
        assertEq(token0.balanceOf(address(vault)) - vaultBefore, own);
        assertEq(adapter.getSupplyShares(p), 0);
    }

    function test_allocate_revertsOnceThePairLimitIsReached() public {
        _allocate(1000e18);
        bytes32 lengthSlot = bytes32(uint256(3));
        assertEq(uint256(vm.load(address(adapter), lengthSlot)), 1);
        assertEq(uint256(vm.load(address(adapter), keccak256(abi.encode(lengthSlot)))), uint256(uint160(address(p))));
        vm.store(address(adapter), lengthSlot, bytes32(adapter.getMaxPairs()));
        assertEq(adapter.getPairs().length, adapter.getMaxPairs());
        assertEq(adapter.realAssets(), _value());
        IUniPoolPair extra = _newToken0Pair();

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterPairLimitReached.selector);
        vault.allocate(adapter, abi.encode(extra), 1000e18);

        _deallocate(adapter.deliverableAssets(p));
        assertEq(adapter.getPairs().length, adapter.getMaxPairs() - 1);
        vault.allocate(adapter, abi.encode(extra), 1000e18);
        assertEq(adapter.getPairs().length, adapter.getMaxPairs());
    }

    function _writeOff(uint128 shares) internal {
        _submitAndExecute(abi.encodeCall(adapter.writeOff, (p, shares)));
    }

    function _restore(uint128 shares) internal {
        _submitAndExecute(abi.encodeCall(adapter.restore, (p, shares)));
    }

    function test_writeOff_movesSharesOutOfRealAssets() public {
        assertEq(pair.ledger0().supplyIndex, RAY);
        _allocate(10_000e18);
        uint128 position = p.getSupplyPositionSharesOf(address(adapter), true);

        _writeOff(4000e18);

        assertEq(adapter.getSupplyShares(p), 6000e18);
        assertEq(adapter.getWrittenOffShares(p), 4000e18);
        assertEq(adapter.realAssets(), 6000e18);
        assertEq(adapter.deliverableAssets(p), 6000e18);
        assertEq(p.getSupplyPositionSharesOf(address(adapter), true), position);
        assertEq(adapter.getPairs().length, 1);
    }

    function test_writeOff_ofEveryShareStopsCallingThePair() public {
        assertEq(pair.ledger0().supplyIndex, RAY);
        _allocate(10_000e18);
        uint128 shares = adapter.getSupplyShares(p);
        vm.mockCallRevert(address(p), bytes(""), bytes(""));
        vm.expectRevert();
        adapter.realAssets();

        _writeOff(shares);

        assertEq(adapter.realAssets(), 0);
        assertEq(adapter.deliverableAssets(), 0);
        (, int256 change) = _deallocate(0);
        assertEq(change, -int256(10_000e18));
        assertEq(adapter.getAllocation(p), 0);
        assertEq(adapter.getPairs().length, 0);
    }

    function test_writeOff_pastTheCountWritesOffEveryCountedShareAndNoGivenOne() public {
        _allocate(10_000e18);
        uint128 shares = adapter.getSupplyShares(p);
        uint128 given = _give(5000e18);

        _writeOff(type(uint128).max);

        assertEq(adapter.getSupplyShares(p), 0);
        assertEq(adapter.getWrittenOffShares(p), shares);
        assertEq(adapter.realAssets(), 0);
        assertEq(p.getSupplyPositionSharesOf(address(adapter), true), shares + given);
    }

    function test_writeOff_waitsForItsTimelock() public {
        _allocate(10_000e18);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.writeOff(p, 1000e18);

        _submitAndExecute(abi.encodeCall(adapter.increaseTimelock, (adapter.writeOff.selector, 1 days)));
        vm.prank(curator);
        adapter.submit(abi.encodeCall(adapter.writeOff, (p, 1000e18)));
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotExpired.selector);
        adapter.writeOff(p, 1000e18);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        adapter.writeOff(p, 1000e18);
        assertEq(adapter.getWrittenOffShares(p), 1000e18);
    }

    function test_writeOff_aSentinelCanStopAPendingWriteOff() public {
        _allocate(10_000e18);
        bytes memory data = abi.encodeCall(adapter.writeOff, (p, 1000e18));
        vm.prank(curator);
        adapter.submit(data);

        vm.prank(sentinel);
        adapter.revoke(data);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.writeOff(p, 1000e18);
        assertEq(adapter.getWrittenOffShares(p), 0);
    }

    function test_deallocate_cannotWithdrawWrittenOffShares() public {
        assertEq(pair.ledger0().supplyIndex, RAY);
        _allocate(10_000e18);
        _writeOff(4000e18);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterSharesExceeded.selector);
        _deallocate(6000e18 + 1);

        _deallocate(6000e18);
        assertEq(adapter.getSupplyShares(p), 0);
        assertEq(adapter.getWrittenOffShares(p), 4000e18);
        assertEq(p.getSupplyPositionSharesOf(address(adapter), true), 4000e18);
        assertEq(adapter.getPairs().length, 0);
    }

    function test_restore_movesWrittenOffSharesBackIntoRealAssets() public {
        _allocate(10_000e18);
        uint256 value = adapter.realAssets();
        _writeOff(4000e18);

        _restore(4000e18);

        assertEq(adapter.getWrittenOffShares(p), 0);
        assertEq(adapter.realAssets(), value);
        assertEq(adapter.deliverableAssets(p), value);
    }

    function test_restore_revertsPastTheWrittenOffShares() public {
        _allocate(10_000e18);
        _writeOff(4000e18);
        vm.prank(curator);
        adapter.submit(abi.encodeCall(adapter.restore, (p, 4000e18 + 1)));

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterSharesExceeded.selector);
        adapter.restore(p, 4000e18 + 1);
    }

    function test_restore_ofADroppedPairCountsFromTheNextAllocate() public {
        _allocate(10_000e18);
        uint128 shares = adapter.getSupplyShares(p);
        _writeOff(shares);
        _deallocate(0);
        assertEq(adapter.getPairs().length, 0);

        _restore(shares);
        assertEq(adapter.realAssets(), 0);

        (, int256 change) = _allocate(0);
        assertEq(change, int256(_value()));
        assertEq(adapter.getPairs().length, 1);
        assertEq(adapter.realAssets(), _value());
    }

    function test_getIds_forAnUnknownPairDerivesTheCounterToken() public view {
        bytes32[] memory ids = adapter.getIds(p);
        assertFalse(adapter.getPairInfo(p).known);
        assertEq(ids[0], adapter.getAdapterId());
        assertEq(ids[1], keccak256(abi.encode("collateralToken", address(token1))));
        assertEq(ids[2], adapter.getPairId(p));
        assertEq(adapter.deliverableAssets(p), 0);
    }

    function test_getIdData_hashesToTheIdsForKnownAndUnknownPairs() public {
        bytes[] memory unknownData = adapter.getIdData(p);
        bytes32[] memory unknownIds = adapter.getIds(p);
        _allocate(1000e18);
        bytes[] memory knownData = adapter.getIdData(p);
        bytes32[] memory knownIds = adapter.getIds(p);

        assertEq(knownData.length, 3);
        assertEq(knownData[0], abi.encode("this", address(adapter)));
        assertEq(knownData[1], abi.encode("collateralToken", address(token1)));
        assertEq(knownData[2], abi.encode("this/pair", address(adapter), address(p)));
        for (uint256 i; i < 3; ++i) {
            assertEq(unknownData[i], knownData[i]);
            assertEq(keccak256(knownData[i]), knownIds[i]);
            assertEq(keccak256(unknownData[i]), unknownIds[i]);
        }
    }

    function test_submit_revertsWhenCallerIsNotTheCurator() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterUnauthorized.selector);
        adapter.submit(abi.encodeCall(adapter.abdicate, (adapter.decreaseTimelock.selector)));
    }

    function test_submit_revertsWhenTheSameCallIsAlreadyPending() public {
        bytes memory data = abi.encodeCall(adapter.abdicate, (adapter.decreaseTimelock.selector));
        vm.prank(curator);
        adapter.submit(data);
        assertEq(adapter.getExecutableAt(data), vm.getBlockTimestamp());

        vm.prank(curator);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataAlreadyPending.selector);
        adapter.submit(data);
    }

    function test_abdicate_revertsWhenNotSubmitted() public {
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.abdicate(adapter.decreaseTimelock.selector);
    }

    function test_skim_isNotExposedSoTheSupplyPositionStaysWithTheAdapter() public {
        _allocate(1000e18);
        (address supplyToken0,) = p.getSupplyTokens();
        uint256 shares = IERC20(supplyToken0).balanceOf(address(adapter));
        uint256 value = _value();

        (bool ok,) = address(adapter).call(abi.encodeWithSignature("skim(address)", supplyToken0));
        assertFalse(ok);
        assertEq(IERC20(supplyToken0).balanceOf(address(adapter)), shares);
        assertEq(adapter.realAssets(), value);
    }

    function test_increaseTimelock_delaysLaterSubmissions() public {
        bytes4 sel = adapter.abdicate.selector;
        bytes4 abdicated = adapter.decreaseTimelock.selector;
        _submitAndExecute(abi.encodeCall(adapter.increaseTimelock, (sel, 1 days)));
        assertEq(adapter.getTimelock(sel), 1 days);

        bytes memory data = abi.encodeCall(adapter.abdicate, (abdicated));
        vm.prank(curator);
        adapter.submit(data);
        assertEq(adapter.getExecutableAt(data), vm.getBlockTimestamp() + 1 days);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotExpired.selector);
        adapter.abdicate(abdicated);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        adapter.abdicate(abdicated);
        assertTrue(adapter.isAbdicated(abdicated));
        assertEq(adapter.getExecutableAt(data), 0);
    }

    function test_increaseTimelock_revertsWhenNotIncreasing() public {
        bytes4 sel = adapter.abdicate.selector;
        _submitAndExecute(abi.encodeCall(adapter.increaseTimelock, (sel, 1 days)));

        bytes memory data = abi.encodeCall(adapter.increaseTimelock, (sel, 1 hours));
        vm.prank(curator);
        adapter.submit(data);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotIncreasing.selector);
        adapter.increaseTimelock(sel, 1 hours);
    }

    function test_increaseTimelock_revertsForTheDecreaseTimelockSelector() public {
        bytes4 sel = adapter.decreaseTimelock.selector;
        bytes memory data = abi.encodeCall(adapter.increaseTimelock, (sel, 1 days));
        vm.prank(curator);
        adapter.submit(data);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAutomaticallyTimelocked.selector);
        adapter.increaseTimelock(sel, 1 days);
    }

    function test_decreaseTimelock_waitsForTheTargetSelectorTimelock() public {
        bytes4 sel = adapter.abdicate.selector;
        _submitAndExecute(abi.encodeCall(adapter.increaseTimelock, (sel, 1 days)));

        bytes memory data = abi.encodeCall(adapter.decreaseTimelock, (sel, 0));
        vm.prank(curator);
        adapter.submit(data);
        assertEq(adapter.getExecutableAt(data), vm.getBlockTimestamp() + 1 days);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotExpired.selector);
        adapter.decreaseTimelock(sel, 0);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        adapter.decreaseTimelock(sel, 0);
        assertEq(adapter.getTimelock(sel), 0);
    }

    function test_decreaseTimelock_revertsWhenNotDecreasing() public {
        bytes4 sel = adapter.abdicate.selector;
        bytes memory data = abi.encodeCall(adapter.decreaseTimelock, (sel, 1 days));
        vm.prank(curator);
        adapter.submit(data);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterTimelockNotDecreasing.selector);
        adapter.decreaseTimelock(sel, 1 days);
    }

    function test_revoke_bySentinelClearsThePendingCall() public {
        bytes memory data = abi.encodeCall(adapter.abdicate, (adapter.decreaseTimelock.selector));
        vm.prank(curator);
        adapter.submit(data);

        vm.prank(sentinel);
        adapter.revoke(data);
        assertEq(adapter.getExecutableAt(data), 0);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.abdicate(adapter.decreaseTimelock.selector);
    }

    function test_revoke_revertsWhenCallerIsNeitherCuratorNorSentinel() public {
        bytes memory data = abi.encodeCall(adapter.abdicate, (adapter.decreaseTimelock.selector));
        vm.prank(curator);
        adapter.submit(data);

        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterUnauthorized.selector);
        adapter.revoke(data);
    }

    function test_revoke_revertsWhenNothingIsPending() public {
        vm.prank(curator);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterDataNotTimelocked.selector);
        adapter.revoke(abi.encodeCall(adapter.abdicate, (adapter.decreaseTimelock.selector)));
    }

    function test_abdicate_disablesTheSelectorForGood() public {
        bytes4 sel = adapter.decreaseTimelock.selector;
        _submitAndExecute(abi.encodeCall(adapter.abdicate, (sel)));
        assertTrue(adapter.isAbdicated(sel));

        bytes memory data = abi.encodeCall(adapter.decreaseTimelock, (adapter.abdicate.selector, 0));
        vm.prank(curator);
        adapter.submit(data);
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterAbdicated.selector);
        adapter.decreaseTimelock(adapter.abdicate.selector, 0);
    }

    function testFuzz_allocate_changeMatchesThePositionValueWithinOneSharePrice(uint128 assets) public {
        assets = uint128(bound(assets, 1e18, 900_000e18));
        (, int256 change) = _allocate(assets);
        uint256 value = _value();
        assertEq(uint256(change), value);
        assertLe(uint256(assets) - value, _quantum());
        assertEq(adapter.realAssets(), value);
        assertEq(adapter.getAllocation(p), value);
    }

    function testFuzz_deallocate_neverPaysOutGivenShares(uint128 lent, uint128 given, uint128 taken) public {
        lent = uint128(bound(lent, 1e18, 400_000e18));
        given = uint128(bound(given, 1e18, 400_000e18));
        _allocate(lent);
        uint128 givenShares = _give(given);
        taken = uint128(bound(taken, 1, adapter.deliverableAssets(p)));

        uint256 vaultBefore = token0.balanceOf(address(vault));
        _deallocate(taken);

        assertEq(token0.balanceOf(address(vault)) - vaultBefore, taken);
        assertEq(p.getSupplyPositionSharesOf(address(adapter), true), adapter.getSupplyShares(p) + givenShares);
        assertEq(adapter.realAssets(), adapter.getAllocation(p));
        assertLe(adapter.realAssets(), lent - taken);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_deallocate_neverPaysOutGivenSharesAtAGrownIndex(
        uint128 lent,
        uint128 given,
        uint128 taken,
        uint32 warpSecs
    ) public {
        lent = uint128(bound(lent, 1e18, 400_000e18));
        given = uint128(bound(given, 1e3, 400_000e18));
        _allocate(lent);
        (, uint256 index) = _growToken0Index(100_000e18, bound(warpSecs, 1 days, 365 days), 20_000);
        uint128 givenShares = _give(given);

        assertGt(index, RAY);
        assertEq(p.previewYieldAccumulator(false), index);
        assertApproxEqAbs(adapter.realAssets() + uint256(givenShares) * index / RAY, _value(), 1);
        uint256 deliverable = adapter.deliverableAssets(p);
        assertGt(deliverable, 0);
        assertLe(deliverable, adapter.realAssets());
        taken = uint128(bound(taken, 1, deliverable));

        uint256 vaultBefore = token0.balanceOf(address(vault));
        _deallocate(taken);

        assertEq(token0.balanceOf(address(vault)) - vaultBefore, taken);
        assertEq(p.getSupplyPositionSharesOf(address(adapter), true), adapter.getSupplyShares(p) + givenShares);
        assertEq(adapter.realAssets(), adapter.getAllocation(p));
    }

    function testFuzz_writeOffAndRestore_keepThePositionCoveringTheCounts(
        uint128 lent,
        uint128 given,
        uint128 off,
        uint128 back,
        uint128 taken
    ) public {
        lent = uint128(bound(lent, 1e18, 400_000e18));
        given = uint128(bound(given, 1e18, 400_000e18));
        _allocate(lent);
        uint128 givenShares = _give(given);
        off = uint128(bound(off, 0, adapter.getSupplyShares(p)));
        _writeOff(off);
        back = uint128(bound(back, 0, off));
        _restore(back);
        taken = uint128(bound(taken, 0, adapter.deliverableAssets(p)));

        uint256 vaultBefore = token0.balanceOf(address(vault));
        _deallocate(taken);

        assertEq(token0.balanceOf(address(vault)) - vaultBefore, taken);
        assertEq(adapter.getWrittenOffShares(p), off - back);
        assertEq(
            p.getSupplyPositionSharesOf(address(adapter), true),
            adapter.getSupplyShares(p) + adapter.getWrittenOffShares(p) + givenShares
        );
        assertEq(adapter.realAssets(), adapter.getAllocation(p));
    }
}
