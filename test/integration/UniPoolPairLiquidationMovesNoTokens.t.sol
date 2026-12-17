// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairLiquidationLadderFixture } from "./UniPoolPairLiquidationLadderFixture.t.sol";

contract UniPoolPairLiquidationMovesNoTokensTest is UniPoolPairLiquidationLadderFixture {
    uint256 internal constant PER_SIDE = 6;
    uint256 internal constant AGE = 30 days;

    function _balances() internal view returns (uint256[6] memory balances_) {
        balances_ = [
            token0.balanceOf(address(pair)),
            token1.balanceOf(address(pair)),
            token0.balanceOf(stranger),
            token1.balanceOf(stranger),
            token0.balanceOf(borrower),
            token1.balanceOf(borrower)
        ];
    }

    function test_liquidate_byAStrangerMovesNoTokensAndPaysNoReward() public {
        _seedDueLadders(PER_SIDE, AGE);
        assertEq(lpOf(address(pair)).balanceOf(stranger), 0, "the stranger holds no LP share");
        uint256[6] memory before = _balances();
        assertEq(before[2] + before[3], 0, "the stranger holds neither token");

        vm.recordLogs();
        vm.prank(stranger);
        LiquidationResult memory res = pair.liquidate();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(res.liquidatedTicks0, PER_SIDE, "every due token0 tick settles");
        assertEq(res.liquidatedTicks1, PER_SIDE, "every due token1 tick settles");
        assertGt(res.totalCollateral0 + res.totalCollateral1, 0, "collateral was seized");
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(
                logs[i].emitter != address(token0) && logs[i].emitter != address(token1), "neither token logs anything"
            );
            assertTrue(
                logs[i].topics.length == 0 || logs[i].topics[0] != IERC20.Transfer.selector,
                "no contract logs an ERC-20 Transfer"
            );
        }
        uint256[6] memory afterwards = _balances();
        assertEq(afterwards[0], before[0], "the pair's token0 balance is unchanged");
        assertEq(afterwards[1], before[1], "the pair's token1 balance is unchanged");
        assertEq(afterwards[2], 0, "the caller is paid no token0");
        assertEq(afterwards[3], 0, "the caller is paid no token1");
        assertEq(afterwards[4], before[4], "the borrower receives no token0");
        assertEq(afterwards[5], before[5], "the borrower receives no token1");
        assertEq(lpOf(address(pair)).balanceOf(stranger), 0, "the caller is minted no LP share");
    }
}
