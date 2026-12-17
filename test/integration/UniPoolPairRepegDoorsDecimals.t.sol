// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

contract UniPoolPairRepegDoorsDecimalsTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant NO_DONATION = type(uint128).max;
    uint256 internal constant SCALE_TOLERANCE = 1e9;
    uint256 internal constant VALUE_TOLERANCE = 1e11;

    struct Pool {
        IUniPoolPair pair;
        DecimalMockERC20 token0;
        DecimalMockERC20 token1;
        uint256 unit0;
        uint256 unit1;
    }

    struct Preview {
        bool available;
        uint256 candidate;
        uint256 virtualPrice;
        bool gatePassed;
        uint256 valueLost;
        uint256 donation0;
        uint256 donation1;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal donor = address(0xD0D0);

    UniPoolFactory internal factory;

    function setUp() public {
        vm.warp(1_700_000_000);
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
    }

    function _deploy(uint8 decimals0, uint8 decimals1) internal returns (Pool memory pool_) {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (pool_.token0, pool_.token1) = address(a) < address(b) ? (a, b) : (b, a);
        pool_.token0.setDecimals(decimals0);
        pool_.token1.setDecimals(decimals1);
        (pool_.unit0, pool_.unit1) = (10 ** decimals0, 10 ** decimals1);
        uint128 genesis0 = uint128(2_000_000 * pool_.unit0);
        uint128 genesis1 = uint128(1_000_000 * pool_.unit1);
        pool_.token0.mint(owner, genesis0);
        pool_.token1.mint(owner, genesis1);
        pool_.token0.approve(address(factory), type(uint256).max);
        pool_.token1.approve(address(factory), type(uint256).max);
        (pool_.pair,) =
            createOpenPair(factory, address(pool_.token0), address(pool_.token1), 10_000, genesis0, genesis1, lp);
        address[2] memory actors = [trader, donor];
        for (uint256 i; i < actors.length; ++i) {
            vm.startPrank(actors[i]);
            pool_.token0.approve(address(pool_.pair), type(uint256).max);
            pool_.token1.approve(address(pool_.pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _only(Pool memory pool) internal pure returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = pool.pair;
    }

    function _swapToken0In(Pool memory pool, uint256 whole) internal {
        uint256 amountIn = whole * pool.unit0;
        pool.token0.mint(trader, amountIn);
        vm.prank(trader);
        pool.pair
            .swap(
                SwapParams({
                    amountIn: uint128(amountIn), amountOut: 0, isToken0Out: false, to: trader, callBackData: ""
                })
            );
    }

    function _driftPastTheFeeFundedRepeg(Pool[] memory pools) internal {
        for (uint256 p; p < pools.length; ++p) {
            factory.setSwapPriceToleranceBps(type(uint16).max, _only(pools[p]));
            factory.setFees(2000, 500, 0, 0, 0, 0, 0, _only(pools[p]));
            _swapToken0In(pools[p], 300_000);
        }
        for (uint256 i; i < 10; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            for (uint256 p; p < pools.length; ++p) {
                _swapToken0In(pools[p], 1);
            }
        }
        vm.warp(vm.getBlockTimestamp() + 1 hours);
    }

    function _drifted(uint8 decimals0, uint8 decimals1) internal returns (Pool memory pool_) {
        Pool[] memory pools = new Pool[](1);
        pools[0] = _deploy(decimals0, decimals1);
        _driftPastTheFeeFundedRepeg(pools);
        pool_ = pools[0];
    }

    function _preview(Pool memory pool) internal view returns (Preview memory v_) {
        (v_.available, v_.candidate, v_.virtualPrice, v_.gatePassed, v_.valueLost, v_.donation0, v_.donation1) =
            pool.pair.previewRepeg();
    }

    function _priceScale(Pool memory pool) internal view returns (uint256 priceScale_) {
        (,, priceScale_,,,) = pool.pair.getCurveParams();
    }

    function _donateOutcome(Pool memory pool, bool isToken0, uint256 amount)
        internal
        returns (bool committed_, bytes4 error_)
    {
        uint256 snapshot = vm.snapshotState();
        (isToken0 ? pool.token0 : pool.token1).mint(donor, amount);
        vm.prank(donor);
        try pool.pair.repegDonate(isToken0 ? uint128(amount) : 0, isToken0 ? 0 : uint128(amount)) returns (
            bool committed
        ) {
            committed_ = committed;
        } catch (bytes memory err) {
            error_ = bytes4(err);
        }
        vm.revertToState(snapshot);
    }

    function _assertExactBoundary(Pool memory pool, bool isToken0, uint256 amount, string memory where) internal {
        assertGt(amount, 1, where);
        assertLt(amount, NO_DONATION, where);
        (bool committed,) = _donateOutcome(pool, isToken0, amount);
        assertTrue(committed, string.concat(where, ": the previewed amount commits"));
        (bool committedBelow, bytes4 errorBelow) = _donateOutcome(pool, isToken0, amount - 1);
        assertFalse(committedBelow, string.concat(where, ": one raw unit less commits too"));
        assertEq(errorBelow, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, where);
    }

    function _assertPreviewIsExact(Pool memory pool, string memory where) internal {
        Preview memory v = _preview(pool);
        assertTrue(v.available, where);
        assertFalse(v.gatePassed, where);
        _assertExactBoundary(pool, true, v.donation0, string.concat(where, ", token0"));
        _assertExactBoundary(pool, false, v.donation1, string.concat(where, ", token1"));
    }

    function _forcedLoss(Pool memory pool) internal returns (uint256 priceScale_, uint256 valueLost_) {
        vm.recordLogs();
        bool[] memory committed = factory.forceRepeg(_only(pool));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(committed[0], "the forced step committed");
        uint256 announced;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pool.pair) || logs[i].topics[0] != IUniPoolPairCore.RepegForced.selector) {
                continue;
            }
            ++announced;
            (, priceScale_,,,,, valueLost_) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
        }
        assertEq(announced, 1, "one forced step is announced");
    }

    function test_previewRepeg_staysExactForBothTokensOnASixAndEighteenDecimalPair() public {
        _assertPreviewIsExact(_drifted(6, 18), "token0 with six decimals");
    }

    function test_previewRepeg_staysExactForBothTokensOnAnEighteenAndSixDecimalPair() public {
        _assertPreviewIsExact(_drifted(18, 6), "token1 with six decimals");
    }

    function test_previewRepeg_staysExactForBothTokensOnAnEightAndEightDecimalPair() public {
        _assertPreviewIsExact(_drifted(8, 8), "both tokens with eight decimals");
    }

    function test_previewRepeg_quotesTheSameStepAndTheSameDonationValueOnEveryDecimalLayout() public {
        Pool[] memory pools = new Pool[](4);
        pools[0] = _deploy(18, 18);
        pools[1] = _deploy(6, 18);
        pools[2] = _deploy(18, 6);
        pools[3] = _deploy(8, 8);
        _driftPastTheFeeFundedRepeg(pools);
        Preview memory flat = _preview(pools[0]);
        assertTrue(flat.available && !flat.gatePassed, "the drift left a step the fees do not fund");
        assertGt(flat.valueLost, 0);

        for (uint256 p = 1; p < pools.length; ++p) {
            Preview memory v = _preview(pools[p]);
            assertTrue(v.available && !v.gatePassed, "the same step on every layout");
            assertApproxEqRel(v.candidate, flat.candidate, SCALE_TOLERANCE, "the candidate scale");
            assertApproxEqRel(v.virtualPrice, flat.virtualPrice, SCALE_TOLERANCE, "the candidate's virtual price");
            assertApproxEqRel(v.valueLost, flat.valueLost, VALUE_TOLERANCE, "the forced loss");
            assertApproxEqRel(
                v.donation0 * WAD / pools[p].unit0, flat.donation0, VALUE_TOLERANCE, "the token0 donation's value"
            );
            assertApproxEqRel(
                v.donation1 * WAD / pools[p].unit1, flat.donation1, VALUE_TOLERANCE, "the token1 donation's value"
            );
        }
    }

    function test_factoryForceRepeg_commitsThePreviewedStepAndLossOnEveryDecimalLayout() public {
        Pool[] memory pools = new Pool[](3);
        pools[0] = _deploy(18, 18);
        pools[1] = _deploy(6, 18);
        pools[2] = _deploy(18, 6);
        _driftPastTheFeeFundedRepeg(pools);
        uint256 flatScale;
        uint256 flatLoss;

        for (uint256 p; p < pools.length; ++p) {
            Preview memory v = _preview(pools[p]);
            (uint256 priceScale, uint256 valueLost) = _forcedLoss(pools[p]);
            assertEq(priceScale, v.candidate, "the forced step is the previewed one");
            assertEq(_priceScale(pools[p]), v.candidate, "the committed scale is the previewed one");
            assertEq(valueLost, v.valueLost, "the forced loss is the previewed one");
            if (p == 0) (flatScale, flatLoss) = (priceScale, valueLost);
            assertApproxEqRel(priceScale, flatScale, SCALE_TOLERANCE, "the committed scale across layouts");
            assertApproxEqRel(valueLost, flatLoss, VALUE_TOLERANCE, "the forced loss across layouts");
        }
    }

    function test_repegDonate_pullsThePreviewedRawAmountOfASixDecimalToken() public {
        Pool memory pool = _drifted(6, 18);
        Preview memory v = _preview(pool);
        uint256 scaleBefore = _priceScale(pool);
        uint256 balanceBefore = pool.token0.balanceOf(address(pool.pair));
        (uint256 reserveBefore,) = pool.pair.getReserves();
        pool.token0.mint(donor, v.donation0);

        vm.recordLogs();
        vm.prank(donor);
        assertTrue(pool.pair.repegDonate(uint128(v.donation0), 0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 announced;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IUniPoolPairCore.RepegDonated.selector) continue;
            ++announced;
            assertEq(logs[i].emitter, address(pool.pair));
            assertEq(address(uint160(uint256(logs[i].topics[1]))), donor, "the donor is indexed");
            (uint128 amount0, uint128 amount1, uint256 scaleOld, uint256 scaleNew) =
                abi.decode(logs[i].data, (uint128, uint128, uint256, uint256));
            assertEq(amount0, v.donation0, "the announced token0 amount is the raw one");
            assertEq(amount1, 0);
            assertEq(scaleOld, scaleBefore);
            assertEq(scaleNew, v.candidate, "the donation funds the previewed step");
        }
        assertEq(announced, 1, "one donation is announced");
        assertEq(_priceScale(pool), v.candidate);
        assertEq(pool.token0.balanceOf(address(pool.pair)), balanceBefore + v.donation0, "the pull is the raw amount");
        (uint256 reserveAfter,) = pool.pair.getReserves();
        assertEq(reserveAfter, reserveBefore + v.donation0, "the whole donation joins the reserve");
        assertEq(pool.token0.balanceOf(donor), 0);
    }
}
