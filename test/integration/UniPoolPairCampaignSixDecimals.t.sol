// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SealableMintToken } from "../utils/SealableMintToken.sol";
import { UniPoolPairCampaignInvariantHarness } from "./UniPoolPairCampaignInvariantHarness.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

/// forge-config: default.invariant.runs = 16
/// forge-config: default.invariant.depth = 64
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 16
/// forge-config: ci.invariant.depth = 64
/// forge-config: ci.invariant.fail-on-revert = false
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairCampaignSixByEighteenDecimalsTest is UniPoolPairCampaignInvariantHarness {
    string internal constant OWN_PAIR_ONLY = "the harness replays this sequence on its own pair only";

    function test_burn_refusedWhereItsInterestCannotBeFronted_isARefusalItsDoorNames() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_moveLoan_refusedWhereTheSideIsPastItsCap_isARefusalItsDoorNames() public override {
        vm.skip(true, OWN_PAIR_ONLY);
    }

    function test_setUp_theCampaignRunsOnASixAndAnEighteenDecimalToken() public view {
        assertEq(token0.decimals(), 6, "token0 has six decimals");
        assertEq(token1.decimals(), 18, "token1 has eighteen decimals");
        (,,,, uint64 precision0, uint64 precision1) = _v().getCurveParams();
        assertEq(precision0, 1e12, "the pair scales token0 by its missing twelve decimals");
        assertEq(precision1, 1, "and token1 by none");
        (uint256 reserve0, uint256 reserve1) = _v().getReserves();
        assertEq(reserve0, 2_000_000e6, "two million of token0 at genesis");
        assertEq(reserve1, 1_000_000e18, "one million of token1 at genesis");
    }

    function test_skim_refusedOverALiquidationAPassCannotSettle_isARefusalItsDoorNames() public {
        handler.h_borrowLadderBounded(type(uint256).max, false, true);
        handler.h_repayFull(21_896_453_162_017_058_425_545_058_405_103_114_040_140_575_045_643_306_409);
        handler.h_swap(30_000e18, true);
        handler.h_swap(5_937_157_498_147_483_080_624_426_437_939_371_235, false);
        handler.h_repayFull(2_112_416_514_649_723_166_141_329_263_046_000_740_485_188_652_353_862_230_045);
        handler.h_borrowLadderBounded(543_036_089_469_429_712_395_375_671_983_696, true, false);
        handler.h_priceShock(675, true);
        handler.h_warp(3);
        handler.h_skimSurplus(
            false,
            12_801_653_454_007_478_084_438_949_593_475_848_684_784_045_138_858_615_499_837_071_308_854_328_291_320
        );
        assertEq(handler.numSkimRefused(), 1, "the skim was not refused");
        _assertNoUnlistedRefusal("a skim over a parked liquidation");
    }

    function _genesisTokens() internal override returns (MockERC20 a_, MockERC20 b_) {
        SealableMintToken low = new SealableMintToken("Six A", "SIXA", 6);
        SealableMintToken high = new SealableMintToken("Eighteen B", "EITB", 18);
        while (address(high) < address(low)) {
            high = new SealableMintToken("Eighteen B", "EITB", 18);
        }
        (a_, b_) = (MockERC20(address(low)), MockERC20(address(high)));
    }

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = (2_000_000e6, 1_000_000e18);
    }
}
