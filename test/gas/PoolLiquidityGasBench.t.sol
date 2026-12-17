// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { IUniPoolMintCallback } from "../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";

contract GasBenchMintPayer is IUniPoolMintCallback {
    bool internal immutable CALLBACK;

    constructor(bool callback) {
        CALLBACK = callback;
    }

    function prepare(MockERC20Flex token, address spender) external {
        token.approve(spender, type(uint256).max);
    }

    function mint(IUniPoolPair pair, uint128 amount0, uint128 amount1) external returns (uint256 liquidity_) {
        liquidity_ = pair.mint(amount0, amount1, address(this), "");
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        IERC20(data.token0).transfer(msg.sender, data.amount0);
        IERC20(data.token1).transfer(msg.sender, data.amount1);
    }

    function supportsInterface(bytes4 id) external view returns (bool) {
        return CALLBACK && (id == type(IERC165).interfaceId || id == type(IUniPoolMintCallback).interfaceId);
    }
}

contract PoolLiquidityGasBenchTest is GasBenchFixture {
    function _mintAmounts() internal view returns (uint128 amount0_, uint128 amount1_) {
        (uint256 basis0, uint256 basis1) = pair.previewMintBasis();
        (amount0_, amount1_) = (uint128(basis0 / 100), uint128(basis1 / 100));
    }

    function _measureMint(string memory id, string memory variant, address who, address to)
        internal
        returns (uint256 liquidity_)
    {
        (uint128 amount0, uint128 amount1) = _mintAmounts();
        bytes memory ret = _recordCallAs(
            id, variant, who, address(pair), abi.encodeCall(IUniPoolPairCore.mint, (amount0, amount1, to, ""))
        );
        liquidity_ = abi.decode(ret, (uint256));
        assertGt(liquidity_, 0, string.concat(id, ": LP minted"));
    }

    function _mint(address who) internal returns (uint256 liquidity_) {
        (uint128 amount0, uint128 amount1) = _mintAmounts();
        vm.prank(who);
        liquidity_ = pair.mint(amount0, amount1, who, "");
    }

    function _measureBurn(string memory id, string memory variant, address who, uint256 amount) internal {
        bytes memory ret =
            _recordCallAs(id, variant, who, address(pair), abi.encodeCall(IUniPoolPairCore.burn, (amount, who)));
        (uint128 amount0, uint128 amount1) = abi.decode(ret, (uint128, uint128));
        assertGt(uint256(amount0) + amount1, 0, string.concat(id, ": tokens out"));
    }

    function _mixedDecimals(uint8 decimals0, uint8 decimals1, uint128 genesis0, uint128 genesis1) internal {
        uint256 root = vm.snapshotState();
        _createPair(decimals0, decimals1, genesis0, genesis1);
        string memory label = string.concat(vm.toString(decimals0), "/", vm.toString(decimals1));
        uint256 created = vm.snapshotState();
        _measureBurn(
            "POOL-01", string.concat(label, " burn the last LP (fee-exempt)"), lp, lpOf(address(pair)).balanceOf(lp)
        );
        vm.revertToState(created);
        uint256 liquidity = _measureMint("POOL-01", string.concat(label, " mint"), lp2, lp2);
        _measureBurn("POOL-01", string.concat(label, " burn half"), lp2, liquidity / 2);
        vm.revertToState(root);
    }

    function test_gas_mintAndBurn_mixedDecimals_empty() public {
        _onReferenceOnly();
        _mixedDecimals(18, 6, 1000e18 + 7, 2_400_000e6 + 3);
        _mixedDecimals(8, 6, 50e8 + 11, 5_000_000e6 + 13);
    }

    function _recipients(State state) internal {
        _enterState(state);
        uint256 root = vm.snapshotState();
        _measureMint("POOL-02", "to an existing holder", lp, lp);
        vm.revertToState(root);
        _measureMint("POOL-02", "to a new recipient", lp, lp2);
    }

    function test_gas_mint_recipients_empty() public {
        _recipients(State.Empty);
    }

    function test_gas_mint_recipients_loans() public {
        _recipients(State.Loans);
    }

    function test_gas_mint_recipients_seasoned() public {
        _recipients(State.Seasoned);
    }

    function _payerMint(bool callback) internal {
        GasBenchMintPayer payer = new GasBenchMintPayer(callback);
        token0.mint(address(payer), ACTOR_BALANCE);
        token1.mint(address(payer), ACTOR_BALANCE);
        payer.prepare(token0, address(pair));
        payer.prepare(token1, address(pair));
        (uint128 amount0, uint128 amount1) = _mintAmounts();
        _recordCall(
            "POOL-04",
            callback ? "callback" : "transferFrom",
            address(payer),
            abi.encodeCall(GasBenchMintPayer.mint, (pair, amount0, amount1))
        );
    }

    function test_gas_mint_payerContract_empty() public {
        _onReferenceOnly();
        uint256 root = vm.snapshotState();
        _payerMint(true);
        vm.revertToState(root);
        _payerMint(false);
    }

    function _wholePosition(State state) internal {
        uint256 liquidity = _mint(lp2);
        _enterState(state);
        _measureBurn("POOL-05", "whole position, not the last LP", lp2, liquidity);
    }

    function test_gas_burn_wholePosition_empty() public {
        _wholePosition(State.Empty);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_burn_wholePosition_loans() public {
        _wholePosition(State.Loans);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_burn_wholePosition_seasoned() public {
        _wholePosition(State.Seasoned);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_burn_partialWithLoansAndWalls_loans() public {
        _onReferenceOnly();
        uint256 liquidity = _mint(lp2);
        _placeWalls(_ticksDown(_spotTick() - 2, 8), UNLENT | LENT | LIQUIDITY);
        _enterState(State.Loans);
        uint256 root = vm.snapshotState();
        _measureBurn("POOL-06", "half, burn fee on", lp2, liquidity / 2);
        vm.revertToState(root);
        IUniPoolPair[] memory pairs = _pairs();
        (uint24 lpPips, uint24 protocolPips,) = pair.getFeesPips();
        factory.setFees(lpPips, protocolPips, 0, 0, 0, 0, 0, pairs);
        _measureBurn("POOL-06", "half, burn fee 0", lp2, liquidity / 2);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_mintAndBurn_withDueTicks_due() public {
        uint256 liquidity = _mint(lp2);
        _enterState(State.Due);
        uint256 root = vm.snapshotState();
        _measureMint("POOL-07", "mint", lp, lp);
        vm.revertToState(root);
        _measureBurn("POOL-07", "burn half", lp2, liquidity / 2);
    }

    function _owe() internal {
        _swap(taker, true, 10_000e18);
        _swap(taker, false, 10_000e18);
        assertGt(pair.getRealizedFeeReserve(true), 0, "POOL-08: token0 protocol fees owed");
        assertGt(pair.getRealizedFeeReserve(false), 0, "POOL-08: token1 protocol fees owed");
    }

    function _holdOwed() internal {
        (uint24 lpPips, uint24 protocolPips, uint24 burnPips) = pair.getFeesPips();
        factory.setFees(lpPips, protocolPips, burnPips, 127, 31, 127, 31, _pairs());
        (uint256 threshold0, uint256 threshold1) = pair.getProtocolFeeThresholds();
        assertGt(threshold0, pair.getRealizedFeeReserve(true), "POOL-08: token0 threshold above the owed fees");
        assertGt(threshold1, pair.getRealizedFeeReserve(false), "POOL-08: token1 threshold above the owed fees");
    }

    function _assertFeesPaid(bool paid) internal view {
        assertEq(token0.balanceOf(feeCollector) > 0, paid, "POOL-08: token0 fee payout");
        assertEq(token1.balanceOf(feeCollector) > 0, paid, "POOL-08: token1 fee payout");
    }

    function test_gas_mintAndBurn_protocolFeesOwed_empty() public {
        uint256 liquidity = _mint(lp2);
        _owe();
        uint256 owed = vm.snapshotState();
        _measureMint("POOL-08", "mint, fees owed, threshold 0", lp, lp);
        _assertFeesPaid(true);
        vm.revertToState(owed);
        _measureBurn("POOL-08", "burn half, fees owed, threshold 0", lp2, liquidity / 2);
        _assertFeesPaid(true);
        vm.revertToState(owed);
        _holdOwed();
        uint256 held = vm.snapshotState();
        _measureMint("POOL-08", "mint, fees owed, threshold above them", lp, lp);
        _assertFeesPaid(false);
        vm.revertToState(held);
        _measureBurn("POOL-08", "burn half, fees owed, threshold above them", lp2, liquidity / 2);
        _assertFeesPaid(false);
    }

    function test_gas_burn_lastLp_empty() public {
        IERC20 lpToken = lpOf(address(pair));
        uint256 held = lpToken.balanceOf(lp);
        _measureBurn("POOL-05", "the last LP (fee-exempt)", lp, held);
    }
}
