// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairActorRoundingFixture } from "./UniPoolPairActorRoundingFixture.t.sol";

contract UniPoolPairCellSharePriceInflationTest is UniPoolPairActorRoundingFixture {
    uint256 internal constant ARMING_CYCLES = 96;
    uint256 internal constant ATTACKER_EXTRA_SHARES = 99;
    uint256 internal constant DEPOSIT = 1900e6;
    uint256 internal constant ROUNDING = 2;

    address internal attacker = address(0xA77AC);
    address internal victim = address(0x71C71);

    function setUp() public override {
        super.setUp();
        _deploy(_config(5));
        _zeroFees();
    }

    function _depositAs(address who, int24 tick, uint256 amount, uint256 minShares)
        internal
        returns (uint256 shares_, uint256 pulled_)
    {
        _token(true).mint(who, amount);
        vm.startPrank(who);
        _token(true).approve(address(pair), type(uint256).max);
        (shares_, pulled_,) = ipair.placeLiquidity(tick, uint128(amount), 0, uint128(minShares), address(0));
        vm.stopPrank();
    }

    function _closeAll(address who, int24 tick) internal returns (uint256 paid_) {
        vm.prank(who);
        (uint256 paid0, uint256 paid1) = ipair.closeLiquidity(tick, WAD, address(0));
        assertEq(paid1, 0, "the cell stays one-sided");
        paid_ = paid0;
    }

    function _held(address who, int24 tick) internal view returns (uint256 shares_) {
        shares_ = ipair.getLiquidityPosition(who, tick).shares;
    }

    function _tryCloseAllButOne(address who, int24 tick) internal returns (bool closed_) {
        uint256 held = _held(who, tick);
        if (held < 2) return held == 1;
        vm.prank(who);
        try ipair.closeLiquidity(tick, WAD - WAD / held, address(0)) {
            closed_ = true;
        } catch {
            closed_ = false;
        }
    }

    function _valueOf(address who, int24 tick) internal view returns (uint256 value_) {
        (value_,) = ipair.previewLiquidityClose(who, tick, WAD);
    }

    function _arm(int24 tick) internal {
        uint256 min0 = _minOrder(true);
        _depositAs(attacker, tick, min0, 0);
        for (uint256 i; i < ARMING_CYCLES; ++i) {
            if (!_tryCloseAllButOne(attacker, tick)) return;
            uint256 value = FixedPointMathLib.max(_valueOf(attacker, tick) / _held(attacker, tick), 1);
            uint256 count = FixedPointMathLib.max((min0 + value) / value, 2);
            _depositAs(attacker, tick, count * value - 1, 0);
        }
        _tryCloseAllButOne(attacker, tick);
    }

    function _sharePrice(int24 tick) internal view returns (uint256 price_) {
        price_ = FixedPointMathLib.max(_valueOf(attacker, tick) / _held(attacker, tick), 1);
    }

    function test_placeLiquidity_oneTokenDepositIntoAnArmedCellGetsItsValueBack() public {
        int24 tick = _spotTick();
        _arm(tick);
        (uint256 quoted,,) = ipair.previewLiquidityDeposit(tick, uint128(DEPOSIT), 0);
        (, uint256 pulled) = _depositAs(victim, tick, DEPOSIT, quoted);
        uint256 out = _closeAll(victim, tick);
        assertGe(out + ROUNDING, pulled, "the depositor gets back what the deposit took");
    }

    function test_placeLiquidity_oneTokenDepositBesideManyInflatedSharesGetsItsValueBack() public {
        int24 tick = _spotTick();
        _arm(tick);
        uint256 price = _sharePrice(tick);
        _depositAs(attacker, tick, FixedPointMathLib.max(price * ATTACKER_EXTRA_SHARES, _minOrder(true)), 0);
        uint256 deposit = FixedPointMathLib.max((price * 199) / 100, DEPOSIT);
        (uint256 quoted,,) = ipair.previewLiquidityDeposit(tick, uint128(deposit), 0);
        (, uint256 pulled) = _depositAs(victim, tick, deposit, quoted);
        uint256 out = _closeAll(victim, tick);
        assertGe(out + ROUNDING, pulled, "the depositor gets back what the deposit took");
    }

    function test_placeLiquidity_oneTokenDepositIntoAnUntouchedCellGetsItsValueBack() public {
        int24 tick = _spotTick();
        (uint256 shares, uint256 pulled) = _depositAs(victim, tick, DEPOSIT, 0);
        assertEq(shares, DEPOSIT * _precision(true), "the empty-cell density");
        assertEq(_closeAll(victim, tick), pulled, "the whole deposit back");
    }

    function test_placeLiquidity_oneTokenDepositBesideAnHonestHolderGetsItsValueBack() public {
        int24 tick = _spotTick();
        address honest = address(0x40E57);
        _depositAs(honest, tick, _minOrder(true), 0);
        _arm(tick);
        assertGt(ipair.getFlipCell(tick).totalShares, _minOrder(true) * _precision(true), "the honest shares stay");
        (, uint256 pulled) = _depositAs(victim, tick, DEPOSIT, 0);
        uint256 out = _closeAll(victim, tick);
        assertGe(out + ROUNDING, pulled, "the depositor gets back what the deposit took");
    }
}
