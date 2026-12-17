// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";

contract SupplyGasBenchTest is GasBenchFixture {
    uint128 internal constant DEPOSIT = 50_000e18;

    function _vault() internal view returns (IERC4626 vault_) {
        (address supplyToken0,) = pair.getSupplyTokens();
        vault_ = IERC4626(supplyToken0);
    }

    function _approveVault(address who) internal {
        vm.startPrank(who);
        token0.approve(address(_vault()), type(uint256).max);
        vm.stopPrank();
    }

    function _lend(address who, uint128 assets) internal {
        vm.prank(who);
        pair.lendAssets(true, assets, address(0));
    }

    function _shares(address who) internal view returns (uint128 shares_) {
        shares_ = pair.getSupplyPositionSharesOf(who, true);
    }

    function _pairRow(string memory id, string memory variant, address who, bytes memory data) internal {
        _recordCallAs(id, variant, who, address(pair), data);
    }

    function _vaultRow(string memory id, string memory variant, address who, IERC4626 vault, bytes memory data)
        internal
    {
        _recordCallAs(id, variant, who, address(vault), data);
    }

    function _lendAssetsCall(uint128 assets) internal pure returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.lendAssets, (true, assets, address(0)));
    }

    function _lendSharesCall(uint128 shares) internal pure returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.lendShares, (true, shares, address(0)));
    }

    function _unlendSharesCall(uint128 shares) internal pure returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.unlendShares, (true, shares, address(0)));
    }

    function _unlendAssetsCall(uint128 assets) internal pure returns (bytes memory data_) {
        data_ = abi.encodeCall(IUniPoolPairCore.unlendAssets, (true, assets, address(0)));
    }

    function _lendAssets(State state) internal {
        _enterState(state);
        _pairRow("SUPPLY-01", "lendAssets, first deposit", lp2, _lendAssetsCall(DEPOSIT));
        _pairRow("SUPPLY-01", "lendAssets, top-up", lp2, _lendAssetsCall(DEPOSIT));
        _approveVault(maker);
        IERC4626 vault = _vault();
        _vaultRow(
            "SUPPLY-01", "supply token deposit, first", maker, vault, abi.encodeCall(IERC4626.deposit, (DEPOSIT, maker))
        );
        assertGt(_shares(maker), 0, "SUPPLY-01: the vault deposit lent");
    }

    function test_gas_lendAssets_firstOrTopUp_empty() public {
        _lendAssets(State.Empty);
    }

    function test_gas_lendAssets_firstOrTopUp_loans() public {
        _lendAssets(State.Loans);
    }

    function test_gas_lendAssets_firstOrTopUp_seasoned() public {
        _lendAssets(State.Seasoned);
    }

    function _lendShares(State state) internal {
        _lend(lp2, DEPOSIT);
        _enterState(state);
        uint128 shares = _shares(lp2) / 4;
        _pairRow("SUPPLY-02", "lendShares, top-up", lp2, _lendSharesCall(shares));
        _approveVault(maker);
        IERC4626 vault = _vault();
        _vaultRow("SUPPLY-02", "supply token mint, first", maker, vault, abi.encodeCall(IERC4626.mint, (shares, maker)));
    }

    function test_gas_lendShares_topUpOrFirst_empty() public {
        _lendShares(State.Empty);
    }

    function test_gas_lendShares_topUpOrFirst_loans() public {
        _lendShares(State.Loans);
    }

    function _unlend(State state) internal {
        _lend(lp2, DEPOSIT);
        _enterState(state);
        uint256 root = vm.snapshotState();
        uint128 shares = _shares(lp2);
        _pairRow("SUPPLY-03", "unlendShares, half", lp2, _unlendSharesCall(shares / 2));
        vm.revertToState(root);
        _pairRow("SUPPLY-03", "unlendAssets, half", lp2, _unlendAssetsCall(DEPOSIT / 2));
        vm.revertToState(root);
        _pairRow("SUPPLY-04", "unlendShares, whole balance", lp2, _unlendSharesCall(shares));
        assertEq(_shares(lp2), 0, "SUPPLY-04: the position is empty");
    }

    function test_gas_unlend_partOrWhole_empty() public {
        _unlend(State.Empty);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_unlend_partOrWhole_loans() public {
        _unlend(State.Loans);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_unlend_partOrWhole_seasoned() public {
        _unlend(State.Seasoned);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_supplyOps_withDueTicks_due() public {
        _lend(lp2, DEPOSIT);
        _enterState(State.Due);
        uint256 root = vm.snapshotState();
        uint128 shares = _shares(lp2);
        _pairRow("SUPPLY-01", "lendAssets, first deposit", maker2, _lendAssetsCall(DEPOSIT));
        vm.revertToState(root);
        _pairRow("SUPPLY-02", "lendShares, top-up", lp2, _lendSharesCall(shares / 4));
        vm.revertToState(root);
        _pairRow("SUPPLY-03", "unlendShares, half", lp2, _unlendSharesCall(shares / 2));
        vm.revertToState(root);
        _pairRow("SUPPLY-03", "unlendAssets, half", lp2, _unlendAssetsCall(DEPOSIT / 2));
    }

    function test_gas_supplyTokenRedeem_ownerOrSpender_empty() public {
        _onReferenceOnly();
        _lend(lp2, DEPOSIT);
        IERC4626 vault = _vault();
        uint128 shares = _shares(lp2);
        uint256 root = vm.snapshotState();
        _vaultRow("SUPPLY-05", "redeem, owner", lp2, vault, abi.encodeCall(IERC4626.redeem, (shares / 2, lp2, lp2)));
        vm.revertToState(root);
        vm.prank(lp2);
        vault.approve(maker2, type(uint256).max);
        _vaultRow(
            "SUPPLY-05",
            "redeem, spender (unlendSharesFrom)",
            maker2,
            vault,
            abi.encodeCall(IERC4626.redeem, (shares / 2, maker2, lp2))
        );
        vm.revertToState(root);
        vm.prank(lp2);
        vault.approve(maker2, type(uint256).max);
        _vaultRow(
            "SUPPLY-05",
            "withdraw, spender (unlendAssetsFrom)",
            maker2,
            vault,
            abi.encodeCall(IERC4626.withdraw, (DEPOSIT / 4, maker2, lp2))
        );
    }

    function test_gas_supplyTokenTransfer_recipients_empty() public {
        _onReferenceOnly();
        _lend(lp2, DEPOSIT);
        IERC4626 vault = _vault();
        uint128 shares = _shares(lp2);
        uint256 root = vm.snapshotState();
        _vaultRow(
            "SUPPLY-06", "transfer to a new holder", lp2, vault, abi.encodeCall(IERC20.transfer, (maker2, shares / 2))
        );
        vm.revertToState(root);
        _lend(maker2, DEPOSIT);
        _vaultRow(
            "SUPPLY-06", "transfer to a holder", lp2, vault, abi.encodeCall(IERC20.transfer, (maker2, shares / 2))
        );
        vm.revertToState(root);
        vm.prank(lp2);
        vault.approve(maker2, type(uint256).max);
        _vaultRow(
            "SUPPLY-06",
            "transferFrom by a spender",
            maker2,
            vault,
            abi.encodeCall(IERC20.transferFrom, (lp2, maker2, shares / 2))
        );
        assertEq(_shares(maker2), shares / 2, "SUPPLY-06: the shares moved");
    }
}
