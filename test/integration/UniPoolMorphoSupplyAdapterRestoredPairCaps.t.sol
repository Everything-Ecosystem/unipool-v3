// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { MAX_MAX_RATE, WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { ErrorsLib } from "../vendor/morpho-vault-v2/libraries/ErrorsLib.sol";
import { EventsLib } from "../vendor/morpho-vault-v2/libraries/EventsLib.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolMorphoSupplyAdapterRestoredPairCapsTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant DEPOSITED = 300_000e18;
    uint256 internal constant ALLOCATED = 100_000e18;

    address internal _depositor = address(0xDE90);

    VaultV2 internal _vault;
    UniPoolMorphoSupplyAdapter internal _adapter;
    IUniPoolPair internal _p;
    bytes internal _pairData;
    bytes[] internal _idData;
    bytes32[] internal _ids;

    function setUp() public override {
        super.setUp();
        _vault = new VaultV2(address(this), address(token0));
        _vault.setCurator(address(this));
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(new VaultV2Factory())), 0);
        _adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(_vault)))));
        _p = IUniPoolPair(address(pair));
        _pairData = abi.encode(_p);
        _idData = _adapter.getIdData(_p);
        _ids = _adapter.getIds(_p);

        _exec(abi.encodeCall(_vault.setIsAllocator, (address(this), true)));
        _exec(abi.encodeCall(_vault.addAdapter, (address(_adapter))));
        for (uint256 i; i < _idData.length; ++i) {
            assertEq(keccak256(_idData[i]), _ids[i], "setup: the cap data hashes to the id the adapter reports");
            _exec(abi.encodeCall(_vault.increaseAbsoluteCap, (_idData[i], type(uint128).max)));
            _exec(abi.encodeCall(_vault.increaseRelativeCap, (_idData[i], VAULT_WAD)));
        }
        _vault.setMaxRate(MAX_MAX_RATE);

        token0.mint(_depositor, DEPOSITED);
        vm.startPrank(_depositor);
        token0.approve(address(_vault), type(uint256).max);
        _vault.deposit(DEPOSITED, _depositor);
        vm.stopPrank();
        _vault.allocate(address(_adapter), _pairData, ALLOCATED);
        assertEq(_ids.length, 3, "setup: the adapter id, the counter-token id and the pair id");
        _assertEveryIdRecords(ALLOCATED);
    }

    function test_allocate_ofARestoredDroppedPairRevertsWhileAnyOfItsThreeAbsoluteCapsIsZero() public {
        uint256 restored = _writeOffDropThenRestore();

        for (uint256 i; i < _idData.length; ++i) {
            _vault.decreaseAbsoluteCap(_idData[i], 0);
            vm.expectRevert(ErrorsLib.ZeroAbsoluteCap.selector);
            _vault.allocate(address(_adapter), _pairData, 0);
            _assertStillLeftOut();
            _exec(abi.encodeCall(_vault.increaseAbsoluteCap, (_idData[i], 1)));
            vm.expectRevert(ErrorsLib.AbsoluteCapExceeded.selector);
            _vault.allocate(address(_adapter), _pairData, 0);
            _assertStillLeftOut();
            _exec(abi.encodeCall(_vault.increaseAbsoluteCap, (_idData[i], type(uint128).max)));
        }

        _vault.allocate(address(_adapter), _pairData, 0);
        _assertCountedAgain(restored);
    }

    function test_allocate_ofARestoredDroppedPairPassesAtAnAbsoluteCapOfTheRestoredValueAndRevertsOneBelow() public {
        uint256 restored = _writeOffDropThenRestore();

        for (uint256 i; i < _idData.length; ++i) {
            _vault.decreaseAbsoluteCap(_idData[i], restored - 1);
            vm.expectRevert(ErrorsLib.AbsoluteCapExceeded.selector);
            _vault.allocate(address(_adapter), _pairData, 0);
            _assertStillLeftOut();
            _exec(abi.encodeCall(_vault.increaseAbsoluteCap, (_idData[i], restored)));
        }

        _vault.allocate(address(_adapter), _pairData, 0);
        _assertCountedAgain(restored);
        for (uint256 i; i < _ids.length; ++i) {
            assertEq(_vault.absoluteCap(_ids[i]), restored, "each id sits exactly on its cap");
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_allocate_ofARestoredDroppedPairPassesAtTheRelativeCapThatFitsTheRestoredValueAndRevertsOneBelow()
        public
    {
        uint256 restored = _writeOffDropThenRestore();
        uint256 total = _vault.totalAssets();
        assertEq(total, DEPOSITED - ALLOCATED, "setup: the vault books its idle cash alone after the write-off");
        uint256 fits = FixedPointMathLib.fullMulDivUp(restored, VAULT_WAD, total);
        assertLt(fits, VAULT_WAD, "setup: the cap that fits is a real fraction of the vault");

        for (uint256 i; i < _idData.length; ++i) {
            _vault.decreaseRelativeCap(_idData[i], fits - 1);
            vm.expectRevert(ErrorsLib.RelativeCapExceeded.selector);
            _vault.allocate(address(_adapter), _pairData, 0);
            _assertStillLeftOut();
            _exec(abi.encodeCall(_vault.increaseRelativeCap, (_idData[i], fits)));
        }

        _vault.allocate(address(_adapter), _pairData, 0);
        _assertCountedAgain(restored);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_allocate_ofARestoredDroppedPairReportsTheWholeRestoredValueToTheVault() public {
        uint256 restored = _writeOffDropThenRestore();
        uint256 total = _vault.totalAssets();
        assertEq(total, DEPOSITED - ALLOCATED, "setup: the restore alone adds nothing to what the vault books");

        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.Allocate(_p, restored, 0);
        vm.expectEmit(true, true, true, true, address(_vault));
        emit EventsLib.Allocate(address(this), address(_adapter), 0, _ids, int256(restored));
        _vault.allocate(address(_adapter), _pairData, 0);

        _assertCountedAgain(restored);
        assertEq(token0.balanceOf(address(_vault)), total, "no asset moved");
        assertEq(_vault.totalAssets(), total, "the vault takes the value back as interest, none of it in this block");
    }

    function _writeOffDropThenRestore() internal returns (uint256 restored_) {
        uint128 shares = _adapter.getSupplyShares(_p);
        _run(abi.encodeCall(_adapter.writeOff, (_p, shares)));
        _vault.deallocate(address(_adapter), _pairData, 0);
        assertEq(_adapter.getPairs().length, 0, "setup: the pair written off whole left the list");
        _assertEveryIdRecords(0);

        _growToken0Index(1000e18, 30 days, 1000);
        _run(abi.encodeCall(_adapter.restore, (_p, shares)));
        assertEq(_adapter.getSupplyShares(_p), shares, "setup: every share is counted again");
        (,, restored_) = _p.getSupplyPosition(address(_adapter), true);
        assertGt(restored_, ALLOCATED, "setup: the restored value carries the interest earned while written off");
        _assertStillLeftOut();
    }

    function _assertStillLeftOut() internal view {
        assertEq(_adapter.getPairs().length, 0, "the restored pair is not listed");
        assertEq(_adapter.realAssets(), 0, "so its restored shares are left out of realAssets");
        _assertEveryIdRecords(0);
    }

    function _assertCountedAgain(uint256 restored) internal view {
        IUniPoolPair[] memory listed = _adapter.getPairs();
        assertEq(listed.length, 1, "the pair is listed again");
        assertEq(address(listed[0]), address(_p), "the restored pair");
        assertEq(_adapter.realAssets(), restored, "realAssets counts the restored value");
        _assertEveryIdRecords(restored);
    }

    function _assertEveryIdRecords(uint256 allocation) internal view {
        for (uint256 i; i < _ids.length; ++i) {
            assertEq(_vault.allocation(_ids[i]), allocation, "the vault's record under one of the pair's three ids");
        }
    }

    function _exec(bytes memory data) internal {
        _vault.submit(data);
        (bool ok,) = address(_vault).call(data);
        assertTrue(ok, "timelocked vault call failed");
    }

    function _run(bytes memory data) internal {
        _adapter.submit(data);
        (bool ok,) = address(_adapter).call(data);
        assertTrue(ok, "timelocked adapter call failed");
    }
}
