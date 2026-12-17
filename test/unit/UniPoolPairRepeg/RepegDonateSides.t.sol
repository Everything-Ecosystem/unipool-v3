// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { MockERC20 } from "../../integration/UniPoolPairOrders.t.sol";
import { RepegSurfaceHarness, RepegSurfaceTest } from "./RepegCandidateFoldDomain.t.sol";

contract RepegDonateSidesTest is RepegSurfaceTest {
    uint256 internal constant SCALE = 2e18;
    uint256 internal constant CANDIDATE = 1.6e18;
    uint128 internal constant DONATION = 1000e18;

    function _fund(RepegSurfaceHarness harness, uint128 amount0, uint128 amount1) internal {
        MockERC20 token0 = harness.token0Mock();
        MockERC20 token1 = harness.token1Mock();
        token0.mint(address(this), amount0);
        token1.mint(address(this), amount1);
        token0.approve(address(harness), amount0);
        token1.approve(address(harness), amount1);
    }

    function _assertRefusedAsParked(RepegSurfaceHarness harness, uint128 amount0, uint128 amount1) internal {
        _fund(harness, amount0, amount1);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        harness.donateWrapper(amount0, amount1);
        assertEq(harness.token0Mock().balanceOf(address(this)), amount0, "a refused donation took token0");
        assertEq(harness.token1Mock().balanceOf(address(this)), amount1, "a refused donation took token1");
        assertEq(harness.priceScaleView(), SCALE, "a refused donation moved the scale");
        harness.token0Mock().transfer(address(1), amount0);
        harness.token1Mock().transfer(address(1), amount1);
    }

    function _assertDonated(RepegSurfaceHarness harness, uint128 amount0, uint128 amount1) internal {
        (uint128 reserve0Before, uint128 reserve1Before) = harness.reservesView();
        _fund(harness, amount0, amount1);

        vm.recordLogs();
        assertTrue(harness.donateWrapper(amount0, amount1));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 announced;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.RepegDonated.selector) continue;
            ++announced;
            assertEq(logs[i].topics.length, 2, "only the donor is indexed");
            assertEq(address(uint160(uint256(logs[i].topics[1]))), address(this), "the donor");
            (uint128 announced0, uint128 announced1, uint256 scaleOld, uint256 scaleNew) =
                abi.decode(logs[i].data, (uint128, uint128, uint256, uint256));
            assertEq(announced0, amount0, "the token0 amount");
            assertEq(announced1, amount1, "the token1 amount");
            assertEq(scaleOld, SCALE, "the scale before the donation");
            assertEq(scaleNew, CANDIDATE, "the scale the donation committed");
        }
        assertEq(announced, 1, "one donation is announced");
        assertEq(harness.priceScaleView(), CANDIDATE);
        (uint128 reserve0, uint128 reserve1) = harness.reservesView();
        assertEq(reserve0, reserve0Before + amount0, "the token0 donation joined the reserve");
        assertEq(reserve1, reserve1Before + amount1, "the token1 donation joined the reserve");
        assertEq(harness.token0Mock().balanceOf(address(harness)), amount0, "the pulled token0");
        assertEq(harness.token1Mock().balanceOf(address(harness)), amount1, "the pulled token1");
    }

    /// forge-config: default.isolate = false
    function test_donate_revertsOnEitherTokenWhileToken1IsParked() public {
        RepegSurfaceHarness harness = _seeded(SCALE, 0, 4 * WAD);
        harness.setParked(false, true);

        _assertRefusedAsParked(harness, DONATION, 0);
        _assertRefusedAsParked(harness, 0, DONATION);
        _assertRefusedAsParked(harness, DONATION, DONATION);
    }

    /// forge-config: default.isolate = false
    function test_donate_revertsOnEitherTokenWhileToken0IsParked() public {
        RepegSurfaceHarness harness = _seeded(SCALE, 0, 4 * WAD);
        harness.setParked(true, false);

        _assertRefusedAsParked(harness, 0, DONATION);
        _assertRefusedAsParked(harness, DONATION, DONATION);
    }

    /// forge-config: default.isolate = false
    function test_donate_commitsOnceNoSideIsParked() public {
        RepegSurfaceHarness harness = _seeded(SCALE, 0, 4 * WAD);
        harness.setParked(true, true);
        _assertRefusedAsParked(harness, 0, DONATION);

        harness.setParked(false, false);

        _assertDonated(harness, 0, DONATION);
    }

    function test_donate_aToken1DonationReportsBothScalesAndBothAmounts() public {
        _assertDonated(_seeded(SCALE, 0, 4 * WAD), 0, DONATION);
    }

    function test_donate_aToken0DonationReportsBothScalesAndBothAmounts() public {
        _assertDonated(_seeded(SCALE, 0, 4 * WAD), DONATION, 0);
    }

    function test_donate_aTwoSidedDonationReportsBothScalesAndBothAmounts() public {
        _assertDonated(_seeded(SCALE, 0, 4 * WAD), DONATION, DONATION / 2);
    }
}
