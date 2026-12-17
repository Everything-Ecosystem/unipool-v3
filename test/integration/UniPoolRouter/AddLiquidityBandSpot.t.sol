// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { CryptoSwapMath } from "../../../src/libraries/CryptoSwapMath.sol";
import { RAY, WAD } from "../../../src/libraries/UniPoolConstants.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract UniPoolRouterAddLiquidityBandSpotTest is UniPoolRouterFixture {
    using FixedPointMathLib for uint256;

    uint128 internal constant ADD_DESIRED = 20_000e18;
    uint128 internal constant DISPLACE_IN = 60_000e18;
    uint256 internal constant WIDE = 1e30;

    IUniPoolPair internal p;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        p = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        token0.mint(lp, 100_000_000e18);
        token1.mint(lp, 100_000_000e18);
        vm.startPrank(lp);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_addLiquidity_bandGuardFlipsAtThePairsOwnPostMintSpot_token1OverSupplied() public {
        _swapOnPair(DISPLACE_IN, true, trader);
        _assertGuardFlipsAtThePairsSpot(ADD_DESIRED, ADD_DESIRED);
    }

    function test_addLiquidity_bandGuardFlipsAtThePairsOwnPostMintSpot_token0OverSupplied() public {
        _swapOnPair(DISPLACE_IN, false, trader);
        _assertGuardFlipsAtThePairsSpot(ADD_DESIRED, ADD_DESIRED);
    }

    function test_addLiquidity_bandGuardFlipsAtThePairsOwnPostMintSpot_midRampWithDebt() public {
        _ageWithDebtAndRamp(true, 3);
        _swapOnPair(DISPLACE_IN, true, trader);
        _assertGuardFlipsAtThePairsSpot(ADD_DESIRED, ADD_DESIRED);
    }

    function test_addLiquidity_postMintCheckpointIsTheCommittedSolve_midRampWithDebt() public {
        _ageWithDebtAndRamp(true, 3);
        _swapOnPair(DISPLACE_IN, false, trader);
        _addLiquidity(ADD_DESIRED, ADD_DESIRED, WIDE, WIDE);
        _assertCheckpointIsTheCommittedSolve();
    }

    function testFuzz_addLiquidity_bandGuardFlipsAtThePairsOwnPostMintSpot(
        uint128 displace,
        bool isToken0Out,
        uint128 amountA,
        uint128 amountB
    ) public {
        displace = uint128(bound(displace, 1000e18, 200_000e18));
        amountA = uint128(bound(amountA, 1e18, 500_000e18));
        amountB = uint128(bound(amountB, 1e18, 500_000e18));
        _swapOnPair(displace, isToken0Out, trader);
        _assertGuardFlipsAtThePairsSpot(amountA, amountB);
    }

    function testFuzz_addLiquidity_postMintCheckpointIsTheCommittedSolve(
        uint128 displace,
        bool isToken0Out,
        uint128 amountA,
        uint128 amountB,
        bool rampUp,
        uint8 rampFactor
    ) public {
        displace = uint128(bound(displace, 1000e18, 200_000e18));
        amountA = uint128(bound(amountA, 1e18, 500_000e18));
        amountB = uint128(bound(amountB, 1e18, 500_000e18));
        _ageWithDebtAndRamp(rampUp, bound(rampFactor, 2, 9));
        _swapOnPair(displace, isToken0Out, trader);
        _addLiquidity(amountA, amountB, WIDE, WIDE);
        _assertCheckpointIsTheCommittedSolve();
    }

    function _assertGuardFlipsAtThePairsSpot(uint128 amountA, uint128 amountB) internal {
        uint256 snapshot = vm.snapshotState();
        _addLiquidity(amountA, amountB, WIDE, WIDE);
        uint256 spot = SpotHarness(address(pair)).spotWad();
        (uint256 priceBuy, uint256 priceSell) = p.getPriceBand();
        uint256 rounding = _mintRounding(spot);
        vm.revertToState(snapshot);

        uint256 need0 = spot > priceBuy + rounding ? spot - priceBuy - rounding : 0;
        uint256 need1 = spot + rounding < priceSell ? priceSell - spot - rounding : 0;
        assertGt(need0 + need1, 0, "the displaced spot sits outside the frozen band and the mint's rounding allowance");
        if (need0 != 0) {
            vm.expectRevert(IUniPoolModule.UniPoolModuleSpreadTooHigh.selector);
            _addLiquidity(amountA, amountB, need0 - 1, need1);
        }
        if (need1 != 0) {
            vm.expectRevert(IUniPoolModule.UniPoolModuleSpreadTooHigh.selector);
            _addLiquidity(amountA, amountB, need0, need1 - 1);
        }

        uint256 supplyBefore = lpOf(address(pair)).totalSupply();
        _addLiquidity(amountA, amountB, need0, need1);
        assertGt(lpOf(address(pair)).totalSupply(), supplyBefore, "the mint at the exact slack goes through");
        assertEq(SpotHarness(address(pair)).spotWad(), spot, "the replayed mint lands on the same spot");
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function _mintRounding(uint256 spot) internal view returns (uint256 rounding_) {
        (uint256 r0, uint256 r1) = p.getReserves();
        (,, uint256 scale,,,) = p.getCurveParams();
        rounding_ = 2 * (spot.divUp(r0) + spot.divUp(r1) + scale.divUp(WAD));
    }

    function _assertCheckpointIsTheCommittedSolve() internal view {
        (uint256 ann, uint256 gamma, uint256 scale, uint256 d, uint256 p0, uint256 p1) = p.getCurveParams();
        (uint256 r0, uint256 r1) = p.getReserves();
        assertEq(
            d,
            CryptoSwapMath._getD(ann, gamma, r0 * p0, (r1 * p1).fullMulDiv(scale, WAD)),
            "the post-mint checkpoint is the solve of the committed reserves"
        );
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function _ageWithDebtAndRamp(bool rampUp, uint256 rampFactor) internal {
        _openToken0Loan(borrower, 8000e18, 20);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        vm.roll(vm.getBlockNumber() + 7200);
        pair.updateState();
        (uint64 ann, uint64 gamma,,,,) = p.getCurveParams();
        uint256 futureAnn = rampUp ? uint256(ann) * rampFactor : uint256(ann) / rampFactor;
        factory.rampAGamma(uint64(futureAnn), gamma, uint64(vm.getBlockTimestamp() + 2 days), _pairs());
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);

        (uint64 annNow,,,,,) = p.getCurveParams();
        (,,,,, uint64 futureTime) = p.getAGammaRampState();
        assertLt(vm.getBlockTimestamp(), futureTime, "the ramp is in progress");
        assertTrue(annNow != ann && annNow != futureAnn, "the shape sits between the ramp's ends");
        assertGt(p.getTotalBorrowed0(), 0, "the pair carries debt");
        assertGt(p.previewInterestMultiplier0(vm.getBlockTimestamp()), RAY, "interest has accrued");
    }

    function _addLiquidity(uint128 amountA, uint128 amountB, uint256 vr0MaxDelta, uint256 vr1MaxDelta) internal {
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            amountADesired: amountA,
            amountBDesired: amountB,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: vr0MaxDelta,
            vrBMaxDelta: vr1MaxDelta,
            to: lp
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(lp);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY))), inputs);
    }
}
